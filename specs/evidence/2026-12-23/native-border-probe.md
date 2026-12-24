# A native site whose servers are border and backend at once

VM probe, 2026-12-23, on the remote builder. Main at `18f916a`; the
patch also applies at `7a1a024`.

- Prototype: `native-border-probe.patch` (two suites, `native-border-u`
  and `native-border-e`, one file). Raw lines: `native-border-u.txt`
  (run 4) and `native-border-e.txt` (run 7), the last run of each;
  `native-border-e-local-rule-at-0.txt` is run 6 of variant E, before
  the `local` rule was moved (see "What had to be set on the hosts").
- Both suites end with their marker and exit 0. They are probes: a
  phase that fails prints its lines and the run goes on.
- The question (owner, 2026-12-23; `specs/production-target.md` R4, R9):
  three k3s servers are each server, edge border and edge backend, in a
  native site (form A). Which entry design works there, and what does
  Cilium's host firewall guard?

## Setup

- Three k3s 1.36 servers (embedded etcd), `n1` to `n3`. The shipped
  Cilium 1.20.5 manifest with `ipam=kubernetes`, native routing, both
  families, no tunnel, BPF masquerade for IPv4 only, the host firewall
  on. Each node writes both pod blocks into its own `spec.podCIDRs`.
- `provider` stands in for the cloud:
  - public card: a /32 and a /64 per node, the /64 routed to the node's
    link-local address; gateway `fe80::1`;
  - private card: IPv4 only, MTU 1450, a /32 per node and one route per
    node's IPv4 pod /24;
  - a floating IPv4 address and a floating IPv6 /64, routed to one
    holder;
  - a source filter by sender MAC: a node may send its own address and
    /64, on the private card its address and pod /24, and only the
    holder the floating ranges. Every other source is dropped and
    counted.
- `client` sits behind `provider`.
- The IPv6 pod block of a node is a /80 of its own public /64.
- Variant `u`: the public card is a Cilium device (`eth1 eth2 ei-+`).
- Variant `e`: the public card is no Cilium device (`eth2 ei-+`); VRF
  `edge`, self link, reply tables and the pods' way out as in
  `specs/edge-ecmp.md` §4 and §5, without the IPv6 masquerade.
- Stand-ins, the mechanism under test is the same: static ECMP routes
  and static reply tables where `edge` uses BGP and BFD; no border
  guard, no `notrack`, no MSS clamp; the NixOS firewall is off, so every
  drop is Cilium's or the provider's.

The real `edge` service could not be used: a backend must be a
`routed-fabric` member (`services/edge/default.nix`, the assertion
"these backends are no routed-fabric member": its announcement, AS
number and tunnel MTU come from the fabric's export), and the kube
services render multi-pool IPAM and read `node_transport` from the
fabric only.

## Findings

| # | Question | Variant | Result | Mechanism |
|---|---|---|---|---|
| 1 | Pod to pod across nodes, both families, the pod's address kept | U, E | proven | IPv4 by the provider's route per node on the private card, IPv6 through the public card and the provider. 0 packets dropped by the provider's filter |
| 2 | Pod to the internet on IPv6 with its own address | U, E | proven | No masquerade for IPv6; the provider accepts the node's /64 |
| 3 | Pod to the internet on IPv4, hidden behind the node | U | proven | Cilium's BPF masquerade on the public card; the client saw the node's public address |
| 4 | The same on a variant E border (self link, VRF, nftables masquerade at the uplink) | E | proven, once the `local` rule is behind the VRF's rule | Cilium hides the pod behind the self link's address, the VRF forwards it, nftables hides it behind the node's public address. With `local` at pref 0 the VRF drops the packet (run 6) |
| 5 | U(a): the floating address with a backend on the holder | U | proven, IPv4 and IPv6 | Cilium serves it on the public card with `externalTrafficPolicy: Local`; 12 of 12 per family, the client's address kept, the reply leaves by the same card |
| 6 | A local entry (D165): the provider moves the addresses to another node that has a backend, nothing else changes | U | proven, IPv4 and IPv6 | 12 of 12 per family before (served by `n1`) and after (served by `n2`); no rule, no table, no tunnel; 0 dropped by the provider |
| 7 | U(b): backends only on other nodes | U | refused, as expected | Cilium answers the SYN itself with ICMP unreachable from the floating address (the client: "could not connect" after 1 ms). Not counted as a drop |
| 8 | U(c1): a rule `iif <uplink> to <floating> lookup <edge table>` | U | failed | Cilium's tcx program on the uplink answers (7) before any route lookup; the tunnels saw no packet |
| 9 | U(c2): an nftables `netdev` ingress hook that forwards to a veth | U | failed | The hook's counters stayed 0: tcx runs before the netfilter ingress hook |
| 10 | U(c3): an XDP program ahead of Cilium that hands the floating ranges to a veth into the VRF; ECMP over the edge tunnels and the self link | U | proven, IPv4 and IPv6 | 18 of 18 per family over three nodes, the client's address kept, replies through the holder, 0 dropped by the provider. Needs `rp_filter` 0 on the VRF's links (IPv4 failed with the loose mode the hosts booted with). Cilium left the program attached |
| 11 | Cilium's DSR or hybrid mode with the reply forced through the holder | U | not run | Read only: DSR without Geneve sends the client's source between nodes, which the provider drops |
| 12 | E: the entry on a node that is border, backend and server | E | proven, IPv4 and IPv6 | 18 of 18 per family over three nodes, and 12 of 12 with backends on the other two nodes only; the client's address kept, 0 dropped by the provider. IPv4 needs the `local` rule moved (below) |
| 13 | E: the border's IPv6 pods reach the internet and other nodes' pods with their own address | E | proven | Through the self link and the VRF, no masquerade |
| 14 | E: inbound to a pod's public IPv6 address arrives on the uplink Cilium does not manage, and is delivered | E | proven | The kernel routes it to `cilium_host`; the client reached the pod when no policy forbade it |
| 15 | One clusterwide policy "ingress from the cluster only" still closes the pods to the client | U, E | proven | Blocked on `n1` and `n2`; pods, nodes and the entry (a second policy opens `web`) still work. Cilium enforces at the pod, whatever link the packet came in on |
| 16 | The host firewall with no host policy breaks nothing | U, E | proven | API, etcd, kubelet, tunnels, the entry |
| 17 | Which links the host firewall guards | U | the public card, the private card, the edge tunnels | With "SSH from the client, and the cluster": the client reaches 22, not 10250 or 6443, on both public addresses; a machine on the private card that is no node reaches nothing |
| 18 | The same | E | **the uplink is not guarded** | The client still reaches 10250 and 6443 on the node's public IPv4 and IPv6 addresses. The private card is guarded |
| 19 | Audit mode on the host endpoint | U, E | proven | `cilium-dbg endpoint config <host endpoint> PolicyAuditMode=Enabled`. A wrong policy (SSH only) then logged `action audit` for etcd between the servers (port 2380) and dropped nothing: nodes Ready, etcd ok. With the intended policy the verdicts were all `allow` |
| 20 | Enforced, the intended policy breaks nothing between the servers | U, E | proven | Nodes Ready, etcd ok, tunnel handshakes current, the entry 12 of 12 per family, pod paths as before. No BGP or BFD ran |
| 21 | The holder moves (the provider's route, its filter and the reply tables) | U (XDP), E | proven | Of 60 requests per family: 1 failed in variant U, 0 in variant E (run 7; 1 in runs 5 and 6). Control: the provider moved and the reply tables did not: 0 answered, the provider counted the floating source from the wrong node |

## What had to be set on the hosts

- **The `local` rule behind the VRF's rule (variant E).** This Cilium
  profile (no L7 proxy) leaves `local` at pref 0. The self link's
  backend end is then a local address for a packet inside the VRF, and
  the VRF drops what comes from it as a martian: the ARP answer for the
  self link (its IPv4 neighbour stayed `FAILED`) and the masqueraded
  packets of the node's pods. Seen as: IPv4 through a tunnel answered
  only on a node that had once answered as holder; a pod's IPv4 to the
  internet reached the VRF end of the self link and went no further
  (run 6). IPv6 was not affected. `ip rule add pref 100 lookup local`
  and removing pref 0 fixed both (run 7: 18 of 18 from the first
  request). `specs/edge-ecmp.md` §4 item 4 relies on Cilium moving
  `local` to pref 100; the fabric's profile does (its L7 proxy), this
  one does not. A permanent neighbour entry on the self link also
  restored the entry (run 5), not the pods' way out.
- **`rp_filter` 0 on the VRF's links** for the XDP steer (variant U:
  IPv4 0 of 18 before, 18 of 18 after). Variant U ran with `local` at
  pref 0; whether moving the rule replaces this setting was not run.
- **One IPv6 default route.** The first runs had a second default route
  from a router advertisement on the test driver's management card, and
  IPv6 from a host failed at random. A node needs `accept_ra` off on
  every card but the one whose gateway it uses.

## What it means

- A local entry (D165) works on both families when the uplink is a
  Cilium device, with nothing but the Service and the provider's move.
  It cannot exist in variant E as built here: there the uplink is
  steered into the VRF.
- Edge ECMP on a node that is border, backend and server works in both
  variants. Variant E needs no new mechanism (one rule moved), and
  leaves the public card outside Cilium's host firewall. Variant U keeps the public card under
  the host firewall and needs one new part: a program ahead of Cilium on
  the uplink (XDP here) that takes the entry ranges out. Rules and
  nftables cannot do it.
- The gate policy of `specs/native-sites.md` §3.5 holds in both
  variants.
- The host firewall can be brought in through audit mode per host
  endpoint. The setting is per agent and not a Kubernetes object: it was
  set by hand on each node here.

## Open

- BGP and BFD on the edge tunnels with the host firewall enforced.
- The XDP steer under load, with native (driver) XDP, and across a
  Cilium agent restart or upgrade.
- Audit mode after an agent restart (whether the endpoint option
  stays).
- The border guard, `notrack` and the MSS clamp of `specs/edge-ecmp.md`
  §4 items 11 to 13 beside either variant.
- A real provider: all of it is a field check.
