# THROWAWAY probe (runs D and E, 2026-11-30, specs/probe-plan.md).
# Two sites, one spine each (T1): `home` (site home) and `hrobot`
# (site hel). h1 and h2 attach the home spine only, c1 the hel spine
# only; dual and dual2 attach both. Prints FINDING lines; asserts only
# the setup. part "d": probes 8 to 10. part "e": probes 11, 12, 13, 15.
# part "k" (round 2): FRR restart timeline and variants, start limit,
# IPv6 flap, 8-flow retransmits. part "s" (round 3): graceful-shutdown,
# the drain unit at restart and reboot, a one-link watcher.
part: {
  lib,
  inputs,
  nodes,
  ...
}: let
  members = {
    home = "192.168.1.1";
    hrobot = "192.168.1.2";
    h1 = "192.168.1.11";
    h2 = "192.168.1.12";
    c1 = "192.168.1.21";
    dual = "192.168.1.31";
    dual2 = "192.168.1.32";
  };
  spines = ["home" "hrobot"];
  site = {
    home = "home";
    hrobot = "hel";
    h1 = "home";
    h2 = "home";
    c1 = "hel";
    dual = "home";
    dual2 = "home";
  };
  leafSpines = {
    h1 = ["home"];
    h2 = ["home"];
    c1 = ["hrobot"];
    dual = [];
    dual2 = [];
  };
  # part "f": a jumbo LAN at home, a 1450 underlay at the cloud site
  underlayMtus = {
    home = 9000;
    h1 = 9000;
    h2 = 9000;
    hrobot = 1450;
    c1 = 1450;
    dual = 1500;
    dual2 = 1500;
  };
  fleet = name: nodes.${name}.clan.networkFacts.fabric.fleet;
  stable = lib.mapAttrs (name: _: {inherit (fleet name) ipv4 ipv6;}) members;
  links = lib.mapAttrs (name: _:
    lib.mapAttrs (_remote: a: {
      inherit (a) interface;
      local4 = a.ipv4;
    })
    (fleet name).adjacencies)
  members;
in {
  name = "probe-paths-${part}";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = lib.mapAttrs (_: _: {}) members;
      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) members;
        };
        fleet = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings.endpointSources = [
              {
                service = "clan-core/internet";
                instance = "underlay";
              }
            ];
            spine.machines = lib.genAttrs spines (name: {
              settings =
                {site = site.${name};}
                // lib.optionalAttrs (part == "f") {underlayMtu = underlayMtus.${name};};
            });
            leaf.machines =
              lib.mapAttrs (name: s: {
                settings =
                  {
                    site = site.${name};
                    spines = s;
                  }
                  // lib.optionalAttrs (part == "f") {underlayMtu = underlayMtus.${name};};
              })
              leafSpines;
          };
        };
      };
    };
  };

  nodes =
    lib.mapAttrs
    (name: address: {pkgs, ...}: {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${address}/24"];
        })
      ];
      environment.systemPackages = [
        pkgs.tcpdump
        pkgs.netcat-openbsd
        pkgs.traceroute
        pkgs.iperf3
        pkgs.wireguard-tools
        pkgs.jq
        (pkgs.python3.withPackages (ps: [ps.pyyaml]))
      ];
      systemd.services.probe-underlay-mtu = lib.mkIf (part == "f") {
        wantedBy = ["multi-user.target"];
        before = ["ifstate.service"];
        serviceConfig.Type = "oneshot";
        script = "${pkgs.iproute2}/bin/ip link set eth1 mtu ${toString underlayMtus.${name}} || true";
      };
      virtualisation = {
        cores =
          if lib.elem name spines
          then 2
          else 1;
        memorySize = 1536;
      };
    })
    members;

  testScript = ''
    import json
    import time
    from collections import deque

    ${import ../../../../tests/suite-lib.nix}

    M = {"home": home, "hrobot": hrobot, "h1": h1, "h2": h2, "c1": c1, "dual": dual, "dual2": dual2}
    UNDER = ${builtins.toJSON members}
    stable = ${builtins.toJSON stable}
    links = ${builtins.toJSON links}
    PART = "${part}"
    sessions = {name: 2 * len(links[name]) for name in M}


    def finding(key, detail):
        print(f"FINDING {key}: {detail}")


    def sh(machine, cmd, limit=1500):
        code, out = machine.execute(f"( {cmd} ) 2>&1")
        return f"rc={code} {out.strip()[:limit]}"


    def tried(key, fn):
        try:
            return fn()
        except Exception as error:
            finding(key, f"probe error: {str(error)[:900]}")
            return None


    def lo(name):
        return stable[name]["ipv4"]


    def lo6(name):
        return stable[name]["ipv6"]


    def all_up(name):
        return f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep -x {sessions[name]} >/dev/null"


    def shortest():
        dist = {}
        for src in M:
            seen = {src: 0}
            queue = deque([src])
            while queue:
                node = queue.popleft()
                for nxt in links[node]:
                    if nxt not in seen:
                        seen[nxt] = seen[node] + 1
                        queue.append(nxt)
            dist[src] = seen
        return dist


    def updates(machine):
        data = json.loads(machine.succeed("vtysh -c 'show bgp neighbors json'"))
        return sum(v.get("messageStats", {}).get("updatesRecv", 0) for v in data.values())


    def cpu(machine):
        out = machine.succeed("for p in bgpd bfdd zebra watchfrr staticd mgmtd; do pid=$(pgrep -x $p | head -n1); [ -n \"$pid\" ] && echo $p $(awk '{print $14+$15}' /proc/$pid/stat); done; awk '/^cpu /{print \"busy\", $2+$3+$4+$7+$8, \"total\", $2+$3+$4+$5+$6+$7+$8}' /proc/stat")
        res = {}
        for line in out.splitlines():
            parts = line.split()
            if parts[0] == "busy":
                res["busy"], res["total"] = int(parts[1]), int(parts[3])
            else:
                res[parts[0]] = int(parts[1])
        return res


    def which_spine(src, dst, proto_filter, seconds=3, start=None):
        """Packets of src->dst seen on each spine's fabric links."""
        for s in ["home", "hrobot"]:
            M[s].execute("systemctl stop wsp 2>/dev/null; systemctl reset-failed wsp 2>/dev/null; rm -f /tmp/wsp")
            M[s].succeed(f"systemd-run --unit=wsp $(command -v tcpdump) -pni any -w /tmp/wsp 'src host {lo(src)} and dst host {lo(dst)} and {proto_filter}'")
        time.sleep(1)
        if start:
            start()
        time.sleep(seconds)
        counts = {}
        for s in ["home", "hrobot"]:
            M[s].execute("systemctl stop wsp")
            counts[s] = len(M[s].succeed("tcpdump -nr /tmp/wsp 2>/dev/null || true").strip().splitlines())
        return counts


    def loss_run(src, dst, seconds, action, interval=0.02):
        """Ping src->dst every `interval` s; run `action` 2 s in; the lost packets and the window."""
        count = int(seconds / interval)
        src.execute("rm -f /tmp/lr; systemctl reset-failed lr 2>/dev/null")
        src.succeed(f"systemd-run --unit=lr -p StandardOutput=file:/tmp/lr $(command -v ping) -n -i {interval} -c {count} -W 1 {dst}")
        time.sleep(2)
        detail = action()
        src.wait_until_succeeds("grep -E 'packets transmitted' /tmp/lr >/dev/null", timeout=int(seconds) + 60)
        out = src.succeed("grep -E 'packets transmitted' /tmp/lr")
        sent, got = int(out.split()[0]), int(out.split()[3])
        return {"sent": sent, "received": got, "lost": sent - got, "window_s": round((sent - got) * interval, 2), "action": detail}


    start_all()
    with subtest("the fabric converges"):
        for name, machine in M.items():
            machine.wait_for_unit("multi-user.target", timeout=300)
        for name, machine in M.items():
            machine.wait_until_succeeds(all_up(name), timeout=420)
        for src in M:
            for dst in M:
                if src != dst:
                    M[src].wait_until_succeeds(f"ping -c 1 -W 2 {lo(dst)}", timeout=120)
        finding("setup adjacencies", {name: sorted(links[name]) for name in M})
        finding("setup BFD peers on dual", sh(dual, "vtysh -c 'show bfd peers brief'"))
        finding("setup versions", sh(home, "uname -r; vtysh -c 'show version' | head -n 1; wg --version"))

    if PART == "e":
        with subtest("probe E11: the hop count matrix equals the graph's shortest path"):
            dist = shortest()
            matrix, bad = {}, []
            for src in M:
                for dst in M:
                    if src == dst:
                        continue
                    out = M[src].execute(f"traceroute -n -q 1 -w 1 -m 8 {lo(dst)} 2>/dev/null | tail -n +2")[1]
                    hops = [line.split()[1] if len(line.split()) > 1 else "?" for line in out.strip().splitlines()]
                    reached = len(hops) > 0 and hops[-1] == lo(dst)
                    matrix[f"{src}->{dst}"] = f"{len(hops)} (graph {dist[src][dst]}) {"" if reached else "NOT REACHED "}{hops}"
                    if len(hops) != dist[src][dst] or not reached:
                        bad.append(f"{src}->{dst}")
            for key, value in matrix.items():
                finding(f"E11 {key}", value)
            finding("E11 verdict", f"{len(matrix) - len(bad)} of {len(matrix)} pairs equal the shortest path; differ: {bad}")
            v6 = M["h1"].execute(f"traceroute -6 -n -q 1 -w 1 -m 8 {lo6('c1')} 2>/dev/null | tail -n +2")[1]
            finding("E11 IPv6 h1->c1", v6.strip().replace(chr(10), " | "))

        with subtest("probe E12: site locality: a same-site flow never shows on the far spine"):
            def flow(src, dst):
                return lambda: M[src].execute(f"ping -c 20 -i 0.05 {lo(dst)}; nc -z -w 2 {lo(dst)} 22")
            for src, dst, far in [("h1", "h2", "hrobot"), ("dual", "h1", "hrobot"), ("dual", "c1", "home"), ("dual", "dual2", None), ("h1", "c1", None)]:
                counts = which_spine(src, dst, "(icmp or tcp)", seconds=2, start=flow(src, dst))
                verdict = "" if far is None else (f" far spine {far}: {counts[far]} packets (must be 0)")
                finding(f"E12 {src}->{dst}", f"{counts}{verdict}")

        with subtest("probe E13: full-size packets on every path"):
            res, bad = {}, []
            for src in M:
                for dst in M:
                    if src == dst:
                        continue
                    dev = M[src].succeed(f"ip route get {lo(dst)} | grep -oE 'dev [^ ]+' | head -n1 | cut -d' ' -f2").strip()
                    mtu = int(M[src].succeed(f"cat /sys/class/net/{dev}/mtu").strip())
                    ok4 = M[src].execute(f"ping -c 2 -W 2 -M do -s {mtu - 28} {lo(dst)}")[0] == 0
                    ok6 = M[src].execute(f"ping -6 -c 2 -W 2 -M do -s {mtu - 48} {lo6(dst)}")[0] == 0
                    over = M[src].execute(f"ping -c 1 -W 2 -M do -s {mtu - 27} {lo(dst)}")[0] != 0
                    res[f"{src}->{dst}"] = f"dev {dev} mtu {mtu}: v4 {ok4} v6 {ok6} (mtu+1 refused locally: {over})"
                    if not (ok4 and ok6):
                        bad.append(f"{src}->{dst}")
            for key, value in res.items():
                finding(f"E13 {key}", value)
            finding("E13 verdict", f"{len(res) - len(bad)} of {len(res)} pairs carry a full-size packet both families; fail: {bad}")
            finding("E13 underlay and fabric MTUs on home", sh(home, "ip -o link | grep -E 'eth1|rf' | grep -oE '^[0-9]+: [^:]+|mtu [0-9]+' | paste - -"))

        with subtest("probe E15: the fabric against plain WireGuard (relative)"):
            for machine in [home, h1]:
                machine.succeed("nft insert rule inet nixos-fw input-allow tcp dport 5201 accept; nft insert rule inet nixos-fw input-allow udp dport 51999 accept")
            home.succeed("systemd-run --unit=iperf $(command -v iperf3) -s")
            home.wait_until_succeeds("ss -tln | grep ':5201 ' >/dev/null", timeout=30)

            def bench(target, label):
                out = h1.execute(f"iperf3 -c {target} -t 10 -J")[1]
                try:
                    data = json.loads(out)
                    gbit = round(data["end"]["sum_received"]["bits_per_second"] / 1e9, 3)
                    retr = data["end"]["sum_sent"].get("retransmits")
                except Exception:
                    gbit, retr = None, out[:300]
                rtt = h1.execute(f"ping -c 20 -i 0.05 -q {target} | tail -n 1")[1].strip()
                finding(f"E15 [{label}]", f"{gbit} Gbit/s, retransmits {retr}; rtt {rtt}")
                return gbit

            fab = bench(lo("home"), "fabric: h1 -> home loopback")
            fab_mtu = h1.succeed(f"cat /sys/class/net/{links['h1']['home']['interface']}/mtu").strip()
            for machine, mine, peer in [(h1, "10.99.0.1", "home"), (home, "10.99.0.2", "h1")]:
                machine.succeed(f"wg genkey > /tmp/k; wg pubkey < /tmp/k > /tmp/p; ip link add wgp type wireguard; wg set wgp listen-port 51999 private-key /tmp/k; ip addr add {mine}/30 dev wgp; ip link set wgp mtu {fab_mtu} up")
            hp, kp = home.succeed("cat /tmp/p").strip(), h1.succeed("cat /tmp/p").strip()
            h1.succeed(f"wg set wgp peer {hp} endpoint {UNDER['home']}:51999 allowed-ips 10.99.0.2/32")
            home.succeed(f"wg set wgp peer {kp} endpoint {UNDER['h1']}:51999 allowed-ips 10.99.0.1/32")
            finding("E15 plain link", sh(h1, "ping -c 2 -W 2 10.99.0.2; wg show wgp | head -n 8"))
            raw = bench("10.99.0.2", "plain WireGuard: h1 -> home, same MTU, no FRR")
            und = bench(UNDER["home"], "underlay, no encryption: h1 -> home")
            finding("E15 ratio", f"fabric/plain = {round(fab / raw, 3) if fab and raw else None}; plain/underlay = {round(raw / und, 3) if raw and und else None}")

    if PART in ("d", "d2"):
        if PART == "d":
            with subtest("probe D9: idle quiet: BGP updates and CPU in 10 idle minutes"):
                time.sleep(60)
                before = {name: (tried(f"D9 u {name}", lambda m=m: updates(m)), tried(f"D9 c {name}", lambda m=m: cpu(m))) for name, m in M.items()}
                time.sleep(600)
                for name, m in M.items():
                    u0, c0 = before[name]
                    u1, c1_ = tried(f"D9 u {name}", lambda m=m: updates(m)), tried(f"D9 c {name}", lambda m=m: cpu(m))
                    if None in (u0, c0, u1, c1_):
                        continue
                    ticks = {k: c1_[k] - c0[k] for k in c1_ if k in c0 and k not in ("busy", "total")}
                    busy = round(100 * (c1_["busy"] - c0["busy"]) / max(1, c1_["total"] - c0["total"]), 2)
                    finding(f"D9 {name}", f"BGP updates received in 600 s: {u1 - u0}; CPU ticks (1/100 s) per daemon: {ticks}; whole VM busy {busy} %")

        with subtest("probe D10: one flow keeps one path; a spine cut moves it within the BFD bound"):
            dual2.succeed("nft insert rule inet nixos-fw input-allow tcp dport 5201 accept")
            dual2.succeed("systemd-run --unit=iperf $(command -v iperf3) -s")
            dual2.wait_until_succeeds("ss -tln | grep ':5201 ' >/dev/null", timeout=30)
            finding("D10 routes on dual to dual2", sh(dual, f"ip route get {lo('dual2')}; ip route show {lo('dual2')}"))
            for n in range(3):
                start = lambda: dual.succeed(f"systemd-run --unit=fl{n} $(command -v iperf3) -c {lo('dual2')} -t 6 -b 50M -B {lo('dual')}")
                counts = which_spine("dual", "dual2", "tcp port 5201", seconds=5, start=start)
                dual.execute("sleep 2")
                finding(f"D10 one TCP flow #{n} dual->dual2, packets per spine", f"{counts} one path: {min(counts.values()) == 0}")
            out = dual.execute(f"iperf3 -c {lo('dual2')} -t 8 -P 8 -B {lo('dual')} -J | jq -c '[.end.sum_sent.retransmits]'")[1]
            finding("D10 8 flows at once: retransmits", out.strip()[:200])
            for cut in ["home", "hrobot"]:
                spine = M[cut]
                def action(spine=spine):
                    spine.succeed(f"nft add table inet cut; nft add chain inet cut i '{{ type filter hook input priority -300; }}'; nft add chain inet cut o '{{ type filter hook output priority -300; }}'; nft add rule inet cut i ip saddr {UNDER['dual']} meta l4proto udp counter drop; nft add rule inet cut o ip daddr {UNDER['dual']} meta l4proto udp counter drop")
                    return f"WireGuard of dual cut on {cut}"
                first = which_spine("dual", "dual2", "icmp", seconds=2, start=lambda: dual.execute(f"ping -c 20 -i 0.05 {lo('dual2')}"))
                result = loss_run(dual, lo("dual2"), 20, action)
                bound = "0.9 s (site)" if cut == "home" else "5 s (wan)"
                finding(f"D10 cut {cut}", f"ICMP path before {first}; {result}; BFD bound {bound}; route after: {sh(dual, 'ip route show ' + lo('dual2'), 300)}")
                spine.succeed("nft delete table inet cut")
                back = seconds_until(dual, all_up("dual"), limit=180, interval=2)
                finding(f"D10 cut {cut} restored", f"dual sessions all up after {back} s")

        with subtest("probe D8: a full FRR restart, hitless or not (20 on the spine, 5 on a leaf)"):
            def restart(machine):
                def act():
                    machine.succeed("systemctl restart frr")
                    return f"frr restarted on {machine.name}"
                return act
            spine_runs = []
            for n in range(20):
                r = tried(f"D8 spine {n}", lambda: loss_run(h1, lo("h2"), 25, restart(home)))
                back = seconds_until(home, all_up("home"), limit=180, interval=2)
                finding(f"D8 spine restart #{n + 1}", f"h1->h2 through home: {r}; home all sessions up after {back} s")
                spine_runs.append(r["lost"] if r else None)
            finding("D8 spine summary", f"lost packets (20 ms apart) per restart: {spine_runs}")
            leaf_runs = []
            for n in range(5):
                r = tried(f"D8 leaf {n}", lambda: loss_run(h2, lo("h1"), 25, restart(h1)))
                back = seconds_until(h1, all_up("h1"), limit=180, interval=2)
                finding(f"D8 leaf restart #{n + 1}", f"h2->h1 while h1's FRR restarts: {r}; h1 up after {back} s")
                leaf_runs.append(r["lost"] if r else None)
            finding("D8 leaf summary", f"lost packets per restart: {leaf_runs}")
            finding("D8 config", sh(home, "vtysh -c 'show running-config' | grep -iE 'graceful|retain|-K' ; systemctl cat frr | grep -E 'ExecStart|ExecStop' | head -n 4"))

    if PART == "k":
        def asn(machine):
            return machine.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()

        def neighbors(machine):
            return json.loads(machine.succeed("vtysh -c 'show bgp neighbors json'")).keys()

        def vty(machine, lines):
            args = " ".join(f"-c '{line}'" for line in ["configure terminal", f"router bgp {asn(machine)}"] + lines)
            return sh(machine, f"vtysh {args}", 600)

        with subtest("probe K8: a full FRR restart on the spine: who drops the route, and variants"):
            ip_h2 = lo("h2")
            poll = f"PATH=/run/current-system/sw/bin:$PATH\nfor i in $(seq 1 140); do echo \"$(date +%s.%N | cut -c1-14) $(ip -o route get {ip_h2} 2>&1 | head -c 70) | $(ip route show {ip_h2} | head -c 80)\"; sleep 0.2; done"
            for m in [home, h1, h2]:
                m.succeed("mkdir -p /run/systemd/system/frr.service.d; printf '[Unit]\\nStartLimitIntervalSec=0\\n' > /run/systemd/system/frr.service.d/probe.conf; systemctl daemon-reload; systemctl reset-failed frr; systemctl start frr")
            for m, n in [(home, "home"), (h1, "h1"), (h2, "h2")]:
                finding(f"K8 {n} sessions up before", seconds_until(m, all_up(n), limit=120, interval=2))
            finding("K8 GR state h1<-home", sh(h1, "vtysh -c 'show bgp neighbors graceful-restart' | head -n 40", 1500))

            def spine_restart(label, n, prepare=None):
                lost = []
                for i in range(n):
                    if prepare:
                        finding(f"K8 [{label}] prepare #{i + 1}", prepare())
                    for m, tgt in [(h1, ip_h2), (home, ip_h2), (h2, lo("h1"))]:
                        m.execute("systemctl stop kp 2>/dev/null; systemctl reset-failed kp 2>/dev/null; rm -f /tmp/kp")
                        m.succeed(f"cat > /tmp/kp.sh <<'EOS'\n{poll.replace(ip_h2, tgt)}\nEOS")
                        m.succeed("systemd-run --unit=kp -p StandardOutput=file:/tmp/kp $(command -v bash) /tmp/kp.sh")
                    t0 = h1.succeed("date +%s").strip()
                    r = tried(f"K8 {label}", lambda: loss_run(h1, ip_h2, 25, lambda: (home.succeed("systemctl restart frr"), "restarted")[1]))
                    back = seconds_until(home, all_up("home"), limit=180, interval=2)
                    def changes(machine):
                        lines = machine.succeed("cat /tmp/kp").splitlines()
                        out, last = [], None
                        for line in lines:
                            body = line.split(" ", 1)[1] if " " in line else line
                            if body != last:
                                out.append(line[:170])
                                last = body
                        return out[:14] if len(out) > 1 else ["no change: " + (out[0][:120] if out else "")]
                    finding(f"K8 [{label}] #{i + 1}", f"{r}; home up after {back} s")
                    finding(f"K8 [{label}] #{i + 1} h1 route changes", changes(h1))
                    finding(f"K8 [{label}] #{i + 1} home route changes", changes(home))
                    finding(f"K8 [{label}] #{i + 1} h2 route changes (toward h1)", changes(h2))
                    finding(f"K8 [{label}] #{i + 1} h2 journal", sh(h2, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'bfd|graceful|stale|notification|ADJCHANGE|restart' | head -n 8", 1200))
                    finding(f"K8 [{label}] #{i + 1} home journal", sh(home, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'h1|h2|stale|EOR|End-of-RIB|deferral|sweep' | head -n 8", 1200))
                    finding(f"K8 [{label}] #{i + 1} h1 journal", sh(h1, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'bfd|graceful|stale|notification|state change|Established|down|restart' | head -n 14", 1800))
                    lost.append(r["lost"] if r else None)
                finding(f"K8 [{label}] summary", f"lost packets (20 ms apart): {lost}")

            def fbit():
                return sh(h1, "vtysh -c 'show bgp neighbors graceful-restart' | grep -E 'IPv4 Unicast\\(|F bit|R bit' | head -n 4 | tr -s ' ' | tr '\\n' ';'", 300)

            spine_restart("today", 1)
            finding("K8 F bit and preserved state after a restart (h1's view of home)", fbit())

            def bfd_admin_down():
                out = sh(home, "vtysh -c 'configure terminal' -c 'bfd' -c 'profile site' -c 'shutdown' -c 'exit' -c 'profile wan' -c 'shutdown'; sleep 1; vtysh -c 'show bfd peers brief' | tail -n +3 | awk '{print $NF, $(NF-1)}' | sort | uniq -c | tr '\\n' ';'", 300)
                return f"home BFD profiles shut (peers see Admin Down), then restart: {out}; h1 BGP: {sh(h1, 'vtysh -c \"show bgp summary\" | grep -c fleet', 50)} sessions listed; F bit before: {fbit()}"
            spine_restart("BFD admin down on the spine, then restart (ExecStop pre-step candidate)", 8, bfd_admin_down)
            finding("K8 F bit after the admin-down restarts", fbit())
            finding("K8 versions", sh(home, "vtysh -c 'show version' | head -n 2; systemctl cat frr | grep -E 'ExecStart|ExecStop|KillMode|TimeoutStop' | head -n 6"))

    if PART in ("s", "s2", "s3", "e2"):
        def asn(machine):
            return machine.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()

        def gshut(machine, on=True):
            neg = "" if on else "no "
            return sh(machine, f"vtysh -c 'configure terminal' -c 'router bgp {asn(machine)}' -c '{neg}bgp graceful-shutdown'", 300)

        def entry(machine, dst):
            return sh(machine, f"vtysh -c 'show bgp ipv4 unicast {lo(dst)}/32' | grep -vE '^ *$' | head -n 24", 1600)

        def flow(src, dst):
            return lambda: M[src].execute(f"ping -c 20 -i 0.05 {lo(dst)} >/dev/null")

        def honour(machine):
            names = sorted(set(machine.succeed("vtysh -c 'show running-config' | awk '/^route-map .*_rin[46] permit/{print $2}'").split()))
            args = ["configure terminal", "bgp community-list standard GSHUT permit graceful-shutdown"]
            for n in names:
                args += [f"route-map {n} permit 5", "match community GSHUT", "set local-preference 0", "on-match next", "exit"]
            args += ["end", "clear bgp * soft in"]
            return sh(machine, "vtysh " + " ".join(f"-c '{a}'" for a in args), 400) + f" ({len(names)} route-maps)"

        def pings_start(pairs, seconds, interval=0.02):
            count = int(seconds / interval)
            for src, dst in pairs:
                tag = f"{src}-{dst}"
                M[src].execute(f"systemctl stop lp-{tag} 2>/dev/null; systemctl reset-failed lp-{tag} 2>/dev/null; rm -f /tmp/lp-{tag}")
                M[src].succeed(f"systemd-run --unit=lp-{tag} -p StandardOutput=file:/tmp/lp-{tag} $(command -v ping) -n -i {interval} -c {count} -W 1 {lo(dst)}")

        def pings_collect(pairs, seconds, interval=0.02):
            res = {}
            for src, dst in pairs:
                tag = f"{src}-{dst}"
                M[src].wait_until_succeeds(f"grep -E 'packets transmitted' /tmp/lp-{tag} >/dev/null", timeout=int(seconds) + 120)
                out = M[src].succeed(f"grep -E 'packets transmitted' /tmp/lp-{tag}")
                sent, got = int(out.split()[0]), int(out.split()[3])
                res[tag] = {"lost": sent - got, "window_s": round((sent - got) * interval, 2)}
            return res

        def all_converged(limit=420):
            return {n: seconds_until(m, all_up(n), limit=limit, interval=2) for n, m in M.items()}

        PAIRS = [("dual", "dual2"), ("h1", "h2")]
        DRAIN = (
            "PATH=/run/current-system/sw/bin:$PATH\n"
            "asn=$(vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}')\n"
            "vtysh -c 'configure terminal' -c \"router bgp $asn\" -c 'bgp graceful-shutdown'\n"
            "sleep 3\n"
            "vtysh -c 'configure terminal' -c 'bfd' -c 'profile site' -c 'shutdown' -c 'exit' -c 'profile wan' -c 'shutdown'\n"
            "sleep 1\n"
            "logger -t fabric-drain drained\n"
        )
        UNIT = (
            "[Unit]\nDescription=probe fabric drain\nAfter=frr.service\nPartOf=frr.service\n"
            "[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/run/current-system/sw/bin/true\n"
            "ExecStop=/run/current-system/sw/bin/bash /run/fabric-drain.sh\nTimeoutStopSec=30\n"
        )

        def install_drain(machine):
            machine.succeed(f"cat > /run/fabric-drain.sh <<'EOS'\n{DRAIN}EOS")
            machine.succeed(f"cat > /run/systemd/system/fabric-drain.service <<'EOS'\n{UNIT}EOS")
            machine.succeed("systemctl daemon-reload && systemctl start fabric-drain.service")
            return sh(machine, "systemctl is-active fabric-drain.service; systemctl show fabric-drain -p After -p PartOf", 300)

        for m in M.values():
            m.succeed("mkdir -p /run/systemd/system/frr.service.d; printf '[Unit]\\nStartLimitIntervalSec=0\\n' > /run/systemd/system/frr.service.d/probe.conf; systemctl daemon-reload")

    if PART == "s":
        with subtest("probe S-J: BGP graceful-shutdown on a spine"):
            finding("J0 dual->dual2 per spine (baseline)", which_spine("dual", "dual2", "icmp", seconds=2, start=flow("dual", "dual2")))
            finding("J0 dual's entry for dual2", entry(dual, "dual2"))
            finding("J0 dual's in-route-map toward home", sh(dual, "vtysh -c 'show running-config' | grep -A4 -E '^route-map .*_rin4 permit' | head -n 20"))
            finding("J1 home: graceful-shutdown (no honour rule anywhere)", gshut(home))
            time.sleep(6)
            finding("J1 dual->dual2 per spine", which_spine("dual", "dual2", "icmp", seconds=2, start=flow("dual", "dual2")))
            finding("J1 dual's entry for dual2", entry(dual, "dual2"))
            finding("J1 home's own view (what it sends)", sh(home, f"vtysh -c 'show bgp ipv4 unicast {lo('dual2')}/32' | head -n 16; vtysh -c 'show bgp ipv4 unicast neighbors {links['dual']['home']['local4']} advertised-routes' 2>&1 | head -n 5"))
            finding("J1 undo", gshut(home, False))
            time.sleep(6)
            for n, m in M.items():
                finding(f"J2 honour rule on {n}", honour(m))
            time.sleep(4)
            finding("J2 dual->dual2 per spine (honour rule, no shutdown)", which_spine("dual", "dual2", "icmp", seconds=2, start=flow("dual", "dual2")))
            hrobot_if = links["dual"]["hrobot"]["interface"]
            t0 = time.time()
            r = tried("J3", lambda: loss_run(dual, lo("dual2"), 12, lambda: gshut(home)))
            finding("J3 loss dual->dual2 while home starts graceful-shutdown", r)
            finding("J3 seconds until dual routes dual2 via hrobot (after the loss run)", seconds_until(dual, f"ip route get {lo('dual2')} | grep {hrobot_if}", limit=30))
            finding("J3 dual->dual2 per spine (home shut gracefully)", which_spine("dual", "dual2", "icmp", seconds=2, start=flow("dual", "dual2")))
            finding("J3 dual2->dual per spine (the return path)", which_spine("dual2", "dual", "icmp", seconds=2, start=flow("dual2", "dual")))
            finding("J3 dual's entry for dual2", entry(dual, "dual2"))
            finding("J3 h1->h2 still through home (single-spine leaves)", sh(h1, f"ping -c 5 -i 0.2 -W 1 {lo('h2')} | tail -n 2"))
            pings_start(PAIRS, 40)
            time.sleep(2)
            finding("J4 restart home's FRR after graceful-shutdown (the shutdown is not kept)", sh(home, "systemctl restart frr"))
            finding("J4 losses (dual->dual2 should be 0; h1->h2 single spine)", pings_collect(PAIRS, 40))
            finding("J4 converged", all_converged())
            finding("J4 dual->dual2 per spine after the restart (back on home?)", which_spine("dual", "dual2", "icmp", seconds=2, start=flow("dual", "dual2")))
            finding("J4 home graceful-shutdown after the restart", sh(home, "vtysh -c 'show running-config' | grep -c 'graceful-shutdown'"))

        with subtest("probe S-C: the fabric-drain unit on restart"):
            finding("C0 install drain unit on home", install_drain(home))
            lost = []
            for i in range(6):
                pings_start(PAIRS, 30)
                time.sleep(2)
                t0 = home.succeed("date +%s").strip()
                home.succeed("systemctl restart frr")
                res = pings_collect(PAIRS, 30)
                conv = all_converged()
                lost.append(res)
                finding(f"C1 restart #{i + 1} with the drain unit", f"{res}; converged {conv}")
                finding(f"C1 restart #{i + 1} drain log and unit", sh(home, f"journalctl --since @{t0} -t fabric-drain --no-pager -o cat | tail -n 2; systemctl is-active fabric-drain"))
                finding(f"C1 restart #{i + 1} dual journal", sh(dual, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'bfd|graceful|NSF|notification|ADJCHANGE' | head -n 6", 900))
            finding("C1 summary (restart with unit)", lost)

        with subtest("probe S-R: reboot of a spine with and without the drain unit, and a crash"):
            pings_start(PAIRS, 150)
            time.sleep(2)
            home.shutdown()
            time.sleep(3)
            home.start()
            home.wait_for_unit("multi-user.target", timeout=300)
            finding("R1 reboot WITH the drain unit: losses", pings_collect(PAIRS, 150))
            finding("R1 converged", all_converged())
            finding("R1 drain unit after the reboot (gone, FRR clean)", sh(home, "systemctl is-active fabric-drain; vtysh -c 'show running-config' | grep -c graceful-shutdown; vtysh -c 'show bfd peers brief' | tail -n +3 | awk '{print $NF}' | sort | uniq -c"))
            home.succeed("mkdir -p /run/systemd/system/frr.service.d; printf '[Unit]\\nStartLimitIntervalSec=0\\n' > /run/systemd/system/frr.service.d/probe.conf; systemctl daemon-reload")
            pings_start(PAIRS, 150)
            time.sleep(2)
            home.shutdown()
            time.sleep(3)
            home.start()
            home.wait_for_unit("multi-user.target", timeout=300)
            finding("R2 control: reboot WITHOUT the drain unit: losses", pings_collect(PAIRS, 150))
            finding("R2 converged", all_converged())
            pings_start(PAIRS, 150)
            time.sleep(2)
            home.crash()
            time.sleep(3)
            home.start()
            home.wait_for_unit("multi-user.target", timeout=300)
            finding("R3 control: crash of home: losses", pings_collect(PAIRS, 150))
            finding("R3 converged", all_converged())

        with subtest("probe S-W: reapply one fabric link's addresses when it comes up"):
            cfg = sh(dual, "systemctl cat ifstate.service | grep -E 'ExecStart|ExecReload' | head -n 4; ls -la /etc/ifstate 2>&1 | head", 800)
            finding("W0 ifstate unit and config", cfg)
            home_if = links["dual"]["home"]["interface"]
            hrobot_if = links["dual"]["hrobot"]["interface"]
            finding("W0 dual links", {"home": home_if, "hrobot": hrobot_if})
            finding("W0 addresses on the home link", sh(dual, f"ip -o addr show dev {home_if}"))
            finding("W0 the home link in the IfState config", sh(dual, f"grep -n -A30 'name: {home_if}' /etc/ifstate/config.yml | grep -E 'name|address|fe80|/' | head -n 12"))
            relink = (
                "import subprocess, sys, yaml\n"
                "iface = sys.argv[1]\n"
                "cfg = yaml.safe_load(open('/etc/ifstate/config.yml'))\n"
                "ifs = cfg.get('interfaces')\n"
                "entry = ifs.get(iface) if isinstance(ifs, dict) else next((i for i in ifs if isinstance(i, dict) and i.get('name') == iface), None)\n"
                "for i in [entry] if entry else []:\n"
                "    for a in i.get('addresses', []):\n"
                "        a = a if isinstance(a, str) else a.get('address', str())\n"
                "        fam = '-6' if ':' in a else '-4'\n"
                "        extra = ['nodad'] if ':' in a else []\n"
                "        r = subprocess.run(['ip', fam, 'addr', 'replace', a, 'dev', iface] + extra, capture_output=True, text=True)\n"
                "        print('replace', a, r.returncode, r.stderr.strip())\n"
            )
            dual.succeed(f"cat > /tmp/relink.py <<'EOS'\n{relink}EOS")
            watch = (
                "PATH=/run/current-system/sw/bin:$PATH\n"
                f"ip -o monitor link dev {home_if} | while read -r line; do\n"
                "  case \"$line\" in\n"
                "    *LOWER_UP*|*state\\ UP*) echo \"$(date +%s.%N | cut -c1-14) up: $line\"; python3 /tmp/relink.py " + home_if + " ;;\n"
                "  esac\n"
                "done\n"
            )
            dual.succeed(f"cat > /tmp/watch1.sh <<'EOS'\n{watch}EOS")
            dual.succeed("systemd-run --unit=watch1 -p StandardOutput=file:/tmp/watch1.log -p StandardError=file:/tmp/watch1.err $(command -v bash) /tmp/watch1.sh")
            time.sleep(2)

            def uptimes():
                data = json.loads(dual.succeed("vtysh -c 'show bgp neighbors json'"))
                return {k: (v.get("bgpState"), v.get("bgpTimerUpEstablishedEpoch") or v.get("bgpTimerUpMsec")) for k, v in data.items()}

            before = uptimes()
            for i in range(3):
                dual.succeed(f"ip link set {home_if} down; sleep 1; ip link set {home_if} up")
                back = seconds_until(dual, all_up("dual"), limit=90, interval=0.5)
                finding(f"W1 flap #{i + 1} of the home link: all sessions back after", back)
                finding(f"W1 flap #{i + 1} addresses", sh(dual, f"ip -o addr show dev {home_if} | awk '{{print $4}}' | tr '\\n' ' '"))
                time.sleep(12)
            after = uptimes()
            finding("W1 watcher log", sh(dual, "tail -n 12 /tmp/watch1.log; tail -n 5 /tmp/watch1.err"))
            hr = {k: (before.get(k), after.get(k)) for k in before if any(hrobot_if in str(x) for x in [k])}
            finding("W1 neighbor state and up-epoch before and after (the hrobot sessions must not reset)", {k: (before.get(k), after.get(k)) for k in before})
            finding("W1 hrobot-link sessions", hr)
            dual.execute("systemctl stop watch1")


    if PART in ("s2", "s3"):
        with subtest("probe S2-D: why a single-spine leaf loses 12 s when the drain unit runs"):
            ip_h2, ip_h1 = lo("h2"), lo("h1")
            poll = "PATH=/run/current-system/sw/bin:$PATH\nfor i in $(seq 1 150); do echo \"$(date +%s.%N | cut -c1-14) $(ip -o route get TARGET 2>&1 | head -c 70) | $(ip route show TARGET | head -c 90)\"; sleep 0.2; done"
            install_drain(home)
            home.succeed("systemctl stop fabric-drain")

            def polls_start():
                for m, tgt in [(h1, ip_h2), (home, ip_h2), (h2, ip_h1)]:
                    m.execute("systemctl stop kp 2>/dev/null; systemctl reset-failed kp 2>/dev/null; rm -f /tmp/kp")
                    m.succeed(f"cat > /tmp/kp.sh <<'EOS'\n{poll.replace('TARGET', tgt)}\nEOS")
                    m.succeed("systemd-run --unit=kp -p StandardOutput=file:/tmp/kp $(command -v bash) /tmp/kp.sh")

            def changes(machine):
                lines = machine.succeed("cat /tmp/kp").splitlines()
                out, last = [], None
                for line in lines:
                    body = line.split(" ", 1)[1] if " " in line else line
                    if body != last:
                        out.append(line[:180])
                        last = body
                return out[:12] if len(out) > 1 else ["no change: " + (out[0][:140] if out else "")]

            def bfd_down():
                return sh(home, "vtysh -c 'configure terminal' -c 'bfd' -c 'profile site' -c 'shutdown' -c 'exit' -c 'profile wan' -c 'shutdown'", 200)

            def variant(label, n, before_restart, use_unit=False):
                lost = []
                for i in range(n):
                    if use_unit:
                        home.succeed("systemctl start fabric-drain")
                    polls_start()
                    pings_start([("h1", "h2")], 30)
                    time.sleep(2)
                    t0 = home.succeed("date +%s").strip()
                    if before_restart:
                        finding(f"D [{label}] #{i + 1} pre-step", before_restart())
                    home.succeed("systemctl restart frr")
                    res = pings_collect([("h1", "h2")], 30)
                    conv = all_converged()
                    if use_unit:
                        home.succeed("systemctl stop fabric-drain 2>/dev/null || true")
                    lost.append(res["h1-h2"]["lost"])
                    finding(f"D [{label}] #{i + 1} h1->h2", f"{res}; converged home {conv['home']}")
                    finding(f"D [{label}] #{i + 1} h1 route", changes(h1))
                    finding(f"D [{label}] #{i + 1} home route", changes(home))
                    finding(f"D [{label}] #{i + 1} h2 route", changes(h2))
                    for m in [h1, h2]:
                        finding(f"D [{label}] #{i + 1} {m.name} journal", sh(m, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'bfd|graceful|NSF|stale|ADJCHANGE|notification|EOR|deferral' | head -n 10", 1600))
                    finding(f"D [{label}] #{i + 1} home journal", sh(home, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'graceful|shutdown|EOR|End-of-RIB|deferral|stale|sweep|zebra.*(remove|delete)' | head -n 10", 1600))
                    if use_unit:
                        home.succeed("systemctl stop fabric-drain 2>/dev/null; true")
                finding(f"D [{label}] summary h1->h2 lost", lost)

            variant("BFD admin down only (round 2)", 4 if PART == "s2" else 0, bfd_down)
            variant("graceful-shutdown only, 3 s", 2 if PART == "s2" else 0, lambda: (gshut(home), time.sleep(3), "gshut")[2])
            variant("BFD admin down, then graceful-shutdown", 3 if PART == "s2" else 0, lambda: (bfd_down(), gshut(home), time.sleep(3), "both, reversed")[3])
            variant("the drain unit (graceful-shutdown, 3 s, BFD admin down)", 4 if PART == "s2" else 0, None, use_unit=True)
            finding("D GR settings", sh(home, "vtysh -c 'show running-config' | grep -iE 'graceful|restart|bfd|profile' | head -n 20"))
            finding("D h1's GR view of home", sh(h1, "vtysh -c 'show bgp neighbors graceful-restart' | head -n 30", 1500))

        with subtest("probe S2-W: reapply one fabric link's addresses when it comes up (config from the unit)"):
            cfgpath = dual.succeed("systemctl show -p ExecStart ifstate.service | grep -oE -- '--config [^ ;]+' | head -n1 | cut -d' ' -f2").strip()
            home_if = links["dual"]["home"]["interface"]
            finding("W0 config path", cfgpath)
            dump = (
                "import json, sys, yaml\n"
                "class L(yaml.SafeLoader):\n    pass\n"
                "L.add_multi_constructor(chr(33), lambda loader, suffix, node: loader.construct_scalar(node) if isinstance(node, yaml.ScalarNode) else None)\n"
                "cfg = yaml.load(open(sys.argv[1]), Loader=L)\n"
                "print('top keys', list(cfg))\n"
                "ifs = cfg.get('interfaces')\n"
                "print('interfaces type', type(ifs).__name__, (list(ifs)[:6] if isinstance(ifs, dict) else [type(x).__name__ for x in ifs[:3]]))\n"
                "entry = ifs.get(sys.argv[2]) if isinstance(ifs, dict) else next((i for i in ifs if isinstance(i, dict) and i.get('name') == sys.argv[2]), None)\n"
                "print(json.dumps(entry, default=str)[:1800])\n"
            )
            dual.succeed(f"cat > /tmp/dump.py <<'EOS'\n{dump}EOS")
            finding("W0 the link in the config", sh(dual, f"python3 /tmp/dump.py {cfgpath} {home_if}", 2000))
            relink = (
                "import subprocess, sys, yaml\n"
                "class L(yaml.SafeLoader):\n    pass\n"
                "L.add_multi_constructor(chr(33), lambda loader, suffix, node: loader.construct_scalar(node) if isinstance(node, yaml.ScalarNode) else None)\n"
                "cfg = yaml.load(open(sys.argv[1]), Loader=L)\n"
                "iface = sys.argv[2]\n"
                "ifs = cfg.get('interfaces')\n"
                "entry = ifs.get(iface) if isinstance(ifs, dict) else next((i for i in ifs if isinstance(i, dict) and i.get('name') == iface), None)\n"
                "for i in [entry] if entry else []:\n"
                "    for a in i.get('addresses', []):\n"
                "        a = a if isinstance(a, str) else a.get('address', str())\n"
                "        fam = '-6' if ':' in a else '-4'\n"
                "        extra = ['nodad'] if ':' in a else []\n"
                "        r = subprocess.run(['ip', fam, 'addr', 'replace', a, 'dev', iface] + extra, capture_output=True, text=True)\n"
                "        print('replace', a, r.returncode, r.stderr.strip())\n"
            )
            dual.succeed(f"cat > /tmp/relink.py <<'EOS'\n{relink}EOS")
            watch = (
                "PATH=/run/current-system/sw/bin:$PATH\n"
                f"ip -o monitor link dev {home_if} | while read -r line; do\n"
                "  case \"$line\" in\n"
                "    *LOWER_UP*) echo \"$(date +%s.%N | cut -c1-14) up\"; python3 /tmp/relink.py " + cfgpath + " " + home_if + " ;;\n"
                "  esac\n"
                "done\n"
            )
            dual.succeed(f"cat > /tmp/watch1.sh <<'EOS'\n{watch}EOS")
            dual.succeed("systemd-run --unit=watch1 -p StandardOutput=file:/tmp/watch1.log -p StandardError=file:/tmp/watch1.err $(command -v bash) /tmp/watch1.sh")
            time.sleep(2)

            def uptimes():
                data = json.loads(dual.succeed("vtysh -c 'show bgp neighbors json'"))
                return {k: (v.get("bgpState"), v.get("bgpTimerUpEstablishedEpoch")) for k, v in data.items()}

            before = uptimes()
            finding("W1 addresses before", sh(dual, f"ip -o addr show dev {home_if} | awk '{{print $4}}' | tr '\\n' ' '"))
            for i in range(3):
                dual.succeed(f"ip link set {home_if} down; sleep 1; ip link set {home_if} up")
                back = seconds_until(dual, all_up("dual"), limit=60, interval=0.5)
                finding(f"W1 flap #{i + 1}: all sessions back after", back)
                finding(f"W1 flap #{i + 1} addresses", sh(dual, f"ip -o addr show dev {home_if} | awk '{{print $4}}' | tr '\\n' ' '"))
                time.sleep(12)
            finding("W1 watcher log", sh(dual, "tail -n 12 /tmp/watch1.log; tail -n 5 /tmp/watch1.err"))
            finding("W1 sessions: state and up-epoch before -> after (other link's must not change)", {k: (before.get(k), uptimes().get(k)) for k in before})
            dual.execute("systemctl stop watch1")


    if PART == "f":
        with subtest("probe F: the fabric MTU on mixed underlays (jumbo LAN at home, 1450 at the cloud site)"):
            UMTU = {"home": 9000, "h1": 9000, "h2": 9000, "hrobot": 1450, "c1": 1450, "dual": 1500, "dual2": 1500}
            finding("F0 underlay MTU set at boot (eth1)", {n: M[n].succeed("cat /sys/class/net/eth1/mtu").strip() for n in M})
            finding("F0 underlay jumbo path home<->h1 (8972 bytes, DF)", sh(home, f"ping -c 2 -W 2 -M do -s 8972 {UNDER['h1']} | tail -n 2"))
            finding("F0 underlay 1450 path hrobot<->c1 (1422 bytes, DF)", sh(hrobot, f"ping -c 2 -W 2 -M do -s 1422 {UNDER['c1']} | tail -n 2"))

            def ping_ok(src, dst_ip, size):
                return M[src].execute(f"ping -c 2 -i 0.3 -W 1 -M do -s {size} {dst_ip}")[0] == 0

            def largest(src, dst_ip, lo_=1000, hi=9200):
                if not ping_ok(src, dst_ip, lo_ - 28):
                    return f"not even {lo_}"
                lo_, hi = lo_ - 28, hi - 28
                while lo_ < hi:
                    mid = (lo_ + hi + 1) // 2
                    if ping_ok(src, dst_ip, mid):
                        lo_ = mid
                    else:
                        hi = mid - 1
                return lo_ + 28

            def link_mtus():
                out = {}
                for n in M:
                    for remote, a in links[n].items():
                        out[f"{n}->{remote}"] = int(M[n].succeed(f"cat /sys/class/net/{a['interface']}/mtu").strip())
                return out

            def sweep(tag):
                mt = link_mtus()
                finding(f"F1 [{tag}] fabric link MTUs", mt)
                for src, dst in [("h1", "home"), ("h1", "h2"), ("hrobot", "c1"), ("home", "hrobot"), ("h1", "c1"), ("dual", "dual2"), ("dual", "c1")]:
                    finding(f"F1 [{tag}] largest DF packet {src} -> {dst} (loopbacks)", largest(src, lo(dst)))
                finding(f"F1 [{tag}] h1 -> c1 at 8000 DF (expect 'Frag needed' / message too long, not silence)", sh(h1, f"ping -c 2 -W 2 -M do -s 8000 {lo('c1')} 2>&1 | tail -n 3"))
                finding(f"F1 [{tag}] h1 -> c1 TCP 4 MB (PMTU discovery)", sh(c1, "timeout 30 nc -l 5201 > /tmp/rx & sleep 1; echo") + " " + sh(h1, f"head -c 4194304 /dev/zero | timeout 25 nc -N {lo('c1')} 5201; echo sent") + " " + sh(c1, "sleep 2; wc -c < /tmp/rx"))
                finding(f"F1 [{tag}] underlay packets above the underlay MTU on hrobot's eth1 (counters)", sh(hrobot, "ip -s link show eth1 | grep -A1 -E 'RX|TX' | tail -n 4"))

            sweep("today: link = smaller underlay - 96")
            for n in M:
                for remote, a in links[n].items():
                    want = min(UMTU[n], UMTU[remote]) - 80
                    M[n].succeed(f"ip link set {a['interface']} mtu {want}")
            sweep("T22: link = smaller underlay - 80")


    if PART == "e2":
        with subtest("probe E2: the fabric against plain WireGuard, 5 alternating repeats, at 1404 and 1420"):
            for machine in [home, h1]:
                machine.succeed("nft insert rule inet nixos-fw input-allow tcp dport 5201 accept; nft insert rule inet nixos-fw input-allow udp dport 51999 accept")
            home.succeed("systemd-run --unit=iperf $(command -v iperf3) -s")
            home.wait_until_succeeds("ss -tln | grep ':5201 ' >/dev/null", timeout=30)
            h1_if, home_if = links["h1"]["home"]["interface"], links["home"]["h1"]["interface"]
            for machine, mine in [(h1, "10.99.0.1"), (home, "10.99.0.2")]:
                machine.succeed(f"wg genkey > /tmp/k; wg pubkey < /tmp/k > /tmp/p; ip link add wgp type wireguard; wg set wgp listen-port 51999 private-key /tmp/k; ip addr add {mine}/30 dev wgp; ip link set wgp up")
            hp, kp = home.succeed("cat /tmp/p").strip(), h1.succeed("cat /tmp/p").strip()
            h1.succeed(f"wg set wgp peer {hp} endpoint {UNDER['home']}:51999 allowed-ips 10.99.0.2/32")
            home.succeed(f"wg set wgp peer {kp} endpoint {UNDER['h1']}:51999 allowed-ips 10.99.0.1/32")

            def gbit(target):
                out = h1.execute(f"iperf3 -c {target} -t 8 -J")[1]
                try:
                    return round(json.loads(out)["end"]["sum_received"]["bits_per_second"] / 1e9, 3)
                except Exception:
                    return None

            for mtu in [1404, 1420]:
                for m, ifname in [(h1, h1_if), (home, home_if)]:
                    m.succeed(f"ip link set {ifname} mtu {mtu}; ip link set wgp mtu {mtu}")
                fab, raw = [], []
                for i in range(5):
                    fab.append(gbit(lo("home")))
                    raw.append(gbit("10.99.0.2"))
                ok = [(f, r) for f, r in zip(fab, raw) if f and r]
                ratio = round(sum(f for f, _ in ok) / sum(r for _, r in ok), 3) if ok else None
                finding(f"E2 [link MTU {mtu}] fabric Gbit/s", fab)
                finding(f"E2 [link MTU {mtu}] plain WireGuard Gbit/s", raw)
                finding(f"E2 [link MTU {mtu}] fabric / plain (sum of 5)", ratio)
            und = [gbit(UNDER["home"]) for _ in range(3)]
            finding("E2 underlay, no encryption", und)
            finding("E2 nftables rule count on h1 and home (the per-packet cost candidates)", sh(h1, "nft list ruleset | grep -c counter") + " | " + sh(home, "nft list ruleset | grep -c counter"))

        with subtest("probe D2: 12 restarts of a spine with the drain unit (single-spine and two-spine leaves)"):
            install_drain(home)
            lost = []
            for i in range(12):
                pings_start(PAIRS, 30)
                time.sleep(2)
                home.succeed("systemctl restart frr")
                res = pings_collect(PAIRS, 30)
                all_converged()
                lost.append((res["h1-h2"]["lost"], res["dual-dual2"]["lost"]))
            finding("D2 lost (h1->h2 single spine, dual->dual2 two spines) per restart, 20 ms pings", lost)


    print("PROBE_PATHS_${lib.toUpper part}_OK")
  '';
}
