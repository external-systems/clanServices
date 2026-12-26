# floating-ip-ingress: the servers of a cluster move an entry machine's
# addresses to one of themselves and back (specs/floating-ip.md §11;
# D216, D217, D219).
#
#   gate                the entry machine, the primary: no node, no token
#   alpha, beta, gamma  k3s servers, cold standbys and candidates
#   provider            a cloud: networks, and the mock of its API, which
#                       moves the routes of a floating IPv4 and a /64
#   client              somewhere on the internet
{lib, ...}: let
  number = {
    alpha = 11;
    beta = 12;
    gamma = 13;
  };
  servers = builtins.attrNames number;
  cloud = import ../../../ingress/tests/vm/cloud.nix {
    inherit lib;
    nodes = number;
    entries.gate = 21;
  };
  inherit (cloud) public4 public6 private4 names;
  host = number // {gate = 21;};
  target = lib.mapAttrs (_: n: toString (100 + n)) host;
  float4 = "203.0.113.50";
  float6 = "2001:db8:f::50";
  net6 = "2001:db8:f::/64";
  api = "198.51.100.1";
  mockPort = 8090;
  metadata4 = "169.254.169.254";
  mock = ../../floating_ip/mock_api.py;

  certs = pkgs:
    pkgs.runCommand "floating-ip-ingress-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/wild.crt -keyout $out/wild.key -subj "/CN=wild" -addext "subjectAltName=DNS:*.k8s.test"
    '';
  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami];
      config.Entrypoint = ["/bin/whoami"];
    };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          selector.matchLabels.app = "app";
          template = {
            metadata.labels.app = "app";
            spec = {
              tolerations = [{operator = "Exists";}];
              containers = [
                {
                  name = "whoami";
                  image = "whoami:test";
                  imagePullPolicy = "Never";
                  args = ["--port" "8080"];
                }
              ];
            };
          };
        };
      }
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          selector.app = "app";
          ipFamilyPolicy = "RequireDualStack";
          ports = [{port = 8080;}];
        };
      }
      {
        apiVersion = "gateway.networking.k8s.io/v1";
        kind = "HTTPRoute";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          parentRefs = [
            {
              name = "ingress-front";
              sectionName = "wild";
            }
          ];
          hostnames = ["app.k8s.test"];
          rules = [
            {
              backendRefs = [
                {
                  name = "app";
                  port = 8080;
                }
              ];
            }
          ];
        };
      }
    ];
  };
  mockState = builtins.toJSON {
    token = "test-token";
    robot_user = "unused";
    robot_password = "unused";
    servers =
      lib.mapAttrs' (name: id:
        lib.nameValuePair id {
          inherit name;
          ip = public4.${name};
          route_via = public4.${name};
        })
      target;
    floating_ips = {
      "1" = {
        name = "front4";
        ip = float4;
        type = "ipv4";
        server = lib.toInt target.gate;
      };
      "2" = {
        name = "front6";
        ip = net6;
        type = "ipv6";
        server = lib.toInt target.gate;
      };
    };
    route_hook = "/etc/mock/route-hook {ip} {via}";
  };
in {
  name = "floating-ip-ingress";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      meta.domain = "test.clan";
      machines = lib.genAttrs (names ++ ["client" "provider"]) (_: {});
      instances = {
        inherit (cloud.instances) net cloud;
        prod = {
          module.name = "k3s";
          module.input = "self";
          roles.server = {
            settings = {
              network.site = "cloud";
              cilium.id = 1;
            };
            machines = {
              alpha.settings.clusterInit = true;
              beta = {};
              gamma = {};
            };
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles.entry = {
            settings = {
              cluster = "prod";
              scope.namespaces = ["web"];
              addresses = {
                ipv4 = [float4];
                ipv6 = [float6];
              };
              certificates.default = "var";
              # `ingress-standby` has it
              crowdsec.enable = false;
              gateway.listeners.wild = {
                hostname = "*.k8s.test";
                secret = "wild-tls";
              };
            };
            machines = {gate = {};} // lib.genAttrs servers (_: {settings.standby = true;});
          };
        };
        mover = {
          module.name = "floating-ip";
          module.input = "self";
          roles = {
            primary.machines.gate.settings.target = target.gate;
            candidate = {
              settings = {
                ingress = ["front"];
                # ten minutes in production
                return.after = 30;
                provider = {
                  kind = "hcloud";
                  endpoint = "http://${api}:${toString mockPort}/v1";
                  # a made-up token of the mock, no secret
                  credentials.token = "/etc/floating-ip-test/token";
                };
              };
              machines = lib.genAttrs servers (_: {});
            };
          };
        };
      };
    };
  };

  nodes = let
    server = {pkgs, ...}: {
      services.k3s.images = [(whoamiImage pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.jq pkgs.curl pkgs.iptables];
        etc = {
          certs.source = certs pkgs;
          "workload.json".text = workload;
          "floating-ip-test/token".text = "test-token";
        };
      };
    };
  in
    lib.genAttrs servers (_: server)
    // {
      gate = {pkgs, ...}: {
        virtualisation.vlans = [1 2];
        systemd.services.floating = {
          description = "The floating addresses, which this machine always has";
          wantedBy = ["multi-user.target"];
          path = [pkgs.iproute2];
          script = ''
            ip addr replace ${float4}/32 dev lo
            ip -6 addr replace ${float6}/128 dev lo nodad preferred_lft 0
          '';
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
        };
      };
      provider = {pkgs, ...}: {
        imports = [cloud.provider];
        environment = {
          systemPackages = [pkgs.curl pkgs.jq];
          etc = {
            "mock/state.json".text = mockState;
            "mock/route-hook".source = lib.getExe (pkgs.writeShellApplication {
              name = "route-hook";
              runtimeInputs = [pkgs.iproute2];
              text = ''
                case "$1" in
                  *:*) ip -6 route replace "$1" via "fe80::''${2##*.}" dev eth1 ;;
                  *) ip route replace "$1" via "$2" dev eth1 onlink ;;
                esac
              '';
            });
          };
        };
        systemd.services = {
          mock-provider = {
            description = "The mock of the provider's API";
            wantedBy = ["multi-user.target"];
            after = ["stand-in-net.service"];
            path = [pkgs.iproute2];
            preStart = ''
              ip addr replace ${metadata4}/32 dev lo
              /etc/mock/route-hook ${float4}/32 ${public4.gate}
              /etc/mock/route-hook ${net6} ${public4.gate}
            '';
            serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${mock} ${toString mockPort} /etc/mock/state.json";
          };
          mock-metadata = {
            description = "The mock of the provider's metadata service";
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${mock} 80 /etc/mock/state.json";
          };
        };
      };
      client = {pkgs, ...}: {
        imports = [cloud.client];
        environment.etc.certs.source = certs pkgs;
      };
    };

  testScript = ''
    import json
    import time

    F4, F6 = "${float4}", "${float6}"
    NAME = {${lib.concatStringsSep ", " (lib.mapAttrsToList (name: id: "${id}: \"${name}\"") target)}}
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"
    UNIT = "floating-ip-mover"
    servers = {"alpha": alpha, "beta": beta, "gamma": gamma}
    dead = set()


    def up():
        return {n: m for n, m in servers.items() if n not in dead}


    def kubectl(args):
        return next(iter(up().values())).succeed(f"{KUBECTL} {args}")


    def lock():
        for machine in up().values():
            code, out = machine.execute(f"{KUBECTL} --request-timeout=4s -n kube-system get configmap floating-ip-mover -o json")
            if code == 0:
                return json.loads(out).get("data") or {}
        return {}


    def vote(name):
        return kubectl(f"-n kube-system get configmap floating-ip-mover-vote-{name} -o jsonpath={{.data.primary}}")


    def moves():
        """[(address, server)], as the provider did them."""
        return [(m["ip"], NAME[m["server"]]) for m in json.loads(provider.succeed("curl -s http://127.0.0.1:${toString mockPort}/_log"))["moves"]]


    def serving():
        return sorted(n for n, m in up().items() if m.succeed("ingress-standby status front").strip() == "active")


    def ask(address, extra=""):
        at = f"[{address}]" if ":" in address else address
        return client.execute(f"curl -sf --connect-timeout 1 --max-time 3 --cacert /etc/certs/wild.crt --resolve app.k8s.test:443:{at} {extra} https://app.k8s.test/")[0]


    def both(limit):
        """Seconds until both addresses answer, or None."""
        started = time.monotonic()
        while time.monotonic() - started < limit:
            if ask(F4) == 0 and ask(F6) == 0:
                return round(time.monotonic() - started, 1)
        return None


    def settled(where, limit=60):
        """The lock, the provider and the standbys agree on `where`."""
        started = time.monotonic()
        want = [] if where == "gate" else [where]
        while time.monotonic() - started < limit:
            last = dict(moves())
            if lock().get("placedOn") == where and serving() == want and (not last or set(last.values()) == {where}):
                return True
            time.sleep(1)
        return False


    def loop_start(tag):
        client.succeed(f"systemd-run --unit={tag} --setenv=PATH=/run/current-system/sw/bin sh -c 'while true; do curl -s -o /dev/null --connect-timeout 1 --max-time 2 --cacert /etc/certs/wild.crt --resolve app.k8s.test:443:{F4} https://app.k8s.test/; echo \"$(date +%s.%N) $?\"; sleep 0.1; done > /tmp/{tag}.log'")


    def loop_stop(tag):
        """(requests, the failed ones, the longest time without an answer)."""
        client.succeed(f"systemctl stop {tag}.service")
        rows = [line.split() for line in client.succeed(f"cat /tmp/{tag}.log").splitlines()]
        good = [float(when) for when, code in rows if code == "0"]
        print(f"MEASURED {tag}: failed (time, curl's code): {[(when[-18:-6], code) for when, code in rows if code != '0']}")
        gap = max((b - a for a, b in zip(good, good[1:])), default=0.0)
        return len(rows), sum(1 for _, code in rows if code != "0"), round(gap, 1)


    start_all()
    for machine, unit in [(provider, "mock-provider"), (provider, "mock-metadata"), (client, "stand-in-net")]:
        machine.wait_for_unit(f"{unit}.service")
    alpha.wait_until_succeeds(f"{KUBECTL} get node | grep -c ' Ready' | grep -x 3", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} get gateway -n web ingress-front", timeout=300)
    alpha.succeed(f"{KUBECTL} create secret tls -n web wild-tls --cert /etc/certs/wild.crt --key /etc/certs/wild.key")
    alpha.succeed(f"{KUBECTL} apply -f /etc/workload.json")
    alpha.succeed(f"{KUBECTL} rollout status -n web daemonset/app --timeout=300s")

    with state_dump_on_failure([alpha, beta, gamma], extra=[f"journalctl -u {UNIT} --no-pager | tail -n 60"]):
        with subtest("the primary is well"):
            fact("FI01 the entry machine keeps the addresses, and nothing else serves", both(120) is not None and settled("gate", 120) and moves() == [], f"{lock()} {moves()}")
            fact("FI01 it has no part of the mover", gate.execute("ls /etc/systemd/system | grep floating-ip")[0] != 0, "")

        with subtest("votes"):
            node = "KUBECONFIG=/var/lib/rancher/k3s/agent/kubelet.kubeconfig kubectl -n kube-system"
            copy = lambda name: alpha.execute(f"set -o pipefail; {node} get configmap floating-ip-mover-vote-{name} -o json | {node} replace -f - 2>&1")
            other = copy("beta")
            verdict("FI02 a server cannot write another one's vote", other[0] != 0 and "forbidden" in other[1], other[1][:160])
            control("FI02 its own it can, but for a race with its own mover", any(copy("alpha")[0] == 0 for _ in range(5)), "")
            gate.succeed("systemctl restart ingress-front.service")
            time.sleep(15)
            fact("FI03 a restart of Traefik moves nothing", moves() == [], "")
            alpha.succeed("iptables -I OUTPUT -d ${private4.gate} -j DROP")
            time.sleep(12)
            fact("FI04 the primary is seen on another path when one is cut", vote("alpha") == "up", vote("alpha"))
            alpha.succeed("ip6tables -I OUTPUT -d ${public6.gate} -j DROP")
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system get configmap floating-ip-mover-vote-alpha -o json | jq -e '.data.primary == \"down\"'", timeout=30)
            time.sleep(20)
            fact("FI04 one server that does not see it moves nothing", moves() == [], str(lock()))
            alpha.succeed("iptables -D OUTPUT -d ${private4.gate} -j DROP && ip6tables -D OUTPUT -d ${public6.gate} -j DROP")
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system get configmap floating-ip-mover-vote-alpha -o json | jq -e '.data.primary == \"up\"'", timeout=30)

        with subtest("the primary dies"):
            gate.crash()
            took = both(90)
            print(f"MEASURED FI05 the entry machine died, both addresses answer after {took} s")
            first = lock().get("holderIdentity")
            fact("FI05 one standby has both addresses", took is not None and took < 40 and settled(first) and len(moves()) == 2, f"{took} s, {lock()} {moves()} {serving()}")

        with subtest("the standby restarts its mover, then dies"):
            servers[first].succeed(f"systemctl restart {UNIT}.service")
            time.sleep(25)
            fact("FI06 a restart of the mover moves nothing", len(moves()) == 2 and ask(F4) == 0, str(moves()))
            servers[first].crash()
            dead.add(first)
            took = both(120)
            print(f"MEASURED FI07 the serving standby died, both addresses answer after {took} s")
            second = lock().get("holderIdentity")
            fact("FI07 the next one has them", took is not None and second != first and settled(second), f"{took} s, {lock()} {moves()} {serving()}")

        with subtest("the primary comes back"):
            # the dead server's pod is a backend until its node is given up,
            # and a request to it fails: that is no part of the way back
            next(iter(up().values())).wait_until_succeeds(f"{KUBECTL} -n web get endpointslices -l kubernetes.io/service-name=app -o json | jq -e '[.items[].endpoints[] | select(.conditions.ready)] | length == 4'", timeout=120)
            loop_start("back")
            gate.start()
            gate.wait_for_unit("ingress-front.service")
            returned = settled("gate", 150)
            time.sleep(5)
            total, failed, gap = loop_stop("back")
            print(f"MEASURED FI08 the way back: {failed} of {total} requests failed, {gap} s without an answer")
            fact("FI08 the addresses go back by themselves", returned and both(20) is not None and gap < 2, f"{lock()} {moves()[-2:]} {failed}/{total} {gap} s")

        with subtest("on request"):
            asker = next(iter(up().values()))
            asker.wait_until_succeeds("floating-ip-mover standby", timeout=30)
            holder = lock().get("holderIdentity")
            moved = settled(holder, 60)
            time.sleep(40)
            fact("FI09 asked to, a standby takes over and keeps it", moved and both(20) is not None and lock().get("serving") == "standby", f"{lock()}")
            asker.wait_until_succeeds("floating-ip-mover primary", timeout=30)
            fact("FI09 and gives it back", settled("gate", 60) and both(20) is not None and not lock().get("request"), f"{lock()}")

    hostile_finish()
    print("FLOATING_IP_INGRESS_OK")
  '';
}
