# <distro>-edge: edge ECMP on the service code (specs/edge-ecmp.md;
# DP-F23 to DP-F29, DP-S6). Hermetic: one test VLAN, images preloaded.
#
#   provider  192.168.1.4: the provider's router and the client. It
#             routes the entry to its holder and drops an entry source
#             that does not come from the holder's MAC (anti-spoofing).
#             A second client sits behind a 1300 byte hop.
#   alpha     server, spine, edge border AND backend (the self link)
#   beta      agent, leaf, edge backend; its uplink is a Cilium device
#   gamma     edge border only: no cluster, no fabric. The second
#             candidate of the floating entry.
#
# The entry `web` is `floating`: 203.0.113.16/28 and 2001:db8:5::100/120.
# The cluster's pool `public` holds the same blocks. The Service `web`
# has one address of each family and a backend on every node.
{
  lib,
  inputs,
  nodes,
  distro,
}: let
  k3s = distro == "k3s";
  kube = import ../../../../lib/kube-cluster {inherit lib;};
  fixtures = import ./data-plane-fixtures.nix {inherit lib inputs distro;};
  inherit (fixtures) httpbinImage manifestLabels;
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  underlay = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    gamma = "192.168.1.3";
    provider = "192.168.1.4";
  };
  underlay6 = lib.mapAttrs (_: address: "2001:db8:1::${lib.last (lib.splitString "." address)}") underlay;
  # the test driver numbers the NICs of VLAN 1 by the machines' order
  mac = {
    alpha = "52:54:00:12:01:01";
    beta = "52:54:00:12:01:02";
    gamma = "52:54:00:12:01:03";
  };
  entry4 = "203.0.113.16/28";
  entry6 = "2001:db8:5::100/120";
  vip4 = "203.0.113.17";
  vip6 = "2001:db8:5::117";
  unused4 = "203.0.113.20";
  # an address of the public pool no Service holds (DP-K29)
  spare4 = "203.0.113.18";
  client4 = "198.51.100.7";
  client6 = "2001:db8:7::7";
  far4 = "198.51.100.77";
  far6 = "2001:db8:7::77";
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
      blocks = [entry4 entry6];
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
        annotations."lbipam.cilium.io/ips" = "${vip4},${vip6}";
        ports = [
          {
            port = 80;
            targetPort = 8080;
          }
        ];
        selector.app = "web";
        extraSpec = {
          ipFamilies = ["IPv4" "IPv6"];
          ipFamilyPolicy = "RequireDualStack";
          loadBalancerSourceRanges = ["0.0.0.0/0" "::/0"];
        };
      })
    ];
  };
  linksOf = name: prefix: builtins.filter (lib.hasPrefix prefix) (builtins.attrNames nodes.${name}.networking.ifstate.settings.interfaces);
  # the border's links that carry traffic: its tunnels and the self link
  # (eo-hold, eo-stage and eo-yield only hold anchors)
  carriers = name: builtins.filter (link: !(lib.elem link ["eo-hold" "eo-stage" "eo-yield"])) (linksOf name "eo-");
  # alpha's edge tunnel to beta, and beta's address on it
  alphaTunnel = lib.findFirst (name: name != "eo-self") null (carriers "alpha");
  # the entry's IPv4 anchor (a floating entry: `edge-entry` puts it on)
  anchor4 = lib.head (lib.splitString "/" (lib.head nodes.alpha.clanServices.networking.owners.edge.addresses));
  betaTunnel = "ei-${lib.removePrefix "eo-" alphaTunnel}";
  betaOnTunnel = lib.head (lib.splitString "/" (lib.head nodes.beta.networking.ifstate.settings.interfaces.${betaTunnel}.addresses));
  alphaOnTunnel = lib.head (lib.splitString "/" (lib.head nodes.alpha.networking.ifstate.settings.interfaces.${alphaTunnel}.addresses));
  # the backend end of alpha's self link (its own pods leave with it)
  alphaSelf = lib.head (lib.splitString "/" (lib.head nodes.alpha.networking.ifstate.settings.interfaces."ei-self".addresses));
  replyRule = lib.findFirst (rule: (rule.priority or 0) == 950 && rule.from == entry4) null nodes.beta.networking.ifstate.settings.routing.rules;
  busyboxImage = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
in {
  name = "${distro}-edge";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.host-tuning = ../../../../services/host-tuning/default.nix;
    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      node_transport = ../../../node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        gamma = {};
        # the provider joins no instance: membership only gives the test
        # node the clan machine base
        provider = {};
      };

      instances = {
        # DP-H4: host tuning beside the data plane: the suite's verdicts
        # hold with it on (services/host-tuning)
        tuning = {
          module.name = "host-tuning";
          module.input = "self";
          roles.default.settings.preempt = "full";
          roles.default.machines = {
            # the border's uplink is no Cilium device: CAKE and UDP GRO
            # forwarding there; beta's uplink is one: RPS only
            alpha.settings.links.up0 = {
              rps = true;
              udpGroForwarding = true;
              shape.bandwidth = "1gbit";
            };
            beta.settings.links.eth1.rps = true;
            gamma.settings.links.up0 = {
              rps = true;
              udpGroForwarding = true;
            };
          };
        };
        underlay = {
          module.name = "internet";
          roles.default.machines = {
            alpha.settings.host = underlay.alpha;
            beta.settings.host = underlay.beta;
          };
        };

        # The underlay is netif's. A border's uplink has a name of its
        # own: it is never a Cilium device, and `devices` is one list of
        # names for the whole cluster.
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default = {
            settings.gateway = {
              ipv4 = underlay.provider;
              ipv6 = underlay6.provider;
            };
            machines = {
              alpha.settings.links.up0 = {
                match.mac = mac.alpha;
                static = {
                  ipv4 = ["${underlay.alpha}/24"];
                  ipv6 = ["${underlay6.alpha}/64"];
                };
              };
              beta.settings.links.uplink = {
                interface = "eth1";
                static = {
                  ipv4 = ["${underlay.beta}/24"];
                  ipv6 = ["${underlay6.beta}/64"];
                };
              };
              gamma.settings.links.up0 = {
                match.mac = mac.gamma;
                static = {
                  ipv4 = ["${underlay.gamma}/24"];
                  ipv6 = ["${underlay6.gamma}/64"];
                };
              };
            };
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

        ${distro} = {
          module.name = distro;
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
              gateway6 = underlay6.provider;
              entries.web = {
                kind = "floating";
                addresses = [entry4 entry6];
              };
            };
            machines.alpha = {};
            machines.gamma.settings.endpoint = underlay.gamma;
          };
          roles.backend.machines = {
            alpha = {};
            beta = {};
          };
        };
      };
    };
  };

  nodes = let
    clusterNode = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 8192;
      };
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.tcpdump
        pkgs.curl
        pkgs.jq
        pkgs.conntrack-tools
      ];
      services.${distro}.images = [(busyboxImage pkgs) httpbinImage];
      systemd.tmpfiles.rules = lib.optionals (!k3s) [(fixtures.rke2ImageLink httpbinImage) (fixtures.rke2ImageLink (busyboxImage pkgs))];
    };
  in {
    alpha = {...}: {
      imports = [clusterNode];
      environment.etc."edge/workload.json".text = workload;
    };
    beta = {...}: {
      imports = [clusterNode];
    };
    gamma = {pkgs, ...}: {
      virtualisation = {
        cores = 1;
        memorySize = 1536;
      };
      environment.systemPackages = [pkgs.tcpdump pkgs.conntrack-tools pkgs.jq];
    };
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
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      environment.systemPackages = [pkgs.curl pkgs.jq pkgs.tcpdump pkgs.python3];
    };
  };

  testScript = ''
    import json
    import time

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    V4, V6 = "${vip4}", "${vip6}"
    C4, C6 = "${client4}", "${client6}"
    FAR4, FAR6 = "${far4}", "${far6}"
    ENTRY4, ENTRY6 = "${entry4}", "${entry6}"
    UNDERLAY = ${builtins.toJSON underlay}
    UNDERLAY6 = ${builtins.toJSON underlay6}
    MAC = ${builtins.toJSON mac}
    ALPHA_OUT = ${builtins.toJSON (carriers "alpha")}
    ANCHOR4 = "${anchor4}"
    BETA_TABLE = ${toString replyRule.table}
    TUNNEL, BETA_ON_TUNNEL = "${alphaTunnel}", "${betaOnTunnel}"
    BETA_TUNNEL, ALPHA_ON_TUNNEL, ALPHA_SELF = "${betaTunnel}", "${alphaOnTunnel}", "${alphaSelf}"
    URL4, URL6 = f"http://{V4}", f"http://[{V6}]"

    def vtysh_json(machine, command):
        return json.loads(machine.succeed(f"vtysh -c '{command} json'"))

    def established(machine, vrf):
        """(up, all) edge sessions of a BGP instance, both families."""
        out = vtysh_json(machine, f"show bgp {vrf} summary")
        peers = {}
        for family in ("ipv4Unicast", "ipv6Unicast"):
            peers.update({name: peer for name, peer in out.get(family, {}).get("peers", {}).items() if name.startswith(("10.250.", "fd00:250:"))})
        return sum(1 for peer in peers.values() if peer.get("state") == "Established"), len(peers)

    def anchor_paths(machine):
        """How many next hops a backend's route to the entry's anchor has."""
        return int(machine.succeed(f"ip -4 -j route show {ANCHOR4} | jq '[.[0].nexthops // [.[0] | select(.gateway != null or .dev != null)] | .[]] | length'").strip() or 0)

    def offered(manifest):
        """Offer one object to admission (a server-side dry run)."""
        alpha.succeed(f"cat > /tmp/offer.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
        return alpha.execute(f"{KUBECTL} apply --dry-run=server -f /tmp/offer.json 2>&1")

    def lb(name, pool, address, ranges):
        return {"apiVersion": "v1", "kind": "Service",
                "metadata": {"name": name, "namespace": "default", "labels": {"clan.lol/pool": pool}, "annotations": {"lbipam.cilium.io/ips": address}},
                "spec": {"type": "LoadBalancer", "selector": {"app": "web"}, "ports": [{"port": 81, "targetPort": 8080}],
                         "externalTrafficPolicy": "Local", "loadBalancerSourceRanges": ranges}}

    def provider_holder(name):
        """The provider routes the entry to `name` and takes an entry
        source from its MAC only."""
        provider.succeed(
            f"ip route replace {ENTRY4} via {UNDERLAY[name]} dev eth1 && ip -6 route replace {ENTRY6} via {UNDERLAY6[name]} dev eth1"
        )
        rules = (
            "table inet spoof\ndelete table inet spoof\ntable inet spoof {\n chain pre {\n  type filter hook prerouting priority -10; policy accept;\n"
            f'  iifname "eth1" ip saddr {ENTRY4} ether saddr != {MAC[name]} counter drop comment "spoofed entry"\n'
            f'  iifname "eth1" ip6 saddr {ENTRY6} ether saddr != {MAC[name]} counter drop comment "spoofed entry"\n }}\n}}\n'
        )
        provider.succeed(f"cat > /tmp/spoof.nft <<'EOF'\n{rules}EOF\nnft -f /tmp/spoof.nft")

    def requests(url, count, source, prefix=""):
        """`count` new connections: who answered, and how many failed."""
        out = provider.succeed(
            # one answer, one line (the server prints its JSON over several)
            f"for i in $(seq {count}); do ({prefix} curl -s -m 3 --interface {source} {url}/hostname || echo '{{\"hostname\":\"FAILED\"}}') | tr -d '\\n '; echo; done"
        )
        served = {}
        for line in out.splitlines():
            if line.strip():
                try:
                    name = json.loads(line).get("hostname", "?")
                except ValueError:
                    name = "FAILED"
                served[name] = served.get(name, 0) + 1
        return served

    def node_of(pod):
        return alpha.succeed(f"{KUBECTL} get pod {pod} -o jsonpath='{{.spec.nodeName}}'").strip()

    def by_node(served):
        return {("FAILED" if pod == "FAILED" else node_of(pod)): count for pod, count in served.items()}

    def loop_start(tag, url, source, seconds):
        """One request every 0.1 s for `seconds`, in the background."""
        provider.succeed(
            f"systemd-run --unit={tag} --setenv=PATH=/run/current-system/sw/bin sh -c 'end=$(( $(date +%s) + {seconds} )); while [ $(date +%s) -lt $end ]; do "
            f"if curl -s -m 1 -o /dev/null --interface {source} {url}/hostname; then echo \"$(date +%s.%N) ok\"; else echo \"$(date +%s.%N) fail\"; fi; sleep 0.1; done > /tmp/{tag}.log'"
        )

    def loop_result(tag):
        """(requests, failed, the longest run of failures in seconds)."""
        provider.wait_until_fails(f"systemctl is-active {tag}.service", timeout=120)
        rows = [line.split() for line in provider.succeed(f"cat /tmp/{tag}.log").splitlines() if line.strip()]
        failed = [float(when) for when, result in rows if result == "fail"]
        longest, start, last = 0.0, None, None
        for when, result in rows:
            if result == "fail":
                start = float(when) if start is None else start
                last = float(when)
                longest = max(longest, last - start + 1.0)
            else:
                start = None
        return len(rows), len(failed), round(longest, 1)

    def border_chain_off(machine, chain):
        """For a control: one chain of the border's table is emptied. The
        table stays, so the guard verifier does not lock the machine."""
        machine.succeed(f"nft flush chain inet edge {chain} && (clan-guard-digest record 2>/dev/null || true)")

    def border_table_back(machine):
        machine.succeed("systemctl reload-or-restart nftables.service")
        machine.wait_until_succeeds("nft list chain inet edge guard | grep 'border guard' >/dev/null", timeout=30)

    with state_dump_on_failure([alpha, beta, gamma, provider], extra=("vtysh -c 'show bgp vrf all summary' || true", "clan-source-filter hits || true")):
        with subtest("the provider, the cluster and the edge sessions come up"):
            provider.start()
            provider.wait_for_unit("multi-user.target")
            provider.succeed(
                f"ip addr add {C4}/32 dev lo && ip -6 addr add {C6}/128 dev lo nodad"
                # the second client: behind a hop of 1300 bytes
                " && ip netns add far && ip link add far0 mtu 1300 type veth peer name far1 mtu 1300 netns far"
                " && ip addr add 198.51.100.65/30 dev far0 && ip -6 addr add 2001:db8:7:1::1/64 dev far0 nodad && ip link set far0 up"
                f" && ip -n far addr add {FAR4}/32 dev lo && ip -n far -6 addr add {FAR6}/128 dev lo nodad && ip -n far link set lo up"
                " && ip -n far addr add 198.51.100.66/30 dev far1 && ip -n far -6 addr add 2001:db8:7:1::2/64 dev far1 nodad && ip -n far link set far1 up"
                " && ip -n far route add default via 198.51.100.65 && ip -n far -6 route add default via 2001:db8:7:1::1"
                f" && ip route add {FAR4}/32 via 198.51.100.66 && ip -6 route add {FAR6}/128 via 2001:db8:7:1::2"
            )
            start_all()
            alpha.wait_for_unit("${serverUnit}.service", timeout=900)
            alpha.wait_until_succeeds(f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} get ciliumloadbalancerippools public", timeout=600)
            print_versions(alpha, ["kernel", "${distro}", "cilium", "frr", "nftables"])
            alpha.succeed(f"{KUBECTL} apply -f /etc/edge/workload.json")
            alpha.wait_until_succeeds(f"test $({KUBECTL} get pods -l app=web --field-selector status.phase=Running --no-headers | wc -l) -eq 2", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} get svc web -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}' | grep -F {V4} >/dev/null", timeout=300)
            gamma.wait_for_unit("frr.service", timeout=300)
            for border in (alpha, gamma):
                up = seconds_until(border, "vtysh -c 'show bgp vrf edge summary json' | jq -e '[.ipv4Unicast.peers[], .ipv6Unicast.peers[]] | all(.state == \"Established\")'", limit=300)
                assert up is not None, f"{border.name}: the edge sessions did not come up: {established(border, 'vrf edge')}"
            observe("alpha: the VRF's sessions", alpha, "vtysh -c 'show bgp vrf edge summary'")
            observe("alpha: rules", alpha, "ip rule; ip -6 rule")
            # alpha holds the entry first
            alpha.succeed("edge-entry hold web")
            provider_holder("alpha")
            got = seconds_until(alpha, f"test $(ip -j route show vrf edge {V4} | jq '.[0].nexthops | length') -ge 2", limit=120)
            observe("alpha: the VRF's routes", alpha, "ip route show vrf edge; ip -6 route show vrf edge")
            observe("beta: the entry table", beta, f"ip route show table {BETA_TABLE}; ip -6 route show table {BETA_TABLE}; ip rule")
            assert got is not None, "alpha's VRF never held two paths to the entry address"
            print("EDGE_UP_OK")
            tuned = {alpha: ["up0"], beta: ["eth1"], gamma: ["up0"]}
            wrong = {}
            for machine, names in tuned.items():
                if machine.execute("systemctl is-active host-tuning-tuning-preempt.service")[0] != 0:
                    wrong[f"{machine.name}/preempt"] = "not active"
                for name in names:
                    unit = f"host-tuning-tuning-link-{name}.service"
                    # a oneshot that ran to the end and exited 0
                    code, state = machine.execute(f"systemctl show -P Result {unit}; systemctl show -P ExecMainStatus {unit}; systemctl show -P ExecMainExitTimestampMonotonic {unit}")
                    result, status, ended = (state.split() + ["", "", ""])[:3]
                    if (result, status) != ("success", "0") or ended == "0":
                        wrong[f"{machine.name}/{name}"] = f"result {result}, status {status}, ended {ended}"
            fact("HT30 every tuning unit ran on the borders and the backend", wrong == {}, f"did not run: {wrong}" if wrong else "all ran")

        with subtest("DP-F23: an entry address spreads over every backend, the client's address is kept, a flow stays on one backend"):
            provider.wait_until_succeeds(f"curl -s -m 3 --interface {C4} {URL4}/hostname", timeout=120)
            provider.wait_until_succeeds(f"curl -s -m 3 --interface {C6} {URL6}/hostname", timeout=120)
            for label, url, source in (("v4", URL4, C4), ("v6", URL6, C6)):
                served = by_node(requests(url, 40, source))
                fact(f"E01 {label}: both backends serve the entry, the border's own pod too", served.get("alpha", 0) >= 4 and served.get("beta", 0) >= 4 and "FAILED" not in served, f"{served}")
                origin = json.loads(provider.succeed(f"curl -s -m 3 --interface {source} {url}/ip"))["origin"]
                fact(f"E02 {label}: the backend sees the client's address", origin.split(",")[0].strip() == source, f"origin {origin!r}, client {source}")
                same = provider.succeed(f"curl -s -m 10 --interface {source} " + " ".join([f"{url}/hostname"] * 12))
                names = {json.loads(part + "}")["hostname"] for part in same.replace("\n", "").split("}") if part.strip()}
                fact(f"E03 {label}: twelve requests on one connection stay on one backend", len(names) == 1, f"{names}")
            print("EDGE_SPREAD_OK")

        with subtest("DP-K29: a public pool is no fabric space"):
            held = {machine.name: machine.succeed(f"ip -4 route show table main root {ENTRY4}; ip -6 route show table main root {ENTRY6}").strip() for machine in (alpha, beta)}
            verdict("E80 no fabric member's main table holds a route inside the public pool", all(routes == "" for routes in held.values()), f"{held}")
            vrf = alpha.succeed(f"ip -4 route show vrf edge root {ENTRY4}; ip -6 route show vrf edge root {ENTRY6}").strip()
            control("E80 the holder's VRF holds the public pool's routes", vrf != "", vrf)
            public = "${spare4}"
            code, out = offered(lb("steal-public", "${distro}-fabric", public, ["192.168.77.2/32"]))
            verdict("E81 a Service of the fabric pool that asks for a public address is refused", code != 0 and "must lie in the pool" in out, out.strip()[:200])
            code, out = offered(lb("public-ok", "public", public, ["0.0.0.0/0"]))
            control("E81 a Service of the public pool that asks for that address is admitted", code == 0, out.strip()[:200])
            print("EDGE_POOLS_OK")

        with subtest("DP-F24: replies leave by the holder, never by a backend's own uplink"):
            before = drops(provider, "inet spoof", "spoofed entry")
            served = by_node(requests(URL4, 30, C4))
            leaked = drops(provider, "inet spoof", "spoofed entry") - before
            verdict("E10 no reply from an entry address leaves a backend's own uplink", leaked == 0 and "FAILED" not in served, f"the provider dropped {leaked} spoofed packets; {served}")
            # the attack is real: without its reply rule beta answers by its uplink
            beta.succeed(f"ip rule del pref 950 from {ENTRY4} lookup {BETA_TABLE}")
            served = by_node(requests(URL4, 30, C4))
            leaked = drops(provider, "inet spoof", "spoofed entry") - before
            beta.succeed(f"ip rule add pref 950 from {ENTRY4} lookup {BETA_TABLE}")
            control("E10 without the reply rule a backend's replies leave by its uplink and the provider drops them", leaked > 0 and served.get("FAILED", 0) > 0, f"dropped {leaked}; {served}")
            provider.wait_until_succeeds(f"test $(for i in $(seq 10); do curl -s -m 2 -o /dev/null -w '%{{http_code}}\\n' --interface {C4} {URL4}/hostname; done | grep -c 200) -eq 10", timeout=60)
            print("EDGE_REPLY_PATH_OK")

        with subtest("DP-F25: an entry address nobody serves is refused at once"):
            code, out = provider.execute(f"curl -s -m 5 -o /dev/null -w '%{{time_total}}' --interface {C4} http://${unused4}/")
            took = float(out.strip() or 5)
            fact("E20 an unused entry address is refused within a second", code != 0 and took < 1.0, f"curl exit {code} after {took} s")
            print("EDGE_UNUSED_OK")

        with subtest("DP-S6: an inside source on the uplink for an entry is dropped at the border"):
            pod4 = alpha.succeed(f"{KUBECTL} get pods -l app=web --field-selector spec.nodeName=beta -o jsonpath='{{.items[0].status.podIP}}'").strip()
            forged = {"a pod": pod4, "a member": "192.168.77.2", "a tunnel address": "10.250.9.9"}

            def forged_round(tag):
                """SYNs from inside sources, sent by the provider: how
                many leave the border toward a backend."""
                links = ["up0", *ALPHA_OUT]
                for index, link in enumerate(links):
                    alpha.succeed(f"rm -f /tmp/{tag}-{index}; systemd-run --unit={tag}-{index} $(command -v tcpdump) -pUnli {link} -w /tmp/{tag}-{index} 'tcp[tcpflags] & tcp-syn != 0 and dst host {V4} and ({' or '.join('src host ' + source for source in forged.values())})'")
                alpha.succeed("sleep 2")
                for source in forged.values():
                    provider.succeed(f"ip addr add {source}/32 dev lo")
                    provider.execute(f"for i in 1 2 3; do curl -s -m 2 -o /dev/null --interface {source} {URL4}/hostname; done")
                    provider.succeed(f"ip addr del {source}/32 dev lo")
                alpha.succeed("sleep 2")
                counts = []
                for index, _ in enumerate(links):
                    alpha.succeed(f"systemctl stop {tag}-{index}")
                    counts.append(int(alpha.succeed(f"tcpdump -nr /tmp/{tag}-{index} 2>/dev/null | wc -l").strip()))
                # (arrived on the uplink, left toward a backend)
                return counts[0], sum(counts[1:])

            before = drops(alpha, "inet edge", "border guard")
            arrived, left = forged_round("forged")
            dropped = drops(alpha, "inet edge", "border guard") - before
            # The captures judge: the SYNs arrived and none went on. The
            # guard's counter is a note (a reload of the table resets it);
            # that the guard is what stops them is the control's proof.
            verdict("E30 a forged pod, member or tunnel source reaches no backend", left == 0 and arrived >= 3, f"{arrived} SYNs arrived on the uplink, {left} left the border; the guard counted {dropped}")
            border_chain_off(alpha, "guard")
            arrived, left = forged_round("forged-open")
            border_table_back(alpha)
            control("E30 without the border guard the forged SYNs go on to a backend", left >= 1, f"{arrived} SYNs arrived, {left} left the border")
            served = by_node(requests(URL4, 10, C4))
            fact("E31 the real client is served after the guard is back", "FAILED" not in served, f"{served}")
            print("EDGE_BORDER_GUARD_OK")

        with subtest("DP-F26: the uplink opens no connection to a tunnel address"):
            def uplink_round(tag):
                """Pings and SYNs from an outside source (the provider's
                client) to beta's tunnel address and to the backend end of
                alpha's self link: how many arrive at each."""
                beta.succeed(f"rm -f /tmp/{tag}-b; systemd-run --unit={tag}-b $(command -v tcpdump) -pUnli {BETA_TUNNEL} -w /tmp/{tag}-b 'src host {C4}'")
                alpha.succeed(f"rm -f /tmp/{tag}-a; systemd-run --unit={tag}-a $(command -v tcpdump) -pUnli ei-self -w /tmp/{tag}-a 'src host {C4}'")
                alpha.succeed("sleep 2")
                for target in (BETA_ON_TUNNEL, ALPHA_SELF):
                    provider.execute(
                        f"ping -c 2 -W 1 -I {C4} {target}; curl -s -m 2 -o /dev/null --interface {C4} http://{target}:22/;"
                        f" curl -sk -m 2 -o /dev/null --interface {C4} https://{target}:10250/"
                    )
                alpha.succeed("sleep 2")
                beta.succeed(f"systemctl stop {tag}-b")
                alpha.succeed(f"systemctl stop {tag}-a")
                at_beta = int(beta.succeed(f"tcpdump -nr /tmp/{tag}-b 2>/dev/null | wc -l").strip())
                at_self = int(alpha.succeed(f"tcpdump -nr /tmp/{tag}-a 2>/dev/null | wc -l").strip())
                return at_beta, at_self

            # the provider (or any neighbour on the uplink) routes the
            # tunnel pool to the border
            provider.succeed(f"ip route replace 10.250.0.0/16 via {UNDERLAY['alpha']} dev eth1")
            try:
                at_beta, at_self = uplink_round("uplink")
                verdict("E32 a packet from the uplink side reaches no backend's tunnel address and not the border's self link", at_beta == 0 and at_self == 0, f"beta's tunnel link saw {at_beta}, alpha's self link {at_self}")
                # the attack is real: with the whole tunnel pool steered into
                # the VRF and new connections let through, the packets arrive
                alpha.succeed("ip rule add pref 50 iif up0 to 10.250.0.0/16 lookup 4300")
                border_chain_off(alpha, "uplink-new")
                at_beta, at_self = uplink_round("uplink-open")
                alpha.succeed("ip rule del pref 50 iif up0 to 10.250.0.0/16 lookup 4300")
                border_table_back(alpha)
                control("E32 with the whole tunnel pool steered and new connections let through, the provider's packets reach both", at_beta >= 1 and at_self >= 1, f"beta's tunnel link saw {at_beta}, alpha's self link {at_self}")
            finally:
                provider.succeed(f"ip route del 10.250.0.0/16 via {UNDERLAY['alpha']} dev eth1")
            provider.wait_until_succeeds(f"curl -s -m 3 --interface {C4} {URL4}/hostname", timeout=60)
            print("EDGE_UPLINK_TUNNEL_OK")

        with subtest("DP-F26: a border that sends something else into an edge tunnel reaches no unlabelled pod, no node port and no fabric address"):
            alpha.succeed(
                f"{KUBECTL} run plain --image=${fixtures.httpbinImageRef} --restart=Never "
                "--overrides='{\"spec\":{\"nodeName\":\"beta\"}}'"
            )
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/plain --timeout=60s", timeout=300)
            plain4 = alpha.succeed(f"{KUBECTL} get pod plain -o jsonpath='{{.status.podIP}}'").strip()
            web4 = alpha.succeed(f"{KUBECTL} get pods -l app=web --field-selector spec.nodeName=beta -o jsonpath='{{.items[0].status.podIP}}'").strip()
            # a border that is taken over widens what its own end of the
            # tunnel may send
            peer = alpha.succeed(f"wg show {TUNNEL} peers").strip()
            allowed = alpha.succeed(f"wg show {TUNNEL} allowed-ips | cut -f2-").strip().replace(" ", ",")
            alpha.succeed(f"wg set {TUNNEL} peer {peer} allowed-ips 0.0.0.0/0,::/0")
            # and drops its own fabric guard, which keeps fabric addresses
            # off a link outside the fabric: what stops it must be beta
            alpha.succeed("nft flush chain inet routed-fabric-mesh egress && (clan-guard-digest record 2>/dev/null || true)")

            def through_tunnel(address, port, scheme="http"):
                """A request of the border itself, sent into the tunnel: (answered, curl's exit code)."""
                # rule 40 comes before the backend's rule 940 (inside
                # ranges stay on the main table) and the VRF's own rule
                alpha.succeed(f"ip route replace {address}/32 via {BETA_ON_TUNNEL} dev {TUNNEL} src {ALPHA_ON_TUNNEL} table 4300; ip rule add pref 40 to {address}/32 lookup 4300")
                code = alpha.execute(f"curl -sk -m 3 -o /dev/null --interface {TUNNEL} {scheme}://{address}:{port}/")[0]
                # every copy: a rule left here would send the border's own
                # traffic to beta into the tunnel for the rest of the suite
                alpha.succeed(f"while ip rule del pref 40 to {address}/32 lookup 4300 2>/dev/null; do :; done; ip route del {address}/32 table 4300 2>/dev/null; true")
                # 7: refused or unreachable, 28: no answer in time
                return code not in (7, 28), code

            # beta's end of the tunnel sees every probe of the border: a
            # refused probe was refused at beta, not lost on the way
            beta.succeed(
                f"rm -f /tmp/probe; systemd-run --unit=probe $(command -v tcpdump) -pUnli {BETA_TUNNEL} -w /tmp/probe"
                f" 'src host {ALPHA_ON_TUNNEL} and ((tcp and (dst port 8080 or dst port 10250)) or (icmp and dst host 192.168.77.2))'"
            )
            alpha.succeed("sleep 2")
            try:
                # what the tunnel is for: a client's request for the entry
                # address, which the border sends through it to beta
                through = by_node(requests(URL4, 30, C4)).get("beta", 0)
                control("E70 the tunnel carries a client's request for the entry address to the backend", through >= 1, f"{through} of 30 requests served by beta")
                answered, code = through_tunnel(web4, 8080)
                verdict("E73 the border reaches no pod by its own address through the tunnel, also one labelled for the outside", not answered, f"curl exit {code}")
                answered, code = through_tunnel(plain4, 8080)
                verdict("E70 the border reaches no unlabelled pod through the tunnel", not answered, f"curl exit {code}")
                kubelet = [through_tunnel(BETA_ON_TUNNEL, 10250, "https"), through_tunnel("192.168.77.2", 10250, "https")]
                verdict("E71 the border reaches no node port, on the tunnel address or the fabric address", not any(answered for answered, _ in kubelet), f"{kubelet}")
                verdict("E72 the border reaches no fabric address through the tunnel", alpha.execute(f"ip route replace 192.168.77.2/32 via {BETA_ON_TUNNEL} dev {TUNNEL} src {ALPHA_ON_TUNNEL} table 4300; ip rule add pref 40 to 192.168.77.2/32 lookup 4300; ping -c 2 -W 2 -I {TUNNEL} 192.168.77.2; code=$?; while ip rule del pref 40 to 192.168.77.2/32 lookup 4300 2>/dev/null; do :; done; ip route del 192.168.77.2/32 table 4300 2>/dev/null; exit $code")[0] != 0)
                # the probes leave no rule behind
                alpha.succeed("while ip rule del pref 40 2>/dev/null; do :; done")
                assert alpha.succeed("ip rule show pref 40").strip() == "", alpha.succeed("ip rule show pref 40")
                control("E71/E72/E73 the tunnel itself carries the border's own packets: the backend's tunnel address answers a ping", alpha.execute(f"ping -c 2 -W 2 -I {TUNNEL} {BETA_ON_TUNNEL}")[0] == 0)
                alpha.succeed("sleep 1")
                beta.succeed("systemctl stop probe")
                seen = beta.succeed("tcpdump -nr /tmp/probe 2>/dev/null").splitlines()
                entered = {
                    "web pod": sum(1 for line in seen if f"> {web4}.8080:" in line),
                    "plain pod": sum(1 for line in seen if f"> {plain4}.8080:" in line),
                    "tunnel address port": sum(1 for line in seen if f"> {BETA_ON_TUNNEL}.10250:" in line),
                    "fabric address port": sum(1 for line in seen if "> 192.168.77.2.10250:" in line),
                    "fabric address ping": sum(1 for line in seen if "> 192.168.77.2: ICMP" in line),
                }
                control("E70/E71/E72/E73 every probe of the border entered the tunnel: beta's tunnel link saw each one", all(count >= 1 for count in entered.values()), f"{entered}")
            finally:
                alpha.succeed(f"wg set {TUNNEL} peer {peer} allowed-ips {allowed}")
                border_table_back(alpha)
                alpha.wait_until_succeeds("nft list chain inet routed-fabric-mesh egress | grep 'outside the fabric' >/dev/null", timeout=30)
                alpha.succeed(f"{KUBECTL} delete pod plain --wait=false")
            provider.wait_until_succeeds(f"curl -s -m 3 --interface {C4} {URL4}/hostname", timeout=60)
            print("EDGE_TUNNEL_OK")

        with subtest("DP-F27: the border holds no state for entry traffic"):
            def tracked(machine):
                return int(machine.succeed(f"conntrack -L 2>/dev/null | grep -c -F 'dst={V4} ' || true").strip())

            requests(URL4, 60, C4)
            held = tracked(alpha)
            verdict("E40 sixty connections to an entry leave no connection entry on the border", held == 0, f"{held} entries for {V4}")
            border_chain_off(alpha, "untracked")
            requests(URL4, 60, C4)
            held = tracked(alpha)
            border_table_back(alpha)
            control("E40 without the rule the border tracks every connection", held >= 30, f"{held} entries for {V4}")
            alpha.succeed("conntrack -D -d ${vip4} >/dev/null 2>&1 || true")
            provider.wait_until_succeeds(f"curl -s -m 3 --interface {C4} {URL4}/hostname", timeout=60)
            print("EDGE_STATELESS_OK")

        with subtest("DP-F28: a client behind a 1300 byte hop downloads from an entry, both families"):
            for label, url, source in (("v4", URL4, FAR4), ("v6", URL6, FAR6)):
                sizes = provider.succeed(
                    f"for i in $(seq 9); do ip netns exec far curl -s -m 10 -o /dev/null -w '%{{size_download}}\\n' --interface {source} {url}/bytes/100000 || echo 0; done"
                ).split()
                fact(f"E50 {label}: nine downloads of 100 kB through a 1300 byte hop complete", sizes.count("100000") == 9, f"{sizes}")
            clamped = alpha.succeed("nft list chain inet edge clamp | grep -c 'counter packets [1-9]' || true").strip()
            fact("E51 the border clamped the segment size of those connections", int(clamped) >= 2, f"{clamped} clamp rules counted packets")
            observe("without the clamp (the gap it closes; IPv4 behind Cilium gets no 'fragmentation needed')", provider, f"nsenter --net=/run/netns/far true; ip netns exec far curl -s -m 5 -o /dev/null -w '%{{size_download}}\\n' --interface {FAR4} {URL4}/bytes/100000")
            print("EDGE_SMALL_HOP_OK")

        with subtest("DP-F24: a staged entry draws no replies; the entry moves to another border with few failed requests"):
            # Cilium looks the reply's route up without ports, so one backend
            # sends all replies to one client by one border: with a single
            # client two backends miss the wrong border in 1 run of 4
            clients = [f"198.51.100.{n}" for n in range(100, 116)]
            provider.succeed(" && ".join(f"ip addr add {client}/32 dev lo" for client in clients))

            def reply_round():
                """Four requests from each of 16 clients, the clients side by
                side: (the provider's drops of replies from the wrong border,
                the requests that failed)."""
                before = drops(provider, "inet spoof", "spoofed entry")
                codes = provider.succeed(
                    f"for c in {' '.join(clients)}; do (for i in 1 2 3 4; do curl -s -m 3 -o /dev/null -w '%{{http_code}}\\n' --interface $c {URL4}/hostname || true; done) & done; wait"
                ).split()
                assert len(codes) == 64, f"{len(codes)} answers for 64 requests: {codes}"
                return drops(provider, "inet spoof", "spoofed entry") - before, sum(code != "200" for code in codes)

            # the new holder stages the entry while the provider still
            # routes it to alpha: beta learns it, with the longer path
            gamma.succeed("edge-entry stage web")
            beta.wait_until_succeeds(f"vtysh -c 'show ip bgp {ANCHOR4}/32 json' | jq -e '(.paths | length) >= 2'", timeout=60)
            leaked, failed = reply_round()
            nexthops = anchor_paths(beta)
            verdict("E14 a border that stages the entry draws no reply while the holder holds it", leaked == 0 and failed == 0 and nexthops == 1, f"the provider dropped {leaked} replies, {failed} requests failed; beta's route to the anchor has {nexthops} next hop(s)")
            # the attack is real: held plainly on both, the backends spread
            # the replies over both borders and the provider drops some
            gamma.succeed("edge-entry hold web")
            beta.wait_until_succeeds(f"test $(ip -4 -j route show {ANCHOR4} | jq '.[0].nexthops | length') -eq 2", timeout=60)
            leaked, failed = reply_round()
            control("E14 held plainly on both borders, the backends send replies to both and the provider drops those of the wrong one", leaked > 0, f"the provider dropped {leaked} replies, {failed} requests failed")
            gamma.succeed("edge-entry stage web")
            beta.wait_until_succeeds(f"test $(ip -4 -j route show {ANCHOR4} | jq '[.[0].nexthops // [.[0]] | .[]] | length') -eq 1", timeout=60)
            provider.wait_until_succeeds(f"test $(for i in $(seq 10); do curl -s -m 2 -o /dev/null -w '%{{http_code}}\\n' --interface {C4} {URL4}/hostname; done | grep -c 200) -eq 10", timeout=60)
            # the move, as the decider makes it: staged, the provider
            # switches, held, the old holder releases
            loop_start("move", URL4, C4, 30)
            time.sleep(8)
            provider_holder("gamma")
            gamma.succeed("edge-entry hold web")
            alpha.succeed("edge-entry release web")
            total, failed, longest = loop_result("move")
            fact("E11 a moving entry loses at most a few requests", total >= 60 and failed <= 15 and longest <= 5.0, f"{failed} of {total} failed, the longest gap {longest} s")
            before = drops(provider, "inet spoof", "spoofed entry")
            served = by_node(requests(URL4, 40, C4))
            leaked = drops(provider, "inet spoof", "spoofed entry") - before
            if served.get("beta", 0) < 4:
                observe("E12: beta's way to alpha's fabric address", beta, "ip route get 192.168.77.1; ip -6 route get fd77::1; ip rule; clan-source-filter hits | grep -vE ' 0( |$)'; nft list ruleset | grep -E 'drop|reject' | grep -E 'counter packets [1-9]'; curl -sk -m 3 -o /dev/null -w '%{http_code}' https://192.168.77.1:6443/readyz; echo")
                observe("E12: alpha's way back to beta", alpha, "ip route get 192.168.77.2; ip rule; clan-source-filter hits | grep -vE ' 0( |$)'; nft list ruleset | grep -E 'drop|reject' | grep -E 'counter packets [1-9]'")
                observe("E12: gamma's paths for the entry", gamma, f"vtysh -c 'show bgp vrf edge ipv4 unicast {ENTRY4}'")
                observe("E12: beta's edge sessions and what beta sends", beta, "vtysh -c 'show bgp summary'; vtysh -c 'show bgp ipv4 unicast " + ENTRY4 + "'; vtysh -c 'show bgp ipv4 unicast neighbors ::1 routes'")
                observe("E12: what beta's Cilium advertises, and the web pods", alpha, f"{KUBECTL} get pods -l app=web -o wide; {KUBECTL} -n kube-system exec $({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=beta -o name) -c cilium-agent -- cilium-dbg bgp routes advertised ipv4 unicast 2>&1 | head -n 20")
            fact("E12 behind the new holder both backends serve and every reply leaves by it", served.get("alpha", 0) >= 4 and served.get("beta", 0) >= 4 and "FAILED" not in served and leaked == 0, f"{served}; the provider dropped {leaked}")
            status = alpha.succeed("edge-entry status web").strip() + "; " + gamma.succeed("edge-entry status web").strip()
            fact("E13 one border holds the entry", status == "web released; web held", status)
            print("EDGE_MOVE_OK")

        with subtest("DP-F29: a backend that dies gets no new connections within the BFD bound"):
            # the holder's path count for the entry, every 0.1 s
            gamma.succeed(
                "systemd-run --unit=paths --setenv=PATH=/run/current-system/sw/bin sh -c 'end=$(( $(date +%s) + 30 )); while [ $(date +%s) -lt $end ]; do "
                f"echo \"$(date +%s.%N) $(ip -4 -j route show vrf edge {V4} | jq \"[.[0].nexthops // [.[0] | select(.dev != null)] | .[]] | length\")\"; sleep 0.1; done > /tmp/paths.log'"
            )
            loop_start("cut", URL4, C4, 30)
            time.sleep(8)
            # each machine's own clock, just before the cut
            cut_gamma = float(gamma.succeed("date +%s.%N"))
            cut_provider = float(provider.succeed("date +%s.%N"))
            beta.crash()
            total, failed, longest = loop_result("cut")
            gamma.wait_until_fails("systemctl is-active paths.service", timeout=60)
            counts = [(float(when), int(count or 0)) for when, count in ((line.split() + ["0"])[:2] for line in gamma.succeed("cat /tmp/paths.log").splitlines() if line.strip())]
            before = [count for when, count in counts if when < cut_gamma]
            one = next((when - cut_gamma for when, count in counts if when >= cut_gamma and count == 1), None)
            verdict("E60 the holder's path count for the entry drops to one within three seconds of the cut", one is not None and one <= 3.0, f"one path after {None if one is None else round(one, 1)} s")
            control("E60 before the cut the holder spread the entry over two paths", before[-5:] != [] and all(count == 2 for count in before[-5:]), f"the last counts before the cut: {before[-5:]}")
            rows = [line.split() for line in provider.succeed("cat /tmp/cut.log").splitlines() if line.strip()]
            fails = [float(when) for when, result in rows if result == "fail" and float(when) >= cut_provider]
            window = round(fails[-1] - cut_provider, 1) if fails else 0.0
            after = [result for when, result in rows if float(when) > cut_provider + 4.0]
            fact("E62 after a hard cut of a backend the last failed request ends within four seconds (three and one request's timeout), every later one is served", total >= 60 and window <= 4.0 and after != [] and all(result == "ok" for result in after), f"{failed} of {total} failed, the last {window} s after the cut (the longest run {longest} s); {len(after)} requests later")
            served = requests(URL4, 20, C4)
            fact("E61 the other backend serves every connection afterwards", "FAILED" not in served and len(served) == 1, f"{served}")
            print("EDGE_BACKEND_CUT_OK")

        hostile_finish()
    print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] "${distro}-edge")}_OK")
  '';
}
