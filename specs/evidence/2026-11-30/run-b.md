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
