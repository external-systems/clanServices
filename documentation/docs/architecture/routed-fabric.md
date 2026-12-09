# Routed fabric

`routed-fabric` is the flat-L3 trust-domain clanService for Kubernetes and
ordinary NixOS machines. It owns per-adjacency WireGuard,
FRR/BFD/Zebra routing, access-based route policy, and fleet route
consumption (member-facing DNS is day-2, D22). It is the only transport
(D72): it publishes the `node_transport` export (schemaVersion 1) that a
cluster reads when it names the instance in `network.fabric`. Its topology roles are
**`leaf`/`spine`** (D59).

> **Status.** Proven: the `leaf`/`spine` graph, transport and spine HA
> (`routed-fabric`), the guard against an outsider and a rogue member
> and fail closed (`hostile-fabric`). IfState
> exclusively renders the static host configuration and applies changes
> live; FRR/Zebra retains dynamic route ownership (D61).

## Two topology roles and orthogonal access

The service has **two topology roles**; every machine joins exactly one
(D56, renamed D59):

- **`leaf`** — the fabric participant: encrypted dual-stack fabric
  transport, FRR/BFD/Zebra, and (on Kubernetes nodes) automatic native pod
  routes.
- **`spine`** — a leaf that also forwards and readvertises between leaves;
  every spine pair is automatically adjacent (see below). Leaves never
  transit.

What a machine may **consume** is a separate, orthogonal per-machine
switch, `access` (D56; default `member`); it expresses baseline
membership, not topology:

- **`access = member`** (default) — fabric membership plus automatic
  native pod routes on Kubernetes nodes.
- **`access = client`** — member plus routes to fabric-pool
  LoadBalancer VIPs only: exact /32+/128 advertisements for Services of
  type LoadBalancer that drew from an explicit private BGP pool. No pod
  or ClusterIP routes, ever.
- **`access = admin`** — client plus explicit pod/ClusterIP route
  consumption: every advertised pod-pool allocation block and authorized
  ClusterIP CIDR. The developer/admin profile; DNS for those IPs is
  day-2 (external-dns), not a fabric render.

There is **no border** (D82). The fabric carries inside traffic only: no
upstream BGP session, no owned prefixes, no transit tunnel. A cluster's
public addresses are entries of the [`edge`](../services/edge.md)
service: the provider routes an entry to an edge border, which spreads it
over edge tunnels (links outside the fabric) to the nodes with a ready
backend. A pool with `public = true` is no fabric space.

Automatic adjacency is **instance-scoped**. Spines in different
routed-fabric instances never auto-peer, even when an operator informally
calls them one domain. Separate instances are hard trust-domain boundaries;
connecting them requires deliberate routing outside the fabric, not
another automatic fabric graph.

Keep the terms apart: a **fabric spine** forwards/readvertises fabric
traffic; an **edge border** brings public addresses in; a **default gateway**
is ordinary host routing (DHCP/RA addressing is a separate concern, owned
by `netif`); **Kubernetes Gateway API** is a day-2 in-cluster ingress
concern that clan never renders (D1/D2).

A host joins **at most one** routed-fabric instance (D53). Multiple
routed-fabric instances are how a fleet segments trust domains — one
membership per host, and cross-cluster reachability never spans fabrics.
The fabric a cluster joins supplies its mesh group (D54); see
[Multi-cluster](multi-cluster.md).

## Spine/leaf topology: the automatic graph

The supported topology is **spine/leaf** (D59): the adjacency graph is **derived, not mutually listed**.

- Every **unordered spine pair** is automatically adjacent — spine peering
  needs no declaration at all.
- Every **leaf attaches to every spine by default**; a leaf may instead
  declare an explicit spine subset (`settings.spines` on the machine).
- The graph is derived **symmetrically**: a leaf's spine subset selects its
  adjacencies; there are **no mutual lists** anywhere.
- **Full spine peering is not full fabric mesh** — leaves never peer with
  leaves, so even with every spine pair adjacent the fabric stays a
  two-level graph.

Two spines are the HA default, and there is **no arbitrary maximum of
two** — more than two spines is a legal, explicit operator tradeoff, not a
violation. Kubernetes managers are not default spines; only the `spine`
role fills a spine slot. Two NAT sites both work through the spines; spines
forward and readvertise between leaves, **leaves never provide transit**.
An all-spine fabric is still not a leaf-meshing topology; leaves never peer.

Each fabric machine has stable dual-stack `/32` and `/128` addresses on a
fabric loopback/dummy interface — the node InternalIPs, FRR router ID, and
API/HAProxy transport addresses. For **every adjacency in the derived
graph** (leaf↔spine, spine↔spine) routed-fabric renders
exactly one point-to-point WireGuard interface with one peer and a
deterministic instance/peer-derived name of at most 15 characters. There is
no multi-peer interface and no second set of auxiliary routed interfaces.

This shape is required by WireGuard's cryptokey routing (D51): `AllowedIPs`
selects the peer inside one interface, so overlapping entries across two
peers on that interface cannot provide ECMP. The same prefixes on
*different* one-peer interfaces are valid; Linux ECMP then selects an
interface per flow.

## eBGP + BFD + Zebra, no iBGP

Every fabric machine runs one integrated `services.frr` configuration
rendered atomically from inventory. Adjacencies use eBGP with BFD, one
session per address family, `next-hop-self` on spine readvertisement, and
**no iBGP and no route reflectors** (D51) — the spine topology plus eBGP
replaces them. Policy is mandatory: `bgp ebgp-requires-policy`, explicit
address-family activation, prefix-lists/route-maps, and maximum-prefix
limits. FRR's default ECMP width (64) and `bgp bestpath as-path multipath-relax` preserve
shared-VIP and dual-spine ECMP. Zebra installs accepted routes into the
kernel FIB.

Cilium has no BFD in 1.20, so its local session uses 3-second keepalive,
9-second hold, 5-second connect retry, dialing only local FRR at `::1`
without `localPort`. FRR enables reserved-range and martian-next-hop
handling and rewrites the loopback next hop to the node's stable transport
address before redistribution. There is no external BGP peer on either
side: public addresses enter by the `edge` service (D82).

Only root and FRR may send BGP or BFD on a fabric link. Any other local
user is refused and counted: with graceful restart, a second connection
to a peer's port 179 from the member's own link address restarts that
session, and a probe showed that `nobody` could do it (R6). On a cluster
node, BGP on the loopback is root's (Cilium's agent).

A node announces its cluster's Service CIDRs to the fabric only while
its Cilium agent's session has routes in FRR (conditional
advertisement, checked every 5 s). A node with a dead agent stops
attracting ClusterIP traffic from `admin` leaves (R19). The agent's
routes, and so the Service CIDRs, are kept for the graceful restart time
while the agent restarts: its eBPF data path still serves them.

A drain (`settings.drained`, or `fabric-drain on`) sets BGP
graceful-shutdown only. BFD stays up, so a drain that lasts days keeps
fast failure detection on the drained member's sessions. BFD goes admin
down only in the seconds before FRR stops (`fabric-drain stop`, the stop
of `fabric-drain.service`). Fabric and
cluster exports provide the facts to render both sides without
duplicating addresses.

## AllowedIPs: crypto ACL and route policy together

`AllowedIPs` is simultaneously **outbound peer selection and an inbound
source ACL** (D51). Every interface admits exactly what policy authorizes —
remote stable host addresses, shared VIPs, owner-only node VIPs,
role-appropriate pod/Service prefixes — **plus the transit prefixes the
peer is allowed to carry through this machine**. A spine's leaf-facing
interfaces must include the other leaves' prefixes, or readvertised traffic
is dropped by cryptokey routing even though BGP accepted it. FRR filters
render from the same resolved policy, so cryptokey and routing state cannot
drift.

Since D73 that policy is one **link contract** per adjacency, read by
three consumers:

```
            import (what the peer may announce)   export (what it is sent)
                 |                                      |
   sources = cidrs(import) + peer's link address        destinations = cidrs(export) + own link address
                 |                                      |
    +------------+-------------+                        |
    |            |             |                        |
 WireGuard    FRR lists     nft src_<L>               nft dst_<L>
 AllowedIPs   (import)      (ingress)                 (ingress), FRR lists (export)
```

The ACL no longer holds `export`: on a leaf it let the leaf's own
addresses in as sources. The two ends of a link mirror: what one end
accepts as a source is what the other end is sent routes for. The guard
table that enforces the contract, and the links it trusts, are described
in the [service page](../services/routed-fabric.md).

What may enter the contract is narrowed at its source (D75). A `node-bgp`
pool is in the `import` of its owner's link only: a member that does not
own it cannot announce it, and its WireGuard ACL does not carry it. The
fabric's own addresses are its pools and nothing else, because a pinned
loopback must lie in its pool; a member that joins changes no other
member's guard. Those pools are `unreachable` in the kernel until BGP or
a link says otherwise, so a withdrawn route fails closed instead of
following the default route.

Two consequences:

- **No fabric link carries outside sources.** There is no 0/0 ACL on
  any link. Outside traffic for a cluster's public addresses arrives on
  an edge border's uplink and reaches a node over an edge tunnel, which
  is no fabric link (D82, [`edge`](../services/edge.md)).
- **Replies leave where the request came in.** An edge backend sends a
  reply from an entry address back to the entry's holder by a policy
  table of the `edge` service, never by the fabric.

Transport correctness is per adjacency (D51): every pair of endpoints must
have at least one actually reachable side — private endpoints are fine when
they are reachable. Every link keeps a 25-second keepalive;
NAT/outbound-only leaves omit an endpoint and dial reachable spines. MTU
derives from the underlay link export, else from the member's
`underlayMtu`, else 1500; both set and different is a build error. The
link MTU is the underlay MTU minus 80 for both underlay families (the
WireGuard overhead over IPv6; an IPv4 underlay pays 20 bytes a packet,
for one value on both ends of every link). Cilium uses the WireGuard MTU
directly (D58; no tunnel mode since D72).
Per-adjacency reachability is evaluated before peering is advertised.

## Active-active spines

Two spines give fabric participants active-active forwarding via BFD/ECMP:
both spines advertise the same prefixes, leaves install both paths, and BFD
withdraws a failed spine's paths.
Transparent active-active default gateway for ordinary non-fabric LAN
clients is **out of MVP**: it requires either client-side routing or an
L2/VRRP-like mechanism, and neither is rendered by routed-fabric (D51).

## Route consumption (member DNS is day-2)

The per-machine `access` switch governs consumption (D56): `member`
(default) provides fabric transport and automatic native pod routes on
Kubernetes nodes. `client` adds fabric-pool LoadBalancer-VIP routes only —
exact /32+/128 advertisements for Services that drew from an explicit
private pool; never pod blocks, never ClusterIP CIDRs. `admin` adds
explicit pod/ClusterIP route consumption: every advertised pod-pool
allocation block plus authorized ClusterIP CIDRs. Kubernetes nodes always
install remote pod-pool blocks and advertised VIPs regardless of `access`
— Cilium native routing delegates non-local pod traffic to the kernel FIB
(D49); ClusterIPs stay eBPF-local to each node and are never routed there.
Ordinary clients never receive pod or ClusterIP routes, and `cluster.local`
is never served to them.

Every member consumes the other members' loopbacks **by pool** (D77): a
host route (`/32`, `/128`) out of the loopback pools, not one entry per
member. So a member that joins changes its spines' rendering and nothing
on any other leaf: no FRR list, WireGuard ACL or guard set moves, and the
new member is reachable as soon as its spines are deployed. What a member
may **originate** stays exact: a spine imports from a leaf only that
leaf's own addresses. A spine could announce an unallocated loopback;
spines are trusted.

Member-facing DNS is NOT part of the MVP (D22 amended 2026-10-25): the
fabric and the bootstrap bundle render no cluster DNS zones for members,
no private DNS service, and no private/member-facing CoreDNS VIP — the
`<instance>-fabric` pool carries the pinned ClusterMesh apiserver VIP.
Mirror-Service VIPs are allocated separately and cannot share it.
Admin machines reach pod and Service IPs over their routes and resolve
cluster names day-2 through Kubernetes-side automation such as
external-dns. In-cluster DNS is unchanged — the clan CoreDNS serves
`cluster.local` inside every cluster (D46).

The private-domain zones remain the day-2 target contract only: the
instance zone `<instance>.<meta.domain>` (wildcard target is the
operator's day-2 proxy), the service zone
`<instance>.svc.<meta.domain>` with answer-name
reversal, and the pod zone (`pods insecure`, dash-form rewrites, admin
default-on). None of them is clan-rendered in the MVP.

## The native Cilium profile (D58)

As the only transport (D72), routed-fabric publishes the `node_transport`
export (schemaVersion 1): stable dual-stack node addresses, the node ASN,
the bare underlay endpoint, datapath interfaces keyed by Linux name with
MTU, and one `directRoutingDevice`. A cluster reads the export of the
instance it names in `network.fabric` (D84). The per-adjacency facts are
in `clan.networkFacts.fabric.<instance>`; there is no `routed_fabric`
export.
`cilium.helmValues` may name only the per-cluster keys (D95) and cannot
contradict the derived devices, `directRoutingDevice`, MTU, or exposure. See
[Networking](networking.md) for the transport seam and
[Multi-cluster](multi-cluster.md) for what the mesh requires.

## Relationship to netif and alternatives

`routed-fabric` consumes `peer` endpoint exports from `netif` (or another
underlay service) and owns **fabric policy routing** — never netif.
The official `mycelium`, `yggdrasil`, and `wireguard` meshes are
**alternative overlays, not underlays**: they cannot provide the routed,
filtered, ACL'd transit the fabric needs. The useful seam for any transport
is the standard `peer` export set; that is what alternative overlays would
have to speak.

## Inventory example

```nix
inventory.instances.fabric = {
  module.input = "clanServices";
  module.name = "routed-fabric";
  # no instance-level topology settings: the graph is derived from the
  # spine role plus each leaf's optional explicit spine subset
  roles = {
    # every spine pair is automatically adjacent
    spine.machines.hel-spine-1.settings = {
      endpointSources = [
        { service = "netif"; instance = "uplink-a"; }
      ];
    };
    # the canonical kamrui-h1 dual-shape: a single-node k3s cluster holding
    # the SPINE topology role with access = "admin"
    spine.machines.kamrui-h1.settings = {
      access = "admin";
      endpointSources = [
        { service = "netif"; instance = "home-net"; }
      ];
    };
    # NAT site, client access: no reachable public endpoint; dials the
    # spines (default: all spines — no explicit subset needed)
    leaf.machines.site-b-client.settings.access = "client";
  };
};
```

The graph derives symmetrically: the two spines (`hel-spine-1` and
`kamrui-h1`) are automatically adjacent, and every leaf attaches to both
spines by default. A leaf with an explicit
`settings.spines = [ "hel-spine-1" ];` narrows its adjacency to that
subset. There are no mutual lists — a spine never lists the other spines,
and leaves do not make spines reachable by naming them in two places. Every
leaf needs at least one reachable spine; two spines are the HA default,
more an explicit tradeoff. The switches compose orthogonally:
`kamrui-h1` is the canonical dual-shape — a single-node k3s cluster that
holds the `spine` topology role with `access = "admin"`. Public
addresses are entries of the `edge` service, declared there.

Clusters reference the fabric through `network.fabric`; see
[Multi-cluster](multi-cluster.md) for the `mesh.peers` selective-peering
shape and the three-graph model.

## Acceptance

Evaluation must prove deterministic names and transfer prefixes, one peer
per interface, AllowedIP/filter equivalence including transit prefixes,
access policy, self-exclusion, spine reachability (≥1 reachable
spine per leaf), NAT viability through spines, leaf-non-transit filtering,
and collision detection.

Hermetic VMs prove real handshakes, FRR sessions and BFD on both sides,
RIB-to-FIB installation, spine readvertisement, native pod round trips,
shared-VIP dual-stack ECMP and withdrawal across two spines,
**spine/leaf HA ECMP failure and restore**, **FRR reload/restart with a
stable RIB/FIB**, node-bgp owner-only advertisement, client VIP-only
isolation, admin pod/Service route access, no member-facing cluster DNS in
the MVP, and spine/access orthogonality.
The IfState base also proves live convergence without reboot (D61).
