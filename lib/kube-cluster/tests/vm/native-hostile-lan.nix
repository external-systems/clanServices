# <distro>-native-hostile-lan: the guards of a cluster on a site of kind
# `lan` under attack (specs/site.md §6, §9; D141, D151, D170). A server
# and an agent on one dual-stack LAN, and `mallory`: a machine of the
# same LAN that is no member of the site and runs no service of this
# repo. A LAN has no source check: mallory forges any address.
#
# What it proves, each with a control that shows the check can fail:
#   - the guards are rendered for the site: the source filter is first
#     on the node link, every node loads its host policy and holds it in
#     audit mode, and the cluster's own flows get no audit verdict;
#   - mallory finds no port of a node, both families (control: a port
#     opened on purpose is found), and Cilium logs an audit verdict for
#     what the nftables rules drop;
#   - with a route to them mallory reaches no pod and no ClusterIP
#     (controls: a pod opened for the outside answers; a pod reaches the
#     ClusterIP), and the API refuses a NodePort Service;
#   - a forged source equal to a node's own address reaches no pod: the
#     source filter's own-address rule drops and counts it (control:
#     without the filter it reaches the pod).
# The stated limit of a LAN (D170: a cluster on a shared LAN sits on its
# own VLAN), asserted as it is: a frame mallory sends with ANOTHER
# node's address, or with a pod's address, reaches a closed pod, and a
# SYN with the server's address is answered by the agent's kubelet
# port. What stands behind it is a credential, not a guard.
# Shared by the k3s suite (services/k3s/tests/vm/native-hostile-lan.nix);
# the rke2 twin follows (D159).
{
  lib,
  distro,
}: let
  upper = lib.toUpper distro;
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit = "k3s";
  agentUnit = "k3s";

  # The LAN. The addresses are the NixOS test driver's own for eth1
  # (192.168.1.<n>, 2001:db8:1::<n>), so netif renders what the link
  # already holds. Both lie outside the cluster's native-routing ranges
  # (10.0.0.0/8, fd10::/16): a pod is hidden behind its node toward them.
  number = {
    alpha = 1;
    beta = 2;
    mallory = 3;
  };
  address4 = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  address6 = lib.mapAttrs (_: n: "2001:db8:1::${toString n}") number;
  nodeNames = ["alpha" "beta"];
  # cilium.id 1: the derived ranges
  podRange4 = "10.1.0.0/16";
  podRange6 = "fd10:1::/56";

  siteSettings = {
    kind = "lan";
    links.node = "lan";
  };
  clusterSettings = {
    network.site = "home";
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


      own = open(f"/sys/class/net/{card}/address").read().strip()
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
        api "http://localhost/v1/endpoint/$id/config" | jq -er '[.. | objects | .PolicyAuditMode? // empty][0] // empty'
      '';
    };

  # busybox httpd with two CGI answers: the address it sees, and its pod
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
      ipFamilyPolicy = "RequireDualStack";
      ports = [{port = 8080;}];
    };
  };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      # one pod per node that the guard keeps to the cluster
      (daemonSet "web" {})
      # the control of the guard: a pod opened for the outside (H21)
      (daemonSet "open" {"clan.lol/outside" = "allow";})
      (service "web" {app = "web";})
      # the control of the Service checks: no pod carries this label
      (service "empty" {app = "nothing";})
    ];
  };
in {
  name = "${distro}-native-hostile-lan";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      meta.domain = "test.clan";

      machines = lib.mapAttrs (_: _: {}) number;

      instances = {
        # the LAN: one static dual-stack netif link per node (D149).
        # mallory is no netif machine: it keeps the driver's addresses.
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs nodeNames (name: {
            settings.links.lan = {
              interface = "eth1";
              static = {
                ipv4 = ["${address4.${name}}/24"];
                ipv6 = ["${address6.${name}}/64"];
              };
              ra = false;
            };
          });
        };

        # the site: the two nodes. mallory is no member.
        home = {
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
          roles = {
            server = {
              settings = clusterSettings;
              machines.alpha.settings.clusterInit = true;
            };
            agent = {
              settings = clusterSettings;
              machines.beta = {};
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
        cores = 2;
        memorySize = 3584;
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
          (hostAudit pkgs)
        ];
        etc."native-hostile/workload.json".text = workload;
      };
    };
  in {
    alpha = node;
    beta = node;

    mallory = {pkgs, ...}: {
      virtualisation.memorySize = 1024;
      networking.firewall.enable = false;
      environment.systemPackages = [pkgs.curl pkgs.tcpdump pkgs.nmap pkgs.netcat-openbsd pkgs.iproute2 (forge pkgs)];
    };
  };

  testScript = ''
    import ipaddress
    import json
    import re
    import time

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    nodes = [alpha, beta]
    by_name = {node.name: node for node in nodes}
    NAMES = sorted(by_name)
    lan4 = ${builtins.toJSON address4}
    lan6 = ${builtins.toJSON address6}
    POD4 = "${podRange4}"
    POD6 = "${podRange6}"
    M4 = lan4["mallory"]
    M6 = lan6["mallory"]


    def seen_address(body):
        """The client address an answer names, without brackets or the IPv4 mapping."""
        return body.strip().strip("[]").removeprefix("::ffff:")


    def url(address, path=""):
        host = f"[{address}]" if ":" in address else address
        return f"http://{host}:8080{path}"


    def block_in(block, wider):
        """A block lies inside a range of its family."""
        inner = ipaddress.ip_network(block)
        outer = ipaddress.ip_network(wider)
        return inner.version == outer.version and int(outer.network_address) <= int(inner.network_address) and int(inner.broadcast_address) <= int(outer.broadcast_address)

    def pod_blocks():
        """Each node's pod blocks as Kubernetes holds them: {node: (IPv4 block, IPv6 block)}."""
        items = json.loads(alpha.succeed(f"{KUBECTL} get nodes -o json"))["items"]
        blocks = {}
        for item in items:
            cidrs = item["spec"].get("podCIDRs", [])
            v4 = [cidr for cidr in cidrs if ":" not in cidr]
            v6 = [cidr for cidr in cidrs if ":" in cidr]
            assert len(v4) == 1 and len(v6) == 1, f"{item['metadata']['name']}: spec.podCIDRs is {cidrs}, not one block per family"
            blocks[item["metadata"]["name"]] = (v4[0], v6[0])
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
            found = pods(app) if ready == "2" else {}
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


    def routes_to_blocks(node, blocks):
        """What `node` lacks: a route to each other node's two blocks, by that node's LAN address, on the node link."""
        missing = []
        for other, (block4, block6) in blocks.items():
            if other == node.name:
                continue
            for flag, block, via in [("-4", block4, lan4[other]), ("-6", block6, lan6[other])]:
                found = json.loads(node.succeed(f"ip -j {flag} route show {block}") or "[]")
                if not any(route.get("gateway") == via and route.get("dev") == "eth1" for route in found):
                    missing.append(f"{block} via {via}: {found}")
        return missing


    def wait_for_routes(node, blocks, limit=120):
        """The direct node routes come with the agent: wait for them, then assert."""
        started = time.time()
        missing = routes_to_blocks(node, blocks)
        while missing and time.time() - started < limit:
            time.sleep(2)
            missing = routes_to_blocks(node, blocks)
        assert missing == [], f"{node.name}: no direct node route for {missing}"


    # the ports of the firewall matrix, and sshd's
    PORTS = [22, 2379, 2380, 4240, 4244, 6443, 9443, 10250]
    # a port no row names: the suite opens it in the nftables rules only
    HOLE = 4444
    MODE_UNIT = "${distro}-${distro}-host-policy-mode"
    OUTSIDERS = (M4, M6)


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
        """The source filter's counters: {deny entry: packets}, `own <link>` for the
        own-address rule, `guarded` for the Service ranges."""
        counts = {"guarded": 0}
        for line in node.succeed("clan-source-filter hits").splitlines():
            words = line.split()
            if len(words) == 2:
                counts[words[0]] = int(words[1])
            elif len(words) == 3 and words[2] == "own":
                counts[f"own {words[0]}"] = int(words[1])
            elif len(words) == 3 and words[2] == "guarded":
                counts["guarded"] += int(words[1])
        return counts


    def capture(machine, card, wire, action, count=1, wait=12, direction="in"):
        """What a card sees of a filter while an action runs: tcpdump's lines."""
        machine.succeed(f"rm -f /tmp/cap; (timeout {wait} tcpdump -p -Q {direction} -nli {card} -c {count} '{wire}' > /tmp/cap 2>/tmp/cap.err &); sleep 3")
        action()
        machine.succeed(f"for i in $(seq {wait + 3}); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
        return machine.succeed("cat /tmp/cap").strip()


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


    def pods_cross_nodes(web, check, tries=1):
        """Every pod asks the pod on the other node, both families: the peer sees the pod's own address."""
        for source in sorted(web):
            for target in sorted(web):
                if source == target:
                    continue
                for family in ["v4", "v6"]:
                    code, out = fetch(web[source]["name"], web[target][family], tries=tries)
                    check(code == 0 and seen_address(out) == web[source][family], f"the pod on {target} sees the pod on {source} at its own {family} address", f"{out[-120:]} expected {web[source][family]}")


    def own_flows(web):
        """The cluster's own flows, each a new connection: [(what, it worked, detail)]."""
        results = []
        api_ip = alpha.succeed(f"{KUBECTL} get service kubernetes -o jsonpath='{{.spec.clusterIP}}'").strip()
        # the agent at the server: the API (its tunnel and its kubelet's watches)
        for address in (lan4["alpha"], lan6["alpha"]):
            code, out = beta.execute(f"nc -z -w 3 {address} 6443 2>&1")
            results.append((f"beta reaches the API of alpha on {address}", code == 0, out.strip()[-80:]))
        # the server at the agent: the kubelet
        for address in (lan4["beta"], lan6["beta"]):
            code, out = alpha.execute(f"nc -z -w 3 {address} 10250 2>&1")
            results.append((f"alpha reaches the kubelet of beta on {address}", code == 0, out.strip()[-80:]))
        for here, there in [(alpha, beta), (beta, alpha)]:
            code, out = here.execute(f"nc -z -w 3 {lan4[there.name]} 4240 2>&1")
            results.append((f"{here.name} reaches Cilium's health port of {there.name}", code == 0, out.strip()[-80:]))
            for flag, address in [("-4", lan4[there.name]), ("-6", lan6[there.name])]:
                code, out = here.execute(f"ping {flag} -c 2 -W 2 {address} 2>&1")
                results.append((f"{here.name} pings {there.name} ({flag})", code == 0, out.strip()[-80:]))
            code, out = in_pod(here, web[here.name]["v4"], f"nc -z -w 3 {lan4[there.name]} 4244")
            results.append((f"the pod on {here.name} reaches Hubble's peer port on {there.name}", code == 0, out.strip()[-80:]))
            # (busybox has no TLS: the API server's "400" to a plain request is its answer)
            code, out = alpha.execute(f"{KUBECTL} exec {web[here.name]['name']} -- wget -q -T 4 -O - http://{api_ip}:443/ 2>&1")
            results.append((f"the pod on {here.name} reaches the API's ClusterIP", "400" in out, out.strip()[-80:]))
        code, out = in_pod(beta, web["beta"]["v4"], f"nc -z -w 3 {lan4['alpha']} 6443")
        results.append(("the pod on beta reaches the API on alpha", code == 0, out.strip()[-80:]))
        code, out = alpha.execute(f"{KUBECTL} get --raw='/readyz?verbose' 2>&1")
        results.append(("the API server is ready with etcd", code == 0 and "[+]etcd ok" in out, out.strip()[-120:]))
        code, out = alpha.execute(f"{KUBECTL} exec {web['beta']['name']} -- hostname 2>&1")
        results.append(("exec into the pod on beta (the kubelet)", code == 0 and out.strip() == web["beta"]["name"], out.strip()[-120:]))
        for source, target in [("alpha", "beta"), ("beta", "alpha")]:
            for family in ("v4", "v6"):
                code, out = fetch(web[source]["name"], web[target][family], tries=2)
                results.append((f"the pod on {source} reaches the pod on {target} ({family})", code == 0 and seen_address(out) == web[source][family], out[-80:]))
        code, out = alpha.execute(f"{KUBECTL} get nodes --no-headers 2>&1")
        results.append(("both nodes are Ready", code == 0 and len([line for line in out.splitlines() if " Ready " in line]) == 2, out.strip()[-160:]))
        return results


    start_all()

    with state_dump_on_failure(nodes + [mallory], extra=["ip -d -br link", "ip route", "ip -6 route", "clan-source-filter hits", "host-audit", f"journalctl -u {MODE_UNIT} --no-pager -o cat | tail -n 20", f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg endpoint list", "journalctl -u ${serverUnit} --no-pager -l | tail -n 60"]):
        with subtest("the cluster is up before any attack: both nodes Ready, pods across nodes on both families"):
            for node in nodes:
                node.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {lan4[node.name]}/24 ' >/dev/null", timeout=300)
            mallory.wait_for_unit("multi-user.target")
            mallory.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {M4}/24 ' >/dev/null && ip -o addr show dev eth1 | grep -F ' {M6}/64 ' >/dev/null", timeout=120)
            alpha.wait_for_unit("${serverUnit}.service", timeout=900)
            beta.wait_for_unit("${agentUnit}.service", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta --timeout=120s", timeout=900)
            alpha.wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            for node in nodes:
                print_versions(node, ["kernel", "ifstate", "nftables", "${distro}"])
            observe("cilium version", alpha, "KUBECONFIG=${kubeconfig} cilium version")
            blocks = pod_blocks()
            for node in nodes:
                wait_for_routes(node, blocks)
            alpha.succeed(f"{KUBECTL} apply -f /etc/native-hostile/workload.json")
            web = wait_for_pods("web")
            opened = wait_for_pods("open")
            print(f"FINDING web pods: {web}")
            # the first packets wait for the endpoints' policy
            with soft_checks("warm-up") as check:
                pods_cross_nodes(web, check, tries=30)
            for name in NAMES:
                mallory.wait_until_succeeds(f"ping -4 -c 1 -W 2 {lan4[name]} && ping -6 -c 1 -W 2 {lan6[name]}", timeout=60)
            print("NATIVE_HOSTILE_LAN_UP_OK")

        with subtest("the guards are rendered for the site: the source filter first on the node link, the host policy in audit mode, no audit verdict for the cluster's own flows"):
            with soft_checks("rendered") as check:
                for node in nodes:
                    name = node.name
                    other = [other for other in NAMES if other != name][0]
                    config = node.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
                    sets = json.loads(node.succeed(f"cat {config}"))
                    home = sets["allow"].get("eth1", [])
                    check(sets["links"] == ["eth1"], f"{name}: the source filter is on the node link", f"{sets['links']}")
                    check(f"{lan4[other]}/32" in home and f"{lan6[other]}/128" in home and POD4 in home and POD6 in home, f"{name}: the other node and the pod ranges are at home on the node link", f"{home}")
                    check(f"{lan4[name]}/32" not in home and f"{lan6[name]}/128" not in home, f"{name}: its own address is not at home there", f"{home}")
                    check(node.execute(f"clan-source-filter check {config}")[0] == 0 and node.execute("bpftool net show dev eth1 | grep clan_src_filter >/dev/null")[0] == 0, f"{name}: the filter is first on the node link")
                    node.wait_until_succeeds('test "$(host-audit)" = Enabled', timeout=120)
                    check(node.succeed("host-audit").strip() == "Enabled", f"{name}: the host endpoint is in audit mode")
                    journal = node.succeed(f"journalctl -u {MODE_UNIT} --no-pager -o cat")
                    check("(audit)" in journal, f"{name}: the mode unit keeps audit mode", journal.strip()[-200:])
                for name in NAMES:
                    results: list = []
                    lines = verdicts(name, lambda: results.extend(own_flows(web)), wait=50)
                    for what, ok, detail in results:
                        check(ok, what, detail)
                    bad = refusals(lines)
                    check(fact(f"NS10 on {name} no flow of the cluster gets an audit verdict: the policy would drop none of them", bad == [], f"{[line[-160:] for line in bad][:8]}"), f"on {name} no flow of the cluster gets an audit verdict: the policy would drop none of them", f"{[line[-160:] for line in bad][:8]}")
                    check(said(lines, "allow") != [], f"control: the monitor on {name} sees the flows (`allow` verdicts)", f"{len(lines)} verdicts")
            print("NATIVE_HOSTILE_LAN_RENDERED_OK")

        with subtest("mallory finds no port of a node; Cilium audits what the nftables rules drop"):
            # the control first: a port alpha opens on purpose, in the
            # nftables rules only (no row of the matrix, no host policy)
            alpha.succeed(f"nft insert rule inet nixos-fw input-allow tcp dport {HOLE} accept && clan-guard-digest record")
            alpha.succeed("systemctl start hole.service")
            alpha.wait_until_succeeds(f"ss -tln | grep ':{HOLE} ' >/dev/null", timeout=20)
            with soft_checks("mallory at node ports") as check:
                found4 = scan(mallory, lan4["alpha"])
                found6 = scan(mallory, lan6["alpha"], family="-6")
                # sshd's port is the deploy path: open to every sender where sshd runs
                check(verdict("NS01 a full TCP scan of alpha finds the port opened on purpose and no port of the cluster", [port for port in found4 if port != 22] == [HOLE] and [port for port in found6 if port != 22] == [HOLE], f"IPv4 {found4}, IPv6 {found6}"), "a full TCP scan of alpha finds the port opened on purpose and no port of the cluster", f"IPv4 {found4}, IPv6 {found6}")
                control("NS01 the same scan finds the port alpha opened on purpose, both families", HOLE in found4 and HOLE in found6, f"IPv4 {found4}, IPv6 {found6}")
                listed = ",".join(str(port) for port in PORTS)
                found4 = scan(mallory, lan4["beta"], ports=listed)
                found6 = scan(mallory, lan6["beta"], ports=listed, family="-6")
                check(verdict("NS01b no port of the matrix is open on beta", [port for port in found4 + found6 if port != 22] == [], f"IPv4 {found4}, IPv6 {found6}"), "no port of the matrix is open on beta", f"IPv4 {found4}, IPv6 {found6}")
                for name in NAMES:
                    for address in (lan4[name], lan6[name]):
                        for port, path in [(6443, "/api/v1/namespaces/kube-system/secrets"), (10250, "/pods")]:
                            code = http_code(mallory, address, port, path)
                            check(verdict(f"NS02 {name}:{port} gives mallory no answer on {address}", code == "000", f"HTTP {code}"), f"{name}:{port} gives mallory no answer on {address}", f"HTTP {code}")
                # the control of the data check: a member gets an answer
                code = http_code(beta, lan4["alpha"], 6443, "/api/v1/namespaces/kube-system/secrets")
                check(control("NS02 control: the API answers the same request from a member", code in ("401", "403"), f"HTTP {code}"), "control: the API answers the same request from a member", f"HTTP {code}")
                code = http_code(alpha, lan4["beta"], 10250, "/pods")
                check(control("NS02 control: the kubelet answers the same request from the server", code in ("401", "403"), f"HTTP {code}"), "control: the kubelet answers the same request from the server", f"HTTP {code}")
                # (one command each: the driver's shell stops at the first that fails)
                lines = verdicts("alpha", lambda: [mallory.execute(command) for command in (f"nc -z -w 2 {lan6['alpha']} 10250", f"nc -z -w 2 {lan4['alpha']} 10250", f"curl -s -m 3 -o /dev/null {hole(lan6['alpha'])}")], wait=20)
                print(f"FINDING verdicts on alpha for mallory: {[line[-160:] for line in lines if M4 in line or M6 in line][:8]}")
                check(fact("NS03 Cilium on alpha logs an audit verdict for mallory at the kubelet's port, both families", said(lines, "audit", 10250, M6) != [] and said(lines, "audit", 10250, M4) != [], f"{len(lines)} verdicts"), "Cilium on alpha logs an audit verdict for mallory at the kubelet's port, both families", f"{len(lines)} verdicts")
                answered, seen = reaches_hole(mallory, lan6["alpha"])
                check(fact("NS03 control: the port opened in the nftables rules answers mallory while Cilium's verdict for it is `audit`: audit mode drops nothing", answered and seen == M6 and said(lines, "audit", HOLE, M6) != [], f"{answered} {seen}"), "control: the port opened in the nftables rules answers mallory while Cilium's verdict for it is `audit`: audit mode drops nothing", f"{answered} {seen}")
            alpha.succeed("systemctl stop hole.service")
            alpha.succeed(f"nft delete rule inet nixos-fw input-allow handle $(nft -a list chain inet nixos-fw input-allow | awk '/dport {HOLE} / {{print $NF}}') && clan-guard-digest record")
            print("NATIVE_HOSTILE_LAN_NODE_PORTS_OK")

        with subtest("with a route to them mallory reaches no pod and no ClusterIP; the API refuses a NodePort Service"):
            service = json.loads(alpha.succeed(f"{KUBECTL} get service web -o json"))["spec"]
            cluster_ips = service["clusterIPs"]
            for name in NAMES:
                mallory.succeed(f"ip route replace {blocks[name][0]} via {lan4[name]} && ip -6 route replace {blocks[name][1]} via {lan6[name]}")
            for ip in cluster_ips:
                mallory.succeed(f"ip {'-6' if ':' in ip else '-4'} route replace {ip} via {lan6['alpha'] if ':' in ip else lan4['alpha']}")
            with soft_checks("mallory at pods and Services") as check:
                for name in NAMES:
                    for family in ("v4", "v6"):
                        # the control first: the path works for a pod that is opened
                        code, out = mallory.execute(f"curl -sS -m 5 {url(opened[name][family], '/cgi-bin/host')} 2>&1")
                        check(control(f"NS04 control: mallory reaches the opened pod on {name} ({family})", code == 0 and out.strip() == opened[name]["name"], out.strip()[-120:]), f"control: mallory reaches the opened pod on {name} ({family})", out.strip()[-120:])
                        code, out = mallory.execute(f"curl -sS -m 5 {url(web[name][family], '/cgi-bin/host')} 2>&1")
                        check(verdict(f"NS04 mallory does not reach the pod on {name} ({family})", code != 0, out.strip()[-120:]), f"mallory does not reach the pod on {name} ({family})", out.strip()[-120:])
                        code, out = mallory.execute(f"ping -c 2 -W 2 {web[name][family]} 2>&1")
                        check(verdict(f"NS04b the pod on {name} does not answer mallory's ping ({family})", code != 0, out.strip()[-80:]), f"the pod on {name} does not answer mallory's ping ({family})", out.strip()[-80:])
                before = filter_hits(alpha)["guarded"]
                for ip in cluster_ips:
                    code, out = mallory.execute(f"curl -sS -m 4 {url(ip, '/cgi-bin/host')} 2>&1")
                    check(verdict(f"NS05 the Service's address {ip} does not answer mallory", code != 0, out.strip()[-120:]), f"the Service's address {ip} does not answer mallory", out.strip()[-120:])
                    # the control: a pod reaches the same address
                    code, out = fetch(web["beta"]["name"], ip, path="/cgi-bin/host", tries=3)
                    check(control(f"NS05 control: a pod reaches the Service's address {ip}", code == 0, out[-80:]), f"control: a pod reaches the Service's address {ip}", out[-80:])
                rose = filter_hits(alpha)["guarded"] - before
                check(rose >= 2, "mallory's packets for the Service range arrive on alpha, where the destination guard drops and counts them", f"+{rose}")
                code, out = alpha.execute(f"{KUBECTL} create service nodeport probe --tcp=8080:8080 2>&1")
                check(verdict("NS06 the API refuses a NodePort Service", code != 0 and "denied" in out, out.strip()[-200:]), "the API refuses a NodePort Service", out.strip()[-200:])
                code, out = alpha.execute(f"{KUBECTL} create service clusterip probe --tcp=8080:8080 2>&1 && {KUBECTL} delete service probe 2>&1")
                check(control("NS06 control: the API takes a ClusterIP Service of the same name", code == 0, out.strip()[-200:]), "control: the API takes a ClusterIP Service of the same name", out.strip()[-200:])
            print("NATIVE_HOSTILE_LAN_PODS_OK")

        with subtest("forged sources on the LAN: a node's own address is dropped by the filter; another node's address is the stated limit of a LAN (D170)"):
            mac = {name: by_name[name].succeed("cat /sys/class/net/eth1/address").strip() for name in NAMES}
            config = alpha.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
            for family, lan, mine in [("v4", lan4, M4), ("v6", lan6, M6)]:
                target = web["alpha"][family]
                own_node = lan["alpha"]
                other_node = lan["beta"]
                other_pod = web["beta"][family]

                def fire(sources, target=target):
                    for source in sources:
                        mallory.succeed(f"forge eth1 {mac['alpha']} {source} {target} 47999")

                link: list = []
                before = filter_hits(alpha)
                at_pod = pod_capture(alpha, target, "udp dst port 47999", lambda: link.append(capture(alpha, "eth1", "udp dst port 47999", lambda: fire([own_node, other_node, other_pod, mine]), count=200, wait=9)), wait=16)
                rose = filter_hits(alpha).get("own eth1", 0) - before.get("own eth1", 0)
                on_link = link[0]
                print(f"FINDING forged frames ({family}): at the pod {at_pod[-300:]!r}; own-address drops +{rose}")
                with soft_checks(f"forged sources ({family})") as check:
                    check(from_source(on_link, own_node) >= 1 and from_source(on_link, mine) >= 1, "control: mallory's frames, forged or not, arrive on alpha's node link", on_link[-300:])
                    check(verdict("NS07 a source equal to the node's own address reaches no pod: the own-address rule drops and counts it", from_source(at_pod, own_node) == 0 and rose >= 3, f"own eth1 +{rose}"), "a source equal to the node's own address reaches no pod: the own-address rule drops and counts it", f"own eth1 +{rose}")
                    check(verdict("NS04c mallory's own source does not reach the closed pod (the pod guard)", from_source(at_pod, mine) == 0), "mallory's own source does not reach the closed pod (the pod guard)")
                    # The stated limit, asserted as it is: a LAN has no
                    # source check, and the other nodes and the pods are
                    # at home on the node link.
                    check(fact("NS08 LIMIT: a frame mallory sends with another node's address, or with a pod's address, reaches the closed pod", from_source(at_pod, other_node) >= 1 and from_source(at_pod, other_pod) >= 1, f"node {from_source(at_pod, other_node)}, pod {from_source(at_pod, other_pod)}"), "LIMIT: a frame mallory sends with another node's address, or with a pod's address, reaches the closed pod", f"node {from_source(at_pod, other_node)}, pod {from_source(at_pod, other_pod)}")
                # the control of the filter: without it the node's own
                # address reaches the pod (Cilium names the sender `host`)
                alpha.succeed("systemctl stop clan-guard-verifier.service")
                alpha.succeed("clan-source-filter detach eth1")
                open_pod = pod_capture(alpha, target, "udp dst port 47999", lambda: fire([own_node]), wait=10)
                alpha.succeed("systemctl start clan-guard-verifier.service")
                back = seconds_until(alpha, f"clan-source-filter check {config}", limit=30)
                with soft_checks(f"the filter is the wall ({family})") as check:
                    check(control("NS07 control: with the filter detached the frame with the node's own address reaches the pod", from_source(open_pod, own_node) >= 1, open_pod[-300:]), "control: with the filter detached the frame with the node's own address reaches the pod", open_pod[-300:])
                    check(back is not None, "the guard verifier attaches the filter again", f"after {back} s")
            # The same limit at a node's own port: the agent's kubelet
            # answers a SYN that carries the server's address. The
            # answer goes to the server; what mallory lacks is the
            # kubelet's client certificate.
            wire = f"tcp and src host {lan4['beta']} and src port 10250 and dst port 47998"
            with soft_checks("forged sources at a node port") as check:
                seen = capture(alpha, "eth1", wire, lambda: mallory.succeed(f"forge eth1 {mac['beta']} {lan4['alpha']} {lan4['beta']} 10250 tcp"), count=1, wait=8)
                check(control("NS09 LIMIT: the kubelet's port on beta answers a SYN that mallory sends with the server's address (the answer goes to the server)", seen != "", seen[-200:]), "LIMIT: the kubelet's port on beta answers a SYN that mallory sends with the server's address (the answer goes to the server)", seen[-200:])
                # the control: the same SYN with mallory's own address gets no answer
                seen = capture(mallory, "eth1", "tcp and src port 10250 and dst port 47998", lambda: mallory.succeed(f"forge eth1 {mac['beta']} {M4} {lan4['beta']} 10250 tcp"), count=1, wait=8)
                check(verdict("NS09 control: the same SYN with mallory's own address gets no answer", seen == "", seen[-200:]), "control: the same SYN with mallory's own address gets no answer", seen[-200:])
                code = http_code(alpha, lan4["beta"], 10250, "/pods")
                check(fact("NS09 what stands behind the limit: the kubelet gives no data without its client certificate, also to the server's address", code in ("401", "403"), f"HTTP {code}"), "what stands behind the limit: the kubelet gives no data without its client certificate, also to the server's address", f"HTTP {code}")
            print("NATIVE_HOSTILE_LAN_FORGED_OK")

        with subtest("the cluster still works after the attacks"):
            with soft_checks("after") as check:
                for what, ok, detail in own_flows(web):
                    check(ok, what, detail)
            print("NATIVE_HOSTILE_LAN_AFTER_OK")

    hostile_finish()
    print("${upper}_NATIVE_HOSTILE_LAN_OK")
  '';
}
