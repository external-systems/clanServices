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
| §6.2 exports (`routed_fabric`, `node_transport`) | §9 |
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
- One spine is the minimum. Two are the HA profile. HA is ECMP over
  both spines with eBGP and BFD. No VRRP, no shared gateway VIP.
- `access` and `border` are settings, independent of the role (§7).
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
| `transfer4Pool` | `198.19.0.0/16` | Uniform |
| `site` | `null` | Two members with the same site get `site` timers |
| `port` | `51820` | Base port published in `node_transport` |
| `portRange.{start,end}` | `10000`, `29999` | Uniform; adjacency ports are drawn here |
| `underlayMtu` | `1500` | WireGuard MTU is this minus 80, floor 1280 (DP-F16) |
| `endpoint` | `null` | A literal address. `null` is outbound-only (NAT) |
| `endpointSources` | `[]` | `{ service; instance; }` exports to read the endpoint and MTU from (netif) |
| `spines` | `[]` (every spine) | Leaf only |
| `access` | `member` | `member`, `client`, `admin` (§7) |
| `maximumPaths` | `8` | ECMP width per family |
| `maxServiceRoutes` | `1024` | LoadBalancer addresses one session may carry per family, when a cluster rides the fabric. Part of the hard prefix limit (§6) |
| `adjacencies.<remote>.endpoint` | `null` | Override the remote's endpoint |
| `adjacencies.<remote>.port` | `null` | Both ends must agree |
| `adjacencies.<remote>.underlayMtu` | `null` | The smaller of the two ends applies |
| `adjacencies.<remote>.timerProfile` | `null` | `site` or `wan`; both ends must agree |
| `border` | `null` | See below |
| `firewall.openPort` | `true` | Open the allocated WireGuard ports |

`border`:

| Option | Default | Meaning |
| --- | --- | --- |
| `ownedPrefixes` | `[]` | Prefixes that end on this border |
| `upstreamPeers[].address`, `.asn` | required | A literal address |
| `upstreamPeers[].acceptedPrefixes` | `[]` | What the border accepts. Nothing by default |
| `upstreamPeers[].ttlSecurity` | `false` | GTSM for that peer |
| `ndpInterfaces` | `[]` | Answer NDP for owned IPv6 prefixes |
| `transit.<upstream>.{return,table,priority,port,underlayMtu}` | `true`, rest `null` | A transit tunnel (§5) |

Removed options: `adjacencies.<remote>.extraPrefixes` (DP-F9: no option
widens a link contract), `firewall.trust`, `extraAllowedIPs`, `externalTransit`,
`sourceReturn`, `sourceReturnTable`, `sourceReturnPriority`,
`border.forwarding` (D75, D77).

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
| `routed-fabric-<i>-transit-<hash>-{port,key}` | per tunnel | port and keys |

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
- An adjacency needs one reachable endpoint. A member without an
  endpoint dials out with keepalive 25 s. Two such members never peer
  directly; they talk through spines. `built`; no suite boots a NAT site.
- An endpoint is an IP literal. A hostname is an eval error (R4). Two
  literal endpoints of one adjacency share an address family.
- Endpoints and MTU come from `endpointSources` (netif's `peer` and
  `netif` exports) unless set by hand. netif's `pathMtu` wins over its
  `mtu` (nix-unit `test_netifPathMtuPreferred`).
- Link MTU: underlay MTU minus 80, floor 1280 (DP-F16, T22). A cluster's
  pod MTU is 16 bytes under its smallest link: Cilium's BPF host routing
  drops a pod's packet within 10 bytes of the link MTU, with no ICMP
  error back. `underlayMtu` must be the real path MTU; a larger value is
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
| On any other link | A fabric source, or a destination in `F`: dropped, unless the link is local (`lo`, the fabric dummy, `cilium*`, `lxc*`) or in `fabricInside` |
| Forwarding | Only a spine relays between fabric links. Pod links and inside links pass. The shared forward table says the same (`specs/guards.md`) |
| Relay state | A spine tracks no connection it relays between fabric links (`notrack`, DP-F10). A leaf has no such rule |
| Leaving | A packet to any prefix of the consumed contract (the pools, pod CIDRs, LoadBalancer blocks, Service CIDRs, fabric origins) never leaves by a link outside the fabric, an inside link excepted (DP-F3) |
| Local users | On a member with a Cilium neighbor, TCP 179 on `lo` from a non-root user is rejected |

- A spine enforces `access`: it refuses a destination it sends a leaf
  no route for.
- Limits: a packet for a pod on a kube node enters Cilium before
  netfilter, so pods are guarded by `specs/kube.md` §11.3. A rooted
  spine can forge member sources. A member can reset its own session.

### 5.3 Fail closed

Status: `proven` by `routed-fabric-fail-closed`. Decisions D73, D75.

- Two layers. The guard verifier (`specs/guards.md` §5) notices a
  missing guard table within a second, locks the member down and puts
  the table back; a lockdown also cuts the member's own sessions for
  about a second. Under it, FRR starts after `nftables.service` and
  waits up to 80 s for the guard table: without the table FRR does not
  start. FRR has no start limit, so it starts by itself once the table
  is there.
- Every prefix of the consumed contract has an `unreachable` route
  (metric 4294967000) in the main table: the pools, the pod CIDRs, the
  LoadBalancer blocks, the Service CIDRs and the fabric origins (DP-F3).
  A withdrawn route fails closed, it does not fall to the default route.
  A BGP route, the connected route of an origin's owner and a node's
  own pod block are more specific or have a lower metric.
- Fabric links are exempt from the reverse-path check: the source sets
  judge them (DP-F11).

### 5.4 Transit tunnels

Status: `proven` by `routed-fabric-transit`. Decision D77.

- `border.transit.<upstream>` on the owner (a border) makes one
  WireGuard link `rt<hash>` to another member, the upstream end.
- The tunnel has no address, no BGP and no transfer prefix. It is an
  outside link: it is in no list of the guard.
- Owner: ACL `0/0`. With `return = true`, a policy rule per owned
  prefix sends replies back through the tunnel.
- Upstream end: ACL and routes are the owner's `ownedPrefixes`.
- Outside traffic ends on the border. It is never relayed into the
  fabric.
- The tunnel is a `forwardLinks` entry and a `node_transport`
  interface with `outside = true`.
- `forwarding` is derived: a spine, or the upstream end of a tunnel.

## 6. Routing

Status: `proven` by `routed-fabric`, `k3s-frr-failure`,
`<distro>-data-plane`; build-time check `checks.frr-conf`.

- Every member runs FRR 10.7+: bgpd, bfdd, Zebra. One integrated
  configuration per host (D19).
- eBGP per adjacency, one session per address family, unique node
  ASNs. No iBGP, no route reflectors.
- Always set: `bgp ebgp-requires-policy`, explicit address-family
  activation, prefix-lists, `maximum-paths` (once per family),
  `bgp bestpath as-path multipath-relax`.
- Spines readvertise with next-hop-self. Leaves never relay.
- A spine pair carries the union of what every member consumes or
  originates, the same on both ends (R1).
- BFD on every adjacency. Timer profiles:

| Profile | BFD | BGP | Used when |
| --- | --- | --- | --- |
| `site` | 300 ms x 3 | default | both ends name the same `site` |
| `wan` | 1000 ms x 5 | keepalive 10 s, hold 30 s | every other pair, and every upstream |

- No DelayOpen on any session (DP-F31): FRR 10.7.1 aborts when
  ConnectRetry expires while DelayOpen runs.
- A hard prefix limit per family on every session (DP-F5): past it FRR
  tears that session down alone and brings it back after five minutes.
  A fabric session's limit is counted from its contract (members,
  fabric origins, one pod block per node, `maxServiceRoutes` when a
  cluster rides the fabric, a margin of 16) and rounded up to a power of
  two, 64 at least, so a join changes no other member's configuration
  until a step is crossed. The node's own Cilium session: 4096.
- Prefix-lists are named after their session and edited in place
  (DP-F4). A route-map always has its two entries (host routes, the
  rest); an empty list denies. Never `bgp route-map delay-timer 0`.
- `frr.service` has no start limit (DP-F18).
- `fabric-drain.service` starts after FRR and is part of it, so a
  restart, a stop and a shutdown stop it first; its stop is the drain:
  BGP graceful-shutdown, 3 s, the BFD profiles admin down (DP-F22).
  FRR peers honour graceful-shutdown with no rule of their own. A reload
  (a deploy) does not drain. By hand: `fabric-drain on`, `off`,
  `status`.
- Graceful restart (60 s) covers a bgpd restart only. A restart of all
  of FRR is a race at the peer: drain the node first. A deploy reloads
  FRR and restarts nothing.
- A no-op reload changes nothing: peer uptimes and routes stay.
- Sessions (D73): TCP 179 and UDP 3784 are accepted only from the
  link's peer transfer address to this end's address, on that link. No
  GTSM on fabric sessions (H20). Upstream peers are accepted from their
  declared literal address only. Nothing is open globally.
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

## 7. Access and border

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
- No member is served cluster DNS. Member DNS is day-2 (D22).

### 7.2 Border

Status: `built`; upstream peering `proven` by `<distro>-data-plane`.

- A border is external transit. It is not a role, not a default
  gateway, not NAT, not DHCP.
- It needs `ownedPrefixes` and `upstreamPeers` or `transit` (eval).
- It announces `ownedPrefixes` upstream and accepts only
  `acceptedPrefixes`.
- `ownedPrefixes` are never originated into the fabric (H5). A warning
  names a border with no upstream session.
- Owned prefixes are no shorter than /8 (IPv4) or /16 (IPv6) and never
  overlap `F` or a cluster's CIDRs.
- No session password: it would sit in the Nix store.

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
| `node_transport` (`lib/node-transport-interface.nix`) | `ipv4`, `ipv6`, `service`, `instance`, `asn`, `endpoint`, `port`, `interfaces.<name>.{mtu,outside}`, `insideRanges` (the fabric's pools: sources that are true on its links only, DP-S1), `directRoutingDevice`, `native.routeExchange`, `internalLoadBalancer`, `nodePort` |
| `routed_fabric` | `asn`, `ipv4`, `ipv6`, `topology`, `access`, `border.{enabled,ownedPrefixes}`, `loopback`, `adjacencies.<r>` (name, addresses, port, MTU, timer profile, endpoint, allowed IPs, prefixes), `transit.<r>` |
| `fabric_origin` | `prefixes` |

- `node_transport` is the only seam to the kube services (D58). It is
  neutral: another transport may implement it.
- `native.routeExchange` is `local-router`. There is no mode field:
  routing is always native.
- routed-fabric exports its loopback as `directRoutingDevice`, every
  adjacency link, and every transit tunnel with `outside = true`.
- Kube reads the interfaces without `outside` for its guard and
  firewall, and all of them for Cilium `devices`.

## 10. Network facts

Status: `built` (nix-unit). Decision D57.

- `clan.networkFacts` is a read-only NixOS option tree per node:
  versioned (1), non-secret, with a default on every leaf.
- The service that owns a fact fills it from the same resolved values
  that render its configuration and exports.
- It keeps four graphs apart: underlay, fabric, ClusterMesh, control
  domain.
- routed-fabric publishes: role, access, border, loopbacks, per
  adjacency the link, transfer prefixes, endpoint, MTU, the link
  contract (`sources`, `destinations`), generator names
  (`generator`, `keyGenerator`, `pskGenerator`), ASNs, upstreams,
  allocation pools.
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
| `forwarding` | spines, transit upstream ends, kube nodes | netif (`accept_ra = 2` on RA links) |

## 11. Eval assertions

Status: `built` (nix-unit). Eval refuses:

- a machine in two instances or two roles;
- a leaf with no spine; a `spines` entry that is no spine; a spine that
  sets `spines`;
- an adjacency with no endpoint on either end; a hostname endpoint;
  mixed address families;
- different `port` or `timerProfile` on the two ends;
- missing allocations; values outside their pool; recorded pools that
  differ from the settings; pools that differ between members;
- duplicate loopbacks or ASNs; port collisions on a host; pool overlap
  with each other, the underlay or a cluster's CIDRs;
- a pinned loopback outside its pool;
- interface names that collide or pass 15 characters; an MTU outside
  the budget;
- a `portRange` that overlaps reserved ports or the NodePort range;
- a border without `ownedPrefixes` and a peer or tunnel; owned prefixes
  too short or overlapping `F`; a malformed `acceptedPrefixes` entry;
- a transit tunnel that names a non-member, or is named back; return
  tables in the reserved set `{0,200,201,253,254,255,2004,2005}` or in
  use by netif; rule priorities at or above 32766 or in use;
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
7. A fabric destination never leaves by a link outside the fabric. [proven: `hostile-fabric`, `routed-fabric-fail-closed`]
8. No default route and no unapproved prefix leaks into the fabric. [proven: `hostile-fabric`]
9. Outside traffic ends on its border. [proven: `routed-fabric-transit`]
10. BGP and BFD answer the link's peer only. The fabric is no trust zone. [proven: `hostile-fabric`]
11. Link MTU is underlay minus 80, floor 1280; the pod MTU is 16 under the smallest link. [proven: `<distro>-join`]
12. Facts and exports are version 1, non-secret, and equal in meaning to the rendered configuration. [built]
13. A separate instance is a hard boundary: no routes, no mesh. [built]

## 13. Not proven

| Claim | Status |
| --- | --- |
| Two NAT sites talk through spines; keepalive 25 s | built |
| Upstream ECMP with a foreign router | proven in part: `<distro>-data-plane` has one foreign router |
| A consumer diagram build from the facts | planned |
| Long WAN flap behaviour (soak) | planned |

## 14. Suites

Details: `specs/testing.md` §4. Fabric suites: `routed-fabric`,
`routed-fabric-transit`, `routed-fabric-fail-closed`, `hostile-fabric`,
`k3s-frr-failure`. The kube suites all ride the fabric.
