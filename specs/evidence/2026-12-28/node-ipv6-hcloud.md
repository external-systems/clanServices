# IPv6 between nodes in WireGuard, on real Hetzner Cloud servers (D260)

2026-12-28. A k3s cluster of three servers, each server, border and
backend, on a site of kind `hcloud`; Cilium 1.20.5, native routing,
netkit. Deployed one server at a time with a reboot each, from the
branch of PR #158. Everything below was run on that cluster.

## What works

| Question | Before | After |
| --- | --- | --- |
| Pod to pod, all 9 pairs of nodes, IPv4 | ok | ok |
| Pod to pod, all 9 pairs of nodes, IPv6 | same node only | ok |
| A Service with `RequireDualStack` | refused by admission | taken; 12 of 12 requests on each family from each node, pods of all three nodes answer |
| A pod to the cluster's own public IPv6 address | 4 of 15 | 15 of 15 from each node |
| A pod to the cluster's own public IPv4 address | not measured | 15 of 15 from each node |
| Cilium's cluster health | 1/3 reachable | 3/3 reachable on every agent |
| Cilium's routing mode | native | native |
| Pod MTU | 1434 | 1374 |

The move of both public addresses, when their holder rebooted: a client
on the internet asked each address about every half second. IPv4: 0 of 235
requests failed. IPv6: 1 of 234, a gap of 3.3 s at most.

## Speed, pod to pod between two nodes

iperf3, 6 s each, two runs.

| Path | Before (MTU 1434) | After (MTU 1374) |
| --- | --- | --- |
| IPv4, 1 TCP stream | 5.5 and 4.6 Gbit/s | 5.5 and 4.5 Gbit/s |
| IPv4, 4 TCP streams | 8.2 and 8.6 Gbit/s | 8.6 and 6.9 Gbit/s |
| IPv6, 1 TCP stream | no path | 0.87 and 0.88 Gbit/s |
| IPv6, 4 TCP streams | no path | 0.86 and 0.90 Gbit/s |

- The smaller MTU costs IPv4 nothing that two runs can show.
- IPv6 between two nodes reaches about 0.9 Gbit/s, whatever the number
  of streams. The next section looks for the reason.

## Why IPv6 is slower: packets per second

The servers have 16 shared vCPUs. Each virtio card has one receive
queue, and the kernel is 6.18.

| Measurement between two nodes, private network | Result |
| --- | --- |
| Plain UDP, 1322-byte payload, sent one by one | 2.8 Gbit/s sent, 1.3 to 1.4 received, 124 to 130 thousand packets/s |
| The same, sent in batches of 40 (UDP segmentation offload) | 2.9 to 3.0 Gbit/s sent, 1.3 to 1.4 received |
| What the receiver's card is handed, sampled for 40 s | 127 to 149 thousand packets/s; no drop counted in card, ring or softnet; busiest core 50 to 54% |
| The same with `rx-udp-gro-forwarding` | 142 to 145 thousand packets/s; busiest core 23 to 26% |
| WireGuard, TCP on IPv6 | about 0.9 Gbit/s, near 80 thousand packets/s (computed) |

- About 145 thousand packets a second arrive, and the rest is lost
  before the guest sees it. No setting of the guest can lift that. TCP
  on IPv4 is far faster, most likely because the provider hands TCP on in
  merged segments; it cannot merge a tunnel's UDP.
- WireGuard stays below that limit. What holds it there was not found.
- A public card was sampled once, on a smaller server: 97 thousand
  packets/s at most. Nothing says that the public path is faster. A link
  over it would allow a pod MTU of 1424, about 4% more per packet; it
  was not built.

## Host tuning: no setting worth adopting

iperf3, Gbit/s, 4 s after 1 s of warm-up, two rounds, set on both nodes
and put back afterwards. Two runs of the test, each with its own
baseline.

| Setting | IPv6, 1 stream | IPv6, 4 streams | IPv4, 1 stream | IPv4, 4 streams |
| --- | --- | --- | --- | --- |
| Test 1: as it is | 0.83, 0.78 | 0.89, 0.86 | 5.3, 4.7 | 8.5, 7.7 |
| RPS on the private card, all cores | 0.83, 0.89 | 0.90, 0.95 | 5.1, 5.1 | 8.5, 7.3 |
| RPS on the WireGuard link | 0.90, 0.81 | 0.90, 0.88 | 5.1, 5.0 | 6.4, 8.5 |
| RPS on both | 0.95, 0.88 | 1.03, 0.87 | 5.2, 4.1 | 7.6, 8.5 |
| Threaded NAPI on the card | 0.92, 0.77 | 0.95, 0.75 | 4.1, 4.8 | 9.4, 9.2 |
| Threaded NAPI and RPS on the link | 0.91, 0.89 | 0.86, 0.88 | 5.5, 4.3 | 6.8, 8.6 |
| Test 2: as it is | 0.78, 0.84 | 0.84, 0.89 | 5.2, 4.8 | 8.2, 7.8 |
| `rx-udp-gro-forwarding` on the card | 0.79, 0.88 | 0.87, 0.90 | 5.2, 5.1 | 8.3, 7.4 |
| The same and RPS on the card | 0.89, 0.89 | 0.96, 0.96 | 5.1, 4.5 | 8.1, 9.3 |
| WireGuard's NAPI not threaded | 0.80, 0.78 | 0.90, 0.89 | 5.5, 4.7 | 7.8, 8.2 |
| All three | 0.87, 0.80 | 0.96, 0.89 | 5.4, 5.3 | 8.8, 7.0 |

The best one, UDP GRO forwarding with RPS, gives about 10% on IPv6,
close to the spread of the runs, and DP-H4 keeps UDP GRO forwarding off a
Cilium device. Nothing is adopted. BBR or cubic makes no difference
beyond 0.1 Gbit/s.

## What others found

- Cloudfleet measured WireGuard on dedicated-vCPU servers of the same
  provider: 3.1 to 3.8 Gbit/s on the private network, 4.2 to 4.5 on the
  provider's new network stack (`hcnet`, beta, switched per server). TCP
  into one server fell there from about 17.5 to 10 Gbit/s, because the
  new stack does not merge incoming packets. It used the userspace
  `wireguard-go`, so the numbers do not compare one to one.
  <https://cloudfleet.ai/blog/cloud-native-how-to/2026-11-hetzner-new-network-stack-benchmark/>
- The provider's description of that stack:
  <https://docs.hetzner.com/cloud/technical-details/hcnet/>
- One WireGuard peer is one UDP flow, so RPS cannot spread it:
  <https://github.com/meehien/linux-bpi/issues/128>

## The provider's new network stack (`hcnet`, beta)

Switched per server in the provider's console. Two of the three servers
were switched, one after the other. Each was unreachable for 4 to 5 s,
and its open SSH connections survived. The switch outlives a reboot. The
cards still have one receive queue.

iperf3 between the two, Gbit/s, mean of both directions and three rounds
(lowest to highest):

| | Old stack | One server switched | Both switched |
| --- | --- | --- | --- |
| IPv6, 1 stream | 0.87 (0.82 to 0.92) | 0.91 (0.87 to 0.95) | 1.02 (0.93 to 1.08) |
| IPv6, 4 streams | 1.02 (0.98 to 1.07) | 0.99 (0.93 to 1.07) | 1.01 (0.85 to 1.15) |
| IPv4, 1 stream | 5.42 (4.66 to 6.41) | 5.94 (4.78 to 7.58) | 7.09 (6.36 to 7.50) |
| IPv4, 4 streams | 8.82 (7.32 to 10.97) | 8.72 (7.61 to 10.44) | 7.27 (6.03 to 7.76) |

- The packet limit is gone: a card is handed up to 312 thousand
  packets/s of plain UDP, where it was about 145.
- WireGuard does not use that. It stays near 85 thousand packets/s, with
  one core of the receiver 98 to 100% in softirq. The profile is flat:
  the outer packets' way through the card, nftables, BPF and routing.
  Receiving in the host in place of a pod gives the same speed.
- Tuning again, three rounds, one direction, mean in Gbit/s for IPv6 with
  1 and 4 streams: as it is 0.94, 0.96; UDP GRO forwarding 0.96, 0.98;
  RPS off the interrupt's core 0.89, 0.94; both 0.86, 0.89; UDP GRO
  forwarding with threaded NAPI 0.86, 0.93. RPS moves the full core and
  does not empty it. Nothing is adopted.
- The public addresses moved from one switched server to the other when
  the holder rebooted: 0 of 465 requests failed on each family.

## Found on the way: a host's connections to its own IPv6 pods

Cilium's IPv6 health check of a node's own endpoint failed now and then,
on both network stacks. A border's rule at 951 sends everything from its
own pods' range out by the self link, and the host's own address towards
its pods is in that range. A connection starts well and is lost when the
kernel looks its path up again. After a rule was added and removed, 3 of
3 open connections were lost on two servers; with a rule for the own
range at 940, 0 of 3. IPv4 is not affected. `edge` now sets that rule,
and `k3s-native-edge` tests it with a control.

## Kernel WireGuard against `wireguard-go` and Tailscale

Between the two switched servers, on the private network, with the tunnel's
end in a network namespace of its own. iperf3 between the hosts, not
between pods, three rounds, lowest to highest in Gbit/s. `wireguard-go`
0.0.20250522, Tailscale 1.106.5 with a Headscale server.

| | IPv4, 1 stream | IPv4, 4 streams | IPv6, 1 stream | IPv6, 4 streams | IPv6, 4 streams, reverse |
| --- | --- | --- | --- | --- | --- |
| Kernel, MTU 1390 | 0.90 to 1.04 | 0.95 to 1.08 | 0.93 to 1.03 | 0.94 to 1.04 | 0.97 to 1.01 |
| `wireguard-go`, MTU 1390 | 2.64 to 2.80 | 2.82 to 2.94 | 2.51 to 2.76 | 2.50 to 2.88 | 2.47 to 2.62 |
| Tailscale, MTU 1280 | 2.37 to 2.60 | 2.32 to 2.66 | 2.39 to 2.60 | 2.40 to 2.69 | 2.03 to 5.25 |

- `wireguard-go` takes 259 thousand packets/s from the card with the
  busiest core at 55%; the kernel's link takes 78 thousand with one core
  at 100%. It reads and writes the socket in batches (UDP GRO and GSO).
- 259 thousand is more than the old network stack handed on (about 145),
  so the gain needs `hcnet` on the receiving server. Not measured on the
  old stack.
- Tailscale connected directly over the private network. Its first
  packets went through the relay.
- Not tested: pods over such a link, a restart of the program, and its
  behaviour when the CPU is busy. A userspace link goes down with its
  process; the kernel's does not.
- Tailscale left its routing rules (5210 to 5270) behind after
  `tailscaled --cleanup`; they were removed by hand.
