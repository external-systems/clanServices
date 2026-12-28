# site-gateway: two clusters on two sites, linked by their gateways
# (specs/site.md §5, §9, §10 step 6; D152, D163, D170, D180).
#
#   site `cloud`, kind `hcloud`: alpha, beta, gamma, the servers of the
#     cluster `west`, on a stand-in for a cloud provider's networks (as
#     in native-hcloud). All three are gateways: the holder is the one
#     the `floating-ip` decider names, and the provider's routes for the
#     other site's ranges point at it.
#   site `home`, kind `lan`: zeta (server) and theta (agent), the
#     cluster `east`, on one LAN. theta is the site's one gateway; its
#     second card is on the internet.
#   `stranger`: a machine of the LAN that is no member of the site.
#   `client`: a machine of the internet.
#
# `provider` stands in for the cloud and for the internet. Besides what
# native-hcloud's does it answers the route hook: `holder <range>` and
# `move <range> <target>` set a route of the private network to a
# server and take that range as a source from that server only. This is
# the seam the provider's own API fills in step 7.
#
# What it proves, each with a control that shows the check can fail:
#   - one link, between the holder and the LAN gateway, and no tunnel
#     inside a site; a standby holds the link and sends nothing into it;
#   - a pod of each cluster reaches the pods of the other on IPv4, from
#     and to every node, and each side sees the pod's own address
#     (control: the other cluster's Service range does not cross);
#   - a node reaches the other site's nodes with its own address, gets
#     none of their node ports, and reaches a pod only when the pod is
#     opened for the outside (control: a member and a pod do);
#   - between the sites only WireGuard is on the wire: no inner address
#     and no payload (control: the same request in clear inside each
#     site, where nothing is tunnelled);
#   - IPv6 does not cross: the sender gets an error at once, and the
#     link refuses an IPv6 packet (control: IPv4 on the same path);
#   - the MTU: a packet of the link's size passes, one byte more is
#     refused with a message that names the size, and a TCP connection
#     from a larger link is clamped (control: the size one below);
#   - a machine of the LAN that is no member cannot use the gateway as
#     a router; a sender that claims an address of the other site is
#     dropped where the gateway does not hand it on (the gateway's LAN
#     card, a cloud node's public card, the provider's private network).
#     On the LAN card of a node that is no gateway it is NOT told apart:
#     the stated limit of a `lan` site, measured and printed;
#   - the holder dies: the Lease, the provider's routes and the link
#     move to another server, the loss is measured, and the old holder
#     comes back as a standby;
#   - the LAN gateway dies: nothing crosses, each cluster keeps working,
#     and the link returns when the gateway does;
#   - an IfState reapply under the live link changes nothing.
# The evaluation checks are nix-unit `site`.
{
  lib,
  distro,
}: let
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  # k3s runs a server and an agent in one unit of that name
  serverUnit =
    if distro == "rke2"
    then "rke2-server"
    else distro;
  agentUnit =
    if distro == "rke2"
    then "rke2-agent"
    else distro;

  # site `cloud`
  number = {
    alpha = 11;
    beta = 12;
    gamma = 13;
  };
  westNames = builtins.attrNames number;
  # the network holds the nodes and the cluster's IPv4 pod range
  network4 = "10.0.0.0/15";
  privateGateway = "10.0.0.1";
  publicGateway4 = "198.51.100.1";
  publicGateway6 = "fe80::1";
  private4 = lib.mapAttrs (_: n: "10.0.0.${toString n}") number;
  public4 = lib.mapAttrs (_: n: "198.51.100.${toString n}") number;
  public6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::1") number;
  prefix6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::/64") number;
  linkLocal = lib.mapAttrs (_: n: "fe80::${toString n}") number;
  privateMtu = 1450;
  # cilium.id 1
  westPods = "10.1.0.0/16";

  # site `home`
  lanNumber = {
    zeta = 21;
    theta = 22;
  };
  eastNames = builtins.attrNames lanNumber;
  lan4 = lib.mapAttrs (_: n: "192.168.1.${toString n}") lanNumber;
  lan6 = lib.mapAttrs (_: n: "2001:db8:1::${toString n}") lanNumber;
  lanSubnet = "192.168.1.0/24";
  stranger4 = "192.168.1.66";
  # cilium.id 2
  eastPods = "10.3.0.0/16";

  # the internet
  internetGateway4 = "192.0.2.1";
  internetGateway6 = "2001:db8:c::1";
  client4 = "192.0.2.10";
  client6 = "2001:db8:c::10";
  gateway4 = "192.0.2.20";
  gateway6 = "2001:db8:c::20";

  # The link: both underlays are 1500, the WireGuard budget is 80
  # (DP-F16); pods are 16 under the smallest link of their cluster; a
  # TCP segment is the link less 40.
  linkMtu = 1420;
  podMtu = 1404;
  # the cloud site's smallest link is its nodes' own for IPv6 (D260):
  # the private card less 60
  cloudPodMtu = 1374;
  nodeLink = "sn-${builtins.substring 0 8 (builtins.hashString "sha256" "cloud")}";
  mss = 1380;
  port = 51820;
  hookPort = 8099;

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

  # One UDP frame with a chosen source address, written to a card below
  # the queueing layer (PACKET_QDISC_BYPASS): neither the sender's own
  # firewall nor Cilium's programs on the card see it.
  forge = pkgs:
    pkgs.writers.writePython3Bin "forge" {flakeIgnore = ["E501"];} ''
      import ipaddress
      import socket
      import struct
      import sys

      card, gateway_mac, source, target, port = sys.argv[1:6]


      def mac(text):
          return bytes.fromhex(text.replace(":", ""))


      def checksum(data):
          if len(data) % 2:
              data += b"\x00"
          total = sum(struct.unpack(f"!{len(data) // 2}H", data))
          while total >> 16:
              total = (total & 0xFFFF) + (total >> 16)
          return ~total & 0xFFFF


      own = open(f"/sys/class/net/{card}/address").read().strip()
      src = ipaddress.ip_address(source)
      dst = ipaddress.ip_address(target)
      payload = b"forged-source-probe"
      length = 8 + len(payload)
      udp = struct.pack("!HHHH", 47998, int(port), length, 0) + payload
      head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + length, 0x1234, 0x4000, 64, 17, 0, src.packed, dst.packed)
      head = head[:10] + struct.pack("!H", checksum(head)) + head[12:]
      frame = mac(gateway_mac) + mac(own) + b"\x08\x00" + head + udp
      sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
      # SOL_PACKET, PACKET_QDISC_BYPASS
      sock.setsockopt(263, 20, 1)
      sock.bind((card, 0))
      for _ in range(3):
          sock.send(frame)
    '';

  # The provider's route hook (the stand-in for its API): a route of the
  # private network to one server, and that range as a source from that
  # server only. Every change is logged with its time.
  routeHook = pkgs:
    pkgs.writers.writePython3Bin "route-hook" {flakeIgnore = ["E501"];} ''
      import json
      import subprocess
      import sys
      import time
      from http.server import BaseHTTPRequestHandler, HTTPServer
      from urllib.parse import parse_qs, urlparse

      SERVERS = json.loads(sys.argv[1])
      STATE = "/run/route-hook.json"
      LOG = "/run/route-hook.log"
      held = {}


      def sh(command):
          return subprocess.run(command, shell=True, capture_output=True, text=True)


      def mac_of(address):
          sh(f"ping -c 1 -W 1 {address}")
          for entry in json.loads(sh(f"ip -j neigh show to {address} dev eth2").stdout or "[]"):
              if entry.get("lladdr"):
                  return entry["lladdr"]
          return None


      def move(network, target):
          address = SERVERS.get(target)
          if address is None:
              return 404, f"no server {target}"
          mac = mac_of(address)
          if mac is None:
              return 409, f"the server {target} does not answer"
          old = held.get(network)
          if old is not None and old["mac"] != mac:
              sh(f"nft delete element inet provider priv4 '{{ {old['mac']} . {network} }}'")
          done = sh(f"ip route replace {network} via {address} dev eth2 onlink")
          if done.returncode != 0:
              return 500, done.stderr.strip()
          sh(f"nft add element inet provider priv4 '{{ {mac} . {network} }}'")
          held[network] = {"target": target, "mac": mac}
          with open(STATE, "w") as handle:
              json.dump(held, handle)
          with open(LOG, "a") as handle:
              handle.write(f"{time.time():.3f} {network} {old['target'] if old else '-'} {target}\n")
          return 200, "moved"


      class Handler(BaseHTTPRequestHandler):
          def do_GET(self):
              url = urlparse(self.path)
              query = {key: value[0] for key, value in parse_qs(url.query).items()}
              code, body = 404, "unknown"
              if url.path == "/check":
                  code, body = 200, "ok"
              elif url.path == "/holder" and "range" in query:
                  entry = held.get(query["range"])
                  code, body = 200, json.dumps({"target": entry["target"] if entry else None})
              elif url.path == "/move" and "range" in query and "target" in query:
                  code, body = move(query["range"], query["target"])
              data = body.encode()
              self.send_response(code)
              self.send_header("Content-Length", str(len(data)))
              self.end_headers()
              self.wfile.write(data)

          def log_message(self, *args):
              pass


      HTTPServer(("${privateGateway}", ${toString hookPort}), Handler).serve_forever()
    '';

  # What a gateway candidate names as `provider.command`
  # (specs/floating-ip.md §5), against the stand-in's hook.
  providerRoutes = pkgs:
    pkgs.writeShellApplication {
      name = "provider-routes";
      runtimeInputs = [pkgs.curl];
      text = ''
        hook="http://${privateGateway}:${toString hookPort}"
        case "''${1:-}" in
          holder) curl -fsS -m 5 -G "$hook/holder" --data-urlencode "range=$2" ;;
          move) curl -fsS -m 5 -G "$hook/move" --data-urlencode "range=$2" --data-urlencode "target=$3" >/dev/null ;;
          check) curl -fsS -m 5 "$hook/check" >/dev/null ;;
          *) echo "usage: provider-routes holder|move|check" >&2; exit 2 ;;
        esac
      '';
    };

  # busybox httpd with two CGI answers (the address it sees, its pod)
  # and one file larger than any packet
  webCommand = "mkdir -p /tmp/cgi-bin && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\nhostname\\n' > /tmp/cgi-bin/host && chmod +x /tmp/cgi-bin/ip /tmp/cgi-bin/host && dd if=/dev/zero of=/tmp/big bs=1024 count=256 2>/dev/null && exec httpd -f -p 8080 -h /tmp";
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
          containers = [
            {
              inherit name;
              image = "busybox:1.36.1";
              imagePullPolicy = "IfNotPresent";
              command = ["sh" "-c" webCommand];
            }
          ];
        };
      };
    };
  };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      # one pod per node that the guard keeps to the cluster and its mesh peers
      (daemonSet "web" {})
      # a pod opened for the outside (H21)
      (daemonSet "open" {"clan.lol/outside" = "allow";})
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "web";
          namespace = "default";
        };
        spec = {
          selector.app = "web";
          ports = [{port = 8080;}];
        };
      }
    ];
  };

  # A machine that runs none of the repo's services: its addresses are
  # set by one unit.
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

  clusterSettings = id: site: {
    network = {inherit site;};
    # Pinned id (§6.2): keeps the ranges and the HAProxy ports stable.
    cilium = {inherit id;};
    # D166: both clusters name one mesh group, so their sites are linked
    mesh.group = "lab";
  };
  cloudSettings = {
    kind = "hcloud";
    links = {
      node = "private";
      public = "public";
    };
    inherit network4;
  };
  homeSettings = {
    kind = "lan";
    links.node = "lan";
  };
in {
  name = "site-gateway";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      meta.domain = "test.clan";

      machines =
        lib.mapAttrs (_: _: {}) (number // lanNumber)
        // {
          provider = {};
          client = {};
          stranger = {};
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
                    # the provider routes the /64 to this link-local address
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
            number
            // lib.mapAttrs (name: _: {
              settings.links =
                {
                  lan = {
                    interface = "eth1";
                    static = {
                      ipv4 = ["${lan4.${name}}/24"];
                      ipv6 = ["${lan6.${name}}/64"];
                    };
                    ra = false;
                  };
                }
                # the gateway's card on the internet
                // lib.optionalAttrs (name == "theta") {
                  wan = {
                    interface = "eth2";
                    static = {
                      ipv4 = ["${gateway4}/24"];
                      ipv6 = ["${gateway6}/64"];
                    };
                    gateway = {
                      ipv4 = internetGateway4;
                      ipv6 = internetGateway6;
                    };
                    ra = false;
                  };
                };
            })
            lanNumber;
        };

        cloud = {
          module.name = "site";
          module.input = "self";
          roles = {
            node = {
              settings = cloudSettings;
              machines = lib.genAttrs westNames (_: {});
            };
            # every server may hold the site's link (D163)
            gateway = {
              settings = cloudSettings;
              machines = lib.genAttrs westNames (_: {});
            };
          };
        };

        home = {
          module.name = "site";
          module.input = "self";
          roles = {
            node = {
              settings = homeSettings;
              machines = lib.genAttrs eastNames (_: {});
            };
            gateway = {
              # the address the cloud site's holder dials
              settings = homeSettings // {endpoint = gateway6;};
              machines.theta = {};
            };
          };
        };

        # The Lease that names the cloud site's holder, and the
        # provider's routes that follow it.
        gw = {
          module.name = "floating-ip";
          module.input = "self";
          roles.candidate = {
            settings = {
              gateway = "cloud";
              provider.command = ["/run/current-system/sw/bin/provider-routes"];
            };
            machines = lib.genAttrs westNames (name: {settings.target = name;});
          };
        };

        west = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 1 "cloud";
            machines = {
              alpha.settings.clusterInit = true;
              beta = {};
              gamma = {};
            };
          };
        };

        east = {
          module.name = distro;
          module.input = "self";
          roles = {
            server = {
              settings = clusterSettings 2 "home";
              machines.zeta.settings.clusterInit = true;
            };
            agent = {
              settings = clusterSettings 2 "home";
              machines.theta = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    kubeNode = {
      vlans,
      memorySize,
    }: {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      # the phases run busybox pods (airgap: preload the image)
      services.${distro}.images = [busyboxImage];
      virtualisation = {
        inherit vlans memorySize;
        cores = 4;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [
          pkgs.kubectl
          pkgs.cilium-cli
          pkgs.tcpdump
          pkgs.curl
          pkgs.jq
          pkgs.util-linux
          (forge pkgs)
          (providerRoutes pkgs)
        ];
        etc."site-gateway/workload.json".text = workload;
      };
    };
    west = kubeNode {
      vlans = [1 2];
      memorySize = 4096;
    };
  in {
    alpha = west;
    beta = west;
    gamma = west;
    zeta = kubeNode {
      vlans = [4];
      memorySize = 4096;
    };
    # the LAN first (eth1), then the internet (eth2)
    theta = kubeNode {
      vlans = [4 3];
      memorySize = 3584;
    };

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
          ip -6 addr add ${publicGateway6}/64 dev eth1 nodad
          ip addr add ${privateGateway}/32 dev eth2
          ip addr add ${internetGateway4}/24 dev eth3
          ip -6 addr add fe80::c1/64 dev eth3 nodad
          ip -6 addr add ${internetGateway6}/64 dev eth3 nodad
          ${lib.concatMapStrings (name: ''
              ip route replace ${public4.${name}} dev eth1
              ip -6 route replace ${prefix6.${name}} via ${linkLocal.${name}} dev eth1
              ip route replace ${private4.${name}} dev eth2
            '')
            westNames}
          # The source check, by the sender's MAC: the sets are filled
          # by the suite (a node's addresses when it is seen, a pod
          # block when its route is made) and by the route hook (a
          # range of the other site, from the holder only).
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
        environment.systemPackages = [pkgs.iproute2 pkgs.nftables pkgs.tcpdump pkgs.jq];
        systemd.services.route-hook = {
          description = "The provider's route hook: a route of the private network to one server";
          wantedBy = ["multi-user.target"];
          after = ["stand-in-net.service"];
          requires = ["stand-in-net.service"];
          path = [pkgs.iproute2 pkgs.nftables pkgs.iputils];
          serviceConfig = {
            ExecStart = "${lib.getExe (routeHook pkgs)} ${lib.escapeShellArg (builtins.toJSON private4)}";
            Restart = "always";
            RestartSec = 1;
          };
        };
      };

    client = {pkgs, ...}:
      lib.recursiveUpdate (standIn {
        inherit pkgs;
        description = "A machine of the internet, behind the provider";
        script = ''
          echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
          ip -6 route flush dev eth0 || true
          ip route flush dev eth0 || true
          ip addr flush dev eth1
          ip addr add ${client4}/24 dev eth1
          ip -6 addr add fe80::c10/64 dev eth1 nodad
          ip -6 addr add ${client6}/64 dev eth1 nodad
          ip route replace default via ${internetGateway4} dev eth1
          ip -6 route replace default via ${internetGateway6} dev eth1 metric 10
        '';
      }) {
        virtualisation.vlans = [3];
        environment.systemPackages = [pkgs.curl pkgs.iproute2 pkgs.tcpdump (forge pkgs)];
        systemd.services.whoami = {
          description = "Answers with the address a request came from";
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = "${lib.getExe (whoami pkgs)} 8080";
            Restart = "always";
          };
        };
      };

    stranger = {pkgs, ...}:
      lib.recursiveUpdate (standIn {
        inherit pkgs;
        description = "A machine of the LAN that is no member of the site";
        script = ''
          echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
          ip -6 route flush dev eth0 || true
          ip route flush dev eth0 || true
          ip addr flush dev eth1
          ip addr add ${stranger4}/24 dev eth1
        '';
      }) {
        virtualisation.vlans = [4];
        environment.systemPackages = [pkgs.curl pkgs.iproute2 pkgs.tcpdump (forge pkgs)];
      };
  };

  testScript = ''
    import hashlib
    import json
    import re
    import time

    ${import ../../../../tests/ifstate-noop.nix}

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl --request-timeout=20s"
    west = [alpha, beta, gamma]
    east = [zeta, theta]
    by_name = {node.name: node for node in west + east}
    WEST = sorted(node.name for node in west)
    EAST = sorted(node.name for node in east)
    priv4 = ${builtins.toJSON private4}
    pub4 = ${builtins.toJSON public4}
    pub6 = ${builtins.toJSON public6}
    net6 = ${builtins.toJSON prefix6}
    lan4 = ${builtins.toJSON lan4}
    WEST_PODS = "${westPods}"
    EAST_PODS = "${eastPods}"
    REMOTE_OF_WEST = ["${lanSubnet}", EAST_PODS]
    MAC: dict = {}
    # a link is named after the site at its other end
    LINK = {"west": "sg-" + hashlib.sha256(b"home").hexdigest()[:8], "east": "sg-" + hashlib.sha256(b"cloud").hexdigest()[:8]}
    HOLDER_PROTO = "201"
    # the machine that answers kubectl for each cluster
    runner = {"west": alpha, "east": zeta}
    members = {"west": WEST, "east": EAST}


    def kubectl(cluster, arguments):
        return runner[cluster].succeed(f"{KUBECTL} {arguments}")


    def seen_address(body):
        """The client address an answer names, without brackets or the IPv4 mapping."""
        return body.strip().strip("[]").removeprefix("::ffff:")


    def url(address, path=""):
        host = f"[{address}]" if ":" in address else address
        return f"http://{host}:8080{path}"


    def pods(cluster, app):
        """The running pods of a DaemonSet: {node: {"name", "v4", "v6"}}."""
        items = json.loads(kubectl(cluster, f"get pods -l app={app} -o json"))["items"]
        found = {}
        for item in items:
            if item["metadata"].get("deletionTimestamp") or item["status"].get("phase") != "Running":
                continue
            ips = [entry["ip"] for entry in item["status"].get("podIPs", [])]
            v4 = [ip for ip in ips if ":" not in ip]
            v6 = [ip for ip in ips if ":" in ip]
            if len(v4) != 1 or len(v6) != 1:
                continue
            ready = [condition["status"] for condition in item["status"].get("conditions", []) if condition["type"] == "Ready"]
            if ready != ["True"]:
                continue
            found[item["spec"]["nodeName"]] = {"name": item["metadata"]["name"], "v4": v4[0], "v6": v6[0]}
        return found


    def wait_for_pods(cluster, app, on=None, timeout=600):
        """One ready pod of the DaemonSet on every named node."""
        wanted = sorted(on if on is not None else members[cluster])
        started = time.time()
        found = {}
        while time.time() - started < timeout:
            code, out = runner[cluster].execute(f"{KUBECTL} get pods -l app={app} -o name 2>/dev/null")
            found = pods(cluster, app) if code == 0 else {}
            if all(name in found for name in wanted):
                return {name: found[name] for name in wanted}
            time.sleep(3)
        raise AssertionError(f"{cluster}/{app}: after {timeout} s the ready pods are on {sorted(found)}, wanted {wanted}")


    def fetch(cluster, pod, target, path="/cgi-bin/ip", tries=1, wait=4):
        """wget from a pod: (exit code, body)."""
        command = f"{KUBECTL} exec {pod} -- wget -q -T {wait} -O - '{url(target, path)}' 2>&1"
        code, out = 1, ""
        for _ in range(tries):
            code, out = runner[cluster].execute(command)
            if code == 0:
                break
            time.sleep(1)
        return code, out.strip()


    def crosses(source_cluster, sources, targets, check, tries=1, label=""):
        """Every pod of one cluster asks every pod of the other: the peer sees the pod's own address."""
        for source in sorted(sources):
            for target in sorted(targets):
                code, out = fetch(source_cluster, sources[source]["name"], targets[target]["v4"], tries=tries)
                check(code == 0 and seen_address(out) == sources[source]["v4"], f"{label}the pod on {target} sees the pod on {source} at its own IPv4 address", f"{out[-120:]} expected {sources[source]['v4']}")


    def provider_knows(name):
        """The provider sees a server: its addresses are true from its two cards."""
        MAC[name] = {card: by_name[name].succeed(f"cat /sys/class/net/{card}/address").strip() for card in ["eth1", "eth2"]}
        provider.succeed(
            f"nft add element inet provider pub4 '{{ {MAC[name]['eth1']} . {pub4[name]}/32 }}' && "
            f"nft add element inet provider pub6 '{{ {MAC[name]['eth1']} . {net6[name]} }}' && "
            f"nft add element inet provider priv4 '{{ {MAC[name]['eth2']} . {priv4[name]}/32 }}'"
        )


    def provider_route(name, block4):
        """What the provider's cloud controller does for a Node (step 7): one
        route for its IPv4 pod block, which the provider then also takes as
        a source from that server."""
        provider.succeed(
            f"ip route replace {block4} via {priv4[name]} dev eth2 onlink && "
            f"nft add element inet provider priv4 '{{ {MAC[name]['eth2']} . {block4} }}'"
        )


    def provider_counters():
        counters = {}
        for entry in json.loads(provider.succeed("nft -j list counters table inet provider"))["nftables"]:
            if "counter" in entry:
                counters[entry["counter"]["name"]] = entry["counter"]["packets"]
        return counters


    def routed_to():
        """The provider's routes for the other site's ranges: {range: server}."""
        code, out = provider.execute("cat /run/route-hook.json 2>/dev/null")
        held = json.loads(out) if code == 0 and out.strip() else {}
        return {network: entry["target"] for network, entry in held.items()}


    def lease_holder():
        """The holder the Lease names, or None."""
        code, out = runner["west"].execute(f"{KUBECTL} -n kube-system get configmap floating-ip-gw -o jsonpath='{{.data.holderIdentity}}' 2>/dev/null")
        return out.strip() if code == 0 and out.strip() else None


    def holder_routes(node):
        """The routes a holder put into its link: [range]."""
        return sorted(route["dst"] for route in json.loads(node.succeed(f"ip -j -4 route show proto {HOLDER_PROTO}") or "[]"))


    def settled_holder(among, timeout=180):
        """Wait until the Lease, the provider's routes and one server's own
        routes name the same server of `among`; return its name."""
        started = time.time()
        seen = None
        while time.time() - started < timeout:
            name = lease_holder()
            routes = routed_to()
            seen = (name, routes)
            if name in among and all(routes.get(network) == name for network in REMOTE_OF_WEST):
                if holder_routes(by_name[name]) == sorted(REMOTE_OF_WEST):
                    return name
            time.sleep(1)
        raise AssertionError(f"after {timeout} s no server of {among} holds the Lease, the provider's routes and its own: {seen}")


    def handshake_age(node, link):
        """Seconds since the link's last handshake, or None."""
        out = node.succeed(f"wg show {link} latest-handshakes").split()
        if len(out) < 2 or out[1] == "0":
            return None
        return int(node.succeed("date +%s").strip()) - int(out[1])


    def sniff(taps, action, wait=10):
        """What cards see of a filter while an action runs: tcpdump's
        output per tap. A tap is (machine, card, filter, flags)."""
        for index, (machine, card, wire, flags) in enumerate(taps):
            machine.succeed(f"rm -f /tmp/sniff{index}; (timeout {wait} tcpdump -p {flags} -nli {card} '{wire}' > /tmp/sniff{index} 2>/tmp/sniff{index}.err &)")
        time.sleep(3)
        action()
        seen = []
        for index, (machine, card, wire, flags) in enumerate(taps):
            machine.succeed(f"for i in $(seq {wait + 3}); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
            seen.append(machine.succeed(f"cat /tmp/sniff{index}"))
        return seen


    def in_pod(node, pod_address, command):
        """Run a command of the node inside the network namespace of the pod that holds an address."""
        find = (
            "for pid in $(pgrep -f 'httpd -f -p 8080'); do "
            f"nsenter -t $pid -n ip -o addr show dev eth0 | grep -F ' {pod_address}/' >/dev/null && echo $pid && break; "
            "done"
        )
        pid = node.succeed(find).strip()
        assert pid, f"{node.name}: no pod process holds {pod_address}"
        return node.execute(f"nsenter -t {pid} -n {command} 2>&1")


    def filter_hits(node):
        """The source filter's counters, summed."""
        total = 0
        for line in node.succeed("clan-source-filter hits").splitlines():
            words = line.split()
            if len(words) >= 2 and words[1].isdigit():
                total += int(words[1])
        return total


    def refused_here(node, site):
        """Packets a node dropped because they claim an address of the
        linked site where the gateway does not hand it on: the source
        filter on a Cilium device, the site's table on every other link."""
        return filter_hits(node) + drops(node, f"inet site-{site}", "where the gateway does not hand it on")


    def longest_gap(log, interval):
        """The longest run of unanswered pings in a `ping` log: (seconds, sent, answered)."""
        answered = sorted(int(seq) for seq in re.findall(r"icmp_seq=(\d+) ttl=", log))
        if not answered:
            return None, 0, 0
        sent = max(answered[-1], max((int(seq) for seq in re.findall(r"icmp_seq=(\d+)", log)), default=0))
        gap = 0
        previous = answered[0]
        for seq in answered[1:]:
            gap = max(gap, seq - previous - 1)
            previous = seq
        gap = max(gap, sent - answered[-1])
        return round(gap * interval, 1), sent, len(answered)


    def netif_changes_nothing(node):
        code, preview = node.execute("netif-preview")
        print(preview)
        assert code == 0, f"{node.name}: IfState would change a live node:\n{preview}"
        node.succeed("systemctl start netif-drift.service")
        assert_ifstate_noop(node)


    provider.start()
    client.start()
    stranger.start()
    provider.wait_for_unit("stand-in-net.service", timeout=300)
    provider.wait_for_unit("route-hook.service", timeout=300)
    client.wait_for_unit("stand-in-net.service", timeout=300)
    stranger.wait_for_unit("stand-in-net.service", timeout=300)
    for node in west + east:
        node.start()
    # the provider knows its servers before they send their first packet
    for name in WEST:
        provider_knows(name)

    dump = ["ip -d -br link", "ip route", "ip -4 route show proto 201", "wg show all dump | cut -f1,2,4- | sed 's/^/wg /'", "nft list table inet provider", "cat /run/route-hook.log", f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} -n kube-system get configmap floating-ip-gw -o yaml", "journalctl -u floating-ip-gw --no-pager -l | tail -n 60", "journalctl -u ${serverUnit} -u ${agentUnit} --no-pager -l | tail -n 40", "nft list table inet site-cloud", "nft list table inet site-home", "clan-source-filter hits"]
    with state_dump_on_failure(west + east + [provider], extra=dump):
        with subtest("the two sites: every machine's links, and two clusters, each Ready on its own site"):
            for node in west + east:
                node.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=300)
            for node in west:
                node.wait_until_succeeds(f"ip -o addr show dev eth2 | grep -F ' {priv4[node.name]}/32 ' >/dev/null", timeout=300)
            for node in east:
                node.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {lan4[node.name]}/24 ' >/dev/null", timeout=300)
            theta.wait_until_succeeds("ip -o addr show dev eth2 | grep -F ' ${gateway4}/24 ' >/dev/null", timeout=300)
            alpha.wait_for_unit("${serverUnit}.service", timeout=900)
            zeta.wait_for_unit("${serverUnit}.service", timeout=900)
            for node in [beta, gamma]:
                node.wait_for_unit("${serverUnit}.service", timeout=900)
            theta.wait_for_unit("${agentUnit}.service", timeout=900)
            # The provider's routes follow the Nodes, as its cloud
            # controller's will (step 7).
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
            assert sorted(routed) == WEST, f"after 900 s only these Nodes hold an IPv4 pod block: {routed}"
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=120s", timeout=900)
            zeta.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/zeta node/theta --timeout=120s", timeout=900)
            for node in west + east:
                print_versions(node, ["kernel", "ifstate", "nftables", "${distro}"])
            for cluster in ["west", "east"]:
                runner[cluster].wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status", timeout=600)
                runner[cluster].wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
                kubectl(cluster, "apply -f /etc/site-gateway/workload.json")
            web = {cluster: wait_for_pods(cluster, "web") for cluster in ["west", "east"]}
            opened = {cluster: wait_for_pods(cluster, "open") for cluster in ["west", "east"]}
            print(f"FINDING pods: {web} {opened}")
            config = {cluster: json.loads(kubectl(cluster, "get configmap -n kube-system cilium-config -o json"))["data"] for cluster in ["west", "east"]}
            with soft_checks("two clusters") as check:
                for cluster, name, pod_range in [("west", "west", WEST_PODS), ("east", "east", EAST_PODS)]:
                    check(config[cluster].get("cluster-name") == name, f"the cluster {name} is its own cluster", str(config[cluster].get("cluster-name")))
                    check(config[cluster].get("routing-mode") == "native", f"{name} routes natively", str(config[cluster].get("routing-mode")))
                    # the link's MTU counts for the cluster's pods
                    pod_mtu = {"west": "${toString cloudPodMtu}", "east": "${toString podMtu}"}[cluster]
                    check(config[cluster].get("mtu") == pod_mtu, f"{name}: the pod MTU is {pod_mtu}, 16 under the cluster's smallest link", str(config[cluster].get("mtu")))
                    # a link is no Cilium device: the kernel forwards there
                    check(LINK[cluster] not in (config[cluster].get("devices") or "").split(), f"{name}: the link is no Cilium device", str(config[cluster].get("devices")))
                    names = sorted(item["metadata"]["name"] for item in json.loads(kubectl(cluster, "get nodes -o json"))["items"])
                    check(names == members[cluster], f"{name} holds exactly its own site's nodes", f"{names}")
            print("SITE_GATEWAY_SITES_OK")

        with subtest("the link: one holder by the Lease, the provider's routes at it, one WireGuard link between the holder and the LAN gateway, none inside the LAN"):
            holder = settled_holder(WEST)
            standbys = [name for name in WEST if name != holder]
            print(f"FINDING the holder is {holder}; the provider routes {routed_to()}; its log:\n{provider.succeed('cat /run/route-hook.log')}")
            theta.wait_until_succeeds(f"test \"$(wg show {LINK['east']} latest-handshakes | cut -f2)\" != 0", timeout=120)
            with soft_checks("the link") as check:
                for name in WEST:
                    node = by_name[name]
                    links = sorted(link["ifname"] for link in json.loads(node.succeed("ip -d -j link show")) if link.get("linkinfo", {}).get("info_kind") == "wireguard")
                    check(links == sorted([LINK["west"], "${nodeLink}"]), f"{name} holds exactly two WireGuard links: to the other site, and to its own site's nodes for IPv6 (D260)", f"{links}")
                    check(node.succeed(f"cat /sys/class/net/{LINK['west']}/mtu").strip() == "${toString linkMtu}", f"{name}: the link's MTU is ${toString linkMtu}")
                    peers = node.succeed(f"wg show {LINK['west']} allowed-ips").split("\t", 1)[1].split()
                    check(sorted(peers) == sorted([f"{address}/32" for address in lan4.values()] + [EAST_PODS]), f"{name}: the link admits the other site's nodes and pods, IPv4 only", f"{peers}")
                    # every machine sends the other site's ranges to the provider
                    for network in REMOTE_OF_WEST:
                        route = json.loads(node.succeed(f"ip -j -4 route show {network} proto boot"))
                        check(len(route) == 1 and route[0].get("gateway") == "${privateGateway}" and route[0].get("dev") == "eth2", f"{name}: {network} goes to the provider's gateway", f"{route}")
                check(holder_routes(by_name[holder]) == sorted(REMOTE_OF_WEST), f"the holder {holder} routes the other site's ranges into the link", f"{holder_routes(by_name[holder])}")
                age = handshake_age(by_name[holder], LINK["west"])
                check(age is not None and age < 180, f"the holder {holder} has a handshake", f"{age}")
                for name in standbys:
                    node = by_name[name]
                    check(holder_routes(node) == [], f"the standby {name} routes nothing into the link", f"{holder_routes(node)}")
                    sent = node.succeed(f"wg show {LINK['west']} transfer").split()
                    check(len(sent) == 3 and sent[2] == "0", f"the standby {name} sent nothing into the link", f"{sent}")
                    check(handshake_age(node, LINK["west"]) is None, f"the standby {name} has no handshake")
                # the LAN: one gateway, known at evaluation
                links = sorted(link["ifname"] for link in json.loads(theta.succeed("ip -d -j link show")) if link.get("linkinfo", {}).get("info_kind") == "wireguard")
                check(links == [LINK["east"]], "the LAN gateway holds exactly one WireGuard link", f"{links}")
                check(theta.succeed(f"cat /sys/class/net/{LINK['east']}/mtu").strip() == "${toString linkMtu}", "the LAN gateway's link has the MTU ${toString linkMtu}")
                links = [link["ifname"] for link in json.loads(zeta.succeed("ip -d -j link show")) if link.get("linkinfo", {}).get("info_kind") in ("wireguard", "vxlan", "geneve", "ipip", "gre")]
                check(links == [], "the LAN node that is no gateway holds no tunnel", f"{links}")
                endpoint = theta.succeed(f"wg show {LINK['east']} endpoints").split()
                check(len(endpoint) == 2 and endpoint[1] == f"[{pub6[holder]}]:${toString port}", "the LAN gateway talks to the holder's public IPv6 address", f"{endpoint}")
                for network in ["${network4}"]:
                    route = json.loads(zeta.succeed(f"ip -j -4 route show {network}"))
                    check(len(route) == 1 and route[0].get("gateway") == lan4["theta"], f"the LAN node sends {network} to the site's gateway", f"{route}")
                    route = json.loads(theta.succeed(f"ip -j -4 route show {network}"))
                    check(len(route) == 1 and route[0].get("dev") == LINK["east"], f"the LAN gateway routes {network} into the link", f"{route}")
            print("SITE_GATEWAY_LINK_OK")

        with subtest("pods cross: every pod of each cluster reaches every pod of the other on IPv4 with its own address; the other cluster's Service range does not cross"):
            with soft_checks("warm-up") as check:
                crosses("west", web["west"], web["east"], check, tries=30)
                crosses("east", web["east"], web["west"], check, tries=30)
            with soft_checks("pods cross") as check:
                crosses("west", web["west"], web["east"], check)
                crosses("east", web["east"], web["west"], check)
                # the control: a Service address is no address a link carries
                service = {cluster: kubectl(cluster, "get service web -o jsonpath='{.spec.clusterIP}'").strip() for cluster in ["west", "east"]}
                code, out = fetch("east", web["east"]["zeta"]["name"], service["east"], path="/cgi-bin/host", tries=5)
                check(code == 0, "control: a pod reaches its own cluster's Service", out[-120:])
                for cluster, other in [("west", "east"), ("east", "west")]:
                    for source in sorted(web[cluster]):
                        code, out = fetch(cluster, web[cluster][source]["name"], service[other], path="/cgi-bin/host")
                        check(code != 0, f"the pod on {source} does not reach the Service range of the cluster {other}", out[-120:])
            print("SITE_GATEWAY_PODS_OK")

        with subtest("nodes cross: a node reaches the other site's nodes with its own address, gets no node port there, and reaches a pod only when it is opened for the outside"):
            with soft_checks("nodes cross") as check:
                for name in WEST:
                    for other in EAST:
                        code, out = by_name[name].execute(f"ping -4 -c 2 -W 3 {lan4[other]} 2>&1")
                        check(code == 0, f"{name} reaches {other}", out[-160:])
                        code, out = by_name[other].execute(f"ping -4 -c 2 -W 3 {priv4[name]} 2>&1")
                        check(code == 0, f"{other} reaches {name}", out[-160:])
                asker = standbys[0]
                seen = sniff([(zeta, "eth1", "icmp[icmptype] == icmp-echo", "-Q in")], lambda: by_name[asker].execute(f"ping -4 -c 3 -W 2 {lan4['zeta']}"))[0]
                check(f"IP {priv4[asker]} > {lan4['zeta']}" in seen, f"zeta sees {asker} at its own private address", seen[-200:])
                # the kubelet's port: the cluster's servers', never the other site's
                code, _ = zeta.execute(f"timeout 4 bash -c '</dev/tcp/{lan4['theta']}/10250'")
                check(code == 0, "control: the server of the site reaches theta's kubelet port")
                code, _ = by_name[asker].execute(f"timeout 4 bash -c '</dev/tcp/{lan4['theta']}/10250'")
                check(code != 0, f"{asker}, a server of the other site, does not reach theta's kubelet port")
                code, _ = by_name[asker].execute(f"timeout 4 bash -c '</dev/tcp/{lan4['zeta']}/10250'")
                check(code != 0, f"{asker}, a server of the other site, does not reach zeta's kubelet port")
                code, _ = beta.execute(f"timeout 4 bash -c '</dev/tcp/{priv4['gamma']}/10250'")
                check(code == 0, "control: a node of the cloud site reaches gamma's kubelet port")
                code, _ = zeta.execute(f"timeout 4 bash -c '</dev/tcp/{priv4['gamma']}/10250'")
                check(code != 0, "zeta, a node of the other site, does not reach gamma's kubelet port")
                # a machine of the other site is the outside for a pod
                for machine, target_cluster in [(by_name[asker], "east"), (zeta, "west")]:
                    for target in sorted(web[target_cluster]):
                        code, out = machine.execute(f"curl -sS -m 4 {url(web[target_cluster][target]['v4'], '/cgi-bin/ip')} 2>&1")
                        check(code != 0, f"{machine.name} does not reach the pod on {target}, which is kept to the clusters", out[-120:])
                        code, out = machine.execute(f"curl -sS -m 4 {url(opened[target_cluster][target]['v4'], '/cgi-bin/ip')} 2>&1")
                        own = priv4.get(machine.name) or lan4.get(machine.name)
                        check(code == 0 and seen_address(out) == own, f"{machine.name} reaches the pod on {target} that is opened for the outside, with its own address", f"{out[-120:]} expected {own}")
            print("SITE_GATEWAY_NODES_OK")

        with subtest("between the sites only WireGuard is on the wire; inside each site the same request is in clear, without a tunnel"):
            asker = standbys[0]
            marker = "clear-text-marker-7391"
            taps = [
                # the internet: everything to and from the LAN gateway
                (provider, "eth3", "host ${gateway6} or host ${gateway4}", "-A"),
                # an inner address on the public side would be a leak
                (provider, "eth1", "net 10.0.0.0/8 or net ${lanSubnet}", ""),
                (provider, "eth3", "net 10.0.0.0/8 or net ${lanSubnet}", ""),
                # inside the cloud site: the standby to the holder, through the provider
                (provider, "eth2", f"tcp port 8080 and host {web['west'][asker]['v4']}", "-A"),
                # inside the LAN: the gateway to the node
                (zeta, "eth1", f"tcp port 8080 and host {web['west'][asker]['v4']}", "-A -Q in"),
            ]
            answers: list = []
            seen = sniff(taps, lambda: answers.append(fetch("west", web["west"][asker]["name"], web["east"]["zeta"]["v4"], path=f"/cgi-bin/host?{marker}", tries=3)))
            internet, public_inner, internet_inner, cloud, lan = seen
            packets = [line for line in internet.splitlines() if re.match(r"^\d\d:\d\d:\d\d\.\d+ ", line)]
            wireguard = [line for line in packets if ".${toString port} > " in line or ".${toString port}: " in line]
            # the LAN gateway's own lookups at public resolvers leave by the
            # same card: they are its own, not the sites'. Judged here is
            # what passes between a cloud server and the LAN gateway
            cloud_public = re.compile(r"2001:db8:1[1-3]:")
            other = [line for line in packets if line not in wireguard and cloud_public.search(line) and "ICMP6, neighbor" not in line]
            own = [line for line in packets if line not in wireguard and line not in other]
            print(f"FINDING the LAN gateway's own packets on that card (not judged): {len(own)}: {own[:3]}")
            print(f"FINDING on the internet: {len(packets)} packets, {len(wireguard)} of them WireGuard; others: {other[:5]}")
            with soft_checks("encrypted") as check:
                check(answers[0][0] == 0, "the request was answered", answers[0][1][-120:])
                check(len(wireguard) >= 4, "the request crossed the internet as WireGuard packets", f"{len(wireguard)}")
                check(other == [], "nothing else passed between the sites", f"{other[:5]}")
                check(marker not in internet and "cgi-bin" not in internet, "the request's text is not on the internet")
                check(public_inner.strip() == "" and internet_inner.strip() == "", "no inner address is on the public side", f"{public_inner[-200:]} {internet_inner[-200:]}")
                # the controls: the same request, readable where nothing is tunnelled
                check(marker in cloud and web["east"]["zeta"]["v4"] in cloud, "control: inside the cloud site the request is in clear, with both pod addresses", cloud[-300:])
                check(marker in lan and f"IP {web['west'][asker]['v4']}." in lan, "control: inside the LAN the request is in clear, from the pod's own address", lan[-300:])
            print("SITE_GATEWAY_ENCRYPTED_OK")

        with subtest("IPv6 does not cross: no answer for a pod's IPv6 address of the other cluster, and the link refuses an IPv6 packet"):
            with soft_checks("IPv6") as check:
                source = standbys[0]
                started = time.time()
                code, out = fetch("west", web["west"][source]["name"], web["east"]["zeta"]["v6"], wait=6)
                took = round(time.time() - started, 1)
                print(f"FINDING a west pod asking an east pod's IPv6 address: rc {code} after {took} s: {out[-160:]}")
                # the limit as it is: the pod's packet leaves by its node's
                # default route and nothing answers; no error comes back
                check(code != 0, "a west pod gets no answer from an east pod's IPv6 address", f"rc {code} after {took} s: {out[-160:]}")
                print(f"LIMIT IPv6 toward the other cluster ends in {'a timeout' if 'timed out' in out else 'an error'} for a west pod ({took} s)")
                started = time.time()
                code, out = fetch("east", web["east"]["zeta"]["name"], web["west"][source]["v6"], wait=6)
                took = round(time.time() - started, 1)
                print(f"FINDING an east pod asking a west pod's IPv6 address: rc {code} after {took} s: {out[-160:]}")
                check(code != 0, "an east pod gets no answer from a west pod's IPv6 address", f"rc {code} after {took} s: {out[-160:]}")
                print(f"LIMIT IPv6 toward the other cluster ends in {'a timeout' if 'timed out' in out else 'an error'} for an east pod ({took} s)")
                # the control: the same pair on IPv4
                code, out = fetch("west", web["west"][source]["name"], web["east"]["zeta"]["v4"])
                check(code == 0, "control: the same pod reaches the same pod on IPv4", out[-120:])
                # an IPv6 packet pushed at the link by hand
                for machine, cluster, site in [(by_name[holder], "west", "cloud"), (theta, "east", "home")]:
                    before = drops(machine, f"inet site-{site}", "link: IPv4 only")
                    code, out = machine.execute(f"ping -6 -c 2 -W 1 -I {LINK[cluster]} 2001:db8:1::21 2>&1")
                    after = drops(machine, f"inet site-{site}", "link: IPv4 only")
                    received = machine.succeed(f"wg show {LINK[cluster]} allowed-ips")
                    check(code != 0 and ":" not in received.split("\t", 1)[1], f"{machine.name}: the link carries no IPv6 packet and admits no IPv6 address", f"rc {code} {out[-120:]} drops +{after - before}")
                    route = machine.execute(f"ip -6 route show dev {LINK[cluster]}")[1].strip()
                    check(route == "", f"{machine.name}: no IPv6 route points into the link", route)
            print("SITE_GATEWAY_IPV6_OK")

        with subtest("the MTU: a packet of the link's size passes, one byte more is refused with a message that names the size, a TCP connection from a larger link is clamped to ${toString mss}"):
            asker = standbys[0]
            with soft_checks("mtu") as check:
                # pod to pod: each cluster's pods have their own MTU. The
                # answer has the size of the question, so what passes both
                # ways whole is the smaller one
                both = ${toString cloudPodMtu} - 28
                for node, source, target, pod_mtu in [(by_name[asker], web["west"][asker]["v4"], web["east"]["zeta"]["v4"], ${toString cloudPodMtu}), (zeta, web["east"]["zeta"]["v4"], web["west"][asker]["v4"], ${toString podMtu})]:
                    full = pod_mtu - 28
                    shown = in_pod(node, source, "ip -o link show dev eth0")[1]
                    check(f" mtu {pod_mtu} " in shown, f"the pod on {node.name} has the MTU {pod_mtu}", shown[:120])
                    code, out = in_pod(node, source, f"ping -4 -c 2 -W 3 -M do -s {both} {target}")
                    check(code == 0, f"a packet of {both + 28} bytes passes from the pod on {node.name} to the other site's pod", out[-200:])
                    code, out = in_pod(node, source, f"ping -4 -c 2 -W 3 -M do -s {full + 1} {target}")
                    check(code != 0 and "essage too long" in out, f"one byte more is refused in the pod on {node.name}, with a message", out[-200:])
                # node to node: the nodes' own links are larger than the link
                full = ${toString linkMtu} - 28
                for machine, target in [(by_name[asker], lan4["zeta"]), (zeta, priv4[asker])]:
                    code, out = machine.execute(f"ping -4 -c 2 -W 3 -M do -s {full} {target} 2>&1")
                    check(code == 0, f"a packet of the link's size (${toString linkMtu} bytes) passes from {machine.name}", out[-200:])
                    code, out = machine.execute(f"ping -4 -c 3 -W 3 -M do -s {full + 1} {target} 2>&1")
                    print(f"FINDING {machine.name}, one byte over the link: {out[-300:]}")
                    check(code != 0 and "${toString linkMtu}" in out and ("rag needed" in out or "essage too long" in out), f"one byte more from {machine.name} is refused with a message that names ${toString linkMtu}, not lost", out[-300:])
                # TCP from a node whose own link is larger: the gateway clamps
                target = opened["west"][asker]["v4"]
                answers = []
                seen = sniff([(provider, "eth2", f"tcp[tcpflags] & tcp-syn != 0 and host {target} and host {lan4['zeta']}", "-v")], lambda: answers.append(zeta.execute(f"curl -sS -m 10 -o /dev/null -w '%{{size_download}}' {url(target, '/big')} 2>&1")))[0]
                sizes = sorted(set(re.findall(r"mss (\d+)", seen)))
                print(f"FINDING the segment sizes of the connection, as the cloud site sees them: {sizes}")
                check(answers[0][0] == 0 and answers[0][1].strip() == "262144", "a file larger than any packet passes from a pod to a node of the other site", f"{answers[0]}")
                check("${toString mss}" in sizes and all(int(size) <= ${toString mss} for size in sizes), "the gateway clamps the connection to ${toString mss}", f"{sizes} {seen[-300:]}")
                check(zeta.succeed("cat /sys/class/net/eth1/mtu").strip() == "1500", "control: zeta's own link is 1500, so it offered more")
                for cluster in ["west", "east"]:
                    source = sorted(web[cluster])[0]
                    other = "east" if cluster == "west" else "west"
                    code, out = runner[cluster].execute(f"{KUBECTL} exec {web[cluster][source]['name']} -- sh -c \"wget -q -T 10 -O - '{url(web[other][sorted(web[other])[-1]]['v4'], '/big')}' | wc -c\" 2>&1")
                    check(code == 0 and out.strip() == "262144", f"a file larger than any packet passes between pods, from {cluster}", out[-120:])
            print("SITE_GATEWAY_MTU_OK")

        with subtest("guards: a machine of the LAN that is no member cannot use the gateway as a router; a sender that claims an address of the other site is dropped where the gateway does not hand it on"):
            with soft_checks("guards") as check:
                # a stranger routes the cloud site's range to the gateway
                stranger.succeed("ip route replace ${network4} via ${lan4.theta} dev eth1")
                target = priv4[standbys[0]]
                before = drops(theta, "inet site-home", "link: no sender of this site")
                seen = sniff([(by_name[standbys[0]], "eth2", "icmp and host ${stranger4}", "-Q in")], lambda: stranger.execute(f"ping -4 -c 3 -W 1 {target}"))[0]
                after = drops(theta, "inet site-home", "link: no sender of this site")
                check(seen.strip() == "" and after - before >= 3, "the gateway forwards nothing of a machine that is no member, and counts it", f"drops +{after - before}; at the target: {seen[-200:]}")
                code, out = zeta.execute(f"ping -4 -c 2 -W 2 {target} 2>&1")
                check(code == 0, "control: a member of the site reaches the same address through the gateway", out[-160:])
                # a sender on the LAN that claims a pod of the cloud site,
                # at the gateway's own LAN card
                forged = web["west"][standbys[0]]["v4"]
                mac = theta.succeed("cat /sys/class/net/eth1/address").strip()
                before = refused_here(theta, "home")
                stranger.succeed(f"forge eth1 {mac} {forged} {lan4['theta']} 47999")
                after = refused_here(theta, "home")
                check(after - before >= 3, "the LAN gateway drops a sender on its LAN card that claims a pod of the other site", f"+{after - before}")
                # the same frame at the node that is no gateway: it takes
                # the other site's senders from the gateway on this card
                mac = zeta.succeed("cat /sys/class/net/eth1/address").strip()
                target_pod = opened["east"]["zeta"]["v4"]
                pid = zeta.succeed(f"for pid in $(pgrep -f 'httpd -f -p 8080'); do nsenter -t $pid -n ip -o addr show dev eth0 | grep -F ' {target_pod}/' >/dev/null && echo $pid && break; done").strip()
                zeta.succeed(f"rm -f /tmp/podcap; (timeout 10 nsenter -t {pid} -n tcpdump -p -Q in -nli eth0 'udp dst port 47999' > /tmp/podcap 2>/dev/null &); sleep 3")
                before = refused_here(zeta, "home")
                stranger.succeed(f"forge eth1 {mac} {forged} {target_pod} 47999")
                zeta.succeed("for i in $(seq 13); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
                arrived = len([line for line in zeta.succeed("cat /tmp/podcap").splitlines() if f"IP {forged}.47998" in line])
                after = refused_here(zeta, "home")
                print(f"LIMIT on the LAN card of a node that is no gateway, a sender that claims a pod of the other site is not told apart from the gateway's hand-over: {arrived} of 3 forged frames reached a pod opened for the outside (dropped: +{after - before}). specs/site.md §6.1: nothing is true by the link alone on a `lan` site")
                check(arrived + (after - before) >= 3, "the forged frames at the node that is no gateway were either dropped or seen at the pod (the stated limit, printed above)", f"arrived {arrived}, dropped +{after - before}")
                # the internet claims a pod of the LAN site at a cloud node's public card
                victim = by_name[standbys[0]]
                gateway_mac = provider.succeed("cat /sys/class/net/eth3/address").strip()
                forged = web["east"]["zeta"]["v4"]
                before = refused_here(victim, "cloud")
                seen = sniff([(victim, "eth1", "udp dst port 47999", "-Q in")], lambda: (client.succeed(f"forge eth1 {gateway_mac} {forged} {pub4[victim.name]} 47999"), client.succeed(f"forge eth1 {gateway_mac} ${client4} {pub4[victim.name]} 47999")))[0]
                after = refused_here(victim, "cloud")
                check("IP ${client4}.47998" in seen and f"IP {forged}.47998" in seen, "control: the client's frames, forged or not, arrive on the node's public card", seen[-300:])
                check(after - before >= 3, f"{victim.name} drops a sender on its public card that claims a pod of the other site", f"+{after - before}")
                # a server of the private network that is not the holder
                # claims a pod of the LAN site: the provider's own check
                provider_mac = provider.succeed("cat /sys/class/net/eth2/address").strip()
                before = provider_counters()
                victim.succeed(f"forge eth2 {provider_mac} {forged} {priv4[standbys[1]]} 47999")
                after = provider_counters()
                check(after.get("spoof_priv", 0) - before.get("spoof_priv", 0) >= 3, "the provider drops a server that is not the holder and claims a pod of the other site", f"{before} {after}")
                seen = sniff([(by_name[standbys[1]], "eth2", "udp dst port 47999", "-Q in")], lambda: by_name[holder].succeed(f"forge eth2 {provider_mac} {forged} {priv4[standbys[1]]} 47999"))[0]
                check(f"IP {forged}.47998" in seen, "control: from the holder the provider takes the other site's addresses", seen[-200:])
                stranger.succeed("ip route del ${network4}")
            print("SITE_GATEWAY_GUARDS_OK")

        with subtest("an IfState reapply under the live link changes nothing: on the holder, a standby, the LAN gateway and the LAN node"):
            for node in [by_name[holder], by_name[standbys[0]], theta, zeta]:
                netif_changes_nothing(node)
            assert holder_routes(by_name[holder]) == sorted(REMOTE_OF_WEST), "the holder's routes are gone after the reapply"
            with soft_checks("after the reapply") as check:
                crosses("west", web["west"], web["east"], check, tries=5)
                crosses("east", web["east"], web["west"], check, tries=5)
            print("SITE_GATEWAY_IFSTATE_OK")

        with subtest("the holder dies: the Lease, the provider's routes and the link move to another server; the loss is measured; the old holder returns as a standby"):
            old = holder
            survivors = [name for name in WEST if name != old]
            runner["west"] = by_name[survivors[0]]
            far = survivors[1]
            interval = 0.2
            # both directions, between machines that stay up
            zeta.succeed(f"rm -f /tmp/loss; (ping -4 -i {interval} -W 1 -w 150 {priv4[far]} > /tmp/loss 2>&1 &)")
            by_name[far].succeed(f"rm -f /tmp/loss; (ping -4 -i {interval} -W 1 -w 150 {lan4['zeta']} > /tmp/loss 2>&1 &)")
            time.sleep(5)
            scan_before_stop(by_name[old])
            crashed = time.time()
            by_name[old].crash()
            holder = settled_holder(survivors, timeout=120)
            moved = round(time.time() - crashed, 1)
            reached = seconds_until(zeta, f"ping -4 -c 1 -W 1 {priv4[far]}", limit=120)
            time.sleep(10)
            zeta.succeed("pkill -INT -x ping || true")
            by_name[far].succeed("pkill -INT -x ping || true")
            time.sleep(1)
            to_cloud = longest_gap(zeta.succeed("cat /tmp/loss"), interval)
            to_lan = longest_gap(by_name[far].succeed("cat /tmp/loss"), interval)
            moves = provider.succeed("cat /run/route-hook.log")
            print(f"FINDING the holder {old} died: {holder} held the Lease, the provider's routes and its own {moved} s later. Loss zeta -> {far}: {to_cloud[0]} s ({to_cloud[2]} of {to_cloud[1]} answered); {far} -> zeta: {to_lan[0]} s ({to_lan[2]} of {to_lan[1]} answered). The provider's log:\n{moves}")
            standbys = [name for name in survivors if name != holder]
            with soft_checks("the holder moved") as check:
                check(holder != old and holder in survivors, f"another server holds the link: {holder}")
                check(all(target == holder for target in routed_to().values()), "the provider's routes point at the new holder", f"{routed_to()}")
                check(to_cloud[0] is not None and to_cloud[0] < 60 and to_cloud[2] > 20, "the LAN node lost the cloud site for under 60 s", f"{to_cloud}")
                check(to_lan[0] is not None and to_lan[0] < 60 and to_lan[2] > 20, "the cloud node lost the LAN site for under 60 s", f"{to_lan}")
                check(reached is not None, "the path is back without a hand", f"{reached}")
                endpoint = theta.succeed(f"wg show {LINK['east']} endpoints").split()
                check(len(endpoint) == 2 and endpoint[1] == f"[{pub6[holder]}]:${toString port}", "the LAN gateway now talks to the new holder", f"{endpoint}")
                for name in standbys:
                    check(holder_routes(by_name[name]) == [], f"the standby {name} routes nothing into the link")
                live = {name: web["west"][name] for name in survivors}
                crosses("west", live, web["east"], check, tries=10)
                crosses("east", web["east"], live, check, tries=10)
            # the old holder returns
            by_name[old].start()
            by_name[old].wait_for_unit("${serverUnit}.service", timeout=900)
            runner["west"].wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/{old} --timeout=10s", timeout=900)
            by_name[old].wait_for_unit("floating-ip-gw.service", timeout=300)
            runner["west"].wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=60s", timeout=600)
            kubectl("west", f"delete pod -l app=web --field-selector spec.nodeName={old},status.phase!=Running --ignore-not-found --wait=false")
            kubectl("west", f"delete pod -l app=open --field-selector spec.nodeName={old},status.phase!=Running --ignore-not-found --wait=false")
            # a pod of the rebooted node keeps its name and gets a new
            # address: wait until the API names the address the pod holds
            started = time.time()
            while True:
                web["west"] = wait_for_pods("west", "web")
                opened["west"] = wait_for_pods("west", "open")
                held = by_name[old].execute("for pid in $(pgrep -f 'httpd -f -p 8080'); do nsenter -t $pid -n ip -o -4 addr show dev eth0; done")[1]
                if all(f" {found[old]['v4']}/" in held for found in [web["west"], opened["west"]]):
                    break
                assert time.time() - started < 600, f"{old}: the API names {web['west'][old]} and {opened['west'][old]}, the pods hold {held}"
                time.sleep(3)
            with soft_checks("the old holder is a standby") as check:
                # it does not take the link back: nothing moves twice
                time.sleep(20)
                check(lease_holder() == holder, f"the Lease stays with {holder}", f"{lease_holder()}")
                check(holder_routes(by_name[old]) == [], f"{old} routes nothing into the link", f"{holder_routes(by_name[old])}")
                check(all(target == holder for target in routed_to().values()), "the provider's routes stay", f"{routed_to()}")
                crosses("west", web["west"], web["east"], check, tries=30)
                crosses("east", web["east"], web["west"], check, tries=30)
            standbys = [name for name in WEST if name != holder]
            print("SITE_GATEWAY_HOLDER_MOVES_OK")

        with subtest("the LAN gateway dies: nothing crosses, each cluster keeps working; the link returns when the gateway does"):
            scan_before_stop(theta)
            theta.crash()
            time.sleep(5)
            with soft_checks("without the gateway") as check:
                source = standbys[0]
                started = time.time()
                code, out = fetch("west", web["west"][source]["name"], web["east"]["zeta"]["v4"])
                print(f"FINDING a west pod asking an east pod without the gateway: rc {code} after {round(time.time() - started, 1)} s: {out[-120:]}")
                check(code != 0, "a west pod does not reach an east pod", out[-120:])
                started = time.time()
                code, out = fetch("east", web["east"]["zeta"]["name"], web["west"][source]["v4"])
                print(f"FINDING an east pod asking a west pod without the gateway: rc {code} after {round(time.time() - started, 1)} s: {out[-120:]}")
                check(code != 0, "an east pod does not reach a west pod", out[-120:])
                # each cluster keeps working
                for target in standbys[1:] + [holder]:
                    code, out = fetch("west", web["west"][source]["name"], web["west"][target]["v4"], tries=3)
                    check(code == 0 and seen_address(out) == web["west"][source]["v4"], f"west: the pod on {source} reaches the pod on {target}", out[-120:])
                check(runner["west"].succeed(f"{KUBECTL} get nodes --no-headers | grep -c ' Ready '").strip() == "3", "west: three nodes are Ready")
                check(lease_holder() == holder, "west: the holder stays", f"{lease_holder()}")
                code, out = zeta.execute(f"{KUBECTL} get --raw /readyz 2>&1")
                check(code == 0 and "ok" in out, "east: the API answers", out[-120:])
                code, out = fetch("east", web["east"]["zeta"]["name"], opened["east"]["zeta"]["v4"], tries=3)
                check(code == 0 and seen_address(out) == web["east"]["zeta"]["v4"], "east: a pod reaches a pod", out[-120:])
            theta.start()
            returned = time.time()
            theta.wait_for_unit("${agentUnit}.service", timeout=900)
            back = seconds_until(zeta, f"ping -4 -c 1 -W 1 {priv4[standbys[0]]}", limit=600, interval=1)
            print(f"FINDING the LAN gateway returned: zeta reached the cloud site again {round(time.time() - returned, 1)} s after its power-on")
            assert back is not None, "the link did not return with the LAN gateway"
            zeta.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/theta --timeout=10s", timeout=900)
            zeta.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=60s", timeout=600)
            kubectl("east", "delete pod -l app=web --field-selector spec.nodeName=theta,status.phase!=Running --ignore-not-found --wait=false")
            kubectl("east", "delete pod -l app=open --field-selector spec.nodeName=theta,status.phase!=Running --ignore-not-found --wait=false")
            started = time.time()
            while True:
                web["east"] = wait_for_pods("east", "web")
                held = theta.execute("for pid in $(pgrep -f 'httpd -f -p 8080'); do nsenter -t $pid -n ip -o -4 addr show dev eth0; done")[1]
                if f" {web['east']['theta']['v4']}/" in held:
                    break
                assert time.time() - started < 600, f"theta: the API names {web['east']['theta']}, the pods hold {held}"
                time.sleep(3)
            with soft_checks("the link is back") as check:
                crosses("west", web["west"], web["east"], check, tries=30)
                crosses("east", web["east"], web["west"], check, tries=30)
                check(lease_holder() == holder, "the holder did not move", f"{lease_holder()}")
            print("SITE_GATEWAY_LAN_GATEWAY_OK")

    print("SITE_GATEWAY_OK")
  '';
}
