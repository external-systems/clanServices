# routed-fabric

Routed, dual-stack host networking with one WireGuard interface per
fabric adjacency and one FRR routing stack per machine. Spines forward
and readvertise; leaves do not provide transit. Orthogonal `access`
controls route consumption and optional `border` configuration controls
external transit.

This service is the **native Cilium transport** (D58): Cilium native
routing, `local-router` route exchange (daemon-neutral — never
`local-frr`/`local-bgp`), and the `internalLoadBalancer` + `nodePort`
exposure capabilities. Native-mode Cilium MTU = the minimum interface
MTU.

Status: the `leaf`/`spine` contract (D59) is built and proven —
`roles.leaf`/`roles.spine`, the symmetric derived graph (automatic
spine↔spine pairs, default all-spine leaf attachment, explicit
`settings.spines` subset), and `routed_fabric`/`networkFacts`
schemaVersion 1. IfState owns the loopback, per-adjacency WireGuard
links, static policy routes/rules, and forwarding sysctls; FRR/Zebra owns
dynamic routes. The suite `routed-fabric` (two spines, three leaves)
proves transport, RIB/FIB, MTU, and spine HA failure/restore;
`hostile-fabric`, `routed-fabric-transit` and `routed-fabric-fail-closed`
prove the guard, the transit tunnels and fail closed.

## Inventory

```nix
inventory.instances.fabric = {
  module.input = "clanServices";
  module.name = "routed-fabric";
  roles.spine.machines.spine-a.settings.endpoint = "203.0.113.10";  # an IP literal; a hostname fails evaluation
  roles.leaf.machines.node-a.settings = {
    spines = [ "spine-a" ];  # explicit subset; default = every spine
    access = "admin";
  };
};
```

Spines are declared directly; every unordered spine pair is adjacent
automatically (symmetric graph derivation — no mutual lists). Every leaf
attaches every spine by default; a leaf may declare an explicit `spines`
subset (an explicit single-homed leaf proves spine↔spine
readvertisement). Two spines are the HA profile; there is no arbitrary
maximum. `access = member|client|admin` is orthogonal membership, not
topology. Kubernetes machines consume their cluster's pod and VIP routes
regardless of `access` on this native transport; ordinary clients
receive only fabric pool VIP routes and admins additionally receive pod
and ClusterIP routes. The spine enforces it: a member reaches only what it
is sent routes for. A `node-bgp` pool is originated by its owner only.
No member-facing DNS service is rendered.

`border.ownedPrefixes` with `border.upstreamPeers` (BGP sessions) or
`border.transit` (tunnels) brings outside traffic to a border,
independently of spine membership. Owned prefixes end on the border;
nothing originates them into the fabric. They are no shorter than /8 or
/16 and overlap neither the fabric's pools nor a cluster's pod or Service
CIDRs. No option adds a prefix to one adjacency (DP-F9): a link
contract is the routes of its two ends.

A transit tunnel (`border.transit.<upstream> = {}`, D77) is its own
WireGuard link between the border (the owner) and the member with the
public path (the upstream end), beside any fabric adjacency of the two.
It is outside the fabric: no BGP, no transfer prefix, never trusted. The
upstream end is derived: it routes the owned prefixes into the tunnel,
its WireGuard accepts only owned sources, its guard keeps the fabric's,
the clusters' and the owned prefixes out of the tunnel as sources, and it
forwards. On the owner the tunnel reaches owned prefixes only, and with
`return = true` (default) replies from an owned prefix leave by the tunnel
(a policy table; `table` and `priority` pin it; reserved kernel/Cilium
tables, netif collisions and priorities at or above 32766 are rejected).
TCP's MSS is clamped to the tunnel on both ends.

`settings.site` is unset by default. Two members that name the same site
get the `site` timer profile (BFD 300 ms x3); every other pair gets `wan`
(BFD 1000 ms x5 plus BGP 10/30 seconds). Set it only on machines that
share a LAN or a data centre.
`adjacencies.<remote>.timerProfile` overrides the default symmetrically.
Upstreams use `wan`. No session uses DelayOpen (FRR 10.7.1 aborts with it). Every session has
a hard prefix limit per family: a neighbour past it is torn down alone
and returns after five minutes (`maxServiceRoutes` sizes a fabric
session for a cluster's LoadBalancer addresses; the Cilium session
allows 4096). `fabric-drain` moves traffic away before FRR stops
(`fabric-drain on|off|status`). Sessions use BGP graceful restart (60
seconds on the fabric, 300 for Cilium, D80): a restart of bgpd or of the Cilium
agent keeps the routes, and BFD still drops a dead peer at once. A restart
of all of FRR may look like a dead node (bfdd stops too; a race); a
deploy only reloads FRR.
A leaf tags what it learns `no-export`. Plain `bfd` accompanies each profile, site defaults stay
implicit, and `use-underlays-nexthop-weight` is explicit; unchanged reloads
have an empty dry-run diff and preserve peer uptimes and the immediate RIB.
BGP/BFD answer a link's peer address only, and declared literal upstream
source addresses, never globally. The fabric links are never trusted
interfaces. Every member carries one guard table: a link carries only its
contract, a fabric address never leaves by another link, and the fabric's
pools are `unreachable` routes until BGP says otherwise. FRR waits for the
guard. Fabric links take no redirect, source route or router
advertisement, and members answer ARP only for a link's own addresses. Endpoints must be IP literals: a side whose
address changes sets `endpoint = null` and dials out. All WireGuard listen
ports are unique and reserved in `net.ipv4.ip_local_reserved_ports`;
additional ports or ranges merge through `clanServices.networking.reservedPorts`.

## Allocation

Run `clan vars generate <machine>` after changing machines or adjacencies and
before evaluation. Public non-deployed vars allocate loopback IPv4/IPv6,
node ASNs, and each adjacency's port and transfer prefixes. Defaults are
`198.18.0.0/17` for loopbacks, `198.19.0.0/16` for transfers, a random RFC
4193 ULA /48, and ports 10000–29999. Separate shared `loopback4-pool` and
`transfer4-pool` generators each record one `pool` file. Independent
`node4`/`node6` and adjacency `port`/`transfer4`/`transfer6` generators depend
only on their own pool, the ULA, or the port range from which each value is
cut; the ASN is independent too. Thus an IPv4 pool, port range, or ULA edit
cannot re-roll unrelated values.
Member-uniform `loopback4Pool`, `transfer4Pool`, `loopback6Pool` and
`portRange` settings override those defaults; custom port ranges avoid
reserved ports and Kubernetes NodePorts. Explicit `ipv4`, `ipv6`, and
per-adjacency `port` settings win over vars. `settings.port` (default
51820) is only published as the base port in `node_transport`; no link
listens on it. A pinned `ipv4` lies in
`loopback4Pool`; a pinned `ipv6` lies in `loopback6Pool` (the generated
ULA cannot be known in advance, so pinning IPv6 needs that setting).

Eval rejects missing or duplicate allocations and pool collisions with a
targeted `clan vars generate <machine> --generator <generator> --regenerate`
or settings remedy. A machine rename is a new clan identity: generate new vars
for the new name. There is no migration shim and no renumbering of other
members. Remove orphaned shared adjacency vars only after confirming that the
pair is absent from inventory; see the service documentation for the cleanup
command.

## Exports

Per machine: `peer.hosts` (stable dual-stack fabric addresses),
`node_transport` (schemaVersion 1, D58 — native/local-router with
`service`/`instance` identity, `internalLoadBalancer` + `nodePort`; datapath interfaces keyed by actual
Linux interface name, each with its MTU; exactly one
`directRoutingDevice`), and `routed_fabric` (schemaVersion 1, D59 —
per-node ASN, stable addresses, leaf/spine topology, access, border
facts, loopback, per-adjacency interface/transfer-prefix/MTU/port/
endpoint/AllowedIPs facts). No secrets are exported.

The same generation command creates one WireGuard key pair per link end
and one preshared key per link (D77), for fabric adjacencies and transit
tunnels alike, so one link's keys rotate alone. Public keys and
allocations are non-secret and are not deployed; private keys deploy only
to their owner, a preshared key only to the link's two ends.

## Tests

```console
vm-test routed-fabric --remote --quiet   # hermetic VM suite on euc-hel-0
vm-test hostile-fabric --remote --quiet  # a hostile actor against the guard
vm-test routed-fabric-transit --remote --quiet
vm-test routed-fabric-fail-closed --remote --quiet
nix build .#checks.x86_64-linux.coverage
```

## Modes

On a machine with network modes (the `modes` service), the per-machine
setting `modes = [ "developer" ]` limits this instance to those modes.
In the others the machine has none of its units, links, firewall rules
or sysctls; its secrets, exports and facts stay. Empty means every mode.
The service needs IfState, so a machine with a NetworkManager mode must
name the modes. A leaf may be limited to some modes. A spine and a border must stay in every mode: other machines route through them.
(`specs/netif.md` N4.)
