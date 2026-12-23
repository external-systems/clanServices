# Decisions

This page says where decisions live and lists the ones a human must know.
The full record is in the repository, not on this site.

## Where decisions live

| Ids | File | What it holds |
| --- | --- | --- |
| D1 to D147 | [`specs/decisions.md`](https://github.com/external-systems/clanServices/blob/main/specs/decisions.md) | One row per repo-wide decision, with its status |
| N… | [`specs/netif.md`](https://github.com/external-systems/clanServices/blob/main/specs/netif.md) | Host networking: netif, the IfState base, modes |
| G… | [`specs/gateway.md`](https://github.com/external-systems/clanServices/blob/main/specs/gateway.md) | The `router` and `nat-gateway` services |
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
| D16, D53 | A machine is in at most one cluster and at most one fabric. Several fabrics are how you separate trust domains. |
| D23 | A third distro, upstream kubeadm (`kubernetes`), is specified and not built. |
| D62, D66 | `external-systems/pkgs` pins nixpkgs, the runtimes, the Cilium chart and the airgap images. This repo follows the org standard. |

### The network

| Id | In plain words |
| --- | --- |
| D61 | IfState (2.5.x) is the only renderer of static host networking. It applies changes live. No systemd-networkd, no scripted network units. |
| D72 | Native routing is the only data plane. Cilium tunnel mode and the `wireguard-mesh` service are removed. |
| D59, D56 | A fabric has two roles: `leaf` and `spine`. The graph is derived: every spine pair is linked, every leaf links to its spines, leaves never link to leaves. `access` (what a machine may reach) is a separate switch. |
| D47, D51 | Each link between two machines is its own WireGuard interface with one peer. Routing is eBGP with BFD in FRR. There is no iBGP and no route reflector. |
| D64 | Fabric addresses, ASNs, ports and transfer prefixes are allocated by clan vars, not derived from names. |
| D1, D42, T14 | Cilium does networking, L7 policy and Hubble. North-south L7 (Gateway, Ingress) stays off: Envoy Gateway owns it, day 2. LoadBalancer addresses come from LB-IPAM pools only (T14 replaces D41's Node IPAM): private by default, public by a pool label, public Services always `externalTrafficPolicy: Local`. servicelb stays off. |
| D58 | The cluster services read one neutral export, `node_transport`, and never ask which service made it. |

### Safety

| Id | In plain words |
| --- | --- |
| D73, D75 | Each fabric link has one **link contract**. WireGuard's ACL, FRR's filters and one nftables guard table read it. The fabric is no trust zone. A withdrawn route fails closed (`unreachable`); it never follows the default route. |
| D77 | Every fabric link has its own key pair and a preshared key. (Its transit tunnel is gone: D82.) |
| D82 | The fabric has no border: no upstream BGP session, no owned prefixes, no transit tunnel. Public addresses enter by the `edge` service. |
| D83 | ClusterMesh uses the private LoadBalancer VIP only. Every cluster always has its private fabric pool and BGP; `node-port`, `fabric.enable` and `bgp.enable` are gone. |
| D84 | One-value options and unread export fields are gone: BGP always on, Cilium dials the fabric's node ASN, `network.fabric` names the routed-fabric instance and is the mesh group, `kube_cluster` carries only what consumers read, the vars generators are `kube-*`. |
| D76 | A cluster always runs on a fabric. The API load balancer (HAProxy) listens on loopback only. Cluster ports open by source, from one firewall matrix. |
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
| D98 | The ClusterMesh runs on fabric IPv4; the underlay may be IPv6-only. |
| D99 | No Cilium XDP acceleration: it would translate a Service address ahead of the source filter, and WireGuard links take no driver XDP. |
| D100 | Cilium's CT clock and per-CPU CT and NAT pools are chosen at cluster creation. Change them only with a new cluster. |

### Host tuning

| Id | In plain words |
| --- | --- |
| D101 | `host-tuning` is a clan service of this repo: sysctls, preemption, IRQs, governor and per-link tuning from the inventory. It refuses at evaluation what would touch the Cilium datapath or another qdisc owner. |

### The direction (planned, 2026-12-15)

Decided by the owner, not built. The elastic part is a proposal that a
VM must prove first
([`specs/elastic-leaves.md`](https://github.com/external-systems/clanServices/blob/main/specs/elastic-leaves.md)).

| Id | In plain words |
| --- | --- |
| D105 | The host WireGuard fabric stays the only transport. Cilium's encryption and XDP stay off. Cilium's own WireGuard was probed and rejected. |
| D106 | A site is one provider plus one network zone or region. One cluster per site; the ClusterMesh joins them. A Service is local unless it asks to be global. |
| D107, D108 | Inside a site the fabric runs over the provider's private network; between sites over public IPv6. Every node has a public IPv6, closed inbound. A few small edge nodes hold the public IPv4 and are the spines, borders and NAT64 gateways. Managers are private leaves. |
| D109 to D111 | Static nodes are clan machines. Elastic nodes are anonymous leaves from one image, replaced and never updated. They join with the cluster's agent token, which is their trust anchor. |
| D112 | Karpenter is the autoscaling target on Hetzner and AWS. Cluster Autoscaler is the fallback. |
| D114 | Order: live cycles, then one cluster per site, then elastic leaves in VMs, then Karpenter. |
| D115 | A cluster may run its provider's cloud controller, with one job only: deleting the Node object of a server that is gone. It sets no address, route or load balancer. |
| D116 | An elastic node's fabric addresses are derived from its provider private address, under a prefix of its own node group. No allocator, and no overlap with a static node. |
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
- [Router and NAT gateway](../gateway/index.md)
