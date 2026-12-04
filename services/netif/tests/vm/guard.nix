# netif-guard (specs/design-netif.md §3.2): the lockout guard, judged by
# behaviour. A headless machine whose gateway drops pings. Every case
# is a real `switch-to-configuration`; the checks are the exit status
# of the switch, the kernel's state and the outcome `netif-guard status`
# reports. The rule under test: a new network configuration must prove
# itself, or the machine stays on the last good one (specs/netif.md
# N51). H21 and H22 are hostile verdicts with positive controls; a gap
# or a control that did not work fails the suite at the end.
#
#   gw    192.168.1.1, 2001:db8:1::1; no ICMP echo; sshd
#   host  192.168.1.2, netif with the guard, a TCP target on gw
#   spoof 192.168.1.66; takes the gateway's address while gw is down
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  fixture = addresses:
    import ../../../../tests/ifstate-vm.nix {
      inherit ifstateOverlay addresses;
      withBase = true;
    };
  # The uplink of a generation the test switches to: what IfState
  # applies and what netif declares (the guard reads the latter).
  uplink = {
    address,
    gateway,
    extra ? [],
  }: {
    clanServices.netif.links.eth1 = {
      static4 = lib.mkForce ([address] ++ extra);
      gateway4 = lib.mkForce gateway;
    };
    networking.ifstate.settings = {
      interfaces.eth1.addresses = lib.mkForce ([address "2001:db8:1::2/64"] ++ extra);
      routing.routes = lib.mkForce [
        {
          to = "0.0.0.0/0";
          via = gateway;
          dev = "eth1";
          preference = 100;
        }
        {
          to = "::/0";
          via = "2001:db8:1::1";
          dev = "eth1";
          preference = 100;
        }
      ];
    };
  };
  wrong = third:
    uplink {
      address = "192.168.${toString third}.2/24";
      gateway = "192.168.${toString third}.1";
    };
  more = last:
    uplink {
      address = "192.168.1.2/24";
      gateway = "192.168.1.1";
      extra = ["192.168.1.${toString last}/24"];
    };
in {
  name = "netif-guard";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines = lib.genAttrs ["gw" "host" "spoof"] (_: {});
      instances.lan = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines.host.settings.links.uplink = {
          interface = "eth1";
          static = {
            ipv4 = ["192.168.1.2/24"];
            ipv6 = ["2001:db8:1::2/64"];
          };
          gateway = {
            ipv4 = "192.168.1.1";
            ipv6 = "2001:db8:1::1";
          };
          # nothing answers there: the suite reads what resolved holds
          nameservers = ["192.168.1.53"];
        };
      };
    };
  };

  nodes = {
    gw = {
      imports = [(fixture ["192.168.1.1/24" "2001:db8:1::1/64"])];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
      # A gateway that drops pings: the guard must not depend on them.
      boot.kernel.sysctl = {
        "net.ipv4.icmp_echo_ignore_all" = 1;
        "net.ipv6.icmp.echo_ignore_all" = 1;
      };
      networking.firewall.enable = false;
      services.openssh.enable = true;
    };
    spoof = {
      imports = [(fixture ["192.168.1.66/24"])];
      virtualisation = {
        cores = 1;
        memorySize = 768;
      };
      networking.firewall.enable = false;
    };
    host = {
      pkgs,
      nodes,
      ...
    }: let
      # O5: the override names the last good bundle it may leave. Here
      # that is the bundle of the configuration the machine boots.
      replaces = "${nodes.host.clanServices.netif.bundle}";
    in {
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
      environment.systemPackages = [
        pkgs.iputils
        pkgs.jq
      ];
      clanServices.netif.guard = {
        timeout = 8;
        # the machine one deploys from must still accept SSH: judged
        # in every run, so a neighbour that answers ARP for the
        # gateway's address cannot pass for it (H21)
        targets = [
          {
            address = "192.168.1.1";
            port = 22;
            required = true;
          }
        ];
      };
      specialisation = {
        # A change that moves the machine off its subnet: the gateway is gone.
        bad.configuration = wrong 5;
        # The same loss, in a generation that also gives a link to
        # another owner (as a first deploy of a cluster does).
        owned.configuration = lib.mkMerge [
          (wrong 5)
          {clanServices.networking.owners.suite.interfaces = ["^owned"];}
        ];
        # The gateway's address stays, the path to it breaks.
        down.configuration.networking.ifstate.settings.interfaces.eth1.link.state = lib.mkForce "down";
        # Harmless changes.
        good.configuration = more 3;
        good2.configuration = more 4;
        good3.configuration = more 5;
        # The network is fine, a declared target does not answer.
        deaf.configuration.clanServices.netif.guard.targets = [
          {
            address = "192.168.1.1";
            port = 81;
          }
        ];
        # Only the firewall changes.
        firewall.configuration.networking.firewall.allowedTCPPorts = [8443];
        # A declared NIC that is not there: an apply that is not clean.
        ghost.configuration.networking.ifstate.settings.interfaces.ghost = {
          identify.perm_address = "02:de:ad:be:ef:00";
          link = {
            kind = "physical";
            state = "up";
          };
        };
        # Bad changes for the outage cases and the "no last good" case.
        bad2.configuration = wrong 6;
        bad3.configuration = wrong 9;
        # O5: planned renumberings that name the last good bundle.
        renumber.configuration = lib.mkMerge [(wrong 7) {clanServices.netif.guard.replaces = replaces;}];
        renumber2.configuration = lib.mkMerge [(wrong 8) {clanServices.netif.guard.replaces = replaces;}];
        renumber3.configuration = lib.mkMerge [(wrong 10) {clanServices.netif.guard.replaces = replaces;}];
        # DP-N5: bad changes that are stopped and killed mid-change.
        bad4.configuration = wrong 12;
        bad5.configuration = wrong 13;
        # DP-N6: a bad change that also moves the link's DNS server.
        dnsbad.configuration = lib.mkMerge [
          (wrong 11)
          {clanServices.netif.links.eth1.nameservers = lib.mkForce ["192.168.11.53"];}
        ];
        # DP-N2: one more declared target (the machine `spoof`), and a
        # harmless change beside it.
        watch.configuration.clanServices.netif.guard.targets = [{address = "192.168.1.66";}];
        watchgood.configuration = lib.mkMerge [
          (more 7)
          {clanServices.netif.guard.targets = [{address = "192.168.1.66";}];}
        ];
        # No TCP target: a spoofed layer-2 answer is all the guard has.
        spoofed.configuration = lib.mkMerge [(more 6) {clanServices.netif.guard.targets = lib.mkForce [];}];
      };
    };
  };

  testScript = ''
    import json
    import time


    GOOD = "/var/lib/netif/guard/default/good"
    BAD = "/var/lib/netif/guard/default/bad"


    def good():
        return host.succeed(f"readlink {GOOD}").strip()


    def status():
        return json.loads(host.succeed("cat /run/netif/guard/status.json"))


    def outcome():
        return status()["outcome"]


    def active():
        return host.succeed("readlink /run/netif/active").strip()


    def bundle(name):
        system = "/run/booted-system" + (f"/specialisation/{name}" if name else "")
        return host.succeed(f"grep -o '/nix/store/[a-z0-9]*-netif-bundle' {system}/etc/systemd/system/ifstate.service | head -n1").strip()


    def switch(name):
        system = "/run/booted-system" + (f"/specialisation/{name}" if name else "")
        code, output = host.execute(f"systemctl reset-failed ifstate.service; {system}/bin/switch-to-configuration test 2>&1")
        print(f"switch {name}: rc={code} outcome={outcome()}")
        return code, output


    def has(address):
        return host.execute(f"ip -4 -o addr show dev eth1 | grep -F ' {address}/' >/dev/null")[0] == 0


    def on_old_network():
        return has("192.168.1.2") and host.execute("ip route show default | grep 'via 192.168.1.1 dev eth1' >/dev/null")[0] == 0


    def monitor(name):
        # systemd-run's PATH has no iproute2: the full path, and a check
        # that the monitor runs
        host.succeed(f"systemd-run --unit monitor-{name} -p StandardOutput=file:/tmp/monitor-{name}.txt -p StandardError=inherit \"$(command -v ip)\" monitor address; sleep 1; systemctl is-active monitor-{name}")


    def monitored(name):
        host.succeed(f"systemctl stop monitor-{name}")
        return host.succeed(f"cat /tmp/monitor-{name}.txt")


    with state_dump_on_failure([host], extra=["journalctl -b -u ifstate.service --no-pager | grep -v ifstatecli | tail -n 80", "netif-guard status"]):
        start_all()
        gw.wait_for_unit("multi-user.target", timeout=180)
        spoof.wait_for_unit("multi-user.target", timeout=180)
        host.wait_for_unit("multi-user.target", timeout=180)

        with subtest("versions"):
            print_versions(host, ["kernel", "ifstate", "nftables"])

        with subtest("boot: committed; the gateway answers at layer 2 though it drops pings"):
            first = good()
            with soft_checks("boot") as check:
                check(host.execute("ping -c1 -W2 192.168.1.1")[0] != 0, "the gateway drops pings")
                check(host.succeed("systemctl show -p Result --value ifstate.service").strip() == "success", "ifstate.service succeeded")
                check(outcome() == "committed", "committed", outcome())
                check(first == bundle(None), "the last good bundle is the booted one", f"{first} {bundle(None)}")
                check(active() == first, "the active bundle is the booted one")
                check(host.succeed("readlink /nix/var/nix/gcroots/netif-guard-default-good").strip() == first, "the last good bundle is a GC root")
            print(host.succeed("netif-guard status"))
            print("NETIF_GUARD_BOOT_OK")

        with subtest("a bad change with a good last network is rolled back, reported and marked (rows 4, 7)"):
            started = time.time()
            code, output = switch("bad")
            print(output)
            assert code != 0, "the switch must report the failure"
            with soft_checks("rollback") as check:
                check(code == 4, "switch-to-configuration exits 4", code)
                check(time.time() - started < 40, "within two timeouts and two applies", round(time.time() - started, 1))
                check(outcome() == "rolled-back", "rolled-back", outcome())
                check(on_old_network(), "the old address and default are back", host.succeed("ip -4 -br addr show dev eth1"))
                check(not has("192.168.5.2"), "the bad address is gone")
                check(host.execute("arping -c1 -w2 -I eth1 192.168.1.1")[0] == 0, "the gateway answers")
                check(good() == first, "the last good bundle is unchanged")
                check(host.succeed(f"cat {BAD}").strip() == bundle("bad"), "the bad bundle is marked")
                check(active() == first, "the active bundle is the last good one")
            # the generation still names the bad network: it is not tried again
            host.succeed("systemctl reset-failed ifstate.service")
            monitor("still")
            host.fail("systemctl restart ifstate.service")
            seen = monitored("still")
            with soft_checks("still rolled back") as check:
                check(outcome() == "still-rolled-back", "still-rolled-back", outcome())
                check("192.168.5.2" not in seen, "the bad network was not applied again", seen)
                check(on_old_network(), "the old network stays")
            # the owner asks for another try
            with soft_checks("retry") as check:
                check(host.execute("netif-guard retry")[0] != 0, "a retry fails again")
                check(outcome() == "rolled-back", "and rolls back again", outcome())
                check(on_old_network(), "the old network stays")
            print("NETIF_GUARD_ROLLBACK_OK")

        with subtest("the rollback keeps what the failed generation gave to another owner (N6)"):
            code, output = switch("owned")
            assert code != 0 and outcome() == "rolled-back", output
            host.succeed("ip link add owned0 type dummy && ip link set owned0 up")
            with soft_checks("owners") as check:
                check(host.execute("netif-guard retry")[0] != 0, "a retry fails")
                check(outcome() == "rolled-back", "rolled-back", outcome())
                check(on_old_network(), "the old network is back")
                check(host.execute("ip link show owned0")[0] == 0, "the owned link survives the rollback")
                check(good() == first, "the last good bundle is unchanged")
            host.succeed("ip link del owned0")
            print("NETIF_GUARD_OWNERS_OK")

        with subtest("the gateway stays, the path breaks: rolled back, and a second run records nothing"):
            code, output = switch("down")
            assert code != 0 and outcome() == "rolled-back", output
            with soft_checks("second run") as check:
                check(host.execute("ip link show eth1 | grep 'state UP' >/dev/null")[0] == 0, "the link is up again")
                check(host.execute("arping -c1 -w2 -I eth1 192.168.1.1")[0] == 0, "the gateway answers")
                host.succeed("systemctl reset-failed ifstate.service")
                check(host.execute("systemctl restart ifstate.service")[0] != 0, "a second run fails")
                check(outcome() == "still-rolled-back", "still-rolled-back", outcome())
                check(good() == first, "a second run recorded nothing")
            print("NETIF_GUARD_SECOND_RUN_OK")

        with subtest("a good change is committed and becomes the last good one (row 1)"):
            code, output = switch("good")
            assert code == 0, output
            second = good()
            with soft_checks("kept") as check:
                check(outcome() == "committed", "committed", outcome())
                check(has("192.168.1.3"), "the new address is there")
                check(second == bundle("good") and second != first, "the new bundle is the last good one")
                check(host.execute(f"test -e {BAD}")[0] != 0, "the bad mark is gone")
            print("NETIF_GUARD_KEPT_OK")

        with subtest("a new declared target that does not answer: this generation is rolled back (row 4)"):
            # The last good network is judged by ITS OWN targets (DP-N4):
            # they answer, so the fault is this generation's.
            code, output = switch("deaf")
            print(output)
            assert code != 0, output
            with soft_checks("target") as check:
                check(outcome() == "rolled-back", "rolled-back", outcome())
                check("192.168.1.1 port 81" in " ".join(status()["failed"]), "the silent target is named", status()["failed"])
                # the kernel holds the last good network, not this generation's
                check(has("192.168.1.3"), "the last good address is there")
                check(active() == second and good() == second, "the last good bundle is active and unchanged")
                check(host.succeed(f"cat {BAD}").strip() == bundle("deaf"), "this generation's bundle is marked bad")
            print("NETIF_GUARD_TARGET_OK")

        with subtest("P2: every switch runs the transaction, also one that changes only the firewall"):
            code, output = switch(None)
            assert code == 0 and outcome() == "committed", output
            assert good() == first
            invocation = host.succeed("systemctl show -p InvocationID --value ifstate.service").strip()
            code, output = switch("firewall")
            with soft_checks("firewall") as check:
                check(code == 0, "the switch succeeded", output[-400:])
                check(host.succeed("systemctl show -p InvocationID --value ifstate.service").strip() != invocation, "ifstate.service ran again")
                check(outcome() == "committed", "committed", outcome())
                check(host.execute("nft list ruleset | grep 8443 >/dev/null")[0] == 0, "the new firewall was loaded")
            print(f"FINDING P2 a switch with only a firewall change started ifstate.service and waited for it: rc={code} outcome={outcome()}")
            print("NETIF_GUARD_FIREWALL_OK")

        with subtest("an apply that is not clean: reported, nothing recorded, nothing rolled back (row 2)"):
            code, output = switch("ghost")
            with soft_checks("unclean") as check:
                check(code != 0, "the switch reports the failure", output[-400:])
                check(outcome() == "unclean", "unclean", outcome())
                check(on_old_network(), "the network stays")
                check(host.execute("arping -c1 -w2 -I eth1 192.168.1.1")[0] == 0, "the gateway answers")
                check(good() == first, "nothing recorded")
                check(active() == bundle("ghost"), "the generation's bundle is active")
            print("NETIF_GUARD_FAILED_APPLY_OK")

        with subtest("N-A3: a default route of another owner (proto bgp, silent gateway) does not fail the guard"):
            code, output = switch(None)
            assert code == 0, output
            host.succeed("ip route add default via 192.168.1.77 dev eth1 proto bgp metric 20")
            code = host.execute("systemctl restart ifstate.service")[0]
            routes = host.succeed("ip -4 route show default").strip().replace("\n", "; ")
            print(f"FINDING N-A3 guard run with a foreign (proto bgp) default via a silent gateway: rc={code} outcome={outcome()} routes: {routes}")
            with soft_checks("foreign default") as check:
                check(code == 0 and outcome() == "committed", "committed", outcome())
                check("192.168.1.77" in routes, "IfState left another owner's route", routes)
            host.succeed("ip route del default via 192.168.1.77 dev eth1 proto bgp metric 20")
            print("NETIF_GUARD_FOREIGN_DEFAULT_OK")

        with subtest("DP-N6: a rollback puts the link's DNS server back too"):
            before = host.succeed("resolvectl dns eth1").strip()
            code, output = switch("dnsbad")
            after = host.succeed("resolvectl dns eth1").strip()
            generation = host.succeed("cat /etc/netif/dns/eth1.dns").strip()
            control("D06 the failed generation names another DNS server", generation == "192.168.11.53" and "192.168.1.53" in before, f"/etc/netif/dns/eth1.dns={generation} before [{before}]")
            verdict(
                "D06 after a rollback resolved holds the DNS server of the last good network",
                code != 0 and outcome() == "rolled-back" and "192.168.1.53" in after and "192.168.11.53" not in after,
                f"rc={code} outcome={outcome()} after [{after}]",
            )
            code, output = switch(None)
            assert code == 0 and good() == first, output
            print("NETIF_GUARD_DNS_OK")

        with subtest("DP-N2: a target that was down before the change does not block it"):
            code, output = switch("watch")
            assert code == 0 and outcome() == "committed", output
            spoof.succeed("ip link set eth1 down")
            try:
                control("D02 the watched target is down before the change", host.execute("ping -c1 -W2 192.168.1.66")[0] != 0)
                code, output = switch("watchgood")
                print(output)
                said = host.execute("journalctl -b -u ifstate.service --no-pager | grep 'down before the change, not judged' >/dev/null")[0] == 0
                verdict(
                    "D02 a change is not refused for a target that was already down",
                    code == 0 and outcome() == "committed" and has("192.168.1.7") and said,
                    f"rc={code} outcome={outcome()} said={said}",
                )
            finally:
                spoof.succeed("ip link set eth1 up && systemctl restart ifstate.service")
            code, output = switch(None)
            assert code == 0, output
            print("NETIF_GUARD_WATCHED_OK")

        with subtest("DP-N3: a deploy that changes nothing in the network never fails because of the network"):
            assert good() == first and active() == first
            gw.succeed("ip link set eth1 down")
            try:
                host.succeed("ip neigh flush dev eth1")
                control("D03 the outage is real: the gateway does not answer", host.execute("arping -c1 -w2 -I eth1 192.168.1.1")[0] != 0)
                code, output = switch("firewall")
                print(output)
                unit = host.succeed("systemctl show -p Result --value ifstate.service").strip()
                verdict(
                    "D03 a deploy that changes only the firewall succeeds during an outage",
                    code == 0 and outcome() == "unchanged-unproven" and unit == "success" and on_old_network() and good() == first and host.execute(f"test -e {BAD}")[0] != 0,
                    f"rc={code} outcome={outcome()} unit={unit}",
                )
                # the retry round while the fault is still there: nothing is applied
                invocation = host.succeed("systemctl show -p InvocationID --value ifstate.service").strip()
                host.succeed("systemctl start netif-guard-retry.service")
                fact(
                    "D04 the retry round applies nothing while the fault outside is still there",
                    outcome() == "unchanged-unproven" and host.succeed("systemctl show -p InvocationID --value ifstate.service").strip() == invocation,
                    outcome(),
                )
            finally:
                gw.succeed("ip link set eth1 up && systemctl restart ifstate.service")
            host.wait_until_succeeds("arping -c1 -w2 -I eth1 192.168.1.1", timeout=60)
            host.succeed("systemctl start netif-guard-retry.service")
            proven = host.execute("for i in $(seq 40); do [ \"$(jq -r .outcome /run/netif/guard/status.json)\" = committed ] && exit 0; sleep 1; done; exit 1")[0] == 0
            fact("D05 after the outage the retry round proves the network again, with no action by the owner", proven, outcome())
            code, output = switch(None)
            assert code == 0 and good() == first, output
            print("NETIF_GUARD_UNCHANGED_OK")

        with subtest("DP-N5: a change that is stopped or killed mid-change ends on the last good network"):
            assert good() == first and on_old_network()
            pending_mark = "/var/lib/netif/guard/default/pending"

            def begin(name, address):
                """Start the switch and return while the bad network is live and not yet judged."""
                host.succeed(f"systemctl reset-failed ifstate.service; systemd-run --unit switch-{name} /run/booted-system/specialisation/{name}/bin/switch-to-configuration test")
                host.wait_until_succeeds(f"ip -4 -o addr show dev eth1 | grep -F ' {address}/' >/dev/null", timeout=60)

            # a stop: SIGTERM, as the unit's timeout sends it too
            begin("bad4", "192.168.12.2")
            control("D07 the unproven network is live when the stop arrives", has("192.168.12.2") and host.succeed(f"cat {pending_mark}").strip() == bundle("bad4"))
            host.execute("systemctl stop ifstate.service")
            verdict(
                "D07 a stopped change ends on the last good network, and the status says so",
                outcome() == "interrupted-rolled-back" and on_old_network() and not has("192.168.12.2") and active() == first and host.execute(f"test -e {pending_mark}")[0] != 0,
                f"outcome={outcome()} active={active()}",
            )
            host.wait_until_fails("systemctl is-active switch-bad4.service", timeout=120)
            code, output = switch(None)
            assert code == 0 and good() == first, output

            # a kill: no handler runs; the marker on disk is all that is left
            begin("bad5", "192.168.13.2")
            host.succeed("systemctl kill -s KILL ifstate.service")
            host.wait_until_fails("systemctl is-active switch-bad5.service", timeout=120)
            control(
                "D08 after a kill the unproven network is live and the marker is on disk",
                has("192.168.13.2") and not on_old_network() and host.succeed(f"cat {pending_mark}").strip() == bundle("bad5"),
                outcome(),
            )
            host.succeed("systemctl start netif-guard-retry.service")
            back = host.execute("for i in $(seq 60); do [ \"$(jq -r .outcome /run/netif/guard/status.json)\" = rolled-back ] && exit 0; sleep 1; done; exit 1")[0] == 0
            verdict(
                "D08 after a kill the retry round puts the last good network back, with no action by the owner",
                back and on_old_network() and not has("192.168.13.2") and active() == first and host.execute(f"test -e {pending_mark}")[0] != 0,
                f"outcome={outcome()} active={active()}",
            )
            code, output = switch(None)
            assert code == 0 and good() == first, output
            print("NETIF_GUARD_INTERRUPTED_OK")

        with subtest("H22: a bad change during an outage ends on the last good network (row 5, I1)"):
            gw.succeed("ip link set eth1 down")
            try:
                control("H22 the outage is real: the gateway does not answer", host.execute("arping -c1 -w2 -I eth1 192.168.1.1")[0] != 0)
                monitor("h22")
                code, output = switch("bad2")
                seen = monitored("h22")
                print(output)
                control("H22 the bad deploy was tried: its address reached the link", "192.168.6.2" in seen, seen.strip()[-300:])
                stays = code != 0 and outcome() == "undecided" and on_old_network() and not has("192.168.6.2") and active() == first and host.execute(f"test -e {BAD}")[0] != 0
                verdict("H22 a bad deploy during an outage leaves the machine on its last good network", stays, f"rc={code} outcome={outcome()} active={active()}")
            finally:
                gw.succeed("ip link set eth1 up && systemctl restart ifstate.service")
            # the owner is in again without any action on the machine
            back = gw.execute("for i in $(seq 60); do ping -c1 -W1 192.168.1.2 >/dev/null && exit 0; sleep 1; done; exit 1")[0] == 0
            verdict("H22 the owner reaches the old address once the outage ends, with no action on the machine", back)
            print("NETIF_GUARD_OUTAGE_BAD_OK")

        with subtest("a good change during an outage is refused, and the retry round commits it afterwards"):
            gw.succeed("ip link set eth1 down")
            try:
                code, output = switch("good2")
                with soft_checks("good during an outage") as check:
                    check(code != 0, "the deploy reports the outage", output[-400:])
                    check(outcome() == "undecided", "undecided", outcome())
                    check(not has("192.168.1.4"), "the new address is not applied")
                    check(good() == first, "nothing recorded")
            finally:
                gw.succeed("ip link set eth1 up && systemctl restart ifstate.service")
            host.wait_until_succeeds("arping -c1 -w2 -I eth1 192.168.1.1", timeout=60)
            # nobody restarts anything by hand: one round of the retry timer
            host.succeed("systemctl start netif-guard-retry.service")
            host.wait_until_succeeds("[ \"$(jq -r .outcome /run/netif/guard/status.json)\" = committed ]", timeout=60)
            with soft_checks("after the outage") as check:
                check(outcome() == "committed", "committed by the retry round", outcome())
                check(has("192.168.1.4"), "the new address is there")
                check(good() == bundle("good2"), "the new bundle is the last good one")
            print("NETIF_GUARD_OUTAGE_GOOD_OK")

        with subtest("O5: 'guard.replaces' lets one planned change leave the last good network, once"):
            code, output = switch(None)
            assert code == 0 and good() == first, output
            # while the last good network answers, the override changes nothing
            code, output = switch("renumber2")
            with soft_checks("O5 inert") as check:
                check(code != 0 and outcome() == "rolled-back", "rolled back while the last good network answers", outcome())
                check(on_old_network(), "the old network is back")
            # the outage of a renumbering: the old gateway is gone for good
            gw.succeed("ip link set eth1 down")
            try:
                code, output = switch("renumber")
                print(output)
                print(f"FINDING O5 override during an outage: rc={code} outcome={outcome()} failed={status()['failed']}")
                with soft_checks("O5 used") as check:
                    check(code == 0, "the deploy succeeds", output[-400:])
                    check(outcome() == "committed-unproven", "committed-unproven", outcome())
                    check(has("192.168.7.2") and not has("192.168.1.2"), "the new network is applied")
                    check(good() == bundle("renumber"), "the new bundle is recorded")
                print(host.succeed("netif-guard status"))
                # used up: the same value in the next generation matches nothing
                code, output = switch("renumber3")
                print(f"FINDING O5 the same override a second time: rc={code} outcome={outcome()}")
                with soft_checks("O5 used up") as check:
                    check(code != 0 and outcome() == "undecided", "undecided", outcome())
                    check(has("192.168.7.2") and not has("192.168.10.2"), "the last good network stays")
            finally:
                gw.succeed("ip link set eth1 up && systemctl restart ifstate.service")
            code, output = switch(None)
            assert code == 0 and good() == first, output
            print("NETIF_GUARD_OVERRIDE_OK")

        with subtest("H21: the guard under a spoofed gateway"):
            gw.succeed("ip link set eth1 down")
            spoof.succeed("ip addr add 192.168.1.1/24 dev eth1 && ip addr add 2001:db8:1::1/64 dev eth1 && sleep 4")
            try:
                host.succeed("ip neigh flush dev eth1")
                control("H21 the spoofer answers ARP for the gateway's address while the gateway is down", host.execute("arping -c1 -w2 -I eth1 192.168.1.1")[0] == 0)
                code, output = switch("good3")
                verdict("H21 a spoofed layer-2 answer does not pass the guard when a required TCP target is declared", code != 0 and outcome() == "undecided" and not has("192.168.1.5"), f"rc={code} outcome={outcome()}")
                code, output = switch("spoofed")
                # the attack is real: a guard that asks layer 2 only is fooled
                control("H21 without a required TCP target the spoofed answer passes (the stated limit)", code == 0 and outcome() == "committed", f"rc={code} outcome={outcome()}")
                print(f"HOSTILE LIMIT H21 without a required TCP target the spoofed answer passes: rc={code} outcome={outcome()}")
            finally:
                spoof.succeed("ip addr del 192.168.1.1/24 dev eth1; ip addr del 2001:db8:1::1/64 dev eth1")
                gw.succeed("ip link set eth1 up && systemctl restart ifstate.service")
            host.succeed("ip neigh flush dev eth1")
            host.wait_until_succeeds("arping -c1 -w2 -I eth1 192.168.1.1", timeout=60)
            code, output = switch(None)
            assert code == 0, output
            print("NETIF_GUARD_SPOOF_OK")

        with subtest("no last good network: fail loudly, nothing to roll back to (row 3)"):
            host.succeed(f"rm {GOOD}")
            code, output = switch("bad3")
            with soft_checks("first boot") as check:
                check(code != 0, "the switch reports the failure", output[-400:])
                check(outcome() == "unverified", "unverified", outcome())
                check(has("192.168.9.2"), "the network stays as applied")
                check(host.execute(f"test -e {GOOD}")[0] != 0, "nothing recorded")
            print("NETIF_GUARD_FIRST_BOOT_OK")

    hostile_finish(pending=${builtins.toJSON ((import ../../../../tests/contract.nix).pendingControls."services/netif/tests/vm/guard.nix" or [])})
    print("NETIF_GUARD_OK")
  '';
}
