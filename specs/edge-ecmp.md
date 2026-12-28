# Edge ECMP: public addresses that spread over every backend

Status: `built` as the `edge` clan service (`services/edge/`, part 2
slice 8); the proofs are the `<distro>-edge` suites (§10). The prototype
held on k3s and rke2 before the build (round 4,
`specs/evidence/2026-12-01/run-e.md`, runs 24 and rke2-3). Replaces the
T25 small border as the public design (`specs/use-cases.md` T25). §10
says how the service builds each item of §4 and §5, and what is still
open.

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
| Edge tunnel | A WireGuard link border ↔ backend node that may carry outside sources (one per border and backend; it replaced the D77 transit tunnel, D82) |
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
   replies to the border's own pods (masqueraded at the uplink): `iif
   <uplink> to <self link backend end> lookup <edge table>`, the one
   address and only on a border with a self link. The uplink opens no
   connection to a tunnel address: `iifname <uplink> daddr <tunnel
   range> ct state new drop` in the forward hook (DP-F26). `l3mdev` at
   pref 1, ahead of `local` at pref 100. `edge` moves `local` there
   itself, on every border (D174; the unit `edge-l3mdev`). Cilium's
   profiles move it too once the L7 proxy is on (seen on a fabric and,
   in `k3s-native-edge-local`, on a site where `edge` installs
   nothing); the probe's native cluster left it at 0, and the VRF then
   dropped the self link's ARP answer and the masqueraded packets of
   the border's own pods
   (`specs/evidence/2026-12-23/native-border-probe.md`, run 6). `edge`
   does not depend on which it is. With
   `local` at 0 on a fabric the self session goes over `lo` and the
   fabric guard rejects it.
5. The edge table: `default via <uplink gateway> dev <uplink> onlink`;
   `unreachable <entry>` at a high metric (an unused entry address is
   refused at once instead of looping, run E9).
6. Reverse-path filter: exemptions in `rpfilter-allow` only (uplink to
   an entry, `eo-*` from an entry, `ei-*` to an entry); strict
   elsewhere (run E5).
7. The border masquerades its own pods' internet traffic (it leaves
   through the self link and the VRF): `oifname <uplink> saddr <self
   link backend end> masquerade`. No other backend can use the border
   as a NAT exit. On a border of a site whose pods have public IPv6
   addresses (kind `hcloud`) the masquerade is IPv4 only (D174): IPv6
   pods leave through the self link and the VRF with their own address
   (probe findings 4 and 13; `k3s-native-edge`).
8. MSS clamp on the edge tunnels (D77); WireGuard edge tunnel ends need
   an IPv6 link-local address (FRR resets v6 sessions without one,
   run E6).
9. On-link provider (asks ARP/NDP for the entry): proxy ARP/NDP on the
   holder, no local address (run E14: v4 and v6 hold).
10. Health for `floating-ip` on a border: node Ready, not drained, the
    provider's gateway on the uplink answers (its neighbour entry), and
    at least one ECMP path for the address (`specs/floating-ip.md` §4
    item 3).

Added by round 5 (`specs/evidence/2026-12-01/run-g.md`, `run-h.md`;
proposed, each held as a prototype):

11. **Border guard:** `iifname <uplink> daddr <entries> saddr <inside
    sets> drop` in prerouting, ahead of the reverse-path exemption of
    item 6. The inside sets are the consumed contract (fabric pools, pod
    and Service CIDRs, fabric origins, the tunnel range, the entries
    themselves). Without it a forged pod address reaches a public
    backend as if it were a pod (run G1), and the exemption of item 6
    lets every forged source through.
12. **No connection tracking for entry traffic:** `notrack` for
    `iifname <uplink> daddr <entries>` and `iifname eo-* saddr
    <entries>`. A border otherwise holds one conntrack entry per client
    connection (runs G2, H5), so a flood of new connections can fill the
    border's table and cut its own SSH and fabric sessions. The border's
    forward rules for entries are therefore stateless (interface pair
    and entry set). The `translated` kind (G20 prefix rewrite) and the
    masquerade of item 7 stay tracked.
13. **MSS clamp at the uplink, not only on the tunnels:** the border
    sets the MSS of a client's SYN for an entry (proposed default 1240
    for IPv4, 1220 for IPv6; an option per entry). See §7: path MTU
    discovery does not reach an IPv4 backend behind Cilium.
14. **BFD on every edge session**, both ends, and `maximum-prefix` on
    the border (one prefix per entry address at most). Without BFD a
    backend that dies hard keeps a third of new connections failing for
    the hold time (9 s with `timers 3 9`; runs G3, H7).
15. **The sender-truth filter (DP-S1) covers edge tunnels:** `ei-*` and
    the self link are non-fabric Cilium devices. The round-2 prototype
    reads an Ethernet header; a WireGuard link has none. The filter must
    read the source address relative to the network header (run G9).
16. **Which backend (D251):** `spread` on the border role. `even`, the
    default: equal paths. `local-first`: the routes of the border's own
    self link get local preference 200, so its own ready pod takes every
    connection, over no tunnel. With no ready pod its route is gone and
    the other backends share. A drain sets the preference to 0. No
    weight: it would outlive a drain. The price: connections move when
    the holder's pod goes and when it comes back, and TLS and the
    proxy's work stay on one server. Suite `k3s-native-edge-local-first`.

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

Failover: the new holder stages the entry's anchor (announced with a
longer AS path, so the old holder's announcement still wins), the
provider moves the route, the new holder announces the anchor plainly,
the old holder withdraws: every backend's entry table follows (run E4:
1 failed request of 91, 0.1 s; `<distro>-edge` E11, E14). Without the
stage, two borders announce the anchor for the whole switch and the
backends' ECMP sends about half of the replies to the border the
provider does not route the entry to (90 to 110 s on Robot; review
2026-12-08 C1). The choice is per client and backend, not per
connection: Cilium's route lookup carries no ports (`bpf/lib/fib.h`,
1.20), so one client may lose everything while another loses nothing
(on three real servers, 2026-12-27: of 12 clients with 24 connections
each, 2 lost all, 3 none, 7 some). E14 therefore asks from 16 clients.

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
- The budget (D234): traffic of an entry address stops for at most
  60 s in the worst case, a holder that dies without a word. A planned
  move, restart or reboot stays far below it.
- A planned shutdown: the kubelet stops the pods, Cilium among them,
  about a minute before systemd stops FRR, and graceful restart keeps
  Cilium's routes that long. `edge-drain-watch` holds a delay inhibitor
  and drains with `bgp graceful-shutdown` when the shutdown begins, so
  the borders move first. A connection to that server is cut then, not
  when its pod's grace ends.
- Not provable in VMs (field checks): a Hetzner failover IP or subnet
  routed without the address on an interface, and Hetzner's source
  filtering (doc checks C1, C2: unclear); whether a Hetzner Cloud
  floating IP is routed or on-link; a real ISP's prefix change with the
  G22 hook.
- Edge tunnels grow with borders × backend nodes; `edge.backends`
  keeps it small.
- ECMP weighs nodes, not pods: Cilium announces an address once per
  node, so a node with three backends gets the share of a node with
  one (review 2026-12-08, C11).

Added by round 5:

- **Path MTU discovery.** With the L4 hash an ICMP "fragmentation
  needed" or "packet too big" error has no ports and hashes on its outer
  addresses: every error for an entry goes to one backend (run H6: 0 or
  1 of 9 downloads through a 1300 byte hop). Behind Cilium an IPv4 error
  is not delivered to the pod at all, also with one backend (run G4: 0
  of 5; upstream cilium issue 34380, open; PR 46993 covers DSR with
  Maglev only). IPv6 completed in every run (9 of 9; the mechanism was
  not traced). The fix that holds for every backend kind is the MSS
  clamp of §4 item 13 (9 of 9, IPv4 and IPv6). It covers TCP only.
- **UDP.** No clamp exists for UDP. A UDP service that answers with
  datagrams larger than the smallest hop to a client depends on path MTU
  discovery, which an IPv4 pod does not get. QUIC and WireGuard size
  their own packets. A datagram a client fragments itself hashes on
  addresses only, so it may reach another backend than the flow's
  unfragmented datagrams (kernel behaviour, read, not probed; a 3000
  byte echo holds, runs E7, H1).
- **Resilient hashing cannot be added beside FRR.** zebra reverts every
  outside change to a kernel next-hop group that a route uses (run H8).
  The flow-reset limit stays until FRR ships it (zebra, PR 22330, after
  10.7). With host backends about half of 30 long flows are cut when a
  backend leaves or joins (run H8: 14 to 18).
- **Hetzner Robot: a failover IP or subnet takes 90 to 110 seconds to
  switch** (docs.hetzner.com, Robot, Failover). A dead border costs its
  entries about two minutes, whatever the decider does. A Hetzner Cloud
  floating IP has no stated time. The provider's `move` timeout must be
  longer than 110 s for Robot.

## 8. Round 4 probes

Round 5 (2026-12-01, the review before part 2) added runs G and H:
`specs/evidence/2026-12-01/run-g.md`, `run-h.md`.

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

## 9. Backends that are not kube nodes (decided 2026-12-02, not built)

Decided by the owner (review O2, 2026-12-02). Built after part 2, in its
own round. The mechanism holds in a VM (run H): TCP and UDP to a NixOS
systemd service and to a Docker container, the client's address kept.
Use cases: Grafana, Prometheus, Headscale, Netbird, Pangolin.

### 9.1 The export contract

- An app service (Grafana, Headscale, ...) EXPORTS one endpoint per
  entry it serves: entry name, protocol (`tcp`, `udp`), ports, the unit
  to follow, and the kind (`host` or `container`).
- ONE `edge` clan service, roles `border` and `backend`, CONSUMES the
  exports. It alone owns the edge tunnels, the BGP sessions, the reply
  tables and rules, the connection marks and the firewall openings.
- An app service never writes a tunnel, a route, a rule or a firewall
  row. An export without an `edge` backend role on that machine is an
  evaluation error.
- An entry address and port has one owner: a Kubernetes Service and a
  host export on the same address and port is an evaluation error.

### 9.2 The backend side

| Part | Rule |
|---|---|
| Role | A machine that is no kube node may be an edge backend of an entry. It gets one edge tunnel per border, like a backend node. |
| The entry address | On a dummy link, only while the followed unit is ready. Added after readiness (`Type=notify`, or a check), removed before the stop. An address added before the service listens is announced at once and refuses connections (run H4: 30 to 35 failed requests in 15 s). |
| The announcement | FRR announces connected addresses of the entry range to the border; nothing else. |
| The reply path | The per-entry table and the rule `from <entry> lookup <table>` of §5. No Cilium, so no second lookup and no first-hop rule. |
| Sockets | The service binds the entry address. A UDP socket bound to every address answers from the host's own address and the client drops the answer (run H1b: 0 of 6). |
| Containers (`kind = container`) | Published ports are NAT: the reply is routed with the container's address, so the `from <entry>` rule does not match and it leaves by the host's uplink (run H3: 0 of 6). The host marks the connection on the edge tunnel and routes replies by the mark (6 of 6, TCP and UDP). |
| Firewall | Service ports open on the edge tunnel for the entry range only; a reverse-path exemption for `iifname ei-* daddr <entry>`. |
| Path MTU | The border clamps the MSS (review O1: 1240 IPv4, 1220 IPv6 by default). A host backend also takes the copied errors (run H6: both 9 of 9). |

### 9.3 On a kube node (round 6, `specs/evidence/2026-12-02/run-k.md`)

- A host service on a kube node behind an entry address works with the
  pieces of §9.2 (K3: TCP 6 of 6, UDP, client address kept). The edge
  tunnels are Cilium devices there; Cilium hands a packet for a host
  address to the stack. No Cilium change, no kube-table change.
- The announcement: `redistribute connected` of the entry /32 on the
  edge sessions; the backend's AS-path list must also permit `^$`.
- One owner per entry address and port is required: when a Kubernetes
  Service and a host socket claim the same one, Cilium answers every
  request and the host socket never sees one (K4). §9.1's evaluation
  error stands.
- A container on a kube node worked with the mark rule (K5: 6 of 6);
  the node stayed healthy and Docker's `FORWARD` policy stayed `ACCEPT`.
  The `edge` service should refuse `kind = container` on a node whose
  forward policy is not `ACCEPT`.
- The MSS clamp is required on Cilium 1.20.5 too (K2).

## 10. As built: the `edge` service (part 2, slice 8)

`services/edge/default.nix`, roles `border` and `backend`. One instance
per machine (the link names are fixed). A border that is a kube node
holds both roles.

| Item | How the service does it |
|---|---|
| One address space, two declarations (R16) | An entry and the public pool of its backends' cluster hold the same blocks. The fleet check `edge-entry-public-pool` (`lib/kube-cluster/fleet-checks.nix`) refuses an entry prefix in no public pool block of a cluster with a backend of the instance, and a public pool block in no entry of an edge instance with a backend in the cluster. The pool is not derived from the export: the kube services own their pools, and a pool's other settings (its name, the Services that name it) stay theirs. `floating-ip` derives its addresses from the entry |
| Entries | Declared on the border role: `entries.<name> = { addresses; kind; public6; mss4; mss6; allow; slot; }`. An entry on several borders is declared on the role. `routed` and `translated` belong to one border (eval error otherwise). `mss4` and `mss6` stay within the border's smallest edge tunnel (MTU − 40, MTU − 60; eval error otherwise) |
| Allowlist (`allow`, DP-F27) | `allow = [{ protocol; ports; }]`; null (the default) lets everything through. The border's `edge` table jumps from the guard chain to one chain per listed entry: ICMP errors (unreachable, too big, time exceeded, parameter problem) pass, then the listed protocols and protocol/port pairs, every other packet is dropped. Stateless: no connection tracking. A translated entry is matched on `public6`, before the rewrite. An empty list and ports on a protocol without ports are eval errors |
| The cluster side | The cluster declares the same blocks as an LB-IPAM pool with `public = true` (the fleet check above). Cilium announces its addresses to the local FRR. FRR carries them in BGP to the edge sessions only, and the zebra route map (`rf_source4`/`rf_source6`, a `deny` entry on the public blocks) keeps them out of the kernel: before it, every backend's main table held them via its own loopback (`<distro>-edge` E80, VM run 2026-12-08). The fabric carries no route to a public pool and its guard does not count it as fabric space (found by the first boot: the guard dropped entry traffic on the uplink). DP-K29: no fabric member's main table holds a public pool, and a Service of a fabric pool that asks for a public address is refused (`<distro>-edge` E80, E81) |
| Edge tunnels | `eo-<hash>` on the border (in the VRF), `ei-<hash>` on the backend; the hash is of instance, border and backend. WireGuard: one key pair per machine and instance, one preshared key per tunnel (clan vars). The border accepts the backend's tunnel address and entry sources; the backend accepts any source, to an entry address or its own tunnel addresses only (the source filter's admit list, ahead of Cilium, DP-F26) |
| Addresses, ports, tables, MTU | Fixed ranges, derived from the names by a hash (none is an option): a /31 and a /126 per tunnel from 10.250.0.0/16 and fd00:250::/64, an anchor per entry from 10.251.0.0/16 (10.251.0.1 to 10.251.254.0) and fd00:251::/64, a UDP port from 52000 to 55999, a reply table among 2^20 ids from 2^28 (far above the VRF table 4300, the self link's 5000 and every reserved table). Each value takes its hashed slot, or the next free one when that slot is taken (on either end of the tunnel, for a port); the values are placed in the order of their hashed slot, then name, so the result depends only on the set of names. Stability: a value keeps its slot while no other value of its probed run changes. Adding a name moves the values of the run it lands in that come after it, one slot each; removing a name lets the values behind it slide back. The large pools keep runs short (20 entries in 65,024 anchor slots: a collision in about 0.3 % of sets). An entry's `slot` pins its anchors and reply table for good. A collision is never an eval error; only a full range is. A tunnel's MTU is the smaller of its two ends' underlay MTU minus 80: a fabric member's loopback MTU (`node_transport`), else 1420 |
| The uplink is no Cilium device (§4 item 1; entry kind `ecmp`, D172) | The border's uplink has a name no other member uses for a default-route link (netif `match.mac`); the kube services keep it out of `devices` and refuse a clash at evaluation. No per-node Cilium config |
| VRF, self link (§4 item 2) | IfState: `edge` (`vrf_table`), `eo-self` ↔ `ei-self` (veth), `eo-hold` (a dummy that holds the anchors), `eo-stage` (a dummy for staged anchors) |
| BGP (§4 items 3, 14) | A VRF instance on the border (its own private AS number, derived or set; equal to a backend's fabric ASN or a cluster's Cilium ASN is an eval error), one session per edge tunnel on its IPv4 addresses, active in both families, with one BFD session and `maximum-prefix` per family (the number of entry addresses). An IPv6 route over it carries the tunnel's IPv6 address and the link-local one as next hops, as a session of its own did, so no installed route changed (R30: half the sessions and BFD sessions). Not RFC 8950 over the link-local address: an IPv4 anchor learned with an IPv6 next hop would put an IPv4 default via an IPv6 gateway into every backend's reply table, and Cilium's second FIB lookup of the reply (§5) is not proven for that route; a probe decides it. A WireGuard tunnel carries both families or neither, so one BFD session judges both. Its router id is the border's own: a slot in 10.251.255.0/24, probed over the borders' names, so a backend that comes or goes never resets the sessions (a new border whose hash collides may move the ids of its probed run). A border needs at least one backend (eval error). The backend's fabric instance (a backend is a `routed-fabric` member: its ASN is the fabric's, an eval error otherwise) announces only entry addresses with the AS path of its own Cilium session; at most 16 paths per entry address |
| Who holds an entry | The holder has the entry's anchor on `eo-hold`; `redistribute connected route-map EDGE-ANCHOR4/6` announces it. `routed` and `translated`: IfState, for good. `floating`: `edge-entry hold`, `yield`, `stage` and `release <name>` (the `floating-ip` service calls them, `hold` or `stage` every tick). `stage` puts the anchor on `eo-stage`, whose addresses the route-map announces with the border's ASN prepended three times (`match interface eo-stage`): a backend prefers the holder's plain announcement and never mixes the two in its multipath (DP-F24). `hold` and `stage` add the anchor on one link before they take it off the other, so the entry stays announced. IfState leaves those addresses alone (ownership registry). `hold` and `stage` are idempotent and remove every anchor-pool address on `eo-hold` and `eo-stage` that is no current entry's (a deploy moved or removed it). The export names each entry's anchors, the uplink and its gateways |
| Steering (§4 item 4) | IfState rules `iif <uplink> to <entry> lookup <VRF table>` at 900 and, on a border with a self link, `iif <uplink> to <self link backend end>/32` and `/128` at 50. Chain `uplink-new` (forward hook): `iifname <uplink> daddr <tunnel pool> ct state new drop`, both families (DP-F26). The `l3mdev` rule at pref 1 is a oneshot unit (`edge-l3mdev`): IfState's rule schema has no `l3mdev` key |
| Edge table (§4 item 5) | IfState: the default through the uplink's gateway (`gateway4`, `gateway6`), `unreachable <entry>` at a high metric |
| Reverse path (§4 item 6) | Exemptions in the NixOS firewall's `rpfilter-allow`: the uplink to an entry, `eo-*` from an entry, `ei-*` to an entry |
| The border's own pods (§4 item 7, §5 item 3) | `from <pod CIDR> lookup <self table>` with `default via <eo-self address> dev ei-self`; masquerade of the self link's backend end at the uplink (table `inet edge`, chain `own-pods`, only with a self link) |
| Border guard (§4 item 11, DP-S6) | Table `inet edge`, chain `guard` at prerouting −310. The inside sets: the fabric's ranges (its export), the clusters' pod and Service CIDRs, every fabric origin of the clan (`fabric_origin`, D77), the tunnel and anchor pools, the entries themselves. Not covered: the pod CIDRs of a ClusterMesh peer cluster with no member in the edge instance (the backend's source filter still drops them). The table is a guard table of the shared verifier |
| No tracking (§4 item 12, DP-F27) | Chain `untracked` at `raw`: `notrack` for the uplink to an entry and `eo-*` from an entry. Not for a `translated` entry (its prefix rewrite needs tracking). The shared forward table lets the uplink and the edge tunnels forward to each other without state |
| MSS clamp (§4 item 13, DP-F28) | Chain `clamp`: the SYN to an entry and the SYN-ACK from it, `mss4` (1240) and `mss6` (1220) per entry |
| Reply tables (§5 items 1, 2) | FRR static routes per entry table: `default via <anchor>` and the `blackhole` floor at distance 250. IfState rules `from <entry> lookup <table>` at 950 |
| Inside destinations (§5 item 1, the throw routes) | Rules `to <inside range> lookup main` at 940, ahead of the reply rules. No throw routes: an entry table is zebra's alone, IfState does not write into it. A border adds its own pods' range at 940: its rule at 951 sends everything from that range out by the self link, and the host's own address towards its pods lies in it (found on real servers, 2026-12-28) |
| `translated` (§3) | Chain `rewrite`: `dnat ip6 prefix` from `public6` to the entry's one IPv6 prefix |

Open after slice 8:

| Item | State |
|---|---|
| Proxy ARP and NDP for an on-link provider (§4 item 9) | not built |
| The `bgp` entry kind | later, as before |
| The old `border` option of `routed-fabric` (owned prefixes, upstream peers, transit tunnels) | removed (D82); `<distro>-data-plane` sees the VIPs from a fabric spine outside the cluster, `routed-fabric-transit` is gone |
| Health for `floating-ip` (§4 item 10) | built with the `floating-ip` service (`specs/floating-ip.md` §9) |
| Backends that are no kube node (§9, DP-F30) | decided, not built: its own round |
| One public address declared once (R16, D168) | `planned`: the public pool is derived from the entry. Today a fleet check compares the two declarations (first row of the table above) |
| One BGP session per tunnel over the link-local address, RFC 8950 (R30) | open: a probe decides whether Cilium's second lookup holds for an IPv4 default via an IPv6 gateway (the BGP row above). One session per tunnel on its IPv4 addresses is built |
| Resilient next-hop groups through a mirror table (limit L9; review 2026-12-08, C6) | not designed: zebra may still interfere (§7). A probe of its own |
| The `local` rule at preference 100, set by `edge` (§4 item 4, D174) | built, on every border: `edge-l3mdev` adds `lookup local` at 100 and removes the rule at 0, both families. The rule is at 100 behind `l3mdev` on a site (`k3s-native-edge`, `NATIVE_EDGE_RENDERED_OK`) and on a fabric (`k3s-edge` runs with the unit). Not separated: Cilium moves the rule too in these suites, so no suite shows the unit alone doing it |
| Masquerade of the border's own pods for IPv4 only in a native site (§4 item 7, D174) | `proven` against the stand-in provider (`k3s-native-edge`, `NATIVE_EDGE_EGRESS_OK`) |
| A backend whose facts come from a site, not from the fabric (D138, D162) | `proven` for kind `hcloud` on k3s (§12; `k3s-native-edge`). Kind `lan`: the same code, no suite, not claimed |
| The entry kind `local` (§11, D172) | §11 |

## 11. The entry kind `local` (D165, D172)

A site chooses one entry kind. Never both on one node: one uplink is
either steered into the VRF or handled by Cilium.

| | `ecmp` (§1 to §10) | `local` |
|---|---|---|
| The uplink | no Cilium device; steered into the VRF | a Cilium device |
| Who serves | every node with a ready backend | the holder of the floating address, with its own backends (`externalTrafficPolicy: Local`) |
| Tunnels, VRF, reply tables | yes | none |
| The client's address | kept | kept |
| A move of the address | `floating-ip`, then the anchor (§5) | `floating-ip` only: the new holder serves if it has a backend |
| No backend on the holder | other nodes serve | refused at once: Cilium answers with ICMP unreachable |
| Cilium's host firewall on the public link | does not guard it; the nftables matrix does (D173) | guards it |
| Speed | a tunnel's (D158) | the network's |

Status: `proven` on k3s for a site of kind `hcloud` against a stand-in
provider (`k3s-native-edge-local`). Kind `lan`, rke2: no suite.

- The kind is the border setting `entryKind`, one value for all
  borders of an instance (D179). With `local` the service builds no
  link, rule, table, nftables chain or FRR; it only exports the entry
  (for `floating-ip` and the pool check). Backends, an allowlist and
  the `translated` kind are evaluation errors there.
- `floating-ip` asks no FRR for health: the node is Ready and the
  gateway answers. There is no drain by `bgp graceful-shutdown`, and a
  holder without a ready pod keeps the address and refuses.
- Measured (one run, 2026-12-24): 45 of 45 connections per family by
  the holder's own pod with the client's address; the holder without a
  pod refuses within about a second and no other server answers; the
  holder dies and the next one serves after 25.3 s (15 of 317 requests
  failed on IPv4, 19 of 310 on IPv6; the longest gap 19.2 s and 22.1 s).
- A limit, asserted in the suite as it was found: a full scan of a
  server's public addresses finds the NodePort of the open
  LoadBalancer Service on its public IPv6 address (not on IPv4, not
  the gated Service's). The public card is a Cilium device and Cilium
  answers a NodePort there ahead of nftables. The Service is open to
  the internet anyway, so nothing closed is opened; the port is one
  more address of it. Why IPv4 differs was not found. A Service
  without NodePorts (`allocateLoadBalancerNodePorts: false`) should
  have none; not tested.
  With the kind `ecmp` the same scan finds nothing.
- Before the build: VM probe `specs/evidence/2026-12-23/native-border-probe.md` (findings 5 to
  7).
- Not possible beside `ecmp` on one node with a rule or an nftables
  hook: Cilium's program on the uplink answers before any route
  lookup (findings 8, 9). A program ahead of Cilium worked (finding
  10) and is not chosen (D172).
- Not proven: the host policy in `enforce` with this kind (the suite
  runs it in `audit`); a drain; a real provider.

## 12. A backend and a border on a site (D138, D150, D179)

Status: `proven` on k3s for a site of kind `hcloud` against a stand-in
provider (`k3s-native-edge`; nix-unit `site`, `edge`). Kind `lan`: the
same code, no suite, not claimed. rke2: no suite.

A machine of the instance takes its facts from one transport: a
routed fabric (§10, unchanged) or a site (`node_transport` version 2).
A machine with neither is an evaluation error.

| What the fabric gave | On a site |
|---|---|
| The backend's AS number | Its own: the role setting `asn`, or a private one derived from instance and machine name (4210000000 and up). Setting `asn` on a fabric member is an error. Equal to a border's or to the cluster's Cilium number is an error |
| FRR on the backend | `edge` runs it: one instance in the default VRF with no neighbour but the edge sessions and Cilium's (D179 part 1). A site still has no FRR on a node that is no edge backend |
| What is announced | Cilium peers with the local FRR on a site only when the node is an edge backend and the cluster has a public pool, and announces only public pools: no pod range, no private pool (D179 part 2). FRR keeps the entry out of the kernel (`noFib`) |
| The tunnel's outer address | The node's address on the node link, not `endpoint`: the tunnels run on the provider's private network |
| The tunnel MTU | The node link's MTU less 80 (1370 on a private network of 1450) |
| The inside ranges of the border guard | The site's ranges and the cluster's |

What a border that is a server of the cluster gets (D150):

- The uplink is the site's public link. Its name is kept out of
  Cilium's `devices` on every member, so every member that has a link
  of that name must be a border of the instance (error otherwise), and
  the node link can be no uplink.
- The source filter of the site admits the edge tunnels' border ends
  on the backend (D178's filter would drop them as outside senders).
- The reverse-path exemption for the border's own IPv6 pods on the
  self link and the VRF.
- Cilium's host policy gets two rows from the tunnels' addresses: BGP
  (179/TCP) and BFD (3784/UDP) from the border ends and from the host
  itself. Without them an enforced host policy drops the sessions: the
  suite's control denies BFD on one node and exactly that peer goes
  down.
- Every server is border, backend and k3s server: three tunnels and a
  self link per machine, seven BGP sessions and six BFD peers.

What `k3s-native-edge` measured (one run, 2026-12-24, three servers,
a stand-in provider, about 3.5 requests a second per family):

| Event | IPv4 | IPv6 |
|---|---|---|
| 45 connections | spread over the three servers, none failed | the same |
| A drain of the holder (`bgp graceful-shutdown`); the entry moved after 24.7 s | 5 of 262 failed, the longest gap 4.0 s | 5 of 262, 2.8 s |
| A server that is no holder dies | 1 of 147 failed, 1.5 s | 0 of 151 |
| The holder dies; the next holder after 25.3 s (the Lease) | 14 of 322 failed, the longest gap 18.0 s | 16 of 315, 20.6 s |

During the drain the stand-in refused 21 packets with the entry as
source from a server that no longer held it: between the provider's
move and the anchor's, replies still leave by the old holder. The run
does not tell which failed request falls in that window.

Not proven: a real provider; kind `lan`; rke2; the border guard,
`notrack` and the MSS clamp (§4 items 11 to 13) under attack on a
border of a site (they are rendered, no suite attacks them); the allowlist, the
`translated` kind and a `routed` entry on a site; a border that is no
member of the cluster on a site; an elastic backend (D150).
