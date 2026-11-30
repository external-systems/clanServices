# Baton pass: finish the probing (before part 2)

Written 2026-11-30. For a FRESH session. Part 2 (the build) must NOT
start in that session unless the owner says so.

## Objective

Run the 25 open probes on euc-hel-0 and record every fact in git.
Then stop and report. Plan and rules: `specs/probe-plan.md` on the
branch `data-plane-contract`. Follow its rules exactly.

## Where things are

- Clone: `~/external-systems/clanServices` (stays on main, `07b4427`).
- PR branch (no PR open, on purpose): `data-plane-contract`, worktree
  `~/external-systems/.worktrees/clanServices/data-plane-contract`,
  pushed. Docs and specs only, plus one deletion (`gateway-dual-wan`).
- Read in this order, all on the branch:
  1. `specs/use-cases.md` (UC1 to UC6, words, the owner's decisions)
  2. `specs/probe-plan.md` (the work of this session)
  3. `specs/data-plane-contract.md` (clauses; §4.1 efficiency, §6.1 no CCM)
  4. `specs/review-2026-11-29.md` and `specs/evidence/2026-11-29/`
     (what is already known; the `.patch` files apply to main `07b4427`)
- Older handoff for part 2: `.baton-pass/20261130-part2-one-shot-implementation.md`.

## First steps

1. Load the `external-systems` skill; read `AGENTS.md` on the branch.
2. `git -C ~/external-systems/clanServices fetch`; confirm the worktree
   is at `origin/data-plane-contract` and clean.
3. Make the probe worktree:
   `git -C ~/external-systems/clanServices worktree add ~/external-systems/.worktrees/clanServices/probes-2026-11-30 -b probes-2026-11-30 origin/data-plane-contract`,
   then `devenv shell -- true` there, and push the branch.
4. Ask the owner for the go, then start run A.

## Owner's hard rules for this session

- Record after EVERY VM run: evidence file, commit, push. Facts must
  be in the pushed branch, not only in `.baton-pass`.
- Hang-proof: `timeout` on every command; no waiting loops; the same
  error twice is a stop; a timeout is a result. (An earlier agent's
  `while pgrep -f` waiter matched itself and never ended.)
- Parallel where safe: up to 3 suites at once, each its own background
  command; a failure beside others is rerun alone.
- No subagents unless the owner says so (a usage limit once killed six
  probe agents mid-run).
- Never deploy. Never push to main. Never skip hooks. `git add -A`,
  `fmt`, `check` before pushing the PR branch.
- The owner has dyslexia: short sentences, lists, tables.

## Decisions already made (do not reopen)

In `specs/use-cases.md` §4 and §5 and the contract §13. In short: one
fabric per clan; spines are the hrobot machine and the home router;
leaf to leaf through a spine is accepted; no cloud controller; no
fabric border; no `external-class`; no ClusterMesh through a cloud
load balancer; `externalTrafficPolicy: Local` for outside Services;
the floating mover is a later service; modes change by reboot; Q1 to
Q7 accepted; monitoring and Headscale services are not part 2.

## Known traps

- `vm-test --check` misses driver lint errors; they show at run time
  as "(preparation)".
- `vm-test` takes one suite per call.
- A `CACHED` result booted nothing: use `--rebuild`.
- Part 1 once claimed "no `static-cnp` flag" from a wrong grep. Check
  a negative twice.
- The spec says removed, the code still has it (part 2 deletes): the
  fabric border, `external-class`, `mesh.exposure =
  external-load-balancer`, `configOverrides`, `firewall.trust`,
  `distroDefaults`. Do not probe deleted features.

## Done when

`specs/probe-plan.md` §4. Then update this folder's `LATEST.md` and
the part-2 handoff, and tell the owner that part 2 can start.
