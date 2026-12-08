# clanServices: specification

The index. Start here, then read the one file your change touches.

| You want | Read |
| --- | --- |
| What the services promise about packets, guards and network changes | `specs/data-plane-contract.md` (the contract: clause ids `DP-…`, status today, proof) |
| The facts behind the contract (review and VM probes of 2026-11-29) | `specs/review-2026-11-29.md`; the reports, raw lines and prototype patches: `specs/evidence/` |
| The last review (2026-12-08: score, findings R1 to R38, the probe) | `specs/review-2026-12-08.md`; evidence in `specs/evidence/2026-12-08/` |
| The build plan of the contract: slices, the owner's decisions P1 to P10, the gate | `specs/part2-plan.md` |
| The current design of one area: model, options, decisions, suites | `specs/kube.md`, `specs/routed-fabric.md`, `specs/netif.md`, `specs/gateway.md`, `specs/remote-builder.md`, `specs/host-tuning.md` |
| The forward table, the source filter, the guard verifier and its lockdown | `specs/guards.md` |
| A repo-wide decision by id (D1 to D81, H, K, R) | `specs/decisions.md` (one row each, the current rule) |
| How suites and checks work, and what each suite proves | `specs/testing.md` |
| The owner's use cases, the fleet shape and the shared words | `specs/use-cases.md` |
| Why something is the way it is (rounds, old text, old designs, probes) | git: commit `07b4427` holds the old `SPEC.md`, `specs/target-design.md`, `specs/design-*.md` and `specs/probes/`. They are not in the tree. |
| Upstream behaviour the design depends on | `documentation/docs/reference/upstream-facts.md` |

Rules for these files:

- They are living. A better design or a use case changes them. The
  safety behaviour of the contract never drops.
- One home per fact. The contract holds promises. An area file holds
  how its area is built. History lives in git, not in the tree.
- Status words everywhere: `planned`, `built`, `proven`, `broken`
  (`specs/data-plane-contract.md` §1).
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
- dual-stack inside, whatever the underlay has;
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

## 2. Architecture

| Part | Owns | Contract |
| --- | --- | --- |
| `netif` | Inventory-declared links, addresses, routes, DNS, underlay policy routing; the IfState base | `specs/netif.md` |
| `modes` | Network modes per machine | `specs/netif.md` |
| `routed-fabric` | The flat layer-3 fabric: one WireGuard link per adjacency, FRR, BFD, the fabric guard | `specs/routed-fabric.md` |
| `k3s`, `rke2` | Distro bootstrap and the Cilium data plane; one implementation in `lib/kube-cluster/` | `specs/kube.md` |
| `router`, `nat-gateway` | The edge of a LAN; IPv4 reach for IPv6-only machines | `specs/gateway.md` |
| `remote-builder` | Remote Nix builds | `specs/remote-builder.md` |
| external-systems/pkgs (`org-pkgs`) | nixpkgs and flake-parts pins, overlays, distro runtimes, committed manifests, airgap images, test fixtures | D62 |

How the parts meet:

- IfState 2.5.1 renders all static host networking. No
  systemd-networkd, no netdevs, no scripted network units (D61,
  `specs/netif.md`).
- `routed-fabric` is the only transport (D72). The graph is a derived
  spine/leaf: spines relay with next-hop-self, leaves never relay.
- routed-fabric publishes the `node_transport` export. A cluster names the
  instance in `network.fabric` and reads only that export (D58, D84).
- Cilium: CNI, kube-proxy replacement, native routing only, multi-pool
  pod IPAM, LB-IPAM pools, BGP, ClusterMesh. Networking only
  (D1). kube-proxy is off.
- The local Cilium agent advertises pod pools and VIPs to its
  node-local FRR over one session. FRR carries filtered routes across
  the fabric and programs the kernel.
- HAProxy on every node, on loopback, fronts the cluster's API servers
  (D76).
- The day-1 in-cluster surface is one kubenix-rendered bootstrap
  bundle, applied by server-side apply on the `clusterInit` server
  (D40). No helm-controller, no manifests directory on a host.
- Day 2: GitOps takes over. It adopts the same published manifest set
  and owns every other piece of cluster software.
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
  `kubectl apply --server-side --field-manager=clan-bootstrap`.
  `bootstrap.apply = false` is the day-2 off-ramp (D40).
  [proven: `<distro>-single`]
- The init decider: a server never founds a second cluster beside a
  live one (D78). [proven: `<distro>-decider`]
- `distroDefaults.enable` (D42): `false` is a uniform minimal base;
  `true` restores stock distro add-ons. servicelb is always off. [built]
- Pod Security `baseline` and an audit log by default (D78).
  [proven: `<distro>-hostile`]
- `planned`: RKE2 CIS by default (D25; opt-in today); the control
  domain with mirror Services, `gitops-hub` identities and a read-only
  credential (D30, D38, D43); a `cloudController` knob; the upstream
  `kubernetes` distro (D23).

### 3.2 Data-plane contract: packets flow correctly

- Cilium only, one profile, native routing (D72). Details:
  `specs/kube.md` §4. [proven: `<distro>-data-plane`]
- Node IPAM for classless LoadBalancer Services (D41). Explicit pools
  with five delivery modes (D8). Only `node-bgp` and `shared-bgp` pools
  are announced. [proven: `<distro>-data-plane`]
- ClusterMesh per fabric instance: full peering by default, selective
  peers supported (D54, D60). The control-plane endpoint is IPv4 only;
  the data plane is dual-stack. [proven: `<distro>-clustermesh*`]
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
- IPv6-only underlays work; clusters stay dual-stack inside (D67).
  [proven: `<distro>-v6only`, `<distro>-clat`]
- No Gateway, no Ingress, no proxy in the contract. Member-facing DNS
  is day-2 (D22).

### 3.3 Day-2 GitOps: recipes, never clan-rendered

- A GitOps controller (Flux or Argo) and its takeover of the bundle.
- Envoy Gateway, cert-manager, external-dns (member DNS lands here),
  a custom in-cluster DNS server, Sealed
  Secrets, OpenEBS, KubeVirt, Multus, provider CCMs, floating-address
  movers.
- They are recipes in `documentation/`. Operators pin them in their
  GitOps repositories.
- Exception, inside D1: the two exposure guards of D78
  (`clan-outside-to-pods`, `clan-service-sources`) are part of the data
  plane. Every other network policy is day-2.

## 4. Invariants

The numbers are the old §5 numbers; code and tests cite them. Status in
brackets. Area files hold the detail.

1. One declarative fleet: an instance gives a stable identity, defaults
   that do not overlap, a transport, and ClusterMesh when the group has
   peers (D54). [proven: `<distro>-clustermesh`]
2. Dual-stack inside, always. Public exposure varies per node and
   Service. [proven: every boot suite]
3. Cilium is the only CNI: one profile, native routing, multi-pool,
   networking only (D1, D72). [proven: `<distro>-data-plane`]
4. Layer 3 only: no L2 announcement, no VRRP, no shared L2. The fabric
   is a derived spine/leaf with one WireGuard link per adjacency.
   [proven: `routed-fabric`]
5. ETP Local on every clan-rendered external-facing Service.
   [proven: `<distro>-clustermesh`]
6. LB ownership is unambiguous: classless Services use Node IPAM; pool
   draws use `io.cilium/bgp-control-plane`; only `node-bgp` and
   `shared-bgp` pools are announced (D8, D41).
   [proven: `<distro>-data-plane`]
7. Topology is always labelled: region and zone default to the
   instance name and are never empty. [built]
8. Hermetic proof: pinned artifacts, eval rejection of invalid
   inventories, hermetic VM suites. [built]
9. One cluster per node (D16); one fabric membership and one FRR per
   host (D19, D33); one classless-LB implementation; servicelb never
   (D42). [built]
10. `cluster.local` is pinned and never served to clients (D21).
    Member-facing DNS is day-2 (D22). [built]
11. Kubenix renders every clan manifest; no IFD (D26); one bundle,
    server-side apply (D40); helm-controller off by default (D42).
    [proven: `<distro>-single`]
12. A control domain without a clan-installed GitOps controller (D43,
    D30). [planned]
13. Clan vars hold the bootstrap plane only (D35). [built; no lint]
14. The artifact flake carries the last three Kubernetes minors per
    distro (D34); airgap-ready is the tested default.
    [airgap: proven by every kube suite; three minors: not checked here]
15. Every cluster mints admin and read-only kubeconfigs (D38).
    [admin: built; read-only: planned]
16. CNCF posture for clan-rendered in-cluster parts (D24). RKE2 CIS by
    default (D25). [posture: built; CIS default: planned, opt-in today]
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
21. WireGuard MTU is the underlay MTU minus 96 with a 1280 floor;
    netif's `pathMtu` wins over the link `mtu` (N17). Cilium MTU is the
    smallest interface MTU. [proven: `<distro>-join`; nix-unit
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
  Traefik (stock distro Traefik under `distroDefaults` excepted).
- cert-manager; Flux or Argo installation; external-dns; Sealed
  Secrets, sealing keys included.
- OpenEBS and any storage provisioner; KubeVirt and CDI; Multus.
- Provider CCM deployments; a floating-address controller.
- Member-facing cluster DNS (D22).
- Application-plane secrets in clan vars (D35).

Not supported in the network design:

- Another CNI; Cilium tunnel mode of any protocol (D72); BIRD.
- L2 announcements, VRRP, Keepalived, a shared gateway VIP.
- A full-mesh fabric and a WireGuard link per remote machine (D51).
- iBGP, route reflectors, route servers.
- More than one routed-fabric membership per machine.
- Legacy iptables or kube-proxy rules (D55); servicelb in any mode (D42).
- Single-stack internals.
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
  global Services; MCS-API by default.
- Delivery of clan manifests through a distro's manifests directory;
  `cilium install`; HelmRelease adoption without Helm release storage
  (D40); helm-controller in the minimal base (D42).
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

- **IfState 2.5.1** (D61): declarative netlink reconciliation;
  runtime `!include` for secrets; hooks for DHCP; built-in ignores for
  routing protocols.
  <https://codeberg.org/routerkit/ifstate/src/tag/2.5.1>
- **Cilium 1.20**: native routing needs a routing daemon when nodes
  are not on one L2; multi-pool `CiliumPodIPPool`; LB IPAM; Node IPAM;
  BGP v2; ClusterMesh. The chart ships no `crds/` directory: the
  operator manages CRDs at run time (D40).
- **Cilium ClusterMesh API server 1.20.3** (D60): its etcd listens on
  `https://0.0.0.0:2379` with no dual-stack option, so control-plane
  exposure is IPv4 only.
- **Cilium and iptables** (D55): kube-proxy replacement and BPF
  masquerade need `install-iptables-rules=true`, through iptables-nft.
- **Cilium BGP** (D55): one local `::1` session for both families.
- **GitOps handoff** (D40): Flux prunes only its own inventory;
  server-side apply avoids field-manager friction; Argo adopts by
  tracking annotation.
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
- **WireGuard MTU**: overhead 80 bytes over IPv4, 96 over IPv6; the
  code subtracts 96; floor 1280.
- **go-httpbin** (mccutchen): the airgapped HTTP test workload.
- **hcloud-ip-floater** (costela): a floating-address mover; upstream
  is unmaintained, so fork, do not depend.
- **nix-topology**: a consumer may build diagrams from
  `clan.networkFacts`; never a dependency here (D57).
