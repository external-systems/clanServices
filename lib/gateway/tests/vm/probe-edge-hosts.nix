# probe-edge-hosts (round 5, a throwaway probe; specs/edge-ecmp.md).
#
# Edge ECMP with backends that are NOT kube nodes: a NixOS systemd
# service and a Docker container behind a border. It prints FINDING
# lines; it asserts nothing but its own setup.
#
#   router (provider, clients) ── eth1 ── border ── edge tunnels ── h1, h2, h3
#
# Everything of the design is set up at run time (VRF, tunnels, FRR,
# rules), as in probe E.
{inputs, ...}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  server = builtins.toFile "edge-server.py" ''
    import http.server
    import socket
    import socketserver
    import sys
    import threading
    import time

    name, bind, tport, uport = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])


    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path.startswith("/drip"):
                self.send_response(200)
                self.send_header("Content-Length", "20")
                self.end_headers()
                for _ in range(20):
                    self.wfile.write(b"x")
                    self.wfile.flush()
                    time.sleep(0.45)
                return
            if self.path.startswith("/bytes"):
                body = b"a" * 300000
            else:
                body = (name + " " + self.client_address[0] + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)


        def do_POST(self):
            left = int(self.headers.get("Content-Length", "0"))
            got = 0
            while left > 0:
                chunk = self.rfile.read(min(left, 4096))
                if not chunk:
                    break
                got += len(chunk)
                left -= len(chunk)
            body = (name + " " + self.client_address[0] + " " + str(got) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)


    class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True


    def udp():
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind((bind, uport))
        while True:
            d, peer = s.recvfrom(65535)
            s.sendto((name + " " + peer[0] + " " + str(len(d)) + "\n").encode(), peer)


    threading.Thread(target=udp, daemon=True).start()
    S((bind, tport), H).serve_forever()
  '';
  node = n: {pkgs, ...}: {
    imports = [
      (import ../../../../tests/ifstate-vm.nix {
        inherit ifstateOverlay;
        addresses = ["192.168.1.${toString n}/24"];
        withBase = true;
      })
    ];
    virtualisation = {
      cores = 2;
      memorySize = 1536;
    };
    environment = {
      etc."edge-server.py".source = server;
      systemPackages = [
        pkgs.jq
        pkgs.curl
        pkgs.tcpdump
        pkgs.nftables
        pkgs.netcat-openbsd
        pkgs.python3
        pkgs.wireguard-tools
        pkgs.conntrack-tools
      ];
    };
    services.frr = {
      bgpd.enable = true;
      bfdd.enable = true;
      config = ''
        ip forwarding
      '';
    };
    networking.nftables.enable = true;
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  };
in {
  name = "probe-edge-hosts";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory.machines = {
      router = {};
      border = {};
      h1 = {};
      h2 = {};
      h3 = {};
    };
  };

  nodes = {
    router = {
      imports = [(node 3)];
      networking.firewall.enable = false;
    };
    border = node 1;
    h1 = node 11;
    h3 = node 13;
    h2 = {pkgs, ...}: {
      imports = [(node 12)];
      virtualisation = {
        docker.enable = true;
        podman.enable = true;
        diskSize = 4096;
      };
      environment.etc."cnet-guard.py".source = ./probe-cnet-guard.py;
      environment.etc."edge-image".source = pkgs.dockerTools.buildLayeredImage {
        name = "edge-server";
        tag = "1";
        contents = [pkgs.python3];
        config.Entrypoint = ["${pkgs.python3}/bin/python3" "${server}"];
      };
    };
  };

  testScript = ''
    import time

    start_all()
    HOSTS = {"h1": h1, "h2": h2, "h3": h3}
    UL = {"h1": "192.168.1.11", "h2": "192.168.1.12", "h3": "192.168.1.13"}
    IDX = {"h1": 1, "h2": 2, "h3": 3}
    C4 = "198.51.100.7"
    VIP, DVIP = "172.16.1.100", "172.16.1.101"


    def finding(key, detail):
        print(f"FINDING {key}: {detail}")


    def sh(machine, cmd, limit=1500):
        code, out = machine.execute(f"( {cmd} ) 2>&1")
        return f"rc={code} {out.strip()[:limit]}"


    def steps(machine, tag, cmds):
        bad = []
        for c in cmds:
            code, out = machine.execute(f"( {c} ) 2>&1")
            if code != 0:
                bad.append(f"{c} -> {out.strip()[:200]}")
        finding(f"{tag} failed steps", bad)


    def vty(m, conf):
        m.succeed(f"cat > /tmp/vty.conf <<'EOF'\n{conf}\nEOF")
        return sh(m, "vtysh -f /tmp/vty.conf", 600)


    def nft_load(m, name, conf):
        m.succeed(f"cat > /tmp/{name}.nft <<'EOF'\n{conf}EOF")
        return sh(m, f"nft -f /tmp/{name}.nft")


    def counters(m, table):
        return sh(m, f"nft list table {table} | grep counter | sed -E 's/counter packets ([0-9]+) bytes [0-9]+/=\\1/' | tr -s ' ' | tr '\\n' ';'", 1200)


    def tun(i):
        return f"10.250.{i}.0", f"10.250.{i}.1"


    with subtest("machines are up"):
        for m in [router, border, h1, h2, h3]:
            m.wait_for_unit("multi-user.target")
            m.wait_for_unit("frr.service")
        router.succeed("ping -c 2 -W 2 192.168.1.1")
        finding("S0 versions", sh(border, "uname -r; vtysh -c 'show version' | head -n 1; nft --version"))
        finding("S0 border nft tables and forward policy", sh(border, "nft list tables | tr '\\n' ' '; nft list ruleset | grep -E 'hook (forward|prerouting|input)' | tr -s ' ' | tr '\\n' ';'"))

    with subtest("probe H (round 5): edge ECMP to host services"):
        # --- the provider and its clients ---------------------------------
        router.succeed(f"ip addr add {C4}/32 dev lo")
        router.succeed(
            "ip netns add cl && ip link add cl0 type veth peer name cl1 netns cl && ip addr add 198.51.100.65/26 dev cl0 && ip link set cl0 up"
            " && ip netns exec cl ip link set lo up && ip netns exec cl ip link set cl1 up"
            " && for i in 71 72 73 74 75 76 77; do ip netns exec cl ip addr add 198.51.100.$i/26 dev cl1; done"
            " && ip netns exec cl ip route add default via 198.51.100.65"
        )
        router.succeed("ip route add 172.16.1.96/27 via 192.168.1.1 dev eth1")
        bmac = border.succeed("cat /sys/class/net/eth1/address").strip()
        spoof = (
            "table inet spoof {\n chain pre {\n  type filter hook prerouting priority -10; policy accept;\n"
            f"  iifname \"eth1\" ip saddr 172.16.1.96/27 ether saddr != {bmac} counter drop\n"
            "  iifname \"eth1\" ip saddr { 192.168.77.0/24, 10.0.0.0/8, 172.17.0.0/16 } counter drop\n }\n"
            " chain out {\n  type filter hook output priority 0; policy accept;\n  icmp type destination-unreachable icmp code 4 counter\n }\n}\n"
        )
        finding("S1 provider anti-spoofing (an entry source only from the border)", nft_load(router, "spoof", spoof))

        # --- the border ----------------------------------------------------
        steps(border, "S1 border", [
            "ip link add edge type vrf table 4300",
            "ip link set edge up",
            "ip route add default via 192.168.1.3 dev eth1 onlink vrf edge",
            "ip route add unreachable 172.16.1.96/27 metric 4000 vrf edge",
            "sysctl -qw net.ipv4.fib_multipath_hash_policy=1",
            "ip route replace 198.51.100.0/24 via 192.168.1.3 dev eth1",
            "ip rule add pref 900 iif eth1 to 172.16.1.96/27 lookup 4300",
            "nft add rule inet nixos-fw input-allow udp dport 52000-52199 accept",
            "nft add rule inet nixos-fw input-allow iifname \"eo-*\" tcp dport 179 accept",
            "nft add rule inet nixos-fw input-allow iifname \"edge\" tcp dport 179 accept",
            "nft add rule inet nixos-fw rpfilter-allow iifname \"eth1\" ip daddr 172.16.1.96/27 accept",
            "nft add rule inet nixos-fw rpfilter-allow iifname \"eo-*\" ip saddr 172.16.1.96/27 accept",
        ])
        for n, m in HOSTS.items():
            i = IDX[n]
            b4, n4 = tun(i)
            for mm, dev in [(border, f"eo-{n}"), (m, "ei-b")]:
                mm.succeed(f"umask 077; wg genkey > /run/{dev}.key; wg pubkey < /run/{dev}.key > /run/{dev}.pub")
            pb, pn = border.succeed(f"cat /run/eo-{n}.pub").strip(), m.succeed("cat /run/ei-b.pub").strip()
            steps(border, f"S2 border tunnel to {n}", [
                f"ip link add eo-{n} type wireguard",
                f"wg set eo-{n} private-key /run/eo-{n}.key listen-port {52000 + i} peer {pn} endpoint {UL[n]}:{52100 + i} allowed-ips {n4}/32,172.16.1.96/27 persistent-keepalive 15",
                f"ip link set eo-{n} master edge",
                f"ip link set eo-{n} mtu 1420",
                f"ip addr add {b4}/31 dev eo-{n}",
                f"ip link set eo-{n} up",
            ])
            steps(m, f"S2 {n}", [
                "ip link add ei-b type wireguard",
                f"wg set ei-b private-key /run/ei-b.key listen-port {52100 + i} peer {pb} endpoint 192.168.1.1:{52000 + i} allowed-ips 0.0.0.0/0 persistent-keepalive 15",
                "ip link set ei-b mtu 1420",
                f"ip addr add {n4}/31 dev ei-b",
                "ip link set ei-b up",
                "ip route replace default via 192.168.1.3 dev eth1",
                "ip link add edge0 type dummy",
                "ip link set edge0 up",
                f"ip route add default via {b4} dev ei-b table 4401",
                "ip route add throw 192.168.0.0/16 table 4401",
                "ip route add throw 10.0.0.0/8 table 4401",
                "ip rule add pref 950 from 172.16.1.96/27 lookup 4401",
                "nft add rule inet nixos-fw input-allow udp dport 52000-52199 accept",
                "nft add rule inet nixos-fw input-allow iifname \"ei-b\" tcp dport 179 accept",
                "nft add rule inet nixos-fw input-allow iifname \"ei-b\" ip daddr 172.16.1.96/27 tcp dport 80 accept",
                "nft add rule inet nixos-fw input-allow iifname \"ei-b\" ip daddr 172.16.1.96/27 udp dport 9000-9002 accept",
                "nft add rule inet nixos-fw rpfilter-allow iifname \"ei-b\" ip daddr 172.16.1.96/27 accept",
            ])
            finding(f"S2 ping {n} -> border over the tunnel", sh(m, f"ping -c1 -W2 {b4} >/dev/null && echo ok"))
        bconf = ["ip prefix-list EDGE-VIP4 seq 5 permit 172.16.1.96/27 ge 32", "route-map EDGE-IN4 permit 10\n match ip address prefix-list EDGE-VIP4\nexit",
                 "route-map EDGE-NONE deny 10\nexit",
                 "router bgp 4200001001 vrf edge", " bgp router-id 192.168.1.1", " no bgp default ipv4-unicast", " bgp bestpath as-path multipath-relax"]
        for n in HOSTS:
            bconf += [f" neighbor {tun(IDX[n])[1]} remote-as external", f" neighbor {tun(IDX[n])[1]} timers 3 9"]
        bconf += [" address-family ipv4 unicast", "  maximum-paths 8"]
        for n in HOSTS:
            bconf += [f"  neighbor {tun(IDX[n])[1]} activate", f"  neighbor {tun(IDX[n])[1]} route-map EDGE-IN4 in", f"  neighbor {tun(IDX[n])[1]} route-map EDGE-NONE out"]
        bconf += [" exit-address-family", "exit"]
        finding("S3 border FRR", vty(border, "\n".join(bconf)))
        for n, m in HOSTS.items():
            b4 = tun(IDX[n])[0]
            finding(f"S3 {n} FRR", vty(m, "\n".join([
                "ip prefix-list EDGE-VIP4 seq 5 permit 172.16.1.96/27 ge 32", "route-map EDGE-OUT4 permit 10\n match ip address prefix-list EDGE-VIP4\nexit",
                "route-map EDGE-NONE deny 10\nexit",
                f"router bgp 42000020{IDX[n]}", f" bgp router-id {UL[n]}", " no bgp default ipv4-unicast",
                f" neighbor {b4} remote-as external", f" neighbor {b4} timers 3 9",
                " address-family ipv4 unicast", "  redistribute connected route-map EDGE-OUT4", f"  neighbor {b4} activate",
                f"  neighbor {b4} route-map EDGE-OUT4 out", f"  neighbor {b4} route-map EDGE-NONE in", " exit-address-family", "exit"])))

        # --- the host service: the VIP lives on a dummy link while the service runs
        unit = (
            "[Unit]\nDescription=edge web %i\n[Service]\n"
            "ExecStartPre=/run/current-system/sw/bin/ip addr replace 172.16.1.100/32 dev edge0\n"
            "ExecStart=/run/current-system/sw/bin/python3 /etc/edge-server.py %H 172.16.1.100 80 9000\n"
            "ExecStopPost=/run/current-system/sw/bin/ip addr del 172.16.1.100/32 dev edge0\n"
        )
        for n, m in HOSTS.items():
            m.succeed(f"cat > /run/systemd/system/edgeweb.service <<'EOF'\n{unit}EOF")
            m.succeed("systemctl daemon-reload && systemctl start edgeweb.service")
        time.sleep(15)
        finding("S4 border sessions", sh(border, "vtysh -c 'show bgp vrf edge summary' | grep -E '^10\\.250' | tr -s ' ' | cut -d' ' -f1,3,9,10 | tr '\\n' ';'"))
        finding("S4 border VRF routes", sh(border, "ip route show vrf edge"))

        def spread(url=f"http://{VIP}/", n=30, how=f"--interface {C4}"):
            out = router.execute(f"for i in $(seq 1 {n}); do curl -s --max-time 2 {how} {url} || echo FAIL -; done")[1]
            res: dict[str, int] = {}
            for ln in out.splitlines():
                if ln.strip():
                    res[ln.strip()] = res.get(ln.strip(), 0) + 1
            return res

        def udp(dst, port, n=12, src=C4, base=45000):
            out = router.execute(f"for p in $(seq {base + 1} {base + n}); do echo hello | timeout 2 nc -u -w 1 -s {src} -p $p {dst} {port} || echo; done")[1]
            res: dict[str, int] = {}
            for ln in out.splitlines():
                if ln.strip():
                    res[ln.strip()] = res.get(ln.strip(), 0) + 1
            return res or "nothing answered"

        # --- H1: a systemd service on three hosts --------------------------
        finding("H1 TCP spread, the client's address as the service sees it", spread())
        finding("H1 one connection, 6 requests (keep-alive)", sh(router, f"curl -s --max-time 5 --interface {C4} " + " ".join([f"http://{VIP}/"] * 6) + " | tr '\\n' ';'"))
        finding("H1 UDP spread (a socket bound to the entry address)", udp(VIP, 9000))
        finding("H1 300 kB TCP", sh(router, f"curl -s --max-time 10 --interface {C4} http://{VIP}/bytes | wc -c"))
        finding("H1 a 3000 byte UDP datagram (fragments)", sh(router, f"head -c 3000 /dev/zero | tr '\\0' a | timeout 3 nc -u -w 2 -s {C4} {VIP} 9000"))
        finding("H1 provider anti-spoofing drops", counters(router, "inet spoof"))
        # a UDP socket bound to every address answers from the wrong one
        h1.succeed("systemd-run --unit=wild $(command -v python3) /etc/edge-server.py wild-h1 0.0.0.0 8081 9001")
        time.sleep(2)
        finding("H1b UDP to a wildcard socket on h1 (source of the answer is chosen by the route)", sh(router, f"for p in 45101 45102 45103 45104 45105 45106; do echo hi | timeout 2 nc -u -w 1 -s {C4} -p $p {VIP} 9001 || echo; done | sort | uniq -c | tr '\\n' ';'"))
        finding("H1b h1: where the wildcard answer went", sh(h1, f"ip route get {C4}; ip route get {C4} from {VIP}"))
        finding("H1b provider anti-spoofing drops", counters(router, "inet spoof"))
        h1.execute("systemctl stop wild")

        # --- H4: the service stops: the address goes, the route goes --------
        loop = (
            "PATH=/run/current-system/sw/bin:$PATH\n"
            "for i in $(seq 1 $3); do\n"
            "  [ -e /tmp/$1.stop ] && break\n"
            "  t=$(date +%s.%N | cut -c1-14)\n"
            "  if curl -sf --max-time 1 --interface 198.51.100.7 -o /tmp/$1.h $2; then echo \"ok $t $(cut -d' ' -f1 /tmp/$1.h)\"; else echo \"bad $t -\"; fi\n"
            "  sleep 0.1\n"
            "done\n"
        )
        router.succeed(f"cat > /tmp/eloop.sh <<'EOF'\n{loop}EOF")

        def loop_run(tag, action, n=600, settle=10):
            router.execute(f"systemctl stop {tag} 2>/dev/null; systemctl reset-failed {tag} 2>/dev/null; rm -f /tmp/{tag}.log /tmp/{tag}.stop")
            router.succeed(f"systemd-run --unit={tag} -p StandardOutput=file:/tmp/{tag}.log $(command -v bash) /tmp/eloop.sh {tag} http://{VIP}/ {n}")
            time.sleep(4)
            detail = action()
            time.sleep(settle)
            router.succeed(f"touch /tmp/{tag}.stop")
            time.sleep(2)
            router.execute(f"systemctl stop {tag}")
            rows = [ln.split(" ") for ln in router.succeed(f"cat /tmp/{tag}.log").splitlines() if ln.count(" ") == 2]
            spans, cur = [], None
            served: dict[str, int] = {}
            for r, t, h in rows:
                if r == "bad":
                    cur = [float(t), float(t)] if cur is None else [cur[0], float(t)]
                else:
                    served[h] = served.get(h, 0) + 1
                    if cur is not None:
                        spans.append(round(cur[1] - cur[0] + 0.1, 1))
                        cur = None
            if cur is not None:
                spans.append(round(cur[1] - cur[0] + 0.1, 1))
            return {"action": str(detail)[:70], "requests": len(rows), "failed": sum(1 for r in rows if r[0] == "bad"), "fail_spans_s": spans, "served_by": served}

        diag = (
            "table inet diag {\n chain pre {\n  type filter hook prerouting priority -400; policy accept;\n"
            "  iifname \"ei-b\" ip daddr 172.16.1.100 tcp flags & (syn | ack) == syn counter comment \"syn-arrives\"\n }\n"
            " chain inp {\n  type filter hook input priority 10; policy accept;\n"
            "  iifname \"ei-b\" ip daddr 172.16.1.100 tcp flags & (syn | ack) == syn counter comment \"syn-past-the-firewall\"\n }\n"
            " chain out {\n  type filter hook postrouting priority 300; policy accept;\n"
            "  oifname \"ei-b\" ip saddr 172.16.1.100 tcp flags & (syn | ack) == (syn | ack) counter comment \"synack-by-the-tunnel\"\n"
            "  oifname != \"ei-b\" ip saddr 172.16.1.100 tcp flags & (syn | ack) == (syn | ack) counter comment \"synack-elsewhere\"\n }\n}\n"
        )
        finding("H4 h3 diag counters", nft_load(h3, "diag", diag))

        def diag_now():
            return h3.succeed("nft list table inet diag | grep -oE 'packets [0-9]+ bytes [0-9]+ comment \"[a-z-]+\"' | sed -E 's/packets ([0-9]+) bytes [0-9]+ comment \"([a-z-]+)\"/\\2=\\1/' | tr '\\n' ' '").strip()

        def start_watch():
            h3.succeed("systemctl start edgeweb.service")
            rows = []
            for sec in range(0, 20, 2):
                paths = border.succeed(f"ip route show vrf edge {VIP} | grep -c nexthop || true").strip()
                rows.append(f"t+{sec}s paths={paths} {diag_now()}")
                time.sleep(2)
            return rows

        finding("H4 h3's service stops (ExecStopPost removes the address)", loop_run("h4a", lambda: h3.succeed("systemctl stop edgeweb.service; ip -br addr show edge0 | tr -s ' '").strip()))
        finding("H4 border paths", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop"))
        watch: list[str] = []
        finding("H4 h3's service starts", loop_run("h4b", lambda: watch.extend(start_watch()) or "started", 600, 4))
        for row in watch:
            finding("H4 after the start", row)
        finding("H4 h3 journal", sh(h3, "journalctl -u frr -u edgeweb --since -40s --no-pager -o cat | tail -n 12", 1800))
        finding("H4 border journal", sh(border, "journalctl -u frr --since -40s --no-pager -o cat | tail -n 8", 1500))
        finding("H4 h3's service is killed -9 (no Restart=)", loop_run("h4c", lambda: h3.succeed("systemctl kill -s KILL edgeweb.service; sleep 1; systemctl is-active edgeweb.service || true; ip -br addr show edge0 | tr -s ' '").strip()))
        h3.succeed("systemctl reset-failed edgeweb.service; systemctl start edgeweb.service")
        time.sleep(6)

        # --- H3: a Docker container behind an entry address ----------------
        finding("H3 docker load", sh(h2, "docker load -i /etc/edge-image | tail -n 1"))
        steps(h2, "H3 h2", [
            f"ip addr add {DVIP}/32 dev edge0",
            f"docker run -d --name web -p {DVIP}:80:80 -p {DVIP}:9000:9000/udp edge-server:1 docker-h2 0.0.0.0 80 9000",
        ])
        time.sleep(8)
        finding("H3 h2 docker ps, nft tables", sh(h2, "docker ps --format '{{.Names}} {{.Ports}}'; nft list tables | tr '\\n' ' '"))
        finding("H3 h2 forward hooks and policies", sh(h2, "nft list ruleset | grep -E 'hook forward' | tr -s ' ' | tr '\\n' ';'"))
        finding("H3 border route to the container's address", sh(border, f"ip route show vrf edge {DVIP}"))
        finding("H3 container, no reply rule: TCP", spread(f"http://{DVIP}/", 6))
        finding("H3 container, no reply rule: UDP", udp(DVIP, 9000, 6))
        finding("H3 h2: the reply's route (source is the container's address when it is routed)", sh(h2, f"ip route get {C4} from 172.17.0.2 iif docker0"))
        finding("H3 provider anti-spoofing drops", counters(router, "inet spoof"))
        mark = (
            "table inet edgemark {\n chain pre {\n  type filter hook prerouting priority mangle; policy accept;\n"
            "  iifname \"ei-b\" ct state new ct mark set 0x4401\n"
            "  iifname != \"ei-b\" ct mark 0x4401 meta mark set 0x4401\n }\n}\n"
        )
        finding("H3 h2: mark the connection on the edge tunnel, route its replies by the mark", nft_load(h2, "edgemark", mark) + " " + sh(h2, "ip rule add pref 949 fwmark 0x4401 lookup 4401; nft add rule inet nixos-fw rpfilter-allow iifname docker0 accept"))
        finding("H3 container, replies by connection mark: TCP", spread(f"http://{DVIP}/", 6))
        finding("H3 container, replies by connection mark: UDP (new source ports)", udp(DVIP, 9000, 6, base=45200))
        finding("H3 300 kB TCP from the container", sh(router, f"curl -s --max-time 10 --interface {C4} http://{DVIP}/bytes | wc -c"))
        finding("H3 provider anti-spoofing drops", counters(router, "inet spoof"))
        router.succeed("mkdir -p /tmp/www && echo egress-ok > /tmp/www/index.html && systemd-run --unit=httpsrv -p WorkingDirectory=/tmp/www $(command -v python3) -m http.server 8000")
        time.sleep(2)
        finding("H3 the container's own egress still leaves by h2's uplink", sh(h2, "docker exec web python3 -c \"import urllib.request; print(urllib.request.urlopen('http://192.168.1.3:8000/', timeout=3).read())\"; conntrack -L 2>/dev/null | grep 'dport=8000' | head -n 1"))
        finding("H3 h2 nft drops", sh(h2, "nft list ruleset | grep -E 'drop|reject' | grep -E 'packets [1-9]' | tr -s ' ' | head -n 6", 1200))

        # --- H9: forged inside sources at the border ------------------------
        router.succeed("nft delete table inet spoof")
        router.succeed("cat > /tmp/udpsend.py <<'EOF'\nimport socket\nimport sys\nfor p in range(46001, 46013):\n    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)\n    s.bind((sys.argv[1], p))\n    s.sendto(b'x', (sys.argv[2], 9000))\n    s.close()\nEOF")
        for m in HOSTS.values():
            m.execute("nft add table inet seen; nft 'add chain inet seen pre { type filter hook prerouting priority -400; }'; nft add rule inet seen pre iifname ei-b ip saddr 192.168.77.0/24 counter")

        def seen():
            return sum(int(m.succeed("nft list table inet seen | grep -oE 'packets [0-9]+' | cut -d' ' -f2 || echo 0").strip() or 0) for m in HOSTS.values())

        router.succeed("ip addr add 192.168.77.3/32 dev lo")
        router.succeed(f"python3 /tmp/udpsend.py 192.168.77.3 {VIP}")
        time.sleep(1)
        finding("H9 12 datagrams with a forged fabric source: reached the hosts", seen())
        guard = (
            "table inet edgeguard {\n chain pre {\n  type filter hook prerouting priority -310; policy accept;\n"
            "  iifname \"eth1\" ip daddr 172.16.1.96/27 ip saddr { 192.168.77.0/24, 10.0.0.0/8, 172.16.0.0/12 } counter drop\n }\n}\n"
        )
        finding("H9 border guard", nft_load(border, "edgeguard", guard))
        before = seen()
        router.succeed(f"python3 /tmp/udpsend.py 192.168.77.3 {VIP}")
        time.sleep(1)
        finding("H9 with the border guard: reached the hosts, guard counter", f"{seen() - before}; {counters(border, 'inet edgeguard')}")
        router.succeed("ip addr del 192.168.77.3/32 dev lo")
        finding("H9 control: the real client", spread(n=9))

        # --- H5: connection tracking on the border --------------------------
        def ctl(pat):
            return sh(border, f"conntrack -L 2>/dev/null | grep -c '{pat}'")

        finding("H5 border conntrack max", sh(border, "sysctl -n net.netfilter.nf_conntrack_max"))
        finding("H5 border entries for the entry address before", ctl(f"dst={VIP} "))
        spread(n=40)
        finding("H5 border entries for the entry address after 40 requests", ctl(f"dst={VIP} "))
        notrack = (
            "table inet edgenotrack {\n chain pre {\n  type filter hook prerouting priority raw; policy accept;\n"
            "  iifname \"eth1\" ip daddr 172.16.1.96/27 counter notrack\n"
            "  iifname { \"eo-h1\", \"eo-h2\", \"eo-h3\", \"edge\" } ip saddr 172.16.1.96/27 counter notrack\n }\n}\n"
        )
        finding("H5 border notrack", nft_load(border, "edgenotrack", notrack))
        border.execute("conntrack -F >/dev/null 2>&1")
        finding("H5 40 requests with notrack", spread(n=40))
        finding("H5 border entries for the entry address after 40 untracked requests", ctl(f"dst={VIP} "))
        finding("H5 UDP and the container with notrack", f"{udp(VIP, 9000, 6)} {spread(f'http://{DVIP}/', 4)}")
        finding("H5 notrack counters", counters(border, "inet edgenotrack"))

        # --- H8: resilient next-hop group against the plain group ----------
        flows = (
            "PATH=/run/current-system/sw/bin:$PATH\n"
            "for i in $(seq 1 $2); do\n"
            "  if [ \"$4\" = up ]; then\n"
            "    curl -s --max-time 30 --limit-rate 15k --interface 198.51.100.7 -X POST --data-binary @/tmp/up.bin -o /dev/null -w 'up:%{http_code}:%{size_upload}\\n' \"$1\" >> /tmp/flows-$3.out &\n"
            "  else\n"
            "    curl -s --max-time 30 --interface 198.51.100.7 -o /dev/null -w 'down:%{http_code}:%{size_download}\\n' \"$1/drip\" >> /tmp/flows-$3.out &\n"
            "  fi\n"
            "done\n"
            "wait\n"
        )
        router.succeed(f"cat > /tmp/flows.sh <<'EOF'\n{flows}EOF")

        router.succeed("head -c 150000 /dev/zero > /tmp/up.bin")

        def flows_on():
            return {n: m.succeed("ss -Htn state established '( sport = :80 )' | wc -l").strip() for n, m in HOSTS.items()}

        PK: dict[str, int] = {}

        def pk_delta():
            out = {}
            for n in HOSTS:
                now = int(border.succeed(f"cat /sys/class/net/eo-{n}/statistics/tx_packets").strip())
                out[n] = now - PK.get(n, now)
                PK[n] = now
            return out

        def flow_run(tag, action, count=15):
            # 15 flows where the server sends (drip, 9 s) and 15 where the client sends (upload, 10 s)
            router.execute(f"for m in dn up; do systemctl stop {tag}$m 2>/dev/null; systemctl reset-failed {tag}$m 2>/dev/null; done; rm -f /tmp/flows-{tag}.out")
            router.succeed(f"systemd-run --unit={tag}dn $(command -v bash) /tmp/flows.sh 'http://{VIP}' {count} {tag} down")
            router.succeed(f"systemd-run --unit={tag}up $(command -v bash) /tmp/flows.sh 'http://{VIP}' {count} {tag} up")
            time.sleep(3)
            before = flows_on()
            pk_delta()
            detail = action()
            time.sleep(2)
            after = flows_on()
            router.wait_until_succeeds(f"test $(wc -l < /tmp/flows-{tag}.out) -ge {2 * count}", timeout=120)
            res = router.succeed(f"sort /tmp/flows-{tag}.out | uniq -c | tr -s ' ' | tr '\\n' ';'").strip()
            return {"action": str(detail)[:60], "results": res, "open connections before": before, "2 s after": after, "packets to each host in those 2 s": pk_delta(), "buckets": border.succeed("ip nexthop bucket show id 900100 2>/dev/null | grep -oE 'nhid [0-9]+' | sort | uniq -c | tr -s ' ' | tr '\\n' ';' || true").strip()}

        for n in HOSTS:
            finding(f"H8 nexthop {n}", sh(border, f"ip nexthop add id 90001{IDX[n]} via {tun(IDX[n])[1]} dev eo-{n}"))
        RES = "type resilient buckets 128 idle_timer 60 unbalanced_timer 0"
        finding("H8 groups", sh(border, f"ip nexthop add id 900100 group 900011/900012/900013 {RES}; ip nexthop add id 900101 group 900011/900012/900013; ip nexthop show | tr '\\n' ';'", 900))
        h8code = border.execute(f"ip route add {VIP}/32 nhid 900100 table 4299 && ip rule add pref 890 iif eth1 to {VIP} lookup 4299")[0]
        RT = "table 4299" if h8code == 0 else "table 4300 metric 1"
        if h8code != 0:
            finding("H8 a table outside the VRF refused the group; route in the VRF table instead", sh(border, f"ip route add {VIP}/32 nhid 900100 {RT}"))
        finding("H8 route", sh(border, f"ip route get {VIP} from {C4} iif eth1"))
        finding("H8 resilient: spread", spread(n=60))
        finding("H8 resilient: 15 + 15 flows, nothing changes (control)", flow_run("h8c", lambda: "none"))
        finding("H8 resilient: 15 + 15 flows, h3 leaves the group (its service stays)", flow_run("h8a", lambda: sh(border, f"ip nexthop replace id 900100 group 900011/900012 {RES}")))
        finding("H8 resilient: 15 + 15 flows, h3 joins the group", flow_run("h8b", lambda: sh(border, f"ip nexthop replace id 900100 group 900011/900012/900013 {RES}")))
        time.sleep(2)
        finding("H8 resilient: buckets per nexthop after the join", sh(border, "ip nexthop bucket show id 900100 | grep -oE 'nhid [0-9]+' | sort | uniq -c | tr '\\n' ';'"))
        finding("H8 switch to the plain group", sh(border, f"ip route replace {VIP}/32 nhid 900101 {RT}"))
        finding("H8 plain: 15 + 15 flows, nothing changes (control)", flow_run("h8f", lambda: "none"))
        finding("H8 plain: 15 + 15 flows, h3 leaves the group (its service stays)", flow_run("h8d", lambda: sh(border, "ip nexthop replace id 900101 group 900011/900012")))
        finding("H8 plain: 15 + 15 flows, h3 joins the group", flow_run("h8e", lambda: sh(border, "ip nexthop replace id 900101 group 900011/900012/900013")))
        finding("H8 cleanup", sh(border, f"ip rule del pref 890; ip route del {VIP}/32 {RT}; ip nexthop del id 900100; ip nexthop del id 900101; for i in 900011 900012 900013; do ip nexthop del id $i; done; ip nexthop show | wc -l"))
        # FRR's own ECMP (what the design has today)
        finding("H8 FRR ECMP: 15 + 15 flows, nothing changes (control)", flow_run("h8g", lambda: "none"))
        finding("H8 FRR ECMP: 15 + 15 flows, h3 withdraws (graceful-shutdown, its service stays)", flow_run("h8h", lambda: vty(h3, "router bgp 420000203\n bgp graceful-shutdown\nexit")))
        finding("H8 border paths", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop; vtysh -c 'show bgp vrf edge ipv4 unicast {VIP}/32' | grep -E 'localpref|from' | tr -s ' ' | tr '\\n' ';'", 900))
        finding("H8 FRR ECMP: 15 + 15 flows, h3 comes back", flow_run("h8i", lambda: vty(h3, "router bgp 420000203\n no bgp graceful-shutdown\nexit")))
        time.sleep(5)

        # --- H6: path MTU discovery through the border's ECMP ---------------
        def limit(i):
            router.succeed(f"ip route replace 198.51.100.{i}/32 dev cl0 mtu 1300")

        def downloads(i, count=9):
            out = router.execute(f"for p in $(seq 47001 {47000 + count}); do ip netns exec cl curl -s --max-time 6 --interface 198.51.100.{i} --local-port $p -o /dev/null -w '%{{size_download}} ' http://{VIP}/bytes; done")[1].split()
            return {"complete": sum(1 for s in out if s == "300000"), "of": count, "sizes": sorted(set(out))[:6], "router icmp sent": router.succeed("nft list table inet icmpc | grep -oE 'packets [0-9]+' | tr '\\n' ' '").strip()}

        router.succeed("cat > /tmp/icmpc.nft <<'EOF'\ntable inet icmpc {\n chain out {\n  type filter hook output priority 0; policy accept;\n  icmp type destination-unreachable icmp code 4 counter\n }\n}\nEOF")
        router.succeed("nft -f /tmp/icmpc.nft")
        for m in HOSTS.values():
            m.execute("nft add rule inet seen pre iifname ei-b icmp type destination-unreachable icmp code 4 counter")
            m.execute("nft add rule inet nixos-fw rpfilter-allow iifname ei-b icmp type destination-unreachable accept")

        def icmp_seen():
            return {n: m.succeed("nft list table inet seen | grep icmp | grep -oE 'packets [0-9]+' | cut -d' ' -f2").strip() for n, m in HOSTS.items()}

        finding("H6 control, no small hop", downloads(71))
        finding("H6 who serves the 9 ports of client .72 (before the hop is small)", sh(router, f"for p in $(seq 47001 47009); do ip netns exec cl curl -s --max-time 3 --interface 198.51.100.72 --local-port $p http://{VIP}/ | cut -d' ' -f1; done | sort | uniq -c | tr '\\n' ';'"))
        time.sleep(3)
        limit(72)
        finding("H6 a 1300 hop, three hosts, L4 hash", downloads(72))
        finding("H6 'too big' errors seen per host", icmp_seen())
        dup = "table ip edgepmtu {\n chain pre {\n  type filter hook prerouting priority -150; policy accept;\n"
        for n in HOSTS:
            dup += f"  iifname \"eth1\" ip daddr 172.16.1.96/27 icmp type destination-unreachable icmp code 4 counter dup to {tun(IDX[n])[1]} device \"eo-{n}\"\n"
        finding("H6 border: copy 'too big' errors to every backend", nft_load(border, "edgepmtu", dup + " }\n}\n"))
        limit(73)
        finding("H6 a 1300 hop, three hosts, errors copied", downloads(73))
        finding("H6 'too big' errors seen per host", icmp_seen())
        finding("H6 copy counters", counters(border, "ip edgepmtu"))
        border.execute("nft delete table ip edgepmtu")
        border.succeed("sysctl -qw net.ipv4.fib_multipath_hash_policy=0")
        limit(74)
        finding("H6 a 1300 hop, three hosts, L3 hash (policy 0)", downloads(74))
        finding("H6 L3 hash: spread of one client address", spread(n=30))
        border.succeed("sysctl -qw net.ipv4.fib_multipath_hash_policy=1")
        clamp = (
            "table inet edgemss {\n chain fw {\n  type filter hook forward priority mangle; policy accept;\n"
            "  iifname \"eth1\" ip daddr 172.16.1.96/27 tcp flags syn tcp option maxseg size set 1240 counter\n }\n}\n"
        )
        finding("H6 border: clamp the client's MSS to 1240", nft_load(border, "edgemss", clamp))
        limit(75)
        finding("H6 a 1300 hop, three hosts, L4 hash, MSS clamped", downloads(75))
        finding("H6 clamp counter", counters(border, "inet edgemss"))
        border.execute("nft delete table inet edgemss")
        # the container: the error must be un-NATed by the host's conntrack
        limit(76)
        finding("H6 a 1300 hop, the container (one host)", sh(router, f"for p in 47101 47102 47103; do ip netns exec cl curl -s --max-time 6 --interface 198.51.100.76 --local-port $p -o /dev/null -w '%{{size_download}} ' http://{DVIP}/bytes; done"))

        # --- H7: a host dies hard -------------------------------------------
        h3.succeed("cat > /tmp/dead.nft <<'EOF'\ntable inet dead {\n chain pre {\n  type filter hook prerouting priority -500; policy accept;\n  iifname \"eth1\" counter drop\n }\n chain post {\n  type filter hook postrouting priority 500; policy accept;\n  oifname \"eth1\" counter drop\n }\n}\nEOF")

        def cut_off(seconds):
            # the driver's block() does not cut this NIC: drop everything on the uplink instead
            h3.succeed("nft -f /tmp/dead.nft")
            time.sleep(seconds)
            out = h3.succeed("nft list table inet dead | grep -oE 'packets [0-9]+' | tr '\\n' ' '; nft delete table inet dead").strip()
            return f"h3 cut off for {seconds} s (dropped: {out})"

        finding("H7 h3 cut off, timers 3 9", loop_run("h7a", lambda: cut_off(14), 700, 14))
        time.sleep(25)
        finding("H7 border paths after h3 is back", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop"))
        border.execute("for i in 'eo-*' edge; do nft add rule inet nixos-fw input-allow iifname \"$i\" udp dport { 3784, 4784 } accept; done")
        h3.execute("nft add rule inet nixos-fw input-allow iifname ei-b udp dport { 3784, 4784 } accept")
        finding("H7 BFD border", vty(border, f"router bgp 4200001001 vrf edge\n neighbor {tun(3)[1]} bfd\nexit"))
        finding("H7 BFD h3", vty(h3, f"router bgp 420000203\n neighbor {tun(3)[0]} bfd\nexit"))
        time.sleep(10)
        finding("H7 border BFD peers", sh(border, "vtysh -c 'show bfd peers brief' | tail -n 4; vtysh -c 'show bgp vrf edge neighbors 10.250.3.1' | grep -iE 'bfd|Detect|Status' | head -n 5", 1200))
        finding("H7 h3 cut off, BFD", loop_run("h7b", lambda: cut_off(14), 700, 14))
        time.sleep(25)
        finding("H7 border paths after h3 is back (BFD)", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop"))
        finding("H7 spread at the end", spread())

        # --- H10 (probe X): maximum-prefix on the border's edge sessions ----
        summary = "vtysh -c 'show bgp vrf edge summary' | grep -E '^10\\.250' | tr -s ' ' | cut -d' ' -f1,9,10 | tr '\\n' ';'"
        finding("H10 border: maximum-prefix 1 restart 1 for h3", vty(border, f"router bgp 4200001001 vrf edge\n address-family ipv4 unicast\n  neighbor {tun(3)[1]} maximum-prefix 1 restart 1\n exit-address-family\nexit"))
        time.sleep(5)
        finding("H10 sessions with the limit, honest h3 (neighbour, up/down, prefixes)", sh(border, summary))
        finding("H10 border paths before", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop"))

        def flood():
            out = sh(h3, "for i in 110 111 112; do ip addr add 172.16.1.$i/32 dev edge0; done; ip -br addr show edge0")
            time.sleep(8)
            return out + " || border: " + sh(border, summary) + " || flood routes installed: " + sh(border, "ip route show vrf edge | grep -c -E '172.16.1.11[0-2]'") + " || " + sh(border, "journalctl -u frr --since -15s -o cat | grep -i -m2 -E 'MAXPFX|maximum' | cut -c1-200")

        finding("H10 h3 announces 3 more entry addresses", loop_run("h10a", flood, 400, 8))
        finding("H10 border paths while h3 is torn down", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop"))
        finding("H10 h3 removes them", sh(h3, "for i in 110 111 112; do ip addr del 172.16.1.$i/32 dev edge0; done; echo done"))
        time.sleep(75)
        finding("H10 75 s later (restart 1): sessions", sh(border, summary))
        finding("H10 border paths after", sh(border, f"ip route show vrf edge {VIP} | grep -c nexthop"))
        finding("H10 spread after", spread())
        for m in [border, h1, h2, h3]:
            finding(f"H10 {m.name} bgpd aborts", sh(m, "journalctl -u frr --no-pager -o cat | grep -c -E 'assertion|SIGABRT' || true"))

        # --- H11 (probe X): a guard for container networks made by hand -----
        RANGES = "10.42.0.0/16 10.43.0.0/16 198.18.0.0/17 10.250.0.0/16 172.16.1.96/27 fd10::/16"
        guard = f"python3 /etc/cnet-guard.py {RANGES}"
        finding("H11 baseline (Docker's and Podman's own networks)", sh(h2, guard))
        finding("H11 docker: a network on a pod block by hand", sh(h2, "docker network create --subnet 10.42.7.0/24 hand"))
        finding("H11 the damage: the route to that pod block", sh(h2, "ip route get 10.42.7.9 | head -n 1"))
        finding("H11 guard with the Docker network", sh(h2, f"time -p {guard}"))
        finding("H11 docker events show the create (a trigger for the unit)", sh(h2, "timeout 5 docker events --filter type=network --since 60s --until 0s --format '{{.Action}} {{.Actor.Attributes.name}}' | tr '\\n' ';'"))
        finding("H11 docker network rm", sh(h2, f"docker network rm hand; {guard}"))
        finding("H11 podman: a network on the fabric pool by hand", sh(h2, "podman network create --subnet 198.18.5.0/24 handp"))
        finding("H11 guard with the Podman network (no container started)", sh(h2, guard))
        finding("H11 podman: a route exists only once a container runs", sh(h2, "ip route get 198.18.5.9 | head -n 1"))
        finding("H11 podman network rm", sh(h2, f"podman network rm handp; {guard}"))
        finding("H11 podman default network", sh(h2, "podman network inspect podman | grep -E 'subnet|name' | tr -s ' ' | tr '\\n' ' '"))

        for m in [border, h1, h2, h3]:
            finding(f"END {m.name} drop counters", sh(m, "nft list ruleset | grep -E 'drop|reject' | grep -E 'packets [1-9]' | tr -s ' ' | head -n 8", 1500))

    print("PROBE_EDGE_HOSTS_OK")
  '';
}
