# Testing

Misconfiguration fails at evaluation where possible and is VM-proven where
it cannot be. Tests cover the Bootstrap and Data-plane contracts only.


## Current phase: best design first

Decided by the owner on 2026-11-27 (SPEC.md round 61). It holds until the
design is frozen for the 0.1.x release.

- No one consumes these services yet, and no machine runs them.
- So the suites prove behaviour. They are not regression protection yet.
- A better design may change or remove a suite, a fixture, a counter name
  or a rendered string. Amend the spec first, build the design, then make
  the suites prove its behaviour.
- The safety behaviour stays. Replace a check only with an equal or
  stronger behaviour check.
- Hostile-actor suites put an attacker VM beside the system. They are
  extended, never weakened.

## Seams and rules

- Pure renderer nix-unit tests, including kubenix determinism.
- Throwaway clans through `clanLib.clan` for the inventory boundary.
- Hermetic clan VM suites, declared per service in `clanTests.<suite>` and
  exposed as `legacyPackages.<system>.vmTests` by the org runner (org-pkgs
  `flakeModules.vmTests`). VM suites never enter `checks` or CI; `checks`
  stays a lightweight static gate.
- **Where suites live.** Each service registers its suites in its
  `flake-module.nix` (the count is in `specs/testing.md` §1; `vm-test
  --list` prints them); `flake-parts/clan-tests.nix` wraps each in
  clan-core's `clanTest` and hands it to `vmTests.tests`. k3s and RKE2
  suites that test one contract share a body in
  `lib/kube-cluster/tests/vm/<suite>.nix`; the files under
  `services/{k3s,rke2}/tests/vm/` are thin
  wrappers that pass `distro`, and every distro difference is an explicit
  branch in the shared body.
- **Running suites,** on the remote builder (euc-hel-0):
  - `vm-test --list` lists the suites.
  - `vm-test --check <suite>` checks that a suite evaluates and fits the
    resource limits without booting it; `vm-test --check` checks every
    suite, one Nix process per suite (about 3 GB each).
  - `vm-test <suite> --remote --quiet` runs one suite, keeps the full log
    in `build.log` and prints only the run summary;
    `vm-test --summary <suite>` prints the last summary again without
    building.
  - `vm-test --all --remote --rebuild --quiet` runs every suite. Suites
    run side by side, largest first, as long as their VMs fit the
    `vmTests.parallel` budget (the vCPUs and memory of all running VMs);
    a suite larger than the budget runs alone. A suite that failed while
    others ran beside it is rerun alone: passing then is `PASS(!)`, a pass
    with a warning that the suite is timing-sensitive under load (its first
    log is `build-under-load.log`). The run ends with one line per suite
    (`PASS`, `PASS(!)`, `CACHED` or `FAIL`) and exits non-zero on any
    `FAIL`.
  - `--serial` (with `--all`) runs one suite at a time.
  - `--rebuild` boots a suite whose result is already in the store. It
    builds a fresh copy of the test, so it works with `--remote` and
    `--all`. Without it, such a suite reports `CACHED`: nothing booted, so
    it is not a pass of this run.
- **Results and logs.** Sandboxed runs are authoritative: a suite passes
  when its build exits 0. Driver and interactive modes (`--driver`,
  `--interactive`) are for debugging only, and every fix found that way is
  re-proven with a sandboxed run. Every run ends with a summary (the
  subtests started, `!!!` failures, first build errors such as the
  test-script linter). Each suite writes `.vm-tests/<suite>/build.log`,
  `summary.txt` and `result.txt` (gitignored); read the summary before the
  full log.
- **Subtests and markers.** Test scripts group their steps in
  `with subtest("...")` phases, so the summary names the phase that failed.
  Every suite still prints one final `<SUITE>_OK` (suite name upper-cased,
  `-` → `_`) as the last statement of its `testScript`, after every
  assertion, and intermediate markers remain. They are for readers; the
  runner does not check them.
- **Running some phases.** While fixing a failure, boot the suite with
  only the phases you need:

  ```bash
  VM_PHASES='rogue DHCP|guest' vm-test netif-hostile --remote --rebuild --quiet
  ```

  `VM_PHASES` holds `|`-separated words. Only the subtests whose name
  contains one of them run; every other `with subtest(...)` body is
  skipped and logged as `PHASE SKIPPED (VM_PHASES)`. Code outside
  subtests (boot, helpers, the final marker) always runs, so name the
  phases a later phase depends on too. The switch works for every suite
  (`flake-parts/clan-tests.nix` puts a filter in front of the test
  script). It is read only by an impure evaluation, so it needs
  `--rebuild`; unset, the suite derivation is unchanged. A phase-only
  run proves the phase, not the suite: the runner records it as
  `PARTIAL`, never as a pass, and `vm-test --all` exits non-zero with
  one. Run the whole suite once at the end. A skipped body does not run
  at all, also when it holds a `try:` or a `finally:`; write the body
  on the lines after its `with`. The kernel does not fail a partial run
  on what a skipped phase holds (no verdict, a verdict whose control is
  in a skipped phase); a gap, a failed fact or a dead control still
  fails.
- **Soft checks.** Checks that do not depend on each other collect their
  failures and fail once at the end, so one run shows every broken
  check: `with soft_checks("label") as check:` then
  `check(ok, "what", detail)` (`tests/suite-lib.nix`). A block in
  which no check ran fails.
- **Verdicts, controls and facts.** One kernel for every suite, at the
  top of every test script (no import): `verdict(key, safe)` for "this
  cannot happen", `control(key, worked)` for its positive control (the
  same path works for the actor that is allowed), `fact(key, ok)` for
  "this works". `hostile_finish()` judges them: zero verdicts, a gap, a
  failed fact, a control that did not work and a verdict without a
  control all fail. A key starts with its id (`K05`, `K01/K02`,
  `F05..F07`); `tests/contract.nix` maps each id to a clause of the
  contract, and `checks.contract` reads the suite files against it
  without a boot.
- **The suite end.** Every suite ends with a check that no daemon
  aborted on a machine that is up (a core dump, an FRR assertion, a
  distro `Unknown flag`, a Cilium panic or `level=fatal` line). A suite
  that aborts a daemon on purpose says so first:
  `expect_daemon_abort(r"<pattern>")`. The suite end cannot read a
  machine that is down or a boot that is gone, so a suite calls
  `scan_before_stop(machine)` right before every `shutdown()` or
  `crash()`. Keep a hard `assert` where a later step needs the state
  that a check proves.
- **Poll, then judge.** No fixed sleep before a negative verdict: wait
  for the positive side (the UPDATE received, the other Services
  addressed), then judge once.
- **Families.** A verdict covers both address families where its
  clause promises both; a verdict of one family names it in its key.
- **Pipes.** Test scripts read whole streams: `cmd | grep PAT >/dev/null`,
  never `grep -q`, whose early exit kills the writer with SIGPIPE under the
  driver's `pipefail`.
- **Resource limits,** owner-approved for euc-hel-0 because RKE2 nodes need
  at least 4 GiB and 2 vCPUs and planned topologies are larger:

  | Limit | Value |
  |---|---|
  | Per suite | 96 GiB and 36 vCPUs |
  | Per VM | 16 GiB and 8 vCPUs |
  | Suite timeout (`vmTests.globalTimeout`) | 45 minutes |
  | `--all` budget (`vmTests.parallel`) | 24 vCPUs and 96 GiB |

- Artifact source/hash/render and publish-freshness gates.
- Offline execution, dual-stack in every boot test, round trips and failure
  behavior, negative assertions, operational postconditions, and fail-fast
  diagnostics. Eval fixtures are deterministic; VM allocations are generated
  fresh and printed at suite startup for diagnosis.

go-httpbin is the standard airgapped HTTP workload. Minimal local
artifacts are mandatory.

## Vars fixtures and VM generation

Eval tests use readable public values committed as plain `value` files under
`services/<svc>/tests/fixtures/vars/per-machine/<machine>/<generator>/<file>/`
and `services/<svc>/tests/fixtures/vars/shared/<generator>/<file>/`. Expected
addresses, ASNs, ports, transfer prefixes, and reserved-port strings come from
those fixtures, never from recomputed name hashes. D64 allocation tests cover
missing vars, collisions and explicit overrides.

The locked clan-core `clanTest` module uses its Nix vars executor for VM
suites. It runs shared generators first and per-machine generators afterward,
encrypts test secrets with the harness's fixed test recipient, and merges the
result into a temporary directory. `clan.varsDirectory` and each node's
`clan.core.settings.directory` point at that merged directory, so
`getPublicValue` reads the newly generated values. The merge removes the
source suite's `vars/` tree and replaces it with generated vars. Test vars
are therefore generated during evaluation, and `vm-test <suite>` is all a
suite needs: there is no `update-vars` step. Do not run one and do not commit VM
allocation files or obsolete public-key fixtures. Each run draws fresh
values.

## Proving a test refactor faithful

A change to how suites are written (subtest phases, shared k3s/RKE2
bodies, `grep` rewrites) must not change what they test. Prove it before
booting anything:

```bash
nix run .#suite-snapshot -- /tmp/base            # before editing (or in a worktree of main)
# ... edit, git add ...
nix run .#suite-snapshot -- /tmp/after --pin /tmp/base
nix run .#suite-compare -- /tmp/base /tmp/after   # exit 0: every suite faithful
```

- `suite-snapshot` records, per suite, every node's system derivation,
  the rendered test script and the `clan.directory` store path, four
  suites at a time (about 3 GB of evaluation each).
- `--pin BASE` evaluates with each suite's `clan.directory` forced to the
  baseline copy (`VM_SUITE_DIR`, impure, set in
  `flake-parts/clan-tests.nix`). `clan.directory = ./.` copies the whole
  test directory into every node closure, so without the pin any edit in
  that directory changes every node.
- `suite-compare` requires equal node derivations and equal test scripts
  once `with subtest(...)` lines (and the indent under them) and
  `| grep -<flags>q PAT` → `| grep -<flags> PAT >/dev/null` rewrites are
  normalized away. Anything else is printed for review and fails.

Then run the changed suites (`vm-test --all --remote --rebuild`).

## Current suites

The list with what each suite proves is
[`specs/testing.md`](https://github.com/external-systems/clanServices/blob/main/specs/testing.md)
§4; `vm-test --list` prints the names.

- **Every cluster suite runs on the tailnet** (D300). A small machine runs
  Headscale, and each node joins it with a key, as a real one does
  (`lib/kube-cluster/tests/vm/tailnet-base.nix`). No address of a node is
  known before it joined.
- **k3s and RKE2** share one body per suite: `-single`, `-decider`,
  `-guards`, `-cilium-upgrade`, and the `-tailnet-…` suites.
- **What attacks a cluster:** `-guards` for a pod, a user and an admin;
  `-tailnet-hostile`, `-tailnet-entry-hostile` and
  `-tailnet-entry-node-hostile` for the network.
- **Public addresses:** `-tailnet-entry`, `-tailnet-entry-node`,
  `k3s-tailnet-floating-ip`.
- **Workers made from an image:** `-tailnet-elastic`,
  `-tailnet-elastic-image`.
- **Host services:** `headscale` and its variants, `monitoring-tailnet`,
  the `ingress-…` suites, `mdmesh`, `odoo`, `odoo-single`, `attic`,
  `remote-builder`, `host-tuning`.
- **A machine's network:** the `netif-…` suites, `router`, `gateway-wan`.

Not booted by any suite: a ClusterMesh between two clusters, `ingress` in
front of a cluster, PKI rotation, the CIS profile of RKE2.

The status of every promise is in `specs/data-plane-contract.md`.
