# floating-ip: the decider on real machines, with the mock provider
# (specs/floating-ip.md; DP-K22). Hermetic: one test VLAN, images
# preloaded, the provider's API is the mock on the provider machine.
#
#   provider  192.168.1.4: the provider's router, the client and the mock
#             API. A `move` of the mock changes the route of the address,
#             as the provider does. It also is the metadata service
#             (169.254.169.254, port 80): it tells a server its own id.
#   alpha     k3s server, spine, edge border and backend, server 101
#   beta      k3s agent, leaf, edge border and backend, server 102
#
# No candidate sets `target`: each decider reads its id from the
# metadata service (D103).
#
# The entry `web` is `floating` on both borders. The Service `web` has
# its one address and a backend on every node.
{
  lib,
  inputs,
  nodes,
  ...
}: let
  distro = "k3s";
  kube = import ../../../../lib/kube-cluster {inherit lib;};
  fixtures = import ../../../../lib/kube-cluster/tests/vm/data-plane-fixtures.nix {inherit lib inputs distro;};
  inherit (fixtures) httpbinImage manifestLabels;
  kubeconfig = "/etc/rancher/k3s/k3s.yaml";
  underlay = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    provider = "192.168.1.4";
  };
  underlay6 = lib.mapAttrs (_: address: "2001:db8:1::${lib.last (lib.splitString "." address)}") underlay;
  # the test driver numbers the NICs of VLAN 1 by the machines' order
  mac = {
    alpha = "52:54:00:12:01:01";
    beta = "52:54:00:12:01:02";
  };
  target = {
    alpha = "101";
    beta = "102";
  };
  entry4 = "203.0.113.16/28";
  vip4 = "203.0.113.17";
  client4 = "198.51.100.7";
  mockPort = 8090;
  metadata4 = "169.254.169.254";
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  clusterSettings = {
    network.fabric = "mesh";
    cilium.id = 1;
    pools.public = {
      blocks = [entry4];
      delivery = "shared-bgp";
      public = true;
    };
  };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      (lib.recursiveUpdate fixtures.httpbinDaemonSet {
        metadata.name = "web";
        spec = {
          selector.matchLabels.app = "web";
          # the shape the spec recommends: never fewer pods than nodes
          updateStrategy = {
            type = "RollingUpdate";
            rollingUpdate = {
              maxSurge = 1;
              maxUnavailable = 0;
            };
          };
          template = {
            metadata.labels = {
              app = "web";
              "clan.lol/outside" = "allow";
            };
            spec = {
              tolerations = [{operator = "Exists";}];
              containers =
                map (container:
                  container
                  // {
                    env = [
                      {
                        name = "USE_REAL_HOSTNAME";
                        value = "true";
                      }
                    ];
                  })
                fixtures.httpbinDaemonSet.spec.template.spec.containers;
            };
          };
        };
      })
      (kube.render.mkLBService {
        name = "web";
        inherit manifestLabels;
        labels."clan.lol/pool" = "public";
        annotations."lbipam.cilium.io/ips" = vip4;
        ports = [
          {
            port = 80;
            targetPort = 8080;
          }
        ];
        selector.app = "web";
        extraSpec.loadBalancerSourceRanges = ["0.0.0.0/0"];
      })
    ];
  };
  # the mock's world: two servers, one floating address
  mockState = builtins.toJSON {
    token = "test-token";
    robot_user = "unused";
    robot_password = "unused";
    servers =
      lib.mapAttrs' (name: id:
        lib.nameValuePair id {
          inherit name;
          ip = underlay.${name};
          route_via = underlay.${name};
        })
      target;
    floating_ips."1" = {
      name = "web";
      ip = vip4;
      type = "ipv4";
      server = null;
    };
    # the provider's routing: the whole entry follows the address, and
    # an entry source is taken from the holder's MAC only
    route_hook = "/etc/mock/route-hook {via}";
  };
  # beta's reply table of the entry
  replyTable = (lib.findFirst (rule: (rule.priority or 0) == 950 && (rule.from or null) == entry4) null nodes.beta.networking.ifstate.settings.routing.rules).table;
in {
  name = "floating-ip";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.routed-fabric = lib.modules.importApply ../../../routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        # the provider joins no instance
        provider = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = {
            alpha.settings.host = underlay.alpha;
            beta.settings.host = underlay.beta;
          };
        };

        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default = {
            settings.gateway = {
              ipv4 = underlay.provider;
              ipv6 = underlay6.provider;
            };
            machines = lib.genAttrs ["alpha" "beta"] (name: {
              settings.links.up0 = {
                match.mac = mac.${name};
                static = {
                  ipv4 = ["${underlay.${name}}/24"];
                  ipv6 = ["${underlay6.${name}}/64"];
                };
              };
            });
          };
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings = {
              site = "lab";
              loopback4Pool = "192.168.77.0/24";
              loopback6Pool = "fd77::/64";
            };
            leaf.settings = {
              site = "lab";
              loopback4Pool = "192.168.77.0/24";
              loopback6Pool = "fd77::/64";
            };
            spine.machines.alpha.settings = {
              ipv4 = "192.168.77.1";
              ipv6 = "fd77::1";
              endpoint = underlay.alpha;
              inherit endpointSources;
            };
            leaf.machines.beta.settings = {
              ipv4 = "192.168.77.2";
              ipv6 = "fd77::2";
              endpoint = underlay.beta;
              inherit endpointSources;
            };
          };
        };

        k3s = {
          module.name = "k3s";
          module.input = "self";
          roles.server = {
            settings = clusterSettings;
            machines.alpha.settings.clusterInit = true;
          };
          roles.agent = {
            settings = clusterSettings;
            machines.beta = {};
          };
        };

        edge = {
          module.name = "edge";
          module.input = "self";
          roles.border = {
            settings = {
              uplink = "up0";
              gateway4 = underlay.provider;
              entries.web = {
                kind = "floating";
                addresses = [entry4];
              };
            };
            machines.alpha = {};
            machines.beta = {};
          };
          roles.backend.machines = {
            alpha = {};
            beta = {};
          };
        };

        web-ip = {
          module.name = "floating-ip";
          module.input = "self";
          roles.candidate = {
            settings = {
              entry = "web";
              addresses = [vip4];
              provider = {
                kind = "hcloud";
                endpoint = "http://${underlay.provider}:${toString mockPort}/v1";
                # a made-up token of the mock, no secret
                credentials.token = "/etc/floating-ip-test/token";
              };
            };
            # no `target`: the metadata service names each server
            machines.alpha = {};
            machines.beta = {};
          };
        };
      };
    };
  };

  nodes = let
    clusterNode = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment.systemPackages = [pkgs.kubectl pkgs.tcpdump pkgs.curl pkgs.jq];
      environment.etc."floating-ip-test/token".text = "test-token";
      services.k3s.images = [httpbinImage];
    };
  in {
    alpha = {...}: {
      imports = [clusterNode];
      environment.etc."floating-ip/workload.json".text = workload;
    };
    beta = clusterNode;
    provider = {pkgs, ...}: {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${underlay.provider}/24" "${underlay6.provider}/64"];
          withBase = true;
        })
      ];
      virtualisation = {
        cores = 2;
        memorySize = 1024;
      };
      networking.firewall.enable = false;
      networking.nftables.enable = true;
      boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = 1;
      environment.systemPackages = [pkgs.curl pkgs.jq pkgs.python3];
      environment.etc."mock/state.json".text = mockState;
      # route-hook <via>: route the entry to the holder and drop an entry
      # source from any other MAC (the provider's anti-spoofing)
      environment.etc."mock/route-hook".source = lib.getExe (pkgs.writeShellApplication {
        name = "route-hook";
        runtimeInputs = [pkgs.iproute2 pkgs.nftables];
        text = ''
          via=$1
          case "$via" in
            ${underlay.alpha}) mac=${mac.alpha} ;;
            ${underlay.beta}) mac=${mac.beta} ;;
            *) echo "route-hook: no server at $via" >&2; exit 1 ;;
          esac
          ip route replace ${entry4} via "$via" dev eth1
          nft -f - <<EOF
          table inet spoof
          delete table inet spoof
          table inet spoof {
            chain pre {
              type filter hook prerouting priority -10; policy accept;
              iifname "eth1" ip saddr ${entry4} ether saddr != $mac counter drop comment "spoofed entry"
            }
          }
          EOF
        '';
      });
      systemd.services.mock-provider = {
        description = "The mock of the provider's API";
        wantedBy = ["multi-user.target"];
        path = [pkgs.iproute2];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${../../floating_ip/mock_api.py} ${toString mockPort} /etc/mock/state.json";
      };
      # the provider's metadata service, at its real address and port (the
      # same mock: it names the server a request comes from)
      systemd.services.mock-metadata = {
        description = "The mock of the provider's metadata service";
        wantedBy = ["multi-user.target"];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${../../floating_ip/mock_api.py} 80 /etc/mock/state.json";
      };
    };
  };

  testScript = ''
    import json
    import time

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    V4, C4 = "${vip4}", "${client4}"
    URL = f"http://{V4}"
    TARGET = ${builtins.toJSON target}
    NODE = {server: name for name, server in TARGET.items()}
    UNIT = "floating-ip-web-ip.service"
    MOCK = "http://127.0.0.1:${toString mockPort}"
    REPLY_TABLE = ${toString replyTable}
    nodes = {"alpha": alpha, "beta": beta}

    def mock_log():
        return json.loads(provider.succeed(f"curl -s {MOCK}/_log"))

    def moves():
        """Every move the provider did: [node, ...] in order."""
        return [NODE[str(move["server"])] for move in mock_log()["moves"]]

    def mock(**settings):
        provider.succeed(f"curl -s -X POST -d '{json.dumps(settings)}' {MOCK}/_control >/dev/null")

    def lease():
        data = json.loads(alpha.succeed(f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip -o json")).get("data") or {}
        return data.get("holderIdentity") or "", data.get("placedOn") or ""

    def announced():
        """How each border announces the entry: {border: held, yielding or staged}."""
        states = {name: node.succeed("edge-entry status web").split()[-1] for name, node in nodes.items() if node.is_up()}
        return {name: state for name, state in states.items() if state in ("held", "yielding", "staged")}

    def holds():
        """Which borders announce the entry plainly."""
        return sorted(name for name, node in nodes.items() if node.is_up() and "held" in node.succeed("edge-entry status web"))

    def served(count=10):
        out = provider.succeed(f"for i in $(seq {count}); do curl -s -m 3 -o /dev/null -w '%{{http_code}}\\n' --interface {C4} {URL}/hostname || true; done")
        return out.split().count("200")

    def placed_on(name, limit):
        """Seconds until the provider, the Lease and the entry agree on `name`."""
        started = time.time()
        while time.time() - started < limit:
            if moves()[-1:] == [name] and lease() == (name, name) and holds() == [name] and served(3) == 3:
                return round(time.time() - started, 1)
            time.sleep(1)
        return None

    def loop_start(tag, seconds):
        provider.succeed(
            f"systemd-run --unit={tag} --setenv=PATH=/run/current-system/sw/bin sh -c 'end=$(( $(date +%s) + {seconds} )); while [ $(date +%s) -lt $end ]; do "
            f"if curl -s -m 1 -o /dev/null --interface {C4} {URL}/hostname; then echo \"$(date +%s.%N) ok\"; else echo \"$(date +%s.%N) fail\"; fi; sleep 0.2; done > /tmp/{tag}.log'"
        )

    def loop_result(tag):
        """(requests, failed, the longest run of failures in seconds)."""
        provider.wait_until_fails(f"systemctl is-active {tag}.service", timeout=300)
        rows = [line.split() for line in provider.succeed(f"cat /tmp/{tag}.log").splitlines() if line.strip()]
        longest, start = 0.0, None
        for when, result in rows:
            if result == "fail":
                start = float(when) if start is None else start
                longest = max(longest, float(when) - start + 1.0)
            else:
                start = None
        return len(rows), sum(1 for _, result in rows if result == "fail"), round(longest, 1)

    with state_dump_on_failure([alpha, beta, provider], extra=[f"journalctl -u {UNIT} --no-pager | tail -n 40"]):
        with subtest("the cluster, the edge and the mock provider come up; the first candidate takes the address"):
            provider.start()
            # after the provider's own network apply: it would take an
            # address it does not know off the loopback again
            provider.wait_for_unit("multi-user.target")
            provider.wait_for_unit("mock-provider.service")
            provider.succeed(f"ip addr add {C4}/32 dev lo")
            provider.wait_until_succeeds(f"curl -s {MOCK}/_log", timeout=60)
            # the metadata service: the candidates reach it by their gateway
            provider.wait_for_unit("mock-metadata.service")
            provider.succeed("ip addr add ${metadata4}/32 dev lo")
            start_all()
            alpha.wait_for_unit("k3s.service", timeout=900)
            # alpha first: beta's decider waits, so the order is known
            beta.wait_for_unit("multi-user.target", timeout=900)
            beta.succeed(f"systemctl stop {UNIT}")
            alpha.wait_until_succeeds(f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} get ciliumloadbalancerippools public", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip", timeout=300)
            print_versions(alpha, ["kernel", "k3s", "cilium", "frr"])
            alpha.succeed(f"{KUBECTL} apply -f /etc/floating-ip/workload.json")
            alpha.wait_until_succeeds(f"test $({KUBECTL} get pods -l app=web --field-selector status.phase=Running --no-headers | wc -l) -eq 2", timeout=600)
            took = placed_on("alpha", 300)
            observe("alpha's decider", alpha, f"journalctl -u {UNIT} --no-pager | tail -n 15")
            observe("alpha: the edge table and the sessions", alpha, "ip route show vrf edge; vtysh -c 'show bgp vrf edge summary' | tail -n 6; ip rule")
            observe("the provider: its client address, its route and one request", provider, f"ip -4 addr show dev lo | grep inet; ip route show ${entry4}; curl -sv -m 4 --interface {C4} {URL}/hostname 2>&1 | tail -n 12 || true")
            observe("the Service", alpha, f"{KUBECTL} get svc web -o wide; {KUBECTL} get pods -l app=web -o wide; {KUBECTL} get ciliumloadbalancerippools")
            ids = {name: node.succeed("curl -s -m 5 http://${metadata4}/hetzner/v1/metadata/instance-id").strip() for name, node in nodes.items()}
            started = alpha.succeed(f"journalctl -u {UNIT} --no-pager | grep 'start: target' | tail -n 1").strip()
            fact("F04 no candidate sets a target: each reads its own id from the metadata service, and the decider moves the address to it", ids == TARGET and f"start: target {TARGET['alpha']} " in started and mock_log()["moves"][-1]["server"] == int(TARGET["alpha"]), f"the metadata service answers {ids}; alpha's decider: {started}")
            fact("F01 the first healthy candidate takes the Lease, moves the address and holds the entry", took is not None and moves() == ["alpha"], f"after {took} s; moves {moves()}; lease {lease()}; entry held by {holds()}")
            beta.succeed(f"systemctl start {UNIT}")
            time.sleep(20)
            fact("F02 a second healthy candidate takes nothing from a healthy holder", moves() == ["alpha"] and lease() == ("alpha", "alpha") and holds() == ["alpha"], f"moves {moves()}; lease {lease()}; held by {holds()}")
            fact("F03 the node's own identity reads the lock and no other object of the kind", beta.succeed("KUBECONFIG=/var/lib/rancher/k3s/agent/kubelet.kubeconfig kubectl -n kube-system get configmap floating-ip-web-ip -o name").strip() == "configmap/floating-ip-web-ip" and beta.execute("KUBECONFIG=/var/lib/rancher/k3s/agent/kubelet.kubeconfig kubectl -n kube-system get configmap extension-apiserver-authentication")[0] != 0)
            print("FLOATING_IP_UP_OK")

        with subtest("a rollout of the backends moves nothing"):
            before = moves()
            loop_start("rollout", 60)
            alpha.succeed(f"{KUBECTL} rollout restart ds/web && {KUBECTL} rollout status ds/web --timeout=180s")
            total, failed, longest = loop_result("rollout")
            fact("F10 a rollout of the backends moves nothing and loses at most a few requests", moves() == before and holds() == ["alpha"] and total >= 50 and longest <= 5.0, f"moves {moves()}; {failed} of {total} failed, the longest gap {longest} s")
            print("FLOATING_IP_ROLLOUT_OK")

        with subtest("the cluster does not answer for 45 s: the address stays and is served"):
            before = moves()
            expect_daemon_abort(r"Leader election lost, shutting down")
            expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
            alpha.succeed("systemctl stop k3s.service")
            time.sleep(45)
            during = served(10)
            # it cannot renew the lock, so it yields (D235): still the only
            # one that announces the entry, and it serves
            during_by = announced()
            alpha.succeed("systemctl start k3s.service")
            alpha.wait_until_succeeds(f"{KUBECTL} get --raw=/readyz", timeout=300)
            time.sleep(40)
            verdict("F20 while the cluster does not answer the address stays where it is, served", moves() == before and during == 10 and during_by == {"alpha": "yielding"}, f"moves {moves()}; {during} of 10 served during the outage; announced by {during_by}")
            fact("F21 after the outage the incumbent keeps the address: no move", moves() == before and lease()[0] == "alpha" and announced() == {"alpha": "held"}, f"moves {moves()}; lease {lease()}; announced by {announced()}")
            print("FLOATING_IP_API_OUTAGE_OK")

        with subtest("an unhealthy holder and a provider that does not answer: the address stays; the provider back: it moves to the healthy candidate"):
            before = moves()
            mock(down=True)
            # alpha's border loses every backend: its edge sessions go
            alpha.succeed("systemctl stop frr.service")
            # past the debounce, the Lease goes to beta; the move fails
            got = seconds_until(alpha, f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip -o jsonpath='{{.data.holderIdentity}}' | grep -x beta", limit=90)
            time.sleep(15)
            verdict("F30 with the provider down nothing moves, whoever holds the Lease", moves() == before and "beta" not in holds(), f"lease to beta after {got} s; moves {moves()}; held by {holds()}; lease {lease()}")
            # the provider back, with a switch that takes 20 s: the
            # requests are counted through the move
            mock(down=False, move_delay=20)
            loop_start("move", 90)
            provider.wait_until_succeeds(f"curl -s {MOCK}/_log | jq -e '.pending > 0' >/dev/null", timeout=90)
            observe("while the provider switches: beta's reply table of the entry, and who announces it", beta, f"ip route show table {REPLY_TABLE}; edge-entry status web")
            took = placed_on("beta", 120)
            control("F20/F30 with the provider back the address moves to the healthy candidate", took is not None and moves() == before + ["beta"], f"after {took} s; moves {moves()}; lease {lease()}; held by {holds()}")
            fact("F31 one border holds the entry after the move", holds() == ["beta"], f"{holds()}")
            # alpha is healthy again at once: beta, an agent, reaches the
            # one API server over alpha's fabric routes, which its peers
            # keep only for the stale-path time (60 s); a longer outage
            # would cut beta's Lease renewals, not judge the decider
            alpha.succeed("systemctl start frr.service")
            total, failed, _ = loop_result("move")
            mock(move_delay=0)
            switch = mock_log()["moves"][-1]
            rows = [line.split() for line in provider.succeed("cat /tmp/move.log").splitlines() if line.strip()]
            pending = [result for when, result in rows if switch["asked"] <= float(when) < switch["t"]]
            fails = [float(when) for when, result in rows if result == "fail"]
            settled = [result for when, result in rows if float(when) > switch["t"] + 5.0]
            print(f"F33 while the provider switched ({round(switch['t'] - switch['asked'], 1)} s): {pending.count('fail')} of {len(pending)} requests failed")
            fact(
                "F33 within five seconds of the provider's switch every request is served again",
                settled != [] and all(result == "ok" for result in settled),
                f"{failed} of {total} failed, the last {round(fails[-1] - switch['t'], 1) if fails else '-'} s after the switch; {len(settled)} requests later, {settled.count('fail')} failed",
            )
            alpha.wait_until_succeeds("vtysh -c 'show bgp vrf edge summary json' | jq -e '[.ipv4Unicast.peers[]] | all(.state == \"Established\")'", timeout=180)
            time.sleep(25)
            fact("F32 the old holder, healthy again, takes nothing back", moves() == before + ["beta"] and lease() == ("beta", "beta") and holds() == ["beta"], f"moves {moves()}; lease {lease()}; held by {holds()}")
            print("FLOATING_IP_UNHEALTHY_OK")

        with subtest("a planned reboot of the holder: the address moves before the machine goes down"):
            # `systemctl`, not the driver's own: ctrl-alt-del asks no inhibitor
            scan_before_stop(beta)
            before = moves()
            loop_start("reboot", 60)
            time.sleep(5)
            beta.succeed("systemd-run --on-active=1 --timer-property=AccuracySec=100ms systemctl poweroff")
            took = seconds_until(alpha, f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip -o jsonpath='{{.data.placedOn}}' | grep -x alpha", limit=60)
            beta.wait_for_shutdown()
            beta.start()
            beta.wait_for_unit("multi-user.target", timeout=600)
            total, failed, longest = loop_result("reboot")
            leave = beta.succeed(f"journalctl -b -1 -u {UNIT.replace('.service', '-leave.service')} -o cat --no-pager")
            fact("F50 a planned reboot moves the address first: the shutdown waits for the move, not for the Lease to expire", took is not None and moves() == before + ["alpha"] and "the entry is released" in leave, f"placed on alpha {took} s after the call; moves {moves()}; {leave.splitlines()[-1:]}")
            fact("F51 a planned reboot loses at most a few requests", total >= 60 and longest <= 5.0, f"{failed} of {total} failed, the longest gap {longest} s")
            time.sleep(20)
            fact("F52 no server is preferred: the rebooted one takes nothing back", moves() == before + ["alpha"] and lease() == ("alpha", "alpha"), f"moves {moves()}; lease {lease()}")
            print("FLOATING_IP_REBOOT_OK")

        with subtest("every candidate looks bad: the address stays and nobody holds the lock (what the alert reads)"):
            before = moves()
            state = lambda name: nodes[name].succeed("cat /run/floating-ip-web-ip/metrics.prom").split()
            well = state("alpha")
            for node in nodes.values():
                node.succeed("systemctl stop frr.service")
            time.sleep(30)
            bad = {name: state(name) for name in nodes}
            verdict("F60 every candidate looks bad: nothing moves, and each reports that it holds no lock", moves() == before and all(found[1::2] == ["0", "0"] for found in bad.values()), f"moves {moves()}; {bad}")
            for node in nodes.values():
                node.succeed("systemctl start frr.service")
            took = seconds_until(alpha, f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip -o jsonpath='{{.data.holderIdentity}}' | grep .", limit=180)
            control("F60 while it is well the holder reports the lock, and one takes it again afterwards", well[1::2] == ["1", "1"] and took is not None, f"{well}; again after {took} s; lease {lease()}")
            print("FLOATING_IP_ALL_BAD_OK")

        with subtest("the holder is beta again, for the crash"):
            if lease()[0] != "beta":
                alpha.succeed("systemctl stop frr.service")
                seconds_until(alpha, f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip -o jsonpath='{{.data.placedOn}}' | grep -x beta", limit=120)
                alpha.succeed("systemctl start frr.service")
            alpha.wait_until_succeeds("vtysh -c 'show bgp vrf edge summary json' | jq -e '[.ipv4Unicast.peers[]] | all(.state == \"Established\")'", timeout=180)
            assert placed_on("beta", 120) is not None, f"beta does not hold the address: {lease()} {holds()}"

        with subtest("the holder dies: the address moves to the other candidate"):
            before = moves()
            loop_start("crash", 90)
            time.sleep(10)
            beta.crash()
            took = placed_on("alpha", 80)
            total, failed, longest = loop_result("crash")
            fact("F40 after the holder's crash the other candidate serves the address within the Lease time and one move", took is not None and moves() == before + ["alpha"] and longest <= 45.0, f"placed after {took} s; moves {moves()}; {failed} of {total} failed, the longest gap {longest} s")
            print("FLOATING_IP_CRASH_OK")

        hostile_finish()
    print("FLOATING_IP_OK")
  '';
}
