# Run A: rke2 sender truth (probes 1 and 2)

- Branch `probes-2026-11-30` (from `data-plane-contract` + `2026-11-29/probe2-sender-truth.patch`,
  plus probe 2: ten agent restarts, time to the LB front).
- Suite `rke2-hostile` (the shared hostile body with phases S1, S2, LBR).

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1 | `rke2-hostile`, every option | **timeout** (55 min limit; log 10:21 to 11:16) | raw: `run-a-1.txt`. Ended inside S1 (option a). b4b, LBR and S2 never ran |

### What run 1 proved on rke2 before the timeout (VERIFIED-VM, rke2 v1.37.1)

- The gap reproduces: the LAN link made a Cilium device, an outsider forging a
  member fabric address or a pod address reaches the UNLABELLED pod
  (2, 2, 2, 2 packets, both families); real and non-member sources 0. Every
  control green.
- X-4 reproduces: alpha forwards between its two outside links (all 5 True).
  The default-deny forward table closes it (all 5 False); fabric relay
  through the spine still works; X-1 controls still green; the pod pairs
  counted 0 (same fact as run C: pod traffic bypasses the forward hook).
- Refuted again on rke2: b1 nft netdev ingress (2 2 2 2), b2 tc flower while
  Cilium uses tcx (2 2 2 2), a' prefilter without acceleration (2 2 2 2), a0
  prefilter with no CIDR (2 2 2 2).
- Holds on rke2: b3 own XDP program, native (virtio) and generic: 0 0 0 0,
  controls green, deny hits counted.
- Time: subtests before S1 took 1347 s on rke2 under load. The full option
  sweep does not fit 55 min on rke2. Run 2 runs only the chosen design
  (b4b own tcx program) plus probe 2 and S2.
