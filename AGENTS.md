# AGENTS.md

Canonical standalone flake for External Systems' clan services. Consumers
must NOT need `clan-community`. Upstream (`git.clan.lol/clan/clan-community`)
is a review destination, not a dependency. The repo follows the
external-systems org standard (D66): one `org-pkgs` input, whose
`flakeModules.default` supplies formatting, docs, lock sync and the VM-test
runner; a devenv shell; the org CI. external-systems/home consumes it
(`remote-builder` today).

## Where things are
- `SPEC.md` (repo root): the index. It says which file to read; start there.
- `specs/data-plane-contract.md`: THE contract. Every promise about packets, guards and network changes is one clause (`DP-…`) with its owner, mechanism, status today (`planned`, `built`, `proven`, `broken`) and proof. It states the target and is ahead of the code. A change to a safety behaviour starts here.
- `specs/<area>.md`: the current design of one area (model, options, one decisions table, invariants, suites, known gaps; no history). A service's spec has its name; the others: `kube.md` (`k3s`, `rke2`), `gateway.md` (`router`), `edge-ecmp.md` (`edge`), `host-services.md` (`monitoring`), `netif.md` (`netif`, `modes`), `guards.md`. `specs/gateway.md` §11 and the first table of `specs/kube.md` map the old section numbers code comments still cite.
- `specs/decisions.md`: one row per repo-wide decision (D.., H, K, R) with the current rule and its status. Read the row before changing a decision.
- `specs/testing.md`: the testing contract (seams, rules, hostile suites and controls, what each suite proves). `specs/use-cases.md`: the owner's six use cases, the fleet shape and the shared words.
- Not the contract: `specs/evidence/<date>/` (probe and review reports and raw results: facts only, kept as written). Old text lives in git; there is no history folder: finished plans, proposals and reviews are removed once their open items have a home (D161).
- What clan repos import: `flakeModules/` (`default`, `infra-clan`) and `devenv/clan/` (`clan`, `deploy`), moved here from pkgs; documented in `documentation/docs/guides/clan-repos.md`. A change reaches home and infrastructure at their next `nix flake update clanServices` and `sync-locks`: check both against the branch before merging.
- A service: `services/<name>/`, found through its own `flake-module.nix`; there is no central list.
- Shared implementations in `lib/`, private and not clan services:
  - `lib/kube-cluster/`: `service.nix` is the ONE implementation of `k3s` and `rke2`; `services/{k3s,rke2}/default.nix` only pass it a distro record. A fix to either service goes in `service.nix` unless it is one of those distro fields.
  - `lib/gateway/`: `router` (`clanServices.gateway.router`). One router per machine; the service asserts it.
  - `lib/guards/`: one NixOS module (`clanServices.guards`): the forward table, the tcx source filter and the guard verifier. A service with a boundary turns it on and declares its link groups and pairs; it never writes a forward table, binds a unit to nftables.service or sets `net.*.conf.all.forwarding` itself (`clanServices.guards.forwarding.*` is the one writer, or two services on one machine do not evaluate).
- Suites: each service, and `lib/gateway`, registers its suites in its `flake-module.nix` under `clanTests.<suite>` (`vm-test --list`). k3s and rke2 suites that test one contract share a body in `lib/kube-cluster/tests/vm/<suite>.nix`; `services/{k3s,rke2}/tests/vm/` hold thin wrappers, and the body branches on `distro` explicitly.
- `tests/`: fixtures the suites share. `suite-lib.nix` (the test-script helpers and the verdict kernel) is put at the top of every suite by `flake-parts/clan-tests.nix`: never import it. `contract.nix` holds every verdict id's clause and the controls still owed; `checks.contract` reads it, and a new verdict needs a clause and a control.
- Static checks: `flake-parts/`, one file per family (`nix-unit.nix`, `coverage.nix`, `contract.nix`, `spec-checks.nix`, `options-docs.nix`, `frr-checks.nix`). `checks.options-docs` fails when the option reference is stale: `nix run .#options-docs` rewrites it. `checks.version-gate` fails after a version bump until the component's section of `upstream-facts.md` is read again and its versions table updated.
- A new design question starts as a probe (a throwaway suite that prints `FINDING` lines) and ends as assertions in a real suite.
- `documentation/`: the human record (the site and the deck). **Edit the specs and `documentation/` together.**
- The specs cover bootstrap and the data plane only. Ingress, certificates, Flux, storage and the like are day-2 GitOps patterns, never clan-rendered (D39–D45). The exception is what touches the host or holds a provider token (D155): TopoLVM with `lvmd` on the host is rendered here, off by default (`specs/topolvm.md`, `lib/kube-cluster/topolvm.nix`). Planned (D182): `ingress`, a proxy on the host of an entry machine (`specs/ingress.md`; host services work with no cluster, the rest is planned).
- The standard files (`flake.nix`, `devenv.*`, `documentation/`, `.github/`, `.vscode/`) are the same in every org repo: `references/flake-standard.md` in the external-systems skill. CI changes are pkgs PRs, never made here.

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
   interfaces) by `instanceName`. A service whose software creates a
   link, namespace, route or rule outside IfState claims it in its own
   module (`clanServices.networking.owners.<name>`, `specs/netif.md` N6).
6. Secrets: clan vars own the bootstrap plane only (CAs, tokens,
   kubeconfigs, ClusterMesh material, gitops-hub identities) — never in
   the Nix store. Sealing keys and all in-cluster application credentials
   are day-2 GitOps-owned (D35).
7. Read `specs/decisions.md` (D1 to D214) before implementing a
   Planned/Reserved row. Standing decisions: IfState 2.5.x is the only
   static network renderer (no systemd-networkd, netdevs or scripted
   network units; D61); one owner each for Cilium and FRR objects; FRR +
   per-pair WireGuard + native routing is the only data plane (D72:
   tunnel mode and `wireguard-mesh` were removed), beside a cluster on a
   `site`, which routes pods on the site's own network without FRR
   (`specs/site.md`; the kinds `lan` and `hcloud` are built, D176,
   D177); Cilium is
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
    network above it (the tailnet, D147): the CLI tries it first and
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
13. A router judges its own links only and the NixOS firewall stays on
    (G25): never set `networking.firewall.enable = false` in a service.

## Verified upstream facts

Upstream behaviour the specs depend on, each verified by a probe or a
suite (IfState, Cilium, FRR, dhcpcd, server-side apply):
`documentation/docs/reference/upstream-facts.md`. Read the section of a
component before changing code that touches it; add a fact there when a
suite or probe proves one.
