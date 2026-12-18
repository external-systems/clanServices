# Field checks on Hetzner Cloud, 2026-12-17 and 2026-12-18

Six cycles on real servers in one location (hel1), run from the
infrastructure clan's test stack. Method and full tables:
external-systems/infrastructure, `documentation/docs/field-checks.md`,
cycles 1 to 6. Facts only. Throughput is iperf3 TCP, 6 to 8 s, one run
each: read the numbers as about, not exact. No address of the test bed
is written here.

## 1. What a Hetzner Cloud network does

| Fact | Cycle |
|---|---|
| A server's public IPv6 /64 is routed to the server, not on-link | 1 |
| On public IPv6 a server may send from any address of its own /64; another server's /64 or a foreign prefix is dropped | 1 |
| On the private network a server may send from its own private address, and from a range that a network route points at this server. Every other source is dropped; on the new network stack (hcnet) the sender gets ICMP "packet filtered" | 1, 3, 6 |
| The private network has no IPv6. MTU 1450; public 1500 | 1 |
| IPv6 in IPv6 (protocol 41) between two servers' public addresses does not pass | 3 |
| The virtual card has no tunnel segmentation offload and one queue | 3 |
| A network route has one gateway. A standby that sends another site's sources while the route points at the active server: 5 sent, 0 arrived | 6 |
| Moving a route to another server is a delete and a create: 7.9 s without an answer | 6 |
| The floating IPv6 /64 is routed to its holder; `floating-ip` moved it through the API; a border's death to a working entry: 26 s | 2 |

## 2. Throughput between two servers

Gbit/s, one stream / four streams.

| Path | 2 shared vCPU | the same on hcnet | 2 dedicated vCPU |
|---|---|---|---|
| Plain TCP, private network | about 9 | 4 to 7 | 8.5 / 9.1 |
| Plain TCP, public IPv6 | 6.9 / 8.9 | 6.0 / 5.1 | 9.0 / 12.5 |
| WireGuard over the private network | 0.85 / 1.10 | 1.28 / 1.44 | 1.57 / 1.89 |
| WireGuard over public IPv6 | 0.80 / 0.94 | 1.18 / 1.34 | 1.11 / 1.42 |
| IPIP, GRE, VXLAN, Geneve, no encryption | 1.1 to 1.3 | 1.7 to 2.0 | 1.5 to 2.0 |
| A range routed by a network route, no tunnel | 5.2 / 9.5 | 5.0 / 5.6 | not run |

The tunnel costs, not the encryption. A WireGuard relay with two or
more cores does not slow one pair; it limits the total: one vCPU
0.8 Gbit/s in total, two shared 1.0, four dedicated 1.4 with the ends
as the limit.

## 3. Pod to pod

| Setup | Gbit/s |
|---|---|
| routed-fabric, leaf, spine, leaf, the spine with one vCPU (cycle 2, rke2 by the services) | 0.51 |
| Native routing, IPv4 by a network route per node (cycle 4, k3s by hand) | 8.8 / 9.7 to 11.6 |
| Native routing, IPv6 from the node's own /64 (cycle 4) | 8.1 / 11.9 to 12.5 |
| Two pods on one node | 10.8 to 12.0 |
| Across two sites, IPv4 through a WireGuard link between two edge nodes (cycle 5) | 0.83 / 0.96 |
| Across two sites, IPv6 direct (cycle 5) | 8.5 / 12.3 |

## 4. What worked by hand on native routing (cycles 4 and 5)

- Hetzner's cloud controller 1.39.3 with only its route controller, the
  kubelet not in external mode and setting `--provider-id` itself.
- The same controller in full form, kubelets in external mode. It needs
  a toleration for every taint and the API server's address, or Cilium
  and the controller wait for each other.
- The route controller deletes every route inside its cluster range
  that is no node's. A range that covered two clusters cost the routes
  between them.
- A node added late: 34 s to running pods; the routes and rules of
  another node were the same before and after.
- IPv4 out for a server without a public IPv4: a `0.0.0.0/0` network
  route to an edge node and a masquerade there.
- One clusterwide Cilium policy "ingress from the cluster only" closed
  the public IPv6 pods to the internet and kept the cluster's traffic.
- Cluster Mesh between two clusters over a NodePort reached through
  the edge nodes. A policy that names the peer cluster lets its pods
  in; it lets its nodes in too.
- An edge entry: an address of the edge node's /64, a WireGuard link to
  each of two backends, an ECMP route, `externalTrafficPolicy: Local`,
  a reply rule on the backends: 12 of 12 requests, both backends, the
  client's address kept.
- A Hetzner Load Balancer from a Service works; it hides the client's
  address.

## 5. Bugs the cycles found in the services

- A NAT64 gateway that is an edge border did not evaluate and then
  dropped the entry (fixed: PRs 92 and 93).
- A first deploy by a live switch cannot rename a card (`match.path`)
  or load Jool: the first install is a boot.
- `netif-drift` sees the route to `172.31.1.1`, the gateway of
  Hetzner's DHCPv4, as drift. Open.
