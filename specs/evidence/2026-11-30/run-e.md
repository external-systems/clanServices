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
