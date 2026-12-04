# routed-fabric

`routed-fabric` is the flat-L3 clanService for Kubernetes and ordinary
NixOS machines: per-adjacency WireGuard, one FRR routing stack per host,
access/border-based route policy, and fleet route consumption (member DNS
is day-2, D22). It is the only transport (D72), the **native Cilium
profile** (D58), and its topology roles are **`leaf`/`spine`** (D59).

## Roles and switches

**Two topology roles** (D56, D59); each machine joins exactly one:

- **`leaf`** — the fabric participant: encrypted dual-stack fabric
  transport, FRR/BFD/Zebra, and automatic native pod routes on Kubernetes
  nodes.
- **`spine`** — a leaf that also forwards and readvertises between leaves;
  every spine pair is automatically adjacent; leaves never transit.

Two **orthogonal, composable per-machine switches** layer on top:

- **`access = member | client | admin`** (default `member`) — controls
  route consumption; it is baseline membership, not topology. `client` adds fabric-pool
  LoadBalancer-VIP routes only (explicit private pools; never pods or
  ClusterIPs); `admin` adds pod/ClusterIP routes; Kubernetes nodes install
  pod/VIP routes regardless of access (D49). kamrui-h1 remains the
  canonical dual-shape: single-node k3s + `spine` + `access = "admin"`.
  Member-facing DNS is day-2 (external-dns),
  not an MVP render.
- **`border`** (optional) — the machine owns upstream transit: upstream
  peers, transit tunnels, owned-prefix filtering, optional NDP. A border is
  **not automatically a spine**, gets **no automatic admin DNS**, and a
  spine is **not automatically a border**; public endpoints imply neither.
  Border is an external route-exchange policy, not automatically a public
  WAN role: it supplies no public addresses, NAT, default route, or general
  fabric transit. A border leaf stays non-transit for ordinary fabric
  routes. Kubernetes leaves can originate private pod/VIP pools without a
  border; use border only when selected prefixes must cross the fabric
  boundary through an upstream router or a transit tunnel. Automatic adjacency is instance-scoped: spines in
  different routed-fabric instances never auto-peer. Separate instances
  are hard trust-domain boundaries and need deliberate external routing.

## Topology: the automatic graph (D59)

The adjacency graph is **derived, not mutually listed**: every unordered
spine pair is automatically adjacent; every leaf attaches to **every spine
by default**, and a leaf may declare an explicit spine subset
(`settings.spines` on the machine). **Full spine peering is not full
fabric mesh** — leaves never peer with leaves. Two spines are the HA
default with no arbitrary maximum; there is no iBGP and no route
reflectors — eBGP with `next-hop-self` over each derived adjacency
replaces them.

## Data plane

Every machine has stable loopback `/32` and `/128` addresses. Every
adjacency in the derived graph — leaf↔spine, spine↔spine — gets exactly
one point-to-point WireGuard interface with one peer; a transit tunnel
is a second, separate interface (below). This
preserves cryptokey correctness and kernel ECMP across interfaces.
Each adjacency has one **link contract** (D73): `sources`, what the
peer may announce on the link (and its link address), and
`destinations`, what the peer is sent routes for (and this end's link
address). `AllowedIPs` is both outbound peer selection and the inbound
source ACL, and it is exactly `sources`: that includes the transit
prefixes a spine readvertises. The FRR filters and the guard table read
the same two sets, so the three cannot drift. No fabric link carries a
0/0 ACL. Multiple NAT borders do not share
conntrack state by default, so existing-flow failover requires a separate
state mechanism (D56).

As the native profile (D58), routed-fabric publishes the generic
`node_transport` export (schemaVersion 1) with
`native.routeExchange = local-router`, the allocated host ASN, and the
`internalLoadBalancer` + `nodePort` exposure capabilities; the
provider-specific `routed_fabric` export carries ASN, topology, adjacencies,
ACL, `access`, and `border`.
FRR exchanges eBGP routes per address family, uses BFD on every fabric
path, and installs accepted routes through Zebra. Cilium peers only with
local FRR over `::1`; FRR rewrites its next hop before redistribution, and
native routing forwards remote pod traffic through the kernel FIB.

## Allocation (D64)

Run `clan vars generate <machine>` after adding a machine or adjacency and
before evaluation or deployment. Public, non-deployed vars allocate each
machine's loopback IPv4/IPv6 and ASN, and each adjacency's port and transfer
prefixes. The shared ULA generator creates an RFC 4193 ULA /48 and has no
settings validation. Separate shared `-loopback4-pool` and `-transfer4-pool`
generators record the member-uniform pools (defaults `198.18.0.0/17` and
`198.19.0.0/16`) in one `pool` file each, with `validation.pool`. Each machine
has independent `node4` and `node6` generators: `node4` depends only on the
loopback pool record and `node6` only on the ULA. Each adjacency likewise has
independent `-port`, `-transfer4`, and `-transfer6` generators. Ports validate
only `portRange`; transfer4 depends only on the transfer pool record;
transfer6 depends only on the ULA. Evaluation asserts that
pool records still equal the settings and that every allocated address or
transfer lies inside its pool or ULA `/64`. Loopback IPv6 uses the ULA's
`:0::/64`; transfer IPv6 uses `:1::/64`. The ASN has its own generator, so
repairing an address collision does not reset BGP sessions.

A `loopback4Pool` change re-rolls only unpinned IPv4 loopbacks when `node4`
is regenerated. A `transfer4Pool` change re-rolls only `transfer4`; a
`portRange` change re-rolls only ports. These edits never re-roll the ULA,
IPv6 loopbacks, transfer6, ASNs, or unrelated adjacency values. Addresses
and prefixes are typed (D75): `ipv4`, `ipv6`, the pools, `ownedPrefixes`
and an upstream's `address`. A pin with a prefix length or
a pool without one fails evaluation of the option; a pool with host bits
set fails the canonical-CIDR assertion.

A pinned loopback lies in its pool (D75, A5): a pinned `ipv4` in
`loopback4Pool`, a pinned `ipv6` in `loopback6Pool`. The generated ULA is
random, so nobody can pin into it; set `loopback6Pool` (member-uniform,
for example `fd00:77::/64`) to pin IPv6 loopbacks. Unpinned members keep a
generated address in the ULA. The fabric's own addresses are then the
pools and nothing else: the guard's sets and the unreachable aggregates
never change when a member joins. Evaluation warns when a pool lies in a
private or shared IPv4 range on a member whose underlay takes DHCP: a LAN
in that range would have its hosts dropped as fabric sources.

`portRange` defaults to 10000–29999 and must be equal on every member. Custom
ranges must avoid `clanServices.networking.reservedPorts` and, on Kubernetes
members, NodePorts 30000–32767. Explicit `ipv4`, `ipv6`, and
`adjacencies.<remote>.port` settings override allocated values. Evaluation
rejects missing values, fleet-wide duplicate loopbacks/ASNs, same-host
port/transfer collisions, unequal pools, and overlap with member netif
underlay, kube-cluster CIDRs, or another instance/service pool on the host.
A duplicate message names both owners and directs regeneration at the newer
machine:

```console
clan vars generate <newer-machine> --generator <generator> --regenerate
```

For a shared adjacency generator, either endpoint can run that command.
Collisions are possible at initial random allocation; regeneration fixes them
once and the committed values then stay stable. Regenerating the ULA is an
instance-wide IPv6 loopback and transfer renumber, not an IPv4 pool remedy.
Renaming a machine creates a new clan identity with new allocations; no
migration shim preserves the old identity.

Remove orphaned shared adjacency vars after confirming that their adjacency
is no longer present in the inventory. Each network-facts adjacency exports a
`generator` list containing its port, transfer4, and transfer6 generator names.
Flatten those lists from every fabric member into `expected-adjacencies`, one
name per line, then review this command's output before deleting anything:

```console
comm -23 \
  <(find vars/shared -mindepth 1 -maxdepth 1 -type d \
      -name 'routed-fabric-*-adj-*' -printf '%f\n' | sort) \
  <(sort expected-adjacencies)
```

Interface names, FRR symbols, and per-adjacency link-local addresses remain
hash-derived by design; they are names, not clan-vars allocations.

D63 makes convergence deliberately stable. `settings.site` is unset by
default. Two members that name the same site use the `site` profile (BFD
300 ms x3); every other pair uses `wan` (BFD 1000 ms x5 plus BGP
keepalive/hold 10/30 seconds). Set `site` only on machines that share a
LAN or a data centre. Set
`adjacencies.<remote>.timerProfile = "site" | "wan"` to override the
default; conflicting two-sided overrides fail eval. Border upstreams always
use `wan`. No session uses DelayOpen: FRR 10.7.1 aborts with it when a peer comes
back. Every session has a hard prefix limit per family: a neighbour that
sends more is torn down alone and comes back by itself after five
minutes. The limit of a fabric session is counted from what the session
may carry (members, fabric origins, one pod block per node,
`maxServiceRoutes` LoadBalancer addresses when a cluster rides the
fabric), rounded up to a power of two, 64 at least. The node's own
Cilium session allows 4096.

A planned restart or reboot moves traffic away first. `fabric-drain`
stops before FRR does: it sets BGP graceful-shutdown, waits three
seconds and puts BFD admin down, so peers move to another path before
the sessions go. A deploy only reloads FRR and drains nothing. By hand:
`fabric-drain on`, `fabric-drain off`, `fabric-drain status`. FRR has no
start limit, so it always comes back.

Sessions use BGP graceful restart: a restart of bgpd alone, or of the
Cilium agent, keeps the routes (60 s on the fabric, 120 s for Cilium), and
the kernel keeps forwarding. A restart of all of FRR (`systemctl restart
frr`, an OOM kill, a watchfrr full restart) is not covered: bfdd stops
too, and the peers may drop the node at once, as for a dead node, or hold
its routes stale; which one is a race. That is accepted: BFD must still
find a dead node fast. Drain a node before restarting FRR
by hand. A deploy never restarts FRR: a changed `frr.conf` is reloaded
(nixpkgs `reloadIfChanged`), and bgpd and its sessions stay. BFD decides
that a peer is dead, so a crashed node's routes go within seconds. A leaf
tags what it learns `no-export`,
so it never passes routes on. Plain `bfd` accompanies each profile, site defaults stay implicit,
and `use-underlays-nexthop-weight` is explicit, so an unchanged reload has
an empty dry-run diff and preserves peer uptimes and the immediate RIB.
`maximum-paths` is rendered once per address family, from
`settings.maximumPaths`. Each distinct host set is one prefix-list that
every session carrying it shares, so `frr.conf` grows with members plus
adjacencies, not with their product.

The fabric is no trust zone, and no option makes it one (`firewall.trust`
is gone, D75): a fabric link answers BGP (TCP 179) and BFD (UDP 3784) from
its peer and nothing else, and each service opens its own ports on the
links by source (k3s and rke2 open the cluster's ports and Cilium's health
port 4240). BGP and BFD of a fabric link answer only the
peer's address on that link, sent to this end's address on it; BFD is
single hop with TTL 255. UDP 4784 (multihop BFD) is closed on fabric
links, and no `ttl-security` is rendered: on FRR 10.7.1 it turns the
neighbor's BFD into multihop. Declared literal upstream peers keep their
own rules. Nothing is opened globally.

Every member with an adjacency carries **the guard** (D73), one nftables
table `inet routed-fabric-<instance>` with the same shape on a leaf and a
spine. It is stateless, so ECMP that sends the two directions of a flow
through different spines passes, and it only drops. Each drop rule is
counted and has a comment that names it.

| Chain | Hook | What it does |
|---|---|---|
| `ingress` | prerouting, priority raw | a fabric link carries only its contract (`<peer>: source outside its contract`, `<peer>: destination outside its contract`); any other link carries no fabric source (`fabric source from outside the fabric`) and, unless it is declared inside, reaches no fabric address (`outside to a fabric address`) |
| `forward` | forward, priority filter − 5 | a packet that uses a fabric link: only a spine relays between fabric links; pod links (`cilium*`, `lxc*`) and inside links pass; the rest is dropped (`from the fabric to a link outside it`, `from outside into a fabric link`) |
| `egress` | postrouting | a fabric address never leaves by a link outside the fabric, also when a bogus route points there (`fabric destination on a link outside the fabric`) |
| `local_out` | output; on a member with a Cilium neighbor only | BGP on the loopback is for root: FRR's session with the local Cilium agent is on `::1`, and its client is the agent (`BGP on the loopback is for root`) |

The fabric's addresses are the loopback and transfer pools, the ULA /48
and `loopback6Pool` when it is set. A pinned loopback lies in its pool,
so no member's own address is listed. A link is **inside** when the service
that owns it says so in `clan.networkFacts.fabricInside`: the CLAT and
NAT64 host links always, a router zone only with `fabric = true`.
`access` is enforced on the spine this way: a client leaf reaches only
what it is sent routes for. A packet for a pod on a Kubernetes node
enters Cilium before nftables, so pods are guarded by the cluster, not
by this table.

The fabric fails closed (D75). Its pools are `unreachable` routes in the
main table with a high metric (4294967000): a BGP /32 or a connected /31
is more specific and wins, and when it is withdrawn a packet for a fabric
address gets "No route to host" at once instead of the LAN's default
route. The `egress` chain is the second layer, and the only one for a
bogus more-specific route.

FRR waits for the guard: it starts after `nftables.service`, and its
pre-start check waits up to 80 seconds for the table, then the unit
retries. A check that failed at once would hit the unit's start limit
and leave FRR down for good. A member that boots without its guard runs
no routing daemon and holds no BGP route; FRR starts by itself within
seconds of the table loading (suite `routed-fabric-fail-closed`). On a
running machine zebra keeps the kernel's routes while FRR waits; the
peers withdraw theirs.

Link hardening (D75). Every fabric link takes no ICMP redirect, sends
none, takes no source-routed packet and no router advertisement: IfState
sets the netif baseline (N47) plus `accept_ra = 0` on the link and
restores it on every apply. `rp_filter` is left alone: the design does not
lean on it. Every member sets `arp_ignore = 1` and `arp_announce = 2`
(`mkDefault`; netif's baseline sets the same values): without them Linux
answers ARP for the fabric loopback on the underlay NIC.

When another service turns on the NixOS forward filter on a spine (a
NAT64 gateway), routed-fabric accepts transit between its links there.

### Transit tunnels

A border brings outside traffic for its `ownedPrefixes` in by a BGP
upstream session or by a **transit tunnel** (D77):

```nix
roles.spine.machines.home.settings.border = {
  ownedPrefixes = [ "198.51.100.0/24" "2001:db8:100::/64" ];
  transit.cloud = {};   # cloud has the public path
};
```

The tunnel is its own WireGuard interface `rt…` between the **owner**
(the border) and the **upstream** end (`cloud`), beside any fabric
adjacency of the two. It is outside the fabric: no BGP, no transfer
prefix, never trusted. Only the owner declares it; the upstream end is
derived, with its own key pair per end and a shared port.

- The upstream end routes the owned prefixes into the tunnel, its
  WireGuard accepts only owned sources, and it forwards (that is why a
  leaf there turns forwarding on). Its guard keeps our own sources out
  of the tunnel: the fabric's addresses, every pod, Service and VIP
  prefix of a member, and the owned prefixes
  (`transit: our own source from outside`).
- The owner takes any source from the tunnel and lets only owned
  destinations in (`transit: outside reaches ownedPrefixes only`).
  Outside traffic ends there: its own addresses, or VIPs its Cilium
  delivers. It never goes on into the fabric (`from outside into a
  fabric link`).
- Replies from an owned prefix leave by the tunnel: a policy rule per
  prefix to a table whose default is the tunnel (`return`, default on;
  `table` and `priority` pin it).
- TCP's MSS is clamped to the tunnel on both ends. `underlayMtu` and
  `port` override the derived values.
- The tunnel is a Cilium device (`node_transport` marks it `outside`),
  but the kube guard, reverse-path accept and firewall matrix never
  trust it. The strict reverse-path check skips the tunnel only.
- A border without `upstreamPeers` gets a warning: nothing announces its
  prefixes; the route to them is the operator's (H5).

Every WireGuard link has a key pair per end and a preshared key (D77):
the key generator has one name on both ends, each in its own machine's
store; the preshared key is a shared secret held by the link's two ends
only. One link's keys rotate alone (regenerate its generators, deploy
both ends): a dual-homed member stays on the fabric by its other link
(`hostile-fabric` P3d). The preshared key defends a recorded flow
against a later break of the key exchange.

Every
WireGuard listen port is unique and reserved in
`net.ipv4.ip_local_reserved_ports`; additional ports or ranges can be added
through `clanServices.networking.reservedPorts`. The shared IfState module
has a stable key, so importing it through several networking services is safe.

Endpoints are IP literals. A hostname is an eval error: IfState resolves a
WireGuard endpoint name once, when it applies, drops the endpoint when DNS
fails at that moment, and never resolves it again, so after a power cut or
a DNS outage the adjacency would stay down. A machine whose address
changes (dynamic DNS) sets `endpoint = null` and dials out to a peer with
a fixed address. Declared endpoints on an adjacency must share an address
family. A full per-host underlay-family reachability check is planned.

`settings.port` (default 51820) is only published, as the base port in
`node_transport`. No link listens on it: every adjacency port is
allocated from `portRange`, or pinned with `adjacencies.<remote>.port`.

Per-adjacency overrides bind both ends. Two different
`adjacencies.<remote>.port` values on the two ends are an eval error; the
smaller `underlayMtu` override of the two ends is the MTU of both. No option adds a prefix to one
adjacency (DP-F9).

A member consumes the others' loopbacks by pool (D77): its spines send
it host routes out of the loopback pools, and its link contract and ACL
name the pools, not each member. A member that joins changes only its
spines. A spine still imports a leaf's own addresses exactly.

A session between two spines carries everything any member consumes or
originates: the same set on both ends. The spine pair is the only path
between leaves that hang on different dedicated spines, so their pod
routes must cross it.
Transit return tables never use `{0,200,201,253,254,255,2004,2005}` or
collide with same-host netif or other return tables. Their rule
priorities stay below 32766 and unique across fabric and netif rules.
`border.transit.<upstream>.table` and `priority` pin explicit
non-conflicting values when derived values are unsuitable.

Node-owned `node-bgp` pools advertise only from their owner (and only when
BGP delivery actually exists). The fabric enforces it too (D75): only the
owner may originate the pool, so a spine imports it from the owner's link
only, it is in no other member's WireGuard ACL, and the local Cilium
session of a non-owner may not hand it to FRR. Every member still
consumes it. `shared-bgp` pools advertise from every
healthy eligible node and use ECMP. Ordinary clients receive
fabric-pool LoadBalancer VIPs only; admin access explicitly receives pod
and ClusterIP routes. External BGP
peers and owned prefixes are declared in a machine's optional `border`
attrset, not duplicated in cluster settings. A border announces its
`ownedPrefixes` to an upstream and accepts only what the peer's
`acceptedPrefixes` names (nothing by default). Nothing originates the
owned prefixes into the fabric. None may be shorter than /8 or /16, nor
overlap the fabric's pools or a cluster's pod or Service CIDRs. An
`acceptedPrefixes` entry is a prefix optionally followed by `ge N` and
`le N` (asserted: it goes verbatim into `frr.conf`). `ttlSecurity = true` turns
on GTSM (`ttl-security hops 1`); the upstream must set it too. There is
no session password: FRR reads it from `frr.conf`, which lives in the Nix
store.

Supported size: up to about 30 adjacencies on one machine (a spine with
28 leaves and two spines). Ports and transfer /31s are drawn at random, so
two adjacencies of one machine can collide; at 30 the chance is about 2 %
for a port and 1 % for a /31, and evaluation names the generator to
regenerate. At 100 it is about 22 % and 14 %.

A host belongs to at most one routed-fabric instance; multiple instances
segment trust domains. The cluster-side reference is
`settings.network.fabric`; selective ClusterMesh peering through
`mesh.peers` and the exposure profiles are described in
[Multi-cluster](../architecture/multi-cluster.md).

See [Routed fabric architecture](../architecture/routed-fabric.md) and
[Networking](../architecture/networking.md) for the full contract, and
[netif](netif.md) for the underlay links whose `peer` exports provide
endpoints.

## Status

| What | Status | Suite |
| --- | --- | --- |
| `leaf`/`spine` graph, handshakes, RIB/FIB, MTU, spine HA failure and restore | proven | `routed-fabric` (`ROUTED_FABRIC_OK`) |
| The guard: an outsider on the underlay and a rogue member | proven | `hostile-fabric` (`HOSTILE_FABRIC_OK`) |
| Transit tunnels | proven | `routed-fabric-transit` (`ROUTED_FABRIC_TRANSIT_OK`) |
| A member without its guard runs no routing daemon | proven | `routed-fabric-fail-closed` |
| Native data plane and ClusterMesh on the fabric, both distros | proven | `<distro>-data-plane`, `<distro>-clustermesh*` |
| A member join changes only its spines | built | nix-unit |
| Per-host underlay-family reachability check | planned | none |

IfState owns the loopback, per-adjacency WireGuard links, static
routes/rules, and forwarding sysctls; FRR/Zebra owns dynamic routes.
