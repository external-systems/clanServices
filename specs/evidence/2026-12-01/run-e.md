# Run E (round 4): edge ECMP (specs/edge-ecmp.md §8)

- Branch `probes-2026-12-01-e` (from `probes-2026-11-30-r`). Suite
  `k3s-data-plane` cut to: boot, cluster, then `probe E`. Nodes: alpha
  (k3s server, fabric spine, border), beta (agent, leaf, border), zeta
  (agent, leaf, backend only; named so the router keeps `.3`), router
  (the provider and the internet client `198.51.100.7`,
  `2001:db8:ff::7`). Prototype `run-e.patch`.
- Cilium devices: the fabric links, the loopback, `ei+` (edge tunnels
  and the border's self link); **not** `eth1` (the uplink).
- The owner's cases:
  - Hetzner: a failover IP (`fip`, `172.16.1.100/32`) and a failover
    subnet (`fsub`, `172.16.1.112/28`, `fd11:1::200/120`) that move
    between the borders.
  - Home: the ISP prefix `2001:db8:5::100/120` routed to the home router
    (alpha), rewritten to the ULA `fd11:1::100/120` (G20 `translated`).

## Prototype (set up by the probe at run time)

| Piece | Where | What |
|---|---|---|
| Edge tunnels | border `eo-<node>` (in VRF `edge`) ↔ node `ei-<border>` (a Cilium device) | WireGuard; the node accepts any source; the border accepts only the node's tunnel address and entry sources |
| Self link | border `eo-self` (VRF) ↔ `ei-self` (Cilium device) | a veth: the border's own pods join its ECMP set |
| VRF `edge` (table 4300) | borders | BGP from every backend over the tunnels, `maximum-paths 8`, L4 hash; a default via the uplink's gateway; unreachable routes for unused entry addresses |
| Steering | borders | `iif eth1 to <entry> lookup 4300` (pref 900); `l3mdev` at pref 940 |
| Backend announcements | every node | over its edge sessions only the entry VIPs its own Cilium announced (`as-path` of the local Cilium session) |
| Return path | every node | per entry a table: `default` resolved through the entry's **anchor** (a /32 only the holder announces), throw routes for fabric and pod ranges, a blackhole default as the floor; `from <entry VIPs> lookup <table>` (pref 950) |
| Provider | router | routes each entry to its holder; anti-spoofing: an entry source only from the holder's MAC |

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed before the probe: zeta had no uplink (the k3s wrapper's netif instance lacked zeta; IfState left `eth1` an orphan, down) | probe defect, not a result |
| 2 | suite passed; probe E ran to the end but **no edge BGP session came up** (all `Connect`), so no entry answered | raw: `run-e-2.txt`. Causes below; E9 and E5 are results |

### Run 2: what it showed (VERIFIED-VM)

- **Self link blocked by the shared local table:** the border's VRF
  instance connected to the border's own default-side address
  (`ei-self`). Rule 0 (`lookup local`) comes before the VRF's `l3mdev`
  rule, so the kernel delivered it over `lo`, and the fabric guard's
  "BGP on the loopback is for root" rule rejected it (`bgpd` runs as
  `frr`): 180 rejects on alpha, 164 on beta. Fix: `l3mdev` at pref 1,
  `local` at pref 2 (the usual VRF order); default-VRF traffic is
  unchanged (no `l3mdev` master: it falls to `local`).
- **Remote sessions:** the host firewall opens BGP only on fabric
  links; the edge links need `tcp dport 179` (on `ei-*`, `eo-*`, the
  VRF device).
- IPv4 over every edge tunnel answers ping; IPv6 over none (run 3
  diagnoses).
- **E9 holds** without the edge path: outside → a pod, a ClusterIP, a
  fabric loopback or a private VIP through the border's uplink is
  dropped by the existing guards (`outside to the cluster's pods and
  Services`: 6, `outside to a fabric address`: 2 on alpha). A backend
  sending a non-public source into its edge tunnel: nothing reached the
  router (WireGuard's allowed IPs on the border end).
- E5: the border's own address answers as before.
- Cilium picks up `ei+` devices created at run time (`ei-self`,
  `ei-alpha`, `ei-beta` listed as devices).
- Probe defect: the home rewrite's heredoc ended inside the shell
  wrapper (rc=2).
| 3 | suite passed; **IPv4 edge sessions up** (anchors learned on every node, the borders' VRF holds 2 then 3 ECMP paths to `.100`); entries still did not answer | raw: `run-e-3.txt`. Cause: the border setup ran as one `&&` chain; `ip rule del pref 0 lookup local` failed (Cilium had already moved `local` to pref 100), so the steering rules and the rest never ran (probe defect). E2 path counts, E8 (3 paths with the self link) and E9 again hold |

### Run 3 facts (VERIFIED-VM)

- Cilium moves the `local` rule to pref 100 (its proxy rule sits at
  pref 9). The VRF rule `l3mdev` at pref 1 is enough for the self link:
  it matches only traffic with a VRF master, so default traffic keeps
  Cilium's order. The edge design must not touch `local`.
- IPv6 over the edge tunnels works (run 2's failure was the chain).
- With `l3mdev` only at pref 1000 (v6 in this run), the v6 self session
  again went over `lo` (82 "BGP on the loopback is for root" rejects).
- ECMP paths follow the backends: 2 (beta, zeta), 3 with the border's
  own pod through the self link (E8), 3 on beta after the move (E4).
| 4 | suite passed; every setup step ran (rules in place, VRF ECMP routes to `.100`, `.113`, `.115` via `eo-beta` and `eo-zeta`, anchors learned); **entries still did not answer**; the v6 anchors were missing | raw: `run-e-4.txt`. Run 5 traces one request per hop (nftrace, Cilium drops, WireGuard counters, the static return tables) |
| 5 | suite passed; the trace found two gaps; entries still silent | raw: `run-e-5.txt` |

### Run 5: the trace (VERIFIED-VM): two gaps, fixes for run 6

1. **The reverse-path filter drops the client's SYN on the border.**
   nftrace on alpha: `inet nixos-fw rpfilter policy drop` for every
   packet from `198.51.100.7`. The reverse lookup (to the client, from
   the VIP, `iif eth1`) matches the border's own return rule (`from
   172.16.1.100 lookup 4401`: the border is a backend too) and does not
   resolve to `eth1`. The same holds for replies arriving on an edge
   link from another backend (ECMP picks a different link). Fix: narrow
   exemptions in NixOS's `rpfilter-allow` chain
   (`networking.firewall.extraReversePathFilterRules`): `eth1` to an
   entry, `eo-*` from an entry, `ei-*` to an entry. Not a loose filter
   for everything.
2. **The return table's floor won over the anchor route.** zebra counts
   a kernel route as distance 0: the kernel `blackhole default metric
   4000` beat the static `default via <anchor>` (distance 1; shown as
   `S` not selected, `K>*` blackhole). Every reply was black-holed. Fix:
   the floor is a static `blackhole` at distance 250 in FRR.
- staticd `ip route 0.0.0.0/0 <anchor> table N` resolves recursively
  through the BGP-learned anchor in the main table: `via 192.168.78.1
  (recursive) via 10.250.x.0, ei-…` (doc check C3 confirmed in a VM).
- On the backends the request never reaches netfilter (no nftrace: Cilium
  serves it in eBPF at the edge link) and Cilium reports no drop; each
  backend's Cilium has the LB frontend `172.16.1.100:80` with its local
  backend.
- IPv6 edge sessions stay `Idle` (never connect); run 6 prints the
  neighbour detail.
| 6 | suite passed; the return tables are right now; entries still silent; v6 sessions fail | raw: `run-e-6.txt` |

### Run 6 (VERIFIED-VM)

- **Return tables fixed:** with the floor as a static blackhole at
  distance 250, every node's per-entry table holds `default via
  <tunnel> dev ei-<holder>` resolved through the anchor (`proto 196`,
  staticd).
- **IPv6 edge sessions need a link-local address on the tunnel:** FRR
  resets them (`nexthop_set failed … update_if: (None)`; `Nexthop
  local: ::`). WireGuard links have no IPv6 link-local of their own; the
  fabric's links get one from IfState; the veth self link has one and
  its v6 session works (the v6 anchors arrive over it). Fix: a
  link-local on each edge tunnel end.
- The rpfilter exemptions removed the drop verdicts on the border
  (no `policy drop` in the trace); requests still time out. Run 7
  prints the raw trace and captures inside the backend pod.
| 7 | failed in probe E at the pod capture: `crictl` needs the k3s containerd socket (probe defect) | not a result |
| 8 | suite passed; **IPv6 edge sessions Established** (link-locals on the tunnels); the border accepts and forwards the SYN (rpfilter `accept`, FORWARD, POSTROUTING); the reply route on zeta is right (`via ei-alpha table 4401`); zeta's pod saw no packet for the one request (it may have hashed to beta) | raw: `run-e-8.txt`. Run 9: four source ports, captures in both backend pods, Cilium event monitors |
| 9 | suite passed; **the request reaches the backend pod and the pod answers; the reply dies on the backend** | raw: `run-e-9.txt` |

### Run 9: the reply path (VERIFIED-VM): design gap

- The border sent the SYN out `eo-zeta` (nftrace: `iif eth1` → `oif
  eo-zeta`); zeta's pod received it from `198.51.100.7` (client
  address kept) and answered `SYN, ACK`.
- Cilium on zeta handed the reply **to the stack with the pod address
  as source** (`-> stack … 10.1.1.34:8080 -> 198.51.100.7`, ifindex 0:
  legacy host routing). The stack's lookup for `from 10.1.1.34` matches
  no return rule (they match the VIP source) and zeta has no default
  route: `ICMP DestinationUnreachable(Net)` back to the pod. Cilium's
  reverse NAT to the VIP happens later, at the egress device.
- So a return rule keyed on the VIP source never matches under legacy
  host routing. Run 10 tests (V1) a rule keyed on the pod source and
  (V2) BPF host routing, where Cilium reverse-NATs before its own FIB
  lookup.
| 10 | suite passed; **edge ECMP works end to end with a return rule keyed on the pod source** (V1); BPF host routing (V2) did not change it (whether the agent switched is unverified) | raw: `run-e-10.txt` |

### Run 10 (VERIFIED-VM): edge ECMP works

V0 to V3 (six requests from six source ports to `172.16.1.100`, holder
alpha, backends beta and zeta):

| Variant | Result |
|---|---|
| V0 return rule `from <VIP>` (legacy host routing) | 6 of 6 fail |
| **V1 return rule `from <pod CIDR> to <client>` → the entry's table** | **6 of 6 answered** (both backends) |
| V2 `enable-host-legacy-routing: false`, agents restarted, rule `from <VIP>` | 6 of 6 fail (the agents' routing mode was not read back: run 11) |

The rest of the run used V1's rule (a stand-in: it names the test
client and one entry's table):

| Probe | Result |
|---|---|
| E1 spread, v4 failover IP | beta 18, zeta 22 (holder alpha has no backend) |
| E1 v4 failover subnet / v6 home (ISP prefix rewritten to the ULA) / v6 literal | 18/22, 16/24, 21/19 |
| E1 the client's address at the backend | `198.51.100.7` |
| E1 one keep-alive connection, 10 requests | one pod for all 10 |
| E2 ETP Local | 2 paths; zeta's backend gone → 0 paths via zeta, all to beta; back → 2 |
| E7 1 MB down (v4, v6 home), 1 MB up | 1000000, 1000000, HTTP 200 |
| E7 UDP 64 / 1200 / 1472 / 1472 / 3000 bytes | 64, 1200, **0** (first 1472: path MTU learned), 1472, 3000 |
| E8 the border's own pod in its ECMP set (self link) | 3 paths; alpha 23, zeta 21, beta 16; v6 home 13/6/11 |
| E9 outside → pod, ClusterIP, fabric loopback, private VIP through the border | all refused |
| E9 a non-public source into an edge tunnel | dropped (nothing at the router) |
| E9 an unused entry address | without unreachable routes: a 3 s timeout; **with them: refused in 1 ms** |
| E5 the border's own address | local, unchanged |
| **E4 the failover IP moves alpha → beta under traffic** | **1 failed request of 91 (0.1 s)**; served by all three after; every node's return table now points at beta |
| E11 two holders (fip on beta, fsub and home on alpha) | all spread over three nodes |
| E14 on-link provider (asks ARP/NDP): no proxy | fails (as it must) |
| **E14 proxy ARP / proxy NDP on the holder, no local address** | **answered** (v4 20 of 20, v6 20 of 20); the local table holds no entry address |
| **E12 provider BGP (simulated): the router ECMPs to both borders, both announce the anchor** | **answered by all three backends**; both borders' edge tunnels carry traffic; the return table holds an ECMP default over both borders |

Not valid this run: E3 (the control removed the VIP rule, but V1's
rule carried the replies), E6 (`/drip` refused: 400, a wrong URL), E10
(the result lines were cut).

### What run 10 means for the design

- The request path is proven: the border's steering rule, VRF ECMP
  over edge tunnels, Cilium serving the VIP on an edge link with ETP
  Local, the client's address kept, the self link.
- **The return path is chosen by the pod's address, not the VIP**
  (legacy host routing: Cilium reverse-NATs on the egress device after
  the kernel's lookup). A per-entry return table keyed on the VIP
  source never matches. Run 11 reads back BPF host routing; if it does
  not help, the return design must not depend on knowing the entry
  (one return set for all entries, or hub forwarding between borders).
| 11 | suite passed; **BPF host routing was already on** (`Routing: Network: Native Host: BPF`) and the reply still went to the stack with the pod's address | raw: `run-e-11.txt`. Cilium source read (below) |

### Run 11 and Cilium 1.20.3's source: the return path is chosen by the pod's address (VERIFIED-VM, source)

- `cilium-dbg status`: `Routing: Network: Native Host: BPF` before
  and after V2; V0 and V2 both fail with a VIP-keyed rule; V1 (pod
  source) works again.
- Source (`bpf/bpf_lxc.c`, `bpf/lib/nodeport.h` at v1.20.3): a local
  backend's reply takes the reverse-NAT tail call only when its CT entry
  has `node_port` set. The pod's own ingress CT entry sets `node_port`
  only with SRv6 (`#if defined(ENABLE_NODEPORT) && defined(ENABLE_SRV6)`),
  so the reply is handed to the stack (or the FIB) **with the pod's
  address**, and the reverse NAT to the VIP happens on the egress
  device (`to-netdev`). There is no "reply by the ingress interface"
  path (no stored ifindex is used).
- Consequence: the backend cannot pick a return path per entry (it only
  sees pod → client). The return design must be entry-agnostic on the
  backend.

### Design fix D1 (run 12 probes it)

1. **Backend:** all pod traffic to outside addresses (`from <pod CIDR>`,
   throw routes for private, pod, Service, pool, fabric and underlay
   ranges) goes to a shared return table: `default via <return anchor>`,
   an address every border announces → ECMP over the edge tunnels. The
   reverse NAT happens on the edge tunnel (a Cilium device), so the
   border receives the VIP as source.
2. **Border relay:** `from <entry> lookup <relay table>` (pref 950,
   before the VRF's `l3mdev` rule at 1000): on the holder a direct route
   to the uplink's gateway; on any other border `default via <entry
   anchor>`, which leads into the holder's VRF over the edge tunnel.
3. **Pod egress from edge backends leaves through the borders**,
   masqueraded at the border's uplink (`10.250.0.0/16`, `fd00:250::/32`
   are the tunnel ranges); replies to the masqueraded traffic are
   steered into the VRF (`iif eth1 to <tunnel range>`). At home the
   router is the gateway anyway; on a cloud this gives one egress
   address. **Owner decision** (it changes egress for edge backends).
4. The VRF's `l3mdev` rule stays at pref 1000; the border's self session
   is passive on the VRF side (the default side connects into the VRF,
   so nothing is delivered over `lo`).
| 12 | suite passed; D1 partly works: about a quarter of new connections answered, a keep-alive connection held; the return anchor gives every backend an ECMP default over both borders; the relay through the non-holder fails; pod egress through a border timed out | raw: `run-e-12.txt`. Run 13: relay rules at pref 0 (before `l3mdev` at pref 1, which the self session needs), a trace of the relay hop and of pod egress |
| 13 | suite passed; relay routes right on both borders (`route get … iif eo-zeta`: alpha → `eth1` table 4401, beta → `ei-alpha`); but **no reply with the VIP source reached either border** (nftrace empty) while zeta was the only backend; pod egress reached alpha masqueraded to the tunnel address (`10.250.3.1`) and was masqueraded again at `eth1` | raw: `run-e-13.txt`. Run 14 captures zeta's outgoing edge traffic (after Cilium's egress program) |
| 14 | suite passed; zeta (the only backend) **receives the SYNs on `ei-alpha` and sends nothing back on either tunnel**; the kernel's route for the reply is right (`from 10.1.1.5` → `via 10.250.3.0 dev ei-alpha table 4400`) | raw: `run-e-14.txt`. The reply dies inside zeta; table 4400's default is an ECMP route resolved through the return anchor (a nexthop group). Run 15 isolates it: single path, plain kernel ECMP, Cilium drops |
| 15 | suite passed; **the route's shape is not the cause**: an FRR nexthop-group ECMP default, a single-path kernel default and a plain kernel ECMP default all fail; Cilium drops every reply at **`nodeport_egress.h:605`, "FIB lookup failed, 4"**: the second FIB lookup after the reverse NAT, by the VIP source, found no route (runs 12 to 14 had no `from <VIP>` rule) | raw: `run-e-15.txt`; research: `research-cilium-reply.md` |

### Runs 12 to 15 explained (VERIFIED-VM + Cilium source and PR 26638)

Cilium's reply path for a local backend behind an external router:

1. `bpf_lxc` looks up by the **pod** source (ip rules honoured) and
   sends the reply to that route's device.
2. On that device, if it is a **Cilium device**, `to-netdev`
   reverse-NATs to the VIP and **looks up again by the VIP source**
   (ip rules honoured, `nodeport_egress.h`); if the result is another
   device it redirects there; if there is no route it drops ("FIB
   lookup failed").

So D1's shared return path was not needed and its missing VIP rules
broke it. **Design D2** (run 16): the per-entry tables and `from <VIP>`
rules on every backend (the original anchor design), plus a first hop
to a Cilium device: a normal node's default route is its uplink, which
is a Cilium device (Cilium's usual setup); a border, whose uplink is
not, sends its pods' outside-bound traffic to the self link. Pod egress
stays on the node's own uplink on normal nodes; on a border it goes
through its VRF and is masqueraded at the uplink.
| 16 | suite passed; D2 partly: **zeta (a normal node, uplink a Cilium device) answers** (keep-alive held, served requests); **beta (a border as backend) fails**: its pod's SYN-ACK goes "to network" on `ei-self` (the first hop works), no Cilium drop, but nothing reaches the client | raw: `run-e-16.txt`. Run 17 tests each backend alone with captures at every hop |
| 17 | suite passed; each backend alone: **zeta 8 of 8**: Cilium's events show the mechanism (`-> network … ifindex eth1 10.1.0.167:8080 -> client` then `-> network … ifindex ei-alpha 172.16.1.100:80 -> client`: the pod-source first hop, then the redirect by the VIP lookup); **beta 0 of 8**: its SYN-ACK goes "to network" on `ei-self` and no packet appears on any device after | raw: `run-e-17.txt`. Cause: the border's first-hop route was `default dev ei-self` without a gateway; `ei-self` is a veth (L2), so the kernel needs a neighbour for the client's address, nobody answers, the packet waits in the neighbour queue and dies. Fix (run 18): `default via <eo-self address> dev ei-self` |
| 18 | suite passed; **design D2 holds** (table below) | raw: `run-e-18.txt` |

### Run 18: design D2 (VERIFIED-VM): fix HELD

Return path: per-entry tables (`default via <entry anchor>`) and `from
<entry VIPs>` rules on every node; the first hop by pod source is a
Cilium device (zeta: its uplink, by a per-node `CiliumNodeConfig`;
borders: the self link, `default via <eo-self address> dev ei-self`).
Cilium's `to-netdev` reverse-NATs and redirects by the VIP lookup.

| Probe | Result |
|---|---|
| E1 v4 failover IP / v4 failover subnet / v6 home (rewritten to the ULA) / v6 literal | zeta 18 beta 22 / beta 26 zeta 14 / 20 20 / 22 18; client address kept; one keep-alive connection on one pod |
| E2 ETP Local | paths follow the backends (2, then 1, then 2) |
| **E3 control: zeta without its entry rule** (the VIP lookup falls to its uplink) | requests fail, the provider's anti-spoofing **drops 3**; restored: zeta 10, beta 10 |
| E7 MTU | 1 MB both ways; UDP 64 to 3000 bytes (the first 1472 lost while the path MTU is learned) |
| E8 the border's own pod | alpha 23, beta 17, zeta 20; v6 home 11/10/9 |
| E9 hostile | all refused; unused entry address refused in 1 ms |
| **E4 the failover IP moves alpha → beta under traffic** | **1 failed of 93 (0.1 s)**; the provider's anti-spoofing counted 2 replies from the old holder in the switch |
| E11 two holders | all three backends serve both entries |
| E10 zeta's FRR restarts (graceful-shutdown) | 0 failed of 185 |
| E10 the holder of the failover subnet (alpha) restarts FRR (graceful-shutdown) | 5 failed of 185 (1.2 s, 2.4 s) |
| E10 the holder of the failover IP (beta) restarts FRR (no graceful-shutdown) | 4 failed of 169 |
| E14 on-link provider, proxy ARP (v4) | 20 of 20 |
| E12 provider BGP (simulated): ECMP to both borders | beta 20, alpha 17, zeta 23 |

Not yet good: H "beta alone" right after setup (the router answered
beta's SYN-ACK with a reset; beta serves normally later in the run),
E14 proxy NDP (v6), E15 pod egress (the test server's quoting), E6
(go-httpbin refuses a 20 s drip: its limit is 10 s). Run 19.
| 19 | suite passed; D2 again holds (E1 spread v4/v6, E4 move 1 failed of 91, keep-alive); leftovers below | raw: `run-e-19.txt` |

### Run 19 (VERIFIED-VM)

- **"beta alone" right after setup:** the router answered beta's SYN-ACK
  with a reset (the client socket was gone); repeated at the end of the
  run (H2: beta alone, the failover IP on beta and the failover subnet
  on alpha) **8 of 8 for both entries**, a clean handshake in the
  router's capture. A start-up transient, not a path fault.
- **E6 flow stability (FRR 10.7, no resilient hashing):** 24 downloads
  of 9 s each; zeta's backend leaves after 3 s: **15 complete, 9 cut**
  (zeta's own share plus about one moved flow); zeta's backend joins:
  **15 complete, 9 cut** (adding a nexthop re-spreads the hash). The
  control in this run was mixed with the previous runs' output (one
  file for all runs; fixed in run 20).
- **E14 proxy NDP:** alpha answers the router's solicitation for
  `2001:db8:5::101` by proxy (`neighbor advertisement, tgt is
  2001:db8:5::101`); the router's entry stayed `FAILED` in the check
  before; run 20 reads it after the answer.
- **E15 pod egress:** no connection reached the test server from either
  pod; run 20 adds Cilium's event monitor (a policy drop is suspected).
| 20 | suite passed; **E6 valid**, **E14 v6 holds**, **E15 holds on a normal node**; a border's pod egress fails | raw: `run-e-20.txt` |

### Run 20 (VERIFIED-VM)

| Probe | Result |
|---|---|
| E6 24 flows of 9 s, zeta's backend leaves after 3 s | 13 complete, **11 cut** |
| E6 zeta's backend joins | 17 complete, **7 cut** |
| E6 control, nothing changes | **24 of 24** complete |
| **E14 proxy NDP** on the holder (v6, no local address) | **holds**: after a fresh solicitation the router's entry is `REACHABLE` (alpha's MAC) and the request is served; the earlier failures were the router's cached `FAILED` entry from the "no proxy" step |
| **E15 a normal node's pod → the internet** | **holds**: the connection arrived from zeta (`zeta.test.clan`: Cilium's BPF masquerade on its uplink) |
| E15 a border's pod → the internet | **fails**: the SYN leaves the pod on `ei-self` (Cilium: `-> network … ifindex ei-self`), no answer; run 21 traces it |
| E1, E2, E4 (2 failed of 84, 1.2 s), E8, E11, E12, E14 v4 | hold again |
| 21 | suite passed; a border's pod egress traced: masqueraded correctly (the router sees `192.168.1.1` and answers), **alpha answers the SYN-ACK with a reset** | raw: `run-e-21.txt`. Cause: after the reverse NAT the destination is `10.250.1.1`, the self link's own address, a local address of the border; Cilium's `local` rule (pref 100) delivers it before the steering rule (pref 901). Fix (run 22): steer `iif <uplink> to <tunnel range>` at pref 50, before `local` |
| 22 | suite passed; D2 holds again (E1, E4 1 failed of 93, E8, E11, E12, H2); **a border's pod egress now completes the handshake** (alpha's conntrack `ASSURED`: `10.250.1.1` → masqueraded `192.168.1.1`, reply un-NATed into the VRF) | raw: `run-e-22.txt`. The one-shot `nc` test server reset or stalled the HTTP exchange for both pods (zeta's connection arrived too); run 23 uses a real HTTP server. E6 this run: leave 20/4 cut, join 11/13 cut, control 24/24 |

## rke2 parity (E13): suite `rke2-data-plane`, same probe (VERIFIED-VM)

| # | Result | Note |
|---|---|---|
| rke2-1 | suite passed (711 s); **D2 holds on rke2** | raw: `run-e-rke2-1.txt` |

| Probe | rke2 result |
|---|---|
| E1 v4 failover IP / subnet, v6 home (ULA) / literal | 21/19, 22/18, 19/21, 18/22 |
| E3 control (a backend without its entry rule) | provider anti-spoofing drops 2 |
| E8 the border's own pod | beta 26, alpha 17, zeta 17 |
| E9 unused entry address | refused in 1 ms |
| E4 failover IP moves under traffic | 2 failed of 89 (1.2 s) |
| E11 two holders | all three backends serve each entry |
| E6 leave / join / control | 20 ok 4 cut / 16 ok 8 cut / 24 ok |
| E12 provider BGP | 18/21/21 |
| H2 beta alone | 8 of 8 per entry |
| E14 proxy NDP (v6, after a fresh solicitation) | `REACHABLE`, served |
| E14 proxy ARP (v4) | failed in this run: the router kept the `FAILED` entry from the "no proxy" step (the same artefact as v6 before a flush); run 24 flushes the router's neighbour entry after adding the proxy |
| 23 | suite passed; E1 spread v4/v6, keep-alive, **E4 the failover IP moves under traffic: 0 failed of 98**; the HTTP test server did not start, yet both pods (zeta: uplink; alpha: border, VRF and masquerade) got "connection refused" from `198.51.100.7`: the reset made the round trip | raw: `run-e-23.txt` |
| rke2-2 | not a result: the remote builder's SSH connection failed (`failed to start SSH connection`) | infrastructure |
| 24 | suite passed (571 s); **the final k3s run: every probe holds** (table below) | raw: `run-e-24.txt` |

### Run 24: the final k3s run (VERIFIED-VM): design D2, every case

| Probe | Result |
|---|---|
| E1 v4 failover IP / subnet, v6 home (ISP prefix rewritten to the ULA) / literal | 24/16, 21/19, 20/20, 25/15; client address kept (v4, v6); keep-alive on one pod |
| E2 ETP Local | paths follow the backends |
| E3 control (a backend without its entry rule) | the provider's anti-spoofing drops 3; restored |
| E7 MTU | 1 MB both ways; UDP 64 to 3000 bytes |
| E8 the border's own pod | zeta 25, beta 15, alpha 20 |
| E9 hostile; unused entry address | all refused; refused in 1 ms |
| E4 the failover IP moves under traffic | 1 failed of 96 (0.1 s) |
| E11 two holders | all three backends serve each entry |
| E6 24 flows: a backend leaves / joins / control | 18 ok 6 cut / 16 ok 8 cut / 24 ok |
| E10 FRR restart: backend (graceful-shutdown) / holder (graceful-shutdown) / holder (none) | 0 of 186 / 5 of 186 / 5 of 163 (4.7 s) |
| E14 on-link provider: proxy ARP / proxy NDP on the holder | 20 of 20 / 20 of 20 |
| E12 provider BGP: the router ECMPs to both borders | 18/22/20 |
| **E15 pods reach the internet** | **zeta (normal node, its uplink) `ok`, the server logged `192.168.1.4`; alpha (border, self link → VRF → masquerade) `ok`, conntrack `ASSURED` `10.250.1.1` → `192.168.1.1`** |
| H2 beta alone | 8 of 8 per entry |
| rke2-3 | suite passed (816 s); **the final rke2 run: every probe holds** | raw: `run-e-rke2-3.txt`: E1 27/13, 16/24, 23/17, 18/22; E3 drops 3; E8 21/20/19; E4 2 failed of 85; E6 15/9, 19/5, 24 ok; E14 proxy ARP 20 of 20, proxy NDP 20 of 20; E12 29/14/17; E15 both pods `ok` (the server logged `192.168.1.4`); H2 8 of 8 per entry |

## Verdict (round 4)

**Edge ECMP holds for the owner's cases on k3s and rke2** (runs 24 and
rke2-3): a Hetzner failover IP and failover subnet that move between
borders, and a home ISP prefix rewritten to a ULA pool, both spread over
every node with a ready backend (the border's own pods too), the
client's address kept, replies by the holder (the provider's
anti-spoofing proves it), provider BGP as a second tier. The design and
its measured limits are `specs/edge-ecmp.md` §4 to §7.
