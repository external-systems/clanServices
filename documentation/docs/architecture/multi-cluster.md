# Multi-cluster

Several clusters of one clan live on one tailnet. Each is its own trust
zone: its own servers, its own pools, its own rules in the tailnet's
policy.

**No two clusters are linked today.** Cilium ClusterMesh is rendered and
each cluster is ready for it, but no suite has proven its pod traffic over
the tailnet (`specs/tailnet-services.md` §7). The fabric that carried a
mesh before is gone (D300).

## What is fixed already

- **Pod and Service blocks are unique.** They come from `cilium.id`, or
  are written down; a fleet check refuses an overlap.
- **Cluster names, ids and ASNs are unique**: fleet checks too.
- **A machine is in at most one cluster** (D16), across `k3s` and `rke2`.
- **Two clusters reach nothing of each other.** The tailnet's policy names
  each cluster's tags for its own machines only.
- **A public pool has one owner** and needs an entry that names its
  cluster (`edge`). One entry serves one cluster.

A fleet gets these checks with `inputs.clanServices.flakeModules.default`
([Clan repos](../guides/clan-repos.md)). A clan without flake-parts sets
`clan.imports = [inputs.clanServices.lib.fleetChecksModule]` and
`clan.exportInterfaces = inputs.clanServices.lib.exportInterfaces`.

## What is ready for a mesh

Every cluster runs the clustermesh-apiserver from its first boot, with an
empty list of peers.

| Setting | What it does |
| --- | --- |
| `mesh.peers` | The clusters this one links to, by name. Both sides name each other; A and C do not meet through B |
| `mesh.placement` | Which nodes run the apiserver: `voters` (the servers, the default), `workers`, `all`, `labels` |
| `mesh.replicas` | null: three, or as many as there are nodes for it |

- It is reached at one internal address (D60, D83): host offset 79
  (`0x79`) in the IPv4 block of the pool `<cluster>-fabric`. IPv4 only:
  the apiserver's etcd listens on nothing else.
- Identity is mutual TLS: a CA of the clan
  (`kube-clustermesh-ca-<group>`) and a certificate per cluster, from clan
  vars.
- Global Services are an opt-in per Service. MCS-API is off.

## No control cluster

Every cluster stands alone (D43). Cilium and the guards are owned by Nix
on each. Mirror Services for the API (D30) and a read-only credential that
cannot read Secrets (D38) are planned.

## The `kube_cluster` export

Both services publish it on every member, with the same content. It
carries only what a consumer reads (D84):

- `schemaVersion`, `name` (the instance) and the resolved `ciliumId`;
- `network`: the pod and Service CIDRs, the size of a node's pod block,
  the native-routing CIDRs;
- `pools.<name>`: `blocks`, `public`, `delivery`;
- `mesh`: the peers, `maxConnectedClusters` and the internal address;
- `bgp.ciliumAsn` and the blocks of `<cluster>-fabric`.

No secret is in an export. Each service also publishes
`clan.networkFacts` per node ([Network diagrams](network-diagrams.md)).
