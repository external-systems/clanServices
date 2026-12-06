# routed-fabric

Routed, dual-stack host networking with one WireGuard interface per
fabric adjacency and one FRR routing stack per machine. Spines forward
and readvertise; leaves do not provide transit. Orthogonal `access`
controls route consumption. The fabric carries inside traffic only:
outside traffic for a cluster's public addresses enters by the `edge`
service (D82).

This service is the **only Cilium transport** (D58, D72): a cluster names
the instance in `network.fabric`, and Cilium routes natively through the
node-local FRR. Native-mode Cilium MTU = the minimum interface
MTU.

Status: the `leaf`/`spine` contract (D59) is built and proven —
`roles.leaf`/`roles.spine`, the symmetric derived graph (automatic
spine↔spine pairs, default all-spine leaf attachment, explicit
`settings.spines` subset), and `networkFacts`
schemaVersion 1. IfState owns the loopback, per-adjacency WireGuard
links, static policy routes/rules, and forwarding sysctls; FRR/Zebra owns
dynamic routes. The suite `routed-fabric` (two spines, three leaves)
proves transport, RIB/FIB, MTU, spine HA failure/restore, per-flow
ECMP, the hop bound and the drain; `hostile-fabric` proves the guard
and fail closed.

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

No option adds a prefix to one adjacency (DP-F9): a link contract is the
routes of its two ends. There is no border, no upstream BGP session and
no transit tunnel (D82): a public address is an `edge` entry
(`services/edge`), and a pool with `public = true` is no fabric space.

`settings.site` is unset by default. Two members that name the same site
get the `site` timer profile (BFD 300 ms x3); every other pair gets `wan`
(BFD 1000 ms x5 plus BGP 10/30 seconds). Set it only on machines that
share a LAN or a data centre.
There is no override: the two ends always agree.
No session uses DelayOpen (FRR 10.7.1 aborts with it). Every session has
a hard prefix limit per family: a neighbour past it is torn down alone
and returns after five minutes (a fabric session counts 1024
LoadBalancer addresses per family when a cluster rides it; the Cilium session
allows 4096). `fabric-drain` moves traffic away before FRR stops
(`fabric-drain on|off|status`); a deploy that changes the unit does not
drain. `settings.drained = true` keeps a member drained across reloads,
deploys and restarts (rendered into `frr.conf`). ECMP hashes per flow
(L4) on every member, as wide as FRR's default (64). `settings.underlayMtu`
gives the underlay MTU of a member that no netif export describes. Sessions use BGP graceful restart (60
seconds on the fabric, 300 for Cilium, D80): a restart of bgpd or of the Cilium
agent keeps the routes, and BFD still drops a dead peer at once. A restart
of all of FRR may look like a dead node (bfdd stops too; a race); a
deploy only reloads FRR.
A leaf tags what it learns `no-export`. Plain `bfd` accompanies each profile, site defaults stay
implicit, and `use-underlays-nexthop-weight` is explicit; unchanged reloads
have an empty dry-run diff and preserve peer uptimes and the immediate RIB.
BGP/BFD answer a link's peer address only, never globally. The fabric links are never trusted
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
Member-uniform `loopback4Pool` and `loopback6Pool` settings override the
loopback defaults. The transfer pool and the port range are fixed (D84);
every adjacency port is allocated, never pinned. Explicit `ipv4` and
`ipv6` win over vars. A pinned `ipv4` lies in `loopback4Pool`; a pinned
`ipv6` lies in `loopback6Pool` (the generated ULA cannot be known in
advance, so pinning IPv6 needs that setting).

Eval rejects missing or duplicate allocations and pool collisions with a
targeted `clan vars generate <machine> --generator <generator> --regenerate`
or settings remedy. A machine rename is a new clan identity: generate new vars
for the new name. There is no migration shim and no renumbering of other
members. Remove orphaned shared adjacency vars only after confirming that the
pair is absent from inventory; see the service documentation for the cleanup
command.

## Exports

Per machine: `peer.hosts` (stable dual-stack fabric addresses) and
`node_transport` (schemaVersion 1, D58): stable addresses, the node ASN,
the bare underlay endpoint, `access`, datapath interfaces keyed by actual
Linux interface name, each with its MTU, exactly one
`directRoutingDevice`, and the fabric's pools as `insideRanges`. The
per-adjacency facts (interface, transfer prefixes, MTU, port, endpoint,
AllowedIPs) are in `clan.networkFacts.fabric.<instance>`. No secrets are
exported.

The same generation command creates one WireGuard key pair per link end
and one preshared key per link (D77), so one link's keys rotate alone. Public keys and
allocations are non-secret and are not deployed; private keys deploy only
to their owner, a preshared key only to the link's two ends.

## Tests

```console
vm-test routed-fabric --remote --quiet   # hermetic VM suite on euc-hel-0
vm-test hostile-fabric --remote --quiet  # a hostile actor against the guard, and fail closed
nix build .#checks.x86_64-linux.coverage
```

## Modes

On a machine with network modes (the `modes` service), the per-machine
setting `modes = [ "developer" ]` limits this instance to those modes.
In the others the machine has none of its units, links, firewall rules
or sysctls; its secrets, exports and facts stay. Empty means every mode.
The service needs IfState, so a machine with a NetworkManager mode must
name the modes. A leaf may be limited to some modes. A spine must stay in every mode: other machines route through them.
(`specs/netif.md` N4.)
