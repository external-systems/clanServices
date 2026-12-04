# Upgrade runs 9 and 10: the suite follows pkgs (round 6, follow-up 3)

Continues `../2026-12-02/run-up.md` (runs 1 to 8).

- Branch `upgrade-latest` (clanServices PR 55), from `main` after PR
  #54. pkgs `5465d08` (agent metrics on, PR 51).
- Owner, 2026-12-03: the suite must test the step to the latest
  release, whatever that is, not fixed versions.
- Change: `lib/kube-cluster/tests/vm/upgrade.nix` starts on the release
  just below the pkgs default (sorted by version) and upgrades to the
  default. With today's pkgs: **1.20.4 to 1.20.5** (runs 1 to 8 were
  1.20.3 to 1.20.5). `from` names another shipped release.

| # | Suite | Result | Raw |
|---|---|---|---|
| 9 | `k3s-cilium-upgrade` | **pass** (`K3S_CILIUM_UPGRADE_OK`, 1024 s). 0 failed: outside loop 3891 requests, guard loop 696 tries (none connected). Recovery per step 88.7 to 92.9 s from the switch | `run-up-9-k3s-previous-to-latest.txt` |
| 10 | `rke2-cilium-upgrade` | **pass** (`RKE2_CILIUM_UPGRADE_OK`, 1294 s). 0 failed: outside loop 4203, guard loop 762. Recovery 87.5 and 89.8 s for the agents, 159.9 s for the server | `run-up-10-rke2-previous-to-latest.txt` |

Both ran with the agent's metrics on in the old and in the new
release (the pkgs profile renders all shipped releases alike).

What follows for pkgs: a new default must ship beside the previous
release, or the suite fails its evaluation with a message that says
so. A minor upgrade (1.20 to 1.21) will run through the same suite
the day pkgs ships a 1.21 release as default beside a 1.20 one.
