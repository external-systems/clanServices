# probe-host-services (round 6, a throwaway probe; specs/review-2026-12-01.md
# section "Round 6"). It prints FINDING lines; it asserts nothing but its
# own setup.
#
#   alpha    k3s server (clusterInit), fabric spine
#   beta     k3s agent, fabric leaf
#   gamma    k3s agent, fabric leaf
#   mon      fabric leaf with `access = "admin"`, no kube node (a
#            monitoring host: Prometheus, Grafana)
#   outside  on the nodes' underlay LAN, no key: the outside sender
#
# Questions (owner, 2026-12-02): pods reach a host service from inside
# (P1 to P4); a host scrapes pods (P5, P6); a pod open to scraping stays
# closed to the outside (P7).
{
  inputs,
  lib,
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  kubeconfig = "/etc/rancher/k3s/k3s.yaml";
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    gamma = "192.168.1.3";
    mon = "192.168.1.9";
    outside = "192.168.1.66";
  };
  fabricAddress = {
    alpha = {
      ipv4 = "192.168.77.1";
      ipv6 = "fd00:77::1";
    };
    beta = {
      ipv4 = "192.168.77.2";
      ipv6 = "fd00:77::2";
    };
    gamma = {
      ipv4 = "192.168.77.3";
      ipv6 = "fd00:77::3";
    };
    mon = {
      ipv4 = "192.168.77.9";
      ipv6 = "fd00:77::9";
    };
  };
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  # a host service that logs who called: name, the peer address
  server = builtins.toFile "who.py" ''
    import http.server
    import sys

    name, bind, port = sys.argv[1], sys.argv[2], int(sys.argv[3])


    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            body = (name + " " + self.client_address[0] + "\n").encode()
            print(name, self.client_address[0], flush=True)
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)


    http.server.ThreadingHTTPServer((bind, port), H).serve_forever()
  '';
  fixture = address: extra:
    import ../../../../tests/ifstate-vm.nix ({
        inherit ifstateOverlay;
        addresses = ["${address}/24"];
      }
      // extra);
  clusterSettings = {
    network.fabric = {
      service = "routed-fabric";
      instance = "mesh";
    };
    cilium.id = 1;
  };
in {
  name = "probe-host-services";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules = {
      routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {inherit ifstateOverlay;};
      k3s = lib.modules.importApply ../../../../services/k3s/default.nix {inherit inputs;};
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
      node_transport = ../../../node-transport-interface.nix;
      kube_cluster = ../../../kube-cluster/kube-cluster-interface.nix;
    };
    inventory = {
      meta.domain = "test.clan";
      machines = lib.mapAttrs (_: _: {}) nodeAddress;
      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) (removeAttrs nodeAddress ["outside"]);
        };
        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings.site = "lab";
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines.alpha.settings = fabricAddress.alpha // {inherit endpointSources;};
            leaf.machines = {
              beta.settings = fabricAddress.beta // {inherit endpointSources;};
              gamma.settings = fabricAddress.gamma // {inherit endpointSources;};
              mon.settings =
                fabricAddress.mon
                // {
                  inherit endpointSources;
                  access = "admin";
                };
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
            machines = {
              beta = {};
              gamma = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    tools = pkgs: [
      pkgs.curl
      pkgs.jq
      pkgs.python3
      pkgs.netcat-openbsd
      pkgs.tcpdump
    ];
    clusterNode = name: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name} {})];
      services.k3s.images = [
        (pkgs.dockerTools.pullImage {
          imageName = "busybox";
          imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
          hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
          finalImageTag = "1.36.1";
        })
      ];
      environment.etc."who.py".source = server;
      environment.systemPackages = tools pkgs ++ [pkgs.kubectl];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
    };
  in {
    alpha = clusterNode "alpha";
    beta = clusterNode "beta";
    gamma = clusterNode "gamma";
    mon = {pkgs, ...}: {
      imports = [(fixture nodeAddress.mon {})];
      environment.etc."who.py".source = server;
      environment.systemPackages = tools pkgs;
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
    };
    outside = {pkgs, ...}: {
      imports = [(fixture nodeAddress.outside {withBase = true;})];
      networking.firewall.enable = false;
      environment.systemPackages = tools pkgs;
      virtualisation = {
        cores = 1;
        memorySize = 768;
      };
    };
  };

  testScript = ''
    import json
    import time

    ${import ../../../../tests/suite-lib.nix}

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    fabric = ${builtins.toJSON fabricAddress}
    underlay = ${builtins.toJSON nodeAddress}
    POD4 = "10.1.0.0/16"
    cluster = [alpha, beta, gamma]


    def finding(key, value):
        print(f"FINDING {key}: {value}")


    def sh(m, cmd, limit=900):
        _, out = m.execute(cmd + " 2>&1")
        return out.strip()[:limit]


    def code(m, url, prefix=""):
        """curl's exit code and HTTP answer: 0 answered, 7 refused, 28 dropped."""
        rc, out = m.execute(f"{prefix} curl -s --max-time 3 {url} 2>&1")
        return f"rc={rc} {out.strip()[:60]}"


    def in_pod(pod, ns="default"):
        return f"{KUBECTL} -n {ns} exec {pod} --"


    def pod_wget(pod, url, ns="default"):
        rc, out = alpha.execute(f"{in_pod(pod, ns)} wget -q -T 3 -O - {url} 2>&1")
        return f"rc={rc} {out.strip()[:80]}"


    def drop_counters(m):
        return sh(m, "nft list ruleset | grep -E 'counter packets [1-9].*(drop|reject)' | tr -s ' ' | head -n 10 | tr '\\n' ';'", 2000)


    def kube_apply(obj):
        alpha.succeed(f"cat <<'EOF' | {KUBECTL} apply -f -\n{json.dumps(obj)}\nEOF")


    def pod(name, node, ns="default", labels=None, cmd="sleep infinity", host=False):
        spec = {"nodeName": node, "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
                "containers": [{"name": "c", "image": "busybox:1.36.1", "command": ["sh", "-c", cmd]}]}
        if host:
            spec["hostNetwork"] = True
        kube_apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": ns, "labels": labels or {}}, "spec": spec})


    TRACE = (
        "table inet ptrace {\n"
        " chain pre {\n  type filter hook prerouting priority -400; policy accept;\n"
        "  ip daddr 192.168.77.9 tcp dport 9100 counter comment \"to-mon-pre\"\n"
        "  ip saddr 192.168.77.9 ip daddr 10.1.0.0/16 counter comment \"mon-to-pods-pre\"\n }\n"
        " chain fwdfirst {\n  type filter hook forward priority -400; policy accept;\n"
        "  ip daddr 192.168.77.9 tcp dport 9100 counter comment \"to-mon-fwd-first\"\n"
        "  ip saddr 192.168.77.9 ip daddr 10.1.0.0/16 counter comment \"mon-to-pods-fwd-first\"\n }\n"
        " chain fwdlast {\n  type filter hook forward priority 400; policy accept;\n"
        "  ip daddr 192.168.77.9 tcp dport 9100 counter comment \"to-mon-fwd-passed\"\n"
        "  ip saddr 192.168.77.9 ip daddr 10.1.0.0/16 counter comment \"mon-to-pods-fwd-passed\"\n }\n"
        " chain inp {\n  type filter hook input priority 400; policy accept;\n"
        "  tcp dport 9100 counter comment \"in-9100-passed\"\n }\n"
        " chain post {\n  type filter hook postrouting priority 400; policy accept;\n"
        "  ip daddr 192.168.77.9 tcp dport 9100 counter comment \"to-mon-post\"\n"
        "  ip saddr 192.168.77.9 ip daddr 10.1.0.0/16 counter comment \"mon-to-pods-post\"\n"
        "  ip saddr 10.1.0.0/16 ip daddr 192.168.77.9 counter comment \"pods-to-mon-post\"\n }\n}\n"
    )


    def trace_load(m):
        m.execute("nft delete table inet ptrace 2>/dev/null")
        m.succeed(f"cat > /tmp/ptrace.nft <<'EOF'\n{TRACE}EOF")
        m.succeed("nft -f /tmp/ptrace.nft")


    def trace_read(m):
        return sh(m, "nft list table inet ptrace | grep -oE 'packets [0-9]+ bytes [0-9]+ comment \"[a-z0-9-]+\"' | sed -E 's/packets ([0-9]+) bytes [0-9]+ comment \"([a-z0-9-]+)\"/\\2=\\1/' | grep -v '=0$' | tr '\\n' ' '")


    def who_log(m, unit):
        return sh(m, f"journalctl -u {unit} --no-pager -o cat | tail -n 4 | tr '\\n' ';'")


    with subtest("setup: the cluster, mon, the pods"):
        start_all()
        alpha.wait_for_unit("k3s.service", timeout=600)
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=60s", timeout=900)
        alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium --timeout=60s", timeout=900)
        for m in cluster:
            print_versions(m, ["kernel", "frr", "k3s"])
        finding("versions: cilium", sh(alpha, f"{KUBECTL} -n kube-system get ds cilium -o jsonpath='{{.spec.template.spec.containers[0].image}}'"))
        alpha.succeed(f"{KUBECTL} create namespace other")
        two = "mkdir -p /a /b && hostname > /a/index.html && echo port8081 > /b/index.html && httpd -p 8080 -h /a && exec httpd -f -p 8081 -h /b"
        for n in ["alpha", "beta", "gamma"]:
            pod(f"client-{n}", n)
            pod(f"metrics-{n}", n, labels={"app": "metrics", "clan.lol/scrape": "true"}, cmd=two)
            pod(f"plain-{n}", n, labels={"app": "plain"}, cmd=two)
        pod("client-other", "gamma", ns="other")
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod --all -A --timeout=60s", timeout=600)
        pods = json.loads(alpha.succeed(f"{KUBECTL} get pods -A -o json"))["items"]
        ip = {p["metadata"]["name"]: p["status"]["podIP"] for p in pods if p["metadata"]["namespace"] in ("default", "other")}
        finding("pods", ip)
        finding("cilium config", sh(alpha, f"{KUBECTL} -n kube-system get cm cilium-config -o json | jq -c '.data | {{\"ipv4-native-routing-cidr\", \"enable-bpf-masquerade\", \"enable-host-firewall\", \"prometheus-serve-addr\", devices, \"enable-ip-masq-agent\"}}'", 1500))
        # host services: who.py on beta (a kube node) and on mon, ports 9100 and 9101
        for m in [beta, mon]:
            for port in [9100, 9101]:
                m.succeed(f"systemd-run --unit=who{port} python3 /etc/who.py {m.name}-{port} 0.0.0.0 {port}")
        for m in [beta, mon]:
            m.wait_until_succeeds("curl -s --max-time 2 http://127.0.0.1:9100/ | grep . >/dev/null", timeout=60)
        finding("mon routes (admin): pod blocks", sh(mon, "ip route | grep -E '^10\\.1\\.' | tr '\\n' ';'"))

    with subtest("P1: a pod reaches a systemd service on a kube node (beta)"):
        for src in ["client-beta", "client-gamma"]:
            finding(f"P1 default: {src} -> beta fabric address :9100", pod_wget(src, f"http://{fabric['beta']['ipv4']}:9100/"))
            finding(f"P1 default: {src} -> beta underlay address :9100", pod_wget(src, f"http://{underlay['beta']}:9100/"))
        finding("P1 beta drops after the default tries", drop_counters(beta))
        finding("P1 beta input chains", sh(beta, "nft list ruleset | grep -E 'hook input' | tr -s ' ' | tr '\\n' ';'", 1500))
        # the smallest allow: one row in the node firewall for the pod CIDR and one port
        finding("P3 add: nixos-fw row pods -> 9100", sh(beta, f"nft add rule inet nixos-fw input-allow ip saddr {POD4} tcp dport 9100 accept && echo ok"))
        for src in ["client-beta", "client-gamma"]:
            finding(f"P1 with the row: {src} -> beta :9100", pod_wget(src, f"http://{fabric['beta']['ipv4']}:9100/"))
        finding("P1 source beta's service saw", who_log(beta, "who9100"))
        finding("P1 beta drops with the row", drop_counters(beta))
        finding("P3 control: another port (9101) stays closed", pod_wget("client-gamma", f"http://{fabric['beta']['ipv4']}:9101/"))
        finding("P3 control: a pod of another namespace", pod_wget("client-other", f"http://{fabric['beta']['ipv4']}:9100/", ns="other"))
        finding("P3 the kube table's input chain on beta", sh(beta, "nft list ruleset | awk '/^table inet kube-/,/^}/' | grep -E 'chain input' -A12 | tr -s ' ' | tr '\\n' ';'", 1500))

    with subtest("P2: a pod reaches a systemd service on mon (no kube node)"):
        for src in ["client-beta", "client-alpha"]:
            finding(f"P2 default: {src} -> mon :9100", pod_wget(src, f"http://{fabric['mon']['ipv4']}:9100/"))
        finding("P2 mon drops", drop_counters(mon))
        finding("P3 add: mon's firewall row 9100 from the pod CIDR and the node addresses", sh(mon, f"nft add rule inet nixos-fw input-allow ip saddr {{ {POD4}, 192.168.77.0/24 }} tcp dport 9100 accept && echo ok"))
        for m in [alpha, beta, mon]:
            trace_load(m)
        mon.execute("rm -f /tmp/p2.pcap; (timeout 20 tcpdump -U -ni any -c 20 -w /tmp/p2.pcap tcp port 9100 >/dev/null 2>&1 &)")
        time.sleep(1)
        for src in ["client-beta", "client-alpha"]:
            finding(f"P2 with mon's row: {src} -> mon :9100", pod_wget(src, f"http://{fabric['mon']['ipv4']}:9100/"))
        finding("P2 the host itself (beta) -> mon :9100 (control)", code(beta, f"http://{fabric['mon']['ipv4']}:9100/"))
        for m in [beta, alpha, mon]:
            finding(f"P2 trace counters on {m.name}", trace_read(m))
        time.sleep(3)
        finding("P2 capture on mon", sh(mon, "tcpdump -nn -r /tmp/p2.pcap 2>/dev/null | head -n 8", 1500))
        finding("P2 source mon saw", who_log(mon, "who9100"))
        finding("P2 the route a pod packet takes (beta)", sh(beta, f"ip route get {fabric['mon']['ipv4']} from {ip['client-beta']} iif lxc_health 2>&1 | head -n 2; ip route get {fabric['mon']['ipv4']}"))
        finding("P2 mon drops with the row", drop_counters(mon))
        finding("P3 control: mon 9101", pod_wget("client-beta", f"http://{fabric['mon']['ipv4']}:9101/"))

    with subtest("P4: an inside service address announced by a host"):
        svc = "172.16.9.10"
        mon.succeed(f"ip link add svc0 type dummy && ip link set svc0 up && ip addr add {svc}/32 dev svc0")
        mon.succeed(f"systemd-run --unit=whosvc python3 /etc/who.py mon-svc {svc} 80 && nft add rule inet nixos-fw input-allow ip daddr {svc} tcp dport 80 accept")
        masn = mon.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()
        mon.succeed(f"cat > /tmp/p4.conf <<'EOF'\nip prefix-list P4 seq 5 permit {svc}/32\nroute-map P4 permit 10\n match ip address prefix-list P4\nexit\nrouter bgp {masn}\n address-family ipv4 unicast\n  redistribute connected route-map P4\n exit-address-family\nexit\nEOF")
        finding("P4 mon announces the /32", sh(mon, "vtysh -f /tmp/p4.conf && echo ok"))
        time.sleep(10)
        finding("P4 mon advertises to the spine", sh(mon, f"vtysh -c 'show bgp ipv4 unicast neighbors' | grep -E '^BGP neighbor is' | head -n 2; for n in $(vtysh -c 'show bgp ipv4 unicast summary json' | jq -r '.peers | keys[]'); do vtysh -c \"show bgp ipv4 unicast neighbors $n advertised-routes\" | grep -F '{svc}'; done", 1200))
        finding("P4 the spine's view", sh(alpha, f"vtysh -c 'show bgp ipv4 unicast {svc}/32' | head -n 6; ip route get {svc}", 1200))
        finding("P4 the spine's in-filters for mon", sh(alpha, "vtysh -c 'show running-config' | grep -E 'route-map .* in$|prefix-list .*(seq|permit|deny)' | head -n 20 | tr '\\n' ';'", 2500))
        finding("P4 a pod -> the inside service address", pod_wget("client-beta", f"http://{svc}/"))
        finding("P4 beta's route", sh(beta, f"ip route get {svc}"))
        # the address moves to another host (beta, a kube node)
        mon.succeed(f"systemctl stop whosvc; ip addr del {svc}/32 dev svc0")
        beta.succeed(f"ip link add svc0 type dummy && ip link set svc0 up && ip addr add {svc}/32 dev svc0 && systemd-run --unit=whosvc python3 /etc/who.py beta-svc {svc} 80 && nft add rule inet nixos-fw input-allow ip daddr {svc} tcp dport 80 accept")
        basn = beta.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()
        beta.succeed(f"cat > /tmp/p4.conf <<'EOF'\nip prefix-list P4 seq 5 permit {svc}/32\nroute-map P4 permit 10\n match ip address prefix-list P4\nexit\nrouter bgp {basn}\n address-family ipv4 unicast\n  redistribute connected route-map P4\n exit-address-family\nexit\nEOF")
        finding("P4 beta announces the /32", sh(beta, "vtysh -f /tmp/p4.conf && echo ok"))
        time.sleep(10)
        finding("P4 after the move: the spine's view", sh(alpha, f"vtysh -c 'show bgp ipv4 unicast {svc}/32' | head -n 6", 1200))
        finding("P4 after the move: a pod on gamma -> the address", pod_wget("client-gamma", f"http://{svc}/"))
        finding("P4 after the move: a pod on beta -> the address", pod_wget("client-beta", f"http://{svc}/"))

    with subtest("P5: mon (no kube node) scrapes pods and nodes"):
        for m in [alpha, beta, mon]:
            trace_load(m)
        mon.execute("rm -f /tmp/p5.pcap; (timeout 25 tcpdump -U -ni any -c 30 -w /tmp/p5.pcap 'net 10.1.0.0/16' >/dev/null 2>&1 &)")
        time.sleep(1)
        for name in ["metrics-beta", "plain-beta"]:
            finding(f"P5 mon -> {name}:8080", code(mon, f"http://{ip[name]}:8080/"))
            finding(f"P5 mon -> {name}:8081 (another port)", code(mon, f"http://{ip[name]}:8081/"))
        finding("P5 mon -> metrics-beta ICMP", sh(mon, f"ping -c 2 -W 1 {ip['metrics-beta']} | tail -n 2"))
        for port, what in [(10250, "kubelet"), (9962, "cilium agent metrics"), (9100, "node exporter (who.py)"), (4244, "hubble")]:
            finding(f"P5 mon -> beta :{port} {what}", code(mon, f"-k https://{fabric['beta']['ipv4']}:{port}/metrics" if port == 10250 else f"http://{fabric['beta']['ipv4']}:{port}/metrics"))
        for m in [alpha, beta]:
            finding(f"P5 trace counters on {m.name}", trace_read(m))
        time.sleep(3)
        finding("P5 capture on mon", sh(mon, "tcpdump -nn -r /tmp/p5.pcap 2>/dev/null | head -n 8", 1500))
        finding("P5 the spine's forward chains", sh(alpha, "nft list ruleset | grep -E 'hook forward' | tr -s ' ' | tr '\\n' ';'", 1500))
        finding("P5 beta drops after mon's scrape", drop_counters(beta))
        finding("P5 the spine's drops", drop_counters(alpha))

    with subtest("P6: a scraper on a kube node of the same cluster (alpha's host) scrapes pods"):
        for name in ["metrics-alpha", "plain-alpha", "metrics-beta", "plain-gamma"]:
            finding(f"P6 alpha host -> {name}:8080", code(alpha, f"http://{ip[name]}:8080/"))
            finding(f"P6 alpha host -> {name}:8081", code(alpha, f"http://{ip[name]}:8081/"))
        spec = {"nodeName": "alpha", "hostNetwork": True, "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
                "containers": [{"name": "c", "image": "busybox:1.36.1", "command": ["sh", "-c", "sleep infinity"]}]}
        placed = None
        for ns in ["default", "kube-system"]:
            obj = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "scraper-alpha", "namespace": ns}, "spec": spec}
            rc, out = alpha.execute(f"cat <<'EOF' | {KUBECTL} apply -f - 2>&1\n{json.dumps(obj)}\nEOF")
            finding(f"P6 a hostNetwork pod in {ns}", f"rc={rc} {out.strip()[:300]}")
            if rc == 0:
                placed = ns
                break
        if placed:
            alpha.wait_until_succeeds(f"{KUBECTL} -n {placed} wait --for=condition=Ready pod/scraper-alpha --timeout=30s", timeout=120)
            for name in ["plain-beta", "plain-gamma"]:
                finding(f"P6 a hostNetwork pod on alpha ({placed}) -> {name}:8081", pod_wget("scraper-alpha", f"http://{ip[name]}:8081/", ns=placed))
        finding("P6 Cilium's identity of alpha seen on beta", sh(alpha, f"{KUBECTL} -n kube-system exec $({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=beta -o name) -c cilium-agent -- cilium-dbg ip list 2>/dev/null | grep -E '{fabric['alpha']['ipv4']}|reserved:(host|remote-node)' | head -n 4", 900))

    with subtest("P7: a pod open to scraping stays closed to the outside"):
        outside.succeed(f"ip route add {POD4} via {underlay['beta']}")
        for name in ["metrics-beta", "plain-beta"]:
            finding(f"P7 outside -> {name}:8080", code(outside, f"http://{ip[name]}:8080/"))
        finding("P7 beta drops", drop_counters(beta))
        # control: the same pod answers mon and a member host
        finding("P7 control: beta's own host -> metrics-beta:8080", code(beta, f"http://{ip['metrics-beta']}:8080/"))

    # ---- run Q (round 6 follow-up): trace the gaps of run P and try the design ----
    MON4 = fabric["mon"]["ipv4"]
    MON6 = fabric["mon"]["ipv6"]
    ip6 = {}
    for p in pods:
        if p["metadata"]["namespace"] in ("default", "other"):
            for a in p["status"].get("podIPs", []):
                if ":" in a["ip"]:
                    ip6[p["metadata"]["name"]] = a["ip"]
    finding("Q pods IPv6", ip6)


    def cil(node):
        return alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o name").strip()


    def agent(node, cmd, limit=1500):
        return sh(alpha, f"{KUBECTL} -n kube-system exec {cil(node)} -c cilium-agent -- {cmd}", limit)


    def drops_start(node, seconds=14):
        alpha.execute(f"rm -f /tmp/drops-{node}.txt; ({KUBECTL} -n kube-system exec {cil(node)} -c cilium-agent -- timeout {seconds} cilium-dbg monitor --type drop > /tmp/drops-{node}.txt 2>&1 &)")


    def drops_read(node, pat):
        return sh(alpha, f"grep -F '{pat}' /tmp/drops-{node}.txt | cut -c1-240 | sort | uniq -c | head -n 6 | tr '\\n' ';'", 2000)


    def kube_try(obj):
        rc, out = alpha.execute(f"cat <<'EOF' | {KUBECTL} apply -f - 2>&1\n{json.dumps(obj)}\nEOF")
        return f"rc={rc} {out.strip()[:300]}"


    def ccnp(name, spec):
        return kube_try({"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": name}, "spec": spec})


    def mon_matrix(tag):
        row = {}
        for name in ["metrics-beta", "plain-beta", "metrics-alpha", "plain-alpha"]:
            for port in [8080, 8081]:
                rc, _ = mon.execute(f"curl -s --max-time 3 http://{ip[name]}:{port}/ >/dev/null 2>&1")
                row[f"{name}:{port}"] = rc
        rc, _ = mon.execute(f"ping -c 1 -W 1 {ip['metrics-beta']} >/dev/null 2>&1")
        row["metrics-beta icmp"] = rc
        if "metrics-beta" in ip6:
            for name in ["metrics-beta", "plain-beta"]:
                for port in [8080, 8081]:
                    rc, _ = mon.execute(f"curl -g -s --max-time 3 'http://[{ip6[name]}]:{port}/' >/dev/null 2>&1")
                    row[f"{name}:{port} v6"] = rc
        finding(f"{tag}: mon -> pods (curl rc: 0 answered, 7 refused, 28 dropped)", row)


    def controls(tag):
        row = {
            "pod client-gamma -> plain-beta:8081": pod_wget("client-gamma", f"http://{ip['plain-beta']}:8081/"),
            "pod client-alpha -> metrics-beta:8080": pod_wget("client-alpha", f"http://{ip['metrics-beta']}:8080/"),
            "alpha host -> plain-beta:8081": code(alpha, f"http://{ip['plain-beta']}:8081/"),
            "outside -> metrics-beta:8080 (must stay 28)": code(outside, f"http://{ip['metrics-beta']}:8080/"),
            "outside -> plain-beta:8080 (must stay 28)": code(outside, f"http://{ip['plain-beta']}:8080/"),
        }
        finding(f"{tag}: controls", row)


    with subtest("Q1: who drops mon -> pod today"):
        finding("Q1 beta's ipcache for mon", agent("beta", f"cilium-dbg bpf ipcache get {MON4}"))
        finding("Q1 beta's identity list for mon", agent("beta", f"cilium-dbg ip list | grep -F '{MON4}' | head -n 3"))
        for n in ["alpha", "beta"]:
            drops_start(n)
        mon.execute("rm -f /tmp/q1.pcap; (timeout 14 tcpdump -U -ni any -c 60 -w /tmp/q1.pcap 'tcp port 8080 or icmp' >/dev/null 2>&1 &)")
        time.sleep(2)
        mon_matrix("Q1 today")
        time.sleep(13)
        for n in ["alpha", "beta"]:
            finding(f"Q1 cilium drops on {n} that name mon", drops_read(n, MON4))
            finding(f"Q1 cilium drop lines on {n} (count)", sh(alpha, f"wc -l < /tmp/drops-{n}.txt; head -n 3 /tmp/drops-{n}.txt | cut -c1-200"))
        finding("Q1 capture on mon (no address filter)", sh(mon, "tcpdump -nn -r /tmp/q1.pcap 2>/dev/null | cut -c1-150 | head -n 14", 2500))
        finding("Q1 the guard as built", sh(alpha, f"{KUBECTL} get ccnp clan-outside-to-pods -o json | jq -c .spec.ingressDeny"))

    with subtest("Q2: the guard with an exception for the scraper"):
        write = "cat > /tmp/guard.json <<'EOF'\n" + json.dumps({"spec": {"ingressDeny": [{"fromCIDRSet": [{"cidr": "0.0.0.0/0", "except": [MON4 + "/32"]}, {"cidr": "::/0", "except": [MON6 + "/128"]}]}]}}) + "\nEOF"
        alpha.succeed(write)
        finding("Q2 patch the guard", sh(alpha, f"{KUBECTL} patch ccnp clan-outside-to-pods --type merge --patch-file /tmp/guard.json"))
        time.sleep(8)
        finding("Q2 the guard now", sh(alpha, f"{KUBECTL} get ccnp clan-outside-to-pods -o json | jq -c .spec.ingressDeny"))
        finding("Q2 beta's identity list for mon", agent("beta", f"cilium-dbg ip list | grep -F '{MON4}' | head -n 3"))
        for n in ["alpha", "beta"]:
            drops_start(n)
        time.sleep(2)
        mon_matrix("Q2 guard with the exception")
        controls("Q2")
        time.sleep(12)
        for n in ["alpha", "beta"]:
            finding(f"Q2 cilium drops on {n} that name mon", drops_read(n, MON4))

    with subtest("Q3: narrow the scraper to labelled pods and one port, by deny rules"):
        scr = [MON4 + "/32", MON6 + "/128"]
        nodeny = {"ingress": False, "egress": False}
        finding("Q3 apply clan-scrape-pods", ccnp("clan-scrape-pods", {
            "description": "A scraper reaches only pods labelled clan.lol/scrape=true.",
            "endpointSelector": {"matchExpressions": [{"key": "clan.lol/scrape", "operator": "NotIn", "values": ["true"]}]},
            "enableDefaultDeny": nodeny,
            "ingressDeny": [{"fromCIDR": scr}],
        }))
        finding("Q3 apply clan-scrape-ports", ccnp("clan-scrape-ports", {
            "description": "A scraper reaches only the declared port (8080).",
            "endpointSelector": {},
            "enableDefaultDeny": nodeny,
            "ingressDeny": [
                {"fromCIDR": scr, "toPorts": [{"ports": [
                    {"port": "1", "endPort": 8079, "protocol": "TCP"},
                    {"port": "8081", "endPort": 65535, "protocol": "TCP"},
                    {"port": "1", "endPort": 65535, "protocol": "UDP"},
                ]}]},
                {"fromCIDR": scr, "icmps": [{"fields": [{"type": 8, "family": "IPv4"}, {"type": 128, "family": "IPv6"}]}]},
            ],
        }))
        time.sleep(8)
        finding("Q3 policies", sh(alpha, f"{KUBECTL} get ccnp -o json | jq -c '[.items[] | {{n: .metadata.name, ok: (.status.conditions // [] | map(.type + \"=\" + .status) | join(\",\"))}}]'", 1500))
        for n in ["alpha", "beta"]:
            drops_start(n)
        time.sleep(2)
        mon_matrix("Q3 narrowed (wanted: metrics 8080 = 0, all else 28)")
        controls("Q3")
        time.sleep(12)
        for n in ["alpha", "beta"]:
            finding(f"Q3 cilium drops on {n} that name mon", drops_read(n, MON4))

    with subtest("Q7: mon scrapes node targets through one firewall row"):
        finding("Q7 add: beta's row for mon (9100, 10250)", sh(beta, f"nft add rule inet nixos-fw input-allow ip saddr {MON4} tcp dport {{ 9100, 10250 }} accept && echo ok"))
        finding("Q7 mon -> beta :9100", code(mon, f"http://{fabric['beta']['ipv4']}:9100/"))
        finding("Q7 mon -> beta :10250 kubelet (HTTP code)", sh(mon, f"curl -sk --max-time 3 -o /dev/null -w '%{{http_code}}' https://{fabric['beta']['ipv4']}:10250/metrics; echo \" rc=$?\""))
        finding("Q7 control: mon -> beta :9101", code(mon, f"http://{fabric['beta']['ipv4']}:9101/"))
        finding("Q7 control: mon -> alpha :6443 (the API stays closed)", code(mon, f"-k https://{fabric['alpha']['ipv4']}:6443/version"))
        finding("Q7 control: mon -> gamma :9100 (no row there)", code(mon, f"http://{fabric['gamma']['ipv4']}:9100/"))

    with subtest("Q6: a host reaches a Kubernetes Service"):
        finding("Q6 Service metrics (ClusterIP)", kube_try({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "metrics", "namespace": "default"}, "spec": {"selector": {"app": "metrics"}, "ports": [{"port": 8080, "targetPort": 8080}]}}))
        time.sleep(3)
        cip = alpha.succeed(f"{KUBECTL} get svc metrics -o jsonpath='{{.spec.clusterIP}}'").strip()
        finding("Q6 ClusterIP", cip)
        finding("Q6 alpha host (server) -> ClusterIP", code(alpha, f"http://{cip}:8080/"))
        finding("Q6 beta host (agent) -> ClusterIP", code(beta, f"http://{cip}:8080/"))
        finding("Q6 mon -> ClusterIP (no route wanted)", code(mon, f"http://{cip}:8080/"))
        finding("Q6 pod -> ClusterIP (control)", pod_wget("client-gamma", f"http://{cip}:8080/"))

    with subtest("Q5: pods keep their address toward fabric members (BPF ip-masq-agent)"):
        outside.execute("(timeout 10 tcpdump -ni any -c 2 'tcp port 9999' > /tmp/q5a.txt 2>&1 &)")
        time.sleep(1)
        pod_wget("client-beta", f"http://{underlay['outside']}:9999/")
        time.sleep(2)
        finding("Q5 before: pod -> outside :9999 as seen by outside", sh(outside, "grep -E ' IP ' /tmp/q5a.txt | cut -c1-140 | head -n 2"))
        masq = "nonMasqueradeCIDRs:\n- 10.0.0.0/8\n- 192.168.77.0/24\nmasqLinkLocal: false\n"
        alpha.succeed("cat > /tmp/masq-cm.json <<'EOF'\n" + json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "ip-masq-agent", "namespace": "kube-system"}, "data": {"config": masq}}) + "\nEOF")
        alpha.succeed("cat > /tmp/masq-cc.json <<'EOF'\n" + json.dumps({"data": {"enable-ip-masq-agent": "true"}}) + "\nEOF")
        alpha.succeed("cat > /tmp/masq-ds.json <<'EOF'\n" + json.dumps([
            {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "ip-masq-agent", "configMap": {"name": "ip-masq-agent", "optional": True, "items": [{"key": "config", "path": "ip-masq-agent"}]}}},
            {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"name": "ip-masq-agent", "mountPath": "/etc/config", "readOnly": True}},
        ]) + "\nEOF")
        finding("Q5 enable ip-masq-agent", sh(alpha, f"{KUBECTL} apply -f /tmp/masq-cm.json && {KUBECTL} -n kube-system patch configmap cilium-config --type merge --patch-file /tmp/masq-cc.json && {KUBECTL} -n kube-system patch daemonset cilium --type json --patch-file /tmp/masq-ds.json"))
        rc, out = alpha.execute(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=420s 2>&1 | tail -n 1")
        finding("Q5 agents rolled", f"rc={rc} {out.strip()[:200]}")
        time.sleep(20)
        finding("Q5 ipmasq map on beta", agent("beta", "cilium-dbg bpf ipmasq list"))
        mon.execute("rm -f /tmp/q5.pcap; (timeout 16 tcpdump -U -ni any -c 40 -w /tmp/q5.pcap 'tcp port 9100' >/dev/null 2>&1 &)")
        time.sleep(1)
        for src in ["client-beta", "client-alpha", "client-gamma"]:
            finding(f"Q5 {src} ({ip[src]}) -> mon :9100", pod_wget(src, f"http://{MON4}:9100/"))
        finding("Q5 control: a pod -> mon :9101 (no row)", pod_wget("client-beta", f"http://{MON4}:9101/"))
        time.sleep(3)
        finding("Q5 capture on mon", sh(mon, "tcpdump -nn -r /tmp/q5.pcap 2>/dev/null | grep -F 'Flags [S]' | cut -c1-120 | head -n 6", 1500))
        finding("Q5 source mon's service saw", sh(mon, "journalctl -u who9100 --no-pager -o cat | tail -n 8 | tr '\\n' ';'"))
        outside.execute("(timeout 10 tcpdump -ni any -c 2 'tcp port 9999' > /tmp/q5b.txt 2>&1 &)")
        time.sleep(1)
        pod_wget("client-beta", f"http://{underlay['outside']}:9999/")
        time.sleep(2)
        finding("Q5 after: pod -> outside :9999 as seen by outside (must not change)", sh(outside, "grep -E ' IP ' /tmp/q5b.txt | cut -c1-140 | head -n 2"))
        # the policies of Q2 and Q3 after every agent restarted
        mon_matrix("Q5 after the agents restarted (wanted as Q3)")
        controls("Q5 after the agents restarted")

    with subtest("Q4: only labelled namespaces reach a host service (an egress deny)"):
        finding("Q4 apply clan-host-service-9100", ccnp("clan-host-service-9100", {
            "description": "No pod reaches the host service on 9100 unless it or its namespace is labelled clan.lol/host-service=allow.",
            "endpointSelector": {"matchExpressions": [
                {"key": "clan.lol/host-service", "operator": "NotIn", "values": ["allow"]},
                {"key": "io.cilium.k8s.namespace.labels.clan.lol/host-service", "operator": "NotIn", "values": ["allow"]},
            ]},
            "enableDefaultDeny": {"ingress": False, "egress": False},
            "egressDeny": [
                {"toEntities": ["host", "remote-node"], "toPorts": [{"ports": [{"port": "9100", "protocol": "TCP"}]}]},
                {"toCIDR": [MON4 + "/32"], "toPorts": [{"ports": [{"port": "9100", "protocol": "TCP"}]}]},
            ],
        }))
        finding("Q4 label namespace other", sh(alpha, f"{KUBECTL} label namespace other clan.lol/host-service=allow --overwrite"))
        time.sleep(10)
        row = {
            "default/client-gamma -> beta :9100 (wanted: refused)": pod_wget("client-gamma", f"http://{fabric['beta']['ipv4']}:9100/"),
            "default/client-beta -> beta :9100, its own node (wanted: refused)": pod_wget("client-beta", f"http://{fabric['beta']['ipv4']}:9100/"),
            "default/client-beta -> mon :9100 (wanted: refused)": pod_wget("client-beta", f"http://{MON4}:9100/"),
            "other/client-other -> beta :9100 (wanted: answered)": pod_wget("client-other", f"http://{fabric['beta']['ipv4']}:9100/", ns="other"),
            "other/client-other -> mon :9100 (wanted: answered)": pod_wget("client-other", f"http://{MON4}:9100/", ns="other"),
            "control: default/client-gamma -> metrics-beta:8080": pod_wget("client-gamma", f"http://{ip['metrics-beta']}:8080/"),
            "control: default/client-gamma -> the API Service": sh(alpha, f"{in_pod('client-gamma')} sh -c 'nc -w 3 -z kubernetes.default.svc 443; echo rc=$?'"),
        }
        finding("Q4 egress guard", row)

    with subtest("Q8: can a node be narrowed to declared pod ports (DP-K26)?"):
        def probed(name, port):
            spec = {"nodeName": "gamma", "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
                    "containers": [{"name": "c", "image": "busybox:1.36.1", "command": ["sh", "-c", two],
                                    "readinessProbe": {"httpGet": {"path": "/", "port": port}, "periodSeconds": 2, "failureThreshold": 2}}]}
            return kube_try({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": "default", "labels": {"app": "k26"}}, "spec": spec})
        finding("Q8 pod probed on 8080", probed("probe-ok", 8080))
        finding("Q8 pod probed on 8081", probed("probe-denied", 8081))
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/probe-ok pod/probe-denied --timeout=30s", timeout=180)
        k26 = json.loads(alpha.succeed(f"{KUBECTL} get pods -l app=k26 -o json"))["items"]
        kip = {p["metadata"]["name"]: p["status"]["podIP"] for p in k26}
        finding("Q8 apply clan-k26", ccnp("clan-k26", {
            "description": "probe: nodes reach these pods on 8080 only",
            "endpointSelector": {"matchLabels": {"app": "k26"}},
            "enableDefaultDeny": {"ingress": False, "egress": False},
            "ingressDeny": [{"fromEntities": ["host", "remote-node"], "toPorts": [{"ports": [
                {"port": "1", "endPort": 8079, "protocol": "TCP"},
                {"port": "8081", "endPort": 65535, "protocol": "TCP"},
            ]}]}],
        }))
        time.sleep(20)
        row = {
            "alpha host (remote-node) -> probe-ok:8080": code(alpha, f"http://{kip['probe-ok']}:8080/"),
            "alpha host (remote-node) -> probe-ok:8081": code(alpha, f"http://{kip['probe-ok']}:8081/"),
            "gamma host (host) -> probe-ok:8081": code(gamma, f"http://{kip['probe-ok']}:8081/"),
            "pod client-beta -> probe-ok:8081 (control)": pod_wget("client-beta", f"http://{kip['probe-ok']}:8081/"),
            "Ready after 20 s": sh(alpha, f"{KUBECTL} get pods -l app=k26 -o json | jq -c '[.items[] | {{n: .metadata.name, ready: (.status.conditions[] | select(.type == \"Ready\") | .status)}}]'"),
        }
        finding("Q8 a node narrowed to 8080", row)

    print("PROBE_HOST_SERVICES_OK")
  '';
}
