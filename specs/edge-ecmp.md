# Edge ECMP: public addresses that spread over every backend (design)

Status: `planned` (owner, 2026-12-01: "edge ECMP is my pick … it should
be default"). Not built. **The prototype holds on k3s and rke2** (round 4,
`specs/evidence/2026-12-01/run-e.md`, runs 24 and rke2-3). Replaces the T25 small border as the public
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
locally, so it is never forwarded. **Decided (owner, 2026-12-01): the
node's own address is removed as a pool option** (T14 node-address
pools go); T16 rule 2 (no host ports) becomes an eval assertion "no
pool holds a node's own address". A machine with only one IPv4 address
gets a floating IP for public IPv4.

The owner's cases (2026-12-01): Hetzner failover IP or subnet + edge
ECMP; home: a ULA pool translated from the ISP prefix (G20
`translated`), or a routed slice of it, + edge ECMP. Provider BGP later.

## 4. The border (proven in run E18)

1. The uplink is not a Cilium device. The border may still be a kube
   node: Cilium keeps its fabric links, loopback and edge tunnels.
2. A VRF `edge` holds the border's edge tunnel ends (`eo-<node>`) and a
   veth **self link** (`eo-self` ↔ `ei-self`, the `ei` end a Cilium
   device), so the border's own pods join its ECMP set (run E8).
3. BGP in the VRF over every edge tunnel; a backend announces only the
   entry VIPs its own Cilium announced (the local Cilium session's
   AS path). `maximum-paths`; `fib_multipath_hash_policy = 1`. The VRF
   instance announces the anchor of every entry the border holds.
4. Steering: `iif <uplink> to <entry> lookup <edge table>` (pref 900);
   replies to masqueraded tunnel traffic: `iif <uplink> to <tunnel
   range> lookup <edge table>`. `l3mdev` at pref 1 (Cilium already moves
   `local` to pref 100; without it the self session goes over `lo` and
   the fabric guard rejects it).
5. The edge table: `default via <uplink gateway> dev <uplink> onlink`;
   `unreachable <entry>` at a high metric (an unused entry address is
   refused at once instead of looping, run E9).
6. Reverse-path filter: exemptions in `rpfilter-allow` only (uplink to
   an entry, `eo-*` from an entry, `ei-*` to an entry); strict
   elsewhere (run E5).
7. The border masquerades its own pods' internet traffic (it leaves
   through the self link and the VRF): `oifname <uplink> saddr <tunnel
   range> masquerade`.
8. MSS clamp on the edge tunnels (D77); WireGuard edge tunnel ends need
   an IPv6 link-local address (FRR resets v6 sessions without one,
   run E6).
9. On-link provider (asks ARP/NDP for the entry): proxy ARP/NDP on the
   holder, no local address (run E14: v4 and v6 hold).
10. Health for `floating-ip` on a border: node Ready and at least one
    ECMP path for the address.

## 5. The return path (proven: runs E9 to E18; Cilium source and PR 26638)

Cilium 1.20 routes a local backend's reply **twice**: `bpf_lxc` by the
pod's address; then, on the egress device if it is a Cilium device,
`to-netdev` reverse-NATs to the VIP and looks up again **by the VIP**,
redirecting to that route's device (or dropping when there is none:
"FIB lookup failed"). No flag sends replies out the ingress interface
(open upstream issues 49587, 50064).

So every backend has:

1. **Per-entry tables:** `default via <entry anchor>` (staticd,
   recursive through the BGP-learned anchor; only the holder announces
   it); throw routes for private, pod, Service, pool, fabric and
   underlay ranges; the floor `blackhole` at distance 250 in FRR (a
   kernel route counts as distance 0 and would win).
2. **Rules `from <entry VIPs> lookup <entry table>`** (pref 950): Cilium's
   second lookup uses them.
3. **A first hop on a Cilium device:** a normal node's default route is
   its uplink, which is a Cilium device (Cilium's usual setup); a
   border's pods use `from <pod CIDR> lookup <border table>` with
   `default via <eo-self address> dev ei-self` (the self link is a veth:
   a route without a gateway needs a neighbour per client and dies).

Pod egress stays on a normal node's own uplink; on a border it goes
through the self link and the VRF, masqueraded at the uplink; the
replies are steered into the VRF **before** Cilium's `local` rule
(pref 50: the masqueraded address is the self link's own, a local
address; run E21). Both proven (run E24: `ok` from both).

Failover: the new holder announces the entry's anchor, the provider
moves the route, the old holder withdraws: every backend's entry table
follows (run E4: 1 failed request of 91, 0.1 s).

## 6. Safety rules that stay

- I7 (fabric links never carry outside sources) stays: edge tunnels are
  their own outside-class links.
- A public Service uses `externalTrafficPolicy: Local` (T16 rule 1) and
  may take any source range (T16, run R).
- Backends of public Services carry `clan.lol/outside=allow` (D78).
- A backend node may send a public source only into an edge tunnel,
  never out of its own uplink.

## 7. Limits (measured)

- All traffic of an entry address, both ways, passes its border.
- One more hop over WireGuard; the first large UDP packet is lost while
  the client learns the path MTU (E7: 1472 bytes once, then fine).
- A change in the backend set resets flows (FRR 10.7 cannot use
  resilient nexthop groups for BGP; Cilium's FIB lookups hash L3 only,
  PR 45608): of 24 long flows, a backend leaving cut 4 to 11, one
  joining cut 5 to 13 (E6, seven runs; control 24 of 24).
- A holder's FRR restart loses a few requests for its entries (E10: 4
  to 5 of about 180, gaps up to 4.7 s); a backend's restart with
  graceful-shutdown loses none.
- Not provable in VMs (field checks): a Hetzner failover IP or subnet
  routed without the address on an interface, and Hetzner's source
  filtering (doc checks C1, C2: unclear); a real ISP's prefix change
  with the G22 hook.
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
