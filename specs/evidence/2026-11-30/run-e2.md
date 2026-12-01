# Run E2 (round 3): DP-F20 re-measured; the drain unit, 12 more restarts (probes E, D)

- Branch `probes-2026-11-30-s`, suite `probe-paths-e2` (part "e2";
  prototype in `run-s.patch`). h1 -> home: the fabric link against a
  hand-made plain WireGuard link between the same two VMs, alternating,
  iperf3 8 s each, 5 repeats, at link MTU 1404 and 1420.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (489 s) | raw: `run-e2-1.txt` |

## Probe E: fabric against plain WireGuard (VERIFIED-VM)

| Link MTU | fabric Gbit/s (5 runs) | plain WireGuard Gbit/s (5 runs) | fabric / plain |
|---|---|---|---|
| 1404 | 0.795, 0.721, 0.779, 0.725, 0.816 | 0.716, 0.817, 0.783, 0.843, 0.704 | **0.993** |
| 1420 | 0.76, 0.76, 0.815, 0.749, 0.72 | 0.77, 0.788, 0.772, 0.728, 0.797 | **0.987** |

- The underlay without encryption: 0.99, 1.00, 1.03 Gbit/s.
- Single runs vary by about ±10 % in these VMs; round 1's 0.93 was one
  pair of runs. With alternating repeats **the fabric costs nothing
  measurable against plain WireGuard** (FRR adds no per-packet work; the
  link contract's nftables rules cost nothing visible).
- 1420 against 1404: no measurable throughput difference; T22's reason is
  correctness (no black hole), not speed.
- DP-F20: **closed**; no floor needed (owner, T23).

## Probe D: the drain unit, 12 more spine restarts (VERIFIED-VM)

`systemctl restart frr` on home with the drain unit (graceful-shutdown,
3 s, BFD admin down), 20 ms pings:

| Restart | h1 -> h2 (single spine) | dual -> dual2 (two spines) |
|---|---|---|
| 1 to 12 | **0 lost each** | **0 lost each** |

- With run S2: **28 of 28 drain-unit restarts hitless** (16 single-spine
  in run S2, 12 here). Round 2's ~5.5 s residual (2 of 14, BFD admin
  down only) did not come back. Its cause stays unproven; with the drain
  unit it was not seen.
