# Shared helpers and the verdict kernel for VM test scripts
# (specs/testing.md §2 and §3). A Python snippet.
# flake-parts/clan-tests.nix puts it at the top of EVERY suite: a suite
# never imports it.
#
#   observe(label, machine, cmd)      run, print a FINDING block, never fail
#   print_versions(machine, [...])    VERSION lines: ties a regression to a bump
#   seconds_until(machine, cmd, ...)  how long until a command succeeds
#   holds_for(machine, cmd, seconds)  a command keeps succeeding for a stated time
#   state_dump_on_failure([...])      `with` block: dump network state, then re-raise
#   drops(machine, table, comment)    packets counted by the rules of one nft
#                                     table whose comment matches
#   soft_checks(label)                `with` block yielding `check(ok, what,
#                                     detail)`: collects every failed check
#                                     and fails at the end with the full list;
#                                     a block in which no check ran fails
#
# The verdict kernel (DP-T2): ONE implementation for every suite.
#
#   verdict(key, safe, detail)        a "cannot" proof: `safe` is True when
#                                     the system refused. Collected.
#   control(key, worked, detail)      the positive control of one or more
#                                     verdicts: the same path works for the
#                                     actor that is allowed. Collected.
#   fact(key, ok, detail)             a "can" proof that needs no control.
#   hostile_finish(pending=[...])     judge them all; the suite's last step
#                                     before its marker.
#
# A key starts with its ids: "K05 ...", "K01/K02 ...", "F05..F07 ...",
# "H09-H12 ...". An id is letters, digits, then an optional lower-case
# variant ("K05o"). A control covers a verdict when they share an id
# without its variant: control "K05 ..." covers verdicts K05, K05o, K05d.
# `tests/contract.nix` maps every id to a clause of the contract, and
# `checks.contract` reads the suite files against it without booting.
#
# hostile_finish fails on: zero verdicts, a gap, a failed fact, a control
# that did not work, a verdict with no control (unless its id is in
# `pending`, the controls still owed by `tests/contract.nix`), and a
# pending id that has a control (remove it from the list). A partial run
# (VM_PHASES) does not fail on what a skipped phase would have given:
# zero verdicts, an owed id that did not run, a verdict whose control
# lives in a skipped phase.
#
# The suite end (DP-T7, added to every suite by clan-tests.nix):
#
#   suite_end(suite)                  fails when verdicts were collected and
#                                     never judged, when a suite named
#                                     "hostile" judged nothing, and when a
#                                     daemon aborted on a machine that is up
#                                     (a core dump, an FRR assertion, a
#                                     distro "Unknown flag", a Cilium panic
#                                     or fatal line).
#   expect_daemon_abort(pattern)      a suite that aborts a daemon on purpose
#                                     names the journal lines it expects.
#   scan_before_stop(machine)         call it right before `shutdown()` or
#                                     `crash()`: the suite end cannot read a
#                                     machine that is down, nor a boot that
#                                     is gone, so this reads it now and the
#                                     suite end judges what it found.
#
# A suite asserts facts with `assert`, `succeed`, `fail` and the
# `wait_until_*` calls. `observe` is context for the reader of a log.
''
  import contextlib as _suite_contextlib
  import re as _suite_re
  import shlex as _suite_shlex
  import time as _suite_time


  def observe(label, machine, cmd):
      status, out = machine.execute(cmd + " 2>&1")
      print(f"FINDING {label}: rc={status}\n{out.rstrip()}")
      return status, out.strip()


  _SUITE_VERSIONS = {
      "kernel": "uname -r",
      "ifstate": "ifstatecli --version",
      "dhcpcd": "dhcpcd --version | head -n1",
      "jool": "modinfo -F version jool",
      "frr": "vtysh -c 'show version' | head -n1",
      "cilium": "kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg version | head -n1",
      "wireguard": "wg --version",
      "nftables": "nft --version",
      "coredns": "coredns -version | head -n1",
      "corerad": "journalctl -b -u corerad --no-pager | grep -o 'CoreRAD v[0-9.]*' | head -n1",
      "kea": "kea-dhcp4 -v",
      "k3s": "k3s --version | head -n1",
      "rke2": "rke2 --version | head -n1",
  }


  def print_versions(machine, names):
      """One VERSION line per component that the machine has."""
      for name in names:
          status, out = machine.execute(f"({_SUITE_VERSIONS[name]}) 2>&1")
          version = out.strip().replace("\n", " ") if status == 0 and out.strip() else "not found"
          print(f"VERSION {machine.name} {name}: {version}")


  def seconds_until(machine, cmd, limit=120, wanted=None, interval=0.5):
      """Seconds until `cmd` succeeds (and prints `wanted`), or None."""
      started = _suite_time.time()
      while _suite_time.time() - started < limit:
          status, out = machine.execute(cmd + " 2>/dev/null")
          if status == 0 and (wanted is None or wanted in out):
              return round(_suite_time.time() - started, 1)
          _suite_time.sleep(interval)
      return None


  def holds_for(machine, cmd, seconds, interval=1.0):
      """`cmd` must succeed on every check during `seconds`: proves that
      something does not happen. Say the time in the subtest name."""
      started = _suite_time.time()
      while _suite_time.time() - started < seconds:
          machine.succeed(cmd)
          _suite_time.sleep(interval)


  def drops(machine, table, comment):
      """Packets counted by every rule of the nft table `table` (for
      example "inet routed-fabric-fleet") whose line has `comment`. Find a
      rule by its comment, never by a set or chain name. Counters reset
      when the table reloads: read before and after an attack with no
      deploy between."""
      rules = machine.succeed(f"nft list table {table}")
      lines = [line for line in rules.splitlines() if comment in line and "counter packets" in line]
      assert lines, f"no rule with comment {comment!r} in {table} on {machine.name}"
      return sum(int(line.split("counter packets ")[1].split()[0]) for line in lines)


  _SUITE_DUMP = [
      "systemctl --failed --no-pager",
      "ip -br link",
      "ip -br addr",
      "ip -4 route show table all",
      "ip -6 route show table all",
      "ip -4 rule; ip -6 rule",
      "ip netns list",
      "nft list ruleset",
      "journalctl -b --no-pager -p warning | tail -n 60",
  ]


  @_suite_contextlib.contextmanager
  def state_dump_on_failure(machines, extra=()):
      try:
          yield
      except Exception:
          for machine in machines:
              for cmd in [*_SUITE_DUMP, *extra]:
                  try:
                      status, out = machine.execute(f"({cmd}) 2>&1", timeout=30)
                      print(f"DUMP {machine.name}: {cmd}: rc={status}\n{out.rstrip()}")
                  except Exception as error:  # a dead VM must not hide the failure
                      print(f"DUMP {machine.name}: {cmd}: {error}")
          raise


  @_suite_contextlib.contextmanager
  def soft_checks(label):
      """Independent checks of one phase: each failure is printed at once
      and the block fails at its end with all of them, so one run shows
      every broken check. A block in which no check ran fails too. Keep a
      hard `assert` where a later step needs the state the check proves."""
      failed = []
      count = [0]

      def check(ok, what, detail=""):
          count[0] += 1
          print(f"CHECK {'OK  ' if ok else 'FAIL'} {label}: {what}" + (f" [{detail}]" if detail else ""))
          if not ok:
              failed.append(what)
          return bool(ok)

      yield check
      assert count[0] > 0, f"{label}: no check ran"
      assert not failed, f"{label}: {len(failed)} check(s) failed: {failed}"


  # --- the verdict kernel (DP-T2) ---
  _SUITE_VERDICTS = []
  _SUITE_CONTROLS = []
  _SUITE_FACTS = []
  _SUITE_STATE = {"judged": 0, "partial": False}
  _SUITE_ID = _suite_re.compile(r"^([A-Z]+)([0-9]+)([a-z0-9]*)$")


  def _suite_key_ids(key):
      """The ids a key starts with, without their variants:
      "K05o/K13 x" -> {"K05", "K13"}; "F05..F07 x" -> {"F05", "F06", "F07"}."""
      token = key.split()[0] if key.split() else ""
      ids = set()
      for part in token.split("/"):
          ends = _suite_re.split(r"\.\.|-", part)
          first = _SUITE_ID.match(ends[0])
          assert first, f"key {key!r}: {ends[0]!r} is no id (letters, digits, an optional variant)"
          if len(ends) == 1:
              ids.add(first.group(1) + first.group(2))
              continue
          last = _SUITE_ID.match(ends[1])
          assert len(ends) == 2 and last and last.group(1) == first.group(1), f"key {key!r}: {part!r} is no id range"
          width = len(first.group(2))
          for number in range(int(first.group(2)), int(last.group(2)) + 1):
              ids.add(first.group(1) + str(number).zfill(width))
      return ids


  def verdict(key, safe, detail=""):
      """A "cannot" proof. `safe` is True when the system refused."""
      _suite_key_ids(key)
      _SUITE_VERDICTS.append((key, bool(safe), detail))
      print(f"HOSTILE {'SAFE' if safe else 'GAP '} {key}" + (f": {detail}" if detail else ""))
      return bool(safe)


  def control(key, worked, detail=""):
      """The positive control of the verdicts that share an id with it:
      the same path works where it is allowed, so "nothing arrived" means
      "refused" and not "the probe is broken"."""
      _suite_key_ids(key)
      _SUITE_CONTROLS.append((key, bool(worked), detail))
      print(f"HOSTILE CONTROL {'OK  ' if worked else 'FAIL'} {key}" + (f": {detail}" if detail else ""))
      return bool(worked)


  def fact(key, ok, detail=""):
      """A "can" proof: something allowed works. It needs no control."""
      _suite_key_ids(key)
      _SUITE_FACTS.append((key, bool(ok), detail))
      print(f"FACT {'OK  ' if ok else 'FAIL'} {key}" + (f": {detail}" if detail else ""))
      return bool(ok)


  def hostile_finish(pending=()):
      """Judge every verdict, control and fact collected so far. `pending`
      lists the ids whose control is still owed (tests/contract.nix)."""
      verdicts, controls, facts = list(_SUITE_VERDICTS), list(_SUITE_CONTROLS), list(_SUITE_FACTS)
      _SUITE_VERDICTS.clear()
      _SUITE_CONTROLS.clear()
      _SUITE_FACTS.clear()
      print(f"HOSTILE SUMMARY: {len(verdicts)} verdict(s), {len(controls)} control(s), {len(facts)} fact(s)")
      for key, safe, detail in verdicts:
          print(f"  {'SAFE' if safe else 'GAP '} {key}" + (f" [{detail}]" if not safe and detail else ""))
      for key, worked, detail in controls:
          print(f"  {'CONTROL OK  ' if worked else 'CONTROL FAIL'} {key}" + (f" [{detail}]" if not worked and detail else ""))
      for key, ok, detail in facts:
          print(f"  {'FACT OK  ' if ok else 'FACT FAIL'} {key}" + (f" [{detail}]" if not ok and detail else ""))
      named = set()
      for key, _, _ in controls:
          named |= _suite_key_ids(key)
      owed = set(pending)
      problems = []
      if not verdicts:
          problems.append("zero verdicts ran: the suite proved nothing")
      gaps = [key for key, safe, _ in verdicts if not safe]
      if gaps:
          problems.append(f"{len(gaps)} gap(s): {gaps}")
      broken = [key for key, ok, _ in facts if not ok]
      if broken:
          problems.append(f"{len(broken)} fact(s) failed: {broken}")
      dead = [key for key, worked, _ in controls if not worked]
      if dead:
          problems.append(f"{len(dead)} control(s) did not work, so their verdicts prove nothing: {dead}")
      bare = sorted({key for key, _, _ in verdicts if not (_suite_key_ids(key) & named) and not (_suite_key_ids(key) & owed)})
      if bare:
          problems.append(f"{len(bare)} verdict(s) without a positive control: {bare}")
      stale = sorted(owed & named)
      if stale:
          problems.append(f"id(s) listed as owing a control have one now; remove them from tests/contract.nix: {stale}")
      ran = set()
      for key, _, _ in verdicts:
          ran |= _suite_key_ids(key)
      absent = sorted(owed - ran)
      if absent:
          problems.append(f"id(s) listed as owing a control have no verdict in this run: {absent}")
      _SUITE_STATE["judged"] += len(verdicts)
      if _SUITE_STATE["partial"]:
          # a partial run (VM_PHASES) skipped phases: what did not run is
          # no finding (no verdict, an owed id that did not run, a control
          # that lives in a skipped phase), and the runner records the run
          # as PARTIAL. Gaps, failed facts and dead controls still fail.
          problems = [p for p in problems if not p.startswith(("zero verdicts", "id(s) listed as owing a control have no verdict")) and "without a positive control" not in p]
      assert not problems, "hostile_finish: " + "; ".join(problems)
      print(f"HOSTILE FINISH OK: {len(verdicts)} verdict(s) safe, {len(controls)} control(s) worked, {len(facts)} fact(s) hold, {len(owed)} control(s) owed")


  # --- the suite end (DP-T7) ---
  _SUITE_ABORTS = [
      # systemd: a unit's main process aborted or dumped core
      (r"code=dumped|status=6/ABRT|status=11/SEGV", "journalctl -b --no-pager -o cat -t systemd"),
      # FRR: an assertion of bgpd, zebra, bfdd or staticd, or a daemon
      # that crashed on a signal (watchfrr restarts it: no systemd line)
      (r"assertion .* failed|Received signal [0-9]+ at [0-9]+", "journalctl -b --no-pager -o cat -u frr.service"),
      (r"\((bgpd|zebra|bfdd|staticd|mgmtd|watchfrr)\) of user .* dumped core", "journalctl -b --no-pager -o cat -t systemd-coredump"),
      # the distro logs a config key it does not know and goes on, or
      # panics (a Go panic exits 2: systemd says INVALIDARGUMENT, not ABRT)
      (r"Unknown flag|^panic: |^fatal error: ", "journalctl -b --no-pager -o cat -u k3s.service -u rke2-server.service -u rke2-agent.service"),
      # a Cilium agent or operator that panicked or logged a fatal line
      # (this and the last container); container log lines carry the CRI
      # prefix `<time> stderr F `. Cilium 1.20 logs through slog in lower
      # case: `level=fatal msg="Failed to compile XDP program"` (probe XDP,
      # 2026-12-07)
      (r"(^| std(out|err) [FP] )panic: |level=fatal", "cat /var/log/pods/kube-system_cilium-*/*/*.log"),
  ]
  _SUITE_EXPECTED_ABORTS = []
  # what scan_before_stop read on a machine before the suite stopped it
  _SUITE_STOPPED = {}


  def expect_daemon_abort(pattern):
      """A suite that aborts a daemon on purpose names the lines it expects
      (a regular expression). Every other abort still fails the suite."""
      _SUITE_EXPECTED_ABORTS.append(_suite_re.compile(pattern))


  def daemon_aborts(machine):
      """The journal and container log lines on `machine` that show a
      daemon abort and that the suite did not expect."""
      found = []
      for pattern, cmd in _SUITE_ABORTS:
          _, out = machine.execute(f"({cmd}) 2>/dev/null | grep -E -- {_suite_shlex.quote(pattern)} | head -n 20", timeout=120)
          for line in out.splitlines():
              if line.strip() and not any(expected.search(line) for expected in _SUITE_EXPECTED_ABORTS):
                  found.append(line.strip()[:300])
      return found


  def scan_before_stop(machine):
      """Read `machine` for daemon aborts right before the suite shuts it
      down or crashes it (DP-T7): the suite end reads only machines that
      are up, and only their current boot. What it finds is judged at the
      suite end, beside the expected lines named by then."""
      lines = daemon_aborts(machine)
      print(f"SCAN BEFORE STOP {machine.name}: {len(lines)} daemon abort line(s)")
      if lines:
          _SUITE_STOPPED.setdefault(machine.name, []).extend(lines)


  def suite_end(suite, all_machines):
      """The last statement of every suite, added by clan-tests.nix."""
      assert not (_SUITE_VERDICTS or _SUITE_CONTROLS or _SUITE_FACTS), (
          f"{suite}: {len(_SUITE_VERDICTS)} verdict(s), {len(_SUITE_CONTROLS)} control(s) and "
          f"{len(_SUITE_FACTS)} fact(s) were collected and never judged: call hostile_finish()"
      )
      if "hostile" in suite and not _SUITE_STATE["partial"]:
          assert _SUITE_STATE["judged"] > 0, f"{suite}: a hostile suite judged no verdict"
      aborted = {}
      for name, lines in _SUITE_STOPPED.items():
          # an expectation named after the scan still applies
          lines = [line for line in lines if not any(expected.search(line) for expected in _SUITE_EXPECTED_ABORTS)]
          if lines:
              aborted[f"{name} (before it was stopped)"] = lines
      for machine in all_machines:
          if not (machine.booted and machine.connected):
              print(f"SUITE END {machine.name}: not up, not read")
              continue
          try:
              lines = daemon_aborts(machine)
          except Exception as error:  # a machine the suite cut off on purpose
              print(f"SUITE END {machine.name}: cannot be read: {error}")
              continue
          print(f"SUITE END {machine.name}: {len(lines)} daemon abort line(s)")
          if lines:
              aborted[machine.name] = lines
      assert not aborted, f"{suite}: a daemon aborted during the run: {aborted}"
      print(f"SUITE END OK {suite}: verdicts judged {_SUITE_STATE['judged']}, no daemon abort")
''
