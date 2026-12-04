# Run E: paths (probes 11 to 15)

- Branch `probes-2026-11-30-de`. Suite `probe-paths-e` (the two-site fixture of
  run D) for probes 11, 12, 13, 15; probe 14 and the pod part of 13 are a
  phase of `k3s-data-plane` (pending).

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1 | `probe-paths-e` | **passed** (307 s script) | raw: `run-e-1.txt` |

### Probe 11 verdict: VERIFIED-VM, holds (42 of 42)

- `traceroute -n` (UDP) to each loopback: the destination drops the probe
  (no port-unreachable comes back), so the last line is always `*`; every
  spine on the way answers with time-exceeded from its loopback
  (home `198.18.113.165`, hrobot `198.18.75.192`).
- Read as "answering spines + 1": **42 of 42 ordered pairs equal the graph's
  shortest path**, no gap in the middle. Examples: h1 -> h2 via home (2);
  h1 -> c1 via home, hrobot (3); dual -> dual2 via home (2); c1 -> h1 via
  hrobot, home (3). Leaves never relay (DP-F2), spine to spine is one hop.
- IPv6 h1 -> c1: two answering hops, same shape.
- DP-F13: `proven` (method note: a stricter probe adds an ICMP echo
  traceroute so the last hop shows too).

### Probe 12 verdict: VERIFIED-VM, holds

Packets of each flow seen on each spine (20 pings + a TCP probe):

| Flow | home | hrobot | Verdict |
|---|---|---|---|
| h1 -> h2 (same site home) | 44 | **0** | stays home |
| dual -> h1 (h1 is home-only) | 44 | **0** | shortest path, home |
| dual -> c1 (c1 is hel-only) | **0** | 44 | shortest path, hrobot |
| dual -> dual2 (both attach both) | 44 | 0 | one spine |
| h1 -> c1 (cross-site, control) | 44 | 44 | both, as it must |

DP-F14: `proven` with T1 (machines at home attach the home spine only).

### Probe 13 verdict (fabric): VERIFIED-VM, holds

- 42 of 42 pairs carry a full-size packet in both families with
  do-not-fragment (`ping -M do -s mtu-28`, IPv6 `mtu-48`) at the egress link's
  MTU; `mtu + 1` is refused locally (the sender knows its MTU).
- Underlay MTU 1500. Pod MTU: the `k3s-data-plane` phase (pending).

### Probe 15 verdict: VERIFIED-VM (relative numbers, one host)

| Path h1 -> home, iperf3 10 s | Gbit/s | Retransmits | RTT avg |
|---|---|---|---|
| fabric (loopback to loopback) | 0.611 | 687 | 0.901 ms |
| plain WireGuard, hand-made, same MTU, no FRR | 0.660 | 1027 | 0.966 ms |
| underlay, no encryption | 0.723 | 713 | 0.505 ms |

- fabric / plain WireGuard = **0.926**; plain WireGuard / underlay = 0.913.
  The fabric costs about 7 % against plain WireGuard on a direct link, same
  RTT. VM numbers, 1 vCPU leaves: relative only. Floor: owner (DP-F20).
| 2 | `k3s-data-plane` + phase `probe E14/E13` | **passed** (531 s script) | raw: `run-e-2.txt`. Two probe defects (below); rerun `E14b` queued |

### Probe 14 (run 2): VERIFIED-VM in part

- cilium-config: `routing-mode native`, `enable-wireguard` and `enable-ipsec`
  unset (no Cilium encryption), `enable-bpf-masquerade true`, `mtu 1404`,
  devices `rflo… rf… eth1`. (`tunnel-protocol vxlan` is present but unused
  under native routing.)
- Agent on both nodes: `Routing: Network: Native  Host: BPF` (BPF host
  routing in use, no legacy fallback). No `cilium_vxlan/geneve/wg/ipip`,
  `tunl`, `sit` or `gre` link on either node.
- Cross-node pod flow (3 x 50 KB): **0 pod-addressed packets in clear on the
  underlay** while 842 WireGuard packets carried it: one encryption, by the
  fabric.
- DP-F19: a same-node pod flow put **0 packets** on eth1 and on the fabric link.
- Defect: the capture INSIDE the fabric link filtered on the web pod on alpha,
  not the client pod, so its 0 (and the 0 encapsulated) is not a result yet.

### Probe 13, pod part (run 2): inconclusive

- A 1 MB body pod(beta) -> pod(alpha) arrives whole (1000000 bytes).
- Host -> far pod `ping -M do` at the pod MTU (1404): False in both families,
  both directions. No small-ping control in run 2: the pods may simply not
  answer ICMP from a host. Run E14b adds small-ping and TCP controls.
| 3 | `k3s-data-plane` + phase E14b (fixed filter, controls) | **passed** (533 s script) | raw: `run-e-3.txt`; prototype (runs D and E) `run-de.patch` |

### Probe 14 verdict: VERIFIED-VM, holds

- Inside the alpha-beta fabric link, a cross-node pod flow shows **173
  packets whose outer header is the pod addresses** (client pod to web pod):
  nothing wraps them. **0** VXLAN, Geneve, IPIP, GRE, SIT packets inside the
  link. **0** pod-addressed packets in clear on the underlay, while 712
  WireGuard packets carried the flow: one encryption, by the fabric link.
- BPF host routing on both nodes (`Host: BPF`); no Cilium encryption; no
  tunnel device. Same-node pod flow: 0 packets on eth1 and the fabric link.
- DP-F15 and DP-F19: `proven` (k3s).

### Probe 13, pod part: a GAP (host to remote pod at the pod MTU)

| alpha host -> pod on beta (and back) | v4 | v6 |
|---|---|---|
| small ping (control) | True | True |
| TCP to the pod's port (control) | True | - |
| ping `-M do` at the pod MTU (1404) | **False** | **False** |

- Same in both directions. Pod MTU 1404 = fabric link MTU 1404 (underlay
  1500 minus 96). A full-size packet with DF between a node and a remote pod
  does not arrive; a 1 MB TCP body pod to pod arrives (TCP sizes itself).
- DP-F16 "no black hole by size" is `broken` for host-to-remote-pod at the
  advertised pod MTU (UDP or ICMP at full size would vanish). Cause not
  isolated (candidates: a route MTU Cilium sets below 1404, or an overhead
  counted twice). Probe next: `ip route get <pod>` with `mtu`, a size sweep
  (`-s` 1300..1376) to find the real limit, and pod-to-pod UDP at full size.
