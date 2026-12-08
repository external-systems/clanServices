# The self-test of the verdict kernel and the suite end
# (tests/suite-lib.nix; DP-T2, DP-T7). One small machine. It proves that
# every dishonest shape fails: zero verdicts, a verdict without a
# control, a control that cannot work, a gap, a failed fact, a pending
# list that is wrong, a `soft_checks` block with no check, each kind of
# daemon abort the suite end reads, also on a machine read before it
# was stopped, and a partial run that forgives only what a skipped phase
# holds.
_: {
  name = "suite-kernel";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory.machines.box = {};
  };

  nodes.box = {pkgs, ...}: {
    virtualisation = {
      cores = 1;
      memorySize = 1024;
    };
    services.openssh.enable = true;
    # Stand-ins with the unit names the suite end reads. Each prints the
    # line its daemon prints when it aborts or meets an unknown flag.
    systemd.services = {
      abort-me = {
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };
      frr = {
        serviceConfig = {
          Type = "oneshot";
          # an assertion, and a child daemon that crashed under watchfrr
          ExecStart = "${pkgs.bash}/bin/bash -c \"echo 'bgp_connect_timer(): assertion (!connection->t_read) failed'; echo 'Received signal 11 at 1764928800 (si_addr 0x0, PC 0x55d4); aborting...'\"";
        };
      };
      k3s = {
        serviceConfig = {
          Type = "oneshot";
          # an unknown flag, and a Go panic of the distro
          ExecStart = "${pkgs.bash}/bin/bash -c \"echo 'Unknown flag --disable-apiserver-lb found in config.yaml, skipping'; echo 'panic: send on closed channel'\"";
        };
      };
    };
  };

  testScript = ''
    start_all()
    box.wait_for_unit("multi-user.target")
    box.wait_for_unit("sshd.service")


    def reaches(port):
        return box.execute(f"timeout 3 bash -c 'echo > /dev/tcp/127.0.0.1/{port}'")[0] == 0


    def must_fail(what, fn, message):
        try:
            fn()
        except AssertionError as error:
            assert message in str(error), f"{what}: failed without {message!r}: {error}"
            print(f"KERNEL OK: {what} fails: {error}")
            return
        raise Exception(f"{what}: PASSED, and it must fail")


    with subtest("a verdict with a working control, and a fact, pass"):
        verdict("Z01 a closed port refuses", not reaches(2323), "port 2323")
        control("Z01 the open port answers the same probe", reaches(22), "port 22")
        fact("Z02 sshd answers", reaches(22))
        hostile_finish()

    with subtest("a group control covers a range and a variant"):
        verdict("Z03a one", True)
        verdict("Z04 two", True)
        verdict("Z05 three", True)
        control("Z03..Z05 the group's control", True)
        hostile_finish()

    with subtest("every dishonest shape fails the kernel"):
        must_fail("zero verdicts", hostile_finish, "zero verdicts ran")
        verdict("Z06 no control given", not reaches(2323))
        must_fail("a verdict without a control", hostile_finish, "without a positive control")
        verdict("Z07 its control cannot work", not reaches(2323))
        control("Z07 a port nobody listens on", reaches(2324))
        must_fail("a dead control", hostile_finish, "did not work")
        verdict("Z08 a real gap", not reaches(22))
        control("Z08 the port answers", reaches(22))
        must_fail("a gap", hostile_finish, "1 gap(s)")
        verdict("Z09 safe", True)
        control("Z09 works", True)
        fact("Z10 a fact that does not hold", reaches(2323))
        must_fail("a failed fact", hostile_finish, "1 fact(s) failed")
        verdict("Z11 safe", True)
        control("Z11 works", True)
        must_fail("an id listed as owing a control that has one", lambda: hostile_finish(pending=["Z11"]), "remove them from tests/contract.nix")
        verdict("Z12 safe", True)
        control("Z12 works", True)
        must_fail("an owed id that never ran", lambda: hostile_finish(pending=["Z99"]), "have no verdict in this run")
        must_fail("a key without an id", lambda: verdict("no id here", True), "is no id")

    with subtest("an owed control is accepted while it is listed"):
        verdict("Z13 owed", True)
        hostile_finish(pending=["Z13"])

    with subtest("a partial run forgives a control in a skipped phase, never a gap"):
        # VM_PHASES (R37): the control of Z15 lives in a phase that did not run
        was_partial = _SUITE_STATE["partial"]
        _SUITE_STATE["partial"] = True
        verdict("Z15 its control is in a skipped phase", True)
        hostile_finish()
        verdict("Z16 a real gap in a partial run", False)
        must_fail("a gap in a partial run", hostile_finish, "1 gap(s)")
        verdict("Z17 safe", True)
        control("Z17 its control cannot work", False)
        must_fail("a dead control in a partial run", hostile_finish, "did not work")
        _SUITE_STATE["partial"] = was_partial
        if not was_partial:
            verdict("Z18 the same shape in a full run", True)
            must_fail("a verdict without a control in a full run", hostile_finish, "without a positive control")

    with subtest("soft_checks fails when no check ran"):
        def empty_block():
            with soft_checks("nothing checked"):
                pass

        must_fail("soft_checks without a check", empty_block, "no check ran")
        with soft_checks("one check") as check:
            check(reaches(22), "sshd answers")

    with subtest("the suite end sees each kind of daemon abort, and only what was not expected"):
        assert daemon_aborts(box) == [], daemon_aborts(box)
        box.succeed("systemctl start abort-me.service && systemctl kill -s ABRT abort-me.service")
        box.wait_until_succeeds("journalctl -b --no-pager -o cat -t systemd | grep -E 'abort-me.*(code=dumped|status=6/ABRT)' >/dev/null", timeout=60)
        box.succeed("systemctl start frr.service k3s.service")
        # a real container log line: the CRI prefix, then the panic
        box.succeed("mkdir -p /var/log/pods/kube-system_cilium-abcde_1/cilium-agent && echo '2026-12-05T10:00:00.000000000Z stderr F panic: runtime error: invalid memory address' > /var/log/pods/kube-system_cilium-abcde_1/cilium-agent/0.log")
        # Cilium 1.20's own fatal line (slog, lower case; probe-xdp run 2)
        box.succeed("echo '2026-12-07T14:35:20.792528481Z stderr F time=2026-12-07T14:35:20.792528481Z level=fatal msg=\"Failed to compile XDP program\" module=agent.datapath.loader' >> /var/log/pods/kube-system_cilium-abcde_1/cilium-agent/0.log")
        # an FRR daemon that dumped core: only systemd-coredump says so
        box.succeed("echo 'Process 4242 (bgpd) of user 92 dumped core.' | systemd-cat -t systemd-coredump")
        box.wait_until_succeeds("journalctl -b --no-pager -o cat -t systemd-coredump | grep '(bgpd) of user' >/dev/null", timeout=60)
        box.wait_until_succeeds("journalctl -b --no-pager -o cat -u k3s.service | grep '^panic: ' >/dev/null", timeout=60)
        box.wait_until_succeeds("journalctl -b --no-pager -o cat -u frr.service | grep 'Received signal 11' >/dev/null", timeout=60)
        found = daemon_aborts(box)
        print(f"KERNEL found: {found}")
        for needle in ["abort-me", "assertion (!connection->t_read) failed", "Received signal 11", "Unknown flag --disable-apiserver-lb", "panic: send on closed channel", "panic: runtime error", "Failed to compile XDP program", "(bgpd) of user 92 dumped core"]:
            assert any(needle in line for line in found), f"the suite end does not see {needle!r}: {found}"
        must_fail("a suite with daemon aborts", lambda: suite_end("suite-kernel", [box]), "a daemon aborted during the run")
        # D16: a machine read right before it is stopped; the suite end
        # judges those lines even when it cannot read the machine any more
        scan_before_stop(box)
        assert set(found) <= set(_SUITE_STOPPED.get("box", [])), _SUITE_STOPPED
        must_fail("aborts read before a stop, the machine gone", lambda: suite_end("suite-kernel", []), "box (before it was stopped)")
        # the same lines, expected: this suite made them
        expect_daemon_abort(r"abort-me\.service")
        expect_daemon_abort(r"bgp_connect_timer\(\): assertion")
        expect_daemon_abort(r"Received signal 11 at")
        expect_daemon_abort(r"Unknown flag --disable-apiserver-lb")
        expect_daemon_abort(r"panic: send on closed channel")
        expect_daemon_abort(r"panic: runtime error")
        expect_daemon_abort(r"level=fatal msg=\"Failed to compile XDP program")
        expect_daemon_abort(r"\(bgpd\) of user 92 dumped core")
        assert daemon_aborts(box) == [], daemon_aborts(box)
        # the lines read before the stop are expected now too: the suite
        # end of this suite passes over them
        suite_end("suite-kernel", [])

    with subtest("verdicts that are never judged fail the suite end"):
        verdict("Z14 collected", True)
        must_fail("unjudged verdicts", lambda: suite_end("suite-kernel", [box]), "never judged")
        control("Z14 works", True)
        hostile_finish()
        # a partial run (VM_PHASES) is lenient here: what did not run is no finding
        if not _SUITE_STATE["partial"]:
            must_fail("a hostile suite that judged nothing", lambda: (_SUITE_STATE.update(judged=0), suite_end("some-hostile", [box])), "judged no verdict")
            _SUITE_STATE["judged"] = 1

    print("SUITE_KERNEL_OK")
  '';
}
