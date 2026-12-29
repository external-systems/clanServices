# clanServices: specification

The index. Start here, then read the one file your change touches.

| You want | Read |
| --- | --- |
| What the services promise about packets, guards and network changes | `specs/data-plane-contract.md` (the contract: clause ids `DP-…`, status today, proof) |
| The facts behind the contract (probe and review reports, raw lines, prototype patches) | `specs/evidence/<date>/`. The last review's findings by area: `specs/evidence/2026-12-08/` |
| The reviews of 2026-11-29, 2026-12-01 and 2026-12-08, the build plan of part 2 (P1 to P10), elastic leaves | removed (D161); git keeps them. Their open items live in the area files |
| k3s and rke2: options, Cilium, pools, ClusterMesh, PKI, the bundle and its writer, the guards | `specs/kube.md` |
| The routed spine/leaf WireGuard fabric, FRR, BFD, the fabric guard | `specs/routed-fabric.md` |
| Host links, addresses, routes, DNS, modes, the network transaction | `specs/netif.md` |
| `router`: zones, one WAN, NAT44, DHCPv4, router advertisements, prefix delegation | `specs/gateway.md` |
| `edge`: public entry addresses by edge ECMP, borders and backends | `specs/edge-ecmp.md` |
| `floating-ip`: the decider and the providers of a floating address | `specs/floating-ip.md` |
| `ingress`: the public front door on entry machines: Traefik as a host service per instance, CrowdSec, the backend export; with or without Kubernetes (D182 to D215; host services with no cluster, several instances, CrowdSec, layer 4 and the sites of one cluster: built, suites `ingress-host`, `ingress-instances`, `ingress-crowdsec`, `ingress-l4`, `ingress-entry`, `ingress-certs`, `ingress-mtls`, `ingress-cdn`, `ingress-clusters`; the rest planned, parts tried by hand on a real provider) | `specs/ingress.md` |
| `monitoring` and the host services kube and the fabric render | `specs/host-services.md` |
| `host-tuning`: sysctls, IRQs, governor, per-link tuning | `specs/host-tuning.md` |
| `remote-builder` | `specs/remote-builder.md` |
| `headscale`: Headscale serving its own TLS, Tailscale clients, subnet routers into guard groups, the CI tag | `specs/headscale.md` |
| `attic`: a Nix binary cache behind the tailnet for CI and the fleet | `specs/attic.md` |
| `wireguard-mesh`: hubs and peers over WireGuard, for services between places (D226, D227) | `specs/wireguard-mesh.md` |
| `mdmesh`: an Android device manager for tests and demos, behind `ingress` (D212) | `specs/mdmesh.md` |
| **The next generation (a plan, decided 2026-12-28):** the tailnet of Headscale as the base network of every service; what goes, the probes, the owner's answers | `specs/tailnet.md` |
| The production target: what the owner wants before the first production cluster, what it changes, the open questions (a review, 2026-12-23) | `specs/production-target.md` |
| `site`: the machines that reach each other without a tunnel, the second provider of `node_transport` (the kinds `lan` and `hcloud` proven with k3s, D162, D176, D177; its guards under attack, D178; the gateway, one WireGuard link between the sites of a mesh group, D180) | `specs/site.md` |
| TopoLVM: node-local volumes with `lvmd` on the host, every feature, two scoring kinds (proven with k3s, D171, D175, D181; rke2 planned) | `specs/topolvm.md` |
| Native sites: pods routed without a tunnel inside a site, sites joined at their edge nodes (a proposal; D129 to D139, with field evidence) | `specs/native-sites.md` |
| The forward table, the source filter, the guard verifier and its lockdown | `specs/guards.md` |
| A repo-wide decision by id (D1 to D214, H, K, R) | `specs/decisions.md` (one row each, the current rule) |
| How suites and checks work, what each suite proves, how many there are | `specs/testing.md` (`vm-test --list` prints them) |
| The owner's use cases, the fleet shape and the shared words | `specs/use-cases.md` |
| Why something is the way it is (rounds, old text, old designs, probes) | git: commit `07b4427` holds the old `SPEC.md`, `specs/target-design.md`, `specs/design-*.md` and `specs/probes/`. They are not in the tree. |
| Upstream behaviour the design depends on, and the pinned versions | `documentation/docs/reference/upstream-facts.md` |
| Upstream bug reports we filed or track | `specs/upstream-reports/` |
| How to operate it: a worked fleet, troubleshooting, guides | `documentation/docs/` (`guides/first-fleet.md`, `reference/troubleshooting.md`) |

Rules for these files:

- They are living. A better design or a use case changes them. The
  safety behaviour of the contract never drops.
- One home per fact. The contract holds promises. An area file holds
  how its area is built. History lives in git, not in the tree.
- Status words everywhere: `planned`, `built`, `proven`, `broken`
  (`specs/data-plane-contract.md` §1). Planned: `field-proven`, for a
  promise only a real provider can prove (D120).
- Change the spec first, then the code, then the suites that prove it.

Where the sections of the old SPEC.md went (code comments still cite
them):

| Old SPEC.md | Now |
| --- | --- |
| Round summaries, §8 delivery plan | removed (git `07b4427`) |
| §4 decision record | `specs/decisions.md`; full text in git `07b4427` |
| §5 invariants | §4 below (numbers kept); the contract supersedes them where they differ |
| §6.1, §6.2, §6.4 to §6.12, §6.14 | `specs/kube.md` (its first table maps each) |
| §6.3, §6.7 (FRR), §6.13, §6.15 | `specs/routed-fabric.md` |
| §7 testing | `specs/testing.md` |
| §9 out of scope | §5 below |
| §10 glossary | `documentation/docs/reference/glossary.md` |
| §11 upstream references | §6 below |
| `specs/target-design.md`, `specs/design-*.md`, `specs/probes/` | removed (git `07b4427`) |

## 1. Problem

Declare machines, their host networking and cluster instances in
`inventory.nix`. Receive working, secure, connected Kubernetes clusters
whose bootstrap and data plane are a contract that can be checked.

Requirements that pull on each other:

- several clusters with coherent identities and CIDRs;
- dual-stack inside, on a dual-stack underlay (D149);
- encrypted flat layer-3 reach across the Internet and NAT;
- bare-metal load balancing, which is three things: allocation,
  delivery, datapath;
- address families that are not symmetric in the real world;
- artifacts and services with different release cycles;
- a wrong configuration fails at evaluation where it can, and is
  proven in a VM where it cannot.

Not the problem: which ingress, Gateway, proxy, certificate, storage,
virtualization or GitOps software runs in the cluster. That is day-2,
owned by GitOps repositories, never by NixOS host configuration.
Applying manifests by `clan machines update` is the anti-goal.

On-prem clusters are the baseline: k3s and RKE2 on any machine, with
no cloud. What a cloud adds is off unless a cluster names its provider
(planned, D119).

## 2. Architecture

| Part | Owns | Contract |
| --- | --- | --- |
| `netif` | Inventory-declared links, addresses, routes, DNS, underlay policy routing; the IfState base | `specs/netif.md` |
| `modes` | Network modes per machine | `specs/netif.md` |
| `routed-fabric` | The flat layer-3 fabric: one WireGuard link per adjacency, FRR, BFD, the fabric guard | `specs/routed-fabric.md` |
| `site` | A site: machines that reach each other without a tunnel. A node's transport facts from its netif links; the kinds `lan` and `hcloud` and the gateway to other sites built | `specs/site.md` |
| `k3s`, `rke2` | Distro bootstrap and the Cilium data plane; one implementation in `lib/kube-cluster/` | `specs/kube.md` |
| `router` | The edge of a LAN | `specs/gateway.md` |
| `edge` | Public entry addresses: borders spread them by ECMP over a cluster's backends | `specs/edge-ecmp.md` |
| `floating-ip` | Moves a provider's floating address to a healthy border | `specs/floating-ip.md` |
| `ingress` (host services and one k3s cluster built; the rest planned) | The public front door, with or without a cluster: Traefik and CrowdSec as host services on entry machines; host services fronted by export | `specs/ingress.md` |
| `monitoring` | Metrics server and targets; the `host_service` export | `specs/host-services.md` |
| `host-tuning` | Sysctls, preemption, IRQs, governor, per-link tuning | `specs/host-tuning.md` |
| `remote-builder` | Remote Nix builds | `specs/remote-builder.md` |
| `headscale` | Self-hosted Tailscale: Headscale and its clients; subnet routers into guard groups | `specs/headscale.md` |
| `lib/guards` | The forward table, the source filter, the guard verifier | `specs/guards.md` |
| external-systems/pkgs (`org-pkgs`) | nixpkgs and flake-parts pins, overlays, distro runtimes, committed manifests, airgap images, test fixtures | D62 |

How the parts meet:

- IfState 2.5.x renders all static host networking. No
  systemd-networkd, no netdevs, no scripted network units (D61,
  `specs/netif.md`).
- A cluster's nodes ride one of two transports, never both: the
  routed fabric (D72), or a site (`specs/site.md`, D162: pods routed
  natively on the site's own network; the kinds `lan` and `hcloud`
  are built). The
  fabric's graph is a derived spine/leaf: spines relay with
  next-hop-self, leaves never relay.
- Both publish the `node_transport` export. A cluster names the
  instance in `network.fabric` or in `network.site` and reads only that
  export (D58, D84).
- Cilium: CNI, kube-proxy replacement, native routing only, multi-pool
  pod IPAM, LB-IPAM pools, BGP, ClusterMesh. Networking only
  (D1). kube-proxy is off.
- On a fabric the local Cilium agent advertises pod pools and VIPs to
  its node-local FRR over one session. FRR carries filtered routes
  across the fabric and programs the kernel.
- On a site Cilium runs the `native` profile of org-pkgs: Kubernetes
  IPAM (a node's pod blocks are its Node's `spec.podCIDRs`), and on a
  `lan` site each node routes the other nodes' blocks to their LAN
  addresses by itself. On an `hcloud` site every node writes its own
  two blocks (no allocator), the provider routes the IPv4 blocks and
  IPv6 pods take public addresses of their node's /64. No FRR on a
  node, no BGP object (`specs/site.md` §4.2).
- Two clusters on two sites that name one mesh group (`mesh.group`)
  are linked by their sites' gateways: one WireGuard link per pair of
  sites, IPv4 only, the pods' own addresses kept. In a cloud site the
  holder is named by a Lease and the provider's routes follow it
  (`specs/site.md` §5, D180).
- HAProxy on every node, on loopback, fronts the cluster's API servers
  (D76).
- The day-1 in-cluster surface is one kubenix-rendered bootstrap
  bundle, applied by server-side apply on the `clusterInit` server
  (D40), its one writer, which also repairs drift every 5 minutes. No
  helm-controller, no manifests directory on a host.
- Cilium, its BGP and LB-IPAM objects and the guards stay Nix-owned for
  the cluster's whole life (D43). Day 2: GitOps owns every other piece
  of cluster software.
- Every networking service publishes its build-time facts as
  `clan.networkFacts` (D57). clanServices has no diagram dependency.

## 3. The two contracts

Decision D39. The data-plane contract is `specs/data-plane-contract.md`.
The bullets below are a summary of what the services deliver; where
they differ from the contract, the contract wins.

### 3.1 Bootstrap contract: the cluster exists and is reachable

- Distro install and join for rke2 and k3s; mixed distros in one
  fleet; one cluster per node (D16). [proven: `<distro>-join`, `<distro>-ha`]
- Cluster PKI in clan vars: CAs, join tokens with the CA pin, the admin
  kubeconfig. [proven: `<distro>-join`, `<distro>-hostile`]
- HAProxy on every node in front of the API servers; the join URL
  points at it. [proven: `<distro>-ha`]
- The bootstrap bundle: Cilium, the clan CoreDNS (D46), pools,
  ClusterMesh configuration, the exposure guards. Applied by
  `kubectl apply --server-side --field-manager=clan-bootstrap` on the
  `clusterInit` server only, at its start, on a deploy that changes it
  and on a 5-minute repair timer, under a writer Lease (D40, D85).
  There is no off-ramp (D43). [proven: `<distro>-single`, `<distro>-ha`;
  repair and Lease: built, DP-K30]
- The init decider: a server never founds a second cluster beside a
  live one (D78). [proven: `<distro>-decider`]
- A minimal base, always (D42): no packaged add-on, no servicelb, no
  helm-controller work, and no option to turn one on. [proven:
  `rke2-single`; nix-unit]
- Pod Security `baseline` and an audit log by default (D78).
  [proven: `<distro>-hostile`]
- The admin kubeconfig is a revocable user bound to `cluster-admin`,
  never `system:masters` (B12). [built]
- `planned`: RKE2 CIS by default (D25; opt-in today, booted by
  `rke2-join`); mirror Services and a read-only credential (D30,
  D38); the upstream `kubernetes` distro (D23). Out of scope: the
  control domain (D43) and a `cloudController` option.

### 3.2 Data-plane contract: packets flow correctly

- Cilium only, one profile, native routing (D72). Details:
  `specs/kube.md` §4. [proven: `<distro>-data-plane`]
- Every LoadBalancer address comes from an LB-IPAM pool (T14, DP-K21);
  there is no Node IPAM (D41 superseded). A Service draws from a pool by
  the label `clan.lol/pool`; one that names no pool gets no address.
  Two delivery modes, `node-bgp` and `shared-bgp` (D8); a pool with
  `public = true` is reached from outside, through `edge`. The fabric
  carries at most 1024 LoadBalancer routes per cluster and family
  (DP-F5). [proven: `<distro>-data-plane`]
- ClusterMesh per fabric instance: full peering by default, selective
  peers supported (D54, D60). The control-plane endpoint is IPv4 only;
  the data plane is dual-stack. [proven: `<distro>-clustermesh-selective`]
- The routed spine/leaf WireGuard fabric: one link per adjacency, eBGP
  and BFD per adjacency, one link contract that feeds the WireGuard
  ACL, the BGP filters and the guard (D47, D51, D73).
  [proven: `routed-fabric`, `hostile-fabric`]
- Route consumption by `access` (D13): kube nodes always get pod and
  VIP routes; `client` gets fabric-pool VIPs; `admin` also gets pod
  blocks and ClusterIPs. [proven: `routed-fabric`, `hostile-fabric`]
- Guards (D74, D78): the pod and Service CIDRs are reached only from
  inside; a pod refuses the outside unless labelled
  `clan.lol/outside=allow`; a Service front answers its source ranges
  only. [proven: `<distro>-hostile`]
- Every machine is dual-stack: an IPv4 and an IPv6 address on its
  underlay; no NAT64, no CLAT (D149). [proven: `<distro>-join`]
- Public entry addresses spread by ECMP over borders to every backend
  (`edge`, `specs/edge-ecmp.md`). [built; suite `<distro>-edge`]
- No Gateway, no Ingress, no proxy in the contract. Member-facing DNS
  is day-2 (D22). Planned exception (D182, nothing is built): the
  `ingress` service runs a proxy on the HOST of an entry machine and
  asks the cluster for an identity, RBAC and CRDs
  (`specs/ingress.md`).

### 3.3 Day-2 GitOps: recipes, never clan-rendered

- A GitOps controller (Flux or Argo). It never takes over the bundle:
  Cilium, its BGP and LB-IPAM objects and the guards stay Nix-owned
  (D43).
- Envoy Gateway, cert-manager, external-dns (member DNS lands here),
  a custom in-cluster DNS server, Sealed
  Secrets, OpenEBS, KubeVirt, Multus, provider CSI drivers.
- They are recipes in `documentation/`. Operators pin them in their
  GitOps repositories.
- Planned exception (D118, nothing is built): for a cluster that names
  a provider (D119), that provider's cloud controller is Nix-owned
  like Cilium, with flags the service fixes (D115). Karpenter stays a
  recipe here; the user data of an elastic node is rendered by the
  service, because it holds the join protocol.
- Exception, inside D1: the guard policies and admission policies of
  D78 (`clan-outside-to-pods`, `clan-service-sources` and their
  siblings) are part of the data plane. Every other network policy is
  day-2.

## 4. Invariants

The numbers are the old §5 numbers; code and tests cite them. Status in
brackets. Area files hold the detail.

1. One declarative fleet: an instance gives a stable identity, defaults
   that do not overlap, a transport, and ClusterMesh when the group has
   peers (D54). [proven: `<distro>-clustermesh-selective`]
2. Dual-stack inside, always. Public exposure varies per node and
   Service. [proven: every boot suite]
3. Cilium is the only CNI: one profile, native routing, multi-pool,
   networking only (D1, D72). [proven: `<distro>-data-plane`]
4. Layer 3 only: no L2 announcement, no VRRP, no shared L2. The fabric
   is a derived spine/leaf with one WireGuard link per adjacency.
   [proven: `routed-fabric`]
5. ETP Local on every external-facing Service (an admission policy
   sets and requires it, DP-K2). [proven: `<distro>-hostile`]
6. LB ownership is unambiguous: every LoadBalancer address comes from
   one LB-IPAM pool with one owner per address and port; a Service that
   names no pool gets no address; pool draws use
   `io.cilium/bgp-control-plane`; a pool never gives out a CIDR's first
   or last address (D8, T14, DP-K21). [proven: `<distro>-data-plane`]
7. Topology is always labelled: region and zone default to the
   instance name and are never empty. [built]
8. Hermetic proof: pinned artifacts, eval rejection of invalid
   inventories, hermetic VM suites. [built]
9. One cluster per node (D16); one fabric membership and one FRR per
   host (D19, D33); LB-IPAM is the only LoadBalancer implementation;
   servicelb never (D42). [built]
10. `cluster.local` is pinned and never served to clients (D21).
    Member-facing DNS is day-2 (D22). [built]
11. Kubenix renders every clan manifest; no IFD (D26); one bundle,
    one writer, server-side apply (D40, D85); no helm-controller work
    (D42). [proven: `<distro>-single`]
12. Cilium, its BGP and LB-IPAM objects and the guards are Nix-owned;
    no clan-installed GitOps controller; no control domain (D43).
    [built: DP-K12, DP-K30]
13. Clan vars hold the bootstrap plane only (D35). [built; no lint]
14. The artifact flake carries the last three Kubernetes minors per
    distro (D34); airgap-ready is the tested default.
    [airgap: proven by every kube suite; three minors: not checked here]
15. Every cluster mints admin and read-only kubeconfigs (D38). The
    admin user is bound by RBAC, never `system:masters` (B12).
    [admin: built; read-only: planned]
16. CNCF posture for clan-rendered in-cluster parts (D24). RKE2 CIS by
    default (D25). [posture: built; CIS default: planned, opt-in today,
    booted by `rke2-join`]
17. Every static link, address and route is inventory-owned through
    `netif`. Every fabric ACL and BGP filter comes from one route
    policy. No default route or unapproved prefix leaks (D47, D51,
    D73). [proven: `netif`, `hostile-fabric`]
18. Spines relay with next-hop-self; leaves never relay; every leaf
    reaches a spine; every spine pair is adjacent; no VRRP (D51, D59).
    [proven: `routed-fabric`]
19. ClusterMesh peering is full inside one fabric by default; selective
    peers are explicit, symmetric, not transitive; separate fabric
    instances are a hard boundary (D54, D60).
    [proven: `<distro>-clustermesh-selective`]
20. The host firewall is nftables only; kube-proxy is off; Cilium's
    rules use iptables-nft (D55). [proven: `<distro>-data-plane`]
21. WireGuard MTU is the underlay MTU minus 80 with a 1280 floor (one
    budget for both families, R28);
    netif's `pathMtu` wins over the link `mtu` (N17). The pod MTU is 16
    under the smallest link. [proven: `<distro>-join`; nix-unit
    `test_netifPathMtuPreferred`]
22. `clan.networkFacts` is versioned (1), non-secret, deep-evaluable
    and equal in meaning to the rendered configuration (D57). [built]
23. k3s and rke2 read only `node_transport` (version 1); an override
    cannot contradict it (D58). [built]
24. BGP and BFD are scoped to a link and a peer; WireGuard ports are
    reserved; collisions fail evaluation; the fabric is no trust zone
    (D63, D73). [proven: `hostile-fabric`]
25. A fabric link carries a packet only if its source is in the link's
    `sources` and its destination in its `destinations`; another link
    carries no fabric source and reaches no fabric address unless its
    owner declared it inside; a fabric destination never leaves by a
    link outside the fabric; only a spine relays (D73).
    [proven: `hostile-fabric`]
26. On a cluster member, a packet for the pod or Service CIDRs from a
    link that is not a fabric link, a pod link, loopback or a declared
    inside link is dropped and counted; the rke2 supervisor and its
    HAProxy front answer members only (D74).
    [proven: `<distro>-hostile`]

## 5. Out of scope

Never clan-rendered (day-2, §3.3):

- Envoy Gateway and all Gateway API rendering; the Ingress API;
  Traefik in the cluster. Planned (D182): Traefik as a host service
  of the `ingress` service, with the Gateway API and Traefik CRDs in
  the bundle of a cluster an instance names. A Gateway, a route and
  a Certificate stay day-2.
- cert-manager; Flux or Argo installation; external-dns; Sealed
  Secrets, sealing keys included.
- OpenEBS and any storage provisioner; KubeVirt and CDI; Multus.
- Provider CCM deployments as a recipe (no `cloudController` option).
  Planned (D118): the provider's cloud controller becomes clan-rendered
  for a cluster that names a provider, never a day-2 recipe. A floating
  address is not day-2: `floating-ip` moves it.
- Member-facing cluster DNS (D22).
- Application-plane secrets in clan vars (D35).

Not supported in the network design:

- Another CNI; Cilium tunnel mode of any protocol (D72); BIRD.
- L2 announcements, VRRP, Keepalived, a shared gateway VIP.
- A full-mesh fabric and a WireGuard link per remote machine (D51).
- iBGP, route reflectors, route servers.
- More than one routed-fabric membership per machine.
- Legacy iptables or kube-proxy rules (D55); servicelb in any mode (D42).
- Single-stack internals; NAT64 for a machine's own traffic, CLAT
  and machines without an IPv4 address (D149). Planned (D188):
  inbound NAT64 on an entry machine, into one LoadBalancer pool.
- mycelium, yggdrasil or the official wireguard service as dependencies
  or underlays.
- Pod or ClusterIP routes to non-Kubernetes hosts by default
  (`access = "admin"` excepted).
- The same VIP advertised from two clusters.
- Public `node-bgp` or `shared-bgp` without upstream-routed space.
- Inbound failover over unlike WANs (use DNS failover).
- A transparent active-active default gateway for plain LAN clients.

Not supported in the cluster design:

- Rancher Manager; an automatic mesh across inventories; implicit
  global Services; MCS-API by default; a hub and spoke control domain
  (D43).
- Delivery of clan manifests through a distro's manifests directory;
  `cilium install`; a GitOps takeover of Cilium or the guards (D43);
  helm-controller work (D42).
- Secret-reading "read-only" roles (D38); offline-minted
  service-account tokens; bearer-token kubeconfigs with refresh jobs.
- Blanket 100-year leaf certificates; blind live CA regeneration.
- Fully declarative deletion of a node, an etcd member or a cluster.
- In-place conversion between rke2, k3s and kubernetes.
- Distro builds from an unreleased HEAD (D34); OLM v1.
- Windows guests; replicated storage.

Not in this repo:

- A nix-topology dependency, `topology.*` rendering or diagram
  packages (D57).
- Migration shims or compatibility aliases of any kind (AGENTS.md rule
  10).

## 6. Upstream references

Facts the specs depend on, with their proofs:
`documentation/docs/reference/upstream-facts.md`. The pointers:

- **IfState 2.5.x** (D61; the exact patch is in the versions table):
  declarative netlink reconciliation; runtime `!include` for secrets;
  hooks for DHCP; built-in ignores for routing protocols.
  <https://codeberg.org/routerkit/ifstate>
- **Cilium 1.20**: native routing needs a routing daemon when nodes
  are not on one L2; multi-pool `CiliumPodIPPool`; LB IPAM; BGP v2;
  ClusterMesh. Node IPAM is off and checked off. Kubernetes 1.33 to 1.36
  are listed; a minor it does not list is refused (R10). The chart ships
  no `crds/` directory: the operator manages CRDs at run time (D40).
- **Cilium ClusterMesh API server** (D60; verified on 1.20.3): its etcd listens on
  `https://0.0.0.0:2379` with no dual-stack option, so control-plane
  exposure is IPv4 only.
- **Cilium and iptables** (D55): kube-proxy replacement and BPF
  masquerade need `install-iptables-rules=true`, through iptables-nft.
- **Cilium BGP** (D55): one local `::1` session for both families.
- **Server-side apply** (D40): `--force-conflicts` takes a field back
  from another manager, so the writer's repair puts a hand edit back;
  an unchanged apply writes nothing.
- **Kubenix** (hall/kubenix): Helm inflation is IFD, so it lives in
  the artifact flake at update time (D26).
- **Kubernetes RBAC**: the aggregated `view` role excludes Secrets
  (basis of D38).
- **RKE2 hardening**: `profile: cis`, Pod Security, host sysctl and
  etcd-user prerequisites (D25, D78).
- **Kubernetes version skew**: kubelets may lag the API server by
  three minors (D34).
- **FRR 10.7+**: integrated `services.frr` configuration; eBGP, ECMP,
  prefix-lists, BFD, `frr-reload.py --test`, Zebra (D9, D19, D48).
- **WireGuard cryptokey routing**: one peer per link; `AllowedIPs` is
  both the outbound peer selection and the inbound source ACL (D47,
  D51).
- **WireGuard MTU**: overhead 60 bytes over IPv4, 80 over IPv6; the
  code subtracts 80 for both; floor 1280 (R28).
- **go-httpbin** (mccutchen): the airgapped HTTP test workload.
- **hcloud-ip-floater** (costela): the reference that `floating-ip`
  replaced; upstream is unmaintained.
- **nix-topology**: a consumer may build diagrams from
  `clan.networkFacts`; never a dependency here (D57).
