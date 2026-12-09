# The shared guards on one machine, with no service around them
# (lib/guards; DP-H1, DP-H3, DP-S1, DP-S5). Every peer runs a listener
# on 8080, so a refused connection is the guard's doing.
#
#   inside  ── vlan 1 ──┐
#   outside ── vlan 2 ──┤ gate (forwards; the guards)
#   other   ── vlan 3 ──┘
#
# gate forwards inside -> outside and nothing else. Its eth2 carries
# outside senders, so the source filter sits there: no sender on it may
# claim an inside address. The verifier closes gate while a guard is
# missing and puts the guard back.
{lib, ...}: let
  denied4 = "10.77.0.0/24";
  denied6 = "fd77::/64";
  peer = {
    gateway4,
    gateway6,
    vlan,
  }: {pkgs, ...}: {
    virtualisation = {
      cores = 1;
      memorySize = 768;
      vlans = [vlan];
    };
    networking.firewall.enable = false;
    environment.systemPackages = [pkgs.python3 pkgs.netcat-openbsd pkgs.iproute2];
    systemd.services = {
      # everything beyond the own link goes through gate
      routes = {
        wantedBy = ["multi-user.target"];
        after = ["network.target"];
        path = [pkgs.iproute2];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ip route replace 192.168.0.0/16 via ${gateway4}
          ip -6 route replace 2001:db8::/32 via ${gateway6}
        '';
      };
      # a listener for the forwarded flows
      web = {
        wantedBy = ["multi-user.target"];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8080 --bind ::";
      };
    };
  };
in {
  name = "guards";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory.machines = lib.genAttrs ["gate" "inside" "outside" "other"] (_: {});
  };

  nodes = {
    gate = {pkgs, ...}: {
      imports = [../../.];
      virtualisation = {
        cores = 2;
        memorySize = 1536;
        vlans = [1 2 3];
      };
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      services.openssh.enable = true;
      environment.systemPackages = [pkgs.python3 pkgs.netcat-openbsd pkgs.bpftools];
      networking = {
        nftables.enable = true;
        firewall = {
          enable = true;
          # the filter, not reverse-path filtering, must be what drops a
          # forged source: the control needs a foreign source to arrive
          checkReversePath = false;
          allowedUDPPorts = [5555];
          # 9000 is closed by the firewall: it opens when the guard goes
        };
      };
      clanServices.guards = {
        enable = true;
        forward = {
          groups = {
            inside = ["eth1"];
            outside = ["eth2"];
            other = ["eth3"];
          };
          allow = [
            {
              from = "inside";
              to = "outside";
            }
          ];
        };
        sourceFilter = {
          links = ["eth2" "eth3"];
          deny = [denied4 denied6];
          # a part of the inside range is at home on eth3
          allow.eth3 = ["10.77.0.0/25" "fd77::/65"];
        };
      };
      systemd.services = {
        # every datagram's source, one per line
        sink = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${pkgs.writeText "sink.py" ''
            import socket
            s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            s.bind(("::", 5555))
            while True:
                data, source = s.recvfrom(64)
                with open("/run/sink.log", "a") as log:
                    log.write(f"{source[0]} {data.decode()}\n")
          ''}";
        };
        # a port the firewall does not open
        closed = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 9000 --bind ::";
        };
      };
    };

    inside = peer {
      gateway4 = "192.168.1.1";
      gateway6 = "2001:db8:1::1";
      vlan = 1;
    };
    outside = peer {
      gateway4 = "192.168.2.1";
      gateway6 = "2001:db8:2::1";
      vlan = 2;
    };
    other = peer {
      gateway4 = "192.168.3.1";
      gateway6 = "2001:db8:3::1";
      vlan = 3;
    };
  };

  testScript = ''
    import json
    import time

    start_all()
    for machine in [gate, inside, outside, other]:
        machine.wait_for_unit("multi-user.target")
    gate.wait_for_unit("clan-guard-verifier.service")
    gate.wait_for_unit("clan-source-filter.service")
    for machine in [inside, outside, other]:
        machine.wait_for_unit("routes.service")
        machine.wait_for_unit("web.service")
        machine.wait_for_open_port(8080)


    def address(machine, family, link="eth1"):
        flag = "-4" if family == 4 else "-6"
        found = json.loads(machine.succeed(f"ip -j {flag} addr show dev {link} scope global"))[0]["addr_info"]
        # iproute2 prints an empty object for each address the scope filter left out
        return [a["local"] for a in found if "local" in a and not a["local"].startswith("fe80")][0]


    def connects(machine, target, port=8080):
        family = "-6" if ":" in target else "-4"
        return machine.execute(f"nc {family} -z -w 3 {target} {port}")[0] == 0


    def send(machine, source, target, tag):
        """One UDP datagram from `source` (an address the sender puts on
        its loopback: a forged source needs no raw socket)."""
        mask = "128" if ":" in source else "32"
        machine.succeed(f"ip addr replace {source}/{mask} dev lo nodad 2>/dev/null || ip addr replace {source}/{mask} dev lo")
        family = "AF_INET6" if ":" in source else "AF_INET"
        machine.succeed(
            "python3 -c 'import socket,sys; s = socket.socket(socket." + family + ", socket.SOCK_DGRAM); "
            f"s.bind((\"{source}\", 0)); [s.sendto(b\"{tag}\", (\"{target}\", 5555)) for _ in range(5)]'"
        )


    def arrived(tag):
        time.sleep(1)
        return int(gate.succeed(f"grep -c ' {tag}$' /run/sink.log || true").strip() or 0)


    def hits(kind=None):
        """The filter's drop counters: the deny entries (kind None), or
        the per-link counters of one kind ("own", "admit")."""
        out = gate.succeed("clan-source-filter hits")
        lines = [line.split() for line in out.splitlines() if line.strip()]
        if kind is None:
            return sum(int(words[1]) for words in lines if len(words) == 2 or words[2] == "guarded")
        return sum(int(words[1]) for words in lines if len(words) == 3 and words[2] == kind)


    def send_on_link(machine, source, target, tag, mac):
        """UDP datagrams from `source` (on the sender's loopback for the
        send only) to `target`, put on the sender's eth1 for `mac`: a
        source that is the receiver's own address leaves no route of the
        sender's own to it."""
        v6 = ":" in source
        family, mask, ip = ("AF_INET6", "128", "ip -6") if v6 else ("AF_INET", "32", "ip -4")
        machine.succeed(
            f"ip addr replace {source}/{mask} dev lo nodad 2>/dev/null || ip addr replace {source}/{mask} dev lo; "
            f"{ip} route replace {target}/{mask} dev eth1; {ip} neigh replace {target} lladdr {mac} dev eth1 nud permanent"
        )
        try:
            machine.succeed(
                "python3 -c 'import socket,sys; s = socket.socket(socket." + family + ", socket.SOCK_DGRAM); "
                f"s.bind((\"{source}\", 0)); [s.sendto(b\"{tag}\", (\"{target}\", 5555)) for _ in range(5)]'"
            )
        finally:
            machine.succeed(f"ip addr del {source}/{mask} dev lo; {ip} route del {target}/{mask} dev eth1; {ip} neigh del {target} dev eth1 || true")


    with state_dump_on_failure([gate], extra=["bpftool net show", "clan-source-filter hits", "journalctl -b -u clan-guard-verifier -u clan-source-filter --no-pager | tail -n 40"]):
        with subtest("versions and the guards as loaded"):
            print_versions(gate, ["kernel", "nftables"])
            observe("the forward table", gate, "nft list table inet clan-forward")
            observe("the filter on eth2", gate, "bpftool net show dev eth2")
            gate.succeed("nft list table inet clan-forward | grep 'pair inside-outside' >/dev/null")
            gate.fail("nft list table inet clan-lockdown")

        with subtest("DP-H1: gate forwards between declared pairs only"):
            for family in [4, 6]:
                web_out = address(outside, family)
                web_other = address(other, family)
                in_addr = address(inside, family)
                before = drops(gate, "inet clan-forward", "forward: no declared pair")
                control(f"G01/G02/G03 inside reaches outside through gate (IPv{family})", connects(inside, web_out))
                # inside's listener answers on its own link: a refusal from outside is gate's
                control(f"G03 inside's listener answers on its own link (IPv{family})", connects(gate, in_addr))
                verdict(f"G01 other does not reach outside through gate (IPv{family})", not connects(other, web_out))
                verdict(f"G02 inside does not reach other through gate (IPv{family})", not connects(inside, web_other))
                verdict(f"G03 outside opens no connection to inside's listener (IPv{family})", not connects(outside, in_addr))
                moved = drops(gate, "inet clan-forward", "forward: no declared pair") - before
                fact(f"G04 the refused packets are counted (IPv{family})", moved >= 3, f"{moved} drops")

        with subtest("DP-S1: an outside sender cannot claim an inside address"):
            gate4, gate6 = address(gate, 4, "eth2"), address(gate, 6, "eth2")
            before = hits()
            send(outside, "10.78.0.5", gate4, "foreign4")
            send(outside, "fd78::5", gate6, "foreign6")
            control("G10 a source outside the deny sets arrives (IPv4)", arrived("foreign4") == 5, f"{arrived('foreign4')} of 5")
            control("G11 a source outside the deny sets arrives (IPv6)", arrived("foreign6") == 5, f"{arrived('foreign6')} of 5")
            send(outside, "10.77.0.5", gate4, "forged4")
            send(outside, "fd77::5", gate6, "forged6")
            verdict("G10 a forged inside source does not arrive (IPv4)", arrived("forged4") == 0, f"{arrived('forged4')} of 5")
            verdict("G11 a forged inside source does not arrive (IPv6)", arrived("forged6") == 0, f"{arrived('forged6')} of 5")
            fact("G12 the filter counted the forged packets", hits() - before == 10, f"{hits() - before} hits")
            # the same address on the inside link is the real owner: no filter there
            send(inside, "10.77.0.5", address(gate, 4, "eth1"), "real4")
            fact("G13 the inside link is not filtered: its own address arrives", arrived("real4") == 5, f"{arrived('real4')} of 5")

        with subtest("DP-S1: an outside sender cannot claim one of gate's own addresses"):
            # Cilium names such a source `host`, which a pod guard admits
            # (review 2026-12-08 R2). The filter asks the FIB: gate's own
            # addresses are in no deny set.
            mac = gate.succeed("cat /sys/class/net/eth2/address").strip()
            other4, other6 = address(gate, 4, "eth3"), address(gate, 6, "eth3")
            own_before = hits("own")
            send_on_link(outside, "10.78.0.7", other4, "ownctl4", mac)
            send_on_link(outside, "fd78::7", other6, "ownctl6", mac)
            control("G07 a foreign source sent the same way arrives (IPv4)", arrived("ownctl4") == 5, f"{arrived('ownctl4')} of 5")
            control("G07 a foreign source sent the same way arrives (IPv6)", arrived("ownctl6") == 5, f"{arrived('ownctl6')} of 5")
            # gate's own address on the link it arrives by, and one of
            # another of its links
            step = {}
            mark = hits("own")
            for source, dest, tag in [(gate4, other4, "own4"), (gate6, other6, "own6"), (address(gate, 4, "eth1"), other4, "ownin4")]:
                send_on_link(outside, source, dest, tag, mac)
                now = hits("own")
                step[tag] = now - mark
                mark = now
            verdict("G07 gate's own address on eth2 as source does not arrive (IPv4)", arrived("own4") == 0, f"{arrived('own4')} of 5")
            verdict("G07 gate's own address on eth2 as source does not arrive (IPv6)", arrived("own6") == 0, f"{arrived('own6')} of 5")
            verdict("G07b gate's own address of another link as source does not arrive on eth2 (IPv4)", arrived("ownin4") == 0, f"{arrived('ownin4')} of 5")
            counted = hits("own") - own_before
            fact("G07 the filter counted them on eth2 (`hits`: '<link> <count> own')", counted == 15, f"{counted} of 15, per send {step}")

        with subtest("DP-S2: a link's own sources pass on that link only"):
            other4, other6 = address(gate, 4, "eth3"), address(gate, 6, "eth3")
            send(other, "10.77.0.5", other4, "home4")
            send(other, "fd77::5", other6, "home6")
            control("G15 a source that is at home on eth3 arrives there (IPv4)", arrived("home4") == 5, f"{arrived('home4')} of 5")
            control("G16 a source that is at home on eth3 arrives there (IPv6)", arrived("home6") == 5, f"{arrived('home6')} of 5")
            send(other, "10.77.0.200", other4, "beyond4")
            send(other, "fd77:0:0:0:8000::5", other6, "beyond6")
            verdict("G15 an inside source beyond eth3's own range does not arrive there (IPv4)", arrived("beyond4") == 0, f"{arrived('beyond4')} of 5")
            verdict("G16 an inside source beyond eth3's own range does not arrive there (IPv6)", arrived("beyond6") == 0, f"{arrived('beyond6')} of 5")
            # eth3's own range is still forged on eth2
            send(outside, "10.77.0.6", gate4, "elsewhere4")
            verdict("G15 eth3's own range is refused on eth2 (IPv4)", arrived("elsewhere4") == 0, f"{arrived('elsewhere4')} of 5")

        with subtest("DP-S5: the filter is a pinned link; a detached filter is back within 2 s"):
            config = gate.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
            pin = "/sys/fs/bpf/clan-source-filter"
            observe("the filter's link", gate, f"bpftool link show pinned {pin}/links/eth2")
            # a plain detach names no link: the kernel refuses it
            gate.execute("bpftool net detach tcx_ingress dev eth2")
            fact("G29 a plain detach (bpftool net detach) leaves the filter first", gate.execute(f"clan-source-filter check {config}")[0] == 0)
            # control: with the verifier stopped, a detached filter lets the forged source in
            gate.succeed("systemctl stop clan-guard-verifier.service")
            gate.succeed(f"rm {pin}/links/eth2")
            gate.fail(f"clan-source-filter check {config}")
            send(outside, "10.77.0.5", gate4, "detached4")
            control("G14 without the filter the forged source arrives", arrived("detached4") == 5, f"{arrived('detached4')} of 5")
            control("G19 without the filter the forged source arrives", arrived("detached4") == 5, f"{arrived('detached4')} of 5")
            control("G26 without the filter the forged source arrives", arrived("detached4") == 5, f"{arrived('detached4')} of 5")
            gate.succeed("systemctl start clan-guard-verifier.service")
            back = seconds_until(gate, f"clan-source-filter check {config}", limit=10)
            fact("G14 the verifier attached the filter again", back is not None, f"after {back} s")
            send(outside, "10.77.0.5", gate4, "again4")
            verdict("G14 a forged inside source does not arrive once the verifier runs", arrived("again4") == 0, f"{arrived('again4')} of 5")
            gate.succeed("journalctl -b -u clan-guard-verifier --no-pager | grep 'source filter attached again' >/dev/null")
            gate.fail("nft list table inet clan-lockdown")
            # the steady state (review 2026-12-08 D6): the verifier runs
            # all along; the link's pin is removed (the filter is
            # detached), or the link is forced off its device and its pin
            # stays (seen by the full check, every tenth round)
            def steady(tag, breaker, bound):
                """Break the attachment while the verifier runs: (seconds
                until the filter is first again, forged packets that
                arrived afterwards)."""
                gate.succeed("sleep 3")
                gate.succeed(f"clan-source-filter check {config}")
                gate.succeed(breaker)
                back = seconds_until(gate, f"clan-source-filter check {config}", limit=10, interval=0.1)
                send(outside, "10.77.0.5", gate4, f"steady{tag}")
                return back, arrived(f"steady{tag}")

            back, forged = steady("G19", f"rm {pin}/links/eth2", 2)
            verdict("G19 the pin removed while the verifier runs: the filter is first again within 2 s", back is not None and back <= 2, f"after {back} s")
            verdict("G19 the pin removed: a forged inside source does not arrive afterwards", forged == 0, f"{forged} of 5")
            back, forged = steady("G26", f"bpftool link detach pinned {pin}/links/eth2", 5)
            verdict("G26 the link forced off (bpftool link detach) while the verifier runs: the filter is first again within 5 s", back is not None and back <= 5, f"after {back} s")
            verdict("G26 the link forced off: a forged inside source does not arrive afterwards", forged == 0, f"{forged} of 5")

        with subtest("DP-S5: a filter that cannot be attached keeps gate locked (10 s sampled), then recovers"):
            since = gate.succeed("date +%s").strip()
            # apply cannot work: the pin dir moves aside and a dangling link takes its name
            gate.succeed(f"mv {pin} {pin}-aside && ln -s /nonexistent {pin}")
            gate.succeed(f"bpftool link detach pinned {pin}-aside/links/eth2")
            gate.fail(f"clan-source-filter apply {config}")
            locked_after = seconds_until(gate, "nft list table inet clan-lockdown", limit=10)
            fact("G17 a filter that cannot be attached locks gate", locked_after is not None, f"after {locked_after} s")
            samples = gate.succeed(
                "for i in $(seq 40); do if nft list table inet clan-lockdown >/dev/null 2>&1; "
                "then echo locked; else echo open; fi; sleep 0.25; done"
            ).split()
            verdict(
                "G17 the lockdown stays while the filter cannot be attached",
                locked_after is not None and samples.count("open") == 0,
                f"open in {samples.count('open')} of {len(samples)} samples",
            )
            loads = int(gate.succeed(f"journalctl -u clan-guard-verifier --since @{since} --no-pager | grep -c 'lockdown loaded' || true").strip() or 0)
            fact("G17 the lockdown was loaded once: it does not flap", loads == 1, f"loaded {loads} times")
            fact("G21 the filter lockdown: SSH answers", connects(outside, gate4, 22))
            # the cause goes: the verifier attaches the filter and lifts the lockdown
            gate.succeed(f"rm {pin} && mv {pin}-aside {pin}")
            back = seconds_until(gate, f"clan-source-filter check {config} && ! nft list table inet clan-lockdown", limit=10)
            control("G17 once apply works again the filter is back and the lockdown lifted", back is not None, f"after {back} s")
            send(outside, "10.77.0.5", gate4, "recovered4")
            verdict("G14 a forged inside source does not arrive after the recovery", arrived("recovered4") == 0, f"{arrived('recovered4')} of 5")

        with subtest("DP-S5: two applies at once both succeed and attach the filter once"):
            gate.succeed("systemctl stop clan-guard-verifier.service")
            gate.succeed("clan-source-filter detach eth2")
            gate.fail(f"clan-source-filter check {config}")
            codes = gate.succeed(
                f"clan-source-filter apply {config} >/tmp/apply1.log 2>&1 & one=$!; "
                f"clan-source-filter apply {config} >/tmp/apply2.log 2>&1 & two=$!; "
                "a=0; b=0; wait $one || a=$?; wait $two || b=$?; echo $a $b"
            ).split()
            observe("the two applies", gate, "cat /tmp/apply1.log /tmp/apply2.log")
            copies = int(gate.succeed("bpftool net show dev eth2 | grep -c clan_src_filter || true").strip() or 0)
            fact("G18 two applies at once both succeed", codes == ["0", "0"], f"exit codes {codes}")
            fact("G18 the filter is attached once and first", copies == 1 and gate.execute(f"clan-source-filter check {config}")[0] == 0, f"{copies} attachment(s)")
            gate.succeed("systemctl start clan-guard-verifier.service")
            gate.wait_until_fails("nft list table inet clan-lockdown", timeout=10)

        with subtest("DP-H3: a machine whose guard is gone closes and recovers; sshd is never stopped"):
            target = address(gate, 4, "eth2")
            sshd = gate.succeed("systemctl show -p MainPID --value sshd.service").strip()

            def window(breaker, seconds=12):
                """Poll 22 and 9000 from outside every 0.2 s while the guard is broken."""
                outside.succeed(
                    f"( end=$(( $(date +%s) + {seconds} )); while [ $(date +%s) -lt $end ]; do "
                    f"nc -z -w 1 {target} 9000 && echo open-9000; nc -z -w 1 {target} 22 || echo closed-22; sleep 0.2; done ) > /tmp/poll.log 2>&1 &"
                )
                time.sleep(1)
                gate.succeed(breaker)
                time.sleep(seconds + 2)
                log = outside.succeed("cat /tmp/poll.log")
                return log.count("open-9000"), log.count("closed-22")

            # control: without the verifier the break opens the port for good
            gate.succeed("systemctl stop clan-guard-verifier.service")
            opened, _ = window("systemctl stop nftables.service", seconds=6)
            control("G20 without the verifier a stopped nftables opens the closed port", opened >= 5, f"open {opened} times")
            gate.succeed("systemctl start nftables.service && systemctl start clan-guard-verifier.service")
            gate.wait_until_succeeds("nft list table inet nixos-fw >/dev/null && ! nft list table inet clan-lockdown 2>/dev/null", timeout=30)

            # a key starts with a literal id: checks.contract reads the file
            for what, breaker in [
                ("nftables stopped", "systemctl stop nftables.service"),
                ("the ruleset flushed", "nft flush ruleset"),
                ("the forward table deleted", "nft delete table inet clan-forward"),
            ]:
                opened, ssh_closed = window(breaker)
                # one poll may land before the loop sees the break
                verdict(f"G20 {what}: the closed port opens for under two seconds", opened <= 4, f"open {opened} times")
                fact(f"G21 {what}: SSH answers all the time", ssh_closed == 0, f"refused {ssh_closed} times")
                gate.wait_until_succeeds("nft list table inet nixos-fw >/dev/null && nft list table inet clan-forward >/dev/null && ! nft list table inet clan-lockdown 2>/dev/null", timeout=30)
                fact(f"G22 {what}: the guards are back and the lockdown is lifted", True)
            # R7: a guard table emptied or changed in place is a guard that
            # is gone. The digest check runs every tenth round (3 s).
            since = gate.succeed("date +%s").strip()
            gate.succeed("nft flush table inet clan-forward")
            refilled = seconds_until(gate, "nft list chain inet clan-forward forward | grep 'pair inside-outside' >/dev/null && ! nft list table inet clan-lockdown", limit=30)
            journal = gate.succeed(f"journalctl -u clan-guard-verifier --since @{since} --no-pager")
            verdict("G25 the forward table flushed in place: gate locks down and the table is refilled", refilled is not None and "inet clan-forward changed): lockdown loaded" in journal, f"refilled and lifted after {refilled} s; " + " | ".join(journal.strip().splitlines()[-3:]))
            fact("G25 the lockdown is lifted once the table holds again", "lockdown lifted" in journal)
            # a rule added in place that opens the closed port
            opened, ssh_closed = window("nft add rule inet nixos-fw input-allow tcp dport 9000 accept")
            gate.wait_until_succeeds("! nft list chain inet nixos-fw input-allow | grep 'dport 9000' >/dev/null && ! nft list table inet clan-lockdown", timeout=30)
            control("G27 the added rule opened the closed port", opened >= 1, f"open {opened} times")
            verdict("G27 a rule added in place: the closed port opens for under five seconds and the rule goes", opened <= 20, f"open {opened} times")
            fact("G21 a rule added in place: SSH answers all the time", ssh_closed == 0, f"refused {ssh_closed} times")
            # control: a table left alone is not reloaded (12 s: four
            # digest checks)
            since = gate.succeed("date +%s").strip()
            gate.succeed("sleep 12")
            quiet = gate.succeed(f"journalctl -u clan-guard-verifier -u nftables --since @{since} --no-pager | grep -E 'lockdown loaded|Reload' || true").strip()
            control("G25 a guard table left alone is not reloaded and gate is not locked down", quiet == "" and gate.execute("nft list table inet clan-lockdown")[0] != 0, quiet or "quiet")
            fact("G23 sshd was never restarted", gate.succeed("systemctl show -p MainPID --value sshd.service").strip() == sshd)
            gate.succeed("journalctl -b -u clan-guard-verifier --no-pager | grep 'lockdown loaded' >/dev/null")
            # the forwarding of the declared pair works again
            fact("G24 the declared pair forwards again", connects(inside, address(outside, 4)))

    hostile_finish()
    print("GUARDS_OK")
  '';
}
