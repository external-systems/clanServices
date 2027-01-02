# Services

The public clanServices in this flake. Cluster services (`rke2`, `k3s`, and
the reserved `kubernetes`) are thin distro layers over the private shared
library; host-network services own the inventory-facing data plane. The
machines of a clan reach each other over its tailnet (`headscale`).
IfState 2.5.x is the exclusive static networking renderer.

| Service | Kind | Status |
| --- | --- | --- |
| [rke2](rke2.md) | cluster distro | proven: bootstrap and the tailnet data plane (`rke2-single`, `rke2-guards`, `rke2-decider`, `rke2-tailnet-*`) |
| [k3s](k3s.md) | cluster distro | proven: the same suites as `k3s-*`, and elastic workers |
| [kubernetes](kubernetes.md) | cluster distro (upstream kubeadm) | planned (D23): specified, not built |
| [netif](netif.md) | host links and static routes | proven: live apply, DHCP and RA, the transaction and its rollback (`netif`, `netif-dhcp`, `netif-guard`, `netif-transaction`, `netif-hostile`) |
| [modes](../netif/modes.md) | network modes per machine | proven (`netif-modes`) |
| [router](../gateway/router.md) | home and on-prem router | proven (`router`) |
| [edge](edge.md) | public addresses on entry machines, spread over the nodes of a cluster | proven (`k3s-tailnet-entry`, `-entry-node`, `-entry-hostile`, `-entry-node-hostile`) |
| [floating-ip](floating-ip.md) | moves a provider's floating address to a healthy entry | proven (`k3s-tailnet-floating-ip`, `checks.floating-ip-contract`) |
| ingress | the public front door on entry machines: Traefik and CrowdSec as host services, with or without Kubernetes | in development (D182 to D214): host services with no cluster; [`specs/ingress.md`](https://github.com/external-systems/clanServices/blob/main/specs/ingress.md) |
| [monitoring](monitoring.md) | Prometheus, Alertmanager, Grafana and Loki for the whole tailnet; node exporters; pods push | proven (`monitoring-tailnet`) |
| [host-tuning](host-tuning.md) | fleet utility (host networking tuning) | sysctls, preemption, IRQs, governor, per-link RPS, GRO, rings and CAKE; refuses what would touch the Cilium datapath (DP-H4); VM suite `host-tuning` |
| [headscale](headscale.md) | host service (self-hosted Tailscale) | Headscale with its own TLS, clients, subnet routers into guard groups; VM suite `headscale` (D102); the CI tag (D121) |
| [attic](attic.md) | host service (Nix binary cache) | atticd on the tailnet only, caches `public` and `private` signed with clan-var keys, tokens for CI, clients that pull; VM suite `attic` (D122) |
| [mdmesh](mdmesh.md) | host service (Android device manager) | MDMesh's containers behind an `ingress` instance, for tests and demos, no backups; VM suite `mdmesh` (D212) |
| [odoo](odoo.md) | host service (Odoo) | any number of Odoo instances behind an `ingress` instance with CrowdSec, on this machine or over the tailnet, metrics for `monitoring`; VM suites `odoo`, `odoo-single` (D316) |
| [remote-builder](remote-builder.md) | fleet utility (nix builds over ssh-ng) | an own sshd per instance, untrusted by default; VM suite `remote-builder`; outside the cluster contracts (D65) |

Every setting of every role, as a table per service: [Options](../reference/options/index.md).
The tables are generated from the option declarations (`nix run .#options-docs`)
and `checks.options-docs` keeps them current.

The tailnet is the one network between machines (D300), and pods are
routed natively over it (D72). There is no Cilium tunnel mode.

## How the cluster services share code

Distro-specific behavior — bootstrap, TLS directory layout, join semantics —
lives in the thin `rke2` and `k3s` services. Everything shared (interfaces,
renderers, vars generators, assertions) lives once in the private shared
library `lib/kube-cluster/`. A fix in shared behavior lands once, not twice.

The cluster services deliver the Bootstrap and Data-plane contracts and
nothing else in-cluster: one kubenix-rendered bootstrap bundle applied at boot and on each
deploy that changes it via server-side apply. The base is minimal and the same on every distro: no packaged add-on
runs, and no option turns one back on (DP-K15).

A machine belongs to at most one cluster instance. Global units,
generators, and interfaces are instance-namespaced; one integrated FRR
configuration owns routing on each host.
