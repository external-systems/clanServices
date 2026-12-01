# Edge ECMP: public addresses that spread over every backend (design)

Status: `planned` (owner, 2026-12-01: "edge ECMP is my pick … it should
be default"). Not built. Replaces the T25 small border as the public
design (`specs/use-cases.md` T25). Proven parts: runs W4, W7 (one
backend through a transit tunnel), R (Cilium announces an ETP Local VIP
only from nodes with a ready backend). Probes: round 4, §8.

## 1. The goal

A public address lands on one machine (the **border**). The border
spreads each connection over every node that has a ready backend.

| Must | How |
|---|---|
| The client's address is kept | The border forwards the packet as it is (no NAT); the backend node's Cilium serves it with `externalTrafficPolicy: Local` |
| Any protocol (TCP, UDP, others) | Layer 3 forwarding, no proxy |
| True spread | Linux ECMP on the border, with an L4 hash (one flow stays on one node) |
| Replies leave where the request came in | A return path from each backend node to the border; the provider sees the reply from the machine it routed to |

## 2. Words

| Word | Meaning |
|---|---|
| Entry address | A public address or block the provider routes to a border |
| Border | The machine an entry address is routed to. It may be a kube node. Its uplink is **not** a Cilium device |
| Backend node | A kube node that may run backends for public Services |
| Edge tunnel | A WireGuard link border ↔ backend node that may carry outside sources (the D77 transit tunnel, one per pair) |
| Edge table | The border's route table for public addresses (a VRF), filled by BGP over the edge tunnels |

## 3. Entry address kinds

| Kind | Who routes it | Moves? | Examples |
|---|---|---|---|
| `routed` | The provider, to one border, for good | No (dies with that border) | An extra subnet routed to a server's main IP; a slice of the server's own IPv6 /64 (if the provider routes the /64, doc check C1); the home service prefix (G20) |
| `floating` | The provider, to the current holder | Yes, `floating-ip` moves it (T24) | Hetzner Cloud floating IP; Robot failover IP or failover subnet |
| `bgp` (later) | The provider, to every border that announces it | Yes, by BGP | A provider with BGP (owned space, G21) |

**Not an entry kind: the node's own address** (the address SSH, the
API and WireGuard use). Linux delivers a packet to its own address
locally, so it is never forwarded. Proposed (owner to confirm): drop
node-address pools (T14) and replace T16 rule 2 (no host ports) with an
eval assertion "no pool holds a node's own address". A machine with
only one IPv4 address gets a floating IP for public IPv4.

## 4. The border

1. The uplink is not a Cilium device. The border may still be a kube
   node: Cilium keeps its fabric links and loopback.
2. One edge tunnel to each backend node of the clusters it serves
   (`edge.backends`: a tag, so not every node needs one). MSS clamp on
   each (D77).
3. A BGP session over each edge tunnel in the edge VRF. A backend node
   announces only the public VIPs it serves (Cilium already announces an
   ETP Local VIP only where a backend is ready).
4. `maximum-paths` in the edge VRF; `fib_multipath_hash_policy = 1`
   (v4 and v6): ECMP by flow.
5. A steering rule: from the uplink, to an entry address → the edge
   table. The fabric's own routes never carry outside sources (I7).
6. The edge table's default for replies points at the uplink's gateway.
7. Health for `floating-ip` on a border: node Ready and at least one
   ECMP path for the address (not "a local backend").

## 5. The backend node

1. Its edge tunnels are Cilium devices (run W7: Cilium serves the VIP on
   the tunnel, the source kept).
2. The return path: a reply from a public address goes back to a border
   that may send it. Two candidates, round 4 picks one (E4):
   - **R1, per-entry return VRF:** the edge tunnels of an entry's
     candidate borders sit in that entry's VRF; only the current holder
     (or the one `routed` border, or every `bgp` border) announces a
     default into it; the rule `from <entry> lookup <that VRF>`.
   - **R2, return by the tunnel it came in on:** mark the flow on entry
     (conntrack mark per tunnel) and route the reply by the mark.
3. Guard: an edge tunnel accepts outside sources only to public pool
   addresses; never to pods, ClusterIPs, node or fabric addresses.

## 6. Safety rules that stay

- I7 (fabric links never carry outside sources) stays: edge tunnels are
  their own outside-class links.
- A public Service uses `externalTrafficPolicy: Local` (T16 rule 1) and
  may take any source range (T16, run R).
- Backends of public Services carry `clan.lol/outside=allow` (D78).
- A backend node may send a public source only into an edge tunnel,
  never out of its own uplink.

## 7. Limits (known now)

- All traffic of an entry address, both ways, passes its border.
- One more hop over WireGuard; large UDP depends on path MTU (E7).
- A change in the backend set moves some flows to another node, which
  resets them; draining first (T18) avoids most (E6).
- Edge tunnels grow with borders × backend nodes; `edge.backends`
  keeps it small.

## 8. Round 4 probes

Topology (VM suite, k3s, then one run on rke2): `router` (the provider:
routes entry addresses, anti-spoofing, the client, the mock floating
API of run Q), `b1` and `b2` (borders, kube nodes), `n3`, `n4` (backend
nodes). Edge tunnels, VRFs and rules set up by the probe (prototype).

| # | Question | Pass when |
|---|---|---|
| E1 | ECMP spread, v4 and v6 | Router → a `floating` /32 on b1, backends on n3 and n4 only: both serve; client address kept; one flow stays on one node |
| E2 | Only nodes with a backend get traffic | Scale 2 → 1 → 3: b1's paths follow; no request reaches a node without a backend |
| E3 | Replies leave by the border | With the router's anti-spoofing on: 0 drops; control: a reply sent out of n3's uplink is dropped |
| E4 | The return path when a floating address moves b1 → b2 (R1 against R2) | Replies follow the new holder; failover time ≈ run Q's; pick R1 or R2 |
| E5 | A `routed` IPv6 block (a slice of b1's /64) | As E1; b1's own address (SSH) still local and untouched |
| E6 | Flow stability | Long flows while a backend leaves with graceful-shutdown, and while a pod is deleted: count resets; try resilient nexthop groups |
| E7 | UDP and MTU | 1472-byte UDP and 1500-byte TCP from the router: answered (MSS clamp, path MTU) |
| E8 | The border's own pods | b1 runs a backend too: can it join its own ECMP set? If not, a stated limit |
| E9 | Hostile | Outside source on a fabric link: dropped (I7). Outside source on an edge tunnel to a pod, ClusterIP, node or fabric address: dropped. A backend sending a non-public source into an edge tunnel: dropped |
| E10 | Border restart and reboot | FRR restart with the drain unit: no loss for flows on other borders; a `floating` entry moves on reboot |
| E11 | Two borders, two entries | b1 and b2 each hold one entry: independent, both spread |
| E12 | The `bgp` kind (simulated) | The router peers with b1 and b2 and ECMPs to them; each border ECMPs on: two tiers |
| E13 | rke2 parity | E1, E3 on rke2 |

Doc checks (no VM):

| # | Question |
|---|---|
| C1 | Hetzner Robot and Cloud: is a server's IPv6 /64 routed to the server, or on-link (NDP per address)? On-link needs an NDP answer on the border for pool addresses |
| C2 | Hetzner Cloud floating IP and Robot failover: must the address sit on the server's interface, or is forwarding enough? (Run Q emulated routing only) |
| C3 | FRR 10: can BGP routes use the kernel's resilient nexthop groups? |
