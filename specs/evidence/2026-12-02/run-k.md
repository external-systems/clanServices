# Run K: edge ECMP on Cilium 1.20.5, host services on a kube node (round 6, W4 suite A)

- Branch `probes-2026-12-02-k` (from `probes-2026-12-01-g`). Suite
  `k3s-data-plane` with the round-5 block (probe G) and a new block
  "round 6 (probe K)" at its end. Prototype diff: `run-kp.patch`.
- Changes against round 5: `org-pkgs` locked to the pkgs PR head
  (Cilium 1.20.5, `K0 versions`); `timers delayopen` deleted from every
  rendered neighbour (a probe edit, not part 2); zeta carries Python and
  Docker (not started at boot).
- One boot, passed (`K3S_DATA_PLANE_OK`, 998 s). No `assertion`,
  `terminated abnormally` or `core dumped` in the log: **no bgpd abort**
  (round 5 had one in runs 3 and 4).
- Raw: `run-k-1.txt`.

## Results

| # | Question | Verdict | Evidence |
|---|---|---|---|
| K1 | BFD on edge sessions behind Cilium: does a hard-dead backend leave the path set fast? | **VERIFIED-VM**: 1 failed request of 202 (one span of 0.1 s) with BFD, against 10 of 146 (spans up to 1.2 s) with `timers 3 9` alone. BFD was NOT-RUN in round 5 (bgpd aborted first) | `G3 zeta cut off, edge sessions with BFD`; `G3 alpha BFD peers: … up` |
| K1 | The bgpd abort without `timers delayopen` | **fix held**: two 14 s cuts, sessions back, 0 aborts in the whole run | no abort line in the log; `G3 paths after zeta is back (BFD): 3` |
| K2 | Is path MTU still broken on 1.20.5? | **yes, IPv4** (cilium#34380 is open): one backend 2 of 5, three backends 2 of 9, errors copied 1 of 9, L3 hash 1 of 9. IPv6 9 of 9 in every variant | `G4 a 1300 hop, …` |
| K2 | The MSS clamp at the border (1240 / 1220, decided O1) | **fix held** on 1.20.5: 9 of 9, IPv4 and IPv6 | `G4 …, MSS clamped at the border` |
| K3 | A systemd service on a machine that is also a kube node, behind an entry address (`172.16.1.104`, no Service uses it) | **VERIFIED-VM**: TCP 6 of 6 and UDP answered, the client address kept (`zeta-host 198.51.100.7`). The packet passes Cilium's programs on the edge tunnel (`ei-alpha`, `ei-beta` are Cilium devices on zeta) and reaches the host socket; the reply leaves by the tunnel (`reply-by-the-tunnel=31`) | `K3 TCP …`, `K3 UDP …`, `K3 zeta counters`, `K3 zeta: is edge0 a Cilium device` |
| K3 | What it needed | the address on a dummy link, the reply rule `from <entry> lookup <entry table>`, two `nixos-fw` input rows (`iifname ei-*` to the entry, the port), and `redistribute connected` of the entry /32 on zeta's edge sessions (with `^$` in the local AS-path list). No Cilium change. No kube-table change | `K3 zeta: the address …`, `K3 zeta FRR …` |
| K4 | One entry address and port claimed twice: Kubernetes Service `edge-b` and a host socket on zeta, both `172.16.1.113:80` | **the Service wins every time**: 30 of 30 answered by pods (beta 15, alpha 13, zeta 2), the host socket never answered, also not from zeta itself (`K4 from zeta itself: <!DOCTYPE html>`). Cilium serves the address at the device before the stack | `K4 who answers …`, `K4 raw answers`, `K4 from zeta itself` |
| K5 | A Docker container on a kube node behind an entry address (`172.16.1.105`, published port, the mark rule of run H3) | **VERIFIED-VM**: 6 of 6, `zeta-docker`. Node health with Docker running: node Ready, pods through zeta answer, pod to pod 200 on three nodes. After Docker is removed: pods through zeta answer | `K5 TCP …`, `K5 node health …`, `K5 after Docker is removed` |
| K5 | Does Docker fight with k3s? | **not seen in one try**: Docker added its `FORWARD` chains, the policy stayed `ACCEPT`; Cilium's feeder chain stayed in place | `K5 docker's tables on zeta` |
| K6 | G1: forged pod address through an entry, no guard | **gap still** on 1.20.5: 12 of 12 reach the pods | `G1 no border guard: … pod address …: 0 -> 12` |
| K6 | G1: the border guard | **fix held**: 0 of 12, counter 24 | `G1 border guard …` |
| K6 | G9: the network-header filter | **fix held**: 0 of 12; hits on all three nodes (8, 4, 4). The Ethernet-header filter misses (hits 4, 0, 0), as in round 5 | `G9 … hits` |
| K6 | G7: a misbehaving border | **holds**: unlabelled pod, kubelet and SSH time out; a ClusterIP is refused; control: the labelled pod answers 200 | `G7 …` |
| K6 | G8: a backend's agent restarts | **holds**: 0 failed of 292; 24 of 24 long flows; 3 paths the whole time | `G8 …` |

Counts against round 5 (`2026-12-01/run-g.md`):

| Probe | Round 5 (1.20.3, DelayOpen) | Round 6 (1.20.5, no DelayOpen) |
|---|---|---|
| G1 forged pod address, no guard / guard | 12 of 12 / 0 | 12 of 12 / 0 |
| G4 IPv4, one backend | 0 of 5 | 2 of 5 |
| G4 IPv4, three backends, L4 hash | 0 to 2 of 9 | 2 of 9 |
| G4 MSS clamped | 9 of 9 | 9 of 9 |
| G8 failed requests during an agent restart | 0 of 288 | 0 of 292 |
| G3 failed requests, `timers 3 9` | 11 to 18 | 10 of 146 |
| G3 failed requests, BFD | NOT-RUN | 1 of 202 |
| bgpd aborts | 2 (runs 3, 4) | 0 |

## Probe defects

- `K3 alpha paths to the host entry: 0` counts `nexthop` lines; a single
  path has none. The route was there (6 of 6 answered).
- `K3 zeta drop counters` printed iptables-nft's warning header instead
  of counters. Not needed: K3 answered.

## What it means

1. Deleting `timers delayopen` (O3) removes the aborts and lets BFD run:
   a dead backend now costs about 1 request instead of about 10.
2. Cilium 1.20.5 does not fix IPv4 path MTU for entries; the MSS clamp
   (O1) stays required.
3. A host service on a kube node fits the decided export design (§9 of
   `edge-ecmp.md`): the same backend pieces as on a plain host, nothing
   in Cilium.
4. An entry address and port must have one owner: Cilium always wins and
   the host socket is silently dead. The design's evaluation error (§9.1)
   is needed.
5. A container on a kube node worked in one try; "containers run as
   pods" is not forced by a measured limit. Docker's own forward rules
   stayed harmless here; the `edge` service should still own the mark
   rule and refuse a container kind when the node's forward policy is
   not `ACCEPT`.
6. The forged-pod-address gap (G1) is unchanged on 1.20.5; the border
   guard or the network-header filter stays required.
