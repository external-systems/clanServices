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
| 2 | `probe-paths-d2` (D10 + D8) | **passed** (2147 s) | raw: `run-d-2.txt` |

### Probe 10 verdict: VERIFIED-VM, holds

- One TCP flow dual -> dual2: one spine every time (run 2: home 28058 /
  27601 / 27356, hrobot 0; run 1 picked hrobot). Per-flow hashing holds.
- 8 parallel flows: 6109 retransmits (run 1: 5542). Not explained; see open.
- **Cut the spine the flow uses** (hrobot; WireGuard of dual dropped on the
  spine): 226 of 1000 pings lost (20 ms apart) = **4.52 s**, inside the `wan`
  BFD bound (5 s: dual is site home, hrobot site hel). The route moved to home.
  Sessions back 8.3 s after the cut is lifted.
- Cut the other spine (home, `site` bound 0.9 s): 42 lost = **0.84 s** (the
  return path used it). Route moved; back in 6.2 s.
- DP-F18: `proven` (bounds as designed: site 0.9 s, wan 5 s).

### Probe 8 verdict: a full FRR restart is NOT hitless on a spine; hitless on a leaf

- Spine `home` restarted while h1 pings h2 (home is their only path),
  20 ms apart, 13 restarts measured:
  lost 616, 615, 0, 0, 242, 607, 609, 613, 612, 615 (+3 more of ~610):
  **typically ~12.3 s of loss**, twice 0, once 4.8 s.
  FRR runs `bgp graceful-restart` (stalepath-time 60), yet the spine's own
  restart drops forwarding for ~12 s (its kernel routes go with zebra).
- Leaf h1 restarted while h2 pings it: **0 loss** in 3 of 3 measured
  (graceful restart on the spine keeps the leaf's routes).
- **New gap (operations)**: every 3rd or 4th restart, `systemctl restart frr`
  fails: `Job for frr.service failed because start of the service was
  attempted too often` (systemd start limit). FRR then stays DOWN until the
  limit window passes (>85 s in the probe) or `systemctl reset-failed frr`.
  7 of 20 spine and 2 of 5 leaf attempts hit it. A deploy or an operator that
  restarts FRR a few times takes the node off the fabric.
- DP-F4 "holds during reload" is about `frr-reload` (2026-11-29 FAB-9: fixed
  names hold); a full restart is a different clause. Candidate fixes: zebra
  `-K`/`--retain` (keep kernel routes over a restart) plus graceful restart
  on the spine; and `StartLimitIntervalSec=0` or a reset for frr.service.
  Not probed.
