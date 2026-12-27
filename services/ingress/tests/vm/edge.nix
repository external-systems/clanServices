# ingress-edge: `ingress` and `edge` side by side on one cloud site, the
# shape of a small production cluster (specs/ingress.md §12.2, D232,
# D233).
#
#   gate                the entry machine of the instance `front`: HTTPS
#                       of the cluster's sites on floating addresses
#   alpha, beta, gamma  k3s servers; each is a cold standby of `front`,
#                       and border and backend of `edge` (kind `ecmp`)
#   provider            a cloud: networks, and the routes of two floating
#                       ranges, one per service
#   client              somewhere on the internet
{lib, ...}: let
  number = {
    alpha = 11;
    beta = 12;
    gamma = 13;
  };
  servers = builtins.attrNames number;
  cloud = import ./cloud.nix {
    inherit lib;
    nodes = number;
    entries.gate = 21;
  };
  inherit (cloud) public4 public6 client4 client6 names;
  # the floating addresses of `front`: in no LB-IPAM pool
  float4 = "203.0.113.50";
  float6 = "2001:db8:f::50";
  front6 = "2001:db8:f::/64";
  # the floating ranges of `edge`: the cluster's public pool
  entry4 = "203.0.113.8/29";
  entry6 = "2001:db8:e::/120";
  edge6 = "2001:db8:e::/64";
  vip4 = "203.0.113.10";
  vip6 = "2001:db8:e::10";

  certs = pkgs:
    pkgs.runCommand "ingress-edge-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/wild.crt -keyout $out/wild.key -subj "/CN=wild" -addext "subjectAltName=DNS:*.k8s.test"
    '';
  # answers every datagram from the one socket it listens on
  echo = pkgs:
    pkgs.writers.writePython3Bin "echo" {} ''
      import socket

      server = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
      server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
      server.bind(("::", 9000))
      while True:
          data, sender = server.recvfrom(2048)
          print(sender[0], data, flush=True)
          server.sendto(data, sender)
    '';
  image = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami (echo pkgs)];
    };
  daemonSet = name: labels: containers: {
    apiVersion = "apps/v1";
    kind = "DaemonSet";
    metadata = {
      inherit name;
      namespace = "web";
    };
    spec = {
      selector.matchLabels.app = name;
      template = {
        metadata.labels = {app = name;} // labels;
        spec = {
          inherit containers;
          tolerations = [{operator = "Exists";}];
          terminationGracePeriodSeconds = 1;
        };
      };
    };
  };
  whoami = {
    name = "whoami";
    image = "whoami:test";
    imagePullPolicy = "Never";
    command = ["/bin/whoami" "--port" "8080"];
  };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      # a site: it is behind `front` only
      (daemonSet "app" {} [whoami])
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          selector.app = "app";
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
      # a game server: TCP and UDP, both families, behind `edge` only
      (daemonSet "game" {"clan.lol/outside" = "allow";} [
        whoami
        {
          name = "echo";
          image = "whoami:test";
          imagePullPolicy = "Never";
          command = ["/bin/echo"];
        }
      ])
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "game";
          namespace = "web";
          labels."clan.lol/pool" = "public";
          annotations."lbipam.cilium.io/ips" = "${vip4},${vip6}";
        };
        spec = {
          type = "LoadBalancer";
          loadBalancerClass = "io.cilium/bgp-control-plane";
          externalTrafficPolicy = "Local";
          loadBalancerSourceRanges = ["0.0.0.0/0" "::/0"];
          ipFamilies = ["IPv4" "IPv6"];
          ipFamilyPolicy = "RequireDualStack";
          selector.app = "game";
          ports = [
            {
              name = "tcp";
              port = 8000;
              targetPort = 8080;
            }
            {
              name = "udp";
              port = 9000;
              protocol = "UDP";
            }
          ];
        };
      }
    ];
  };
in {
  name = "ingress-edge";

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
              pools.public = {
                blocks = [entry4 entry6];
                delivery = "shared-bgp";
                public = true;
              };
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
              crowdsec.enable = false;
              gateway.listeners.wild = {
                hostname = "*.k8s.test";
                secret = "wild-tls";
              };
            };
            machines = {gate = {};} // lib.genAttrs servers (_: {settings.standby = true;});
          };
        };
        edge = {
          module.name = "edge";
          module.input = "self";
          roles = {
            border = {
              settings = {
                uplink = "eth1";
                gateway4 = "198.51.100.1";
                gateway6 = "fe80::1";
                entries.game = {
                  kind = "floating";
                  addresses = [entry4 entry6];
                };
              };
              machines = lib.genAttrs servers (_: {});
            };
            backend.machines = lib.genAttrs servers (_: {});
          };
        };
      };
    };
  };

  nodes = let
    server = {pkgs, ...}: {
      services.k3s.images = [(image pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.jq pkgs.curl pkgs.tcpdump];
        etc = {
          certs.source = certs pkgs;
          "workload.json".text = workload;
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
      inherit (cloud) provider;
      client = {pkgs, ...}: {
        imports = [cloud.client];
        environment = {
          systemPackages = [pkgs.socat];
          etc.certs.source = certs pkgs;
        };
      };
    };

  testScript = ''
    import json
    import time
    from collections import Counter

    F4, F6 = "${float4}", "${float6}"
    V4, V6 = "${vip4}", "${vip6}"
    CLIENT = {V4: "${client4}", V6: "${client6}", F4: "${client4}", F6: "${client6}"}
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"
    PUBLIC4 = ${builtins.toJSON public4}
    PUBLIC6 = ${builtins.toJSON public6}
    LINK6 = ${builtins.toJSON (lib.mapAttrs (_: n: "fe80::${toString n}") (number // {gate = 21;}))}
    servers = {"alpha": alpha, "beta": beta, "gamma": gamma}


    def at(address):
        return f"[{address}]" if ":" in address else address


    def field(body, name):
        return next((line.split(": ", 1)[1] for line in body.splitlines() if line.startswith(name + ": ")), "")


    def site(address, machine=None):
        """The site behind `front`."""
        return (machine or client).execute(f"curl -sf --connect-timeout 2 --max-time 5 --cacert /etc/certs/wild.crt --resolve app.k8s.test:443:{at(address)} https://app.k8s.test/")


    def game(address, port=8000):
        """The game's TCP port behind `edge`."""
        return client.execute(f"curl -sf --connect-timeout 2 --max-time 5 http://{at(address)}:{port}/")


    def echo(address, word):
        family = "UDP6" if ":" in address else "UDP4"
        return client.execute(f"echo {word} | timeout 4 socat -t2 - {family}:{at(address)}:9000")[1].strip()


    def pods(app):
        """{node: {"name", "v4", "v6"}} of a DaemonSet."""
        items = json.loads(alpha.succeed(f"{KUBECTL} get pods -n web -l app={app} -o json"))["items"]
        found = {}
        for item in items:
            ips = [ip["ip"] for ip in item["status"]["podIPs"]]
            found[item["spec"]["nodeName"]] = {"name": item["metadata"]["name"], "v4": next(ip for ip in ips if ":" not in ip), "v6": next(ip for ip in ips if ":" in ip)}
        return found


    def in_pod(node, address, command):
        """Run a command of the node inside the network of the pod with an address."""
        pid = node.succeed(f"for pid in $(pgrep -x whoami); do nsenter -t $pid -n ip -o addr show dev eth0 | grep -F ' {address}/' >/dev/null && echo $pid && break; done").strip()
        assert pid, f"{node.name}: no pod holds {address}"
        return node.execute(f"nsenter -t {pid} -n {command}")


    def route(name, net4, net6):
        """What the provider's API does: a floating range to one server."""
        provider.succeed(f"ip route replace {net4} via {PUBLIC4[name]} dev eth1 onlink && ip -6 route replace {net6} via {LINK6[name]} dev eth1")


    def front_to(name):
        route(name, F4, "${front6}")


    def edge_to(name, old=None):
        servers[name].succeed("edge-entry stage game")
        route(name, "${entry4}", "${edge6}")
        servers[name].succeed("edge-entry hold game")
        if old:
            servers[old].succeed("edge-entry release game")


    def answers(ask, address, count=24):
        """(the pods that answered, the client addresses they saw, failures)."""
        found = [ask(address) for _ in range(count)]
        good = [body for code, body in found if code == 0]
        return Counter(field(body, "Hostname") for body in good), good, count - len(good)


    def loop_start(tag, command):
        client.succeed(f"systemd-run --unit={tag} --setenv=PATH=/run/current-system/sw/bin sh -c 'while true; do {command} >/dev/null 2>&1; echo $? >> /tmp/{tag}.log; sleep 0.1; done'")


    def loop_stop(tag):
        client.succeed(f"systemctl stop {tag}.service")
        codes = client.succeed(f"cat /tmp/{tag}.log").split()
        return len(codes), sum(1 for code in codes if code != "0")


    start_all()
    for machine in [provider, client]:
        machine.wait_for_unit("stand-in-net.service")
    front_to("gate")
    route("alpha", "${entry4}", "${edge6}")
    alpha.wait_until_succeeds(f"{KUBECTL} get node | grep -c ' Ready' | grep -x 3", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} get gateway -n web ingress-front", timeout=300)
    alpha.succeed(f"{KUBECTL} create secret tls -n web wild-tls --cert /etc/certs/wild.crt --key /etc/certs/wild.key")
    alpha.succeed(f"{KUBECTL} apply -f /etc/workload.json")
    for name in ["app", "game"]:
        alpha.succeed(f"{KUBECTL} rollout status -n web daemonset/{name} --timeout=300s")
    alpha.succeed("edge-entry hold game")
    web, games = pods("app"), pods("game")
    client.wait_until_succeeds(f"curl -sf --max-time 3 --cacert /etc/certs/wild.crt --resolve app.k8s.test:443:{F4} https://app.k8s.test/", timeout=180)
    client.wait_until_succeeds(f"curl -sf --max-time 3 http://{V4}:8000/ && curl -sf --max-time 3 http://[{V6}]:8000/", timeout=180)
    time.sleep(10)

    with state_dump_on_failure([alpha, beta, gamma], extra=["edge-entry status game", "clan-source-filter hits", "vtysh -c 'show bgp vrf edge summary'"]):
        with subtest("each serves its own"):
            for address in [F4, F6]:
                seen, good, failed = answers(site, address)
                told = {field(body, "X-Forwarded-For") for body in good}
                fact(f"IB01 the site behind front, from the pods of every server ({address})", set(seen) == {p["name"] for p in web.values()} and failed == 0 and told == {CLIENT[address]}, f"{dict(seen)} {told}, {failed} failed")
            words = [echo(games["alpha"]["v6"], f"straight{i}") for i in range(6)]
            fact("IB03 the UDP server itself answers, straight at an opened pod", words == [f"straight{i}" for i in range(6)], str(words))
            for address in [V4, V6]:
                seen, good, failed = answers(game, address, 40)
                told = {field(body, "RemoteAddr").rsplit(":", 1)[0].strip("[]") for body in good}
                fact(f"IB02 the game behind edge, from the pods of every server, with the client's own address ({address})", set(seen) == {p["name"] for p in games.values()} and failed == 0 and told == {CLIENT[address]}, f"{dict(seen)} {told}, {failed} failed")
                words = [echo(address, f"word{i}") for i in range(12)]
                logs = {n: alpha.succeed(f"{KUBECTL} logs -n web {p['name']} -c echo").splitlines()[-12:] for n, p in games.items()}
                fact(f"IB03 and its UDP port ({address})", words == [f"word{i}" for i in range(12)], f"{words} {logs}")

        with subtest("neither serves the other's"):
            for own, other in [(F4, V4), (F6, V6)]:
                verdict(f"IB04 the site does not answer at edge's address ({other})", site(other)[0] != 0, other)
                verdict(f"IB04 the game does not answer at front's address ({own})", game(own)[0] != 0, own)
                control(f"IB04 each answers at its own ({own}, {other})", site(own)[0] == 0 and game(other)[0] == 0, "")

        with subtest("what the internet reaches of the pods"):
            closed = {n: client.execute(f"curl -s --max-time 3 -o /dev/null http://[{p['v6']}]:8080/")[0] for n, p in web.items()}
            opened = {n: client.execute(f"curl -s --max-time 3 -o /dev/null http://[{p['v6']}]:8080/")[0] for n, p in games.items()}
            verdict("IB05 the site's pods answer nobody at their public IPv6 addresses", 0 not in closed.values(), str(closed))
            control("IB05 the game's pods do: they are opened", set(opened.values()) == {0}, str(opened))

            # a border's public card is no Cilium device: only the filter
            # stands there. The target is an opened pod, which takes any
            # sender the filter lets through.
            target = games["alpha"]["v6"]
            forged = {"a pod of beta": web["beta"]["v6"], "beta": PUBLIC6["beta"], "a pod of alpha": web["alpha"]["v6"]}
            for source in forged.values():
                client.succeed(f"ip -6 addr add {source}/128 dev eth1 nodad preferred_lft 0")

            def fire():
                for source in [*forged.values(), "${client6}"]:
                    client.execute(f"echo forged | socat -u - UDP6-SENDTO:[{target}]:9000,bind=[{source}]")

            def capture(run):
                """The senders of the UDP packets that arrive inside the pod."""
                pid = alpha.succeed(f"for pid in $(pgrep -x whoami); do nsenter -t $pid -n ip -o addr show dev eth0 | grep -F ' {target}/' >/dev/null && echo $pid && break; done").strip()
                alpha.succeed(f"(timeout 8 nsenter -t {pid} -n tcpdump -p -Q in -nli eth0 'udp dst port 9000' > /tmp/pod 2>/dev/null &); sleep 2")
                run()
                time.sleep(7)
                return alpha.succeed("cat /tmp/pod")

            came = capture(fire)
            verdict("IB06 no packet that names a node or a pod reaches a pod of a border", not any(f" {s}." in came for s in forged.values()), came[-300:])
            control("IB06 the client's own arrives", " ${client6}." in came, came[-300:])
            alpha.succeed("systemctl stop clan-guard-verifier.service && clan-source-filter detach eth1")
            came = capture(fire)
            alpha.succeed("systemctl start clan-guard-verifier.service")
            control("IB06 without the filter the ones that name beta arrive", f" {forged['a pod of beta']}." in came and f" {forged['beta']}." in came, came[-300:])
            for source in forged.values():
                client.succeed(f"ip -6 addr del {source}/128 dev eth1")
            alpha.wait_until_succeeds("clan-source-filter hits | grep -c / >/dev/null", timeout=30)

        with subtest("a pod's own way out"):
            for name, machine in servers.items():
                for address in [F4, F6]:
                    code, body = in_pod(machine, web[name]["v4"], f"curl -sf --max-time 5 --cacert /etc/certs/wild.crt --resolve app.k8s.test:443:{at(address)} https://app.k8s.test/")
                    fact(f"IB07 a pod on {name} reaches the site at its public address ({address})", code == 0, body[-120:])

        with subtest("the entry machine dies: a border serves front too"):
            loop_start("game", f"curl -sf --max-time 2 http://{V4}:8000/")
            gate.crash()
            front_to("alpha")
            alpha.succeed("systemctl start --no-block ingress-front-serve.service")
            for address in [F4, F6]:
                client.wait_until_succeeds(f"curl -sf --max-time 3 --cacert /etc/certs/wild.crt --resolve app.k8s.test:443:{at(address)} https://app.k8s.test/", timeout=60)
                seen, good, failed = answers(site, address)
                fact(f"IB08 the border that holds edge's range serves the site as well ({address})", set(seen) == {p["name"] for p in web.values()} and failed == 0, f"{dict(seen)}, {failed} failed")
            total, failed = loop_stop("game")
            fact("IB09 the game went on through it", total > 20 and failed == 0, f"{failed} of {total} failed")

        with subtest("edge's range moves away from it"):
            edge_to("beta", "alpha")
            time.sleep(5)
            for address in [V4, V6]:
                seen, _, failed = answers(game, address, 40)
                fact(f"IB10 the game behind beta, from the pods of every server ({address})", set(seen) == {p["name"] for p in games.values()} and failed == 0, f"{dict(seen)}, {failed} failed")
            for address in [F4, F6]:
                fact(f"IB10 and the site behind alpha ({address})", answers(site, address, 12)[2] == 0, address)

    hostile_finish()
    print("INGRESS_EDGE_OK")
  '';
}
