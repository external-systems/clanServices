# Services

The public clanServices in this flake. Cluster services (`rke2`, `k3s`, and
the reserved `kubernetes`) are thin distro layers over the private shared
library; host-network services own the inventory-facing data plane. The
generic `node_transport` export feeds both distros, fabric topology is
`leaf`/`spine`, and ClusterMesh has explicit placement/exposure profiles.
IfState 2.5.x is the exclusive static networking renderer.

| Service | Kind | Status |
| --- | --- | --- |
| [rke2](rke2.md) | cluster distro | proven: bootstrap and the native data plane (`rke2-single`, `-join`, `-ha`, `-data-plane`, `-hostile`, `-clustermesh-selective`) |
| [k3s](k3s.md) | cluster distro | proven: the same suites as `k3s-*` |
| [kubernetes](kubernetes.md) | cluster distro (upstream kubeadm) | planned (D23): specified, not built |
| [netif](netif.md) | host links and static routes | proven: live apply, DHCP and RA, the transaction and its rollback (`netif`, `netif-dhcp`, `netif-guard`, `netif-transaction`, `netif-hostile`) |
| [modes](../netif/modes.md) | network modes per machine | proven (`netif-modes`) |
| [routed-fabric](routed-fabric.md) | flat-L3 WireGuard and FRR fabric | proven: transport, spine HA, the guard (`routed-fabric`, `hostile-fabric`) |
| [site](site.md) | a site: machines that reach each other without a tunnel; a cluster's transport without a fabric | the kinds `lan` and `hcloud` proven with k3s (`k3s-native-lan`, `k3s-native-hcloud`: a stand-in provider); the gateway planned |
| [router](../gateway/router.md) | home and on-prem router | proven (`router`, `router-kube`) |
| [edge](edge.md) | edge ECMP: public entry addresses spread over the backends | built (part 2, slice 8); suites `k3s-edge`, `rke2-edge` |
| [floating-ip](floating-ip.md) | moves a provider's floating address to a healthy edge border | built (part 2, slice 9); suite `floating-ip`, `checks.floating-ip-contract` |
| ingress | the public front door on entry machines: Traefik and CrowdSec as host services, with or without Kubernetes | in development (D182 to D214): host services with no cluster; [`specs/ingress.md`](https://github.com/external-systems/clanServices/blob/main/specs/ingress.md) |
| [monitoring](monitoring.md) | Prometheus, Alertmanager and Grafana on a fabric member; node exporters; pods push | built (part 2, slice 11); suite `monitoring` |
| [host-tuning](host-tuning.md) | fleet utility (host networking tuning) | sysctls, preemption, IRQs, governor, per-link RPS, GRO, rings and CAKE; refuses what would touch the Cilium datapath (DP-H4); VM suite `host-tuning` |
| [headscale](headscale.md) | host service (self-hosted Tailscale) | Headscale with its own TLS, clients, subnet routers into guard groups; VM suite `headscale` (D102); the CI tag (D121) |
| [wireguard-mesh](wireguard-mesh.md) | host service (WireGuard between places) | hubs and peers, the backends of an `ingress` over it; VM suite `wireguard-mesh` (D226) |
| [attic](attic.md) | host service (Nix binary cache) | atticd on the tailnet only, caches `public` and `private` signed with clan-var keys, tokens for CI, clients that pull; VM suite `attic` (D122) |
| [mdmesh](mdmesh.md) | host service (Android device manager) | MDMesh's containers behind an `ingress` instance, for tests and demos, no backups; VM suite `mdmesh` (D212) |
| [remote-builder](remote-builder.md) | fleet utility (nix builds over ssh-ng) | an own sshd per instance, untrusted by default; VM suite `remote-builder`; outside the cluster contracts (D65) |

Every setting of every role, as a table per service: [Options](../reference/options/index.md).
The tables are generated from the option declarations (`nix run .#options-docs`)
and `checks.options-docs` keeps them current.

Native routing is the only data plane (D72): on `routed-fabric`, or
on a `site`, where pods are routed on the site's own network (D162).
There is no Cilium tunnel mode, and no cluster runs over
`wireguard-mesh`.

## How the cluster services share code

Distro-specific behavior — bootstrap, TLS directory layout, join semantics —
lives in the thin `rke2` and `k3s` services. Everything shared (interfaces,
renderers, vars generators, assertions) lives once in the private shared
library `lib/kube-cluster/`. A fix in shared behavior lands once, not twice.

The cluster services deliver the Bootstrap and Data-plane contracts and
nothing else in-cluster: one kubenix-rendered bootstrap bundle applied at boot and on each
deploy that changes it via server-side apply. The base is minimal and the same on every distro: no packaged add-on
runs, and no option turns one back on (DP-K15). Both
distros consume **only** the generic `node_transport` export for transport —
never branching on service names (D58).

A machine belongs to at most one cluster instance and **at most one**
routed-fabric instance (D53); multiple routed-fabric instances segment
trust domains, one membership per host. Global units, generators, and
interfaces are instance-namespaced; one integrated FRR configuration owns
routing on each host.
