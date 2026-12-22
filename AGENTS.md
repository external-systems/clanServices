# AGENTS.md

Canonical standalone flake for External Systems' clan services. Consumers
must NOT need `clan-community`. Upstream (`git.clan.lol/clan/clan-community`)
is a review destination, not a dependency. The repo follows the
external-systems org standard (D66): one `org-pkgs` input, whose
`flakeModules.default` supplies formatting, docs, lock sync and the VM-test
runner; a devenv shell; the org CI. external-systems/home consumes it
(`remote-builder` today).

## Layout

- `services/<name>/` — public clanServices (`rke2`, `k3s`, `netif`,
  `modes` (network modes per machine, `specs/netif.md` N24; mechanism in
  `lib/modes.nix`), `routed-fabric`, `remote-builder` (D65),
  `nat-gateway` and `router` (`specs/gateway.md`; mechanism in
  `lib/gateway/`), `edge` (edge ECMP, `specs/edge-ecmp.md` §10: roles
  `border` and `backend`; the kube services read its export for
  Cilium's `devices`; a public pool is no fabric space)).
  `headscale` (`specs/headscale.md`: roles `server` and `client`, the
  CI tag `tag:ci`, D121) and `attic` (`specs/attic.md`, D122: a Nix
  binary cache on the tailnet only; roles `server` and `client`).
  `floating-ip` (`specs/floating-ip.md` §9: role `candidate`, the
  decider and providers in `floating_ip/*.py`; the kube bundle holds its
  Lease and the candidate nodes' right to it).
  `monitoring` (`specs/host-services.md` §9: roles `server` and
  `target`; it exports `host_service`, `lib/host-service-interface.nix`,
  which the kube services and the fabric render:
  `lib/kube-cluster/host-services.nix`, §12).
  `remote-builder` has an own sshd per instance and is untrusted by
  default (`specs/remote-builder.md`).
  `host-tuning` (`specs/host-tuning.md`, D101, DP-H4): sysctls,
  preemption, IRQs, governor and per-link RPS, GRO, rings and CAKE per
  machine; it refuses a qdisc or UDP GRO forwarding on a Cilium device.
  netif's network step is one transaction, `services/netif/apply.py`
  (`ifstate.service`, N51); `checks.netif-guard-logic` runs its
  decision-table test (beside `checks.clat-follow`).
  floating-ip's decider rules run in `checks.floating-ip-decider`
  (beside `checks.floating-ip-contract`); `lib/slots.nix` takes
  `pinned` slots. A router publishes
  its `fabric = true` zones as `fabric_origin`, which routed-fabric
  carries (D77) and kube admits as Service sources (D79).
  `routed-fabric` is the only transport: `wireguard-mesh` and Cilium
  tunnel mode were removed (D72; the last commit with them is
  tag `tunnel-mode-final`). The obsolete `fleet-routing`,
  `lib/import-flake/`, `lib/inputs-module.nix`, BIRD helpers, and
  BIRD-specific VM fixtures were deleted in the round-17 cleanup;
  their former ghost failures no longer block eval gates. No archives.
  Auto-discovered via `flake-module.nix`; no central registration list.
- `lib/gateway/` — the private implementation of `nat-gateway` and
  `router` (`specs/gateway.md` G1): NixOS modules under
  `clanServices.gateway.*` (`nat64.nix`, `clat.nix`, `router.nix`; the
  namespace guard `guard.nix` and the private ranges `private.nix`,
  G26–G27), their
  Python helpers (health check, CLAT follower, prefix hook) and the
  fixed names (`names.nix`). One translator, one CLAT and one router per
  machine; the services assert it. It also holds suites
  (`tests/vm/*.nix`, registered in its `flake-module.nix`): the WAN
  link on fixtures; `netif-v6only`, `<distro>-clat`,
  `nat-gateway-kube` and `router-kube` on the services' code (the
  provider of `netif-v6only` is the service's translator, its machines
  run the service CLAT in `provider` mode). No suite keeps a fixture
  CLAT. Our own DNS64 is removed (`specs/gateway.md` G4). A new design
  question starts as a probe (a throwaway suite that prints `FINDING`
  lines) and ends as assertions in a real suite. `checks.clat-follow`
  simulates the CLAT follower's move rule under loss (round G11).
- `lib/guards/` — the shared guards, one NixOS module
  (`clanServices.guards`, `specs/guards.md`): the forward table
  (`inet clan-forward`, declared link pairs only), the tcx source filter
  (`source-filter.bpf.c`, loader `clan-source-filter`) and the guard
  verifier with its lockdown table. A service with a boundary turns it
  on, registers its guard tables and declares its link groups and pairs;
  it never writes a forward table or binds a unit to nftables.service
  itself. It is also the one writer of the forwarding sysctls
  (`clanServices.guards.forwarding.ipv4`/`.ipv6`): a service never sets
  `net.*.conf.all.forwarding` itself, because two services on one
  machine would then not evaluate. Suite: `guards`.
- `lib/kube-cluster/` — PRIVATE shared implementation for rke2+k3s
  (interfaces, renderers, vars, assertions, the cluster firewall
  rules in `firewall.nix`). Not a clan service. Renamed
  from `lib/rancher-cluster/` in delivery phase 1 (D45).
  `service.nix` is the ONE implementation of both clan services
  (round 59, K13): `services/{k3s,rke2}/default.nix` only pass it a
  distro record (name, units, add-ons, config keys, the runtime and
  PKI pieces). A fix to either service goes in `service.nix` unless
  it is one of those distro fields.
- `flake-parts/` — root flake-parts modules, auto-imported (import-tree):
  - `clan-tests.nix`: the `clanTests` option and the org `vmTests` settings
    (limits, `parallel` budget, timeout, `flakeChecks`);
  - `nix-unit.nix`: `nix-unit.tests`, `tests.systems` and `checks.nix-unit-<suite>` (one derivation per suite, so Nix runs them in parallel);
  - `coverage.nix`: every `clan.modules` entry needs a nix-unit suite
    that runs tests (the leaves are counted);
  - `contract.nix`: `checks.contract` (the contract, the suite files and
    `tests/contract.nix` agree; a new verdict needs a clause and a
    control);
  - `docs.nix`: the site nav and deck settings;
  - `overlays.nix`: re-exports the org-pkgs overlays.
  - `spec-checks.nix`: `checks.spec-headings` (section numbers of
    `SPEC.md` and `specs/*.md` ascend), `checks.jool-available` and
    `checks.version-gate` (the versions table of `upstream-facts.md`
    equals the pins: after a bump, read the component's facts again);
  - `options-docs.nix`: the option reference of every clan service
    (`documentation/docs/reference/options/`, a table per role, from the
    option declarations): `nix run .#options-docs` writes it,
    `checks.options-docs` fails when it is stale. An option without a
    description fails the build.
  - `frr-checks.nix`: `checks.frr-conf`, the self-test of the
    build-time `vtysh --dryrun` check (`lib/frr-check.nix`) that every
    `routed-fabric` machine runs on its rendered `frr.conf`.
- `tests/` — fixtures shared by VM suites: `ifstate-vm.nix` (the
  IfState node), `ifstate-noop.nix` (the "a reapply changes nothing"
  helper), `headscale-vm.nix` (an offline Headscale), `wifi-ap.nix`
  (simulated access points), `suite-lib.nix` (the test-script helpers
  and the verdict kernel: `verdict`, `control`, `fact`,
  `hostile_finish`, the suite end; `clan-tests.nix` puts it at the top
  of every suite, never import it), `contract.nix` (every verdict id's
  clause and the controls still owed; `checks.contract` reads it),
  `config-clean.nix` (`test_configClean` of each service),
  `coverage-lib.nix`, `suite-kernel.nix` (the kernel's self-test).
  Each service, and `lib/gateway`, registers its suites in its
  `flake-module.nix` (`vm-test --list` lists them; `specs/testing.md` counts them)
  under the top-level `clanTests.<suite>`. They land in
  `legacyPackages.<system>.vmTests`, never `checks`. k3s and rke2 suites
  that test one contract share a body in `lib/kube-cluster/tests/vm/<suite>.nix`
  (`single`, `join` (run by `<distro>-v6only`; rke2 under CIS, k3s with `frr-failure.nix` last), `ha`, `data-plane`,
  `hostile` (with the host-service phases),
  `selective`, `edge`); `services/{k3s,rke2}/tests/vm/` hold thin
  wrappers, and the body branches on `distro` explicitly.
- `devenv.yaml`/`devenv.nix` — the org dev shell (`fmt`, `check`,
  `sync-locks`, `docs-build`, `docs`, `slides`, `vm-test`). `flake.lock`
  and `devenv.lock` must pin the same nixpkgs (`checks.lock-sync`). After
  `nix flake update org-pkgs`, run `sync-locks` in the same commit.
- `.github/` — the org `ci.yml` (calls pkgs `org-ci.yml` on pushes to `main` only: docs deploy and
  release) and the branch ruleset (required status `local / flake-check`,
  posted by `push`). Never add steps or jobs here;
  CI changes are pkgs PRs.
- `SPEC.md` (repo root) — the index. It says which file to read.
- `specs/data-plane-contract.md` — THE contract: every promise about
  packets, guards and network changes is one clause (`DP-…`) with its
  owner, mechanism, status today (`planned`, `built`, `proven`,
  `broken`) and proof. It states the target and is ahead of the code.
  A change to a safety behaviour starts here. `specs/review-2026-11-29.md`
  holds the VM facts it was written from.
- `specs/{kube,routed-fabric,netif,gateway,remote-builder,host-tuning}.md` — the
  current design of one area: model, options, one decisions table
  (N.. in netif, G.. in gateway), invariants, suites, known gaps. No
  history. `specs/gateway.md` §11 and the first table of `specs/kube.md`
  map the old section numbers that code comments still cite.
  Standing rules: a router judges its own links only and the NixOS
  firewall stays on (G25): never set `networking.firewall.enable = false`
  in a service.
- `specs/elastic-leaves.md` — the direction of 2026-12-15 (D105–D120):
  sites, one cluster per site, edge nodes, and the proposal for
  autoscaled leaves. A proposal: no clause, no code, nothing proven.
- `specs/decisions.md` — one row per repo-wide decision (D1–D129, H, K,
  R): the current rule and its status. Read the row before changing a
  decision.
- `specs/testing.md` — the testing contract: seams, rules, hostile
  suites and controls, what each suite proves.
- `specs/use-cases.md` — the owner's six use cases, the fleet shape and
  the shared words. Every clause of the contract serves one of them.
- `specs/evidence/<date>/` — probe reports, raw result lines and
  prototype patches. Facts only, never the contract. `specs/part2-plan.md`
  is the build plan of the contract (slices, decisions P1 to P10, the
  gate); `specs/review-2026-12-08.md` holds the last review (its findings R1 to R38 wait for one PR).
- There is no history folder. Old text lives in git (commit `07b4427`
  holds the old `SPEC.md` and the round-61 design files).
- The specs are living: bootstrap + data plane only. Ingress,
  certificates, Flux, storage and the like are day-2 GitOps patterns,
  never clan-rendered (D39–D45).
- `documentation/` — the human record: `docs/*.md` (the MkDocs site) and
  `slides/slides.md` (the deck, plus `custom.css` for its own blocks).
  org-pkgs `flakeModules.docs` builds them (`docs-build`); there is no
  `mkdocs.yml` or deck `index.html`. **Edit the specs and
  `documentation/` together.** The old `services/rancher-cluster-spec.*`
  pair is retired.

## Tool loop

- The shell is devenv. If `DEVENV_ROOT` is unset, run commands with
  `devenv shell -- <cmd>`, or the flake apps (`nix run .#vm-test -- ...`).
- `git add -A`, then `fmt`, then `check`. Both must pass before a change is
  done.
- Bump the org input with `nix flake update org-pkgs`, then `sync-locks`
  in the same commit.
- VM suites: `vm-test --check <suite>` before booting anything, then
  `vm-test <suite> --remote --quiet` and read the printed summary
  (`vm-test --summary <suite>` reprints it). The exit status is the result;
  open `.vm-tests/<suite>/build.log` only where the summary points. Every
  suite: `vm-test --all --remote --rebuild --quiet`. Add `--rebuild` to
  boot a suite whose result is already in the store: a `CACHED` result
  booted nothing and is not a pass of this run. An interrupted `--all`
  run continues with `--resume`.
- Test refactors (subtests, shared bodies, rewrites) must stay faithful:
  `nix run .#suite-snapshot -- BASE` before editing, then
  `nix run .#suite-snapshot -- AFTER --pin BASE` and
  `nix run .#suite-compare -- BASE AFTER` (every node derivation and
  normalized test script equal; `reference/testing.md`).

- Push with `push`, never bare `git push`: the check is local (the
  `pre-push` hook runs `check`; GitHub Actions checks nothing) and
  `push` posts the status `local / flake-check` a merge needs.

## Current phase: best design first

Owner's decision, 2026-11-27. It holds until the owner says the design is
frozen (planned for the 0.1.x release).

- There are NO consumers and NO deployed machines. Nothing needs protecting.
- The goal is the BEST design for safety and stability of every clanService.
  Judge a design on its merits, never on how many suites it would change.
- The VM suites and nix-unit tests exist to PROVE BEHAVIOUR. They are not
  regression protection yet. Do not baby-sit them: when a better design
  needs a suite, a fixture, a counter name, a rendered string or a whole
  suite to change or go, change it.
- Order of work: amend the contract and the area spec, build the best design, then make the
  suites prove its behaviour. Regression protection is added by the owner
  only after that.
- What stays fixed: the safety behaviour itself. A change may replace a
  check with a stronger or equal behaviour check (for example "an outsider
  cannot reach a pod"). It may never drop a safety behaviour to make a
  design pass. The hostile suites (`*-hostile`, `hostile-*`) state that
  behaviour: extend them, do not weaken them.
- Checks that pin a mechanism (a rule's comment, a counter's chain, "this
  ruleset is empty", an exact rendered string) are free to rewrite.

## Hard rules

1. `git add` new files BEFORE any nix eval — Nix reads the git tree.
2. Static gates before commit: `fmt` (`nix fmt`) then `check`
   (`nix run .#flake-check -- --show-trace`). `checks` is static-only: treefmt,
   nix-unit, coverage, lock-sync, the docs and deck builds, and the KVM
   guard. Run a full `check` for every verification: it fails on dangerous
   evaluation warnings (org-pkgs `evalWarnings.deny`: ignored, removed or
   insecure config) and lists the rest, which you fix when convenient.
   Formatting comes from org-pkgs treefmt: alejandra, statix, deadnix,
   shellcheck, sizelint and nixf-diagnose with every rule. Fix nixf
   findings by hand (`nix-style` skill). Formatter changes are pkgs PRs.
3. No spec-implementation drift: amend the spec BEFORE implementing when a
   test disproves an assumption; never weaken a test to fit code.
   Rewriting a test for a better design is not weakening it, as long as
   the safety behaviour it proved is still proved ("Current phase" above).
4. Distro-specific config lives in the thin `rke2`/`k3s` services; shared
   behavior goes in the shared lib (`lib/kube-cluster/`) — fix once, not
   twice.
5. Multi-instance safe: namespace every global (systemd units, generators,
   interfaces) by `instanceName`.
6. Secrets: clan vars own the bootstrap plane only (CAs, tokens,
   kubeconfigs, ClusterMesh material, gitops-hub identities) — never in
   the Nix store. Sealing keys and all in-cluster application credentials
   are day-2 GitOps-owned (D35).
7. Read `specs/decisions.md` (D1–D129) before implementing a
   Planned/Reserved row. Standing decisions: IfState 2.5.x is the only
   static network renderer (no systemd-networkd, netdevs or scripted
   network units; D61); one owner each for Cilium and FRR objects; FRR +
   per-pair WireGuard + native routing is the only data plane (D72:
   tunnel mode and `wireguard-mesh` were removed); Cilium is
   networking-only (D1) and multi-pool; every LoadBalancer address comes from an
   LB-IPAM pool, there is no Node IPAM (DP-K21, T14 replaces D41); `node-bgp` is owner-only, `shared-bgp` uses ECMP (D8);
   servicelb stays disabled (D42); the control domain is GitOps-neutral
   (D43, planned).
8. VM suites must NEVER enter `checks`; they live under
   `legacyPackages.<system>.vmTests`. If a VM derivation ever appears in
   `checks`, fix the output boundary; never work around it with
   `--no-build`.
9. VM suites run on euc-hel-0 (`--remote`). `vm-test --all --remote`
   runs them side by side within `vmTests.parallel` (the vCPUs and memory
   of all running VMs), largest first; a suite that failed beside others
   is rerun alone, and a pass then is `PASS(!)`: a pass with a warning
   that the suite is timing-sensitive under load. `--serial` runs one at a
   time. Each suite writes `.vm-tests/<suite>/{build.log,summary.txt,result.txt}`
   (gitignored). Evaluate suites one per Nix process (`vm-test --check`):
   one process for all of them needs about 3 GB per suite. A spec cites
   the suite and its `*_OK` marker, never a log file.
10. Breaking changes carry no compatibility burden: there are no external
    consumers or deployments and no real machines use these flakes, so
    never add migration shims, deprecation aliases, or renamed-option
    warnings.
11. Keep the deploy target (`clan.core.networking.targetHost`) on the
    underlay address, never a fabric or tunnel address, so a fabric change
    cannot lock out its own deployment. A tunnel may be offered as a clan
    network above it (the tailnet, D129): the CLI tries it first and
    falls back to the underlay.
12. A suite passes when its sandboxed build exits 0. Test scripts group
    their steps in `with subtest("...")` phases, so the summary names the
    failing phase. Every suite still prints one final `<SUITE>_OK` marker
    (suite name upper-cased, `-` → `_`) as the last statement of its
    `testScript`, after every assertion, and intermediate markers stay.
    Readers use them to follow a log; the runner does not check them. In
    test scripts, pipe into `grep PAT >/dev/null` (`vm-test --check`
    rejects `| grep -q`: an early exit SIGPIPEs the writer). Test vars are
    generated during evaluation by clan-core's `clanTest`; there is no
    update-vars step and nothing to commit. The repo's resource limits
    (96 GiB and 36 vCPUs per suite, 16 GiB and 8 vCPUs per VM, 45 min timeout)
    are owner-approved for euc-hel-0, because RKE2 nodes need at least
    4 GiB and 2 vCPUs and planned topologies are larger. Raising them needs
    the owner's yes.

## Verified upstream facts

Upstream behaviour the specs depend on, each verified by a probe or a
suite (IfState, Cilium, FRR, dhcpcd, Jool, server-side apply):
`documentation/docs/reference/upstream-facts.md`. Read the section of a
component before changing code that touches it; add a fact there when a
suite or probe proves one.
