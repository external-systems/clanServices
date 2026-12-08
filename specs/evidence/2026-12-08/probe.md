# Probe 2026-12-08: forged node-own sources (C5) and a local user's BGP reset (A1)

Facts only. Branch `probes-2026-12-08`, commit `2af8f47` (two throwaway
phases in `lib/kube-cluster/tests/vm/hostile.nix`, never merged). Run:

```sh
VM_PHASES='the cluster is up|D71|PROBE-' vm-test k3s-hostile --remote --rebuild --quiet
```

k3s, Cilium 1.20.5, FRR 10.7.1 (the pins of `a3e7653`). Topology of
`k3s-hostile`: alpha (server, spine), beta (agent, leaf), eth2 a Cilium
device LAN (192.168.2.0/24) with the outsider at 192.168.2.66, eth1 the
underlay LAN (192.168.1.0/24). Raw lines: `probe-raw.txt`.

The run ends FAILED for a reason outside the probe: under `VM_PHASES`
the kernel still asks for K06d's control, which lives in a skipped phase
(`hostile_finish: 2 verdict(s) without a positive control`). Every probe
phase ran to its end.

## C5: a source equal to the node's own address reaches an unlabelled pod

The outsider sent three TCP SYNs to port 8080 of the unlabelled pod
`web` (10.1.0.46, on beta) through beta's eth2, each with a forged
source on its loopback. Counted on beta's eth2 and inside the pod's
namespace:

| Forged source | On eth2 | At the pod | Source filter hits |
| --- | --- | --- | --- |
| 192.168.2.2 (beta's own eth2 address) | 6 | **6** | +0 |
| 192.168.1.2 (beta's own underlay address) | 6 | **1** | +0 |
| 192.168.2.1 (alpha's eth2 address) | 6 | 0 | +0 |
| 192.168.1.1 (alpha's underlay address) | 6 | 0 | +0 |
| Control: 192.168.2.66 (the real outsider, not forged) | | 0 | |

- FINDING C5-1: a packet from the outside with the receiving node's
  own address as its source passes the source filter (not in its deny
  set) and the pod guard `clan-outside-to-pods` (Cilium classifies it as
  `host`, which the guard admits for kubelet probes). It reaches a pod
  that refuses the real outsider. DP-K1 and DP-S1 do not hold for this
  source.
- FINDING C5-2: another node's underlay or device address is refused
  (not in Cilium's ipcache as a node: the node IP is the fabric
  loopback).
- FINDING C5-3: the underlay address of beta (on eth1, not a Cilium
  device) reached the pod once in six; the device address every time.
  Not explained; both are local addresses of beta.
- `cilium-dbg ip get <address>` exits 1 for all four (the subcommand
  form is not right for 1.20.5); the identity was not printed. The
  packet count is the finding.
- The attack is blind (the pod's answer goes to beta's own host), but
  it delivers payloads to pods that are closed to the outside: a UDP
  service, or the first packet of any protocol.

## A1: an unprivileged user on a leaf resets its BGP sessions

On beta, `setpriv --reuid=65534 --regid=65534 --clear-groups nc -z -w 3
<alpha's link address> 179`, once for IPv4 and once for IPv6. `nc`
connected (rc 0) both times. alpha's `show bgp neighbors json`, before
and 5 s after:

| Neighbour (beta's link address) | connectionsDropped before | after | State after |
| --- | --- | --- | --- |
| 198.19.188.89 | 0 | 1 | Established |
| fd2a:…:cb8f | 0 | 1 | Established |

No other neighbour changed. FINDING A1: any local user of a fabric member
resets that member's sessions with its spine (graceful restart reads
the second connection as a peer restart, upstream fact F23d). With GR
the routes are kept and the sessions come back in seconds; a loop of
connects keeps them restarting.

## Side observation

LB-IPAM gave the first `web` Service `172.16.1.0` and `fd11:1::`: the
network address of the IPv4 pool and the subnet-router anycast address
of the IPv6 /64. They work as routed host routes in the fabric.
