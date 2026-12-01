# Research: Cilium's reply path for an external ECMP router (2026-12-01)

Primary sources only (Cilium issues, PRs and source at v1.20.3; the
kernel's `net/core/filter.c`; FRR source). VERIFIED = quoted.

| Fact | Status | Source |
|---|---|---|
| The pod-side FIB lookup honours ip rules (`BPF_FIB_LOOKUP_DIRECT` dropped "so that IP rules are respected") | VERIFIED | cilium/cilium PR 18585 (merged 2022-01) |
| **`to-netdev` does a second FIB lookup after reverse NAT, with the VIP as source, and redirects when the packet is on the wrong interface** ("do a FIB lookup that considers the desired source IP. And redirect …") | VERIFIED | PR 26638 (merged 2023-08); `bpf/lib/nodeport_egress.h` lines 511–519, `bpf/lib/nodeport.h` lines 238–260 at v1.20.3 |
| A local backend's reply gets `node_port` (reverse NAT in `bpf_lxc`) only with SRv6 | VERIFIED (source) | `bpf/bpf_lxc.c` line 2282 at v1.20.3 |
| Open: enable the reverse NAT in `bpf_lxc` for every NodePort build (same-device path skips the next hop's MAC) | VERIFIED | issue 50064 (open) |
| Open: **a local backend's reply leaks the pod IP when the client sits behind an interface Cilium does not manage** | VERIFIED | issue 49587 (open) |
| Maintainer: "BGP or L2 announcement doesn't control outgoing traffic" | VERIFIED | issue 40521 (closed, not planned) |
| No flag sends replies out the ingress interface | UNCLEAR (none found; PR 35298 covers ENI parents only) | |
| Kernel `bpf_fib_lookup` follows rules and picks a multipath member, nexthop objects included (since v5.3) | VERIFIED | `net/core/filter.c`; commit 5481d73f8154 |
| Cilium drops on any FIB result but SUCCESS/NO_NEIGH (`DROP_NO_FIB`, code in ext_err); an L3 device skips L2 | VERIFIED (source) | `bpf/lib/fib.h` at v1.20.3 |
| Cilium's FIB lookups pass L4 ports as 0: ECMP picks by L3 only | VERIFIED | PR 45608 (open) |
| `bpf_fib_lookup` fails with `FWD_DISABLED` when forwarding is off on the device | VERIFIED | `net/core/filter.c` |
| FRR: hidden `no zebra nexthop kernel enable` installs plain multipath routes | VERIFIED (source) | `zebra/zebra_vty.c` |
| Cilium's DSR modes need a Cilium node as the load balancer | VERIFIED | docs.cilium.io kube-proxy-free |
| Cilium's docs do not describe the return path behind an external router | UNCLEAR (not documented) | docs.cilium.io BGP control plane |

## What it means for edge ECMP

- The reply reaches the right edge tunnel **when it passes through a
  Cilium device**: that device's `to-netdev` reverse-NATs and looks up
  again by the VIP source, which honours `from <VIP> lookup <entry
  table>`, and redirects to that tunnel.
- So the per-entry anchor design works, and the backend picks the
  holder per entry. What it needs:
  1. per-entry rules `from <entry VIPs> lookup <entry table>` on every
     backend (runs 12 to 14 had removed them: the second lookup found
     no route and Cilium dropped the reply);
  2. the reply's first hop (by pod source, the node's normal routing)
     must be a Cilium device: the node's uplink (a normal Cilium node),
     or on a border, whose uplink is no Cilium device, the self link.
- Without (2) the pod IP leaks (issue 49587). Without (1) the reply is
  dropped.
- Pod egress keeps its normal path on non-border nodes.
- ECMP choice by Cilium is L3-only (pod IP, then VIP): a stated limit
  until PR 45608.
