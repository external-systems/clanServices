# Run D: FRR (probes 8, 9, 10)

- Branch `probes-2026-11-30-de` (from `data-plane-contract`). New fixture
  `services/routed-fabric/tests/vm/probe-paths.nix`: two sites, spine `home`
  (site home) and spine `hrobot` (site hel); h1, h2 attach home only, c1
  hrobot only, dual and dual2 both (T1). Kernel 6.18.59.
- Adjacencies as derived: home {dual, dual2, h1, h2, hrobot}, hrobot {c1,
  dual, dual2, home}, leaves only to their spines. Spines peer each other.

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1 | `probe-paths-d` | failed in D10 (785 s script), probe defect | my cut rule `ip saddr X udp counter drop` is not valid nft (`meta l4proto udp`). D9 and D10's first half done. D8 did not run. Raw: `run-d-1.txt`. Run 2 = `probe-paths-d2` (D10 + D8, no idle phase) |

### Probe 9 verdict: VERIFIED-VM, holds

10 idle minutes after convergence, all 7 machines:

| Machine | BGP updates received | bgpd | bfdd | zebra | VM busy |
|---|---|---|---|---|---|
| home (spine, 5 BFD peers) | **0** | 1.71 s | 12.05 s | 0.39 s | 2.85 % |
| hrobot (spine, 4 peers) | **0** | 0.82 s | 5.73 s | 0.38 s | 1.49 % |
| h1, h2, c1 (1 peer) | **0** | 0.41 to 0.48 s | 3.08 s | ~0.3 s | ~1.55 % |
| dual, dual2 (2 peers) | **0** | ~0.56 s | ~3.9 s | ~0.29 s | ~1.84 % |

- DP-F17 holds: no route churn; the idle cost is BFD (about 0.5 % of one CPU
  per `site` session at 300 ms x 3, less per `wan` session). Baseline
  recorded; no floor set (owner).

### Probe 10, first half: VERIFIED-VM, one flow keeps one path

- One TCP flow dual -> dual2 (both attach both spines), 3 runs: every packet
  on one spine (hrobot 26617 / 29299 / 28384, home 0). One path: True.
- 8 parallel flows, 8 s: 5542 retransmits. Not explained (VM load, or flows
  split across the two spines with different paths). Run 2 counts the spread.
- Spine cut and loss window: run 2.
