# Decisions

This page says where decisions live and lists the ones a human must know.
The full record is in the repository, not on this site.

## Where decisions live

| Ids | File | What it holds |
| --- | --- | --- |
| D1 to D214 | [`specs/decisions.md`](https://github.com/external-systems/clanServices/blob/main/specs/decisions.md) | One row per repo-wide decision, with its status |
| N… | [`specs/netif.md`](https://github.com/external-systems/clanServices/blob/main/specs/netif.md) | Host networking: netif, the IfState base, modes |
| G… | [`specs/gateway.md`](https://github.com/external-systems/clanServices/blob/main/specs/gateway.md) | The `router` service |
| all | [`specs/data-plane-contract.md`](https://github.com/external-systems/clanServices/blob/main/specs/data-plane-contract.md) | The one contract the decisions add up to |
| old text | git commit `07b4427` | The old `SPEC.md`, rounds and superseded designs. Not in the tree. |

Rules:

- An id keeps its number for ever. Code comments cite ids.
- History is moved, never edited. It is not the contract.
- A status is one of: `planned` (decided, not built), `built` (in the
  code and checked at evaluation), `proven` (a VM suite or a check proves
  the behaviour), `superseded by <id>`, `revoked`.

## The decisions to know

### What the project is

| Id | In plain words |
| --- | --- |
| D39 | There are exactly two contracts: **bootstrap** (the cluster exists and is reachable) and **data plane** (packets flow correctly). Everything else in the cluster is day-2 GitOps. |
| D40, D43, D85 | Clan applies one bootstrap bundle with server-side apply, from one writer (the `clusterInit` server), and repairs drift every 5 minutes. Cilium, its BGP and LB-IPAM objects and the guards stay Nix-owned: no GitOps tool takes them over, and no option hands them away. Clan installs no GitOps controller. |
| D35 | Clan vars hold bootstrap secrets only: CAs, join tokens, kubeconfigs, ClusterMesh material. Application secrets belong to GitOps. No secret enters the Nix store. |
| D16, D53 | A machine is in at most one cluster. |
| D23 | A third distro, upstream kubeadm (`kubernetes`), is specified and not built. |
| D62, D66 | `external-systems/pkgs` pins nixpkgs, the runtimes, the Cilium chart and the airgap images. This repo follows the org standard. |

### The network

| Id | In plain words |
| --- | --- |
| D61 | IfState (2.5.x) is the only renderer of static host networking. It applies changes live. No systemd-networkd, no scripted network units. |
| D264, D300 | The clan's tailnet, run by its own Headscale, is the one network between machines. `routed-fabric`, `site` and `wireguard-mesh` are removed. |
| D266 | Each service exports its tags and what they may reach; the policy is generated from that, and the rest is refused. |
| D271 to D273 | A cluster names its tailnet. Nodes find each other by tag when they run, so a new node needs no deploy on the others. |
| D274 to D278 | Public addresses arrive on an `entry` machine, which spreads them over the nodes and keeps the client's address. |
| D280 | Elastic workers join from one image, with a key that works once. |
| D72 | Native routing is the only data plane. Cilium has no tunnel mode. |
| D1, D42, T14 | Cilium does networking, L7 policy and Hubble. North-south L7 (Gateway, Ingress) stays off: Envoy Gateway owns it, day 2. LoadBalancer addresses come from LB-IPAM pools only (T14 replaces D41's Node IPAM): private by default, public by a pool label, public Services always `externalTrafficPolicy: Local`. servicelb stays off. |

### Safety

| Id | In plain words |
| --- | --- |
| D83 | ClusterMesh uses the private LoadBalancer VIP only. Every cluster always has its private pool and BGP. No two clusters are linked today. |
| D84 | One-value options and export fields nobody reads are gone. |
| D76 | The API load balancer (HAProxy) listens on loopback only. Cluster ports open by source, from one firewall matrix. |
| D74, D78 | Pods refuse connections from outside the cluster unless labelled `clan.lol/outside=allow`. A Service front answers only the sources in its `loadBalancerSourceRanges`. Join tokens carry the CA pin. Namespaces enforce Pod Security `baseline`. |
| G25 | A router judges its own links only. The NixOS firewall stays on in every service. |
| N51 | netif applies the network as one transaction: apply, verify, roll back. |

### Cilium releases and metrics

| Id | In plain words |
| --- | --- |
| D80 | `cilium.version` picks one of the Cilium releases pkgs ships; the default is the newest. Set it on the cluster. An upgrade stages the new images on every node before the new manifest rolls out. |
| D81 | Cilium serves Prometheus metrics on node ports 9962 to 9965 (agent, operator, Envoy, Hubble). The node firewall keeps them closed until a row names the scraper. |
| D95 | pkgs sets every static Cilium value. clanServices sets only per-cluster facts; `cilium.helmValues` may name only those keys. |
| D96 | Hubble, Relay and UI are always on, mesh-wide, with TLS from clan vars (one CA per mesh group). Relay serves mutual TLS: a client needs a certificate of that CA. The UI stays a ClusterIP Service. |
| D97 | Monitoring has one server. Nix-deployed parts are scraped (tier A: exporters, Cilium, Hubble, etcd; tier B: kubelet and API with a metrics-only certificate). GitOps-deployed parts push. |
| D99 | No Cilium XDP acceleration: it would translate a Service address ahead of the source filter, and the tailnet's link takes no driver XDP. |
| D100 | Cilium's CT clock and per-CPU CT and NAT pools are chosen at cluster creation. Change them only with a new cluster. |

### Host tuning

| Id | In plain words |
| --- | --- |
| D101 | `host-tuning` is a clan service of this repo: sysctls, preemption, IRQs, governor and per-link tuning from the inventory. It refuses at evaluation what would touch the Cilium datapath or another qdisc owner. |

### The direction (planned, 2026-12-15)

Decided by the owner, not built. What the tailnet replaced is left out;
`specs/decisions.md` has every row.

| Id | In plain words |
| --- | --- |
| D106 | One cluster per site: etcd stays inside one. A Service is local unless it asks to be global. |
| D112 | Karpenter is the autoscaling target on Hetzner and AWS. Cluster Autoscaler is the fallback. |
| D115 | A cluster may run its provider's cloud controller, with one job only: deleting the Node object of a server that is gone. It sets no address, route or load balancer. |
| D117 | The API front on every node checks the API servers without a secret: the API server answers its health paths to anyone, and nothing else. |
| D118 | The cloud controller is a pinned artifact that the kube services install with fixed flags, like Cilium. Karpenter is day-2 GitOps; the user data of an elastic node comes from the service. |
| D119 | Cloud is additive and off by default. On-prem k3s and RKE2 are the baseline and always work. |
| D120 | A cloud promise is proven in three layers: a CI check, VM tests with a fake provider, scripted field checks on real providers. New status: `field-proven`. |

## What is not decided here

- Ingress, certificates, storage and the GitOps tool: your repos decide.
  See the [Day-2 GitOps guide](../guides/day-2-gitops.md).
- Diagrams: a consumer draws them from `clan.networkFacts`. See
  [Network diagrams](../architecture/network-diagrams.md).

## Related pages

- [Architecture overview](../architecture/overview.md)
- [Data plane contract](../architecture/data-plane-contract.md)
- [Host networking (netif)](../netif/index.md)
- [Router](../gateway/index.md)
