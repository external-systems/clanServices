# `lib/kube-cluster` — shared cluster rendering library

This is a **private implementation library** for the public `rke2` and `k3s`
clan services. It is not a clan service and is not registered in
`clan.modules`. `service.nix` is the one implementation of both services
(K13); `services/{k3s,rke2}/default.nix` only pass it a distro record.

The design is in [`specs/kube.md`](../../specs/kube.md); every promise about
packets is a clause of
[`specs/data-plane-contract.md`](../../specs/data-plane-contract.md).

```nix
kube = import ../../lib/kube-cluster { inherit lib; };
```

## Scope

- Bootstrap and data plane only. Day-2 software (an in-cluster proxy, cert-manager,
  Sealed Secrets, storage, GitOps controllers) is never rendered here.
- A cluster rides one routed-fabric instance, named in `network.fabric`
  (D76, D84). Every member's node addresses, links, MTU and node ASN come
  from that instance's `node_transport` export (`transport.nix`).
  Routing is always native through the node-local FRR (D72).
- The Cilium profile (devices, MTU) derives from the transport; admin
  `cilium.helmValues` cannot set tunnel mode or contradict it.
- `fabric.nix`, `frr.nix`, `cidr.nix` and `network-facts.nix` are shared
  with routed-fabric and other services, imported directly; they are not
  in the `default.nix` attribute set.
- Distro-specific config (rke2 `config.yaml` vs k3s keys, units, airgap
  tarballs) stays in the thin distro services.

## API (`default.nix { lib }`)

| Attribute | Purpose |
|---|---|
| `interfaces.cluster`, `interfaces.node` | The shared role-level and per-machine option modules. |
| `hashCiliumId` / `resolveCiliumId` | sha256 of the instance name → 1–127; an explicit `cilium.id` wins. |
| `resolveDataPlane` | One seam for the bundle, the assertions and the export: the Cilium ASN, the fabric pool, the shared-bgp pool names, the `mkBundle` `bgp` arguments and the export facts. The BGP plane is always on (D83). |
| `bgp.hashBgpAsns` / `bgp.resolveBgpAsns` | The Cilium-side ASN: hashed from the instance name into RFC 6996, or the `bgp.ciliumASN` pin. The node side is always the fabric's node ASN (D84). |
| `bgp.mkFabricPool` / `bgp.fabricBlocks` / `bgp.fabricPoolName` | The private fabric pool `<instance>-fabric` (D10): `172.16.<id>.0/24` + `fd11:<id>::/64`. The ClusterMesh VIP is IPv4 host offset 79 (D60). |
| `bgp.mkBgpResources` | The Cilium BGP v2 resources: one cluster config and one `::1` peer per node, the advertisements (D13 opt-ins). |
| `transport.resolve` | Validates one member's `node_transport` export and derives the Cilium facts (interfaces, MTU, direct-routing device). |
| `mesh` | ClusterMesh placement, the internal VIP, peers, cert SANs and the secrets (D60, D83). |
| `devices` | The default-route link and a router's WAN in Cilium `devices` (D71). |
| `hostServices` | The `host_service` exports of one cluster (`specs/host-services.md`). |
| `render.mkCiliumValues` / `render.resolveCidrs` | The Cilium profile tree; the resolved dual-stack CIDRs and the cluster DNS address. |
| `render.mkBundle` | The kubenix bootstrap bundle (D26, D40): the committed Cilium manifest (parsed by `yaml.nix`, no IFD), the pod and LB pools, the BGP resources, the clan CoreDNS (its Corefile imports nothing; `coredns.rewrites` folds into it), the guard policies; post-merge invariants are checked. |
| `render.mkGuardPolicies`, `render.guardPolicyObject` | The cluster guard policies (DP-K10). |
| `render.mkLBService` | A LoadBalancer Service: ETP Local, manifest labels, a pool by label. |
| `render.mkHaproxyConfig` | The per-node kube-apiserver load balancer (and the rke2 supervisor). |
| `render.firewallMatrix`, `render.renderFirewallMatrix` | The node firewall, one matrix by source (D76). |
| `render.mkManifestLabels`, `render.normalizeDoc` | Labels on every rendered object; document normalisation. |
| `render.resolvePools` | The declared pools plus `extraPools` (the fabric pool). No per-machine pools (DP-K21). |
| `assertions.mkClusterAssertions` | Cluster shape: one `clusterInit`, never exactly two servers, the instance name as Cilium cluster name, one resolved id, id > 127 needs explicit v4 CIDRs, CIDR pairs, pod CIDRs at least /24 and /64, every member has a fabric export, non-empty topology, settings uniform across members. |
| `assertions.mkClusterWarnings` | An even server count above two. |
| `assertions.mkPoolAssertions` | Pool block overlap (also with pod and Service CIDRs), `node-bgp` owner, a fabric IPv4 block of /25 or shorter (it holds the VIP). |
| `assertions.mkBgpAsnAssertions` | A member's fabric node ASN must differ from the Cilium ASN (eBGP, D9). |
| `flags` | The allowlisted distro flags (DP-K12). |
| `mkFleetChecks` / `fleetChecksModule` / `clustersOf` | Fleet-wide checks from the `kube_cluster` exports (`clan.checks`): duplicate names, ids and Cilium ASNs, CIDR overlap on one fabric, a node in two clusters (D16), selective peers, `maxConnectedClusters`, mesh VIP collisions. Wire in with `clan.imports = [ kube.fleetChecksModule ]`. |
| `mkBootstrapApply` | The bundle apply oneshot (D40): CRDs before CRs, bounded retry, prunes only its own labelled objects. |
| `mkClustermeshSecretsApply` | Applies the ClusterMesh secrets from clan vars (D60). |
| `mkImageDigestAliases` | Tags each preloaded image under its `name@digest` alias (airgap). |
| `vars.*` | The generators: `kube-server-token-<instance>`, `kube-agent-token-<instance>`, `kube-pki-<instance>`, `kube-haproxy-<instance>`, `kube-admin-kubeconfig-<instance>`, the mesh CA and leaf certs. |
| `nixos.*` | NixOS fragments: PKI sync, the first-server guard, drain, static policies, the state beacon, the token stamp. |

## CIDR derivation

`cilium.id` is nullable: unset, the resolved id is the first 8 hex chars
of sha256(instance name), mod 127, +1. An explicit id above 127 needs
explicit v4 CIDRs (the derived space overflows the /8).

With `network.*CIDR*` unset, the library derives from the resolved id:

- pods: `10.<2id-1>.0.0/16` + `fd10:<2id-1>::/56`
- services: `10.<2id>.0.0/16` + `fd10:<2id>::/112`
- cluster DNS: the 10th address of the service IPv4 CIDR

Clusters on one fabric therefore need distinct ids; a collision is a fleet
eval error (`mkFleetChecks`).

## Distro add-ons

Every packaged add-on of the distro is off, with no option to turn one
back on (DP-K15). servicelb stays disabled (D42). Every LoadBalancer
address comes from an LB-IPAM pool; there is no Node IPAM (DP-K21).
