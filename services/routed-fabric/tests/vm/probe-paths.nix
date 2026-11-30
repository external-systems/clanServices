# THROWAWAY probe (runs D and E, 2026-11-30, specs/probe-plan.md).
# Two sites, one spine each (T1): `home` (site home) and `hrobot`
# (site hel). h1 and h2 attach the home spine only, c1 the hel spine
# only; dual and dual2 attach both. Prints FINDING lines; asserts only
# the setup. part "d": probes 8 to 10. part "e": probes 11, 12, 13, 15.
# part "k" (round 2): FRR restart timeline and variants, start limit,
# IPv6 flap, 8-flow retransmits.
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
            spine.machines = lib.genAttrs spines (name: {settings.site = site.${name};});
            leaf.machines =
              lib.mapAttrs (name: s: {
                settings = {
                  site = site.${name};
                  spines = s;
                };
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
      ];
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

        with subtest("probe K5c: link-flap fixes: random link-local, a link watcher that reapplies IfState"):
            def v6up(machine):
                return seconds_until(machine, "vtysh -c 'show bgp ipv6 neighbors json' | jq -e '[.[] | select(.bgpState == \"Established\")] | length >= 1' >/dev/null", limit=60, interval=1)

            def addrs(machine, dev):
                return sh(machine, f"ip -6 -o addr show dev {dev} | awk '{{print $4, $6}}' | tr '\\n' ' '", 300)

            def flap(machine, dev):
                machine.succeed(f"ip link set {dev} down; sleep 1; ip link set {dev} up")
                time.sleep(2)
                return addrs(machine, dev)

            def restore(machine, name):
                if seconds_until(machine, all_up(name), limit=3) is None:
                    machine.execute("timeout 120 systemctl restart ifstate.service")
                return seconds_until(machine, all_up(name), limit=120, interval=2)

            d2 = links["h2"]["home"]["interface"]
            finding("K5c h2 addr_gen_mode and keep_addr_on_down today", sh(h2, f"sysctl net.ipv6.conf.{d2}.addr_gen_mode net.ipv6.conf.{d2}.keep_addr_on_down"))
            for mode, keep in [(2, 1), (3, 1)]:
                h2.execute(f"sysctl -w net.ipv6.conf.{d2}.stable_secret=::1234:5678:9abc:def0 >/dev/null 2>&1")
                h2.succeed(f"sysctl -w net.ipv6.conf.{d2}.addr_gen_mode={mode} net.ipv6.conf.{d2}.keep_addr_on_down={keep}")
                after = flap(h2, d2)
                finding(f"K5c [h2 addr_gen_mode={mode} keep_addr_on_down={keep}]", f"after flap: {after}; v6 Established after {v6up(h2)} s; peer home: {sh(home, 'vtysh -c \"show bgp ipv6 summary\" | grep -E \"Active|Idle|Connect\" | head -n 3', 300)}")
                finding(f"K5c [h2 mode {mode}] restored", restore(h2, "h2"))
            h2.execute(f"sysctl -w net.ipv6.conf.{d2}.addr_gen_mode=1 net.ipv6.conf.{d2}.keep_addr_on_down=0")
            finding("K5c h2 back to the defaults", restore(h2, "h2"))
            # a link watcher: on a fabric link coming up, reapply IfState (debounced)
            d1 = links["h1"]["home"]["interface"]
            h1.succeed("cat > /tmp/watch.sh <<'EOS'\nPATH=/run/current-system/sw/bin:$PATH\nip -o monitor link | while read -r line; do\n  case \"$line\" in\n    *rf*state\\ UP*|*rf*\\<*UP,*) now=$(date +%s); [ $((now - ''${last:-0})) -lt 10 ] && continue; sleep 1; systemctl restart ifstate.service; last=$(date +%s); echo \"reapplied: $line\" ;;\n  esac\ndone\nEOS")
            h1.succeed("systemd-run --unit=rfwatch -p StandardOutput=file:/tmp/rfwatch $(command -v bash) /tmp/watch.sh")
            time.sleep(2)
            after = flap(h1, d1)
            took = v6up(h1)
            finding("K5c [h1 link watcher reapplies IfState on link up]", f"right after flap: {after}; v6 Established after {took} s; all sessions {seconds_until(h1, all_up('h1'), limit=60)} s; watcher log: {sh(h1, 'head -c 400 /tmp/rfwatch', 500)}")
            after = flap(h1, d1)
            finding("K5c [h1 watcher, second flap]", f"{after}; v6 Established after {v6up(h1)} s")
            h1.execute("systemctl stop rfwatch")
            finding("K5c h1 restored", restore(h1, "h1"))

        with subtest("probe K8b: the systemd start limit of frr.service"):
            finding("K8b unit settings", sh(h1, "systemctl show frr -p StartLimitBurst -p StartLimitIntervalUSec -p Restart -p RestartUSec"))
            def quick(machine, n):
                fails = 0
                for _ in range(n):
                    if machine.execute("systemctl restart frr")[0] != 0:
                        fails += 1
                    time.sleep(3)
                state = machine.execute("systemctl is-active frr")[1].strip()
                return fails, state
            fails, state = quick(h1, 6)
            finding("K8b 6 restarts 3 s apart, today", f"failed {fails}; frr {state}")
            h1.execute("systemctl reset-failed frr; systemctl start frr")
            h1.succeed("mkdir -p /run/systemd/system/frr.service.d; printf '[Unit]\\nStartLimitIntervalSec=0\\n' > /run/systemd/system/frr.service.d/probe.conf; systemctl daemon-reload")
            fails, state = quick(h1, 12)
            finding("K8b 12 restarts 3 s apart, StartLimitIntervalSec=0", f"failed {fails}; frr {state}")
            finding("K8b h1 all sessions up after", seconds_until(h1, all_up("h1"), limit=180, interval=2))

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
                    for m in [h1, home]:
                        m.execute("systemctl stop kp 2>/dev/null; systemctl reset-failed kp 2>/dev/null; rm -f /tmp/kp")
                        m.succeed(f"cat > /tmp/kp.sh <<'EOS'\n{poll}\nEOS")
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
                        return out[:14]
                    finding(f"K8 [{label}] #{i + 1}", f"{r}; home up after {back} s")
                    finding(f"K8 [{label}] #{i + 1} h1 route changes", changes(h1))
                    finding(f"K8 [{label}] #{i + 1} home route changes", changes(home))
                    finding(f"K8 [{label}] #{i + 1} h1 journal", sh(h1, f"journalctl -u frr --since @{t0} --no-pager -o cat | grep -iE 'bfd|graceful|stale|notification|state change|Established|down|restart' | head -n 14", 1800))
                    lost.append(r["lost"] if r else None)
                finding(f"K8 [{label}] summary", f"lost packets (20 ms apart): {lost}")

            spine_restart("today", 2)

            def no_cbit_on_spine():
                lines = [f"no neighbor {n} bfd check-control-plane-failure" for n in neighbors(home)]
                return "home: " + vty(home, lines) + " | " + sh(home, "vtysh -c 'show bfd peers' | grep -iE 'control plane|cbit' | sort | uniq -c", 300)
            spine_restart("C-bit check off on the restarting spine only (helpers keep it)", 3, no_cbit_on_spine)

            def no_cbit_anywhere():
                out = []
                for m in [home, h1, h2]:
                    out.append(f"{m.name}: " + vty(m, [f"no neighbor {n} bfd check-control-plane-failure" for n in neighbors(m)]))
                return " / ".join(out)
            spine_restart("C-bit check off everywhere", 2, no_cbit_anywhere)

            def gr_notification():
                out = []
                for m in [home, h1, h2]:
                    out.append(f"{m.name}: " + vty(m, ["no bgp hard-administrative-reset", "bgp graceful-restart notification"] + [f"neighbor {n} bfd check-control-plane-failure" for n in neighbors(m)]))
                return " / ".join(out)
            spine_restart("C-bit check back on, N-bit on, no hard admin reset", 2, gr_notification)

            def no_bfd():
                out = []
                for m in [home, h1, h2]:
                    out.append(f"{m.name}: " + vty(m, [f"no neighbor {n} bfd" for n in neighbors(m)]))
                return " / ".join(out)
            spine_restart("BFD off on every session (diagnostic)", 3, no_bfd)
            finding("K8 versions", sh(home, "vtysh -c 'show version' | head -n 2; systemctl cat frr | grep -E 'ExecStart|ExecStop|KillMode|TimeoutStop' | head -n 6"))

    print("PROBE_PATHS_${lib.toUpper part}_OK")
  '';
}
