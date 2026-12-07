# Probe XDP (2026-12-07): can XDP acceleration serve this data plane?

Throwaway suite `probe-xdp` (k3s), branch `probes-2026-12-07-xdp`, never
merged. It is the `k3s-edge` topology and its first two phases, then
phases X1 to X10. Raw lines: `run-1-k3s.txt` (X1 to X8, full run, 498 s)
and `run-2-k3s.txt` (X9, X10, a partial run). Cilium 1.20.5, k3s 1.37.1,
kernel 6.18.59, FRR 10.7.1, netkit, BPF host routing, KPR, SNAT mode,
Maglev. Source read: cilium v1.20.5 (`1501214`).

Question (owner): can Cilium's XDP acceleration (`loadBalancer.acceleration`)
speed up edge ECMP and the BGP LoadBalancer Services, coexist with them,
and be tested in NixOS VMs?

Short answer: **no for Cilium's XDP acceleration, in any mode, while the
fabric is WireGuard (D72).** It breaks a guard (DP-F21) and gains nothing
on the edge path. **Yes for a small XDP program of our own on a border's
uplink** (the border guard and the allowlist, DP-S6, DP-F27): it drops
early, ahead of netfilter, and leaves the VRF's ECMP alone. **Yes, XDP can
be tested in NixOS VM suites**, for behaviour, not for speed.

## What Cilium's XDP does (source, v1.20.5)

- `bpf_xdp.c` runs Cilium's service load balancer (`nodeport_lb4/6`) at
  the driver, on every link in `devices`. It helps one case only: a
  request that must be **forwarded to a backend on another node**. It then
  rewrites the packet and sends it out with XDP_TX or XDP_REDIRECT (docs:
  kubeproxy-free "XDP Acceleration", tuning guide).
- **`externalTrafficPolicy: Local` is handed to tc untouched**
  (`lb_punt_etp_local()` is true in XDP, `bpf/lib/lb.h`; called in
  `nodeport.h` before any translation). Only the source-range check
  (`loadBalancerSourceRanges`) and the wildcard drop run in XDP first.
  Every public Service is eTP=Local (DP-K21, T16), so the edge path gets
  nothing from Cilium's XDP.
- A local backend (eTP=Cluster) is translated in XDP and passed up
  (XDP_PASS) with the pod's address as destination.
- A remote backend is sent with `fib_do_redirect`: XDP_REDIRECT to the
  route's link. Our route to another node's pods is a WireGuard fabric
  link. WireGuard has no XDP transmit, so the redirect fails.
- Modes (`pkg/datapath/xdp`): `native` must attach to every device or the
  agent is fatal (`base.go`: `Failed to compile XDP program`);
  `best-effort` skips the links that refuse; `testing-only` is generic XDP.
  Cilium skips only its own `cilium_wg0`, not our WireGuard links.

## Results

### Which links take XDP in driver mode (X3, on gamma)

| Link | Kind | Driver mode (native) | Generic |
|---|---|---|---|
| `up0` | virtio_net | attaches | attaches |
| `eo-*` (edge tunnel) | WireGuard | **refused**: "Underlying driver does not support XDP in native mode" | attaches |
| `eo-hold` | dummy | **refused** | attaches |
| veth (`vx0`) | veth | attaches | attaches |

The attach and detach did not reset gamma's edge sessions, and the
offloads of `up0` were unchanged. The cluster's `devices` are
`rf…` (fabric WireGuard), `rflo…` (the fabric loopback, a dummy, the
direct routing device), `ei-*` (edge tunnels, WireGuard), `ei-self`
(veth) and `eth1` (beta's uplink, virtio).

### `native` (X5, X9)

Both agents crash-loop (CrashLoopBackOff within 60 s, 4 restarts in
3 minutes): `level=fatal msg="Failed to compile XDP program" error="attaching
XDP program to interface ei-…: … create link: operation not supported"`.
beta's `eth1` got the program before the fatal, and it stayed attached.
The edge path kept serving from the programs already loaded (30 of 30,
both families, the client's address kept). An agent reports Ready before
its loader fails: X5 of run 1 read "ready after 8.7 s", and that was
wrong. A test of a datapath change must watch restarts, not one Ready.

### `best-effort` (X6, X10)

- The agents start. XDP attaches to beta's `eth1` only; alpha has none
  (its `ei-self` veth takes driver XDP alone, X3, but Cilium left it bare;
  the reason was not traced).
- Edge ECMP is unchanged: v4 and v6 both spread over alpha and beta, the
  client's address kept (X6: 10/20, 10/20). The XDP program on `eth1`
  runs on beta's underlay packets (WireGuard UDP of the edge tunnels and
  the fabric); none is a Service packet.
- **An eTP=Cluster frontend through a Cilium-device uplink**: with XDP
  off, an outsider with a forced route to the `web` ClusterIP through
  beta's uplink is refused (X2, X8, X10: 0 of 20). With `best-effort` it
  is served whenever Maglev picks beta's own backend (X6: 7 of 20; X10:
  10 of 20), and fails whenever it picks alpha's (X6: 13, X10: 10).
  - The failures: `xdp_redirect_err … ifindex=3 (eth1) to_ifindex=6
    err=-95` (EOPNOTSUPP), 42 in one round: the redirect into a WireGuard
    link. Remote backends behind XDP are a black hole.
  - The successes bypass the **destination guard** of the source filter
    (DP-K1, DP-F21, D86: only `admin` leaves reach the Service CIDRs,
    judged ahead of Cilium). XDP runs before tcx; Cilium has already
    rewritten the ClusterIP to the pod's address, so the guard never sees
    a Service destination. A forged tunnel-pool source (10.250.9.9) was
    served too (X6).
  - What still holds: the source deny sets (a forged pod source was
    refused in every mode: the source is not rewritten), and the pod
    guard `clan-outside-to-pods`: an **unlabelled** pod's ClusterIP stays
    refused with XDP (X10: 0 of 10). The bypass reaches `clan.lol/outside=allow`
    pods through their ClusterIP, which DP-F21 forbids for a non-admin.

### `testing-only` (X7)

Generic XDP. Edge ECMP unchanged; the ClusterIP round as in `best-effort`
(7 served, 13 failed). Same bypass and black hole.

### Back to `disabled` (X8, X10)

XDP is removed from `eth1`, the ClusterIP is refused again (0 of 20),
edge ECMP unchanged.

### A border guard of our own in XDP (X4)

A short XDP program (`services/k3s/tests/vm/probe-xdp-guard.c`) on the
holder's uplink `up0` (no Cilium device): drop a packet to an entry
address whose source is inside (10.0.0.0/8, 192.168.77.0/24, fd00::/8 in
the probe), pass everything else.

- Forged pod, member and tunnel sources to the entry: 6 SYNs dropped in
  XDP; the nftables border guard counted **0** (nothing reached it).
- Real clients after the attach: v4 15/15 alpha/beta, v6 15/15, the
  client's address kept. The VRF's two ECMP paths stayed (0 s to come
  back). 372 entry packets passed, 396 other packets passed.
- No offload changed on virtio `up0`.

It can only drop or pass: it cannot forward an entry packet into an edge
tunnel (WireGuard has no XDP transmit), so the ECMP forwarding stays in
the kernel.

## Testing XDP in NixOS VM suites

- QEMU virtio_net and veth take driver-mode XDP; every link takes
  generic XDP. A suite can attach Cilium's or its own program and judge
  behaviour.
- Ways to see what XDP did (tcpdump does not see XDP_DROP, XDP_TX or
  XDP_REDIRECT): `kernel.bpf_stats_enabled=1` and `bpftool prog show`
  (`run_cnt`), the program's own counters (`bpftool map dump`), tracefs
  `events/xdp/xdp_redirect_err` and `xdp_exception`, Cilium's
  `cilium-dbg bpf metrics list`, captures on the next hop.
- Not provable in VMs: speed and CPU. The NICs have one queue (XDP_TX
  falls back to a locked queue), and the timing is nested virtualisation.
  A speed claim needs the real NIC.

## Hardware (doc check, not probed)

Cilium's driver table (`Documentation/reference-guides/bpf/progtypes.rst`):
`igb` >= 5.10 and `virtio_net` >= 4.10 have native XDP; `r8169` is not
listed. The fleet: the Hetzner Robot builder has `igb` (native XDP); the
home mini PCs have `r8169` (generic only: little gain). A Hetzner Cloud
machine has virtio_net.

## What this means for the design (for the owner to decide)

1. Cilium's XDP acceleration does not fit while the fabric is WireGuard
   (D72), in any mode:
   - `native` crash-loops every agent (edge tunnels and fabric links are
     always in `devices`);
   - `best-effort` and `testing-only` bypass the destination guard
     (DP-F21) on every Ethernet Cilium device, black-hole eTP=Cluster
     traffic to remote backends, and speed up nothing on the edge path
     (eTP=Local is handed to tc).
   The profile leaves it at Cilium's default (`disabled`), and
   `cilium.helmValues` cannot set it (not a per-cluster key, it throws).
   Stating `loadBalancer.acceleration = "disabled"` in the pkgs profile
   with this reason, and a decisions row, would keep it so.
2. The gain Cilium's XDP is built for (a node forwarding to remote
   backends at the driver) needs Ethernet between nodes (no WireGuard) or
   DSR with IPIP. Both break current rules: encryption on every fabric
   pair (D72) and replies leaving by the holder (edge ECMP §1, DP-F24).
3. Where XDP fits: a border's uplink, with our own program, for the
   stateless drops the border already does in nftables (the border guard
   DP-S6, the allowlist DP-F27, flood drops). The uplink is never a Cilium
   device, so nothing competes for its XDP hook. The gain is cheaper drops
   under a flood (no skb, ahead of the `raw` notrack and the guard chain),
   not faster forwarding. It needs a native driver (igb, virtio_net). Open:
   the guard verifier would have to count an XDP guard; a real-NIC
   benchmark on the builder before any decision.
4. On the backend side nothing changes: entry traffic arrives on an edge
   tunnel (WireGuard), where only generic XDP exists; the tcx source
   filter already reads the network header there.
