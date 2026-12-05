# The data plane contract

One file. Every promise the clan services make about packets, guards and
network changes is a clause here. A promise that is not a clause is not
promised.

- Date: 2026-12-03. Code: main at `4214cb3`. This file is ahead of the
  code: it states the TARGET, and says for each clause what is true today.
  Part 2 (`specs/part2-plan.md`) builds it; a slice that lands a clause
  changes its status here in the same commit.
- It is a living document. The owner changes it when a better design or
  a use case needs it. The safety behaviour itself never drops.
- Evidence of the review that wrote it: `specs/review-2026-11-29.md`
  (the facts of two probe rounds on VMs).

## 1. How to read a clause

| Column | Meaning |
| --- | --- |
| Id | Stable. `DP-<area><n>`. Code comments, suites and docs cite it. Never reused. |
| Promise | The behaviour, in one or two sentences. What an actor can and cannot do. |
| Owner | The service or library that must keep it. |
| Mechanism | How the target design keeps it. A mechanism may change; the promise may not. |
| Today | The status at `4214cb3` (words below). |
| Proof | The suite verdict or the check that proves it. For a clause that is not proven: the proof part 2 must add. |

Status words:

| Word | Meaning |
| --- | --- |
| `proven` | A VM suite verdict or a static check proves the promise today. |
| `built` | In code. Checked by eval or nix-unit only. No VM proof. |
| `planned` | Decided. Not in code. |
| `broken` | A VM probe showed the promise FAILS today. The review file has the evidence. |
| `fix-held` | Added to `broken` or `planned`: a prototype of the mechanism was probed on a VM and held, with its control. |
| `withdrawn` | The promise went with its mechanism. The row stays so the id is never reused. |

Rules for proofs (enforced by `checks.contract`, DP-T1):

1. Every clause names at least one proof, or one stated limit (§11).
2. A "cannot" proof (a hostile verdict) has a positive control in the
   same run: the same path works for the actor that is allowed.
3. A verdict id in a suite belongs to one clause. A verdict that no
   clause names fails the check.
4. A proof on a fixture is not a proof of a service. The suite must run
   the service's code.
5. `k3s` and `rke2` are proven separately where the mechanism differs.

## 2. Actors

| Actor | Who | Trust |
| --- | --- | --- |
| Outsider | Any host on an underlay network, a LAN, the Internet, a WAN | None. |
| Member | A machine of the fabric instance | Its own addresses only. A leaf is not trusted for other members' addresses. |
| Spine | A member that relays | Can forge a member source (stated limit L1). TLS, tokens and mTLS hold against it. |
| Pod | A workload in a cluster | None by default. A pod is a source like any other. |
| Zone host | A host behind a `router` zone | Its zone's prefixes only. `fabric = true` lets its traffic into the fabric; it does not make its claims about source true. |
| Translator client | A machine declared as a client of a NAT64 gateway | May use the translator, within its limits. |
| Builder client | A machine or CI key allowed to build on a remote builder | Per trust domain (§9). |
| Operator | Holds deploy access or a cluster-admin kubeconfig | Trusted. Mistakes by the operator are caught at eval where possible (§10). |

## 3. Sender truth

The root finding of the review. On a Cilium device, eBPF delivers a
packet to a local pod before netfilter sees it, and Cilium decides who
the sender is by source address. So nft guards, and the WireGuard ACLs
of other machines, do not protect the first Cilium node.

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-S1 | A packet that arrives on a link that is no fabric link, with a source inside the fabric pools, a pod CIDR or a fabric origin, is dropped before any pod or guard sees it. Both families. | kube | An own tcx source filter, attached ahead of Cilium on every non-fabric Cilium device, of either link kind (Ethernet or WireGuard: the filter reads the network header). Deny set from the consumed contract. Built at Nix build time. | `built` on every kube node (lib/guards; the deny set is the transport's `insideRanges`, the members, the pod CIDRs and the fabric origins); the mechanism is `proven` alone, both families and with a link's own allow set (`guards` G10 to G16). History: `fix-held` on k3s and rke2 ahead of Cilium (`2026-11-30/run-a.md`); on WireGuard links with the network-header variant (`2026-12-01/run-g.md` G9) | `<distro>-hostile`: forged member source and forged pod source from the LAN reach no pod; controls: real member reaches a labelled pod, real outsider reaches a labelled front. |
| DP-S2 | A zone host can only send with a source inside its zone's prefixes. | router | The router drops a packet from a zone link whose source is not routed back to that link (`fib saddr . iif oif missing`: the zone's static prefixes, its delegated /64, a routed subnet behind it). Exempt: the unspecified address (a DHCPv4 discover, duplicate address detection). | `proven` on a router (a source must be routed back to its zone link: `fib` check in prerouting raw). On a kube router the source filter allows a fabric zone's own networks on its link: `built` | `hostile-router` R13, R14, R26; `router-kube` (the guest and H21 phases). The forged-pod-address phase on a kube router goes with slice 7. |
| DP-S3 | Withdrawn (owner, T8, T25). The transit tunnel of the fabric border is gone; the edge tunnel replaces it. Its promise lives in DP-S6 (the border end) and DP-F26 (the backend end). | routed-fabric | none | `withdrawn` | none |
| DP-S4 | A pod cannot send with a source address that is not its own. | kube | Admission refuses the Cilium annotations that switch source verification off (DP-K4). | `proven` on k3s at admission: a pod or a namespace with a Cilium annotation other than the pod pool choice is refused (K63). The packet proof (an annotated pod's forged packets) is not written: the annotation cannot be set any more | `<distro>-hostile` K63. |
| DP-S5 | A source filter that is missing is noticed, and the node closes (DP-H3). | kube | The guard verifier counts the source filter as a guard: a link without it gets it at once (within a second); only when it cannot be attached the machine is locked down (`specs/guards.md` §5). A lockdown at every new link would drop BFD on the other links. | `built` on every kube node; the mechanism is `proven` alone (`guards` G14: back 0.8 s after a detach) | `guards` G14; `<distro>-hostile`: detach the filter on a node, it is back and the forged source stays refused. |
| DP-S6 | A packet that arrives on a border's uplink for an entry address with an inside source is dropped at the border. | edge | The border guard, ahead of the reverse-path exemption for entries (`specs/edge-ecmp.md` §4 item 11). | `proven` on k3s and rke2: forged pod, member and tunnel sources arrive on the uplink and none goes on to a backend (E30); with the guard chain emptied they do (control) | `<distro>-edge` E30, E31; nix-unit `test_borderTable`. |

## 4. The fabric

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-F1 | A fabric link carries a packet only when its source is in the link's `sources` and its destination in its `destinations`. | routed-fabric | One link contract feeds WireGuard AllowedIPs, the FRR lists and the nft sets (D73). | `proven` | `hostile-fabric`. Probe: the three rendered artifacts agree on a running machine. |
| DP-F2 | Only a spine relays between fabric links. A leaf never gives transit. | routed-fabric | Forwarding rules per link class. | `proven` | `routed-fabric`, `hostile-fabric`. |
| DP-F3 | A destination of the consumed contract (fabric pools, pod CIDRs, Service VIP blocks, fabric origins, entry addresses) never leaves by a link outside the fabric. Not at boot, not with BGP down, not during a partial deploy. | routed-fabric | Unreachable aggregates (rendered by IfState) and an egress set for the WHOLE contract. The owner of an origin accepts its declared inside link ahead of the drop. | `built`: unreachable aggregates and the egress drop cover the whole contract, on every member; an inside link is accepted ahead of the drop (nix-unit `test_unreachableAggregates`, `test_guardContractRelayAndReversePath`). History: `fix-held` with Cilium on k3s and rke2 (`2026-11-30/run-c.md`) | `routed-fabric-fail-closed`: with links down, an origin address is unreachable and nothing reaches the LAN gateway; control: with BGP up the fabric route wins. One run on a kube node (pod CIDR and VIP aggregates beside Cilium's routes). |
| DP-F4 | A route is accepted from a neighbour only when the neighbour's contract allows it. This holds during a reload of FRR. | routed-fabric | Prefix-list names are stable; entries are edited in place. `bgp route-map delay-timer 0` is never set. | `built`: prefix-lists are named after their session; a route-map always has its two entries (nix-unit `test_prefixListNamesAreStable`). History: 455 hijacked routes in 12 reloads; `fix-held`: 0 | `hostile-fabric`: a rogue leaf announces in a loop while the contract changes and reloads; 0 installs; control: a route-map entry with no match line installs them. |
| DP-F5 | A neighbour cannot fill the route table. | routed-fabric, kube | `maximum-prefix <N from the contract> restart <M>` per family, hard. | `built`: a hard limit per family from the contract, restart after five minutes (nix-unit `test_fabricRouteLimitIsHard`). History: `fix-held` (`probe2-fabric.md` FAB-5) | `hostile-fabric`: a flooding spine is torn down, no other session restarts, honest traffic 0 % loss. |
| DP-F6 | Withdrawn with the fabric border (T8). An unused entry address is DP-F25. | routed-fabric | none | `withdrawn` | none |
| DP-F7 | Withdrawn with the fabric border (T8). The path of outside traffic for an entry is DP-F23 and DP-F24. | routed-fabric | none | `withdrawn` | none |
| DP-F8 | Withdrawn with the fabric border (T8): no fabric machine has an upstream BGP peer. Provider BGP entries stay `planned` (`specs/edge-ecmp.md` §3). | routed-fabric | none | `withdrawn` | none |
| DP-F9 | No option can widen a link contract to a default route, and no origin, VIP block or entry address can overlap an underlay network, a tunnel endpoint or a deploy target. | routed-fabric | `adjacencies.<r>.extraPrefixes` is deleted. Eval assertions against `underlayCidrs`, endpoints and deploy targets. | `built`: `extraPrefixes` is gone; a carried prefix that holds an endpoint, its underlay network or the deploy target is refused (nix-unit `test_noExtraPrefixes`, `test_fabricOrigin`). Entry addresses: slice 8 | nix-unit: each case is refused. |
| DP-F10 | Relayed traffic does not fill a spine's connection table. | routed-fabric | `notrack` for relayed fabric traffic. | `built`: a spine does not track what it relays between fabric links (nix-unit `test_guardContractRelayAndReversePath`); `fix-held` (earlier probe) | `routed-fabric`: conntrack count stays flat under relay. |
| DP-F11 | A fabric link is judged by its source sets, not by reverse-path filtering. | routed-fabric | Fabric links are exempt from the reverse-path chain. An address-less edge tunnel has kernel `rp_filter = 0`. | `built`: fabric links are exempt from the reverse-path chain on every member (nix-unit `test_guardContractRelayAndReversePath`); `fix-held` (`probe2-fabric.md` FAB-11) | `hostile-fabric`: asymmetric paths pass; a source outside the contract dies in WireGuard. |
| DP-F12 | Without its guard table, FRR does not run and fabric prefixes stay unreachable. | routed-fabric | D75. | `proven` (two layers: the verifier puts a missing guard back; under it FRR does not start without the table) | `routed-fabric-fail-closed`; `hostile-fabric` F26, F28. |

### 4.1 Efficiency (owner, 2026-11-30)

The owner's meaning of "performant" (`specs/use-cases.md` §1). Nothing
here is measured yet. Numbers from VMs on one host are relative only.

| Id | Clause | Owner | Mechanism | Status | Proof it needs |
| --- | --- | --- | --- | --- | --- |
| DP-F13 | The path between two fabric machines is bounded: leaf, spine, leaf; or leaf, spine, spine, leaf when the leaves share no spine. Never longer. | routed-fabric | The derived graph; next-hop-self on spines; no leaf transit (DP-F2). | `proven` (42 of 42 pairs, `2026-11-30/run-e.md`) | `routed-fabric`: a hop-count matrix (TTL) between every pair equals the graph's shortest path. |
| DP-F14 | Traffic between two machines of one site stays in that site when the site has a spine. | routed-fabric | `settings.spines` per leaf; BGP prefers the shorter path. | `built`; held in a probe with T1 (`2026-11-30/run-e.md`). No suite has two sites yet | A suite with two sites: a capture on the far spine sees 0 packets of a same-site flow. |
| DP-F15 | A packet is encrypted once per fabric link and never encapsulated: no tunnel inside WireGuard, Cilium encryption off. | kube, routed-fabric | Native routing only (D72). | `proven` on k3s (`2026-11-30/run-e.md`) | `<distro>-data-plane`: a capture inside the link shows the pod addresses as outer addresses; the Cilium config has no encryption. |
| DP-F16 | No fragmentation and no black hole by size: every path carries a full-size packet of the pod MTU. | netif, routed-fabric, kube | MTUs derived from the underlay. | `built`: link MTU is the underlay minus 80, the pod MTU 16 under the smallest link (nix-unit `test_namesPortsAndMtu`, `test_ciliumValuesMtu`). History: fabric `proven` (42 of 42); the real limit was 1394 at pod MTU 1404; `fix-held` with link 1420 and pod 1404 on k3s and rke2 (`2026-11-30/run-l.md`, `run-v.md`). A netif MTU above the real path is a black hole (stated limit) | A do-not-fragment matrix: pod to pod, pod to member, client to Service, at the derived MTU. |
| DP-F17 | The fabric is quiet when nothing changes: no route churn, a bounded idle cost. | routed-fabric | Timers from the profile; stable list names (DP-F4). | `built`; held in a probe: 0 updates in 10 idle minutes, baseline recorded (`2026-11-30/run-d.md`) | 10 idle minutes: 0 BGP updates after convergence; FRR, BFD and WireGuard CPU recorded as a baseline. |
| DP-F18 | A flow keeps one path, and a link loss moves it within the BFD bound. | routed-fabric | Per-flow ECMP hashing; BFD. | `proven` for one path per flow and the loss window on a cut (`2026-11-30/run-d.md`); `built`: a link that comes up gets its addresses back (`routed-fabric-<i>-relink`), FRR has no start limit (nix-unit `test_drainRelinkAndStartLimit`). History: `fix-held`, sessions back 5.6 s after a flap (`run-s.md`) | A long flow over two spines: 0 reordering; one spine cut: loss window within the bound. |
| DP-F19 | The fast path is in use on every node: Cilium BPF host routing, no fallback. A packet between two pods of one node never leaves it. | kube | The Cilium profile; a startup check. | `proven` on k3s (`2026-11-30/run-e.md`) | `<distro>-single`, `<distro>-join`: the agent reports BPF host routing; a same-node flow shows 0 packets on any fabric link. |
| DP-F20 | The fabric costs little against plain WireGuard between the same two machines. | routed-fabric | No extra hop on a direct link. | `built`; measured in a probe: fabric 0.93 of plain WireGuard (`2026-11-30/run-e.md`); floor: owner; round 3: **0.99** of plain WireGuard over 5 alternating repeats (`run-e2.md`): closed, no floor (T23) | A relative run on one host: fabric against a hand-made WireGuard link, same VMs. Recorded, with a floor to be set by the owner. |
| DP-F21 | A leaf is sent the routes of its access level and no more: `member` fabric addresses, `client` plus the fabric pools' VIPs, `admin` plus pod blocks. Kube nodes get every VIP. | routed-fabric, kube | `consumptionRoutes` by level; `client` and `admin` leaves are a Service source class of their own (exact addresses from the inventory). | `built`: routes by level (nix-unit `test_routesByAccessLevel`); `node_transport.access` makes `client` and `admin` leaves an allowed Service source, a `member` leaf never (nix-unit `test_serviceSourcesFabricOrigin`). No suite boots leaves of the three levels yet | nix-unit. A probe-clients suite is open. |
| DP-F22 | A planned restart or reboot of any fabric machine moves traffic away first, when another path exists. (T17, T18.) | routed-fabric, kube | `fabric-drain` unit: BGP graceful-shutdown honoured by every peer, BFD admin down before FRR stops, `StartLimitIntervalSec=0`; on a kube node cordon and drain, uncordon only by its own marker. | `built` for the fabric (nix-unit `test_drainRelinkAndStartLimit`): `fabric-drain` stops before FRR; no start limit. The kube step (cordon and drain): slice 7. History: hitless in 28 of 28 restarts (`2026-11-30/run-s.md`) | A two-spine suite: drain one spine, 0 lost; reboot with the unit, 0 lost; a single-spine leaf: the stated limit. |
| DP-F23 | Edge ECMP (T25, `specs/edge-ecmp.md`): an entry address routed to a border reaches every node with a ready backend over edge tunnels, the client address kept; one flow stays on one backend; the border's own pods join. Entry kinds: `routed`, `floating`, `translated` (`specs/edge-ecmp.md` §3). | edge, kube | A VRF on the border, BGP over edge tunnels, L4 hash (`specs/edge-ecmp.md` §4). | `proven` on k3s and rke2 for a `floating` entry (the `edge` service, `specs/edge-ecmp.md` §10): both backends serve, the border's own pod too; the backend sees the client's address; twelve requests on one connection stay on one backend; both families. `routed` and `translated` are `built` (nix-unit) | `<distro>-edge` E01 to E03; nix-unit `edge`. |
| DP-F24 | Replies to an entry's clients leave by the entry's holder, never by a backend's own uplink; a floating entry moves with at most a few failed requests. | edge | Per-entry tables and `from <entry>` rules (`specs/edge-ecmp.md` §5). | `proven` on k3s and rke2: the provider's anti-spoofing drops nothing; without its reply rule a backend's replies leave by its uplink and are dropped (control). A move to another border loses at most a few requests and every reply then leaves by the new holder | `<distro>-edge` E10 to E13. |
| DP-F25 | An unused entry address is refused at once; with no holder or no path a backend sends nothing. | edge | Unreachable routes in the edge table; the blackhole floor at distance 250. | `proven` on k3s and rke2 for the border: an unused entry address is refused within a second. The backend's floor (blackhole at distance 250) is `built` (nix-unit) | `<distro>-edge` E20; nix-unit `test_frr`. |
| DP-F26 | An edge tunnel carries outside sources to entry addresses only. A border that sends anything else reaches no unlabelled pod, no node port and no fabric address. | kube, edge | The kube guards on the edge tunnels. | `proven` on k3s and rke2: a border with widened allowed-ips reaches no pod by its own address (also one labelled for the outside), no node port and no fabric address through the tunnel; control: a client's request for the entry goes through it | `<distro>-edge` E70 to E73. |
| DP-F27 | A border holds no state for entry traffic: a flood of new connections to an entry cannot fill its connection table. | edge | `notrack` for entry traffic, both directions; stateless forward rules for entries. | `proven` on k3s and rke2: sixty connections leave no connection entry on the border; with the rule emptied the border tracks every one (control) | `<distro>-edge` E40. |
| DP-F28 | A TCP connection to an entry works for a client behind any hop of 1280 bytes or more. (Clamp value: owner, 2026-12-02, review O1.) | edge | The border clamps the MSS of a client's SYN for an entry: 1240 (IPv4) and 1220 (IPv6) by default ("works for everyone"); an option per entry may raise it. | `proven` on k3s and rke2: nine downloads of 100 kB through a 1300 byte hop complete in both families, with the clamp counted on the border. The case without the clamp is printed, not judged | `<distro>-edge` E50, E51. |
| DP-F29 | A backend that dies stops receiving new connections within the BFD bound. | edge | BFD on every edge session; `maximum-prefix` on the border: a flooding backend is torn down alone (`2026-12-03/run-x.md` H10). | `proven` on k3s and rke2: after a hard cut of a backend new connections fail for at most three seconds, then the other backend serves all. `maximum-prefix` is `built` (nix-unit; `2026-12-03/run-x.md` H10 on the prototype) | `<distro>-edge` E60, E61; nix-unit `test_frr`. |
| DP-F30 | A machine that is no kube node serves an entry while its service is ready, TCP and UDP, the client's address kept; a container too. (Owner, O2: wanted; built in its own round after part 2.) | edge | `specs/edge-ecmp.md` §9. | `planned`, not in part 2; the mechanism holds (`run-h.md` H1, H3, H4) | The probe H cases as a suite. |
| DP-F31 | No BGP daemon aborts when a peer is lost or comes back. | routed-fabric, kube | No `timers delayopen` on any neighbour. | `built`: no `timers delayopen` (nix-unit `test_stabilityProfilesAndRecovery`); every suite fails on a bgpd abort (DP-T7). History: 9 aborts in 13 cuts with it, 0 without (`2026-12-01/run-r.md`) | A cut-and-return loop in `routed-fabric`: 0 aborts. |

## 5. Kube: packets

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-K1 | A pod refuses every sender that is no member, no pod of its cluster and no mesh peer, unless the pod or its namespace is labelled `clan.lol/outside=allow`. On every node, whichever node the packet entered by. | kube | The clusterwide policy `clan-outside-to-pods`, loaded from a file on every node (`static-cnp-path`) AND kept as an API object. With DP-S1 and DP-K2 the sender Cilium sees is the true one. | `proven` on the entry node; across nodes it rests on DP-K2 (`Local`); forged sources: the source filter is `built` on every node (DP-S1), its kube proof (a declared outside Cilium device in the hostile fixture) is open | `<distro>-hostile` K05, K06, K11 families; K65 (the file holds with the object deleted). |
| DP-K2 | A Service front never hides the sender. Every outside-facing Service (NodePort, LoadBalancer, `externalIPs`) uses `externalTrafficPolicy: Local`. | kube | A MutatingAdmissionPolicy defaults it; a ValidatingAdmissionPolicy requires it. Owner decision 2026-11-29. | `proven` on k3s: the mutating policy stores `Local`, also over an explicit `Cluster` (K60); the validating policy requires it | `<distro>-hostile` K60; nix-unit `test_serviceSources`. |
| DP-K3 | Every Service front carries source ranges inside the allowed set: members, pod CIDRs, the fabric's origins, the operator's `serviceSources` list. In every namespace, `kube-system` included. | kube | Admission policies `clan-service-sources`, bound to every namespace. No namespace exemption. | `proven` on k3s, `kube-system` included; no namespace exemption exists | `<distro>-hostile` K18, K61; every bundle Service passes (the clusters start). |
| DP-K4 | A Service or pod annotation cannot change what the guards mean. | kube | Admission allowlists the Cilium annotation keys on Services (`service.cilium.io/*`, `lbipam.cilium.io/*`, `io.cilium/*`) and refuses the pod and namespace keys that switch source verification off. | `proven` on k3s for Services (K62: the deny switch, the type, an alias, an unknown key refused; allowlisted, foreign and look-alike keys admitted). Labels on a Service are not judged (stated limit) | `<distro>-hostile` K62. |
| DP-K5 | A packet for the pod or Service CIDRs that arrives by a link that is no fabric link, pod link, loopback or declared inside link is dropped and counted. | kube | The kube guard table (D74). | `proven` | `<distro>-hostile`. Probe: 0 of 19 IPv4 and 0 of 21 IPv6 packet kinds pass. |
| DP-K6 | A node port answers only the sources of the firewall matrix. No link is trusted. | kube, netif | `lib/kube-cluster/firewall.nix` (D76). netif `firewall.trust` is deleted. | `proven`. The option `firewall.trust`, which put an accept ahead of the whole matrix, is removed (slice 2) | `<distro>-hostile`; nix-unit: no option exists that trusts a link. |
| DP-K7 | Pods cannot use a NAT64 translator, a router's non-fabric zones or any range another service marks as off limits. | kube, gateway | Every service whose table is a boundary exports "ranges pods must not reach". Kube renders them as an egress deny. The translator also judges inside its own namespace (DP-G1). | `proven` for the translator (DP-G1) and for pods on a kube gateway (`nat-gateway-kube`: a pod gets no answer from the beacon inside the /96). The egress deny `clan-pods-off-limits` reads `nat_gateway.offLimits` and `router.offLimits`: `built` for a router's zones (no suite) | `nat-gateway-hostile` N18; `nat-gateway-kube`; nix-unit `test_guardPolicies`. |
| DP-K8 | ClusterMesh peers are connected: KVStoreMesh shows every peer ready. | kube | Peers dial the internal VIP, the only exposure (D83). A peer's KVStoreMesh pod keeps its own address toward that VIP: the BPF ip-masq-agent's `nonMasqueradeCIDRs` hold the native ranges, the fabric ranges and the VIP of every peer the cluster dials; the front's source ranges admit the peers' pod CIDRs. | `proven` on k3s and rke2 (2026-12-04, PR #58): before the fix `k3s-clustermesh` showed `0/1 remote clusters ready` with `Denied by LB src range check` drops from the peer's link address toward the VIP. | `<distro>-clustermesh`, `<distro>-clustermesh-selective`: `kvstoremesh-dbg status` ready for exactly the peers, held for minutes, `cilium clustermesh status` agrees, and a control (the peer's apiserver scaled to 0 is seen not-ready); nix-unit `test_clustermeshPeerRendering`. `<distro>-clustermesh-selective` also checks pods by address (`built`, waits for the full VM run): peered pairs reach each other's pods; for the unpeered pair a capture on the far node sees no ICMP or UDP packet, with a peer's packets as the control. |
| DP-K9 | A cluster node forwards only between declared link pairs (DP-H1). | kube | The shared forward table. | `built`: a node declares pods and fabric pairs only (nix-unit `test_sharedGuards`). History: `fix-held` on k3s and rke2 (`2026-11-30/run-a.md`, `run-c.md`) | `<distro>-hostile`: outside link to outside link 0; controls: pod, fabric relay, outside to a front. |

## 6. Kube: the guards stay

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-K10 | The guards of §5 exist from the first pod on, on every node, and come back when deleted. | kube | Pod guard: a file on every node (`static-cnp-path`). Admission policies: delivered by EVERY server, reconciled on a timer, re-applied after a delete. | `proven` on k3s: the pod guard is a file on every node and holds with its object deleted (K65); the guards unit of every server creates a deleted object or binding again (K66, K67). The init-server-down case is not booted (every server carries the units: nix-unit) | `<distro>-hostile` K65, K66, K67; `<distro>-ha` (three servers apply); nix-unit `test_bootstrapBundleWiring`. |
| DP-K11 | The guards are verified by behaviour, not by presence. A node whose guards do not hold reports failure. | kube | A verify step on every server: a dry-run create of a forbidden Service must be refused. | `proven` on k3s: with the binding gone and no way to restore it, the guards unit fails and says "GUARD DOES NOT HOLD" (K69); with its bundle it restores and succeeds | `<distro>-hostile` K69. |
| DP-K12 | No option can turn a guard off by accident or as a side effect. | kube | `configOverrides` is deleted. Typed options cover the real needs (`kubelet-arg`, `disable`, `kube-apiserver-arg` are the only keys in use). `bootstrap.apply = false` without a declared day-2 owner of the guards is refused. | `built`: `configOverrides` and `distroDefaults` are gone; `kubelet.args` and `apiServer.args` take the flags of `lib/kube-cluster/flags.nix` only (nix-unit `test_noFreeFormDistroConfig`, `test_flagAllowlistsHoldNoGuardFlag`). `bootstrap.apply = false` without a declared owner: `planned` (slice 7) | nix-unit: no free-form distro config exists; each typed option is checked. |
| DP-K13 | A Service judged under an old member list, or admitted while a guard was away, is judged again. | kube | The default ranges list no member and no fabric range: the pod CIDRs only, so a join changes nothing. A member or a pod is translated at `connect()` and never judged by ranges; with the traffic policy Local no front forwards through another member. (Decided in the build: a fabric range in the defaults would admit every fabric member, also one outside the cluster, against K13.) The guards unit re-judges existing Services and reports the ones today's rules refuse. | `proven` on k3s for the report (K68: a Service admitted while the binding was away is listed by the next run, not changed). The default ranges list no member (nix-unit, K18 control). The late-member phase of `<distro>-join` is not written | `<distro>-hostile` K18, K68; nix-unit `test_serviceSourcesFabricOrigin`. |
| DP-K14 | Exactly one cluster exists per instance. A server never founds a second one. | kube | The init decider (D78). `data-dir` and `node-name` are not settable (DP-K12). | `proven` on k3s; `built` on rke2 | `<distro>-decider`. |
| DP-K15 | The distro runs only what the contract names: no helm-controller work, no servicelb, no kube-proxy, no packaged add-on. | kube | Distro flags that the distro really reads; on rke2, which cannot switch the controller off, an empty chart set and an admission refusal. | `built`: every packaged add-on disabled on both distros; rke2 refuses `helm.cattle.io` objects by admission (`clan-no-helm-charts`). The refusal is not booted in a hostile phase yet | nix-unit `test_distroRunsNoPackagedAddon`, `test_serviceSources`; `rke2-single` starts with the policy. |

### 6.1 No cloud controller (owner, 2026-11-30)

Use cases U19 and U20 (`specs/netif.md` §2). The owner's rule: Cilium
and FRR always own routes and LoadBalancer Services. A cluster needs no
provider cloud controller manager (CCM). What the owner wants from a
cloud is its CSI driver (volumes), which is day-2 and runs without a
CCM. There is no `cloudController` option.

| Id | Clause | Owner | Mechanism | Status | Proof it needs |
| --- | --- | --- | --- | --- | --- |
| DP-K16 | No node waits for a cloud controller: the kubelet never runs with `cloud-provider=external`, and no node keeps a cloud startup taint. | kube | The service owns the kubelet's cloud flags; no option sets them. | `built`: no code sets a kubelet cloud flag and the flag allowlist refuses `cloud-provider` (nix-unit) | nix-unit (`kubelet.args.cloud-provider` refused). |
| DP-K17 | A host-network pod on a cloud machine reaches the provider's link-local metadata address. Other pods do not. | netif, kube | The lease's route to the metadata address; guards admit it for the host only. | `proven` on k3s (K70: the node reaches a fake metadata server on the LAN, a pod does not; control: the pod reaches another address of that machine) | `<distro>-data-plane` K70. |
| DP-K18 | The Kubernetes node name equals the machine name, so a cloud driver can map a node to its instance. | kube | Node name rendered from the inventory. | `built`: `node-name` is the machine name, rendered (nix-unit `test_drainAndNodeName`) | nix-unit. |
| DP-K19 | Mixed clusters work: machines of several providers and bare metal in one cluster. A label tells a per-cloud driver where to run. | kube | `nodeLabels`, `region`, `zone` per machine; no cloud controller sets or removes them. | `proven` on rke2 (two classes, one IPv6-only node, `2026-11-30/run-f.md`); floating first move: not reproduced on 4 fresh VIPs (`run-p.md`) | `<distro>-join` with two machine classes: labels present, both Ready. |
| DP-K20 | A typed scrape allowance (source machine, host ports) opens exactly those ports of every node's host for that member, and nothing else; no member reaches a pod. (T10.) | kube | Node firewall row. No pod is opened (`specs/host-services.md` §3, owner 2026-12-05: pods push): the pod guard drops a member that is no node (`world`) and has no exception for a scraper. | `proven` on k3s and rke2 (`specs/host-services.md` §12) for the node rows: the scraper reads the declared host port of every node, both families, no other node port; a member without the allowance reaches none. `built` for pods: no scraper reaches a pod port (a labelled pod or not) or pings one, while a pod labelled `clan.lol/outside=allow` answers it (the control); runs with the next full VM run | `<distro>-host-services` H01 to H05; `monitoring` M01, M13; nix-unit `test_hostServiceGuards`. |
| DP-K21 | Every LoadBalancer address comes from an LB-IPAM pool with one owner per address and port (T14). A public pool only serves Services that name it (`clan.lol/pool`) and set `externalTrafficPolicy: Local`; a requested address lies in its pool (T16). No pool holds a node's own address. | kube | No Node IPAM. Pool `serviceSelector` by `clan.lol/pool`; the pool rules in the Service admission policy; a Service in a public pool may take any source range. An eval assertion refuses a pool block that holds a node address; one owner per entry address and port is an eval assertion too. | `proven` on k3s: no Node IPAM (a Service without a pool gets no address, `<distro>-data-plane`); a requested address outside the pool or without a pool is refused (K64); eval refuses a pool block that holds a node address. A public pool's any-range allowance is `built` (nix-unit) | `<distro>-hostile` K64; `<distro>-data-plane` `DATA_PLANE_NO_NODE_IPAM_OK`; nix-unit `test_poolHoldsNodeAddress`, `test_serviceSources`. |
| DP-K22 | A floating address moves only to a healthy candidate, never has two holders, and stays put when the provider or the cluster cannot answer. Healthy on a border: the node is Ready and the entry has at least one ECMP path. (T24.) | floating-ip | `specs/floating-ip.md` §9: a lock in the cluster (a ConfigMap with a Lease's fields; the service needs a cluster, P4), health, hysteresis, a pluggable provider. The entry's anchor follows the provider. | `proven` on k3s with the mock provider: the first healthy candidate takes the lock, moves the address and holds the entry; a second takes nothing; a rollout moves nothing; with the cluster down 45 s nothing moves and the address is served; with the holder unhealthy and the provider down nothing moves, and with the provider back it moves once to the healthy candidate; the old holder takes nothing back; after the holder's crash the other serves it. The provider contract: 26 cases against the mock. The real APIs are a field check | `floating-ip` F01 to F40; `checks.floating-ip-contract`; nix-unit `floating-ip`. |
| DP-K23 | A guest of a router zone with `fabric = true` reaches the private LoadBalancers that name the zone, and nothing else. (T20.) | router, kube | On a router that is a kube node, each `fabric = true` zone link is a Cilium device; the Service names the zone in its source ranges; its backends carry `clan.lol/outside=allow` (a guest is `world`). | `proven` on k3s | `router-kube` (`ROUTER_KUBE_GUEST_LB_OK`): the guest reaches the VIP that names its zone; unlabelled backends, another Service, a zone without `fabric` refused; the router's refusals hold. |
| DP-K24 | A pod reaches a host service only when the service's owner exported it for that cluster AND the pod's namespace carries the service's label. The service sees the pod's own address. | kube, the exporting service | The `host_service` export (`specs/host-services.md` §4, §8): one firewall row on the host for the cluster's pod CIDRs and the port; in the cluster an egress deny for every namespace without `clan.lol/to-<name>=allow`, as a file on every node and as an API object. Two admission policies keep Services off exported host ports (§7.1). | `proven` on k3s and rke2: a pod of a labelled namespace reaches a host service on a member and on a node, both families; a pod of another namespace does not, nor with a pod label alone; a port nobody exported stays closed; a LoadBalancer port or a `hostPort` on a host service's port is refused, in `kube-system` too. The monitoring server takes pushes through an outage and nothing else reaches it | `<distro>-host-services` H10, H12 to H14, H20, H21; `monitoring` M02, M03, M10 to M14. |
| DP-K25 | A pod keeps its own address toward a fabric member and toward a mesh peer; toward the outside it is masqueraded as before. | kube | The BPF ip-masq-agent: `nonMasqueradeCIDRs` are the native ranges, the fabric loopback pools (both families) and the peers' mesh VIPs (DP-K8). Members that pods push to get the pod routes (DP-K20's routes). One mechanism with DP-K8. | `proven` on k3s and rke2: a fabric member sees the pod's own address, IPv4 and IPv6 (H11); pod egress to an IPv4 site still leaves with the node's address (`<distro>-clat`) | `<distro>-host-services` H11; nix-unit `test_ipMasqAgent`; `<distro>-clat`. |
| DP-K26 | Withdrawn (`specs/host-services.md` §6): a node's host cannot be narrowed toward its pods, kubelet probes come from `host`. Stated as a limit there. | kube | none | `withdrawn` | none |

Not provable in VMs (metadata services and cloud volumes exist only on
the real cloud). Needs a docs check per driver and a field test on one
machine per provider:

- The Hetzner, AWS, GCP and Azure CSI drivers run without their CCM.
- The Hetzner driver's label that keeps it off Robot machines.
- Azure: the node name must equal the VM name (DP-K18).
- AWS: the metadata hop limit lets the driver's pods reach it.

Stated cost of no CCM: the Node object of a deleted VM stays until an
operator removes it; no instance-type labels.

## 7. Routers and translators

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-G1 | Only declared clients create translator state. Not a pod, not a hostNetwork pod, not the gateway host. | nat-gateway | An allowlist inside the translator namespace, ahead of Jool. The health check sends from a source of its own. | `proven` | `nat-gateway-hostile` N18 (the gateway host's own packets end at the allowlist inside the namespace; control: a declared client translates), N19; the negative proof of `nat-gateway` (both layers); `nat-gateway-kube`. |
| DP-G2 | A client cannot take a healthy gateway out of service. A full pool of one protocol does not withdraw the beacon. | nat-gateway | The health check uses one fixed ICMP id per target and a pool range of its own. Limits per client prefix. | `proven` | `nat-gateway-hostile` N20 (the clients' ICMP ids used up for longer than the withdrawal window: the check answers 3 of 3, the beacon stays; control: a client's new echo id gets no answer), N16. |
| DP-G3 | The translator namespace is never up without its guard. | nat-gateway, CLAT | "Born guarded": a unit makes the namespace and loads the guard; IfState adopts it. | `built` (a oneshot before IfState makes both namespaces with their guard; nix-unit `test_bornGuarded`). The journal-order assertion in a suite is not written | nix-unit `test_bornGuarded`; every translator suite boots through it. |
| DP-G4 | A CLAT client keeps IPv4 when a gateway withdraws, from whichever of its addresses it asks. | nat-gateway | The beacon answers the clients' prefix, not one address. An undeclared source is reported loudly. | `built`: the beacon answers the /64 of a declared source (`nat-gateway` asserts the answer inside and the refusal outside); the follower reports an undeclared source and ends failed (nix-unit `test_beaconAnswersThePrefix`). Not written: the failover of a client on a second address | `nat-gateway` (the beacon's /64); nix-unit. |
| DP-G5 | One CLAT, two modes: own gateways, a provider's NAT64 prefix. Every IPv6-only proof runs the service's code. (The mapped mode is dropped, owner 2026-12-05.) | nat-gateway | `provider` mode in the service CLAT. The fixture CLAT and fixture translator are deleted. | `proven` for own gateways and for a provider's prefix (`provider.pool6`; `netif-v6only` runs the service CLAT against the service translator, no fixture). No suite keeps a fixture CLAT | `netif-v6only`, `<distro>-clat`; nix-unit `test_providerMode`. |
| DP-G6 | A router forwards only what its zones declare: zone to zone and WAN to zone are refused, both families, every packet kind. | router | The router's forward chain. | `proven` (probe: 0 of 41 hostile shapes; 35 of 41 pass on the legal path) | `hostile-router`. |
| DP-G7 | A router cannot lock out its own deploy path. | router, netif | The router opens the real `services.openssh.ports` on the deploy link and asserts it. | `proven` | nix-unit `router.test_deployPath` (9 cases, `deployZone` for Q5); `router` (`ROUTER_DEPLOY_PATH_OK`): the deploy address answers on sshd's real port. |
| DP-G8 | A forged router advertisement on the WAN cannot move a zone's addresses to the WAN. | router, netif | `accept_ra_pinfo = 0` on a DHCPv6 WAN; zone prefixes in a table ahead of `main`. | `proven` (a DHCPv6 WAN takes no prefix from an advertisement; static zone prefixes in table 250 ahead of `main`) | `hostile-router` R25; nix-unit `test_zoneSourceAndWanAdvertisements`. |
| DP-G9 | A zone host's rogue advertisement or DHCP changes nothing on the router. | router | The router accepts no RA on zones. | `proven` (probe) | `hostile-router`. |

## 8. Host networking (netif, modes)

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-N1 | A network change that breaks the deploy link is rolled back. Always, also on first boot, also when other links work. | netif | The guard proves the deploy link, and every link declared required, on its own. | `proven` | `netif-guard`: rows 1, 2, 1a, 3, 4, 5, 5o, 7 and the interrupted rows as real switches (H22, `NETIF_GUARD_*_OK`); rows 4u and 6 in `checks.netif-guard-logic`. |
| DP-N2 | A change does not break a path that worked before. A path that was already down does not block a deploy. | netif | Every other target is judged before and after. Roaming links are exempt. | `proven` | `netif-guard` D02 (a target that was down before does not block; one that worked must still work: the row 4 phase); `checks.netif-guard-logic`. |
| DP-N3 | A deploy that does not change the network never fails because of the network. | netif | An unchanged bundle is not re-judged (`unchanged-unproven`, exit 0). A retry timer re-proves after `undecided`. | `proven` | `netif-guard` D03 (a firewall-only deploy during an outage exits 0, `unchanged-unproven`), D04 and D05 (the retry round applies nothing in the fault and proves afterwards). |
| DP-N4 | The status tells the truth. A rollback that worked is reported as a rollback; a bad bundle is marked bad and not applied again. | netif | Verify after an unclean rollback; status `rolled-back-unclean`; `passed` separate from `good`. | `proven` for the status words (a new target that never answers is `rolled-back`, not `undecided`; `rolled-back-unclean` in `checks.netif-guard-logic`). Not built: a `passed` record separate from `good` (NETIF-9 stays open) | `netif-guard` (row 4 phases), `netif-transaction`; `checks.netif-guard-logic`. |
| DP-N5 | An interrupted change (stop, timeout, power loss) ends on the last good network. | netif | A pending marker written ahead; rollback on SIGTERM; recovery at the next start. | `proven` | `netif-guard` D07 (a stop mid-change: `interrupted-rolled-back`, the old network back), D08 (a kill: the marker stays, the retry round puts the last good network back). |
| DP-N6 | A rollback restores everything the change touched: links, routes, DNS. | netif | DNS is in the bundle. | `proven` | `netif-guard` D06: after a rollback resolved holds the last good network's server; control: the failed generation names another. |
| DP-N7 | A DHCP or RA server gives a machine an address and a gateway on its link, and nothing else: no route for other ranges, no DNS unless allowed, no smaller MTU, no wider subnet. In every mode. | netif, modes | IfState mode: the dhcpcd policy; lease addresses get host routes, not the lease's subnet. NetworkManager modes: the same policy as connection settings. | IfState modes `proven` (the lease mask too: host routes only, no opt-in). NetworkManager modes `built`: the connection settings, the dispatcher hook and explicit MTUs are rendered and unit-tested; their packet proof is the probes (`2026-11-30/run-i.md`, `run-n.md`), no suite boots a NetworkManager victim. Limit there: the lease's subnet stays a connected route | `netif-hostile` H09 to H13, H18, H24 (IfState mode); nix-unit `modes.netifRendering.test_networkManagerLinkPolicy`. |
| DP-N11 | Every link a NetworkManager mode declares carries the netif per-link baseline (`arp4`, the RA keys), as IfState links do. | netif, modes | Per-link `boot.kernel.sysctl` keys for the declared links: systemd-sysctl at boot, udev when a link appears; NetworkManager does not touch them. | `built` (`boot.kernel.sysctl` per declared link); packet proof in the probe only (`2026-11-30/run-y.md`) | nix-unit `test_networkManagerLinkPolicy`. No suite boots it yet. |
| DP-N8 | The DHCP lease path works on the service alone. | netif | The dhcpcd hook installs the table default. | `proven` | `netif-transaction` (`NETIF_TRANSACTION_BOOT_OK`): a DHCP link with its own table, no fixture route; the hook's default is in the table and the guard judges the lease path. |
| DP-N9 | One network manager per boot. A switch between managers needs a reboot. | modes | The pre-switch check compares managers, not mode names. | `built` (the pre-switch check compares the manager too) | nix-unit `test_networkManagerLinkPolicy` (the manager file and check); `netif-modes` proves the name half. |
| DP-N10 | The deploy link cannot be exempt from the guard, and no link can be trusted by the firewall. | netif | Guard roles replace `required`. `firewall.trust` is deleted. | `proven` for the firewall (nix-unit `test_noLinkIsTrusted`, `netif-hostile` scan). Guard roles `built`: the deploy link cannot be exempt (eval error), nix-unit `test_guardRoles` | nix-unit; `netif-hostile`. |

## 9. Hosts that forward, and the builder

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-H1 | A machine that forwards does so only between declared link pairs. Default deny, both families. | shared library | One forward table from `forwardLinks`, on every kube node, spine, transit end, router and gateway. | `built` on kube nodes, spines, routers, gateways and CLAT hosts (`specs/guards.md` §3); the mechanism is `proven` alone (`guards` G01 to G04). History: `fix-held` on a kube spine, a router and a gateway (`2026-11-30/run-c.md`) | `guards`; each area's hostile suite. |
| DP-H2 | Relayed and forwarded traffic is counted where it is dropped. Every drop rule has a counter and an attack that moves it. | all | Counters with stable comments. | `built` (eight gateway counters have no attack) | The hostile suites. |
| DP-H3 | A machine whose guard is gone closes within seconds and recovers by itself. Never by stopping sshd. | shared library | A verifier loop: when a guard table or the source filter is missing it loads a lockdown table and restores the guard. No unit is bound to `nftables.service`. | `built` for every service with a guard table; the mechanism is `proven` alone (`guards` G20 to G24: a stop, a flush and a deleted table close within a second, SSH answers, sshd is never restarted). History: `fix-held` on k3s and rke2 (`2026-11-30/run-j.md`) | `guards`; `<distro>-hostile`, `hostile-fabric`: stop and flush. |
| DP-B1 | A builder client cannot change what another client receives. | remote-builder | Trust domains are separate machines or separate stores. Inside a domain the mode is named: `trusted` or `untrusted` (ssh-ng only). The service admits the instance users to the daemon (`allowed-users`; a server must set its own list). The machine may not trust an untrusted instance's user another way (`trusted-users` with `*`, the user or its group) or relax the sandbox (eval assertions). The CI key is off by default; when on, it is one more key of the instance, with its trust. | `proven`: on an untrusted instance (the default) a forged output path is refused and the other client receives the honest build; a trusted instance takes it (control); the server signs what it builds. A trusted instance shares its server with no other; an untrusted one is trusted by no other setting and builds in the sandbox (eval assertions) | `remote-builder` B10, B11; nix-unit `test_trust`, `test_trustLeaks`, `test_allowedUsers`. |
| DP-B2 | The builder service does not touch the machine's own sshd or host keys. Two instances work side by side. | remote-builder | An own sshd per instance: own port, own key, `HostKeyAlias`. | `proven`: two instances and the machine sshd run side by side with three host keys; an instance key opens nothing on the machine sshd or on another instance; no command, no forwarding | `remote-builder` B01 to B06; nix-unit `test_ownSshdPerInstance`, `test_sshAlias`. |
| DP-B3 | A client build cannot starve the builder machine. | remote-builder | A slice with CPU weight and a memory limit. Emulated systems are not advertised with `kvm`. | `proven` for the memory limit: a build that eats memory is killed alone, the daemon and every sshd stay up, the next build works; an emulated system is offered without `kvm`. The CPU weight is `built` (a setting; measured on the prototype, `2026-11-29/probe2-builder-tooling.md` RB-4) | `remote-builder` B20 to B22; nix-unit `test_slice`, `test_sliceAcrossInstances`, `test_buildMachines`. |
| DP-B4 | An instance key speaks the Nix store protocol and nothing else: no password or keyboard login, no shell, no forwarding, no legacy algorithm. A compromise of the instance sshd stays inside its sandbox. | remote-builder | Every key line is `restrict,command="nix-daemon --stdio"` beside `ForceCommand`; extra keys are ed25519 without options (type check); post-quantum or x25519 key exchange, AEAD ciphers, ed25519 host and user keys; `LoginGraceTime 20`, `MaxAuthTries 3`, client-alive cut-off; a systemd sandbox (`ProtectSystem=strict`, `NoNewPrivileges`, a ten-capability bounding set, `@system-service` syscalls). Clients pin the host key with `StrictHostKeyChecking yes`. | `proven`: the instance sshd offers publickey only; a legacy key exchange, a non-AEAD cipher and a non-ed25519 host key are refused, the same client with modern algorithms gets through (controls); every key line is restricted and the unit runs sandboxed | `remote-builder` B07 to B09; nix-unit `test_sshdHardening`, `test_authorizedKeysRestricted`, `test_authorizedKeysChecked`, `test_sshdSandbox`. |

## 10. Mistakes caught at evaluation

| Id | Promise | Owner | Today | Proof |
| --- | --- | --- | --- | --- |
| DP-E1 | A fleet whose machines disagree (names, ids, CIDRs, schema versions, mesh groups) does not evaluate. For every consumer, not only this repo's test clan. | kube, all exporters | `built`: `lib.fleetChecksModule` is a flake output a fleet imports into its clan. It refuses duplicate cluster names and ids, overlapping CIDRs on one fabric (the mesh group, D84), duplicate Cilium ASNs, a node in two clusters, mixed schema versions, an entry address with two owners | nix-unit `test_fleetCheck*`. |
| DP-E2 | Every export and fact has one schema version, and every reader checks it. | all | `built`: version 1 everywhere; the fleet check `fleet-schema-versions` reads every export kind of this flake. A reader on its own does not check | nix-unit `test_fleetCheckSchemaAndEntries`. |
| DP-E3 | The deploy target is an underlay address that no fabric, origin, VIP or zone change can capture. | netif, routed-fabric, router | `built` in part (DP-F9, DP-G7) | nix-unit. |

## 11. Stated limits

A limit is a promise we do NOT make. Each is deliberate.

| Id | Limit | Why |
| --- | --- | --- |
| L1 | A spine can forge a member source inside the fabric. | A relay sees every packet. TLS, tokens and mTLS hold against it. |
| L2 | Whoever holds a cluster-admin kubeconfig can remove the API-side guards for a moment. The node-side guards (DP-K10 file, DP-S1, DP-K5) stay. | An admission policy cannot protect itself. |
| L3 | With `externalTrafficPolicy: Local`, a node without a backend has no front of its own. An entry (edge ECMP) reaches only nodes with a ready backend. | Owner decision: the sender is never hidden (DP-K2). Ingress controllers run on every node that should answer. |
| L4 | One IPv4 "fragmentation needed" that quotes no flow reaches a closed pod. | One sample in the probe; harmless; to be re-measured. |
| L5 | In untrusted builder mode a client cannot offload a build that needs something it built itself. | Signing by the client is trust (probe). |
| L6 | Instances of `remote-builder` on one machine share one store: the trust domain is the machine. | A store per instance was not probed. |
| L7 | Layer-2 attacks between hosts of one zone (rogue RA to a neighbour) are not stopped by the router. | A switch feature, not a router feature. |
| L8 | Member-facing cluster DNS, ingress, certificates and every other in-cluster product are day-2. | D39 to D45. |
| L9 | A change in an entry's backend set cuts some flows on backends that did not change. | FRR 10.7 has no resilient next-hop groups for BGP, and zebra reverts a helper's changes (`2026-12-01/run-h.md` H8). |
| L10 | A UDP answer larger than the smallest hop to its client is lost for an IPv4 pod behind an entry. | Cilium does not hand an ICMP error for a LoadBalancer address to the backend (issue 34380); no clamp exists for UDP. |
| L11 | A Hetzner Robot failover entry is down for about two minutes when its border dies. | The provider's switch takes 90 to 110 s. |

## 12. Test honesty

The contract is only as good as its proofs.

| Id | Promise | Owner | Today | Proof |
| --- | --- | --- | --- | --- |
| DP-T1 | `checks.contract` fails when a clause has no proof and no limit, when a suite verdict names no clause, or when a hostile verdict group has no control. | this repo | `proven`: the check reads 202 verdict ids of 13 suite files against `tests/contract.nix`; 49 controls are still owed (listed there) | `checks.contract`; its self-test fails nine wrong trees. |
| DP-T2 | One implementation of verdicts and controls. A suite that ran zero verdicts, or a control that failed or never ran, fails. | `tests/suite-lib.nix` | `proven`: one kernel in `tests/suite-lib.nix` at the top of every suite; the seven private copies are gone | `suite-kernel`. |
| DP-T3 | A partial run is recorded as partial, never as a pass. | this repo, pkgs runner | `proven`: the runner records `PARTIAL` (org-pkgs); the phase filter skips a body with a `try:` or a `finally:` | org-pkgs `checks.vm-test-runner`; `suite-kernel` under `VM_PHASES`. |
| DP-T4 | A service without tests, or with a mistyped test name, fails coverage. | this repo | `proven`: the test leaves are counted; a mistyped leaf is named | `checks.coverage`; nix-unit `coverage` (`test_problems`). |
| DP-T5 | Every suite evaluates before a change merges, and one minimal config per service is built by `checks`. | this repo, pkgs CI | `built`: one whole configuration per service evaluates clean inside `checks.nix-unit` (`test_configClean`); suite evaluation is a local gate (owner, P5) | nix-unit `test_configClean` per service; `vm-test --check` on every suite, stated in the PR. |
| DP-T6 | Versions written in the upstream-facts page equal the pins. Jool builds for every kernel a service can select. | this repo | `proven`: the versions table of the facts page equals the pins; Jool is a build input for both kernels | `checks.version-gate`, `checks.jool-available`. |
| DP-T7 | A suite fails when a daemon aborted during its run (FRR, the Cilium agent, the distro). | `tests/suite-lib.nix` | `proven`: the suite end of every suite reads the journal and the Cilium container logs | `suite-kernel`: a unit killed with SIGABRT, an FRR assertion line, an `Unknown flag` line and a Cilium panic line each fail the suite end. |

## 13. Open decisions

Decided by the owner (2026-11-29):

| Topic | Decision |
| --- | --- |
| Scope of part 2 | Everything, in one PR, with as few full VM runs as possible. |
| Outside-facing Services | `externalTrafficPolicy: Local` (DP-K2, L3). |
| Sender truth | Probe all three options. Result: none of the three is the best; the own tcx filter is (DP-S1). |
| remote-builder | In scope. `home` gets its own PR afterwards. |
| Specs | Living. Restructured now (this branch). |
| Cloud controller (2026-11-30) | None. No `cloudController` option. Cilium owns routes and LoadBalancer Services always. Cloud CSI drivers are day-2 and run without a CCM. Mixed clusters are required (§6.1, U19, U20). |
| Use cases (2026-11-30) | Six, in `specs/use-cases.md`. A clause serves one of them or goes. |
| "Performant" | Means efficient: shortest path, no loops, no double work (§4.1). |
| Public ingress | Edge ECMP (T25, `specs/edge-ecmp.md`): an entry address spreads over every node with a ready backend, client address kept; `externalTrafficPolicy: Local`. Its own `edge` service (P1). Floating addresses are moved by `floating-ip`. |
| Fabric | One per clan. `client` and `admin` access both stay. |
| Modes | Reboot only. |
| Deleted | The fabric border's upstream BGP peers and owned prefixes (DP-F6 to DP-F8 and DP-S3 are `withdrawn`; its tunnel stays as the edge tunnel), the owned address block, `external-class`, ClusterMesh through a cloud load balancer, the history folder. Dual WAN is later, not deleted. |

Decided after round 5 (owner, 2026-12-02 and 2026-12-03). The reviews
are `specs/review-2026-12-01.md` (O1 to O5) and `specs/part2-plan.md`
§4 (P1 to P10). No row of this file waits for a decision.

| Topic | Decision |
| --- | --- |
| The MSS clamp (O1) | 1240 (IPv4) and 1220 (IPv6) at the border; an option per entry may raise it (DP-F28). |
| Host and container backends (O2) | Wanted, in their own round after part 2 (DP-F30). |
| The bgpd abort (O3) | No `timers delayopen` (DP-F31). The upstream report is the owner's. |
| Build order (O4, P2) | One PR; slices are commits with static gates; one full VM run at the end. |
| Host services (O5) | Pods reach exported host services; hosts scrape node ports, never pods (DP-K20, DP-K24, DP-K25). |
| Edge ECMP (P1) | Its own `edge` service, roles `border` and `backend`. Kube nodes are the first backends. |
| `floating-ip` (P4) | Needs a cluster: the lock is a Kubernetes Lease (DP-K22). |
| remote-builder (P6) | Untrusted by default, the CI key off, an own sshd. No old behaviour is kept. |
| The helm controller (P7) | Used in no cluster (DP-K15). |

Accepted by the owner on 2026-11-30 (as are T1 to T13, `specs/use-cases.md` §5):

| # | Question | Decision |
| --- | --- | --- |
| Q1 | netif guard rule | Hybrid: deploy and required links proven alone; other paths before and after; an unchanged bundle always passes (DP-N1 to DP-N3). Price: a real change during a deploy-side outage is refused. |
| Q2 | `configOverrides`, `firewall.trust` | Delete both. Typed options. No hatch. |
| Q3 | Builder trust per client class | `untrusted` for CI and for machines that do not build inputs themselves; `trusted` only inside one trust domain, named in the inventory. |
| Q4 | k3s Traefik under `distroDefaults.enable = true` | Drop `distroDefaults`. The stock Service breaks DP-K2 and DP-K3, and no suite proves the option. |
| Q5 | A deploy address the eval cannot map to a router link (DHCP address, DNS name) | Require a declared `deployZone`. |
| Q6 | Control domain (D30, D38, D43) | Written as built in the old spec; no code exists. Mark `planned`, out of part 2. (`cloudController` is dropped: §6.1.) |
| Q7 | rke2 `-decider` | Run it in part 2; it is `built` only. |
