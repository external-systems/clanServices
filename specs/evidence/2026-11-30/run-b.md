# Run B: rke2 lifecycle (probes 3 and 4)

- Branch `probes-2026-11-30-b` (from `data-plane-contract` + `2026-11-29/probe2-kube-guards.patch`).
- Suites: `rke2-decider` (stock, first boot ever), `rke2-probe-mesh-cis`
  (ClusterMesh, both clusters `profile = "cis"`, phase `probe B4`).
- Probe 4 fix under test: fix 2, `enable-masquerade-to-route-source = true`
  (the listed address becomes true). Fallback in the same run: fix A
  (admit the fabric link range), only if fix 2 fails.

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1 | `rke2-probe-mesh-cis` | probe defect, no VM booted | driver lint F541 (an f-string with no placeholder). Not a result. Fixed in `0868a04`+1. |
| 2 | `rke2-decider` | **passed** (1369 s, script 495 s), rke2 v1.37.1+rke2r1 | first boot ever; every phase green (raw: `run-b-decider-1.txt`) |

### Probe 3 verdict: VERIFIED-VM, holds

`rke2-decider` passes on its first boot, under load beside two other suites.
Every decider phase holds on rke2: each member's beacon answers `data` (a
stopped server too); a member that remembers the cluster refuses; silent
members make it wait for the deadline and refuse; all-empty founds; the
found marker allows one start; a wiped init server refuses, then rejoins
once its node is deleted. Kube §9.1 is proven on both distros.
