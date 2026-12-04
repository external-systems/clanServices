# Probe round 2: builder-tooling (FINAL)

- Worktree `review-probe2-builder-tooling` at 07b4427 (removed after this
  file; code in `probe2-builder-tooling.patch`).
- VM runs on euc-hel-0: `remote-builder-probe` run 2 (all phases, 971 s),
  run 3 (`VM_PHASES='RB-4|RB-5'`, 335 s); `tooling-probe` three runs
  (full 99 s, broken 34 s, partial 34 s). Run 1 was a probe bug.
- Raw lines: `probe2-builder-tooling-run2.txt`, `-run3.txt`,
  `-tooling-runs.txt`.
- Versions in the VMs: Nix 2.34.9, OpenSSH 10.6.
- Both suites are plain NixOS nodes with `/bin/sh` derivations (offline).
  The real service runs only in the RB-2 phase.

## Part A: remote-builder

### RB-1 trusted keys poison the store: VERIFIED-VM
Evidence (run 2):
- `store info`: trusted builder `Trusted: 1`, untrusted `Trusted: 0`.
- Trusted builder: client alpha forged the output path of an honest
  derivation (`victim-t`, content `EVIL`) in a private store, then
  `nix copy --no-check-sigs --to ssh-ng://nix-ssh@btrust`: rc=0, builder
  holds `EVIL`. Client beta then built the same derivation through the
  builder and received `EVIL`. Control (unplanted derivation): `GOOD`.
- Root-equivalence of a trusted user was not exploited (READ: Nix manual).

Untrusted mode (user not in `trusted-users`), same attack:
- ssh-ng and ssh: `error: cannot add path '/nix/store/...-victim-u'
  because it lacks a signature by a trusted key`. beta receives `GOOD`.

Untrusted matrix (client `--max-jobs 0`):

| Case | untrusted ssh-ng | untrusted ssh:// | trusted (control) |
|---|---|---|---|
| (a) input-addressed, nothing to copy | OK | FAIL (1) | OK |
| (b) input built locally, unsigned | FAIL (2) | FAIL (2) | OK |
| (b2) dep and top built on the builder | OK | FAIL (1) | OK |
| (b3) builder signs; builder forgot the dep; next build | OK (3) | FAIL (1) | OK |
| (c) fixed-output | OK | OK | OK |
| (d0) input in builder's cache, builders-use-substitutes off | FAIL (2) | FAIL (2) | not run |
| (d) same, builders-use-substitutes on | OK | FAIL (1) | not run |
| (e) CA derivation, no inputs (builder advertises `ca-derivations`) | OK | OK | OK |
| (e2) CA derivation with unsigned local input | FAIL (2) | FAIL (2) | OK |

- (1) `error: you are not privileged to build input-addressed derivations`
- (2) `error: cannot add path '...' because it lacks a signature by a
  trusted key`, then `Cannot build ... Reason: builder failed with exit
  code 1`. No fallback with max-jobs 0.
- (3) The client held the dep with the sig `buntrust-1:...`. The log tail
  does not show whether the dep was re-uploaded or rebuilt from the
  derivation closure. Either way the build works.
- (a) in the task ("all inputs from cache.nixos.org") was simulated by
  (d): a signed `file://` cache that the builder trusts. No internet in VMs.
- Without the feature word `ca-derivations` in the builders line a CA
  build is not dispatched ("Failed to find a machine for remote build").

Client signing key in the builder's `trusted-public-keys`:
- Honest use works (signed local input accepted).
- The poison works again: alpha signs the forged path, copy rc=0, beta
  receives `EVIL`. Signing is trust. It removes root-equivalence, not poison.

Trust domains:
- Instances on one server share one store and one daemon. A trusted
  instance poisons every other instance of that machine. A trust domain
  is a builder machine. (A store per instance was NOT probed.)

Recommended design:
1. Default `trust = "untrusted"`: own user per instance, never in
   `trusted-users`; ssh-ng only (ssh:// cannot build).
2. Builder signs what it builds (clan var secret key, in
   `secret-key-files`, own public key trusted). Proven: (b3).
3. `builders-use-substitutes` stays on (proven needed: d0 vs d).
4. `ciKey.enabled = false` by default; CI gets its own instance (best: own
   machine). CI fits untrusted well (fresh store, nothing built locally).
5. `trust = "trusted"` only as a named opt-in, with an assertion: a
   server of a trusted instance serves no other instance.
6. Never put client signing keys in the builder's trusted keys.
- Cost of untrusted, proven by (b): any input the client built itself
  (nixpkgs `preferLocalBuild` items such as `writeText`, or builds made
  while the builder was down) blocks the offload. A client then needs
  `max-jobs = 0` (everything on the builder) or loses those builds.
  Open: owner's choice per client class.

### RB-2 host keys: VERIFIED-VM (and eval)
- Eval, server in two instances: `services.openssh.hostKeys` = two
  `ed25519` entries; nothing else.
- VM, the real service: sshd has only `HostKey .../two-host-key/...` and
  `HostKey .../one-host-key/...`. Client of instance two: OK. Client of
  instance one: `Host key for svc has changed and you have requested
  strict checking. Host key verification failed.`
- Fix HELD: own sshd unit per instance (ports 2201-2204, own host key,
  `HostKeyAlias rb-x` on the client). Four ran beside the machine sshd.
  Machine sshd keeps `ssh_host_rsa_key` and `ssh_host_ed25519_key`.
  Client builds passed through three of them. An instance key on the
  machine sshd: `Permission denied`.
- Side facts: perInstance also duplicates machine-wide lists
  (`binfmt.emulatedSystems`, `system-features` three times).

### RB-3 `UsePAM no`: VERIFIED-VM
- `UsePAM no` + system user without password (shadow `!`): sshd logs
  `User rba not allowed because account is locked`; client:
  `Permission denied (publickey)`. `nix-ssh` is `!` too, so the
  design-gateway §3.10 sketch locks everyone out as written.
- Fixes that HELD: `hashedPassword = "*"` with `UsePAM no` (build OK);
  or `UsePAM yes` with the locked user (build OK; needs
  `/etc/pam.d/sshd`, present here because the machine sshd was on).
- The instance carried and still served builds: `ForceCommand nix-daemon
  --stdio`, `AllowUsers`, `AuthenticationMethods publickey`, `PermitTTY
  no` (`PTY allocation request failed`), `AllowTcpForwarding no` (forward:
  `Connection refused`), no shell command runs.
- `ForceCommand nix-store --serve --write` serves ssh:// builds (trusted
  only, see RB-1). ssh:// against `nix-daemon --stdio`: `error: protocol
  mismatch`.
- Not probed: a machine with `services.openssh.enable = false` (sshd
  user, privilege separation dir).

### RB-4 resource bound: VERIFIED-VM
- Client builds run as `nixbld1` in `/system.slice/nix-daemon.service`.
  Unit today: no CPUWeight, no IOWeight, `MemoryMax=infinity`,
  `OOMPolicy=continue`, `Delegate=yes`.
- 2-thread job in its own unit, 2-core builder: idle 4.8 s; beside a
  client build of 6 busy processes 10.1 s; with `CPUWeight=5` on
  nix-daemon.service 5.2 s; plus `CPUQuota=50%` 5.0 s. Fix HELD.
- `MemoryMax=300M`, `MemorySwapMax=0`: the hog build ends `builder failed
  due to signal 9 (Killed)`; kernel `oom-kill:constraint=CONSTRAINT_MEMCG
  ... oom_memcg=/system.slice/nix-daemon.service`; daemon, socket, sshd
  stay active; the next build works. Fix HELD.
- The bound is per daemon, so it also covers the machine's own builds.
  A bound per instance needs a daemon per instance (not probed).
- IOWeight not probed. `max-jobs`/`cores`: READ only (server `auto`/`0`,
  client `maxJobs = 16` each; 5 clients can ask 80 jobs).
- Artefact, no fact: "2 processes left" (`pgrep -f` matched itself).
- In test VMs any OOM kill panics (`vm.panic_on_oom`): a suite must set
  it to 0 on the builder node.

### RB-5 emulated systems with `kvm`: VERIFIED-VM (partly)
- Builder: `/dev/kvm` present, binfmt `aarch64-linux`.
- Today's advert (one line, both systems, `kvm`): an aarch64 derivation
  that requires `kvm` is dispatched and starts under qemu-user. Proof it
  ran emulated: the aarch64 busybox answered `aarch64-sh: applet not
  found` (my builder name was wrong, exit 1).
- Fix HELD: two builder lines, the emulated one without `kvm`. The same
  derivation is refused before dispatch: `Failed to find a machine for
  remote build ... ([aarch64-linux], 2, [benchmark, big-parallel], [])`.
  Control: x86_64 + `kvm` builds (`x86`).
- Not shown: what the sandbox holds (`/dev/kvm`). The plain aarch64
  control hit the same probe bug.
- Server side cannot fix it: `system-features` is one list per daemon.
  The client's `buildMachines` must be split per system class.

### RB-6 (new): service settings without `mkDefault`
- The service in a clanTest fails to evaluate: `The option
  nodes.svc.nix.settings.min-free has conflicting definition values`
  (clanTest 0 vs `default.nix:160`). Same for `max-free`, `max-jobs`,
  `cores` against any consumer. This is why no VM suite exists.

### Home wiring and home-side changes (READ-ONLY, home at 77e6e21)
Today: `inventory.nix:103-113`, one instance `remote-builder`, server
euc-hel-0 (`settings.address` only), `client.tags.pc` = nixos,
kamrui-h1, ghost, hp-notebook, beelink. Defaults apply: trusted, CI key
on, `kvm` for both systems. Vars: `remote-builder-host-key` (euc-hel-0),
`remote-builder-client` per pc, shared `remote-builder-ci`. Docs:
`documentation/docs/fleet/remote-builder.md`.

| Redesign step | Home change |
|---|---|
| Own sshd, own port | Bump input. New `port` reaches clients through the service. Open the port on euc-hel-0's firewall if the service does not. Redeploy server first, then the pcs. Docs: CI URL gets the port and `HostKeyAlias`. |
| Host key no longer on machine sshd | euc-hel-0's machine sshd gets default host keys back: its key changes for everyone who pinned the clan key (`clan` deploy known_hosts, the owner's `~/.ssh/known_hosts`). Check how home pins euc-hel-0 for deploys before the switch. |
| CI key off by default | Decide: drop CI use, or add `ci` instance with `ciKey.enabled = true`. If dropped, delete `vars/shared/remote-builder-ci` and the secret in CI. |
| Untrusted default | Either `trust = "trusted"` for the pc instance (keeps today's behaviour, named), or untrusted: `clan vars generate euc-hel-0` (builder signing key), and decide `max-jobs = 0` per pc. VM tests from pcs (`vm-test --remote`) build everything remotely already. |
| Split advert | None in inventory if the service derives it; else set features per system. |
| Slice | Set weights/limits on euc-hel-0 (128 GiB, 36 threads). |
| Renamed generators (if per-machine key) | `clan vars generate` again; old var dirs deleted. |

## Part B: tooling

### TOOL-5 coverage: VERIFIED (eval + nix-unit run)
- Filter of `coverage.nix:19` on `{ empty = {}; junk = { a = 1; }; }`:
  `untested = []`.
- nix-unit on `{ svc = { tset_typo = {...}; group.tst_other = {...}; };
  empty = {}; }`: `0/0 successful`, rc 0. Control `svc.test_real` (wrong
  value): `0/1 successful`, `Tests failed`.
- Fix proven by eval: count leaves named `test*`; list leaves with
  `expr`+`expected` and another name. Fixture: counts `{empty=0; svc=0;
  good=1}`, mistyped = both names. Real flake: k3s 92, kube-cluster 105,
  modes 15, nat-gateway 34, netif 127, remote-builder 10, rke2 90,
  routed-fabric 112, router 31. Fail on count 0 or any mistyped leaf.
  Not wired into `checks.coverage` in the worktree.

### TOOL-1 partial run recorded as pass: VERIFIED-VM
- `tooling-probe` with a phase broken on purpose: full run `failed 34`.
  Same code with `VM_PHASES=alpha`: `passed 34`, `vm-test: tooling-probe
  passed (34s)`, three `PHASE SKIPPED` lines in the log, none in the summary.
- Also `remote-builder-probe` run 3: six phases skipped, `passed 335`.
- `--resume` compares the test drv; a `VM_PHASES` drv differs, so
  `--resume` does not reuse it (READ, `vm-tests.nix:603-606`).
- Design of `PARTIAL`:
  - clanServices `flake-parts/clan-tests.nix:62-63`: keep the
    `PHASE SKIPPED (VM_PHASES): <name>` lines; print a last line
    `VM_PHASES_PARTIAL <ran>/<total>`; make the final `<SUITE>_OK`
    marker impossible to print (the filter can raise at the end, or the
    runner ignores it).
  - pkgs `flakeModules/vm-tests.nix`: `run_build` (460-466) sets
    `result=partial` when the log has `PHASE SKIPPED (` (generic: any
    repo) or `VM_PHASES` is set; `summarize` (near 400) lists skipped
    phases; 477 writes `partial`; 483-491 and 656-660 print `PARTIAL`
    (not a pass, exit 0 only for a single-suite run); 603 `--resume`
    never accepts `partial`; usage text 343-346; the runner self-test
    `vm-test-runner-test.sh` gets a PARTIAL case.
  - Not prototyped in pkgs (read-only there).

### TOOL-4 positive controls: VERIFIED-VM (kernel), READ-ONLY (inventory)
- Seven copies of `verdict`, five of `control`:
  `lib/kube-cluster/tests/vm/hostile.nix:313,318`;
  `services/netif/tests/vm/hostile.nix:247,252`; `netif/.../guard.nix:198,203`;
  `router/.../hostile.nix:330,335`; `routed-fabric/.../hostile.nix:198,230`;
  `routed-fabric/.../transit.nix:169` (no control; T00..T08);
  `nat-gateway/tests/vm/default.nix:1316` (no control; N01..N17, with a
  hand `assert crossings >= 1` in some phases).
- In every copy a verdict and its control are two free calls with free
  text keys. Nothing fails when a verdict has no control.
- Kernel prototype in `tests/suite-lib.nix` (`hostile_verdict(key,
  attack, control)`, `hostile_finish(expected=None)`), run in
  `tooling-probe`: passes a controlled verdict; fails on zero verdicts,
  no control, a control that cannot work, a control that raises, a gap,
  an id no clause names, a clause without a verdict. Exact lines in
  `-tooling-runs.txt`.
- Not done: porting a real hostile suite to it. Controls that need
  setup and teardown (kube's `without_outside_policy`) fit as the
  `control` callable; group controls ("K14..K16") need one call per id
  or a `group` argument.

### TOOL-7 zero checks pass: VERIFIED-VM
- Real helpers: `soft_checks` with no `check()` passed; `holds_for(box,
  "false", 0)` passed (the command never ran).
- Strict variants fail as wanted (`no check ran`; first check before the
  clock) and count checks (`3 checks` in 2 s).

### TOOL-2 / TOOL-3 CI feasibility: MEASURED (this PC, one sample each)
- Cold eval (`--option eval-cache false`) of `vmTestChecks.perTest.<s>`,
  peak RSS of the client process tree: netif-guard 59 s, 6544 MiB;
  k3s-hostile 18 s, 2242 MiB. The check drv itself builds on the builder
  in seconds. Surprise: the light suite costs more (it evaluates several
  generations). Fetcher cache was warm; a CI runner adds input fetches.
- Org CI (`pkgs/.github/workflows/org-ci.yml`): one job `flake-check`,
  `ubuntu-latest`, 90 min default timeout, store cache GC'd to 5G.
  No matrix input. GitHub's standard runner size is from memory, not
  checked: 4 vCPU / 16 GB (public repo).
- Reading: 57 suites one per process fit memory on such a runner; time
  is 57 x (20 to 60 s) on 16 fast threads, so slower there: needs a
  matrix of shards in `org-ci.yml` (a pkgs PR) or a nightly job. Two
  samples are thin: measure all 57 once (`vm-test --check`) before deciding.
- Static check per service (TOOL-3) prototype: `clanLib.clan` with one
  machine, remote-builder server, reading `config.warnings` and failed
  assertions: 4 s, 541 MiB, cold. Result: warnings `[]`; failed
  assertions only the two bare-machine ones (root `fileSystems`, grub).
  A check needs a stub root filesystem and no boot loader, then demands
  zero failed assertions and feeds warnings to `evalWarnings.deny`.
  Only one service tried; netif/kube configs will cost more.

### TOOL-6 nix-unit memory: MEASURED (caveat)
- `checks.nix-unit --rebuild`: 227 s and 237 s. Peak RSS 11972 MiB,
  sampled by process name `nix-unit` on a shared PC: another agent's
  nix-unit at that moment would be added. One sample. If real, it is
  near a 16 GB runner's limit. Fix direction: one nix-unit process per
  service (`tests.systems.<system>.<service>`), not probed.

### PKG-1 version gate: READ-ONLY + eval
- Pin: ifstate 2.5.1, dhcpcd 10.3.2, dhcpcd_latest 10.5.2 (netif uses
  it), Cilium image v1.20.3, Jool 4.1.15, FRR 10.7.1, nftables 1.1.7,
  k3s 1.37.1+k3s1, rke2 1.37.1+rke2r1.
- Facts file: IfState 2.5.1, Jool 4.1.15, Cilium 1.20.3, FRR 10.7.1
  (8x; one "FRR 10.7"), dhcpcd 10.3.2 and 10.5.2, **nftables 1.1.6**
  (`upstream-facts.md:127`): one real drift against the pin (1.1.7).
- A gate compares regex hits `(Name) X.Y.Z` in the facts file with a
  name-to-package map; a mismatch means "re-verify the fact or mark it
  as verified on X.Y.Z". Facts need a "verified on" form for old versions.

### PKG-2 Jool kernels: READ-ONLY + store
- `linuxPackages.jool` 4.1.15 for 6.18.59: in the local store.
  `linuxPackages_latest.jool` for 7.3: in cache.nixos.org. Neither
  compiled here. No service pins a kernel; `nat64.nix:296-302`,
  `clat.nix:136` use `config.boot.kernelPackages.jool` and assert
  `meta.broken`. `checks.jool-available` reads meta only; making the two
  jool drvs build inputs of the check would build them (cache hits).
  Loading on `latest` is untested (suites run the default kernel).

### Item 12 contract check: PROTOTYPED
- Shell grep `verdict\("[A-Za-z0-9]+` over `services lib`: 0.011 s.
- Pure Nix (`readFile` + `builtins.split` over the 64 `tests/vm/*.nix`
  files, no node eval): 0.36 s cold; 166 ids; a fake clause set gave
  `unproven = [ "NOPE9" ]` and 164 unnamed ids. Inside `checks` cost.
- Limits: it sees ids in source text only (f-string prefix is caught); it
  cannot see whether the verdict ran: that is `hostile_finish(expected)`
  at run time. Both halves together close the loop.

## New gaps met
- RB-6 above.
- VM-test nodes panic on cgroup OOM kills (instrumentation default).
- `skipLint`/`skipTypeCheck` are accepted by clanTest suites: a suite can
  switch the driver lint off (I did, for the probes). Nothing flags it.
