# Run V (round 3): the pod MTU black hole and the 1420 fix on rke2 (probe G, T22)

- Branch `probes-2026-11-30-v` (from `probes-2026-11-30-l`). Suite
  `rke2-data-plane`, the round-2 L13 sweep (commit `9148d1e`) made
  rke2-aware (rke2's `crictl`). Prototype `run-v.patch`.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | passed (769 s); not a result | the branch tip had round 2's last phase (no sweep), and its LB-IPAM part named the k3s pool. Raw: `run-v-1.txt` |
| 2 | **passed** (707 s) | raw: `run-v-2.txt` |

## Probe G (VERIFIED-VM): the same on rke2; fix HELD

Largest DF packet that arrives (pod MTU 1404):

| Path | today (fabric link 1404) | fabric link 1420 |
|---|---|---|
| alpha host -> pod on beta, v4 | 1394 | **1404** |
| alpha host -> pod on beta, v6 | 1394 | **1404** |
| alpha client pod -> pod on beta | 1394 | **1404** |
| beta client pod -> alpha host (fabric address) | 1394 | **1404** |

- Today beta's Cilium counts `direction=EGRESS reason=FIB` drops (62),
  as on k3s (run L).
- With the link at 1420: 1 MB TCP pod to pod and host to pod arrive whole.
- DP-F16 host to remote pod: `fix-held` on rke2 too. The T22 rule
  (link = underlay - 80, pod MTU at least 16 below) holds on both distros.
