# routed-fabric: the current contract

The contract of the `routed-fabric` service, the `node_transport` seam
and the network facts. Decision ids point to `specs/decisions.md`.
History is git (git commit `07b4427` holds the old files). Status words: `planned`, `built`, `proven`
(`specs/decisions.md` §1).

Code comments cite old `SPEC.md` sections. The map:

| Old SPEC.md | Now |
| --- | --- |
| §6.3 routed WireGuard transport | §2 to §5 |
| §6.7 FRR parts | §6 |
| §6.13 routed-fabric service | §1, §7, §8 |
| §6.15 network facts | §10 |
| §6.2 exports (`node_transport`) | §9 |
| §6.12 fabric assertions | §11 |
| §6.3 netif paragraph | `specs/netif.md` |

## 1. Model

- `routed-fabric` is the flat layer-3 fabric and the only transport
  (D11, D72). One instance is one trust domain.
- Source: `services/routed-fabric/default.nix`; FRR text in
  `lib/kube-cluster/frr.nix`.
- A machine joins at most one instance, in exactly one role.
- Two roles, no default (D56, D59):

| Role | Does |
| --- | --- |
| `leaf` | Stable loopback addresses, one WireGuard link per spine it attaches, FRR, BFD. Never relays |
| `spine` | The same, and relays between fabric links with next-hop-self |

- The graph is derived. Every spine pair is adjacent. A leaf attaches
  every spine, or the subset in `settings.spines`. There are no
  leaf-to-leaf links and no mutual lists.
- A path between two members is the graph's shortest path with spines
  as the only relays: leaf, spine, leaf; or leaf, spine, spine, leaf
  (DP-F13; `routed-fabric` F40, a TTL matrix of every pair).
- One spine is the minimum. Two are the HA profile. HA is ECMP over
  both spines with eBGP and BFD. No VRRP, no shared gateway VIP.
- `access` is a setting, independent of the role (§7). There is no
  border: outside traffic for a cluster enters by the `edge` service
  (`specs/edge-ecmp.md`), never by the fabric (D82).
- Fabric spine and leaf are packet-transit words. Control-domain hub
  and spoke (D43) are a different thing.
- Static links, addresses, routes and rules render through IfState.
  FRR and Zebra own dynamic routes.

## 2. Options

Status: `built`. Both roles share one interface. "Uniform" means equal
on every member (eval).

| Option | Default | Meaning |
| --- | --- | --- |
| `modes` | all | Mode scope (`specs/netif.md` N24) |
| `ipv4`, `ipv6` | `null` (the allocated var) | Pin a loopback; it must lie in its pool |
| `loopback4Pool` | `198.18.0.0/17` | Uniform |
| `loopback6Pool` | `null` (`<ula>:0::/64`) | Uniform; for pinned IPv6 loopbacks |
| `site` | `null` | Two members with the same site get `site` timers |
| `endpoint` | `null` | A literal address. `null` is outbound-only (NAT) |
| `endpointSources` | `[]` | `{ service; instance; }` exports to read the endpoint and MTU from (netif) |
| `spines` | `[]` (every spine) | Leaf only |
| `access` | `member` | `member`, `client`, `admin` (§7) |
| `underlayMtu` | `null` (1500) | 1360 to 9000; the underlay MTU when no netif export gives one (§4) |
| `drained` | `false` | Keep the member drained in `frr.conf` (§6, DP-F22) |
| `adjacencies.<remote>.endpoint` | `null` | Override the remote's endpoint (an IP literal) |

Fixed values, no option (D84): the IPv4 transfer pool
`198.19.0.0/16`; the adjacency port range 10000–29999 (below the
NodePorts); the underlay MTU 1500 when neither a netif export nor
`underlayMtu` gives one; at most 1024 LoadBalancer addresses per
cluster and family in the prefix limit (§6); the ECMP width (FRR's default, §6); the per-flow
ECMP hash (§6). Every
adjacency port is allocated, never pinned; its MTU is the smaller of
the two ends'; its timers come from `site`. The allocated ports are
always open on the firewall.

Removed options: `maximumPaths` (FRR's default now, §6),
`adjacencies.<remote>.extraPrefixes` (DP-F9: no option
widens a link contract), `firewall.trust`, `extraAllowedIPs`, `externalTransit`,
`sourceReturn`, `sourceReturnTable`, `sourceReturnPriority`,
`border.forwarding` (D75, D77), and the whole `border` setting with
`ownedPrefixes`, `upstreamPeers`, `ndpInterfaces` and `transit` (D82:
the `edge` service brings outside traffic; the routed-fabric-transit
suite went with it).

## 3. Addresses and allocations

Status: `proven` by `routed-fabric` (`ROUTED_FABRIC_ALLOCATED_OK`).
Decision D64.

- Every member has a stable `/32` and `/128` on a fabric loopback.
- Loopbacks, ASNs, ports and transfer prefixes are public clan vars.
  They are generated once and never derived from a name.

| Generator | Scope | Writes |
| --- | --- | --- |
| `routed-fabric-<i>-ula` | shared | a random ULA `/48` |
| `routed-fabric-<i>-loopback4-pool`, `-transfer4-pool` | shared | the recorded pools |
| `routed-fabric-<i>-node4`, `-node6` | per machine | the loopbacks |
| `routed-fabric-<i>-asn` | per machine | a private 32-bit ASN |
| `routed-fabric-<i>-adj-<hash>-port` | shared by the pair | the UDP port |
| `routed-fabric-<i>-adj-<hash>-transfer4`, `-transfer6` | shared by the pair | a `/31` and a `/127` |
| `<adjacency base>-key` | per end | a WireGuard key pair (D77) |
| `<adjacency base>-psk` | shared by the pair | a preshared key (D77) |

- Transfer IPv6 comes from `<ula>:1::/64`; loopback IPv6 from
  `<ula>:0::/64`.
- The adjacency key is `<instance>:<sorted a>:<sorted b>`. Interface
  names, FRR symbols and link-local addresses are hashes of it. Names
  are at most 15 characters.
- A missing value is an eval error that names the exact
  `clan vars generate` command.
- A collision is an eval error that names the generator to re-run.
- Supported size: about 30 adjacencies on one machine (R10). More
  works, with a rising chance of a port or transfer collision at
  generation time.
- Private keys deploy to their owner only, mode `0400`, read by
  IfState with `!include`. Nothing secret is in the store or an export.

## 4. Links

Status: `proven` by `routed-fabric`.

- One point-to-point WireGuard link per adjacency: one peer, one UDP
  session. Never one link per remote machine (D47).
- An adjacency needs one reachable endpoint. Every link keeps a
  WireGuard keepalive of 25 s. A member without an endpoint dials out,
  and the keepalive holds its NAT mapping open. Two such members never
  peer directly; they talk through spines. `built`; no suite boots a NAT
  site.
- An endpoint is an IP literal. A hostname is an eval error (R4). Two
  literal endpoints of one adjacency share an address family.
- Endpoints and MTU come from `endpointSources` (netif's `peer` and
  `netif` exports) unless set by hand. netif's `pathMtu` wins over its
  `mtu` (nix-unit `test_netifPathMtuPreferred`). A member with no netif
  export (a literal endpoint, or `clan-core/internet`) states its
  underlay MTU in `underlayMtu`; else 1500 is assumed. A netif export
  wins over `underlayMtu`; both set and different is an eval error
  (R28, A10: the ignored value would be silent; set netif's `pathMtu`
  instead; nix-unit `test_underlayMtuSetting`).
- Link MTU: underlay MTU minus 80, floor 1280 (DP-F16, T22). One
  budget of 80 for both underlay families (owner, 2026-12-08, R28): the
  WireGuard overhead over IPv6 (40 + 8 + 32). An IPv4 underlay needs 60
  and pays 20 bytes a packet, about 1.4 % of TCP throughput; one value
  keeps both ends of every link and every pod MTU equal whatever family
  an endpoint has, and a member that moves to the other family changes
  no MTU. A cluster's
  pod MTU is 16 bytes under its smallest link: Cilium's BPF host routing
  drops a pod's packet within 10 bytes of the link MTU, with no ICMP
  error back. The netif MTU must be the real path MTU; a larger value is
  a black hole (stated limit).
- A link that goes down and up loses its IPv6 addresses, the link-local
  too. `routed-fabric-<instance>-relink.service` puts that one link's
  three addresses back when it comes up (DP-F18). No other link and no
  session is touched.
- Link hardening (D75): the netif sysctl baseline and `accept_ra = 0`
  per link; `arp_ignore = 1` and `arp_announce = 2` globally. Fabric
  links take no redirect, no source route, no router advertisement.
- The deploy target (`clan.core.networking.targetHost`) never names a
  fabric or tunnel address (eval).
- All WireGuard listen ports on one host are unique and reserved in
  `net.ipv4.ip_local_reserved_ports`.

## 5. Link contracts, the guard and transit

### 5.1 Link contract

Status: `proven` by `hostile-fabric`; nix-unit `test_contractMirror`.
Decision D73.

- A link carries a packet only if BGP may carry its route.
- Per adjacency: `sources` = what this end imports, plus the peer's
  transfer addresses. `destinations` = what this end exports, plus its
  own transfer addresses.
- One contract feeds three things: the WireGuard `AllowedIPs`
  (`sources`), the FRR prefix-lists, and the guard table. They cannot
  drift apart.
- The two ends mirror each other.
- No fabric link has a `0.0.0.0/0` or `::/0` ACL (D77).

### 5.2 The guard table

Status: `proven` by `hostile-fabric`.

- Table `inet routed-fabric-<instance>` on every member with an
  adjacency. Stateless. It only drops.
- `F` is the fabric's own space: the loopback pools, the transfer pool,
  the ULA `/48`.

| Rule | Effect |
| --- | --- |
| On a fabric link | Source not in `sources`, or destination not in `destinations`: dropped and counted |
| On any other link | A fabric source, or a destination in `F`: dropped, unless the link is local (`lo`, the fabric dummy; on a member with a Cilium neighbor also `cilium*`, `lxc*`) or in `fabricInside` |
| Forwarding | Only a spine relays between fabric links. Pod links and inside links pass. The shared forward table says the same (`specs/guards.md`) |
| Relay state | A spine tracks no connection it relays between fabric links (`notrack`, DP-F10; `routed-fabric` F43). A leaf has no such rule |
| Leaving | A packet to any prefix of the consumed contract (the pools, pod CIDRs, LoadBalancer blocks, Service CIDRs, fabric origins) never leaves by a link outside the fabric, an inside link excepted (DP-F3) |
| Local users | On every member, BGP (TCP 179) and BFD (UDP 3784, 3785, 4784) out of a fabric link are rejected and counted unless the sender is root or `frr` (bgpd and bfdd run as `frr`): with graceful restart any local user's connect from this end's link address would restart the session (R6, D63, `hostile-fabric` F34). On a member with a Cilium neighbor, TCP 179 on `lo` from a non-root user is rejected too |

- A spine enforces `access`: it refuses a destination it sends a leaf
  no route for.
- A leaf gives no transit (DP-F2), in three layers: the spine's link
  contract sends a leaf nothing addressed beyond it, the leaf's guard
  drops it, and what a hostile leaf relays anyway is refused by the next
  spine's source contract (`hostile-fabric` F30a, F30, F30b).
- Limits: a packet for a pod on a kube node enters Cilium before
  netfilter, so pods are guarded by `specs/kube.md` §11.3. A rooted
  spine can forge member sources. A member's root (or FRR) can reset
  its own session; no other local user can.

### 5.3 Fail closed

Status: `proven` by `hostile-fabric`. Decisions D73, D75.

- Two layers. The guard verifier (`specs/guards.md` §5) notices a
  missing guard table within a second, locks the member down and puts
  the table back; a lockdown also cuts the member's own sessions for
  about a second. Under it, FRR starts after `nftables.service` and
  waits up to 80 s for the guard table: without the table FRR does not
  start. FRR has no start limit, so it starts by itself once the table
  is there.
- Proof (`hostile-fabric`): F26 (FRR does not run without the table),
  F26c (no BGP route, no session), F21c (unreachable with a LAN default
  route, the guard gone), F26d (no start limit), F26b (FRR starts by
  itself), F29b (a boot without the guard).
- Every prefix of the consumed contract has an `unreachable` route
  (metric 4294967000) in the main table: the pools, the pod CIDRs, the
  LoadBalancer blocks, the Service CIDRs and the fabric origins (DP-F3).
  A withdrawn route fails closed, it does not fall to the default route.
  A BGP route, the connected route of an origin's owner and a node's
  own pod block are more specific or have a lower metric.
- Fabric links are exempt from the reverse-path check: the source sets
  judge them (DP-F11).

## 6. Routing

Status: `proven` by `routed-fabric`, `k3s-v6only` (its FRR phases),
`<distro>-data-plane`; build-time check `checks.frr-conf`.

- Every member runs FRR 10.7+: bgpd, bfdd, Zebra. One integrated
  configuration per host (D19).
- ECMP: no `maximum-paths` line and no option. FRR's eBGP default is
  its compile-time limit (64). Every path passed the same contract
  filter, so fewer would only cut a spread short. FRR omits a default
  from its running config, so a rendered default would make every
  reload's diff non-empty. Every member hashes per flow (`fib_multipath_hash_policy = 1`,
  IPv4 and IPv6): the flows between two addresses spread over the
  spines, and each flow keeps one path (DP-F18; `routed-fabric` F41,
  F42). Cilium's FIB lookup follows the same policy.
- eBGP per adjacency, one session per address family, unique node
  ASNs. No iBGP, no route reflectors.
- Always set: `bgp ebgp-requires-policy`, explicit address-family
  activation, prefix-lists, `bgp bestpath as-path multipath-relax`.
- Spines readvertise with next-hop-self. Leaves never relay.
- A spine pair carries the union of what every member consumes or
  originates, the same on both ends (R1).
- BFD on every adjacency. Timer profiles:

| Profile | BFD | BGP | Used when |
| --- | --- | --- | --- |
| `site` | 300 ms x 3 | default | both ends name the same `site` |
| `wan` | 1000 ms x 5 | keepalive 10 s, hold 30 s | every other pair |

- No DelayOpen on any session (DP-F31): FRR 10.7.1 aborts when
  ConnectRetry expires while DelayOpen runs.
- A hard prefix limit per family on every session (DP-F5): past it FRR
  tears that session down alone and brings it back after five minutes.
  A fabric session's limit is counted from its contract (members,
  fabric origins, one pod block per node, the LoadBalancer addresses of
  every cluster on the fabric, a margin of 16) and rounded up to a power of
  two, 64 at least, so a join changes no other member's configuration
  until a step is crossed. The LoadBalancer addresses are counted per
  cluster: its fabric-delivered pools in the larger family, at most
  1024 for one cluster (`lib/kube-cluster/fabric.nix` `serviceRoutes`;
  nix-unit `test_serviceRoutesPerCluster`). The node's own Cilium
  session: 4096.
  FRR counts accepted routes only, so a flood outside the contract is
  filtered, and a flood inside it tears the session down
  (`hostile-fabric` F32, F32b, F32c).
- Prefix-lists are named after their session and edited in place
  (DP-F4; `hostile-fabric` F31: twelve reloads with a changing contract
  while a rogue leaf announces hijacks install none). A route-map always has its two entries (host routes, the
  rest); an empty list denies. Never `bgp route-map delay-timer 0`.
- `frr.service` has no start limit (DP-F18).
- `fabric-drain.service` starts after FRR and is part of it, so a
  restart, a stop and a shutdown stop it first; its stop is the drain
  (`fabric-drain stop`): BGP graceful-shutdown, 3 s, the BFD profiles
  admin down (DP-F22). BFD admin down is only for the seconds before
  FRR stops.
  FRR peers honour graceful-shutdown with no rule of their own.
- A deploy never drains or undrains. A reload of FRR does not touch the
  unit, and the unit has `restartIfChanged = false`: a deploy that
  changes it (a new script, ASN or FRR path) does not stop it, so its
  stop does not run mid-switch. The new unit takes effect at the next
  FRR start.
- By hand: `fabric-drain on` (graceful-shutdown only, BFD stays up),
  `off`, `status`. A hand drain lives in the running configuration
  only: the next reload or restart of FRR puts back what `frr.conf`
  says.
- `drained = true` is the persistent drain: `frr.conf` carries
  `bgp graceful-shutdown`, so every reload, deploy and restart keeps
  the member drained. BFD stays up (R28, A7): a drain may last days,
  and the drained member's sessions are still the fallback (the only
  path of a single-spine leaf); with BFD off a failure of another spine
  would wait for the hold timer (9 s `site`, 30 s `wan`). The facts
  carry `drained` (nix-unit `test_drainedSetting`; `checks.frr-conf`
  parses the drained text).
- Proof (`routed-fabric`): F44 (a restart of the spine that carries a
  flow loses none of it), F45 (a switch to a generation with a changed
  drain unit does not drain).
- Graceful restart (60 s) covers a bgpd restart only. A restart of all
  of FRR is a race at the peer: drain the node first. A deploy reloads
  FRR and restarts nothing.
- A no-op reload changes nothing: peer uptimes and routes stay.
- Sessions (D73): TCP 179 and UDP 3784 are accepted only from the
  link's peer transfer address to this end's address, on that link. No
  GTSM on fabric sessions (H20). The node-local Cilium session is on the
  loopback (§5.2). Nothing is open globally.
- A config that FRR rejects fails the build (`vtysh --dryrun`,
  `lib/frr-check.nix`), not the deploy.
- Origin (D75): a member may originate every `shared-bgp` pool of its
  clusters and the `node-bgp` pools it owns. Nothing else.
- Consumption by pool (D77): prefix-lists, ACLs and guard sets name the
  loopback pool (`<pool> ge 32 le 32`), not each member.
- Cilium: the local agent peers with FRR at `::1`. FRR accepts its
  pools and VIPs, rewrites the next hop to the node's stable address,
  and Zebra installs remote routes. Pod route length comes from the
  cluster's `podMaskSizeV4/V6` (R11).

## 7. Access

### 7.1 Access

Status: `proven` by `routed-fabric` and `hostile-fabric`. Decision D13.

| `access` | Routes the member is sent |
| --- | --- |
| `member` (default) | fabric addresses only. No LoadBalancer address |
| `client` | plus the clusters' fabric pools (the private LoadBalancer addresses). Never pods, never ClusterIPs |
| `admin` | plus pod blocks and the Service CIDRs, one prefix each (T19: always, not only when a cluster advertises each ClusterIP) |

- A Kubernetes node always gets remote pod blocks and every LoadBalancer
  block, whatever its `access`. Native routing needs them.
- Every node of a cluster originates the cluster's Service CIDRs; any
  node serves a ClusterIP that arrives on a fabric link (Cilium
  `bpf-lb-external-clusterip`). The kube guard still refuses the
  underlay. Status: `built` (DP-F21, nix-unit `test_routesByAccessLevel`).
- The aggregates follow the node's Cilium agent (R19): the
  `unreachable` route of the contract satisfies FRR's import check
  whether or not Cilium runs, so a `network` line alone kept an `admin`
  leaf sending ClusterIP traffic to a node with a dead agent. Each
  fabric neighbor carries `advertise-map rf_svc4|6 exist-map
  rf_cilium_up` (`match peer ::1`): FRR announces the aggregates only
  while a route from the Cilium session is in the BGP table, checked
  every 5 s (`bgp conditional-advertisement timer 5`,
  `services/routed-fabric/service-condition.nix`). A restarting agent's
  routes stay stale for the graceful restart time (D80, 300 s), and so
  do the aggregates: its eBPF data path still serves ClusterIPs. They
  go when the agent is away longer, or has announced nothing since the
  node booted (a window of up to one scan after the fabric sessions
  come up). Status: `built` (nix-unit
  `test_serviceAggregatesFollowCilium`, `checks.frr-conf`); the VM
  verdict is in `<distro>-hostile` (lead).
- No member is served cluster DNS. Member DNS is day-2 (D22).

### 7.2 No border (D82)

Status: `built`.

- routed-fabric has no border: no upstream BGP session, no owned
  prefixes, no transit tunnel. The fabric carries inside traffic only.
- Outside traffic for a cluster's public addresses enters by the
  `edge` service: an entry on a border's uplink, spread over edge
  tunnels to the backends (`specs/edge-ecmp.md`). An edge tunnel is no
  fabric link.
- A pool with `public = true` is no fabric space: the fabric carries no
  route to it and its guard does not count it (`specs/edge-ecmp.md` §10).

## 8. Fabric origin

Status: `proven` by `router-kube` ("H21"); nix-unit `test_fabricOrigin`.
Decisions D77, D79.

- Export `fabric_origin = { prefixes; }`
  (`services/routed-fabric/fabric-origin-interface.nix`). The producer
  is the `router` service: the static networks of its zones with
  `fabric = true`.
- routed-fabric originates those prefixes from that member only. Every
  other member routes them there.
- Prefixes are CIDRs outside `F`, outside every cluster's CIDRs, and
  never claimed by two members.
- The kube services allow them as Service sources (`specs/kube.md` §11.3).

## 9. Exports

Status: `built`. Every schema is version 1 (H9). No secret is in an
export. Every leaf has a default.

| Export | Fields |
| --- | --- |
| `node_transport` (`lib/node-transport-interface.nix`) | `ipv4`, `ipv6`, `asn`, `endpoint` (the bare underlay address, no port), `interfaces.<name>.mtu`, `insideRanges` (the fabric's pools: sources that are true on its links only, DP-S1), `access`, `directRoutingDevice` |
| `peer` | `hosts` (the loopbacks) |
| `fabric_origin` | `prefixes` |

- `node_transport` is the only seam to the kube services (D58). A
  cluster names its routed-fabric instance in `network.fabric` and reads
  the export of that instance (D72, D84).
- Routing is always native through the node-local FRR. There is no
  mode field and no route-exchange field.
- routed-fabric exports its loopback as `directRoutingDevice` and
  every adjacency link. Kube reads them for its guard, its firewall and
  Cilium `devices`.

## 10. Network facts

Status: `built` (nix-unit). Decision D57.

- `clan.networkFacts` is a read-only NixOS option tree per node:
  versioned (1), non-secret, with a default on every leaf.
- The service that owns a fact fills it from the same resolved values
  that render its configuration and exports.
- It has one graph: the fabric adjacency edges.
- routed-fabric publishes: role, access, `drained`, loopbacks, per
  adjacency the link, transfer prefixes, endpoint, MTU, the link
  contract (`sources`, `destinations`), generator names
  (`generator`, `keyGenerator`, `pskGenerator`), ASNs, allocation
  pools.
- Facts describe what was declared at build time. DHCP leases, learned
  routes, handshakes and health are never claimed.
- clanServices has no nix-topology dependency. A consumer may translate
  the facts into diagrams. `planned`: no consumer wrapper is in this repo.

Three facts are contracts between services. A setter writes
`clan._networkFacts.<fact>`; a reader uses `clan.networkFacts.<fact>`.

| Fact | Set by | Read by |
| --- | --- | --- |
| `fabricInside` | the CLAT and NAT64 links; a router zone with `fabric = true` | the fabric guard (§5.2), the kube guard |
| `forwardLinks` | k3s and rke2, routed-fabric, the router | the CLAT host's table `inet clat` |
| `forwarding` | spines, edge borders, a Docker daemon with IPv6 | netif (`accept_ra = 2` on RA links) |

## 11. Eval assertions

Status: `built` (nix-unit). Eval refuses:

- a machine in two instances or two roles;
- a leaf with no spine; a `spines` entry that is no spine; a spine that
  sets `spines`;
- an adjacency with no endpoint on either end; a hostname endpoint;
  mixed address families;
- missing allocations; values outside their pool; recorded pools that
  differ from the settings; pools that differ between members;
- duplicate loopbacks or ASNs; port collisions on a host; pool overlap
  with each other, the underlay or a cluster's CIDRs;
- a pinned loopback outside its pool;
- interface names that collide or pass 15 characters; an MTU outside
  the budget;
- the fixed port range overlapping reserved ports or the NodePort
  range;
- a `fabric_origin` prefix inside `F`, a cluster's CIDRs or another
  member's origin;
- a prefix the fabric carries (a fabric origin, a LoadBalancer block, a
  pod or Service CIDR) that holds a member's endpoint, lies in the
  network of the link that endpoint is on, or holds the machine's deploy
  target (DP-F9, DP-E3);
- a deploy target on a fabric address.

`planned`: a check that an HA profile has two reachable spines.

## 12. Invariants

1. One fabric membership and one FRR per host. [built]
2. Layer 3 only: no L2 announcement, no VRRP, no shared gateway VIP. [proven: `routed-fabric`]
3. One WireGuard link per adjacency; the graph is derived. [proven: `routed-fabric`]
4. Spines relay with next-hop-self; leaves never relay. [proven: `hostile-fabric`]
5. A fabric link carries a packet only if its source is in `sources` and its destination in `destinations`. [proven: `hostile-fabric`]
6. Another link carries no fabric source and reaches no fabric address unless its owner declared it inside. [proven: `hostile-fabric`]
7. A fabric destination never leaves by a link outside the fabric. [proven: `hostile-fabric`]
8. No default route and no unapproved prefix leaks into the fabric. [proven: `hostile-fabric`]
9. Outside traffic never enters the fabric: no upstream session, no owned prefix, no transit tunnel; it enters by `edge`. [built: D82; `<distro>-edge`]
10. BGP and BFD answer the link's peer only. The fabric is no trust zone. [proven: `hostile-fabric`]
11. Link MTU is underlay minus 80, floor 1280; the pod MTU is 16 under the smallest link. [proven: `<distro>-v6only`]
12. Facts and exports are version 1, non-secret, and equal in meaning to the rendered configuration. [built]
13. A separate instance is a hard boundary: no routes, no mesh. [built]

## 13. Not proven

| Claim | Status |
| --- | --- |
| Two NAT sites talk through spines; keepalive 25 s | built |
| A consumer diagram build from the facts | planned |
| Long WAN flap behaviour (soak) | planned |

## 14. Suites

Details: `specs/testing.md` §4. Fabric suites: `routed-fabric`,
`hostile-fabric` (with fail closed), `k3s-v6only` (its FRR phases). The kube suites
all ride the fabric.
