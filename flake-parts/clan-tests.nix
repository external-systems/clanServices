# Clan service VM suites on the org runner (org-pkgs flakeModules.vmTests).
# Each service's flake-module.nix registers its suites in `clanTests`;
# this module wraps every one in clan-core's clanTest (inventory, vars,
# the clan-core module argument) and hands it to vmTests.tests, so they
# land in legacyPackages.<system>.vmTests and run with `vm-test`.
{
  config,
  inputs,
  lib,
  ...
}: let
  # Skip-to-phase switch (reference/testing.md, "Running some phases"):
  # `VM_PHASES='H16|DHCP' vm-test <suite> --remote --rebuild` runs only
  # the subtests whose name contains one of the `|`-separated words; the
  # code outside subtests (boot, helpers, the final marker) still runs.
  # Impure evaluation only (`--rebuild`); a pure evaluation reads "" and
  # leaves every suite derivation unchanged. Such a run is PARTIAL, never
  # a pass (DP-T3): the runner reads the `PHASE SKIPPED (` lines.
  #
  # How a body is skipped: a line monitor raises on every line the body
  # tries to run, and the `with` block swallows it. Raising on EVERY line
  # (not once) keeps a `try:`, an `except:` or a `finally:` in the body
  # from running. Two lines are let through: the `with` line itself (its
  # exit code runs on that line) and the line of a `try:` (a NOP outside
  # the block's exception range: a raise there would escape). So a
  # subtest's body starts on the line after its `with`.
  phases = builtins.getEnv "VM_PHASES";
  phaseFilter = ''
    import contextlib as _phase_contextlib
    import dis as _phase_dis
    import sys as _phase_sys
    from typing import Any as _PhaseAny
    from typing import Generator as _PhaseGenerator

    _PHASES = [word for word in ${builtins.toJSON phases}.split("|") if word]
    _PHASE_COUNT = {"ran": 0, "skipped": 0}
    _PHASE_SKIPPING: list[tuple[_PhaseAny, int]] = []
    _PHASE_NOP = _phase_dis.opmap["NOP"]
    _PHASE_TOOL = _phase_sys.monitoring.PROFILER_ID
    _phase_subtest = subtest


    class _PhaseSkipped(BaseException):
        pass


    def _phase_on_line(code: _PhaseAny, line: int) -> None:
        if not _PHASE_SKIPPING:
            return
        frame: _PhaseAny = _phase_sys._getframe(1)
        if frame is not _PHASE_SKIPPING[-1][0] or line == _PHASE_SKIPPING[-1][1]:
            return
        if frame.f_code.co_code[frame.f_lasti] == _PHASE_NOP:
            return
        raise _PhaseSkipped()


    _phase_sys.monitoring.use_tool_id(_PHASE_TOOL, "vm-phases")
    _phase_sys.monitoring.register_callback(_PHASE_TOOL, _phase_sys.monitoring.events.LINE, _phase_on_line)


    @_phase_contextlib.contextmanager
    def _phase_filtered_subtest(name: str) -> _PhaseGenerator[None]:
        if any(word in name for word in _PHASES):
            _PHASE_COUNT["ran"] += 1
            with _phase_subtest(name):
                yield
            return
        _PHASE_COUNT["skipped"] += 1
        print(f"PHASE SKIPPED (VM_PHASES): {name}")
        frame: _PhaseAny = _phase_sys._getframe(1)
        while frame.f_code.co_filename == _phase_contextlib.__file__:
            frame = frame.f_back
        _PHASE_SKIPPING.append((frame, frame.f_lineno))
        _phase_sys.monitoring.set_local_events(_PHASE_TOOL, frame.f_code, _phase_sys.monitoring.events.LINE)
        try:
            yield
        except _PhaseSkipped:
            pass
        finally:
            _PHASE_SKIPPING.pop()
            if not any(other.f_code is frame.f_code for other, _ in _PHASE_SKIPPING):
                _phase_sys.monitoring.set_local_events(_PHASE_TOOL, frame.f_code, 0)


    subtest = _phase_filtered_subtest  # type: ignore
    print(f"VM_PHASES: only the subtests that name one of {_PHASES}")
  '';
  # The helpers and the verdict kernel, at the top of every suite. Under
  # VM_PHASES the kernel knows the run is partial: a judgement of zero
  # verdicts is then no failure of its own.
  suiteLib =
    import ../tests/suite-lib.nix
    + lib.optionalString (phases != "") "\n_SUITE_STATE[\"partial\"] = True\n";
  # The last statement of every suite (DP-T7; tests/suite-lib.nix).
  suiteEnd = name:
    ''
      suite_end(${builtins.toJSON name}, machines)
    ''
    + lib.optionalString (phases != "") ''
      print(f"VM_PHASES_PARTIAL {_PHASE_COUNT['ran']}/{_PHASE_COUNT['ran'] + _PHASE_COUNT['skipped']} subtests ran: not a pass of the suite")
    '';
in {
  options.clanTests = lib.mkOption {
    type = lib.types.attrsOf lib.types.deferredModule;
    default = {};
    description = ''
      Clan VM suites by name: clanTest modules (`clan`, `nodes`,
      `testScript`) that become `vmTests.tests.<name>`.
    '';
  };

  # The self-test of the verdict kernel and the suite end (DP-T2, DP-T7).
  config.clanTests.suite-kernel = ../tests/suite-kernel.nix;

  config.vmTests = {
    # No vm-tests/ directory: every suite lives next to its service.
    dir = null;

    tests =
      lib.mapAttrs (name: test: {
        imports = [
          inputs.clan-core.modules.nixosTest.clanTest
          test
          {
            testScript = lib.mkMerge [
              (lib.mkIf (phases != "") (lib.mkOrder 400 phaseFilter))
              (lib.mkBefore suiteLib)
              (lib.mkAfter (suiteEnd name))
            ];
          }
        ];
        defaults._module.args.clan-core = inputs.clan-core;
        # suite-snapshot --pin: evaluate against a baseline copy of the
        # test directory (impure only; pure evaluation reads "").
        clan.directory = lib.mkIf (builtins.getEnv "VM_SUITE_DIR" != "") (
          lib.mkForce (builtins.storePath (builtins.getEnv "VM_SUITE_DIR"))
        );
      })
      config.clanTests;

    # Topology suites boot whole clusters (two meshed clusters plus
    # external peers), and RKE2 nodes need at least 4 GiB and 2 vCPUs
    # (more to run at a usable speed), so this repo's caps are above the
    # org defaults and leave room for larger topologies. Approved by the
    # owner, sized for euc-hel-0 (128 GiB, 36 threads).
    limits = {
      totalMemorySize = 96 * 1024;
      totalCores = 36;
    };

    # `vm-test --all --remote` runs suites side by side within this
    # budget, below euc-hel-0's 36 threads and 128 GiB so the host keeps
    # headroom and suites do not slow each other into timeouts
    # (owner-approved). A suite that fails alongside others is rerun
    # alone; passing then is a pass with a warning.
    parallel = {
      cores = 24;
      memorySize = 96 * 1024;
      # A cluster suite evaluates up to five machines: about 3 GiB, and
      # more with the driver's build closure. `vm-test --all` once ran a
      # 32 GiB workstation out of memory with the default (4 GiB each).
      evalMemory = 6144;
    };
    # A suite that hangs is stopped after 45 minutes. The longest suite
    # took 20 minutes beside others on euc-hel-0 (rke2-single and a
    # since-removed tunnel suite) and under 10 alone.
    globalTimeout = 45 * 60;

    # Evaluating every node of the multi-machine suites takes minutes and
    # gigabytes, too much for CI. Run the same checks with
    # `vm-test --check` before VM runs.
    flakeChecks.enable = false;
  };
}
