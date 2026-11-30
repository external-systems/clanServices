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
| 2 | `rke2-hostile`, part s1: gap, X-4, b4b, LBR (option sweep off) | **passed** (2580 s) | raw: `run-a-2.txt`; prototype: `run-a.patch` |

### Probe 1 verdict: VERIFIED-VM on rke2; the chosen fix HOLDS

- Gap again: forged member-fabric and pod sources reach the unlabelled pod
  (2, 2, 2, 2); after a Cilium restore, the gap is back (2, 2, 2, 2).
- **b4b, own tcx program prepended ahead of Cilium (the design)**: 0 0 0 0,
  every control green (member, own pod, pod to pod both families, labelled
  pod from mallory and the outsider, LB front, unlabelled pod refused, node
  health, pod egress to the LAN).
- After an agent restart: still first (`st_tcx` then `cil_from_netdev`),
  0 0 0 0 incl. a fabric member forging a pod address; deny hits counted
  (/16: 4, /24: 8). After a link down/up: still first.
- X-4 on rke2: the forward table closes outside-to-outside (all 5 False),
  fabric relay and X-1 controls still work.
- DP-S1 to DP-S5: `fix-held` on both distros (k3s 2026-11-29, rke2 here).

### Probe 2 verdict: a GAP, rare (1 of 10); cause not isolated

| Repeat | LB front after restart | 5 tries | Direct to the labelled pod | LB map entry seen |
|---|---|---|---|---|
| 1 | **not in 120 s** | **0/5** | 0.0 s | `192.168.77.1:8080/TCP (0) 0.0.0.0:0 [LoadBalancer, check source-range]` (no backend, no `Local`) |
| 2 to 10 | 0.0 s | 5/5 | 0.0 s | backend `10.1.0.x:8080`, or the external entry with `Local, two-scopes` |

- Not a flake of the probe: the pod answers directly at the same moment.
- Repeat 1 was the first agent restart after `ip link set eth1 down; up` (the
  b4b link check). The same pattern as the one unexplained `outLB: F` of
  2026-11-29 (also right after a restart with the filter in place).
- Hypothesis: after a device flap plus an agent restart, the agent programs
  the Service front before its local backend is known and keeps it without
  backends for minutes. Probe next: flap, restart, poll `cilium-dbg bpf lb
  list` and the endpoint state every 2 s until the backend appears.
- DP-K2 status: `broken` (rare, after a device flap); no fix probed.
