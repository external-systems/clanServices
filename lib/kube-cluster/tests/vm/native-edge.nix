# <distro>-native-edge and <distro>-native-edge-local: the `edge` service
# on a site of kind `hcloud`, without a routed fabric (specs/site.md §10
# step 5; specs/edge-ecmp.md §11; D150, D165, D172, D173, D174, D179).
# Three servers on the stand-in provider of <distro>-native-hcloud; every
# one is k3s server, edge border and (kind `ecmp`) edge backend. `client`
# is a machine of the internet, behind the provider.
#
# The provider stand-in also runs the mock of the provider's API
# (services/floating-ip): the entry is a floating IPv4 block and a
# floating IPv6 /64, routed to the server the `floating-ip` decider moved
# them to, and taken as a source from that server only.
#
# `kind` is the instance's entry kind (D172), one suite each:
#   ecmp   the public card is the border's uplink and no Cilium device.
#          The entry is spread over the three servers' edge tunnels.
#   local  the public card stays a Cilium device. The holder of the
#          floating addresses serves with its own pods.
#
# What it proves, each with a control that shows the check can fail:
#   - both: the entry answers on both families with the client's own
#     address; pods still leave to the internet (IPv4 behind the node,
#     IPv6 with their own address) and reach each other; the internet
#     finds no port of a node on its public addresses; a Service whose
#     pods the gate keeps to the cluster stays closed to the client; the
#     holder's death moves the entry, with the loss measured;
#   - ecmp: the sessions (BGP, BFD) of every border and backend are up
#     and Cilium announces the entry addresses to the service's own BGP
#     instance; the entry is spread over the three servers and follows
#     the ready pods; replies leave by the holder (the provider counts no
#     forged source); a drain moves the entry with the loss measured; a
#     planned shutdown of a backend loses nothing to speak of (control:
#     without edge-drain-watch it does); a backend's death is measured; the host policy in audit mode logs no
#     audit verdict for the sessions and in enforce mode keeps them up
#     (control: a policy that denies BFD on one node takes that node's
#     sessions down);
#   - local: every answer comes from the holder's own pod, before and
#     after the move.
# Shared by the k3s suites (services/k3s/tests/vm/native-edge.nix); the
# rke2 twins follow (D159).
{
  lib,
  distro,
  kind,
  # `local-first` (kind `ecmp`): a short suite of its own, up to the
  # sessions and then `localFirstPhase`
  spread ? "even",
}: let
  ecmp = kind == "ecmp";
  localFirst = spread == "local-first";
  upper = lib.toUpper distro;
  kube = import ../../../../lib/kube-cluster {inherit lib;};
  manifestLabels = kube.render.mkManifestLabels {instanceName = distro;};
  suite =
    if localFirst
    then "native-edge-local-first"
    else if ecmp
    then "native-edge"
    else "native-edge-local";
  marker = lib.toUpper (lib.replaceStrings ["-"] ["_"] suite);
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit = "k3s";

  # The provider's networks (documentation ranges on the public side).
  number = {
    alpha = 11;
    beta = 12;
    gamma = 13;
  };
  nodeNames = builtins.attrNames number;
  network4 = "10.0.0.0/8";
  privateGateway = "10.0.0.1";
  publicGateway4 = "198.51.100.1";
  publicGateway6 = "fe80::1";
  private4 = lib.mapAttrs (_: n: "10.0.0.${toString n}") number;
  public4 = lib.mapAttrs (_: n: "198.51.100.${toString n}") number;
  public6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::1") number;
  prefix6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::/64") number;
  linkLocal = lib.mapAttrs (_: n: "fe80::${toString n}") number;
  client4 = "192.0.2.10";
  client6 = "2001:db8:c::10";
  # a second address of the client (the control of "the client's address")
  far4 = "192.0.2.77";
  far6 = "2001:db8:c::77";
  podRange4 = "10.1.0.0/16";
  privateMtu = 1450;

  # The entry: the floating addresses, and the cluster's public pool.
  entry4 = "203.0.113.8/29";
  # the provider's floating IPv6 range is a /64; the entry is a part of
  # it (a public pool holds at most 1024 addresses, DP-F5)
  floating6 = "2001:db8:f::/64";
  entry6 = "2001:db8:f::/120";
  vip4 = "203.0.113.10";
  vip6 = "2001:db8:f::10";
  gated4 = "203.0.113.11";
  gated6 = "2001:db8:f::11";
  metadata4 = "169.254.169.254";
  mockPort = 8090;
  # the provider's names for the servers
  target = lib.mapAttrs (_: n: toString (100 + n)) number;

  siteSettings = {
    kind = "hcloud";
    links = {
      node = "private";
      public = "public";
    };
    inherit network4;
  };
  clusterSettings = {
    network.site = "cloud";
    cilium.id = 1;
    pools.public = {
      blocks = [entry4 entry6];
      delivery = "shared-bgp";
      public = true;
    };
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
        name = "web4";
        ip = vip4;
        type = "ipv4";
        server = null;
      };
      "2" = {
        name = "web6";
        ip = floating6;
        type = "ipv6";
        server = null;
      };
    };
    route_hook = "/etc/mock/route-hook {ip} {via}";
  };

  # answers with the address the request came from
  whoami = pkgs:
    pkgs.writers.writePython3Bin "whoami" {flakeIgnore = ["E501"];} ''
      import socket
      import sys
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


      class Handler(BaseHTTPRequestHandler):
          def do_GET(self):
              body = self.client_address[0].removeprefix("::ffff:").encode()
              self.send_response(200)
              self.send_header("Content-Length", str(len(body)))
              self.end_headers()
              self.wfile.write(body)

          def log_message(self, *args):
              pass


      class Server(ThreadingHTTPServer):
          address_family = socket.AF_INET6

          def server_bind(self):
              self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
              super().server_bind()


      Server(("::", int(sys.argv[1])), Handler).serve_forever()
    '';

  # The audit option of this node's host endpoint, as the agent says it.
  hostAudit = pkgs:
    pkgs.writeShellApplication {
      name = "host-audit";
      runtimeInputs = [pkgs.curl pkgs.jq];
      text = ''
        api() { curl -sf --max-time 5 --unix-socket /var/run/cilium/cilium.sock "$@"; }
        id=$(api http://localhost/v1/endpoint | jq -er '[.[] | select((.status.labels["security-relevant"] // []) | index("reserved:host")) | .id][0] // empty')
        api "http://localhost/v1/endpoint/$id/config" | jq -er '[.. | objects | .PolicyAuditMode? // empty][0] // empty'
      '';
    };

  # busybox httpd with two CGI answers: the address it sees, its pod
  webCommand = "mkdir -p /tmp/cgi-bin && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\nhostname\\n' > /tmp/cgi-bin/host && chmod +x /tmp/cgi-bin/ip /tmp/cgi-bin/host && exec httpd -f -p 8080 -h /tmp";
  daemonSet = name: labels: {
    apiVersion = "apps/v1";
    kind = "DaemonSet";
    metadata = {
      inherit name;
      namespace = "default";
    };
    spec = {
      selector.matchLabels.app = name;
      template = {
        metadata.labels = {app = name;} // labels;
        spec = {
          tolerations = [{operator = "Exists";}];
          terminationGracePeriodSeconds = 1;
          # the control of the spread: a node labelled `suite/web=off`
          # runs no pod
          affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
            {
              matchExpressions = [
                {
                  key = "suite/${name}";
                  operator = "NotIn";
                  values = ["off"];
                }
              ];
            }
          ];
          containers = [
            {
              inherit name;
              image = "busybox:1.36.1";
              imagePullPolicy = "IfNotPresent";
              command = ["sh" "-c" webCommand];
              readinessProbe = {
                tcpSocket.port = 8080;
                periodSeconds = 1;
              };
            }
          ];
        };
      };
    };
  };
  entryService = name: addresses:
    kube.render.mkLBService {
      inherit name manifestLabels;
      labels."clan.lol/pool" = "public";
      annotations."lbipam.cilium.io/ips" = lib.concatStringsSep "," addresses;
      ports = [
        {
          port = 80;
          targetPort = 8080;
        }
      ];
      selector.app = name;
      extraSpec = {
        ipFamilies = ["IPv4" "IPv6"];
        ipFamilyPolicy = "RequireDualStack";
        loadBalancerSourceRanges = ["0.0.0.0/0" "::/0"];
      };
    };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      # the entry's pods, opened for the outside
      (daemonSet "web" {"clan.lol/outside" = "allow";})
      (entryService "web" [vip4 vip6])
      # pods the gate keeps to the cluster, behind an entry address too
      (daemonSet "gated" {})
      (entryService "gated" [gated4 gated6])
    ];
  };

  # A wrong host policy (the control of the host policy phases): it
  # denies BFD and BGP from the edge tunnels on gamma.
  wrongPolicy = builtins.toJSON {
    apiVersion = "cilium.io/v2";
    kind = "CiliumClusterwideNetworkPolicy";
    metadata.name = "wrong";
    spec = {
      description = "The suite's wrong host policy.";
      # the host endpoint carries the labels the cluster gives the node
      nodeSelector.matchLabels.machine = "gamma";
      ingressDeny = [
        {
          fromCIDR = ["10.250.0.0/16"];
          toPorts = [
            {
              ports = [
                {
                  port = "3784";
                  protocol = "UDP";
                }
                {
                  port = "179";
                  protocol = "TCP";
                }
              ];
            }
          ];
        }
      ];
    };
  };

  standIn = {
    pkgs,
    description,
    script,
  }: {
    networking.firewall.enable = false;
    systemd.services.stand-in-net = {
      inherit description script;
      wantedBy = ["multi-user.target"];
      after = ["network.target" "network-online.target"];
      wants = ["network-online.target"];
      path = [pkgs.iproute2 pkgs.nftables pkgs.procps];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
    };
  };
  # What `spread = "local-first"` promises (D251).
  localFirstPhase = ''
    with subtest("local first: the holder's own pod answers everything, with the client's own address"):
        first, _ = wait_for_holder(timeout=300)
        wait_for_spread(web, [first])
        with soft_checks("local first") as check:
            # the control: the other servers' routes are there, not chosen
            for family, vip in (("ipv4", VIP["v4"]), ("ipv6", VIP["v6"])):
                paths = json.loads(by_name[first].succeed(f"vtysh -c 'show bgp vrf edge {family} unicast {vip} json'"))["paths"]
                check(len(paths) == 3 and sum(1 for path in paths if path.get("bestpath", {}).get("overall") or path.get("multipath")) == 1, f"{family} control: three backends announce the entry and one path is used", f"{[(path.get('locPrf'), path.get('bestpath'), path.get('multipath')) for path in paths]}")
            for family, (counts, failed) in spread(web, count=45).items():
                check(counts == {first: 45} and failed == 0, f"{family}: the holder {first} answers all of 45 connections", f"{counts}, {failed} failed")
                answers, failed = ask(VIP[family], path="/cgi-bin/ip", count=12)
                check(failed == 0 and {seen_address(answer) for answer in answers} == {CLIENT[family]}, f"{family}: the pod sees the client's own address", f"{sorted(set(answers))}")
        print("${marker}_FIRST_OK")

    with subtest("the holder has no pod: the other servers answer, and the entry stays; the pod is back: it answers again"):
        rest = [name for name in NAMES if name != first]
        for family in ("v4", "v6"):
            loop_start("fallback", family, 60)
        time.sleep(5)
        alpha.succeed(f"{KUBECTL} label node {first} suite/web=off")
        alpha.succeed(f"{KUBECTL} delete pod {web[first]['name']} --wait=false")
        current = wait_for_pods("web", rest)
        with soft_checks("the fallback") as check:
            took, seen = wait_for_spread(current, rest, timeout=60)
            seen = spread(current, count=45)
            for family, (counts, failed) in seen.items():
                check(sorted(counts) == rest and failed == 0 and min(counts.values()) >= 8, f"{family}: without a pod on {first} the others share 45 connections", f"{counts}, {failed} failed, {took} s")
                answers, failed = ask(VIP[family], path="/cgi-bin/ip", count=12)
                check(failed == 0 and {seen_address(answer) for answer in answers} == {CLIENT[family]}, f"{family}: they see the client's own address", f"{sorted(set(answers))}")
            check(holder() == first, "the entry did not move", f"{placed()} {lease()}")
            for family in ("v4", "v6"):
                total, failed, longest = loop_result("fallback", family)
                print(f"FINDING the holder's pod goes ({family}): {failed} of {total} requests failed, the longest gap {longest} s")
                check(total >= 120 and failed <= 5 and longest <= 3.0, f"{family}: the change to the others loses at most 5 requests of {total}", f"{failed} failed, the longest gap {longest} s")
        alpha.succeed(f"{KUBECTL} label node {first} suite/web-")
        web = wait_for_pods("web")
        wait_for_spread(web, [first])
        print("${marker}_FALLBACK_OK")

    with subtest("a drained holder stops using its own pod before the entry moves; the new holder uses its own"):
        provider_forget()
        for family in ("v4", "v6"):
            loop_start("move", family, 75)
        time.sleep(5)
        asn = asn_of(by_name[first])
        by_name[first].succeed(f"vtysh -c 'configure terminal' -c 'router bgp {asn}' -c 'bgp graceful-shutdown'")
        with soft_checks("the drain") as check:
            left, seen = wait_for_spread(web, rest, timeout=15)
            check(holder() == first, "the holder's own pod is left out while the entry is still there", f"after {left} s: {seen}; {placed()}")
            new, took = wait_for_holder(other_than=first, timeout=60)
            wait_for_spread(web, [new])
            for family in ("v4", "v6"):
                total, failed, longest = loop_result("move", family)
                print(f"FINDING drain move {first} -> {new} ({family}): {failed} of {total} requests failed, the longest gap {longest} s; the entry moved {took} s after the change")
                check(total >= 150 and failed <= 15 and longest <= 5.0, f"{family}: the move loses at most 15 requests of {total}", f"{failed} failed, the longest gap {longest} s")
            by_name[first].succeed(f"vtysh -c 'configure terminal' -c 'router bgp {asn}' -c 'no bgp graceful-shutdown'")
            wait_for_routing()
            time.sleep(10)
            check(holder() == new, "the entry stays with the new holder", f"{placed()} {lease()}")
            wait_for_spread(web, [new])
        print("${marker}_MOVE_OK")
  '';
  # the short suite: everything up to the line `@even@`, then the phase
  cut = script: let
    parts = lib.splitString "# @even@\n" script;
    indented = lib.concatMapStrings (line: "    ${line}\n") (lib.splitString "\n" localFirstPhase);
  in
    if localFirst
    then "${builtins.head parts}\n${indented}\nprint(\"${upper}_${marker}_OK\")\n"
    else script;
in {
  name = "${distro}-${suite}";
  # three servers are crashed and started again
  globalTimeout = 75 * 60;

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      meta.domain = "test.clan";

      machines =
        lib.mapAttrs (_: _: {}) number
        // {
          provider = {};
          client = {};
        };

      instances = {
        net = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines =
            lib.mapAttrs (name: _: {
              settings.links = {
                public = {
                  interface = "eth1";
                  static = {
                    ipv4 = ["${public4.${name}}/32"];
                    ipv6 = ["${public6.${name}}/64" "${linkLocal.${name}}/64"];
                  };
                  gateway = {
                    ipv4 = publicGateway4;
                    ipv6 = publicGateway6;
                    onLink = true;
                  };
                  ra = false;
                };
                private = {
                  interface = "eth2";
                  static.ipv4 = ["${private4.${name}}/32"];
                  mtu = privateMtu;
                  routes = [
                    {
                      destination = network4;
                      gateway = privateGateway;
                      onLink = true;
                    }
                  ];
                  ra = false;
                };
              };
            })
            number;
        };

        cloud = {
          module.name = "site";
          module.input = "self";
          roles.node = {
            settings = siteSettings;
            machines = lib.genAttrs nodeNames (_: {});
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings;
            machines = {
              alpha.settings.clusterInit = true;
              beta = {};
              gamma = {};
            };
          };
        };

        # every server is a border; with the kind `ecmp` a backend too
        edge = {
          module.name = "edge";
          module.input = "self";
          roles =
            {
              border = {
                settings = {
                  entryKind = kind;
                  inherit spread;
                  uplink = "eth1";
                  gateway4 = publicGateway4;
                  gateway6 = publicGateway6;
                  entries.web = {
                    kind = "floating";
                    addresses = [entry4 entry6];
                  };
                };
                machines = lib.genAttrs nodeNames (_: {});
              };
            }
            // lib.optionalAttrs ecmp {
              backend.machines = lib.genAttrs nodeNames (_: {});
            };
        };

        web-ip = {
          module.name = "floating-ip";
          module.input = "self";
          roles.candidate = {
            settings = {
              entry = "web";
              addresses = [vip4 vip6];
              provider = {
                kind = "hcloud";
                endpoint = "http://${publicGateway4}:${toString mockPort}/v1";
                # a made-up token of the mock, no secret
                credentials.token = "/etc/floating-ip-test/token";
              };
            };
            # no `target`: the metadata service names each server
            machines = lib.genAttrs nodeNames (_: {});
          };
        };
      };
    };
  };

  nodes = let
    node = {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      services.${distro}.images = [busyboxImage];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      # a listener on a port no row of the matrix names; the suite
      # starts it and opens the port in the nftables rules only
      systemd.services.hole = {
        description = "Answers with the address a request came from, on a port the cluster does not know";
        serviceConfig.ExecStart = "${lib.getExe (whoami pkgs)} 4444";
      };
      environment = {
        systemPackages = [
          pkgs.kubectl
          pkgs.cilium-cli
          pkgs.tcpdump
          pkgs.curl
          pkgs.jq
          pkgs.util-linux
          pkgs.netcat-openbsd
          pkgs.conntrack-tools
          pkgs.bpftools
          (hostAudit pkgs)
        ];
        etc = {
          "native-edge/workload.json".text = workload;
          "native-edge/wrong-policy.json".text = wrongPolicy;
          "floating-ip-test/token".text = "test-token";
        };
      };
    };
  in {
    alpha = node;
    beta = node;
    gamma = node;

    provider = {pkgs, ...}:
      lib.recursiveUpdate (standIn {
        inherit pkgs;
        description = "The provider's gateways, its routes to the nodes and its source check";
        script = ''
          # the driver's management card must not offer a second default route
          echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
          ip -6 route flush dev eth0 || true
          ip route flush dev eth0 || true
          for dev in eth1 eth2 eth3; do ip addr flush dev $dev; done
          ip link set eth2 mtu ${toString privateMtu}
          sysctl -qw net.ipv4.conf.eth1.send_redirects=0 net.ipv4.conf.eth2.send_redirects=0
          ip addr add ${publicGateway4}/32 dev eth1
          # the metadata service's address
          ip addr add ${metadata4}/32 dev eth1
          ip -6 addr add ${publicGateway6}/64 dev eth1 nodad
          ip addr add ${privateGateway}/32 dev eth2
          ip addr add 192.0.2.1/24 dev eth3
          ip -6 addr add fe80::c1/64 dev eth3 nodad
          ip -6 addr add 2001:db8:c::1/64 dev eth3 nodad
          ${lib.concatMapStrings (name: ''
              ip route replace ${public4.${name}} dev eth1
              ip -6 route replace ${prefix6.${name}} via ${linkLocal.${name}} dev eth1
              ip route replace ${private4.${name}} dev eth2
            '')
            nodeNames}
          # a floating address nobody holds goes nowhere
          ip route replace unreachable ${entry4}
          ip -6 route replace unreachable ${floating6}
          # The source check, by the sender's MAC: the sets are filled
          # by the suite (a node's addresses when it is seen, a pod
          # block when its route is made) and by the mock's route hook
          # (the floating ranges, from their holder only).
          nft -f - <<'EOF'
          table inet provider {
            set pub4 { type ether_addr . ipv4_addr; flags interval; }
            set pub6 { type ether_addr . ipv6_addr; flags interval; }
            set priv4 { type ether_addr . ipv4_addr; flags interval; }
            set dropped4 { type ipv4_addr; flags dynamic; size 4096; }
            set dropped6 { type ipv6_addr; flags dynamic; size 4096; }
            counter spoof_pub { }
            counter spoof_priv { }
            counter no_way { }
            chain pre {
              type filter hook prerouting priority -300; policy accept;
              iifname "eth3" accept
              iifname "eth1" ip6 saddr { ::, fe80::/10 } accept
              iifname "eth1" ether saddr . ip saddr @pub4 accept
              iifname "eth1" ether saddr . ip6 saddr @pub6 accept
              iifname "eth2" ether saddr . ip saddr @priv4 accept
              meta nfproto ipv4 update @dropped4 { ip saddr }
              meta nfproto ipv6 update @dropped6 { ip6 saddr }
              iifname "eth1" counter name spoof_pub drop
              iifname "eth2" counter name spoof_priv drop
            }
            chain forward {
              type filter hook forward priority 0; policy accept;
              # the internet and the private network do not meet
              iifname "eth3" oifname "eth2" counter name no_way drop
              iifname "eth2" oifname "eth3" counter name no_way drop
            }
          }
          EOF
        '';
      }) {
        virtualisation.vlans = [1 2 3];
        boot.kernel.sysctl = {
          "net.ipv4.ip_forward" = 1;
          "net.ipv6.conf.all.forwarding" = 1;
          "net.ipv4.conf.all.rp_filter" = 0;
          "net.ipv4.conf.default.rp_filter" = 0;
          "net.ipv4.conf.all.send_redirects" = 0;
          "net.ipv4.conf.default.send_redirects" = 0;
        };
        environment.systemPackages = [pkgs.iproute2 pkgs.nftables pkgs.tcpdump pkgs.jq pkgs.curl pkgs.python3];
        environment.etc."mock/state.json".text = mockState;
        # route-hook <floating address or prefix> <the holder's public
        # IPv4 address>: route the floating range of that family to the
        # holder and take it as a source from the holder's MAC only
        environment.etc."mock/route-hook".source = lib.getExe (pkgs.writeShellApplication {
          name = "route-hook";
          runtimeInputs = [pkgs.iproute2 pkgs.nftables pkgs.iputils pkgs.gawk pkgs.coreutils];
          text = ''
            net=$1
            via=$2
            ping -c 1 -W 1 "$via" >/dev/null 2>&1 || true
            mac=$(ip neigh show "$via" dev eth1 | awk '{for (i = 1; i < NF; i++) if ($i == "lladdr") print $(i + 1)}' | head -n 1)
            if [ -z "$mac" ]; then
              echo "route-hook: no server at $via" >&2
              exit 1
            fi
            host=''${via##*.}
            case "$net" in
              *:*)
                set=pub6
                range=${floating6}
                ip -6 route replace "$range" via "fe80::$host" dev eth1
                ;;
              *)
                set=pub4
                range=${entry4}
                ip route replace "$range" via "$via" dev eth1
                ;;
            esac
            old=$(cat "/run/mock-holder-$set" 2>/dev/null || true)
            if [ -n "$old" ]; then
              nft delete element inet provider "$set" "{ $old . $range }" || true
            fi
            nft add element inet provider "$set" "{ $mac . $range }"
            echo "$mac" > "/run/mock-holder-$set"
          '';
        });
        systemd.services.mock-provider = {
          description = "The mock of the provider's API";
          wantedBy = ["multi-user.target"];
          after = ["stand-in-net.service"];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${../../../../services/floating-ip/floating_ip/mock_api.py} ${toString mockPort} /etc/mock/state.json";
        };
        # the provider's metadata service, at its real address and port
        systemd.services.mock-metadata = {
          description = "The mock of the provider's metadata service";
          wantedBy = ["multi-user.target"];
          after = ["stand-in-net.service"];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${../../../../services/floating-ip/floating_ip/mock_api.py} 80 /etc/mock/state.json";
        };
      };

    client = {pkgs, ...}:
      lib.recursiveUpdate (standIn {
        inherit pkgs;
        description = "A machine of the internet, behind the provider";
        script = ''
          # the driver's management card must not offer a second default route
          echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
          ip -6 route flush dev eth0 || true
          ip route flush dev eth0 || true
          ip addr flush dev eth1
          ip addr add ${client4}/24 dev eth1
          ip addr add ${far4}/24 dev eth1
          ip -6 addr add fe80::c10/64 dev eth1 nodad
          ip -6 addr add ${client6}/64 dev eth1 nodad
          ip -6 addr add ${far6}/64 dev eth1 nodad
          ip route replace default via 192.0.2.1 dev eth1 src ${client4}
          ip -6 route replace default via 2001:db8:c::1 dev eth1 metric 10 src ${client6}
        '';
      }) {
        virtualisation.vlans = [3];
        environment.systemPackages = [pkgs.curl pkgs.iproute2 pkgs.tcpdump pkgs.nmap pkgs.netcat-openbsd];
        systemd.services.whoami = {
          description = "Answers with the address a request came from";
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = "${lib.getExe (whoami pkgs)} 8080";
            Restart = "always";
          };
        };
      };
  };

  testScript = cut ''
    import ipaddress
    import json
    import re
    import time

    ${import ../../../../tests/ifstate-noop.nix}

    ECMP = ${
      if ecmp
      then "True"
      else "False"
    }
    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    nodes = [alpha, beta, gamma]
    by_name = {node.name: node for node in nodes}
    NAMES = sorted(by_name)
    priv4 = ${builtins.toJSON private4}
    pub4 = ${builtins.toJSON public4}
    pub6 = ${builtins.toJSON public6}
    net6 = ${builtins.toJSON prefix6}
    TARGET = ${builtins.toJSON target}
    NODE = {server: name for name, server in TARGET.items()}
    C4, C6 = "${client4}", "${client6}"
    FAR4, FAR6 = "${far4}", "${far6}"
    V4, V6 = "${vip4}", "${vip6}"
    G4, G6 = "${gated4}", "${gated6}"
    VIP = {"v4": V4, "v6": V6}
    CLIENT = {"v4": C4, "v6": C6}
    POD4 = "${podRange4}"
    MOCK = "http://127.0.0.1:${toString mockPort}"
    LOCK = "floating-ip-web-ip"
    DECIDER = "floating-ip-web-ip.service"
    MODE_UNIT = "${distro}-${distro}-host-policy-mode"
    # the ports of the firewall matrix, and sshd's
    PORTS = [22, 179, 2379, 2380, 4240, 4244, 6443, 9443, 10250]
    HOLE = 4444
    MAC: dict = {}


    def predicted(name):
        host_part = int(ipaddress.ip_address(priv4[name])) % 256
        block4 = list(ipaddress.ip_network(POD4).subnets(new_prefix=24))[host_part]
        block6 = list(ipaddress.ip_network(net6[name]).subnets(new_prefix=80))[1]
        return (str(block4), str(block6))


    def seen_address(body):
        return body.strip().strip("[]").removeprefix("::ffff:")


    def url(address, path="", port=None):
        host = f"[{address}]" if ":" in address else address
        suffix = "" if port is None else f":{port}"
        return f"http://{host}{suffix}{path}"


    def up():
        """The servers that run."""
        return [node for node in nodes if node.booted and node.connected]


    def kubectl_node():
        """A server that runs, to ask the cluster."""
        return up()[0]


    def pods(app):
        """The running pods of a DaemonSet: {node: {"name", "v4", "v6"}}."""
        items = json.loads(kubectl_node().succeed(f"{KUBECTL} get pods -l app={app} -o json"))["items"]
        found = {}
        for item in items:
            if item["metadata"].get("deletionTimestamp") or item["status"].get("phase") != "Running":
                continue
            if not any(condition["type"] == "Ready" and condition["status"] == "True" for condition in item["status"].get("conditions", [])):
                continue
            ips = [entry["ip"] for entry in item["status"].get("podIPs", [])]
            v4 = [ip for ip in ips if ":" not in ip]
            v6 = [ip for ip in ips if ":" in ip]
            if len(v4) != 1 or len(v6) != 1:
                continue
            found[item["spec"]["nodeName"]] = {"name": item["metadata"]["name"], "v4": v4[0], "v6": v6[0]}
        return found


    def wait_for_pods(app, names=None, timeout=300):
        wanted = sorted(names if names is not None else NAMES)
        started = time.time()
        found = {}
        while time.time() - started < timeout:
            found = pods(app)
            if sorted(found) == wanted:
                return found
            time.sleep(3)
        raise AssertionError(f"{app}: after {timeout} s the ready pods are on {sorted(found)}, not {wanted}")


    def fetch(pod, target, path="/cgi-bin/ip", port=8080, tries=1):
        """wget from a pod: (exit code, body)."""
        command = f"{KUBECTL} exec {pod} -- wget -q -T 4 -O - {url(target, path, port)} 2>&1"
        code, out = 1, ""
        for _ in range(tries):
            code, out = kubectl_node().execute(command)
            if code == 0:
                break
        return code, out.strip()


    def provider_knows(name):
        MAC[name] = {card: by_name[name].succeed(f"cat /sys/class/net/{card}/address").strip() for card in ["eth1", "eth2"]}
        provider.succeed(
            f"nft add element inet provider pub4 '{{ {MAC[name]['eth1']} . {pub4[name]}/32 }}' && "
            f"nft add element inet provider pub6 '{{ {MAC[name]['eth1']} . {net6[name]} }}' && "
            f"nft add element inet provider priv4 '{{ {MAC[name]['eth2']} . {priv4[name]}/32 }}'"
        )


    def provider_route(name, block4):
        provider.succeed(
            f"ip route replace {block4} via {priv4[name]} dev eth2 onlink && "
            f"nft add element inet provider priv4 '{{ {MAC[name]['eth2']} . {block4} }}'"
        )


    def provider_drops():
        """The provider's refusals: (packets by counter, the sources it remembered)."""
        counters = {}
        for entry in json.loads(provider.succeed("nft -j list counters table inet provider"))["nftables"]:
            if "counter" in entry:
                counters[entry["counter"]["name"]] = entry["counter"]["packets"]
        sources = set()
        for name in ["dropped4", "dropped6"]:
            for entry in json.loads(provider.succeed(f"nft -j list set inet provider {name}"))["nftables"]:
                for element in entry.get("set", {}).get("elem", []):
                    sources.add(element["elem"]["val"] if isinstance(element, dict) else element)
        return counters, sources


    def provider_forget():
        provider.succeed("nft reset counters table inet provider >/dev/null; nft flush set inet provider dropped4; nft flush set inet provider dropped6")


    # --- the entry, as the client sees it ---

    def ask(address, path="/cgi-bin/host", count=30, source=None):
        """`count` new connections of the client: (the answers, how many failed)."""
        flag = f"--interface {source} " if source else ""
        out = client.succeed(f"for i in $(seq {count}); do curl -s -m 3 {flag}{url(address, path)} || echo FAILED; echo; done")
        lines = [line.strip() for line in out.splitlines() if line.strip()]
        return [line for line in lines if line != "FAILED"], lines.count("FAILED")


    def by_node(answers, web):
        """How many answers each node's pod gave: {node: count}."""
        name_of = {pod["name"]: node for node, pod in web.items()}
        counts: dict = {}
        for answer in answers:
            node = name_of.get(answer, f"unknown pod {answer}")
            counts[node] = counts.get(node, 0) + 1
        return counts


    def spread(web, count=30):
        """Who answers the entry, by family: {family: ({node: count}, failed)}."""
        result = {}
        for family in ("v4", "v6"):
            answers, failed = ask(VIP[family], count=count)
            result[family] = (by_node(answers, web), failed)
        return result


    def wait_for_spread(web, wanted, timeout=180):
        """Until both families are answered by exactly the nodes `wanted`, with no failure."""
        started = time.time()
        seen = {}
        while time.time() - started < timeout:
            seen = spread(web, count=24)
            if all(sorted(seen[family][0]) == sorted(wanted) and seen[family][1] == 0 for family in seen):
                return round(time.time() - started, 1), seen
            time.sleep(2)
        raise AssertionError(f"after {timeout} s the entry is answered by {seen}, not by {sorted(wanted)}")


    def loop_start(tag, family, seconds):
        client.succeed(
            f"systemd-run --unit={tag}-{family} --setenv=PATH=/run/current-system/sw/bin sh -c 'end=$(( $(date +%s) + {seconds} )); while [ $(date +%s) -lt $end ]; do "
            f"if curl -s -m 1 -o /dev/null {url(VIP[family], '/cgi-bin/host')}; then echo \"$(date +%s.%N) ok\"; else echo \"$(date +%s.%N) fail\"; fi; sleep 0.2; done > /tmp/{tag}-{family}.log'"
        )


    def loop_result(tag, family):
        """(requests, failed, the longest run of failures in seconds)."""
        client.wait_until_fails(f"systemctl is-active {tag}-{family}.service", timeout=400)
        rows = [line.split() for line in client.succeed(f"cat /tmp/{tag}-{family}.log").splitlines() if line.strip()]
        longest, start, last = 0.0, None, None
        for when, result in rows:
            if result == "fail":
                start = (last if last is not None else float(when)) if start is None else start
            elif start is not None:
                longest = max(longest, float(when) - start)
                start = None
            last = float(when)
        if start is not None and last is not None:
            longest = max(longest, last - start)
        return len(rows), sum(1 for _, result in rows if result == "fail"), round(longest, 1)


    def back(victim, held):
        """A server that was down is a server and a backend again: the web pods."""
        by_name[victim].start()
        by_name[victim].wait_for_unit("${serverUnit}.service", timeout=900)
        by_name[held].wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/{victim} --timeout=60s", timeout=600)
        # the cluster has its three servers again before another one dies
        by_name[victim].wait_until_succeeds(f"{KUBECTL} get --raw=/readyz", timeout=600)
        found = wait_for_pods("web", timeout=600)
        wait_for_routing(timeout=600)
        wait_for_spread(found, NAMES, timeout=300)
        return found


    def web_grace(seconds):
        # OnDelete: a rolling update would stop a pod with its old grace of
        # up to 120 s, and the delete below then waits for all of it
        patch = json.dumps({
            "spec": {
                "updateStrategy": {"type": "OnDelete", "rollingUpdate": None},
                "template": {"spec": {"terminationGracePeriodSeconds": seconds}},
            }
        })
        alpha.succeed(f"{KUBECTL} patch daemonset web -p '{patch}'")
        alpha.succeed(f"{KUBECTL} delete pod -l app=web --grace-period=1 --timeout=300s")
        found = wait_for_pods("web")
        wait_for_routing()
        wait_for_spread(found, NAMES)
        return found


    # --- the decider and the provider ---

    def mock_log():
        return json.loads(provider.succeed(f"curl -s {MOCK}/_log"))


    def placed():
        """Where the provider routes each floating address: {address: node}."""
        where = {}
        for move in mock_log()["moves"]:
            where[move["ip"]] = NODE.get(str(move["server"]), str(move["server"]))
        return where


    def lease():
        data = json.loads(kubectl_node().succeed(f"{KUBECTL} -n kube-system get configmap {LOCK} -o json")).get("data") or {}
        return data.get("holderIdentity") or "", data.get("placedOn") or ""


    def holds():
        """Which borders announce the entry (`ecmp`)."""
        return sorted(node.name for node in up() if "held" in node.succeed("edge-entry status web"))


    def holder():
        """The one server the provider, the lock and the borders agree on, or None."""
        where = placed()
        names = set(where.values())
        if len(where) != 2 or len(names) != 1:
            return None
        name = names.pop()
        if lease() != (name, name):
            return None
        if ECMP and holds() != [name]:
            return None
        return name


    def wait_for_holder(other_than=None, timeout=180):
        started = time.time()
        while time.time() - started < timeout:
            try:
                name = holder()
            except Exception:  # the API of a cluster that just lost a server
                name = None
            if name is not None and name != other_than:
                return name, round(time.time() - started, 1)
            time.sleep(1)
        raise AssertionError(f"after {timeout} s no holder other than {other_than}: the provider {placed()}, the lock {lease()}")


    # --- FRR (`ecmp`) ---

    def sessions(node):
        """The BGP sessions of a server, every VRF: (established, all, [not established])."""
        data = json.loads(node.succeed("vtysh -c 'show bgp vrf all neighbors json'"))
        states = {}
        for vrf, peers in data.items():
            if not isinstance(peers, dict):
                continue
            for peer, facts in peers.items():
                if isinstance(facts, dict) and "bgpState" in facts:
                    states[f"{vrf}/{peer}"] = facts["bgpState"]
        down = sorted(peer for peer, state in states.items() if state != "Established")
        return len(states) - len(down), len(states), down


    def bfd(node):
        """The BFD peers of a server, every VRF: {vrf/peer: status}."""
        found = {}
        for vrf in ("default", "edge"):
            code, out = node.execute(f"vtysh -c 'show bfd vrf {vrf} peers json'")
            if code != 0 or not out.strip().startswith("["):
                continue
            for peer in json.loads(out):
                found[f"{vrf}/{peer.get('peer')}"] = peer.get("status")
        return found


    def routing_up(node):
        """Every session of a server is up: 3 borders and its Cilium on the
        backend's instance, 3 backends in the VRF; 6 BFD peers."""
        established, total, _ = sessions(node)
        peers = bfd(node)
        return established == 7 and total == 7 and len(peers) == 6 and all(status == "up" for status in peers.values())


    def wait_for_routing(names=None, timeout=240):
        started = time.time()
        wanted = [by_name[name] for name in (names or NAMES)]
        while time.time() - started < timeout:
            if all(routing_up(node) for node in wanted):
                return round(time.time() - started, 1)
            time.sleep(2)
        raise AssertionError(f"after {timeout} s: " + "; ".join(f"{node.name} BGP {sessions(node)} BFD {bfd(node)}" for node in wanted))


    def asn_of(node):
        """The AS number of a server's own BGP instance (the backend's)."""
        return json.loads(node.succeed("vtysh -c 'show bgp summary json'"))["ipv4Unicast"]["as"]


    # --- the host policy ---

    def agent_pod(name):
        return kubectl_node().succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={name} -o name").strip()


    def verdicts(name, action, wait=20):
        """Cilium's policy verdicts on a node while an action runs: the monitor's lines."""
        pod = agent_pod(name)
        alpha.succeed(
            f"rm -f /tmp/verdicts; (timeout {wait + 6} env {KUBECTL} -n kube-system exec {pod} -c cilium-agent -- timeout -s INT {wait} cilium-dbg monitor -t policy-verdict > /tmp/verdicts 2>&1 &); sleep 5"
        )
        action()
        alpha.succeed(f"for i in $(seq {wait + 8}); do pgrep -f 'monitor -t policy-verdic[t]' >/dev/null || break; sleep 1; done")
        out = alpha.succeed("cat /tmp/verdicts")
        lines = [line for line in out.splitlines() if "Policy verdict" in line]
        assert lines or "Press Ctrl-C" in out or "Listening for events" in out, f"the monitor on {name} did not run: {out[-300:]}"
        return lines


    def said(lines, action, port, protocol):
        """The ingress verdicts of one action for a destination port."""
        return [line for line in lines if f"action {action}" in line and "ingress" in line and re.search(rf":{port} {protocol}", line)]


    def set_mode(node, mode):
        """What a deploy of `firewall.hostPolicy = <mode>` does on a running
        node: the unit's own program with that mode."""
        program = re.findall(r"path=(\S+)", node.succeed(f"systemctl show -p ExecStart {MODE_UNIT}.service"))[0]
        node.succeed(f"systemctl stop {MODE_UNIT}.service; systemctl stop suite-mode.service 2>/dev/null || true; systemctl reset-failed suite-mode.service 2>/dev/null || true")
        if mode == "audit":
            node.succeed(f"systemctl start {MODE_UNIT}.service")
        else:
            node.succeed(f"systemd-run --unit=suite-mode {program} {mode}")
        wanted = "Enabled" if mode == "audit" else "Disabled"
        node.wait_until_succeeds(f"test \"$(host-audit)\" = {wanted}", timeout=90)


    def scan(machine, target, ports="-", family=""):
        """Open TCP ports of one address, as a machine sees them."""
        out = machine.succeed(f"nmap {family} -n -Pn -sS -p{ports} --min-rate 3000 --max-retries 1 -oG - {target} 2>&1")
        found = []
        for line in out.splitlines():
            if "Ports:" in line:
                found += [int(p.split("/")[0].strip()) for p in line.split("Ports:")[1].split(",") if "/open/" in p]
        return sorted(found)


    def cluster_works(web, check, tries=3):
        """The cluster's own paths: nodes Ready, the API with etcd, pods across nodes."""
        code, out = kubectl_node().execute(f"{KUBECTL} get nodes --no-headers 2>&1")
        check(code == 0 and len([line for line in out.splitlines() if " Ready " in line]) == len(up()), "every running node is Ready", out.strip()[-200:])
        code, out = kubectl_node().execute(f"{KUBECTL} get --raw='/readyz?verbose' 2>&1")
        check(code == 0 and "[+]etcd ok" in out, "the API server is ready with etcd", out.strip()[-120:])
        for source in sorted(web):
            for target in sorted(web):
                if source == target:
                    continue
                for family in ("v4", "v6"):
                    code, out = fetch(web[source]["name"], web[target][family], tries=tries)
                    check(code == 0 and seen_address(out) == web[source][family], f"the pod on {target} sees the pod on {source} at its own address ({family})", f"{out[-120:]} expected {web[source][family]}")


    def pods_reach_the_internet(web, check, tries=3):
        for source in sorted(web):
            code, out = fetch(web[source]["name"], C4, path="/", tries=tries)
            check(code == 0 and seen_address(out) == pub4[source], f"the client sees the pod on {source} as its node's public IPv4 address", f"{out[-120:]} expected {pub4[source]}")
            code, out = fetch(web[source]["name"], C6, path="/", tries=tries)
            check(code == 0 and seen_address(out) == web[source]["v6"], f"the client sees the pod on {source} at the pod's own IPv6 address", f"{out[-120:]} expected {web[source]['v6']}")


    provider.start()
    client.start()
    provider.wait_for_unit("stand-in-net.service", timeout=300)
    client.wait_for_unit("stand-in-net.service", timeout=300)
    provider.wait_for_unit("mock-provider.service")
    provider.wait_for_unit("mock-metadata.service")
    for node in nodes:
        node.start()
    # the provider knows its servers before they send their first packet
    for name in NAMES:
        provider_knows(name)

    with state_dump_on_failure(nodes + [provider], extra=["ip -d -br link", "nft list table inet provider", f"curl -s {MOCK}/_log", "clan-source-filter hits", "host-audit", "edge-entry status", "vtysh -c 'show bgp vrf all summary'", "vtysh -c 'show bfd vrf edge peers brief'; vtysh -c 'show bfd peers brief'", "vtysh -c 'show ip route vrf edge'; vtysh -c 'show ipv6 route vrf edge'", f"journalctl -u {DECIDER} --no-pager -o cat | tail -n 40", "journalctl -u frr --no-pager -o cat | tail -n 40", f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} get svc -A -o wide", f"{KUBECTL} get ccnp", f"{KUBECTL} get ciliumbgpclusterconfigs,ciliumbgppeerconfigs,ciliumbgpadvertisements", f"{KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bgp peers", "journalctl -u ${serverUnit} --no-pager -l | tail -n 60"]):
        with subtest("the cluster is up: every node Ready, the provider routes the pod blocks, the entry's pods run"):
            for node in nodes:
                node.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {pub4[node.name]}/32 ' >/dev/null && ip -o addr show dev eth2 | grep -F ' {priv4[node.name]}/32 ' >/dev/null", timeout=300)
            for node in nodes:
                node.wait_for_unit("${serverUnit}.service", timeout=900)
            routed: dict = {}
            started = time.time()
            while len(routed) < 3 and time.time() - started < 900:
                for item in json.loads(alpha.execute(f"{KUBECTL} get nodes -o json 2>/dev/null")[1] or '{"items": []}')["items"]:
                    name = item["metadata"]["name"]
                    block4 = item["spec"].get("podCIDR")
                    if block4 and name not in routed:
                        provider_route(name, block4)
                        routed[name] = block4
                time.sleep(3)
            assert sorted(routed) == NAMES, f"after 900 s only these Nodes hold an IPv4 pod block: {routed}"
            assert routed == {name: predicted(name)[0] for name in NAMES}, f"the Nodes hold {routed}"
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=120s", timeout=900)
            alpha.wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            for node in nodes:
                print_versions(node, ["kernel", "ifstate", "nftables", "${distro}"] + (["frr", "wireguard"] if ECMP else []))
            observe("cilium version", alpha, "KUBECONFIG=${kubeconfig} cilium version")
            alpha.succeed(f"{KUBECTL} apply -f /etc/native-edge/workload.json")
            web = wait_for_pods("web")
            gated = wait_for_pods("gated")
            print(f"FINDING web pods: {web}")
            with soft_checks("warm-up") as check:
                cluster_works(web, check, tries=30)
            provider_forget()
            print("${marker}_UP_OK")

        with subtest("rendered for the entry kind: the public card and Cilium, the `local` rule, the sessions of every border and backend"):
            with soft_checks("rendered") as check:
                devices = alpha.succeed(f"{KUBECTL} -n kube-system get configmap cilium-config -o jsonpath='{{.data.devices}}'").split()
                bgp_objects = alpha.succeed(f"{KUBECTL} get ciliumbgpclusterconfigs -o name 2>/dev/null || true").split()
                print(f"FINDING Cilium devices: {devices}; BGP cluster configs: {bgp_objects}")
                if ECMP:
                    check("eth1" not in devices and "eth2" in devices and len([name for name in devices if name.startswith("ei-")]) == 7, "the public card is no Cilium device; the private card, the six edge tunnel ends and the self link are", f"{devices}")
                    check(len(bgp_objects) == 3, "one BGP cluster config per backend", f"{bgp_objects}")
                else:
                    check(devices == ["eth1", "eth2"], "the public card stays a Cilium device, and no edge tunnel exists", f"{devices}")
                    check(bgp_objects == [], "no BGP object is rendered", f"{bgp_objects}")
                for node in nodes:
                    name = node.name
                    attached = node.execute("tc filter show dev eth1 ingress 2>/dev/null | grep cil_from_netdev >/dev/null || bpftool net show dev eth1 2>/dev/null | grep cil_from_netdev >/dev/null")[0] == 0
                    rules4 = node.succeed("ip -4 rule show")
                    rules6 = node.succeed("ip -6 rule show")
                    links = node.succeed("ip -br link show").split("\n")
                    tunnels = sorted(line.split()[0].split("@")[0] for line in links if line.startswith(("eo-", "ei-")))
                    if ECMP:
                        check(not attached, f"{name}: Cilium has no program on the public card")
                        for family, rules in (("IPv4", rules4), ("IPv6", rules6)):
                            first = rules.splitlines()[0]
                            check(re.search(r"^100:\s+from all lookup local", rules, re.M) is not None and not re.search(r"^0:\s+from all lookup local", rules, re.M) and "l3mdev" in first, f"{name}: the {family} `local` rule is at 100, behind the VRF's rule", rules.splitlines()[:3])
                        check(node.succeed("ip -br link show type vrf").split()[:1] == ["edge"], f"{name}: the VRF `edge` exists")
                    else:
                        check(attached, f"{name}: Cilium's program is on the public card")
                        # `edge` installs nothing here. Cilium itself moves `local` to 100 (its proxy rule at 9), so D174's rule is not what puts it there
                        print(f"FINDING {name}: the first rules with a local entry: {rules4.splitlines()[:2]}")
                        check("l3mdev" not in rules4 and "l3mdev" not in rules6 and node.execute("systemctl cat edge-l3mdev.service")[0] != 0, f"{name}: no VRF rule and no unit of `edge` that moves a rule", rules4.splitlines()[:3])
                        check(tunnels == [] and node.execute("ip link show edge")[0] != 0 and node.execute("systemctl is-active frr.service")[0] != 0, f"{name}: no edge tunnel, no VRF and no FRR", f"{tunnels}")
                    check("Enabled" == node.succeed("host-audit").strip(), f"{name}: the host endpoint is in audit mode")
            if ECMP:
                took = wait_for_routing()
                with soft_checks("sessions") as check:
                    for node in nodes:
                        established, total, down = sessions(node)
                        peers = bfd(node)
                        check(established == 7 and total == 7, f"{node.name}: seven BGP sessions are established (three borders and Cilium on the backend's instance, three backends in the VRF)", f"{established}/{total} {down}")
                        check(len(peers) == 6 and all(status == "up" for status in peers.values()), f"{node.name}: six BFD peers are up", f"{peers}")
                        asn = asn_of(node)
                        check(4210000000 <= asn < 4290000000, f"{node.name}: the backend's BGP instance has a private AS number of the service's own", f"{asn}")
                        print(f"FINDING {node.name}: backend AS {asn}; sessions up {took} s after the phase began")
            print("${marker}_RENDERED_OK")

        # @even@
        with subtest("the decider places the floating addresses; the entry answers on both families with the client's own address"):
            first, took = wait_for_holder(timeout=300)
            print(f"FINDING the first holder is {first} ({took} s after the phase began): the provider {placed()}, the lock {lease()}")
            wanted = NAMES if ECMP else [first]
            took, seen = wait_for_spread(web, wanted)
            with soft_checks("the entry") as check:
                seen = spread(web, count=45)
                for family in ("v4", "v6"):
                    counts, failed = seen[family]
                    if ECMP:
                        check(sorted(counts) == NAMES and failed == 0 and min(counts.values()) >= 3, f"{family}: 45 connections are spread over the three servers, none fails", f"{counts}, {failed} failed")
                    else:
                        check(counts == {first: 45} and failed == 0, f"{family}: every one of 45 connections is answered by the holder's own pod", f"{counts}, {failed} failed")
                    answers, failed = ask(VIP[family], path="/cgi-bin/ip", count=30)
                    check(failed == 0 and {seen_address(answer) for answer in answers} == {CLIENT[family]}, f"{family}: every pod sees the client's own address", f"{sorted(set(answers))}, {failed} failed")
                    # the control: another address of the client is seen as that one
                    far = FAR4 if family == "v4" else FAR6
                    answers, failed = ask(VIP[family], path="/cgi-bin/ip", count=12, source=far)
                    check(failed == 0 and {seen_address(answer) for answer in answers} == {far}, f"{family} control: from its second address the client is seen as that address", f"{sorted(set(answers))}, {failed} failed")
                counters, sources = provider_drops()
                check(counters.get("spoof_pub", 0) == 0 and counters.get("spoof_priv", 0) == 0, "every reply left by the holder: the provider refused no source", f"{counters} {sorted(sources)}")
            print("${marker}_ENTRY_OK")

        with subtest("the entry follows the ready pods: a server without a pod answers nothing, and nothing is lost"):
            other = [name for name in NAMES if name != first][0]
            alpha.succeed(f"{KUBECTL} label node {other} suite/web=off")
            # a DaemonSet does not evict for a changed label: the pod is deleted
            alpha.succeed(f"{KUBECTL} delete pod {web[other]['name']} --wait=false")
            rest = [name for name in NAMES if name != other]
            current = wait_for_pods("web", rest)
            with soft_checks("without a pod") as check:
                took, seen = wait_for_spread(current, rest if ECMP else [first], timeout=120)
                for family in ("v4", "v6"):
                    counts, failed = seen[family]
                    check(other not in counts and failed == 0, f"{family} control: {other} has no pod and answers nothing; the others answer every connection", f"{counts}, {failed} failed, {took} s")
            alpha.succeed(f"{KUBECTL} label node {other} suite/web-")
            web = wait_for_pods("web")
            wait_for_spread(web, NAMES if ECMP else [first])
            if not ECMP:
                # D172: the holder without a ready pod refuses at once
                alpha.succeed(f"{KUBECTL} label node {first} suite/web=off && {KUBECTL} delete pod {web[first]['name']} --wait=false")
                wait_for_pods("web", [name for name in NAMES if name != first])
                with soft_checks("the holder without a pod") as check:
                    for family in ("v4", "v6"):
                        # the deleted pod answers until it is gone: ask until a connection fails
                        answered, code, out, spent = set(), 0, "", 0.0
                        deadline = time.time() + 60
                        while time.time() < deadline:
                            started = time.time()
                            code, out = client.execute(f"curl -sS -m 5 {url(VIP[family], '/cgi-bin/host')} 2>&1")
                            spent = round(time.time() - started, 2)
                            if code != 0:
                                break
                            answered.add(out.strip())
                            time.sleep(1)
                        check(code != 0 and spent < 3 and answered <= {web[first]["name"]}, f"{family}: with no ready pod on the holder a connection is refused at once, and no other server ever answered", f"rc {code} after {spent} s: {out.strip()[-100:]}; answered before: {sorted(answered)}")
                alpha.succeed(f"{KUBECTL} label node {first} suite/web-")
                web = wait_for_pods("web")
                wait_for_spread(web, [first])
            print("${marker}_PODS_OK")

        with subtest("pods still leave to the internet: IPv4 behind the node's public address, IPv6 with their own; pods across nodes keep their addresses"):
            provider_forget()
            with soft_checks("pod egress") as check:
                pods_reach_the_internet(web, check)
                cluster_works(web, check)
                counters, sources = provider_drops()
                check(counters.get("spoof_pub", 0) == 0 and counters.get("spoof_priv", 0) == 0, "the provider refused no source of a pod or a node", f"{counters} {sorted(sources)}")
                # the control: without the provider's route for a pod block the IPv4 path between pods fails
                provider.succeed(f"ip route del {routed['beta']}")
                code, out = fetch(web["alpha"]["name"], web["beta"]["v4"])
                check(code != 0, "control: without the provider's route for beta's pod block, alpha's pod does not reach beta's on IPv4", out[-80:])
                provider.succeed(f"ip route replace {routed['beta']} via {priv4['beta']} dev eth2 onlink")
                code, out = fetch(web["alpha"]["name"], web["beta"]["v4"], tries=5)
                check(code == 0, "the route back, the path is back", out[-80:])
            # A host's open connection to its own pod outlives a change of the
            # rules: the kernel looks the path up again, now with the source
            # address set, which lies in the range of the node's own pods.
            with soft_checks("host to its own pod") as check:
                def open_connection(node, address):
                    return node.execute(
                        "timeout 20 bash -c '"
                        f"exec 3<>/dev/tcp/{address}/8080 || exit 9; echo opened; "
                        "ip -6 rule add to 2001:db8:ffff::1 lookup main pref 32000; ip -6 rule del to 2001:db8:ffff::1 lookup main pref 32000; "
                        'printf "GET /cgi-bin/host HTTP/1.0\\r\\n\\r\\n" >&3; timeout 5 head -n 1 <&3 | grep -a " 200"'
                        "' 2>&1"
                    )
                for node in nodes:
                    address = web[node.name]["v6"]
                    code, out = open_connection(node, address)
                    check(code == 0, f"{node.name}: an open IPv6 connection from the host to its own pod outlives a rule change", out[-120:])
                # only a border with a self link sends its pods' range out by it
                node = nodes[0]
                own = node.succeed("ip -6 rule | awk '/^951:/ {print $3}'").strip()
                check(bool(own) == ${
      if ecmp
      then "True"
      else "False"
    }, f"{node.name}: the rule for its own pods' range is there on a border with a self link only", own)
                if own:
                    node.succeed(f"ip -6 rule del to {own} lookup main pref 940")
                    code, out = open_connection(node, web[node.name]["v6"])
                    check("opened" in out and code != 0, f"control: without the rule for {node.name}'s own pods the same connection opens and is lost", out[-120:])
                    node.succeed(f"ip -6 rule add to {own} lookup main pref 940")
            for node in nodes:
                code, preview = node.execute("netif-preview")
                assert code == 0, f"{node.name}: IfState would change a live border:\n{preview}"
                assert_ifstate_noop(node)
            print("${marker}_EGRESS_OK")

        with subtest("a pod reaches the cluster's own public addresses, both families, through a pod of another server too (D260)"):
            names = {pod["name"]: node for node, pod in web.items()}
            with soft_checks("own public addresses") as check:
                for source in sorted(web):
                    for family in ("v4", "v6"):
                        answers = [fetch(web[source]["name"], VIP[family], path="/cgi-bin/host", port=80) for _ in range(12)]
                        good = [names.get(out.strip(), out.strip()[-60:]) for code, out in answers if code == 0]
                        check(len(good) == 12, f"every request of the pod on {source} to the entry is answered ({family})", f"{len(good)} of 12, {sorted(set(good))}")
                        check(set(good) - {source} != set() and set(good) <= set(NAMES), f"pods of other servers are among those that answer the pod on {source} ({family})", f"{sorted(set(good))}")
            print("${marker}_FROM_INSIDE_OK")

        with subtest("D173: the internet finds no port of a node on its public addresses, both families"):
            # the control first: a port alpha opens on purpose, in the
            # nftables rules only
            alpha.succeed(f"nft insert rule inet nixos-fw input-allow tcp dport {HOLE} accept && clan-guard-digest record")
            alpha.succeed("systemctl start hole.service")
            alpha.wait_until_succeeds(f"ss -tln | grep ':{HOLE} ' >/dev/null", timeout=20)
            with soft_checks("node ports") as check:
                found4 = scan(client, pub4["alpha"])
                found6 = scan(client, pub6["alpha"], family="-6")
                node_ports = {}
                for line in alpha.succeed(f"{KUBECTL} get svc -A -o jsonpath='{{range .items[*]}}{{.metadata.name}} {{.spec.ports[*].nodePort}}{{\"\\n\"}}{{end}}'").splitlines():
                    for port in line.split()[1:]:
                        node_ports[int(port)] = line.split()[0]
                extra4 = [port for port in found4 if port not in (22, HOLE)]
                extra6 = [port for port in found6 if port not in (22, HOLE)]
                print(f"FINDING the scan of alpha: IPv4 {found4}, IPv6 {found6}; the NodePorts of the cluster: {node_ports}")
                check(HOLE in found4 and HOLE in found6, "control: a full TCP scan of alpha's public addresses finds the port opened on purpose", f"IPv4 {found4}, IPv6 {found6}")
                if ECMP:
                    check(extra4 == [] and extra6 == [], "the scan finds no port of the cluster and no NodePort, either family", f"IPv4 {found4}, IPv6 {found6}")
                else:
                    # A LIMIT of the kind `local`, asserted as it was found: the
                    # public card is a Cilium device, and Cilium answers a
                    # NodePort there ahead of nftables. Only the NodePort of the
                    # Service that is open to the internet anyway may answer.
                    check(all(node_ports.get(port) == "web" for port in extra4 + extra6), "the scan finds no port of the cluster; what it finds beside the control is the NodePort of the open Service only", f"IPv4 {extra4}, IPv6 {extra6}, {node_ports}")
                    check(not any(name == "gated" and (port in found4 or port in found6) for port, name in node_ports.items()), "the gated Service's NodePort answers on no public address", f"{node_ports}")
                listed = ",".join(str(port) for port in PORTS)
                for name in ["beta", "gamma"]:
                    found4 = scan(client, pub4[name], ports=listed)
                    found6 = scan(client, pub6[name], ports=listed, family="-6")
                    check([port for port in found4 + found6 if port != 22] == [], f"the kubelet, the API, etcd, Cilium's and BGP's ports are closed on {name}'s public addresses", f"IPv4 {found4}, IPv6 {found6}")
                for name in NAMES:
                    for address in (pub4[name], pub6[name]):
                        for port, path in [(6443, "/version"), (10250, "/pods")]:
                            code = client.succeed(f"curl -sk -m 4 -o /dev/null -w '%{{http_code}}' {url(address, path, port).replace('http://', 'https://')} || true").strip()[-3:]
                            check(code == "000", f"{name}:{port} gives the internet no answer on {address}", f"HTTP {code}")
                # the control of the data check: a member gets an answer
                code = beta.succeed(f"curl -sk -m 4 -o /dev/null -w '%{{http_code}}' https://{priv4['alpha']}:10250/pods || true").strip()[-3:]
                check(code in ("401", "403"), "control: the kubelet answers the same request from a server", f"HTTP {code}")
                # the entry's own ports are no way in either
                for address in (V4, V6):
                    found = scan(client, address, ports=listed + ",80", family="-6" if ":" in address else "")
                    check(found == [80], f"the entry address {address} answers on the Service's port and on no port of a node", f"{found}")
            alpha.succeed("systemctl stop hole.service")
            alpha.succeed(f"nft delete rule inet nixos-fw input-allow handle $(nft -a list chain inet nixos-fw input-allow | awk '/dport {HOLE} / {{print $NF}}') && clan-guard-digest record")
            print("${marker}_PORTS_OK")

        with subtest("the gate: a Service whose pods are kept to the cluster stays closed to the client, on its entry address"):
            with soft_checks("the gate") as check:
                for address in (G4, G6):
                    assigned = alpha.succeed(f"{KUBECTL} get service gated -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}'").split()
                    check(address in assigned, f"the gated Service holds {address}", f"{assigned}")
                    answers, failed = ask(address, count=6)
                    check(answers == [] and failed == 6, f"the client gets no answer from the gated Service at {address}", f"{answers}, {failed} failed")
                # the controls: the same client reaches the opened Service,
                # and a pod of the cluster reaches the gated pods
                for family in ("v4", "v6"):
                    answers, failed = ask(VIP[family], count=6)
                    check(failed == 0 and len(answers) == 6, f"control: the same client reaches the opened Service ({family})", f"{failed} failed")
                    code, out = fetch(web["alpha"]["name"], gated["beta"][family], path="/cgi-bin/host", tries=3)
                    check(code == 0 and out == gated["beta"]["name"], f"control: a pod of the cluster reaches a gated pod ({family})", out[-80:])
                if ECMP:
                    # the address is announced like the opened one: the gate, not routing, closes it
                    name, _ = wait_for_holder(timeout=120)
                    routes = by_name[name].succeed(f"ip route show vrf edge {G4}; ip -6 route show vrf edge {G6}")
                    check("nexthop" in routes or "via" in routes or "dev e" in routes, f"control: the border {name} holds routes for the gated addresses", routes.strip()[-200:])
            print("${marker}_GATE_OK")

        if ECMP:
            with subtest("host policy in audit mode: the sessions on the edge tunnels get no audit verdict; a wrong policy is logged and drops nothing"):
                with soft_checks("audit") as check:
                    lines = verdicts("beta", lambda: (gamma.succeed("systemctl restart frr.service"), wait_for_routing()), wait=45)
                    allowed_bfd = said(lines, "allow", 3784, "udp")
                    allowed_bgp = said(lines, "allow", 179, "tcp")
                    audited = said(lines, "audit", 3784, "udp") + said(lines, "audit", 179, "tcp")
                    print(f"FINDING beta, FRR restarted on gamma: BFD allow {[line[-140:] for line in allowed_bfd][:4]}; BGP allow {[line[-140:] for line in allowed_bgp][:4]}")
                    check(allowed_bfd != [], "on beta Cilium's verdict for BFD from gamma's border is `allow`", f"{len(lines)} verdicts")
                    check(audited == [], "on beta no BGP or BFD packet of an edge tunnel gets an audit verdict", f"{[line[-160:] for line in audited][:6]}")
                    # a TCP packet that opens nothing belongs to a connection older than Cilium's state (specs/site.md §6.2)
                    # and so does the "port unreachable" of a border whose bfdd is down: Cilium
                    # does not renew the entry that ties an ICMP error to a long-lived UDP flow
                    unreachable = re.compile(r" 10\.250\.\d+\.\d+ -> 10\.250\.\d+\.\d+ icmp DestinationUnreachable\(Port\)$")
                    every = [line for line in lines if "action audit" in line and not unreachable.search(line.rstrip()) and not any(address in line for address in (C4, C6)) and not (" tcp " in line and not line.rstrip().endswith(" tcp SYN"))]
                    check(every == [], "on beta no flow of the cluster gets an audit verdict while the sessions come back", f"{[line[-160:] for line in every][:8]}")
                    # the control: a policy that denies the two ports on gamma is logged there, and drops nothing
                    alpha.succeed(f"{KUBECTL} apply -f /etc/native-edge/wrong-policy.json")
                    time.sleep(8)
                    lines = verdicts("gamma", lambda: (beta.succeed("systemctl restart frr.service"), wait_for_routing()), wait=45)
                    audited = said(lines, "audit", 3784, "udp")
                    print(f"FINDING gamma with the wrong policy: {len(lines)} verdicts; for BFD and BGP: {[line[-170:] for line in lines if ':3784 ' in line or ':179 ' in line][:12]}")
                    check(audited != [], "control: with a policy that denies BFD on gamma, Cilium on gamma logs audit verdicts for it", f"{[line[-140:] for line in audited][:3]}")
                    check(all(routing_up(node) for node in nodes), "control: audit mode drops nothing, every session is up again")
                alpha.succeed(f"{KUBECTL} delete -f /etc/native-edge/wrong-policy.json")
                print("${marker}_AUDIT_OK")

            with subtest("host policy in enforce mode: BGP and BFD on the edge tunnels stay up and the entry is spread; a policy that denies BFD takes the sessions down"):
                for node in nodes:
                    set_mode(node, "enforce")
                with soft_checks("enforce") as check:
                    # new sessions, with the policy enforced on every server
                    for node in nodes:
                        node.succeed("systemctl restart frr.service")
                        time.sleep(2)
                    took = wait_for_routing()
                    check(True, "every BGP session and every BFD peer comes up with the policy enforced", f"{took} s")
                    took, seen = wait_for_spread(web, NAMES)
                    for family in ("v4", "v6"):
                        check(sorted(seen[family][0]) == NAMES and seen[family][1] == 0, f"{family}: the entry is spread over the three servers", f"{seen[family]}")
                    cluster_works(web, check)
                    pods_reach_the_internet(web, check)
                    held, _ = wait_for_holder(timeout=120)
                    check(held is not None, "the decider holds the entry", f"{placed()} {lease()}")
                    # the control: the same mode with a policy that denies the two ports on gamma
                    alpha.succeed(f"{KUBECTL} apply -f /etc/native-edge/wrong-policy.json")
                    time.sleep(8)
                    beta.succeed("systemctl restart frr.service")
                    down = None
                    for _ in range(40):
                        peers = bfd(beta)
                        down = sorted(peer for peer, status in peers.items() if status != "up")
                        if len(peers) == 6 and len(down) == 1:
                            break
                        time.sleep(2)
                    check(down is not None and len(down) == 1 and down[0].startswith("edge/"), "control: with BFD denied on gamma, beta's border loses exactly its BFD peer on gamma, and no other", f"{bfd(beta)}")
                    alpha.succeed(f"{KUBECTL} delete -f /etc/native-edge/wrong-policy.json")
                    took = wait_for_routing()
                    check(True, "without the wrong policy the sessions are back", f"{took} s")
                for node in nodes:
                    set_mode(node, "audit")
                wait_for_spread(web, NAMES)
                print("${marker}_ENFORCE_OK")

            with subtest("a drain moves the entry to another border; the loss is measured"):
                old, _ = wait_for_holder(timeout=120)
                provider_forget()
                for family in ("v4", "v6"):
                    loop_start("move", family, 75)
                time.sleep(5)
                asn = asn_of(by_name[old])
                by_name[old].succeed(f"vtysh -c 'configure terminal' -c 'router bgp {asn}' -c 'bgp graceful-shutdown'")
                new, took = wait_for_holder(other_than=old, timeout=60)
                with soft_checks("the move") as check:
                    for family in ("v4", "v6"):
                        total, failed, longest = loop_result("move", family)
                        print(f"FINDING drain move {old} -> {new} ({family}): {failed} of {total} requests failed, the longest gap {longest} s; the entry moved {took} s after the drain")
                        check(total >= 150 and failed <= 15 and longest <= 5.0, f"{family}: the move loses at most 15 requests of {total} (the bound of E11 in <distro>-edge)", f"{failed} failed, the longest gap {longest} s")
                    counters, sources = provider_drops()
                    print(f"FINDING the provider during the move: {counters} {sorted(sources)}")
                by_name[old].succeed(f"vtysh -c 'configure terminal' -c 'router bgp {asn}' -c 'no bgp graceful-shutdown'")
                wait_for_routing()
                wait_for_spread(web, NAMES)
                print("${marker}_MOVE_OK")

            with subtest("a planned shutdown of a backend: its traffic moves before its pods stop (D234); control: without the watch requests are lost"):
                # As a proxy that drains: the pod uses the whole grace the
                # kubelet gives it, so Cilium stops before it does and
                # withdraws nothing.
                web = web_grace(120)
                held, _ = wait_for_holder(timeout=120)
                victim = [name for name in NAMES if name != held][-1]
                lost = {}
                for tag in ("control", "drained"):
                    if tag == "control":
                        by_name[victim].succeed("systemctl stop edge-drain-watch.service")
                    else:
                        by_name[victim].succeed("systemctl is-active edge-drain-watch.service")
                    for family in ("v4", "v6"):
                        loop_start(tag, family, 100)
                    time.sleep(5)
                    scan_before_stop(by_name[victim])
                    by_name[victim].shutdown()
                    for family in ("v4", "v6"):
                        lost[tag, family] = loop_result(tag, family)
                        total, failed, longest = lost[tag, family]
                        print(f"FINDING the backend {victim} shuts down, {tag} ({family}): {failed} of {total} requests failed, the longest gap {longest} s")
                    for family in ("v4", "v6"):
                        loop_start(f"{tag}-back", family, 150)
                    web = back(victim, held)
                    for family in ("v4", "v6"):
                        total, failed, longest = loop_result(f"{tag}-back", family)
                        print(f"FINDING the backend {victim} comes back, {tag} ({family}): {failed} of {total} requests failed, the longest gap {longest} s")
                with soft_checks("a planned shutdown") as check:
                    for family in ("v4", "v6"):
                        total, failed, longest = lost["drained", family]
                        check(total >= 200 and failed <= 2 and longest <= 2.0, f"{family}: a planned shutdown loses at most 2 requests of {total}", f"{failed} failed, the longest gap {longest} s")
                    control = sum(lost["control", family][1] for family in ("v4", "v6"))
                    check(control >= 8, "control: without the watch the same shutdown loses requests", f"{control} failed")
                    check(holder() == held, "the holder did not change", f"{placed()} {lease()}")
                web = web_grace(1)
                print("${marker}_SHUTDOWN_OK")

            with subtest("a backend dies: the entry goes on through the other servers; the loss is measured"):
                held, _ = wait_for_holder(timeout=120)
                victim = [name for name in NAMES if name != held][-1]
                rest = [name for name in NAMES if name != victim]
                for family in ("v4", "v6"):
                    loop_start("backend", family, 40)
                time.sleep(5)
                scan_before_stop(by_name[victim])
                by_name[victim].crash()
                with soft_checks("a backend's death") as check:
                    for family in ("v4", "v6"):
                        total, failed, longest = loop_result("backend", family)
                        print(f"FINDING the backend {victim} dies ({family}): {failed} of {total} requests failed, the longest gap {longest} s")
                        check(total >= 80 and longest <= 10.0 and failed < total / 2, f"{family}: the entry goes on through {rest}", f"{failed} of {total} failed, the longest gap {longest} s")
                    took, seen = wait_for_spread({name: web[name] for name in rest}, rest)
                    check(holder() == held, "the holder did not change", f"{placed()} {lease()}")
                web = back(victim, held)
                print("${marker}_BACKEND_DEATH_OK")

        with subtest("the holder dies: the decider moves the entry to another border, which serves it; the loss is measured"):
            old, _ = wait_for_holder(timeout=120)
            rest = [name for name in NAMES if name != old]
            provider_forget()
            for family in ("v4", "v6"):
                loop_start("death", family, 100)
            time.sleep(5)
            scan_before_stop(by_name[old])
            by_name[old].crash()
            new, took = wait_for_holder(other_than=old, timeout=90)
            with soft_checks("the holder's death") as check:
                for family in ("v4", "v6"):
                    total, failed, longest = loop_result("death", family)
                    print(f"FINDING the holder {old} dies, {new} takes the entry after {took} s ({family}): {failed} of {total} requests failed, the longest gap {longest} s")
                    check(total >= 150 and longest <= 45.0, f"{family}: the entry is served again within 45 s", f"{failed} of {total} failed, the longest gap {longest} s")
                current = {name: web[name] for name in rest}
                took, seen = wait_for_spread(current, rest if ECMP else [new])
                for family in ("v4", "v6"):
                    counts, failed = seen[family]
                    check(failed == 0 and old not in counts, f"{family}: after the move the entry is answered by {'the two servers left' if ECMP else 'the new holder'}", f"{counts}")
                    answers, failed = ask(VIP[family], path="/cgi-bin/ip", count=12)
                    check(failed == 0 and {seen_address(answer) for answer in answers} == {CLIENT[family]}, f"{family}: the pods still see the client's own address", f"{sorted(set(answers))}")
                counters, sources = provider_drops()
                print(f"FINDING the provider after the holder's death: {counters} {sorted(sources)}")
            print("${marker}_HOLDER_DEATH_OK")

    print("${upper}_${marker}_OK")
  '';
}
