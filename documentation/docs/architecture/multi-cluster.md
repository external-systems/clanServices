# Multi-cluster

Clusters in the same fabric form one Cilium ClusterMesh automatically —
mixed distros included, and **full mesh by default**: add a cluster instance
to the fabric and peering is rendered from exports; no CLI steps. Explicit
**selective peers** (`mesh.peers`) narrow who peers with whom (D54).

## Three graphs

Three graphs stay separate (D54):

1. the **`netif` underlay graph** — physical/logical links, addresses, and
   gateways;
2. the **routed-fabric reachability graph** — adjacencies, eBGP sessions,
   and which prefixes may transit where;
3. the **ClusterMesh state graph** — which clusters actually peer.

State is **non-transitive**: cluster A peering with B, and B with C, does
not give A any C state or route policy. ClusterMesh peering also **bounds
the automatic cross-cluster pod/Service route policy** the fabric renders —
unpeered leaf clusters get no automatic cross-cluster pod or Service routes.
Spine transit is the deliberate, eval-visible routed-only exception: a spine
carries the union its attached leaves consume, even when a cluster on that
spine does not peer with the route's origin. One kernel FIB cannot both
withhold that route locally and forward it, so route-isolation proofs use
non-transit leaves; ClusterMesh/global-Service isolation applies on every
node. For hard trust isolation, use separate routed-fabric instances
(separate trust domains), not peering tricks.

## Mesh groups and trust domains

**One fabric = one mesh group** (D54, D84). A cluster names its
routed-fabric instance in `settings.network.fabric`. The clusters that
name one instance are one mesh group: one trust domain. There is no
separate group option, so full peering and the fabric's route bounds
always agree. Clusters on different fabric instances never mesh: that is
the trust-domain boundary. Planned control domains (D43) also stay
inside one fabric. Mesh is not a control domain: standalone clusters
can be full mesh members with no hub.

A cluster reads only the `node_transport` export of its fabric instance
(schemaVersion 1): stable dual-stack node addresses, the bare underlay
endpoint, the node ASN, every datapath interface keyed by its Linux name
with its MTU, and one `directRoutingDevice`. Cross-cluster traffic uses
the fabric's per-adjacency WireGuard links and FRR routes.

Every cluster on one fabric uses the same `maxConnectedClusters`;
routing is always native (D72).

Cilium dials the node-local FRR with the fabric's node ASN (the
`routed-fabric-<inst>-asn` allocation). There is no host-ASN option
(D84). Only the Cilium-side ASN is hashed from the instance name; pin
`bgp.ciliumASN` to escape a fleet collision. If an allocated node ASN
equals the Cilium ASN, pin `bgp.ciliumASN` or regenerate the fabric's
`-asn` generator.

Native members keep non-overlapping pod CIDRs: the dual-stack
native-routing CIDRs cover every pod CIDR of a peered cluster, and FRR
must install cross-cluster pod routes before ClusterMesh is ready.

Every cluster runs clustermesh-apiserver and mesh certificates from
first boot (a singleton's peer list is simply empty). Peering is
rendered into `clustermesh.config.clusters` from exports.

## ClusterMesh apiserver placement and exposure (D60)

The ClusterMesh apiserver is exposed with `externalTrafficPolicy: Local`
for the internal VIP — ETP Local everywhere. ClientIP session
affinity is useful, but **mTLS is identity**: source preservation is not
required for identity.

**Placement selectors** choose which nodes run the apiserver: `voters`
(default — server-role nodes), `workers` (agents), `all`, or `labels`.
Labels may be only clan-declared/generated labels; a selector matching zero
nodes is an eval error.

There is one exposure (D83): the internal LoadBalancer VIP. The
inventory surface is: `mesh.peers`, `mesh.placement` (default `voters`;
`workers`/`all`/`labels`), `mesh.placementLabels` and `mesh.replicas`
(null defaults to `min(3, eligible)`). `node-port` and a cloud's load
balancer (`external-load-balancer`) were removed: ClusterMesh is reached
on a private fabric address only.

- **The internal VIP** — ONE pinned IPv4 literal VIP from the
  existing D10 `<instance>-fabric` private pool,
  `loadBalancerClass: io.cilium/bgp-control-plane`; remote clusters connect
  to the pinned VIP; no DNS is required; existing private-pool names are
  unchanged. The VIP is **locked deterministically at host offset 79
  decimal / `0x79`** inside the pool's IPv4 `/24` block
  (analogous to the prior offset-`0x53` convention), rendered as a literal
  IPv4 address through an explicit `lbipam.cilium.io/ips`
  projection, pool-contained and collision-checked against every other
  pinned clan VIP. Control-plane exposure is **IPv4-only** on the
  validated Cilium 1.20.3 profile — the pinned chart's
  clustermesh-apiserver Deployment embeds etcd with
  `--listen-client-urls=https://0.0.0.0:2379` and the template has no
  dual-stack listener knob — so there is no ClusterMesh IPv6 VIP and no
  `RequireDualStack` advertisement; the ClusterMesh data plane stays
  dual-stack. Replica count
  is independent of placement: default `min(3, eligible)`, user-configurable
  positive ≤ eligible, with required anti-affinity; the stable VIP means no
  per-node endpoint publication; same rolling update.

DNS is supported by Cilium for LoadBalancer Services; external-dns remains
day-2 only. Consumers are mesh members, so the control plane takes the
fewest dependencies.

Mesh identity comes from a shared `kube-clustermesh-ca-<group>` vars
generator (the group derived from the fabric) with per-cluster dependent
cert generators. SANs include every published IPv4/DNS endpoint; a
membership or peering change reissues certificates before the new
endpoint set is advertised. CA and cert material never appear in exports,
Helm values, or the Nix store. CA rotation is a separate two-phase bundle
design — blind regeneration is unsupported.

## The control domain (planned)

!!! warning "Status: planned (D30, D38, D43)"
    Decided, not built, and not part of the data plane contract.

One GitOps hub would manage several spoke clusters: an API mirror Service
per spoke (D30), a `gitops-hub` identity per spoke (D43) and a read-only
credential that cannot read Secrets (D38). Today every cluster is
`standalone`. The decisions are in `specs/decisions.md`.

## Global Services

ClusterMesh global Services are opt-in per Service; nothing becomes global
implicitly. The planned mirror Services above would be clan-rendered
globals. MCS-API is off.

## The `kube_cluster` export

Both distro services publish a `kube_cluster` export on every member
machine (identical content). It carries only what a consumer reads
(D84):

- `schemaVersion` — **1**; a breaking change bumps it, with no shims;
- `name` (= instance name) and the resolved `ciliumId`;
- `network.{podCIDRv4,podCIDRv6,serviceCIDRv4,serviceCIDRv6}` and
  `podMaskSizeV4/V6`;
- `network.fabric` — the routed-fabric instance name (the mesh group);
- `mesh.peers` — the selective peers, or null for full peering;
  symmetry (A lists B iff B lists A) is fleet-asserted;
- `mesh.maxConnectedClusters`;
- `mesh.exposure.vip4` — the internal VIP peers dial at
  `https://<vip4>:2379` (D60, D83);
- `members.<machine>.ipv4` — the node addresses a peer's front admits;
- `pools.<name>` — `blocks`, `public`, `delivery`, `owner`, for
  routed-fabric;
- `bgp.ciliumAsn` and `fabric.{ipv4Block,ipv6Block}`.
- `network.nativeRoutingCIDRv4/v6`: equal on every cluster of one fabric.

The fleet checks (duplicate cluster names, ids and Cilium ASNs,
symmetric same-fabric `mesh.peers`, same-fabric CIDR overlap, a node in
two clusters across rke2 and k3s, mixed `maxConnectedClusters`, mesh VIP
collisions) are computed from exports by the shared library's
fleet-checks module. Wire it into a consumer clan with
`clan.imports = [ <kube-cluster fleetChecksModule> ]` (this flake's own
clan and the eval-test clans already do). No secrets ever appear in
exports. Each owning service also publishes per-node
`clan.networkFacts` (D57), which consumer-owned diagram tooling reads;
see [Network diagrams](network-diagrams.md).

## Inventory example

The cluster option stays `network.fabric`; `mesh.*` below is the normalized
ClusterMesh surface. Every cluster references its fabric; selective peers
are explicit and symmetric. This gives A↔B and B↔C **without** A↔C —
peering state is non-transitive:

```nix
inventory.instances = {
  fabric = {
    module.input = "clanServices";
    module.name = "routed-fabric";
    # ... derived spine/leaf topology: spine role + optional per-leaf
    #     spine subsets, the access switch (see Routed fabric)
  };

  cluster-a = {
    module.input = "clanServices";
    module.name = "k3s";
    roles.server.machines.hel-a-1 = { };
    settings = {
      network.fabric = "fabric";
      mesh.peers = [ "cluster-b" ];        # selective: no cluster-c peering
      mesh.placement = "voters";           # default; or workers | all | labels
    };
  };
  cluster-b = {
    module.input = "clanServices";
    module.name = "rke2";
    settings = {
      network.fabric = "fabric";
      mesh.peers = [ "cluster-a" "cluster-c" ];   # symmetry is eval-asserted
      mesh.placement = "labels";
      mesh.placementLabels = { region = "hel" };  # clan-declared only
      # mesh.replicas = 2;                 # default min(3, eligible)
    };
  };
  cluster-c = {
    module.input = "clanServices";
    module.name = "k3s";
    settings = {
      network.fabric = "fabric";
      mesh.peers = [ "cluster-b" ];        # symmetric with B; no A↔C state
    };
  };
};
```

Omitting `mesh.peers` on every cluster in a fabric means full mesh. A
cluster in a different routed-fabric instance is a different trust domain
and never peers, whatever the lists say.
