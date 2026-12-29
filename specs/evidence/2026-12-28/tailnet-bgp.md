# Probe G with BGP: routes by themselves, elastic workers, real servers

2026-12-28 and 29. Continues `tailnet-g.md`. Three places: network namespaces
(`tailnet-probes/ns/`), VMs (`tailnet-probes/bgp-cilium.nix`) and a throwaway
k3s cluster on three shared cloud servers with a private network between them.
Versions: Headscale 0.30.0-beta.1, Tailscale 1.106.5, FRR 10.7.1, Cilium 1.20.5
(netkit), k3s 1.36.7. Tailnet MTU 1390 on the servers.

## What works

- **BGP writes the routes.** Cilium announces the Service address to the FRR of
  its own node, that FRR to the entries, over the tailnet. The entry accepts
  workers it does not know (`bgp listen range` on the tailnet range) and
  installs ECMP for both families. Its configuration names no worker.
- **No neighbour entry.** One multipoint `ip6tnl` device per machine
  (`mode any`, remote `::`) carries both families; the next hop is the worker's
  tailnet IPv6 address, for IPv4 too (RFC 8950). It replaces GRE and the
  neighbour service of the plan. Overhead 40 bytes (GRE: 24).
- **An entry can be a cluster node** and serve from its own pods: 90 of 90
  requests per family, spread over all three nodes, the client's address kept.
- **A new worker joins with no deploy.** New name, empty disk; it knows a key,
  the API address and the entries' addresses. About 65 s from its first command
  to its first request, 25 s of it Cilium compiling BPF, 20 s image pulls.
  Nothing ran on another machine. 0 of 741 requests lost.
- **The relay works.** With UDP blocked a worker moved to DERP within 0.5 s
  (4 of 297 requests lost) and kept its long connections. 0.2 to 0.4 Gbit/s.

## Native against tunnel mode, on the servers

Pods on two servers, 4 s per run, the same address pools, pods and queue; only
the routing mode changed. Order: native, VXLAN, Geneve, native.

| | Gbit/s | cores, sender | cores, receiver |
|---|---|---|---|
| private network, host, no tailnet | 6.4 to 7.0 | 0.7 to 0.9 | 1.0 to 1.4 |
| native | 4.3 to 5.2 | 2.8 to 3.7 | 3.3 to 4.1 |
| native, first half of the first run | 2.6 to 2.7 | 1.4 to 1.7 | 2.1 to 2.6 |
| VXLAN | 0.45 to 0.54 | 2.8 to 3.4 | 2.6 to 3.1 |
| Geneve | 0.45 to 0.49 | 2.6 to 3.1 | 2.8 to 3.2 |

- Native is five to ten times faster at the same or less CPU per second. The
  factor of two inside native is the shared servers, not a setting.
- Small packets (UDP, 200 bytes) and idle latency (1.3 to 1.5 ms) are the same
  in both modes.
- Reading, not measured: a tunnel inside the tailnet stops the kernel from
  handing large merged segments to `tailscale0`, so every packet is encrypted
  and written alone. The reply tunnel of G has the same limit, see next.

## Public traffic, on the servers

The same in native and VXLAN mode, because it takes the same path.

- Downloads: about 0.65 Gbit/s **per worker** (its reply tunnel); two workers
  1.3 to 1.4. The entry's own pods need no tunnel: 0.6 Gbit/s and more per
  connection, 3.5 for one alone.
- Short requests, a new connection each, 64 at once: 7,100 to 9,000 a second,
  p50 3 ms, p99 13 to 34 ms. The entry used 6.6 to 8.1 cores, a worker 5.2 to
  6.0, pods included.

## Joins, leaves and deaths

25 requests a second and 40 long connections, on the servers. "Innocent" is a
connection on a worker that did not change.

| Event | requests lost | long connections dead, plain ECMP | with the helper |
|---|---|---|---|
| a worker withdraws | 0 or 1 | its 10, and 9 innocent | its 13, 0 innocent |
| a worker comes back | 0 | 18 innocent of 40 | 0 |
| a worker goes silent | 5 or 6, within 1 s (BFD) | its 9, and 9 innocent | 9 of its 12, 0 innocent |

- The kernel recomputes a plain ECMP group on every change, so healthy flows
  move to another worker and die there.
- FRRouting/frr#22330 (resilient groups, merged, not released) does not help:
  7 of 31 flows moved, because BGP makes a new group for each change.
- **The helper** (`tailnet-probes/keep.sh`): a 25 line loop on the entry. FRR stays the authority; the
  helper copies its next hops into one resilient group that it edits in place.
  A hop that is gone is deleted (`ip nexthop del`), not left out: leaving it
  out keeps its busy buckets on it and lost 30 requests.
- FRR adopts nexthop objects that it did not make and restores them when they
  are deleted. On an entry with the helper: `no zebra nexthop kernel enable`,
  and the helper's route in its own table, or FRR withdraws its own route.

## Private against public path, and etcd, on the servers

Tailnet MTU 1360, host to host, three rounds in changing order. The path was
forced, and checked before and after each run.

| Path under the tailnet | Gbit/s | cores, sender |
|---|---|---|
| private network | 2.4 to 2.8 | 1.5 to 1.8 |
| public IPv4 | 4.6 to 5.6 | 2.7 to 3.4 |
| public IPv6 | 5.3 to 5.7 | 3.1 to 3.4 |

- The private network is **half as fast** for Tailscale. The reason is not known:
  both cards show the same driver, features and queues. It may also explain the
  factor of two in the native runs above, where the path was not checked.
- Direct paths came up on IPv4 with Tailscale's port closed in the provider's
  firewall, and on IPv6 with it open.

Writes through the API, one after another, three servers with embedded etcd:

| | p50 | p99 |
|---|---|---|
| tailnet, idle | 3.8 ms | 5.3 to 6.2 ms |
| tailnet, 5.8 Gbit/s beside it | 4.1 ms | 7.1 ms |
| private network without tailnet, idle | 3.1 ms | 4.9 ms |
| the same, 8.0 Gbit/s beside it | 6.0 ms | 11.5 ms |

No leader change, no late heartbeat, no failed proposal in any run.

## The whole chain in VMs, native mode

`bgp-cilium.nix`, `peering = "frr"`, two entries outside the cluster, plain
ECMP, 20 requests a second. The run ended with rc 0.

| Event | requests lost | route changed after |
|---|---|---|
| an ephemeral worker joins | 0 of 3600 | |
| it leaves with notice | 0 of 400 | 0.6 s |
| a worker crashes | 1 of 600 | 0.5 s |
| an entry crashes, the address moves at once | 1 of 600 | |

- After the entry's death the other entry answered 30 of 30 per family, with the
  client's address. The test moved the public address itself, at the moment of the
  crash: a provider's API adds its own time on top.
- A worker reachable only through the relay kept serving, and went back to the
  direct path by itself.
- zebra logs `RTM_NEWNEIGH ... Invalid link address` for every next hop on the
  `ip6tnl` device. No effect was seen; the service should not alert on it.

## What the service must set

- Headscale's policy must name protocols 4 and 41: `"*"` means TCP, UDP and
  ICMP only. Tested: `["*" "4:*" "41:*"]` passes both families.
- FRR, entry: `disable-connected-check`, `capability extended-nexthop`,
  `bestpath as-path multipath-relax`, `allow-martian-nexthop`,
  `maximum-paths 64`, and the metric on `default-originate route-map`, or
  replies use every entry at once.
- FRR on every node, not Cilium alone: Cilium has no BFD (cilium#22394) and
  cannot install the reply route.
- Worker: a point-to-point `ip6tnl` per entry for replies. Cilium's fast path
  hands over packets without a route, which a multipoint device drops. Its MTU
  is 14 more than the pods', or Cilium's lookup refuses full packets.
- The worker's uplink is a Cilium device, the entry's is not. The entry's own
  pods answer through a veth pair with one end a Cilium device; a tunnel to
  itself does not work.
- No `suppress_prefixlength` rule: the IPv6 lookup of a BPF program ignores it.
- `tailscale0` has a queue of 500 packets and pods overflow it: 10000.
- Clients always speak TLS to a relay. `derper -dev` never works.
- tailscaled announces the pod addresses of a node as its own endpoints.

## Other daemons

BIRD 3 has listen ranges, BFD and extended next hops, but no kernel nexthop
objects, so no resilient group either. Nothing it does better matters here:
FRR stays.

## Not shown

- The move of a public address between entries on the servers, and what long
  connections do when an entry dies (not measured in the VMs either).
- More than three workers, and traffic for hours.
- Why the private network is slower for Tailscale.
