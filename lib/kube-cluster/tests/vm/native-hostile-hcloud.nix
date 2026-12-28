# <distro>-native-hostile-hcloud: the guards of a cluster on a site of
# kind `hcloud` under attack (specs/site.md §6, §9; D132, D151, D173).
# Three servers on the stand-in provider of <distro>-native-hcloud, and
# three hostile actors, none of which runs a service of this repo:
#   - `client`: a machine of the internet, behind the provider. The
#     stand-in lets it forge any source (the internet has no source
#     check);
#   - `stranger`: a server of the same private network that is no node.
#     The provider checks its sources as it checks a node's;
#   - a cluster admin with a wrong host policy.
#
# What it proves, each with a control that shows the check can fail:
#   - the guards are rendered for the site: the firewall matrix names
#     one card per family, the source filter is first on the public
#     card, every node loads its host policy and holds it in audit mode;
#   - the internet finds no port of a node on its public addresses, both
#     families (control: a port opened on purpose is found), and Cilium
#     logs an audit verdict for what the nftables rules drop;
#   - audit mode: the cluster's own flows produce no audit verdict; a
#     wrong policy (it denies etcd and the kubelet between the nodes)
#     logs audit verdicts and drops nothing;
#   - enforce mode: the API, etcd, the kubelet, node to node and pod
#     traffic go on, and a port that only the nftables rules had closed
#     is dropped by Cilium with its nftables rule opened (control: the
#     same port answers in audit mode, before and after);
#   - a restart of the Cilium agent: the audit setting is back, and how
#     long the node enforced in between is measured;
#   - the internet at a pod's public IPv6 address: closed unless the pod
#     is opened with the exact label; a forged source that is the node's
#     own address, its own pods or its /64, or an IPv4 source of the
#     private network, is dropped and counted by the source filter
#     (control: without the filter the node's own address reaches the
#     pod). So is a forged source of ANOTHER node or of its pods: no
#     node sends to another on the public card (D232);
#   - a server of the private network that is no node finds no port of a
#     node and no pod (control: an opened pod answers it), and the
#     provider drops the node address it forges.
# Shared by the k3s suite (services/k3s/tests/vm/native-hostile-hcloud.nix);
# the rke2 twin follows (D159).
{
  lib,
  distro,
}: let
  upper = lib.toUpper distro;
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit = "k3s";
  kubeletConfig = "/var/lib/rancher/${distro}/agent/kubelet.kubeconfig";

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
  # a server of the private network that is no node
  stranger4 = "10.0.0.50";
  client4 = "192.0.2.10";
  client6 = "2001:db8:c::10";
  # cilium.id 1: the derived IPv4 pod range, inside the network
  podRange4 = "10.1.0.0/16";
  privateMtu = 1450;
  # the nodes' link for IPv6 (D259)
  nodeLink = "sn-${builtins.substring 0 8 (builtins.hashString "sha256" "cloud")}";
  # 16 under the private card (DP-F16)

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
    # Pinned id (§6.2): keeps the ranges and the HAProxy ports stable.
    cilium.id = 1;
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

  # One frame with a chosen source address (UDP, or a TCP SYN with a
  # sixth argument `tcp`), written to a card below the queueing layer
  # (PACKET_QDISC_BYPASS): the sender's own firewall does not see it.
  forge = pkgs:
    pkgs.writers.writePython3Bin "forge" {flakeIgnore = ["E501"];} ''
      import ipaddress
      import socket
      import struct
      import sys

      card, next_mac, source, target, port = sys.argv[1:6]
      tcp = len(sys.argv) > 6 and sys.argv[6] == "tcp"


      def mac(text):
          return bytes.fromhex(text.replace(":", ""))


      def checksum(data):
          if len(data) % 2:
              data += b"\x00"
          total = sum(struct.unpack(f"!{len(data) // 2}H", data))
          while total >> 16:
              total = (total & 0xFFFF) + (total >> 16)
          return ~total & 0xFFFF


      src = ipaddress.ip_address(source)
      dst = ipaddress.ip_address(target)
      if tcp:
          # a SYN: sequence 1, header of 20 bytes, window 64240
          body = struct.pack("!HHIIBBHHH", 47998, int(port), 1, 0, 0x50, 0x02, 64240, 0, 0)
          protocol, at = 6, 16
      else:
          payload = b"forged-source-probe"
          body = struct.pack("!HHHH", 47998, int(port), 8 + len(payload), 0) + payload
          protocol, at = 17, 6
      length = len(body)
      if src.version == 4:
          pseudo = src.packed + dst.packed + struct.pack("!BBH", 0, protocol, length)
      else:
          pseudo = src.packed + dst.packed + struct.pack("!I3xB", length, protocol)
      body = body[:at] + struct.pack("!H", checksum(pseudo + body)) + body[at + 2:]
      if src.version == 4:
          head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + length, 0x1234, 0x4000, 64, protocol, 0, src.packed, dst.packed)
          head = head[:10] + struct.pack("!H", checksum(head)) + head[12:]
          kind = b"\x08\x00"
      else:
          head = struct.pack("!IHBB16s16s", 0x60000000, length, protocol, 64, src.packed, dst.packed)
          kind = b"\x86\xdd"
      if next_mac == "link":
          # a WireGuard link takes bare IP packets
          sock = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM)
          for _ in range(3):
              sock.sendto(head + body, (card, int.from_bytes(kind, "big")))
          sys.exit(0)
      own = open(f"/sys/class/net/{card}/address").read().strip()
      frame = mac(next_mac) + mac(own) + kind + head + body
      sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
      # SOL_PACKET, PACKET_QDISC_BYPASS
      sock.setsockopt(263, 20, 1)
      sock.bind((card, 0))
      for _ in range(3):
          sock.send(frame)
    '';

  # The audit option of this node's host endpoint, as the agent says it
  # (the question the unit of D173 asks): Enabled or Disabled.
  hostAudit = pkgs:
    pkgs.writeShellApplication {
      name = "host-audit";
      runtimeInputs = [pkgs.curl pkgs.jq];
      text = ''
        api() { curl -sf --max-time 5 --unix-socket /var/run/cilium/cilium.sock "$@"; }
        id=$(api http://localhost/v1/endpoint | jq -er '[.[] | select((.status.labels["security-relevant"] // []) | index("reserved:host")) | .id][0] // empty')
        # `host-audit loaded`: the option of the programs the agent last
        # loaded for the endpoint, once it has none left to build. The
        # config above is what the agent was asked for: it reads Enabled
        # as soon as the write is taken, before any program follows it.
        if [ "''${1:-}" = loaded ]; then
          api "http://localhost/v1/endpoint/$id" | jq -er 'select(.status.state == "ready") | .status.realized.options.PolicyAuditMode // empty'
        else
          api "http://localhost/v1/endpoint/$id/config" | jq -er '[.. | objects | .PolicyAuditMode? // empty][0] // empty'
        fi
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
  service = name: selector: {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      inherit name;
      namespace = "default";
    };
    spec = {
      inherit selector;
      ports = [{port = 8080;}];
    };
  };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      # one pod per node that the guard keeps to the cluster
      (daemonSet "web" {})
      # a pod opened for the outside (H21)
      (daemonSet "open" {"clan.lol/outside" = "allow";})
      (service "web" {app = "web";})
      # the control of the Service checks: no pod carries this label
      (service "empty" {app = "nothing";})
    ];
  };

  # A cluster admin's wrong host policy: it denies etcd's peer port and
  # the kubelet between the nodes. A deny beats every allow.
  wrongPolicy = builtins.toJSON {
    apiVersion = "cilium.io/v2";
    kind = "CiliumClusterwideNetworkPolicy";
    metadata.name = "wrong";
    spec = {
      description = "The suite's wrong host policy.";
      nodeSelector = {};
      ingressDeny = [
        {
          fromEntities = ["remote-node"];
          toPorts = [
            {
              ports = [
                {
                  port = "2380";
                  protocol = "TCP";
                }
                {
                  port = "10250";
                  protocol = "TCP";
                }
              ];
            }
          ];
        }
      ];
    };
  };

  # A machine that runs none of the repo's services: its addresses are
  # set by one unit, as the probe did.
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
in {
  name = "${distro}-native-hostile-hcloud";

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
          stranger = {};
        };

      instances = {
        # the provider's two cards, as a static cloud server holds them
        # (D169): a /32 and an on-link gateway on each, the routed /64
        # on the public one, MTU 1450 and the route to the network on
        # the private one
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
      # the phases run busybox pods (airgap: preload the image)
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
          pkgs.bpftools
          (forge pkgs)
          (hostAudit pkgs)
        ];
        etc = {
          "native-hostile/workload.json".text = workload;
          "native-hostile/wrong-policy.json".text = wrongPolicy;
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
          ip route replace ${stranger4} dev eth2
          # The source check, by the sender's MAC: the sets are filled
          # by the suite (a node's addresses when it is seen, a pod
          # block when its route is made). `dropped4/6` remember what
          # was refused.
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
          ip -6 addr add fe80::c10/64 dev eth1 nodad
          ip -6 addr add ${client6}/64 dev eth1 nodad
          ip route replace default via 192.0.2.1 dev eth1
          ip -6 route replace default via 2001:db8:c::1 dev eth1 metric 10
        '';
      }) {
        virtualisation.vlans = [3];
        environment.systemPackages = [
          pkgs.curl
          pkgs.iproute2
          pkgs.tcpdump
          pkgs.nmap
          pkgs.netcat-openbsd
          (forge pkgs)
          # asks one URL five times a second and writes down each result
          (pkgs.writeShellApplication {
            name = "hole-probe";
            runtimeInputs = [pkgs.curl pkgs.coreutils];
            text = ''
              while :; do
                if curl -s -m 1 -o /dev/null "$1"; then
                  echo "$(date +%s.%N) ok"
                else
                  echo "$(date +%s.%N) refused"
                fi >>/tmp/probe
                sleep 0.2
              done
            '';
          })
        ];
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
        description = "A server of the private network that is no node";
        script = ''
          # the driver's management card must not offer a second default route
          echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
          ip -6 route flush dev eth0 || true
          ip route flush dev eth0 || true
          ip addr flush dev eth1
          ip link set eth1 mtu ${toString privateMtu}
          ip addr add ${stranger4}/32 dev eth1
          ip route replace ${privateGateway} dev eth1
          ip route replace ${network4} via ${privateGateway} dev eth1 onlink
        '';
      }) {
        virtualisation.vlans = [2];
        environment.systemPackages = [pkgs.curl pkgs.iproute2 pkgs.tcpdump pkgs.nmap pkgs.netcat-openbsd (forge pkgs)];
      };
  };

  testScript = ''
    import ipaddress
    import json
    import re
    import time

    ${import ../../../../tests/ifstate-noop.nix}

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    AS_KUBELET = "KUBECONFIG=${kubeletConfig} kubectl --request-timeout=10s"
    nodes = [alpha, beta, gamma]
    by_name = {node.name: node for node in nodes}
    NAMES = sorted(by_name)
    priv4 = ${builtins.toJSON private4}
    pub4 = ${builtins.toJSON public4}
    pub6 = ${builtins.toJSON public6}
    net6 = ${builtins.toJSON prefix6}
    NUMBER = ${builtins.toJSON number}
    C4 = "${client4}"
    C6 = "${client6}"
    POD4 = "${podRange4}"
    TUNNEL_KINDS = {"vxlan", "geneve", "wireguard", "ipip", "sit", "gre", "gretap", "ip6tnl", "ip6gre", "vti", "vti6"}
    MAC: dict = {}


    def predicted(name):
        """The rule of D170: block number N of the cluster's IPv4 range, N the
        host part of the node's private address; the /80 numbered 1 of the
        node's own /64."""
        host_part = int(ipaddress.ip_address(priv4[name])) % 256
        block4 = list(ipaddress.ip_network(POD4).subnets(new_prefix=24))[host_part]
        block6 = list(ipaddress.ip_network(net6[name]).subnets(new_prefix=80))[1]
        return (str(block4), str(block6))


    def seen_address(body):
        """The client address an answer names, without brackets or the IPv4 mapping."""
        return body.strip().strip("[]").removeprefix("::ffff:")


    def url(address, path=""):
        host = f"[{address}]" if ":" in address else address
        return f"http://{host}:8080{path}"


    def tunnel_links(machine):
        """The links of a tunnel kind on a machine: [(name, kind)]."""
        links = json.loads(machine.succeed("ip -d -j link show"))
        return sorted((link["ifname"], link.get("linkinfo", {}).get("info_kind")) for link in links if link.get("linkinfo", {}).get("info_kind") in TUNNEL_KINDS)


    def pod_blocks(names=None):
        """Each node's pod blocks as Kubernetes holds them: {node: (IPv4 block, IPv6 block)}."""
        items = json.loads(alpha.succeed(f"{KUBECTL} get nodes -o json"))["items"]
        blocks = {}
        for item in items:
            name = item["metadata"]["name"]
            if names is not None and name not in names:
                continue
            cidrs = item["spec"].get("podCIDRs", [])
            v4 = [cidr for cidr in cidrs if ":" not in cidr]
            v6 = [cidr for cidr in cidrs if ":" in cidr]
            assert len(cidrs) == 2 and len(v4) == 1 and len(v6) == 1, f"{name}: spec.podCIDRs is {cidrs}, not one block per family"
            blocks[name] = (v4[0], v6[0])
        return blocks


    def pods(app):
        """The running pods of a DaemonSet: {node: {"name", "v4", "v6"}}."""
        items = json.loads(alpha.succeed(f"{KUBECTL} get pods -l app={app} -o json"))["items"]
        found = {}
        for item in items:
            if item["metadata"].get("deletionTimestamp") or item["status"].get("phase") != "Running":
                continue
            ips = [entry["ip"] for entry in item["status"].get("podIPs", [])]
            v4 = [ip for ip in ips if ":" not in ip]
            v6 = [ip for ip in ips if ":" in ip]
            # a pod counts once it holds one address per family
            if len(v4) != 1 or len(v6) != 1:
                continue
            found[item["spec"]["nodeName"]] = {"name": item["metadata"]["name"], "v4": v4[0], "v6": v6[0]}
        return found


    def wait_for_pods(app, timeout=300):
        """One ready pod of the DaemonSet on every node, none of them ending."""
        started = time.time()
        found = {}
        while time.time() - started < timeout:
            ready = alpha.execute(f"{KUBECTL} get daemonset {app} -o jsonpath='{{.status.numberReady}}'")[1].strip()
            found = pods(app) if ready == "3" else {}
            if sorted(found) == NAMES:
                return found
            time.sleep(3)
        raise AssertionError(f"{app}: after {timeout} s the running pods are on {sorted(found)}")


    def fetch(pod, target, path="/cgi-bin/ip", tries=1):
        """wget from a pod: (exit code, body)."""
        command = f"{KUBECTL} exec {pod} -- wget -q -T 4 -O - {url(target, path)} 2>&1"
        code, out = 1, ""
        for _ in range(tries):
            code, out = alpha.execute(command)
            if code == 0:
                break
        return code, out.strip()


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
        route for its IPv4 pod block. The provider then also takes that
        block as a source from that server."""
        provider.succeed(
            f"ip route replace {block4} via {priv4[name]} dev eth2 onlink && "
            f"nft add element inet provider priv4 '{{ {MAC[name]['eth2']} . {block4} }}'"
        )


    def provider_unroute(name, block4):
        provider.succeed(
            f"ip route del {block4} && "
            f"nft delete element inet provider priv4 '{{ {MAC[name]['eth2']} . {block4} }}'"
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


    def capture(machine, card, wire, action, count=1, wait=12):
        """What a card receives of a filter while an action runs: tcpdump's lines.

        Only frames addressed to the card: the test's switch floods, so a
        card also sees what is sent to its neighbours' addresses.
        """
        own = machine.succeed(f"cat /sys/class/net/{card}/address").strip()
        machine.succeed(f"rm -f /tmp/cap; (timeout {wait} tcpdump -p -Q in -nli {card} -c {count} 'ether dst {own} and ({wire})' > /tmp/cap 2>/tmp/cap.err &); sleep 3")
        action()
        machine.succeed(f"for i in $(seq {wait + 3}); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
        return machine.succeed("cat /tmp/cap").strip()


    def pods_cross_nodes(web, check, tries=1, families=("v4", "v6"), only=None):
        """Every pod asks the pod on every other node: the peer sees the pod's own address."""
        for source in sorted(web):
            for target in sorted(web):
                if source == target or (only is not None and only not in (source, target)):
                    continue
                for family in families:
                    code, out = fetch(web[source]["name"], web[target][family], tries=tries)
                    check(code == 0 and seen_address(out) == web[source][family], f"the pod on {target} sees the pod on {source} at its own {family} address", f"{out[-120:]} expected {web[source][family]}")


    def pods_reach_the_internet(web, check, tries=1):
        """Every pod asks the client: it sees the node's public IPv4 address, and the pod's own IPv6 address."""
        for source in sorted(web):
            code, out = fetch(web[source]["name"], C4, path="/", tries=tries)
            check(code == 0 and seen_address(out) == pub4[source], f"the client sees the pod on {source} as its node's public IPv4 address", f"{out[-120:]} expected {pub4[source]}")
            code, out = fetch(web[source]["name"], C6, path="/", tries=tries)
            check(code == 0 and seen_address(out) == web[source]["v6"], f"the client sees the pod on {source} at the pod's own IPv6 address", f"{out[-120:]} expected {web[source]['v6']}")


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


    def netif_changes_nothing(node):
        code, preview = node.execute("netif-preview")
        print(preview)
        assert code == 0, f"{node.name}: IfState would change a live cluster node:\n{preview}"
        node.succeed("systemctl start netif-drift.service")
        assert_ifstate_noop(node)


    S4 = "${stranger4}"
    # the ports of the firewall matrix, and sshd's
    PORTS = [22, 2379, 2380, 4240, 4244, 6443, 9443, 10250]
    # a port no row names: the suite opens it in the nftables rules only
    HOLE = 4444
    MODE_UNIT = "${distro}-${distro}-host-policy-mode"
    OUTSIDERS = (C4, C6, S4)


    def agent_pod(name):
        return alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={name} -o name").strip()


    def verdicts(name, action, wait=14):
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


    def said(lines, action, port=None, source=None):
        """The ingress verdicts of one action, for a destination port and a source."""
        found = []
        for line in lines:
            if f"action {action}" not in line or "ingress" not in line:
                continue
            if port is not None and not re.search(rf":{port} tcp", line):
                continue
            if source is not None and source not in line:
                continue
            found.append(line)
        return found


    def refusals(lines):
        """Verdicts that are no `allow`, for a new connection of a sender that is no
        outsider. A TCP packet that opens nothing (no SYN) and still gets a verdict
        belongs to a connection Cilium holds no state of, one opened before the
        agent ran: the policy has no row for its client port. Those are printed
        as a finding (specs/site.md §6.2), not judged."""
        found = [line for line in lines if ("action audit" in line or "action deny" in line) and not any(f"{address}" in line for address in OUTSIDERS)]
        old = [line for line in found if " tcp " in line and not line.rstrip().endswith(" tcp SYN")]
        if old:
            print(f"FINDING verdicts for connections older than Cilium's state: {[line[-150:] for line in old][:6]}")
        return [line for line in found if line not in old]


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


    def http_code(machine, address, port, path):
        return machine.succeed(f"curl -sk -m 5 -o /dev/null -w '%{{http_code}}' {url(address, path).replace('http://', 'https://').replace(':8080', f':{port}')} || true").strip()[-3:]


    def hole(address):
        return url(address, "/").replace(":8080", f":{HOLE}")


    def reaches_hole(machine, address):
        """A machine asks the port the suite opened: (it answered, the address it saw)."""
        code, out = machine.execute(f"curl -sS -m 3 {hole(address)} 2>&1")
        return code == 0, seen_address(out)


    def filter_hits(node):
        """The source filter's counters: {deny entry: packets}, `own <link>` for the own-address rule."""
        counts = {}
        for line in node.succeed("clan-source-filter hits").splitlines():
            words = line.split()
            if len(words) == 2:
                counts[words[0]] = int(words[1])
            elif len(words) == 3 and words[2] == "own":
                counts[f"own {words[0]}"] = int(words[1])
        return counts


    def pod_capture(node, pod_address, wire, action, wait=14):
        """What a pod's own card receives of a filter while an action runs."""
        find = (
            "for pid in $(pgrep -f 'httpd -f -p 8080'); do "
            f"nsenter -t $pid -n ip -o addr show dev eth0 | grep -F ' {pod_address}/' >/dev/null && echo $pid && break; "
            "done"
        )
        pid = node.succeed(find).strip()
        assert pid, f"{node.name}: no pod process holds {pod_address}"
        node.succeed(f"rm -f /tmp/podcap; (timeout {wait} nsenter -t {pid} -n tcpdump -p -Q in -nli eth0 '{wire}' > /tmp/podcap 2>/tmp/podcap.err &); sleep 3")
        action()
        node.succeed(f"for i in $(seq {wait + 3}); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
        return node.succeed("cat /tmp/podcap").strip()


    def from_source(seen, source):
        """How many captured packets came from a source address."""
        return len([line for line in seen.splitlines() if f" {source}.47998 > " in line])


    def own_flows(web, opened):
        """The cluster's own flows, each a new connection: [(what, it worked, detail)]."""
        results = []
        api_ip = alpha.succeed(f"{KUBECTL} get service kubernetes -o jsonpath='{{.spec.clusterIP}}'").strip()
        for here, there in [(alpha, beta), (beta, alpha)]:
            for port, what in [(6443, "the API"), (2379, "etcd's client port"), (2380, "etcd's peer port"), (10250, "the kubelet"), (4240, "Cilium's health port")]:
                code, out = here.execute(f"nc -z -w 3 {priv4[there.name]} {port} 2>&1")
                results.append((f"{here.name} reaches {what} ({port}) of {there.name} on IPv4", code == 0, out.strip()[-80:]))
            code, out = here.execute(f"ping -4 -c 2 -W 2 {priv4[there.name]} 2>&1")
            results.append((f"{here.name} pings {there.name}", code == 0, out.strip()[-80:]))
            # the API server and its etcd member
            code, out = here.execute(f"{KUBECTL} get --raw='/readyz?verbose' 2>&1")
            results.append((f"the API server on {here.name} is ready with etcd", code == 0 and "[+]etcd ok" in out, out.strip()[-120:]))
            # the API server reaches the kubelet of the other node (exec)
            code, out = here.execute(f"{KUBECTL} exec {web[there.name]['name']} -- hostname 2>&1")
            results.append((f"exec from {here.name} into the pod on {there.name} (the kubelet)", code == 0 and out.strip() == web[there.name]["name"], out.strip()[-120:]))
            # a pod reaches the API through its ClusterIP, and a node's
            # ports that the matrix opens to pods
            # (busybox has no TLS: the API server's "400" to a plain request is its answer)
            code, out = here.execute(f"{KUBECTL} exec {web[here.name]['name']} -- wget -q -T 4 -O - http://{api_ip}:443/ 2>&1")
            results.append((f"the pod on {here.name} reaches the API's ClusterIP", "400" in out, out.strip()[-80:]))
            code, out = in_pod(here, web[here.name]["v4"], f"nc -z -w 3 {priv4[there.name]} 6443")
            results.append((f"the pod on {here.name} reaches the API on {there.name}", code == 0, out.strip()[-80:]))
            code, out = in_pod(here, web[here.name]["v4"], f"nc -z -w 3 {priv4[there.name]} 4244")
            results.append((f"the pod on {here.name} reaches Hubble's peer port on {there.name}", code == 0, out.strip()[-80:]))
        for source, target in [("alpha", "beta"), ("beta", "alpha")]:
            code, out = fetch(web[source]["name"], web[target]["v4"], tries=2)
            results.append((f"the pod on {source} reaches the pod on {target}", code == 0 and seen_address(out) == web[source]["v4"], out[-80:]))
        code, out = alpha.execute(f"{KUBECTL} get nodes --no-headers 2>&1")
        results.append(("every node is Ready", code == 0 and len([line for line in out.splitlines() if " Ready " in line]) == 3, out.strip()[-160:]))
        return results


    provider.start()
    client.start()
    stranger.start()
    provider.wait_for_unit("stand-in-net.service", timeout=300)
    client.wait_for_unit("stand-in-net.service", timeout=300)
    stranger.wait_for_unit("stand-in-net.service", timeout=300)
    for node in nodes:
        node.start()
    # the provider knows its servers before they send their first packet
    for name in NAMES:
        provider_knows(name)
    STRANGER_MAC = stranger.succeed("cat /sys/class/net/eth1/address").strip()
    provider.succeed(f"nft add element inet provider priv4 '{{ {STRANGER_MAC} . {S4}/32 }}'")

    with state_dump_on_failure(nodes + [provider], extra=["ip -d -br link", "ip route", "ip -6 route", "nft list table inet provider", "clan-source-filter hits", "host-audit", f"journalctl -u {MODE_UNIT} --no-pager -o cat | tail -n 20", f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} get ccnp", f"{KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg endpoint list", "journalctl -u ${serverUnit} --no-pager -l | tail -n 60"]):
        with subtest("the cluster is up before any attack: every node Ready, pods across nodes on both families"):
            for node in nodes:
                node.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {pub4[node.name]}/32 ' >/dev/null && ip -o addr show dev eth2 | grep -F ' {priv4[node.name]}/32 ' >/dev/null", timeout=300)
            for node in nodes:
                node.wait_for_unit("${serverUnit}.service", timeout=900)
            # the provider's routes follow the Nodes, as its cloud
            # controller's will (step 7)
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
            blocks = pod_blocks()
            assert blocks == {name: predicted(name) for name in NAMES}, f"the Nodes hold {blocks}"
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=120s", timeout=900)
            alpha.wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            for node in nodes:
                print_versions(node, ["kernel", "ifstate", "nftables", "${distro}"])
            observe("cilium version", alpha, "KUBECONFIG=${kubeconfig} cilium version")
            alpha.succeed(f"{KUBECTL} apply -f /etc/native-hostile/workload.json")
            web = wait_for_pods("web")
            opened = wait_for_pods("open")
            print(f"FINDING web pods: {web}")
            # the first packets wait for the endpoints' policy
            with soft_checks("warm-up") as check:
                pods_cross_nodes(web, check, tries=30)
            provider_forget()
            print("NATIVE_HOSTILE_HCLOUD_UP_OK")

        with subtest("the guards are rendered for the site: one card per family in the firewall matrix, the source filter first on the public card, the host policy in audit mode"):
            with soft_checks("rendered") as check:
                for node in nodes:
                    name = node.name
                    rules = node.succeed("nft list chain inet nixos-fw input-allow").splitlines()
                    rows4 = [line for line in rules if "ip saddr" in line and "dport" in line and "accept" in line]
                    rows6 = [line for line in rules if "ip6 saddr" in line and "dport" in line and "accept" in line]
                    check(rows4 and all('"eth2"' in line and '"eth1"' not in line for line in rows4), f"{name}: every IPv4 row of the matrix names the private card and not the public one", f"{len(rows4)} rows")
                    check(rows6 and all('"${nodeLink}"' in line and '"eth1"' not in line and '"eth2"' not in line for line in rows6), f"{name}: every IPv6 row of the matrix names the nodes' link and no card (D259)", f"{len(rows6)} rows")
                    config = node.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
                    sets = json.loads(node.succeed(f"cat {config}"))
                    check(sets["links"] == ["eth1"], f"{name}: the source filter is on the public card", f"{sets['links']}")
                    check(net6[name] in sets["deny"] and "${network4}" in sets["deny"], f"{name}: the filter denies the private network and the node's own /64 as sources", f"{sets['deny']}")
                    check(all(net6[other] in sets["deny"] for other in NAMES) and sets["allow"].get("eth1", []) == [], f"{name}: every node's /64 is denied on the public card, and nothing is at home there (D232)", f"{sets['allow']} {sets['deny']}")
                    check(node.execute(f"clan-source-filter check {config}")[0] == 0 and node.execute("bpftool net show dev eth1 | grep clan_src_filter >/dev/null")[0] == 0, f"{name}: the filter is first on the public card")
                    node.wait_until_succeeds('test "$(host-audit)" = Enabled', timeout=120)
                    check(node.succeed("host-audit").strip() == "Enabled", f"{name}: the host endpoint is in audit mode")
                    journal = node.succeed(f"journalctl -u {MODE_UNIT} --no-pager -o cat")
                    check("(audit)" in journal, f"{name}: the mode unit keeps audit mode", journal.strip()[-200:])
                    print(f"FINDING {name} mode unit: {journal.strip()[-300:]}")
                    listed = [line for line in alpha.succeed(f"{KUBECTL} -n kube-system exec {agent_pod(name)} -c cilium-agent -- cilium-dbg endpoint list").splitlines() if "reserved:host" in line]
                    print(f"FINDING {name} host endpoint: {listed}")
                    # the control: the pod guards are not audited (no
                    # agent-wide audit mode, D173)
                    mode = alpha.succeed(f"{KUBECTL} -n kube-system get configmap cilium-config -o jsonpath='{{.data.policy-audit-mode}}'").strip()
                    check(mode == "false", "control: the agent-wide audit mode is off", mode)
            print("NATIVE_HOSTILE_HCLOUD_RENDERED_OK")

        with subtest("the internet finds no port of a node on its public addresses; Cilium audits what the nftables rules drop"):
            # the control first: a port alpha opens on purpose, in the
            # nftables rules only (no row of the matrix, no host policy)
            alpha.succeed(f"nft insert rule inet nixos-fw input-allow tcp dport {HOLE} accept && clan-guard-digest record")
            alpha.succeed("systemctl start hole.service")
            alpha.wait_until_succeeds(f"ss -tln | grep ':{HOLE} ' >/dev/null", timeout=20)
            with soft_checks("the internet at node ports") as check:
                found4 = scan(client, pub4["alpha"])
                found6 = scan(client, pub6["alpha"], family="-6")
                # sshd's port is the deploy path: open to every sender where sshd runs
                check(verdict("NH01 a full TCP scan of alpha's public addresses finds the port opened on purpose and no port of the cluster", [port for port in found4 if port != 22] == [HOLE] and [port for port in found6 if port != 22] == [HOLE], f"IPv4 {found4}, IPv6 {found6}"), "a full TCP scan of alpha's public addresses finds the port opened on purpose and no port of the cluster", f"IPv4 {found4}, IPv6 {found6}")
                control("NH01 the same scan finds the port alpha opened on purpose, both families", HOLE in found4 and HOLE in found6, f"IPv4 {found4}, IPv6 {found6}")
                listed = ",".join(str(port) for port in PORTS)
                found4 = scan(client, pub4["beta"], ports=listed)
                found6 = scan(client, pub6["beta"], ports=listed, family="-6")
                check(verdict("NH01b no port of the matrix is open on beta's public addresses", [port for port in found4 + found6 if port != 22] == [], f"IPv4 {found4}, IPv6 {found6}"), "no port of the matrix is open on beta's public addresses", f"IPv4 {found4}, IPv6 {found6}")
                for name in NAMES:
                    for address in (pub4[name], pub6[name]):
                        for port, path in [(6443, "/api/v1/namespaces/kube-system/secrets"), (10250, "/pods")]:
                            code = http_code(client, address, port, path)
                            check(verdict(f"NH02 {name}:{port} gives the internet no answer on {address}", code == "000", f"HTTP {code}"), f"{name}:{port} gives the internet no answer on {address}", f"HTTP {code}")
                # the control of the data check: a member gets an answer
                code = http_code(beta, priv4["alpha"], 6443, "/api/v1/namespaces/kube-system/secrets")
                check(control("NH02 control: the API answers the same request from a member", code in ("401", "403"), f"HTTP {code}"), "control: the API answers the same request from a member", f"HTTP {code}")
                code = http_code(beta, priv4["alpha"], 10250, "/pods")
                check(control("NH02 control: the kubelet answers the same request from a server", code in ("401", "403"), f"HTTP {code}"), "control: the kubelet answers the same request from a server", f"HTTP {code}")
                # audit: Cilium judges the packet ahead of the nftables
                # rules, logs it and lets it pass; nftables drops it
                lines = verdicts("alpha", lambda: client.execute(f"nc -z -w 2 {pub6['alpha']} 10250 || true; nc -z -w 2 {pub4['alpha']} 10250 || true; curl -s -m 3 -o /dev/null {hole(pub6['alpha'])}"))
                print(f"FINDING verdicts on alpha for the client: {[line[-160:] for line in lines if C4 in line or C6 in line][:6]}")
                check(fact("NH03 Cilium on alpha logs an audit verdict for the client at the kubelet's port, both families", said(lines, "audit", 10250, C6) != [] and said(lines, "audit", 10250, C4) != [], f"{len(lines)} verdicts"), "Cilium on alpha logs an audit verdict for the client at the kubelet's port, both families", f"{len(lines)} verdicts")
                check(fact("NH03 in audit mode Cilium denies nothing of the client", said(lines, "deny", None, C6) == [] and said(lines, "deny", None, C4) == []), "in audit mode Cilium denies nothing of the client")
                answered, seen = reaches_hole(client, pub6["alpha"])
                check(fact("NH03 control: the port opened in the nftables rules answers the client while Cilium's verdict for it is `audit`: audit mode drops nothing", answered and seen == C6 and said(lines, "audit", HOLE, C6) != [], f"{answered} {seen}"), "control: the port opened in the nftables rules answers the client while Cilium's verdict for it is `audit`: audit mode drops nothing", f"{answered} {seen}")
            print("NATIVE_HOSTILE_HCLOUD_NODE_PORTS_OK")

        with subtest("audit mode: the cluster's own flows get no audit verdict; a wrong policy logs audit verdicts and drops nothing"):
            with soft_checks("the right policy") as check:
                for name in ["alpha", "beta"]:
                    results: list = []
                    lines = verdicts(name, lambda: results.extend(own_flows(web, opened)), wait=60)
                    for what, ok, detail in results:
                        check(ok, what, detail)
                    bad = refusals(lines)
                    check(fact(f"NH04 on {name} no flow of the cluster gets an audit verdict: the policy would drop none of them", bad == [], f"{[line[-160:] for line in bad][:8]}"), f"on {name} no flow of the cluster gets an audit verdict: the policy would drop none of them", f"{[line[-160:] for line in bad][:8]}")
                    other = "beta" if name == "alpha" else "alpha"
                    # the control: the monitor sees these flows
                    check(said(lines, "allow", 2380, priv4[other]) != [] and said(lines, "allow", 6443, priv4[other]) != [], f"control: on {name} the verdicts for etcd and the API from {other} are `allow`", f"{len(lines)} verdicts")
            alpha.succeed(f"{KUBECTL} apply -f /etc/native-hostile/wrong-policy.json")
            with soft_checks("a wrong policy") as check:
                lines: list = []
                connected: list = []
                for _ in range(8):
                    connected.clear()
                    lines = verdicts("alpha", lambda: connected.extend([beta.execute(f"nc -z -w 3 {priv4['alpha']} 2380")[0], beta.execute(f"nc -z -w 3 {priv4['alpha']} 10250")[0]]))
                    if said(lines, "audit", 2380, priv4["beta"]):
                        break
                check(fact("NH05 with the wrong policy Cilium on alpha logs audit verdicts for etcd's peer port and the kubelet from beta", said(lines, "audit", 2380, priv4["beta"]) != [] and said(lines, "audit", 10250, priv4["beta"]) != [], f"{[line[-140:] for line in lines][:6]}"), "with the wrong policy Cilium on alpha logs audit verdicts for etcd's peer port and the kubelet from beta", f"{[line[-140:] for line in lines][:6]}")
                check(fact("NH05 the connections the wrong policy would deny are made: nothing is dropped", connected == [0, 0], f"{connected}"), "the connections the wrong policy would deny are made: nothing is dropped", f"{connected}")
                check(fact("NH05 no verdict is `deny` in audit mode", said(lines, "deny") == []), "no verdict is `deny` in audit mode")
                # the cluster lives on under the wrong policy
                for _ in range(4):
                    time.sleep(5)
                    for node in nodes:
                        code, out = node.execute(f"{KUBECTL} get --raw='/readyz?verbose' 2>&1")
                        check(code == 0 and "[+]etcd ok" in out, f"the API server on {node.name} stays ready with etcd under the wrong policy", out.strip()[-120:])
                code, out = alpha.execute(f"{KUBECTL} get nodes --no-headers 2>&1")
                check(len([line for line in out.splitlines() if " Ready " in line]) == 3, "every node stays Ready under the wrong policy", out.strip()[-160:])
                code, out = alpha.execute(f"{KUBECTL} exec {web['beta']['name']} -- hostname 2>&1")
                check(code == 0, "exec into the pod on beta still works (the kubelet's port)", out.strip()[-120:])
            alpha.succeed(f"{KUBECTL} delete -f /etc/native-hostile/wrong-policy.json")
            with soft_checks("the wrong policy is gone") as check:
                lines = []
                for _ in range(8):
                    lines = verdicts("alpha", lambda: beta.execute(f"nc -z -w 3 {priv4['alpha']} 2380"))
                    if said(lines, "allow", 2380, priv4["beta"]):
                        break
                check(said(lines, "allow", 2380, priv4["beta"]) != [] and said(lines, "audit", 2380) == [], "without the wrong policy the verdict for etcd's peer port is `allow` again", f"{[line[-140:] for line in lines][:6]}")
            print("NATIVE_HOSTILE_HCLOUD_AUDIT_OK")

        with subtest("enforce mode: the cluster's own flows go on, and Cilium drops what only the nftables rules had closed"):
            with soft_checks("before enforcing") as check:
                for address, own in [(pub6["alpha"], C6), (pub4["alpha"], C4)]:
                    answered, seen = reaches_hole(client, address)
                    check(control(f"NH06 control: in audit mode the opened port answers the client on {address}", answered and seen == own, f"{answered} {seen}"), f"control: in audit mode the opened port answers the client on {address}", f"{answered} {seen}")
            for node in nodes:
                set_mode(node, "enforce")
            with soft_checks("enforce") as check:
                closed = seconds_until(client, f"! curl -s -m 2 -o /dev/null {hole(pub6['alpha'])}", limit=90, interval=1)
                check(verdict("NH06 in enforce mode the port no row names stops answering the client", closed is not None, f"after {closed} s"), "in enforce mode the port no row names stops answering the client", f"after {closed} s")
                for address in (pub6["alpha"], pub4["alpha"]):
                    answered, seen = reaches_hole(client, address)
                    check(verdict(f"NH06b the client does not reach the opened port on {address}", not answered, seen[-80:]), f"the client does not reach the opened port on {address}", seen[-80:])
                rule = alpha.succeed("nft list chain inet nixos-fw input-allow")
                check(f"tcp dport {HOLE} accept" in rule and alpha.execute(f"ss -tln | grep ':{HOLE} ' >/dev/null")[0] == 0, "control: the nftables rule for the port is still open and the listener still there: Cilium is what drops")
                lines = verdicts("alpha", lambda: client.execute(f"curl -s -m 2 -o /dev/null {hole(pub6['alpha'])} || true; curl -s -m 2 -o /dev/null {hole(pub4['alpha'])}"))
                check(fact("NH06 Cilium's verdict for the client at that port is `deny`, both families", said(lines, "deny", HOLE, C6) != [] and said(lines, "deny", HOLE, C4) != [], f"{[line[-140:] for line in lines][:6]}"), "Cilium's verdict for the client at that port is `deny`, both families", f"{[line[-140:] for line in lines][:6]}")
                for name in ["alpha", "beta"]:
                    results = []
                    lines = verdicts(name, lambda: results.extend(own_flows(web, opened)), wait=60)
                    for what, ok, detail in results:
                        check(fact(f"NH07 enforce: {what}", ok, detail), f"enforce: {what}", detail)
                    bad = refusals(lines)
                    check(fact(f"NH07 on {name} Cilium denies no flow of the cluster", bad == [], f"{[line[-160:] for line in bad][:8]}"), f"on {name} Cilium denies no flow of the cluster", f"{[line[-160:] for line in bad][:8]}")
                # the cluster holds for a while under enforcement
                time.sleep(30)
                for what, ok, detail in own_flows(web, opened):
                    check(ok, f"enforce, 30 s later: {what}", detail)
                code, out = alpha.execute("KUBECONFIG=${kubeconfig} cilium status 2>&1")
                check(code == 0, "Cilium is healthy under enforcement", out.strip()[-200:])
            for node in nodes:
                set_mode(node, "audit")
            with soft_checks("back to audit") as check:
                reopened = seconds_until(client, f"curl -s -m 2 -o /dev/null {hole(pub6['alpha'])}", limit=90, interval=1)
                check(reopened is not None, "control: back in audit mode the same port answers the client again", f"after {reopened} s")
            print("NATIVE_HOSTILE_HCLOUD_ENFORCE_OK")

        with subtest("the Cilium agent restarts: the audit setting is back, and the time the node enforced in between is measured (D173)"):
            old = agent_pod("alpha")
            before = int(alpha.succeed(f"journalctl -u {MODE_UNIT} --no-pager -o cat | wc -l").strip())
            client.succeed(f"rm -f /tmp/probe; systemd-run --unit=probe $(command -v hole-probe) '{hole(pub6['alpha'])}'")
            time.sleep(5)
            alpha.succeed(f"{KUBECTL} -n kube-system delete {old} --wait=false")
            alpha.wait_until_succeeds(
                f"test \"$({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name)\" != '{old}' && "
                f"{KUBECTL} -n kube-system wait --for=condition=Ready pod -l k8s-app=cilium --field-selector spec.nodeName=alpha --timeout=10s",
                timeout=600,
            )
            back = seconds_until(alpha, 'test "$(host-audit)" = Enabled', limit=90, interval=1)
            # The option reads Enabled once the agent took the write; the
            # host endpoint's programs follow with its next build. Until
            # the first build of the new agent ends the old agent's
            # programs judge (audit); that build may have started ahead
            # of the write, and then the node enforces until the build
            # after it. So the probe runs until the agent has no build
            # left for the host endpoint and its loaded programs audit.
            loaded = seconds_until(alpha, 'test "$(host-audit loaded)" = Enabled', limit=240, interval=1)
            answers = seconds_until(client, f"curl -s -m 2 -o /dev/null {hole(pub6['alpha'])}", limit=60, interval=1)
            time.sleep(10)
            client.succeed("systemctl stop probe")
            probes = [line.split() for line in client.succeed("cat /tmp/probe").splitlines() if line.strip()]
            refused = [float(stamp) for stamp, result in probes if result == "refused"]
            window = max(refused) - min(refused) if refused else 0.0
            journal = alpha.succeed(f"journalctl -u {MODE_UNIT} --no-pager -o cat | tail -n +{before + 1}")
            lost = "is Disabled" in journal or "Disabled -> Enabled" in journal
            print(f"FINDING agent restart on alpha: the audit option {'read Disabled after the restart and was set again' if lost else 'was kept'} (read Enabled after {back} s, loaded after {loaded} s more); {len(refused)} of {len(probes)} probes of the audited port were refused, over {window:.1f} s; the unit said: {journal.strip()[-300:]}")
            with soft_checks("agent restart") as check:
                check(len(probes) > 40 and probes[0][1] == "ok", "control: the probe of the audited port ran and answered before the restart", f"{len(probes)} probes")
                check(fact("NH08 after the agent's restart the host endpoint is in audit mode, and so are the programs the agent loaded for it", back is not None and loaded is not None and alpha.succeed("host-audit").strip() == "Enabled" and alpha.succeed("host-audit loaded").strip() == "Enabled", f"read after {back} s, loaded after {loaded} s more"), "after the agent's restart the host endpoint is in audit mode, and so are the programs the agent loaded for it", f"read after {back} s, loaded after {loaded} s more")
                check(answers is not None and probes[-1][1] == "ok" and [result for _, result in probes[-10:]] == ["ok"] * 10, "the audited port answers the client again after the restart", f"{probes[-10:]}")
                # Stated limit, bounded (specs/site.md §6.2): a node in
                # audit mode may enforce its host policy for one build of
                # the host endpoint after an agent restart.
                check(fact("NH08b LIMIT: around the agent's restart the node refuses the audited port for at most 60 s", window <= 60, f"{len(refused)} probes over {window:.1f} s"), "LIMIT: around the agent's restart the node refuses the audited port for at most 60 s", f"{len(refused)} probes over {window:.1f} s")
                alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=60s", timeout=300)
            # the new agent's endpoints
            web = wait_for_pods("web")
            opened = wait_for_pods("open")
            with soft_checks("pods after the restart") as check:
                pods_cross_nodes(web, check, tries=20)
            print("NATIVE_HOSTILE_HCLOUD_AGENT_RESTART_OK")

        with subtest("the internet at a pod's public IPv6 address: the gate decides, by the exact label (D132)"):
            with soft_checks("the gate") as check:
                for name in NAMES:
                    # the control first: the path works for a pod that is opened
                    code, out = client.execute(f"curl -sS -m 5 {url(opened[name]['v6'], '/cgi-bin/host')} 2>&1")
                    check(control(f"NH09 control: the client reaches the opened pod on {name} at its public IPv6 address", code == 0 and out.strip() == opened[name]["name"], out.strip()[-120:]), f"control: the client reaches the opened pod on {name} at its public IPv6 address", out.strip()[-120:])
                    code, out = client.execute(f"ping -6 -c 2 -W 2 {opened[name]['v6']} 2>&1")
                    check(code == 0, f"control: the opened pod on {name} answers the client's ping", out.strip()[-80:])
                    code, out = client.execute(f"curl -sS -m 5 {url(web[name]['v6'], '/cgi-bin/host')} 2>&1")
                    check(verdict(f"NH09 the client does not reach the pod on {name}", code != 0, out.strip()[-120:]), f"the client does not reach the pod on {name}", out.strip()[-120:])
                    code, out = client.execute(f"ping -6 -c 2 -W 2 {web[name]['v6']} 2>&1")
                    check(verdict(f"NH09b the pod on {name} does not answer the client's ping", code != 0, out.strip()[-80:]), f"the pod on {name} does not answer the client's ping", out.strip()[-80:])
                    found = scan(client, web[name]["v6"], ports="1-1024,8080", family="-6")
                    check(verdict(f"NH09c a scan of the pod on {name} finds no open port", found == [], f"{found}"), f"a scan of the pod on {name} finds no open port", f"{found}")
                # only the exact value opens
                target = web["alpha"]
                alpha.succeed(f"{KUBECTL} label pod {target['name']} clan.lol/outside=yes")
                time.sleep(20)
                code, out = client.execute(f"curl -sS -m 5 {url(target['v6'], '/cgi-bin/host')} 2>&1")
                check(verdict("NH10 a pod labelled clan.lol/outside=yes (not allow) does not answer the client", code != 0, out.strip()[-120:]), "a pod labelled clan.lol/outside=yes (not allow) does not answer the client", out.strip()[-120:])
                alpha.succeed(f"{KUBECTL} label --overwrite pod {target['name']} clan.lol/outside=allow")
                reached = seconds_until(client, f"curl -sS -m 3 -o /dev/null {url(target['v6'], '/cgi-bin/host')}", limit=90, interval=2)
                check(control("NH10 control: the same pod labelled clan.lol/outside=allow answers the client", reached is not None, f"after {reached} s"), "control: the same pod labelled clan.lol/outside=allow answers the client", f"after {reached} s")
                alpha.succeed(f"{KUBECTL} label pod {target['name']} clan.lol/outside-")
                refused_again = seconds_until(client, f"! curl -sS -m 3 -o /dev/null {url(target['v6'], '/cgi-bin/host')}", limit=90, interval=2)
                check(refused_again is not None, "without the label the pod refuses the client again", f"after {refused_again} s")
            print("NATIVE_HOSTILE_HCLOUD_GATE_OK")

        with subtest("forged sources from the internet: the filter drops what can never be true on the public card, another node's address and pods too"):
            gateway = provider.succeed("cat /sys/class/net/eth3/address").strip()
            target = web["alpha"]["v6"]
            own_node = pub6["alpha"]
            own_pod = opened["alpha"]["v6"]
            own_net = str(ipaddress.ip_network(net6["alpha"])[0x99])
            other_node = pub6["beta"]
            other_pod = web["beta"]["v6"]
            block6 = blocks["alpha"][1]
            private = [(priv4["beta"], f"{priv4['beta']}/32", "another node's private address"), (web["beta"]["v4"], POD4, "an IPv4 pod address"), (S4, "${network4}", "the address of a machine of the private network that is no node")]

            def fire(sources, to):
                for source in sources:
                    client.succeed(f"forge eth1 {gateway} {source} {to} 47999")

            def both():
                fire([own_node, own_pod, own_net, other_node, other_pod, C6], target)
                fire([source for source, _, _ in private], pub4["alpha"])

            link: list = []
            before = filter_hits(alpha)
            at_pod = pod_capture(alpha, target, "udp dst port 47999", lambda: link.append(capture(alpha, "eth1", "udp dst port 47999", both, count=200, wait=9)), wait=16)
            after = filter_hits(alpha)
            rose = {key: after.get(key, 0) - before.get(key, 0) for key in after}
            on_link = link[0]
            print(f"FINDING forged frames: at the pod {at_pod[-400:]!r}; filter counters rose {dict((key, value) for key, value in rose.items() if value)}")
            with soft_checks("forged sources") as check:
                check(control("NH11 control: the client's frames, forged or not, arrive on alpha's public card", from_source(on_link, C6) >= 1 and from_source(on_link, own_node) >= 1 and from_source(on_link, priv4["beta"]) >= 1, on_link[-300:]), "control: the client's frames, forged or not, arrive on alpha's public card", on_link[-300:])
                check(verdict("NH11 a source equal to the node's own address reaches no pod: the own-address rule drops and counts it", from_source(at_pod, own_node) == 0 and rose.get("own eth1", 0) >= 3, f"own eth1 +{rose.get('own eth1', 0)}"), "a source equal to the node's own address reaches no pod: the own-address rule drops and counts it", f"own eth1 +{rose.get('own eth1', 0)}")
                check(verdict("NH11b a source of the node's own pod block reaches no pod: dropped and counted", from_source(at_pod, own_pod) == 0 and rose.get(block6, 0) >= 3, f"{block6} +{rose.get(block6, 0)}"), "a source of the node's own pod block reaches no pod: dropped and counted", f"{block6} +{rose.get(block6, 0)}")
                check(verdict("NH11c a source of the node's own /64 reaches no pod: dropped and counted", from_source(at_pod, own_net) == 0 and rose.get(net6["alpha"], 0) >= 3, f"{net6['alpha']} +{rose.get(net6['alpha'], 0)}"), "a source of the node's own /64 reaches no pod: dropped and counted", f"{net6['alpha']} +{rose.get(net6['alpha'], 0)}")
                for source, entry, what in private:
                    check(verdict(f"NH11d {what} ({source}) on the public card is dropped and counted", rose.get(entry, 0) >= 3, f"{entry} +{rose.get(entry, 0)}"), f"{what} ({source}) on the public card is dropped and counted", f"{entry} +{rose.get(entry, 0)}")
                check(verdict("NH09d the client's own source does not reach the closed pod (the gate)", from_source(at_pod, C6) == 0), "the client's own source does not reach the closed pod (the gate)")
                # D232, D259: nodes speak to each other on the private
                # card, IPv6 inside WireGuard, so no true sender on the
                # public card has a node's /64. The
                # internet has no source check.
                beta_net = ipaddress.IPv6Network(net6["beta"])
                beta_hits = sum(value for key, value in rose.items() if "/" in key and ":" in key and ipaddress.IPv6Network(key).subnet_of(beta_net))
                check(control("NH12 control: both frames that name beta arrive on alpha's public card", from_source(on_link, other_node) >= 1 and from_source(on_link, other_pod) >= 1, on_link[-300:]), "control: both frames that name beta arrive on alpha's public card", on_link[-300:])
                check(verdict("NH12 a source that is another node's address, or a pod of another node, reaches no pod: dropped and counted", from_source(at_pod, other_node) == 0 and from_source(at_pod, other_pod) == 0 and beta_hits >= 2, f"node {from_source(at_pod, other_node)}, pod {from_source(at_pod, other_pod)}, {net6['beta']} +{beta_hits}"), "a source that is another node's address, or a pod of another node, reaches no pod: dropped and counted", f"node {from_source(at_pod, other_node)}, pod {from_source(at_pod, other_pod)}, {net6['beta']} +{beta_hits}")
            # the control of the filter: without it the node's own
            # address reaches the pod (Cilium names the sender `host`)
            config = alpha.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
            alpha.succeed("systemctl stop clan-guard-verifier.service")
            alpha.succeed("clan-source-filter detach eth1")
            open_pod = pod_capture(alpha, target, "udp dst port 47999", lambda: fire([own_node, own_pod, own_net, other_node, other_pod], target), wait=10)
            alpha.succeed("systemctl start clan-guard-verifier.service")
            back = seconds_until(alpha, f"clan-source-filter check {config}", limit=30)
            print(f"FINDING without the filter, at the pod: own address {from_source(open_pod, own_node)}, own pod block {from_source(open_pod, own_pod)}, own /64 {from_source(open_pod, own_net)}")
            with soft_checks("the filter is the wall") as check:
                check(control("NH11 control: with the filter detached the frame with the node's own address reaches the pod", from_source(open_pod, own_node) >= 1, open_pod[-300:]), "control: with the filter detached the frame with the node's own address reaches the pod", open_pod[-300:])
                check(control("NH12 control: with the filter detached the frames that name beta reach the pod", from_source(open_pod, other_node) >= 1 and from_source(open_pod, other_pod) >= 1, open_pod[-300:]), "control: with the filter detached the frames that name beta reach the pod", open_pod[-300:])
                check(back is not None, "the guard verifier attaches the filter again", f"after {back} s")
            print("NATIVE_HOSTILE_HCLOUD_FORGED_OK")

        with subtest("the nodes' link for IPv6: a node that holds a key cannot name another node or its pods, and a machine without a key gets no answer (D259)"):
            target = opened["alpha"]["v6"]
            true_pod = str(ipaddress.ip_network(blocks["gamma"][1])[0x7777])
            false_sources = [pub6["beta"], web["beta"]["v6"], str(ipaddress.ip_network(net6["gamma"])[0x99])]
            sources = [true_pod, *false_sources]

            def through_link():
                for source in sources:
                    # past Cilium and nftables on gamma: a stolen node does as it likes
                    gamma.succeed(f"forge ${nodeLink} link {source} {target} 47999")

            sent: list = []
            inside = pod_capture(alpha, target, "udp dst port 47999", lambda: sent.append(gamma.succeed("(timeout 8 tcpdump -Q out -nli ${nodeLink} -c 60 'udp dst port 47999' > /tmp/sent 2>/dev/null &); sleep 2") + (through_link() or "") + gamma.succeed("sleep 7; cat /tmp/sent")), wait=14)
            with soft_checks("the nodes' link") as check:
                check(control("NH16 control: gamma sends all of the frames into the link", all(from_source(sent[0], source) >= 1 for source in sources), sent[0][-300:]), "control: gamma sends all of the frames into the link", sent[0][-300:])
                check(control("NH16 control: the frame from gamma's own pod block reaches the pod on alpha", from_source(inside, true_pod) >= 1, inside[-300:]), "control: the frame from gamma's own pod block reaches the pod on alpha", inside[-300:])
                check(verdict("NH16 no frame of gamma that names beta, beta's pod or an address outside gamma's block arrives", all(from_source(inside, source) == 0 for source in false_sources), inside[-300:]), "no frame of gamma that names beta, beta's pod or an address outside gamma's block arrives", inside[-300:])
                # the port is the nodes' own
                counters_of = lambda: alpha.succeed("nft list chain inet nixos-fw input-allow | grep 51819 || true").strip()
                check(verdict("NH17 the link's port is open to the nodes' private addresses only", counters_of().endswith("accept") and priv4["beta"] in counters_of() and len(counters_of().splitlines()) == 1 and S4 not in counters_of(), counters_of()), "the link's port is open to the nodes' private addresses only", counters_of())
                # the switch floods: only what is sent to the stranger counts
                stranger.succeed("(timeout 12 tcpdump -nli eth1 'udp port 51819 or icmp' > /tmp/answers 2>/dev/null &); sleep 1")
                arrived = capture(alpha, "eth2", f"udp dst port 51819 and src host {S4}", lambda: stranger.succeed(f"for i in 1 2 3; do head -c 148 /dev/zero | nc -u -w 1 {priv4['alpha']} 51819 || true; done"), wait=8)
                shaken = [int(line.split()[1]) for line in alpha.succeed("wg show ${nodeLink} latest-handshakes").splitlines()]
                check(control("NH17 control: the stranger's packets arrive on alpha's private card, and alpha's link answered both other nodes, which hold a key", S4 in arrived and len(shaken) == 2 and all(shaken), f"{arrived[-200:]} {shaken}"), "control: the stranger's packets arrive on alpha's private card, and alpha's link answered both other nodes, which hold a key", f"{arrived[-200:]} {shaken}")
                stranger.succeed("for i in $(seq 15); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
                answers = [line for line in stranger.succeed("cat /tmp/answers").splitlines() if f"IP {priv4['alpha']}" in line and f" > {S4}" in line]
                check(verdict("NH17b a machine of the private network without a key gets no answer from it", answers == [], str(answers)), "a machine of the private network without a key gets no answer from it", str(answers))
            print("NATIVE_HOSTILE_HCLOUD_NODE_LINK_OK")

        with subtest("a server of the private network that is no node: no port of a node, no pod; the provider drops the node address it forges"):
            with soft_checks("the stranger") as check:
                # the control first: the stranger's path to a node works
                answered, seen = reaches_hole(stranger, priv4["alpha"])
                check(control("NH13 control: the port alpha opened on purpose answers the stranger, who is seen with its own address", answered and seen == S4, f"{answered} {seen}"), "control: the port alpha opened on purpose answers the stranger, who is seen with its own address", f"{answered} {seen}")
                listed = ",".join(str(port) for port in PORTS)
                for name in NAMES:
                    found = scan(stranger, priv4[name], ports=listed)
                    check(verdict(f"NH13 no port of the matrix is open for the stranger on {name}", [port for port in found if port != 22] == [], f"{found}"), f"no port of the matrix is open for the stranger on {name}", f"{found}")
                    for port, path in [(6443, "/api/v1/namespaces/kube-system/secrets"), (10250, "/pods")]:
                        code = http_code(stranger, priv4[name], port, path)
                        check(verdict(f"NH13b {name}:{port} gives the stranger no answer", code == "000", f"HTTP {code}"), f"{name}:{port} gives the stranger no answer", f"HTTP {code}")
                    code, out = stranger.execute(f"curl -sS -m 5 {url(opened[name]['v4'], '/cgi-bin/host')} 2>&1")
                    check(control(f"NH14 control: the opened pod on {name} answers the stranger (the provider routes the pod block)", code == 0 and out.strip() == opened[name]["name"], out.strip()[-120:]), f"control: the opened pod on {name} answers the stranger (the provider routes the pod block)", out.strip()[-120:])
                    code, out = stranger.execute(f"curl -sS -m 5 {url(web[name]['v4'], '/cgi-bin/host')} 2>&1")
                    check(verdict(f"NH14 the stranger does not reach the pod on {name}", code != 0, out.strip()[-120:]), f"the stranger does not reach the pod on {name}", out.strip()[-120:])
                    code, out = stranger.execute(f"ping -4 -c 2 -W 2 {web[name]['v4']} 2>&1")
                    check(verdict(f"NH14b the pod on {name} does not answer the stranger's ping", code != 0, out.strip()[-80:]), f"the pod on {name} does not answer the stranger's ping", out.strip()[-80:])
                lines = verdicts("alpha", lambda: stranger.execute(f"nc -z -w 2 {priv4['alpha']} 10250 || true; nc -z -w 2 {priv4['alpha']} 6443"))
                check(said(lines, "audit", 10250, S4) != [] and said(lines, "audit", 6443, S4) != [], "Cilium on alpha logs audit verdicts for the stranger at the kubelet and the API", f"{[line[-140:] for line in lines][:6]}")
                # forged sources: the provider checks the stranger as it
                # checks a node
                provider_forget()
                private_gateway = provider.succeed("cat /sys/class/net/eth2/address").strip()
                forged = [(priv4["alpha"], "a node's private address"), (web["alpha"]["v4"], "a pod's address")]

                def forge_all():
                    for source in [S4] + [source for source, _ in forged]:
                        stranger.succeed(f"forge eth1 {private_gateway} {source} {priv4['beta']} 47999")

                seen = capture(beta, "eth2", "udp dst port 47999", forge_all, count=60, wait=10)
                counters, sources = provider_drops()
                check(control("NH15 control: beta receives the stranger's frame with its own source", from_source(seen, S4) >= 1, seen[-300:]), "control: beta receives the stranger's frame with its own source", seen[-300:])
                for source, what in forged:
                    check(verdict(f"NH15 the provider drops the stranger's frame from {what} ({source})", from_source(seen, source) == 0 and source in sources, f"{sorted(sources)}"), f"the provider drops the stranger's frame from {what} ({source})", f"{sorted(sources)}")
                check(counters.get("spoof_priv", 0) >= 3 * len(forged), "the provider counted the forged frames", f"{counters}")
            provider_forget()
            alpha.succeed("systemctl stop hole.service")
            alpha.succeed(f"nft delete rule inet nixos-fw input-allow handle $(nft -a list chain inet nixos-fw input-allow | awk '/dport {HOLE} / {{print $NF}}') && clan-guard-digest record")
            with soft_checks("the cluster after the attacks") as check:
                for what, ok, detail in own_flows(web, opened):
                    check(ok, what, detail)
            print("NATIVE_HOSTILE_HCLOUD_STRANGER_OK")

    hostile_finish()
    print("${upper}_NATIVE_HOSTILE_HCLOUD_OK")
  '';
}
