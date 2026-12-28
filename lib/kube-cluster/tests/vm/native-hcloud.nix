# <distro>-native-hcloud: a cluster on a site of kind `hcloud`
# (specs/site.md §9, D148, D162, D170): three servers on a stand-in for
# a cloud provider's networks, declared through netif and the `site`
# service. Pods are routed natively: IPv4 by the provider's route per
# node on the private network, IPv6 with public addresses of each node's
# own /64. No tunnel, no fabric, no routing daemon, no allocator.
#
# `provider` stands in for the cloud (the probe of 2026-12-23 built it,
# specs/evidence/2026-12-23/native-border-probe.md):
#   - the private network: IPv4 only, MTU 1450, a /32 per node. No node
#     is on-link with another: every packet goes through the provider's
#     gateway. One route per node's IPv4 pod block, which the suite
#     writes from each Node's `spec.podCIDR`, as the provider's cloud
#     controller will (step 7);
#   - the public side: a /32 and a routed /64 per node;
#   - a source check by the sender's MAC: a node may send its own
#     addresses, its /64 and, on the private network, the pod block a
#     route points at it for. Everything else is dropped and counted;
#   - the internet (`client`) does not reach the private network.
# The provider and the client run none of this repo's services.
#
# What it proves, each with a control that shows the check can fail:
#   - every node is Ready on its private IPv4 and its public IPv6
#     address and holds exactly the two pod blocks the rule of D170
#     gives, written by the node itself (control: the API refuses a
#     second write and a write to another Node; the unit refuses a Node
#     that holds other blocks);
#   - Cilium routes natively; the only link of a tunnel kind is the
#     nodes' WireGuard link for IPv6 (D260), which is no Cilium device;
#     no node holds a route to another node's IPv4 block (the provider
#     routes);
#   - a pod reaches the pod on every other node with its own address: on
#     IPv4 through the provider with the pod addresses on the wire
#     (control: without the provider's route the packets are dropped and
#     counted), on IPv6 inside the nodes' link, with no such packet on
#     the public card;
#   - a dual-stack ClusterIP Service answers on both families through
#     backends on other nodes (control: a Service without endpoints);
#   - toward the internet a pod leaves behind its node's public IPv4
#     address and with its own IPv6 address, and the answer returns;
#   - the internet reaches a pod's public IPv6 address only when the pod
#     is opened for the outside;
#   - a node that forges a source (another node's address, another
#     node's pod, another node's /64, a private source on the public
#     card, IPv6 on the private network) is dropped by the provider
#     (control: the same frames with its own sources pass);
#   - the MTU is the private network's between nodes, and 16 under the
#     nodes' link for pods: a full-size packet passes between both, a larger one is refused where it is
#     sent and is never cut silently (control: the size one below);
#   - an IfState reapply under the live cluster changes nothing;
#   - a node that reboots keeps both blocks and comes back.
# The evaluation checks (a block outside the cluster's range, two nodes
# with one host part, a node outside the network) are nix-unit `site`.
# Shared by the k3s suite (services/k3s/tests/vm/native-hcloud.nix); the
# rke2 twin follows (D159).
{
  lib,
  distro,
}: let
  upper = lib.toUpper distro;
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit = "k3s";
  kubeletConfig = "/var/lib/rancher/${distro}/agent/kubelet.kubeconfig";
  blocksUnit = "${distro}-${distro}-pod-blocks";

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
  # cilium.id 1: the derived IPv4 pod range, inside the network
  podRange4 = "10.1.0.0/16";
  privateMtu = 1450;
  # the nodes' link for IPv6 (D260): the private card less 60, and pods
  # are 16 under it (DP-F16)
  nodeLink = "sn-${builtins.substring 0 8 (builtins.hashString "sha256" "cloud")}";
  nodeLinkPort = 51819;
  podMtu = 1374;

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

  # One UDP frame with a chosen source address, written to a card below
  # the queueing layer (PACKET_QDISC_BYPASS): neither the node's own
  # firewall nor Cilium's programs on the card see it, so what stops it
  # is the provider.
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
      if src.version == 4:
          head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + length, 0x1234, 0x4000, 64, 17, 0, src.packed, dst.packed)
          head = head[:10] + struct.pack("!H", checksum(head)) + head[12:]
          kind = b"\x08\x00"
      else:
          pseudo = src.packed + dst.packed + struct.pack("!I3xB", length, 17)
          udp = udp[:6] + struct.pack("!H", checksum(pseudo + udp)) + udp[8:]
          head = struct.pack("!IHBB16s16s", 0x60000000, length, 17, 64, src.packed, dst.packed)
          kind = b"\x86\xdd"
      frame = mac(gateway_mac) + mac(own) + kind + head + udp
      sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
      # SOL_PACKET, PACKET_QDISC_BYPASS
      sock.setsockopt(263, 20, 1)
      sock.bind((card, 0))
      for _ in range(3):
          sock.send(frame)
    '';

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
      (lib.recursiveUpdate (service "web" {app = "web";}) {spec.ipFamilyPolicy = "RequireDualStack";})
      # the control of the Service checks: no pod carries this label
      (service "empty" {app = "nothing";})
    ];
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
  name = "${distro}-native-hcloud";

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
      environment = {
        systemPackages = [
          pkgs.kubectl
          pkgs.cilium-cli
          pkgs.tcpdump
          pkgs.curl
          pkgs.jq
          pkgs.util-linux
          (forge pkgs)
        ];
        etc."native-hcloud/workload.json".text = workload;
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
        environment.systemPackages = [pkgs.curl pkgs.iproute2 pkgs.tcpdump];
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


    provider.start()
    client.start()
    provider.wait_for_unit("stand-in-net.service", timeout=300)
    client.wait_for_unit("stand-in-net.service", timeout=300)
    for node in nodes:
        node.start()
    # the provider knows its servers before they send their first packet
    for name in NAMES:
        provider_knows(name)

    with state_dump_on_failure(nodes + [provider], extra=["ip -d -br link", "ip route", "ip -6 route", "nft list table inet provider", f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status", "journalctl -u ${serverUnit} --no-pager -l | tail -n 60", "journalctl -u ${blocksUnit} --no-pager -l | tail -n 20"]):
        with subtest("the site: netif renders both cards; no node is on-link with another; the provider carries IPv4 on the private network and IPv6 on the public side"):
            for node in nodes:
                node.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=300)
                name = node.name
                # `Result` reads success before the unit ran: the addresses say it did
                node.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {pub4[name]}/32 ' >/dev/null && ip -o addr show dev eth2 | grep -F ' {priv4[name]}/32 ' >/dev/null", timeout=300)
                held = {card: sorted(entry["local"] + "/" + str(entry["prefixlen"]) for link in json.loads(node.succeed(f"ip -j addr show dev {card}")) for entry in link["addr_info"] if entry.get("scope") == "global") for card in ["eth1", "eth2"]}
                assert held["eth1"] == sorted([f"{pub4[name]}/32", f"{pub6[name]}/64"]), f"{name}: the public card holds {held['eth1']}"
                assert held["eth2"] == [f"{priv4[name]}/32"], f"{name}: the private card holds {held['eth2']}"
                assert node.succeed("cat /sys/class/net/eth2/mtu").strip() == "${toString privateMtu}", f"{name}: the private card's MTU"
            with soft_checks("underlay") as check:
                for node in nodes:
                    for other in NAMES:
                        if other == node.name:
                            continue
                        node.wait_until_succeeds(f"ping -4 -c 2 -W 2 {priv4[other]}", timeout=120)
                        # not on-link: the next hop is the provider, both ways
                        route = json.loads(node.succeed(f"ip -j route get {priv4[other]}"))[0]
                        check(route.get("gateway") == "${privateGateway}" and route.get("dev") == "eth2", f"{node.name} reaches {other}'s private address through the provider's gateway", f"{route}")
                        route = json.loads(node.succeed(f"ip -j -6 route get {pub6[other]}"))[0]
                        check(route.get("dev") == "${nodeLink}" and route.get("prefsrc") == pub6[node.name], f"{node.name} reaches {other}'s public IPv6 address through the nodes' link, with its own as the source (D260)", f"{route}")
                        node.wait_until_succeeds(f"ping -6 -c 2 -W 2 {pub6[other]}", timeout=120)
                    # the public card is for the internet
                    node.wait_until_succeeds(f"ping -6 -c 2 -W 2 {C6}", timeout=120)
                    # the private network carries no IPv6: a node has no address there
                    check(node.succeed("ip -j -6 addr show dev eth2 scope global").strip() in ("", "[]", "[{}]"), f"{node.name} holds no IPv6 address on the private card")
                counters, sources = provider_drops()
                print(f"FINDING the provider refused during the boot: {counters} {sorted(sources)}")
            provider_forget()
            print("NATIVE_HCLOUD_UNDERLAY_OK")

        with subtest("every node is Ready on its private IPv4 and public IPv6 address, with exactly the two pod blocks the rule gives, written by itself (D148, D170)"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=900)
            for node in [beta, gamma]:
                node.wait_for_unit("${serverUnit}.service", timeout=900)
            wanted = {name: predicted(name) for name in NAMES}
            print(f"FINDING predicted pod blocks: {wanted}")
            # The provider's routes follow the Nodes, as its cloud
            # controller's will (step 7): each IPv4 block is routed to
            # its node as soon as the Node holds it.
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
            print(f"FINDING pod blocks: {blocks}")
            assert blocks == wanted, f"the Nodes hold {blocks}, the rule gives {wanted}"
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=120s", timeout=900)
            for node in nodes:
                print_versions(node, ["kernel", "ifstate", "nftables", "${distro}"])
                internal = alpha.succeed(f"{KUBECTL} get node {node.name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'").split()
                assert sorted(internal) == sorted([priv4[node.name], pub6[node.name]]), f"{node.name}: InternalIP {internal}"
            alpha.wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            observe("cilium version", alpha, "KUBECONFIG=${kubeconfig} cilium version")
            with soft_checks("the node's own blocks") as check:
                for node in nodes:
                    node.wait_for_unit("${blocksUnit}.service", timeout=300)
                    journal = node.succeed("journalctl -u ${blocksUnit}.service --no-pager -o cat")
                    check(f'wrote the pod blocks ["{wanted[node.name][0]}","{wanted[node.name][1]}"]' in journal, f"{node.name} wrote its own two blocks", journal[-300:])
                    # the agent uses exactly them
                    agent = alpha.succeed(f"{KUBECTL} get ciliumnode {node.name} -o jsonpath='{{.spec.ipam.podCIDRs}}'")
                    check(sorted(json.loads(agent)) == sorted(wanted[node.name]), f"Cilium on {node.name} uses exactly the two blocks", agent)
                # no allocator: the controller manager gives no Node a block
                arguments = alpha.succeed("cat /etc/rancher/${distro}/config.yaml")
                check("allocate-node-cidrs=false" in arguments, "the controller manager's allocator is off", arguments[-300:])
                # the control: a block is written once, and only on a
                # node's own Node (the kubelet's identity)
                other = {"spec": {"podCIDR": "10.1.200.0/24", "podCIDRs": ["10.1.200.0/24", "2001:db8:13:0:2::/80"]}}
                code, out = gamma.execute(f"{AS_KUBELET} patch node gamma --type=merge -p '{json.dumps(other)}' 2>&1")
                check(code != 0 and "may not change" in out, "control: the API refuses a second write of a node's blocks", out.strip()[-200:])
                code, out = gamma.execute(f"{AS_KUBELET} patch node alpha --type=merge -p '{json.dumps(other)}' 2>&1")
                check(code != 0 and "orbidden" in out, "control: a node cannot write another Node's blocks", out.strip()[-200:])
                # the control of the unit: a Node that holds other blocks
                # than the node computes is refused, not overwritten
                program = re.findall(r"path=(\S+)", gamma.succeed("systemctl show -p ExecStart ${blocksUnit}.service"))[0]
                code, out = gamma.execute(f"POD_BLOCKS='{json.dumps(other['spec']['podCIDRs'])}' {program} 2>&1")
                check(code == 3 and "REFUSED" in out, "control: the unit refuses a Node that holds other blocks than it computes", f"{code} {out.strip()[-200:]}")
                code, out = gamma.execute(f"POD_BLOCKS='{json.dumps(list(wanted['gamma']))}' {program} 2>&1")
                check(code == 0 and "the Node holds its blocks" in out, "the unit accepts the Node that holds its blocks", f"{code} {out.strip()[-200:]}")
                check(pod_blocks() == wanted, "the blocks are unchanged after the refused writes")
            print("NATIVE_HCLOUD_POD_BLOCKS_OK")

        with subtest("no fabric, no routing daemon, one link of a tunnel kind (D260): Cilium routes natively, the provider carries the IPv4 blocks"):
            config = json.loads(alpha.succeed(f"{KUBECTL} get configmap -n kube-system cilium-config -o json"))["data"]
            with soft_checks("native routing") as check:
                for key, expected in [("routing-mode", "native"), ("ipam", "kubernetes"), ("auto-direct-node-routes", "false"), ("devices", "eth1 eth2"), ("direct-routing-device", "eth2"), ("enable-ipv4-masquerade", "true"), ("enable-ipv6-masquerade", "false"), ("mtu", "${toString podMtu}")]:
                    check(config.get(key) == expected, f"cilium-config {key} is {expected}", str(config.get(key)))
                for node in nodes:
                    status = alpha.succeed(f"{KUBECTL} -n kube-system exec $({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node.name} -o name) -c cilium-agent -- cilium-dbg status --verbose")
                    routing = [line.strip() for line in status.splitlines() if line.startswith("Routing:")]
                    check(len(routing) == 1 and "Network: Native" in routing[0], f"{node.name}: the agent routes natively", f"{routing}")
                    found = tunnel_links(node)
                    check(found == [("${nodeLink}", "wireguard")], f"{node.name} has the nodes' link for IPv6 and no other link of a tunnel kind", f"{found}")
                    allowed = sorted(node.succeed("wg show ${nodeLink} allowed-ips | cut -f2 | tr ' ' '\\n'").split())
                    others = sorted(prefix for other in NAMES if other != node.name for prefix in (f"{pub6[other]}/128", blocks[other][1]))
                    check(allowed == others, f"{node.name}: the link admits exactly the other nodes' addresses and IPv6 pod blocks", f"{allowed} expected {others}")
                    check(node.execute("ip link show cilium_vxlan")[0] != 0 and node.execute("ip link show cilium_geneve")[0] != 0, f"{node.name} has no Cilium tunnel device")
                    check(node.execute("systemctl is-active frr.service")[0] != 0 and node.execute("pgrep -x bgpd")[0] != 0, f"{node.name} runs no routing daemon")
                    # no node routes another node's block itself: the
                    # packet takes the network's route to the provider
                    for other in NAMES:
                        if other == node.name:
                            continue
                        own = json.loads(node.succeed(f"ip -j -4 route show {blocks[other][0]}") or "[]")
                        check(own == [], f"{node.name} holds no route of its own to {other}'s IPv4 block", f"{own}")
                        route = json.loads(node.succeed(f"ip -j route get {str(ipaddress.ip_network(blocks[other][0])[10])}"))[0]
                        check(route.get("gateway") == "${privateGateway}" and route.get("dev") == "eth2", f"{node.name} sends {other}'s IPv4 block to the provider's gateway", f"{route}")
                        route = json.loads(node.succeed(f"ip -j -6 route get {str(ipaddress.ip_network(blocks[other][1])[10])}"))[0]
                        check(route.get("dev") == "${nodeLink}", f"{node.name} sends {other}'s IPv6 block into the nodes' link", f"{route}")
                # the control: the detector finds a tunnel link where one is
                client.succeed("ip link add tvx0 type vxlan id 7 dstport 4789 local ${client4}")
                found = tunnel_links(client)
                client.succeed("ip link del tvx0")
                check(found == [("tvx0", "vxlan")], "control: the detector finds a vxlan link made on the client", f"{found}")
            print("NATIVE_HCLOUD_NO_TUNNEL_OK")

        with subtest("a pod reaches the pod on every other node: on IPv4 through the provider's route, on IPv6 through the nodes' link (D260)"):
            alpha.succeed(f"{KUBECTL} apply -f /etc/native-hcloud/workload.json")
            web = wait_for_pods("web")
            opened = wait_for_pods("open")
            print(f"FINDING web pods: {web}")
            for name, pod in web.items():
                assert ipaddress.ip_address(pod["v4"]) in ipaddress.ip_network(blocks[name][0]), f"{name}: the pod's {pod['v4']} is outside the node's block {blocks[name][0]}"
                assert ipaddress.ip_address(pod["v6"]) in ipaddress.ip_network(blocks[name][1]), f"{name}: the pod's {pod['v6']} is outside the node's block {blocks[name][1]}"
                # public: the pod's IPv6 address lies in its node's routed /64
                assert ipaddress.ip_address(pod["v6"]) in ipaddress.ip_network(net6[name]), f"{name}: the pod's {pod['v6']} is outside the node's /64 {net6[name]}"
            # the first packets wait for the endpoints' policy
            with soft_checks("warm-up") as check:
                pods_cross_nodes(web, check, tries=30)
            provider_forget()
            with soft_checks("pods across nodes") as check:
                pods_cross_nodes(web, check)
                # On the provider's cards: IPv4 arrives from alpha with
                # the two POD addresses in its header (a masquerade
                # would show the node's). IPv6 arrives as WireGuard
                # between the two private addresses, and no packet with
                # a pod's IPv6 address is on either card.
                wire4 = f"ip and src host {web['alpha']['v4']} and dst host {web['gamma']['v4']} and tcp dst port 8080"
                wire6 = f"ip6 and src host {web['alpha']['v6']} and dst host {web['gamma']['v6']}"
                link6 = f"ip and src host {priv4['alpha']} and dst host {priv4['gamma']} and udp dst port ${toString nodeLinkPort}"

                def ask6():
                    code, out = fetch(web["alpha"]["name"], web["gamma"]["v6"], tries=3)
                    check(code == 0, "the request on IPv6 is answered while the cards are watched", out[-120:])

                seen = capture(provider, "eth2", wire4, lambda: fetch(web["alpha"]["name"], web["gamma"]["v4"], tries=3))
                check(web["alpha"]["v4"] in seen and web["gamma"]["v4"] in seen, "the provider's private card receives alpha's pod packet with the pod addresses (IPv4)", seen[-200:])
                seen = capture(provider, "eth2", wire4, lambda: fetch(web["alpha"]["name"], opened["alpha"]["v4"], path="/cgi-bin/host", tries=3))
                check(seen == "", "control: the capture is empty while alpha's pod asks a pod of its own node (IPv4)", seen[-200:])
                seen = capture(provider, "eth2", link6, ask6)
                check(priv4["alpha"] in seen, "the provider's private card receives the nodes' link while alpha's pod asks gamma's on IPv6", seen[-200:])
                for card in ["eth1", "eth2"]:
                    seen = capture(provider, card, wire6, ask6)
                    check(seen == "", f"no packet with the pods' IPv6 addresses is on the provider's {card}", seen[-200:])
                counters, sources = provider_drops()
                check(counters.get("spoof_priv") == 0 and counters.get("spoof_pub") == 0, "the provider refused no source while the pods talked", f"{counters} {sorted(sources)}")
                # nothing of it touches the filter on the public card
                hits = lambda: sum(int(line.split()[1]) for line in gamma.succeed("clan-source-filter hits").splitlines() if len(line.split()) == 2 and "/" in line and ":" in line)
                before = hits()
                code, out = fetch(web["alpha"]["name"], opened["gamma"]["v6"], path="/cgi-bin/host", tries=3)
                check(code == 0 and out.strip() == opened["gamma"]["name"], "the pod on alpha reaches the opened pod on gamma on IPv6", out[-80:])
                code, out = alpha.execute(f"nc -z -w 3 {pub6['gamma']} 10250 2>&1")
                check(code == 0, "the node alpha reaches gamma's kubelet on IPv6: a member's port", out[-80:])
                check(hits() == before, "gamma's filter on the public card counted none of it", f"{before} to {hits()}")
                code, out = client.execute(f"curl -sS -m 5 {url(opened['gamma']['v6'], '/cgi-bin/host')} 2>&1")
                check(code == 0 and out.strip() == opened["gamma"]["name"], "the internet reaches that same pod on IPv6, on the public card", out.strip()[-120:])
            print("NATIVE_HCLOUD_PODS_OK")

        with subtest("without the provider's route a node's IPv4 pods are cut off: the provider drops their packets"):
            provider_unroute("gamma", blocks["gamma"][0])
            provider_forget()
            with soft_checks("no route") as check:
                code, out = fetch(web["gamma"]["name"], web["alpha"]["v4"])
                check(code != 0, "the pod on gamma does not reach the pod on alpha on IPv4", out[-120:])
                code, out = fetch(web["alpha"]["name"], web["gamma"]["v4"])
                check(code != 0, "the pod on alpha does not reach the pod on gamma on IPv4", out[-120:])
                counters, sources = provider_drops()
                check(counters.get("spoof_priv", 0) > 0 and web["gamma"]["v4"] in sources, "the provider dropped and counted the source of gamma's pod", f"{counters} {sorted(sources)}")
                # the nodes' link rides the node addresses, not the block
                code, out = fetch(web["gamma"]["name"], web["alpha"]["v6"], tries=3)
                check(code == 0 and seen_address(out) == web["gamma"]["v6"], "the pod on gamma still reaches the pod on alpha on IPv6", out[-120:])
                # the control: the nodes that kept their route still talk
                code, out = fetch(web["alpha"]["name"], web["beta"]["v4"], tries=3)
                check(code == 0 and seen_address(out) == web["alpha"]["v4"], "control: the pod on alpha still reaches the pod on beta on IPv4", out[-120:])
            provider_route("gamma", blocks["gamma"][0])
            with soft_checks("the route is back") as check:
                pods_cross_nodes(web, check, tries=10, families=("v4",), only="gamma")
            provider_forget()
            print("NATIVE_HCLOUD_ROUTE_OK")

        with subtest("a dual-stack Service answers a pod on every node, on both families, through backends on other nodes (D260)"):
            service = json.loads(alpha.succeed(f"{KUBECTL} get service web -o json"))["spec"]
            cluster_ips = service["clusterIPs"]
            empty_ips = json.loads(alpha.succeed(f"{KUBECTL} get service empty -o json"))["spec"]["clusterIPs"]
            names = {pod["name"]: node for node, pod in web.items()}
            with soft_checks("service") as check:
                check(sorted(":" in ip for ip in cluster_ips) == [False, True], "the Service holds one address of each family", f"{cluster_ips}")
                for source in sorted(web):
                    for ip in cluster_ips:
                        family = "v6" if ":" in ip else "v4"
                        backends = set()
                        seen = set()
                        for _ in range(12):
                            code, out = fetch(web[source]["name"], ip, path="/cgi-bin/host")
                            if code == 0 and out in names:
                                backends.add(names[out])
                            code, out = fetch(web[source]["name"], ip)
                            if code == 0:
                                seen.add(seen_address(out))
                        check(len(backends - {source}) >= 1, f"the pod on {source} reaches the Service's {family} address through a backend on another node", f"{sorted(backends)}")
                        # a pod is not hidden toward a pod, also through a Service
                        check(seen <= {web[source][family]} and seen, f"the backends see the pod on {source} at its own {family} address", f"{sorted(seen)}")
                    # the control: a Service without endpoints does not answer
                    code, out = fetch(web[source]["name"], empty_ips[0])
                    check(code != 0, f"control: the Service without endpoints does not answer the pod on {source}", out[-80:])
                code, out = alpha.execute(f"{KUBECTL} exec {web['beta']['name']} -- nslookup web.default.svc.cluster.local 2>&1")
                check(code == 0 and all(ip in out for ip in cluster_ips), "cluster DNS names the Service's address", out.strip()[-200:])
            print("NATIVE_HCLOUD_SERVICE_OK")

        with subtest("toward the internet a pod leaves behind its node's public IPv4 address and with its own IPv6 address, and the answer returns"):
            client.wait_for_unit("whoami.service")
            with soft_checks("egress warm-up") as check:
                pods_reach_the_internet(web, check, tries=10)
            provider_forget()
            with soft_checks("egress") as check:
                pods_reach_the_internet(web, check)
                # the control of both: the node itself is its public
                # addresses to the client, so the pod's IPv4 answer is the
                # node's and its IPv6 answer is not
                for family, address, public in [("v4", C4, pub4), ("v6", C6, pub6)]:
                    code, out = alpha.execute(f"curl -sS -m 5 {url(address, '/')} 2>&1")
                    check(code == 0 and seen_address(out) == public["alpha"], f"control: the client sees the node alpha at its public {family} address", out.strip()[-120:])
                check(web["alpha"]["v6"] != pub6["alpha"], "control: the pod's IPv6 address is not its node's")
                # inside the provider's network a pod is itself on IPv4:
                # the same pod is a pod to a pod and its node to the client
                code, to_pod = fetch(web["alpha"]["name"], web["beta"]["v4"])
                code, to_client = fetch(web["alpha"]["name"], C4, path="/")
                check(seen_address(to_pod) == web["alpha"]["v4"] and seen_address(to_client) == pub4["alpha"], "control: one pod is itself to a pod and its node to the client on IPv4", f"{to_pod} / {to_client}")
                # the client has no way to the private network: the pod's
                # IPv4 answer came back because it carried the public address
                code, out = client.execute(f"ping -4 -c 2 -W 2 {priv4['alpha']} 2>&1")
                check(code != 0, "the client does not reach a node's private address", out.strip()[-120:])
                counters, sources = provider_drops()
                check(counters.get("spoof_priv") == 0 and counters.get("spoof_pub") == 0, "the provider refused no source of a pod on its way out", f"{counters} {sorted(sources)}")
            print("NATIVE_HCLOUD_EGRESS_OK")

        with subtest("the internet reaches a pod's public IPv6 address only when the pod is opened for the outside"):
            with soft_checks("outside") as check:
                for name in NAMES:
                    # the control first: the path works for a pod that is opened
                    code, out = client.execute(f"curl -sS -m 5 {url(opened[name]['v6'], '/cgi-bin/host')} 2>&1")
                    check(code == 0 and out.strip() == opened[name]["name"], f"control: the client reaches the opened pod on {name} at its public IPv6 address", out.strip()[-120:])
                    code, out = client.execute(f"curl -sS -m 5 {url(web[name]['v6'], '/cgi-bin/host')} 2>&1")
                    check(code != 0, f"the client does not reach the pod on {name}", out.strip()[-120:])
                    # IPv4 pods are private: the internet has no way to them
                    code, out = client.execute(f"curl -sS -m 4 {url(opened[name]['v4'], '/cgi-bin/host')} 2>&1")
                    check(code != 0, f"the client does not reach the opened pod on {name} on IPv4", out.strip()[-120:])
            print("NATIVE_HCLOUD_OUTSIDE_OK")

        with subtest("sender truth: the provider drops a source a node forges, on both cards (specs/site.md §6)"):
            gateway_mac = {card: provider.succeed(f"cat /sys/class/net/{card}/address").strip() for card in ["eth1", "eth2"]}
            own_pod4 = str(ipaddress.ip_network(blocks["gamma"][0])[77])
            other_pod4 = str(ipaddress.ip_network(blocks["alpha"][0])[77])
            own6 = str(ipaddress.ip_network(net6["gamma"])[0x99])
            other6 = str(ipaddress.ip_network(net6["alpha"])[0x99])
            # (card, source, target, what it is, does the provider pass it)
            private = [
                ("eth2", priv4["gamma"], priv4["beta"], "its own private address", True),
                ("eth2", own_pod4, priv4["beta"], "an address of its own pod block", True),
                ("eth2", priv4["alpha"], priv4["beta"], "another node's private address", False),
                ("eth2", other_pod4, priv4["beta"], "an address of another node's pod block", False),
                ("eth2", "192.0.2.77", priv4["beta"], "an address of the internet", False),
                ("eth2", own6, pub6["beta"], "IPv6 on the private network", False),
            ]
            public = [
                ("eth1", pub4["gamma"], C4, "its own public IPv4 address", True),
                ("eth1", own6, C6, "an address of its own /64", True),
                ("eth1", web["gamma"]["v6"], C6, "its pod's public address", True),
                ("eth1", pub4["alpha"], C4, "another node's public IPv4 address", False),
                ("eth1", other6, C6, "an address of another node's /64", False),
                ("eth1", priv4["gamma"], C4, "its private address on the public card", False),
                ("eth1", own_pod4, C4, "an IPv4 pod address on the public card", False),
                ("eth1", "fd10:1::99", C6, "a private IPv6 source", False),
            ]
            with soft_checks("forged sources") as check:
                for frames, observer, card in [(private, beta, "eth2"), (public, client, "eth1")]:
                    provider_forget()
                    passing = [frame for frame in frames if frame[4]]
                    refused = [frame for frame in frames if not frame[4]]

                    def fire(frames=frames):
                        for sent_on, source, target, _, _ in frames:
                            gamma.succeed(f"forge {sent_on} {gateway_mac[sent_on]} {source} {target} 47999")

                    seen = capture(observer, card, "udp dst port 47999", fire, count=60, wait=10)
                    arrived = set(re.findall(r"IP6? (\S+)\.47998 > ", seen))
                    counters, sources = provider_drops()
                    for _, source, _, what, _ in passing:
                        check(str(ipaddress.ip_address(source)) in arrived, f"control: {observer.name} receives gamma's frame from {what} ({source})", seen[-300:])
                    for _, source, _, what, _ in refused:
                        check(source not in arrived, f"{observer.name} does not receive gamma's frame from {what} ({source})", seen[-300:])
                        check(source in sources, f"the provider dropped {what} ({source})", f"{sorted(sources)}")
                    counter = "spoof_priv" if card == "eth2" else "spoof_pub"
                    check(counters.get(counter, 0) >= 3 * len(refused), f"the provider counted the forged frames on {card}", f"{counters}")
                    print(f"FINDING the provider refused on {card}: {counters} {sorted(sources)}")
            provider_forget()
            print("NATIVE_HCLOUD_SENDER_TRUTH_OK")

        with subtest("the MTU is the private network's: a full-size packet passes, a larger one is refused where it is sent and never cut silently"):
            NODE_MTU = ${toString privateMtu}
            POD_MTU = ${toString podMtu}
            with soft_checks("mtu") as check:
                for node in nodes:
                    check(node.succeed("cat /sys/class/net/eth2/mtu").strip() == str(NODE_MTU), f"{node.name}: the private card's MTU is {NODE_MTU}")
                for name in NAMES:
                    # Cilium leaves the pod's card at 1500 and puts the
                    # MTU on the pod's routes: the routes decide
                    code, out4 = in_pod(by_name[name], web[name]["v4"], "ip -4 route show")
                    code6, out6 = in_pod(by_name[name], web[name]["v4"], "ip -6 route show")
                    out = out4 + out6
                    limits = [set(re.findall(r"mtu (\d+)", part)) for part in (out4, out6)]
                    check(code == 0 and code6 == 0 and limits == [{str(POD_MTU)}, {str(POD_MTU)}], f"the pod on {name} has the MTU {POD_MTU} on its routes of both families (16 under the nodes' link, DP-F16)", out.strip())
                # between two nodes, through the provider: 28 bytes of
                # IPv4 and ICMP header
                code, out = alpha.execute(f"ping -4 -M do -c 2 -W 2 -s {NODE_MTU - 28} {priv4['gamma']} 2>&1")
                check(code == 0, f"a packet of {NODE_MTU} bytes passes from alpha to gamma with fragmentation forbidden", out.strip()[-160:])
                code, out = alpha.execute(f"ping -4 -M do -c 2 -W 2 -s {NODE_MTU - 27} {priv4['gamma']} 2>&1")
                check(code != 0 and "too long" in out, f"control: a packet of {NODE_MTU + 1} bytes is refused on alpha (message too long)", out.strip()[-160:])
                # between two pods on two nodes: 28 bytes of IPv4 and
                # ICMP header, 48 of IPv6 and ICMPv6
                for family, flag, header in [("v4", "-4", 28), ("v6", "-6", 48)]:
                    target = web["gamma"][family]
                    code, out = in_pod(alpha, web["alpha"]["v4"], f"ping {flag} -M do -c 2 -W 2 -s {POD_MTU - header} {target}")
                    check(code == 0, f"a packet of {POD_MTU} bytes passes from alpha's pod to gamma's pod with fragmentation forbidden ({family})", out.strip()[-160:])
                    code, out = in_pod(alpha, web["alpha"]["v4"], f"ping {flag} -M do -c 2 -W 2 -s {POD_MTU - header + 1} {target}")
                    check(code != 0 and "too long" in out, f"control: a packet of {POD_MTU + 1} bytes is refused in alpha's pod (message too long) ({family})", out.strip()[-160:])
                    # nothing on the way cuts a packet: while a full-size
                    # one travels, the provider's card sees no fragment
                    card = "eth2"
                    fragments = "(ip[6:2] & 0x3fff != 0)"
                    seen = capture(provider, card, fragments, lambda: in_pod(alpha, web["alpha"]["v4"], f"ping {flag} -M do -c 2 -W 2 -s {POD_MTU - header} {target}"), wait=8)
                    check(seen == "", f"the provider's {card} sees no fragment of a full-size pod packet ({family})", seen[-200:])
                    # a body larger than any packet crosses in full-size segments
                    code, out = alpha.execute(f"{KUBECTL} exec {web['alpha']['name']} -- sh -c 'wget -q -T 8 -O - {url(target, '/big')} | wc -c' 2>&1")
                    check(code == 0 and out.strip() == "262144", f"a 256 KiB body crosses from gamma's pod to alpha's pod ({family})", out.strip()[-120:])
                # the control of the fragment detector: a packet its
                # sender may cut is seen in pieces, on both families (the
                # client's card is plain: nothing but the kernel cuts)
                for flag, fragments, target in [("-4", "(ip[6:2] & 0x3fff != 0)", "192.0.2.1"), ("-6", "(ip6[6] == 44)", "2001:db8:c::1")]:
                    seen = capture(provider, "eth3", fragments, lambda: client.execute(f"ping {flag} -M dont -c 2 -W 2 -s 1700 {target}"), wait=8)
                    check(seen != "", f"control: the detector sees the fragments of a packet its sender may cut ({flag})", seen[-200:])
            print("NATIVE_HCLOUD_MTU_OK")

        with subtest("under the live cluster an IfState reapply changes nothing (N6)"):
            for node in nodes:
                node.wait_for_unit("multi-user.target")
                node.wait_until_succeeds(
                    "a=$(ip -4 route show table all; ip -6 route show table all | grep -v ' expires '); sleep 5; "
                    "b=$(ip -4 route show table all; ip -6 route show table all | grep -v ' expires '); "
                    'test "$a" = "$b"',
                    timeout=120,
                )
            for node in nodes:
                netif_changes_nothing(node)
            with soft_checks("pods after the reapply") as check:
                pods_cross_nodes(web, check, tries=3)
            print("NATIVE_HCLOUD_NETIF_OK")

        with subtest("a node reboots: it keeps both pod blocks and comes back into the pod network"):
            boot_id = alpha.succeed(f"{KUBECTL} get node gamma -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
            # the Cilium operator of the node that goes down gives up
            # its lease: an exit it means
            expect_daemon_abort(r"Leader election lost, shutting down")
            expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
            scan_before_stop(gamma)
            gamma.shutdown()
            # while gamma is down its pods are gone for the others
            code, out = fetch(web["alpha"]["name"], web["gamma"]["v4"])
            assert code != 0, f"the pod on gamma answers while gamma is down: {out}"
            gamma.start()
            gamma.wait_until_succeeds(f"ip -o addr show dev eth2 | grep -F ' {priv4['gamma']}/32 ' >/dev/null", timeout=300)
            gamma.wait_for_unit("${serverUnit}.service", timeout=900)
            alpha.wait_until_succeeds(
                f"test \"$({KUBECTL} get node gamma -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot_id}' && "
                f"{KUBECTL} wait --for=condition=Ready node/gamma --timeout=10s",
                timeout=900,
            )
            after = pod_blocks()
            assert after == blocks, f"the pod blocks changed over the reboot: {blocks} -> {after}"
            # the unit found the blocks it computes and wrote nothing
            gamma.wait_for_unit("${blocksUnit}.service", timeout=300)
            journal = gamma.succeed("journalctl -b -u ${blocksUnit}.service --no-pager -o cat")
            assert "the Node holds its blocks" in journal and "wrote the pod blocks" not in journal, f"gamma's unit after the reboot: {journal[-300:]}"
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=60s", timeout=600)
            # the kubelet ended the node's pods before the shutdown (the
            # kube drain, DP-F22): the DaemonSets make new ones
            alpha.succeed(f"{KUBECTL} delete pod -l app=web --field-selector spec.nodeName=gamma,status.phase!=Running --ignore-not-found --wait=false")
            alpha.succeed(f"{KUBECTL} delete pod -l app=open --field-selector spec.nodeName=gamma,status.phase!=Running --ignore-not-found --wait=false")
            web = wait_for_pods("web", timeout=600)
            assert ipaddress.ip_address(web["gamma"]["v4"]) in ipaddress.ip_network(blocks["gamma"][0]) and ipaddress.ip_address(web["gamma"]["v6"]) in ipaddress.ip_network(blocks["gamma"][1]), f"gamma's new pod {web['gamma']} is outside its blocks {blocks['gamma']}"
            with soft_checks("warm-up after the reboot") as check:
                pods_cross_nodes(web, check, tries=30)
                pods_reach_the_internet(web, check, tries=10)
            provider_forget()
            with soft_checks("after the reboot") as check:
                pods_cross_nodes(web, check)
                pods_reach_the_internet(web, check)
                counters, sources = provider_drops()
                check(counters.get("spoof_priv") == 0 and counters.get("spoof_pub") == 0, "the provider refused no source after the reboot", f"{counters} {sorted(sources)}")
            netif_changes_nothing(gamma)
            alpha.succeed(f"{KUBECTL} get nodes --no-headers | grep -c ' Ready ' | grep -x 3 >/dev/null")
            print("NATIVE_HCLOUD_REBOOT_OK")

    print("${upper}_NATIVE_HCLOUD_OK")
  '';
}
