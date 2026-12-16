# Decisions (repo-wide)

One row per decision. Each row states the CURRENT rule, after every
revision. The full original text, with its reasons and its history, is
the old `SPEC.md` §4 (git commit `07b4427`) (verbatim). Round summaries are
the old `SPEC.md` (git commit `07b4427`).

## 1. How to read this file

Status words:

| Word | Meaning |
| --- | --- |
| `planned` | Decided. Not in code. |
| `built` | In code. Checked by eval or nix-unit only. |
| `proven` | A VM suite or a check proves the behaviour. The row names it. |
| `superseded by <id>` | A later decision replaced it. |
| `revoked` | Dropped. No replacement in this repo. |

A suite's final marker is its name in upper case with `-` as `_` and
`_OK` at the end (`k3s-hostile` prints `K3S_HOSTILE_OK`). `<distro>` is
`k3s` and `rke2`. nix-unit tests live in `services/<svc>/tests/eval-tests.nix`.

Where each id family lives:

| Family | What it is | Where |
| --- | --- | --- |
| D1 to D114 | Repo-wide decisions | §2 below |
| H1 to H23 | Owner decisions of the target design | §3 below |
| K1 to K15, R1 to R11 | Findings of the hardening review (round G11) | §4 below |
| O1 to O11 | The owner's open questions, answered | `specs/target-design.md` (git commit `07b4427`) §4 |
| N.., U.. | netif decisions and use cases | `specs/netif.md` |
| G.., PR.., S.. | Gateway decisions, probes, slices | `specs/gateway.md` |
| K05, K10n, K28 .. | Verdict ids of `<distro>-hostile` | the suite body, `lib/kube-cluster/tests/vm/hostile.nix` |
| C01 .., R17 .., H01 .. | Verdict ids of `hostile-fabric`, `router` (its hostile phases), `netif-hostile` | each suite's test script |
| K-A.., R-A.., A1 .., I.., L.., P.., S.., T.. | Assertion, invariant, limit and probe ids of the target design | `specs/design-*.md` (git commit `07b4427`) |

## 2. Decisions D1 to D114

| Id | Status | Decision (current rule) | Area | Proof or check |
| --- | --- | --- | --- | --- |
| D1 | built | Cilium is networking, L7 policy and Hubble (owner, 2026-12-06). North-south L7 is never Cilium's: `gatewayAPI`, `ingressController`, `envoyConfig` and L7 Service load balancing are off for good (Envoy Gateway, day 2). The L7 proxy stays on: HTTP and DNS policy rules through Envoy as its own DaemonSet. D78 adds two exposure guards. | kube | the pkgs profile (`pkgs/cilium/values.nix`); `validateBundle` checks the rendered ConfigMap |
| D2 | revoked | Envoy Gateway as a clan-rendered base. It is a day-2 recipe. | kube | none |
| D3 | revoked | "Traefik removed". No entry in the record; D42 names it "old D3". Traefik is never clan-rendered. | kube | none |
| D4 | revoked | Ingress API deprecation posture. | kube | none |
| D5 | revoked | HAProxy edge proxy. Not the per-node kubeapi HAProxy, which stays (D76). | kube | none |
| D6 | revoked | Three-layer Gateway ownership. | kube | none |
| D7 | revoked | Default Gateway pair and `web` listener profile. | kube | none |
| D8 | proven | Pools: one scope (declared, cluster-wide) and two delivery modes (`node-bgp`, `shared-bgp`); an address that moves is a `floating` edge entry, moved by `floating-ip` (DP-K22), never a pool. A Service draws from a pool by `clan.lol/pool: <name>`. Part 2 removed the per-machine pools of node addresses, `node-fate-bound` and `external-class` (DP-K21). `public = true` marks a pool that is reached from outside. | kube | `<distro>-data-plane`; nix-unit `test_bundlePools`, `test_poolHoldsNodeAddress` |
| D9 | proven | Every fabric node runs FRR (bgpd, bfdd, Zebra). eBGP per adjacency with unique node ASNs, no iBGP. Cilium dials only its node-local FRR at `::1`, one session for both families. Cilium dials with the fabric's node ASN; only the Cilium ASN is hashed or pinned (D84). Foreign routers never peer with the fabric (D82). | fabric, kube | `routed-fabric`, `<distro>-data-plane` |
| D10 | proven | A private fabric pool `<instance>-fabric` is always rendered (D83) (`172.16.<id>.0/24`, `fd11:<id>::/64`). The ClusterMesh API VIP is the IPv4 address at host offset 79. No CoreDNS VIP. | kube | `<distro>-clustermesh-selective` |
| D11 | proven | `routed-fabric` is the flat layer-3 fabric and one trust domain per instance. Revised by D72: it is the only transport. | fabric | `routed-fabric` |
| D12 | proven | ClusterMesh API exposure follows D60 and D83: the internal VIP, ETP Local. | kube | `<distro>-clustermesh-selective` CM05 |
| D13 | proven | Route consumption by `access`. Kube nodes always get pod and VIP routes. `client`: fabric-pool VIPs only. `admin`: also pod blocks and the Service CIDR aggregates; no per-ClusterIP route (`bgp.advertiseClusterIPs` is gone, D89). Revised by D73: the spine enforces it; D86: only `admin` leaves reach a ClusterIP. | fabric | `routed-fabric`, `hostile-fabric` |
| D14 | built | Raw layer-4 workloads use plain `type: LoadBalancer` Services. Tenant objects. Since D78 they need source ranges. | kube | none of its own |
| D15 | revoked | One IP:443 rule set for all TLS modes. | kube | none |
| D16 | built | One cluster per node. | kube | fleet check, `lib/kube-cluster/fleet-checks.nix` |
| D17 | revoked | `gateway.classes` and `gateway.instances`. | kube | none |
| D18 | revoked | Fleet CA and browser trust. | kube | none |
| D19 | proven | One FRR configuration per host, rendered by `routed-fabric`. The kube services publish facts, never FRR text. | fabric | `routed-fabric`, `checks.frr-conf` |
| D20 | revoked | Fleet-wide east-west mTLS. | kube | none |
| D21 | built | The cluster domain is `cluster.local`. No option changes it. | kube | the Corefile in `bundle.nix`; no assertion found |
| D22 | planned | Member-facing DNS is day-2 (external-dns or the like). The repo renders no member zone, no private DNS service, no DNS VIP. | kube, fabric | nothing to prove: nothing is rendered |
| D23 | planned | Upstream `kubernetes` (kubeadm) is a first-class target. Not started. | kube | none |
| D24 | built | Clan-rendered in-cluster parts are CNCF projects (Cilium, CoreDNS). Host parts (FRR, WireGuard, HAProxy) are exempt. | kube | by construction |
| D25 | planned | RKE2 CIS by default. Today `profile` defaults to `null`; `profile = "cis"` is opt-in (D78). There is no `security.cis` option. | kube | opt-in proven: `rke2-v6only` (`RKE2_CIS_OK`) |
| D26 | built | Kubenix renders every clan manifest. Charts are inflated in the artifact flake at update time and committed. No IFD in this repo. | kube | nix-unit (render tests); `checks` run without builds |
| D27 | superseded by D42 | Rancher helm-controller off by default. | kube | see D42 |
| D28 | revoked | Clan-rendered flux-operator. Clan installs no GitOps controller (D43). | kube | none |
| D29 | superseded by D40 | Kustomization handoff. | kube | see D40 |
| D30 | planned | Hub to spoke API reach through ClusterMesh mirror Services `kube-api-<cluster>`. Not in code. Its VIP must not be offset 79. | kube | none |
| D31 | revoked | external-dns as an optional component. Day-2. | kube | none |
| D32 | revoked | OLM rejection record. | kube | none |
| D33 | proven | Topology role (`leaf`, `spine`), `access` are independent. One machine joins one fabric instance in one role. A kube node may be any of them. | fabric | `routed-fabric` |
| D34 | planned | Last three Kubernetes minors per distro; release tags only. Lives in external-systems/pkgs. Not checkable in this repo. | artifacts | none here |
| D35 | built | Clan vars hold the bootstrap plane only: CAs, tokens, kubeconfigs, ClusterMesh material, HAProxy check material. Application secrets are day-2. | kube | `lib/kube-cluster/vars.nix`; no lint found |
| D36 | superseded by D43 | Flux control-domain modes. | kube | see D43 |
| D37 | superseded by D43 | Hub credential plane. | kube | see D43 |
| D38 | planned | A read-only, no-secrets credential per cluster (`cluster-readonly`). Not in code. | kube | none |
| D39 | built | Two contracts: bootstrap and data plane. Everything else in the cluster is day-2 and never clan-rendered. | all | scope of the code |
| D40 | proven | One bootstrap bundle per cluster and one writer (D85): a oneshot on the `clusterInit` server applies it with server-side apply at every start of that server, on every deploy that changes it and on a repair timer (R23: every 5 minutes, force, so a hand edit is put back; an unchanged apply changes nothing), and prunes only its own labelled objects. The writer holds a Lease (`kube-system/clan-writer-<instance>`) while it applies and releases it when its units stop; another server made writer says `WRITER CONFLICT` until the Lease is free or expired. The bundle carries the guard copy (`kube-system/clan-guards`); every server's guards timer restores from that copy. Deploy the `clusterInit` server last. Writer lost: move `clusterInit` to a Ready etcd member (every server writes the started mark, R8; deploy the old init server first when it still runs). There is no off-ramp: Cilium and the guards are always Nix-owned (D43). | kube | `<distro>-single`; one writer `built` (nix-unit `test_bootstrapBundleWiring`, `test_writerAndRepair`); the repair and the Lease: DP-K30 |
| D41 | superseded by T14 | Node IPAM is the default for classless LoadBalancer Services. Explicit pools keep the VIP plane. Replaced by LB-IPAM pools only (`specs/use-cases.md` T14, probe 2). | kube | `<distro>-data-plane` |
| D42 | proven | A minimal base, with no option to leave it (`distroDefaults` is removed): no helm-controller work, no Traefik, no distro add-on, no servicelb. See DP-K15. | kube | nix-unit `test_distroRunsNoPackagedAddon`; `rke2-single` |
| D43 | decided | Cilium, its BGP and LB-IPAM objects and the guards are always Nix-owned and applied by the `clusterInit` server (owner, 2026-12-08, R23): many of their values come from Nix (CIDRs, ASNs, devices, MTU, fabric ranges, pools, the static policy path). GitOps owns the day-2 products only (D39 to D45), never these. No option hands them away (`bootstrap.apply` and `outsideIngress.policy` are deleted, DP-K12). Drift is reported by every server and repaired by the writer (DP-K30). The GitOps-neutral control domain (`controlDomain.role`) stays out of scope: nothing is in code. | kube | DP-K12, DP-K30 |
| D44 | superseded by specs/testing.md | Test-surface list. Several suites it names never existed (`specs/testing.md` §6). | testing | `specs/testing.md` |
| D45 | built | The shared library is `lib/kube-cluster/`. | kube | the tree |
| D46 | proven | One clan-rendered CoreDNS on every distro, in the bundle. Its Corefile imports nothing; `coredns.rewrites` folds into it (`coredns.helmValues` is gone, D84). | kube | `<distro>-single` |
| D47 | proven | One point-to-point WireGuard link per fabric adjacency, never one per remote machine. Stable `/32` and `/128` on a fabric loopback. Revised by D64 (allocations), D73 (link contracts), D77 (no fabric link has a 0/0 ACL). | fabric | `routed-fabric` |
| D48 | proven | FRR and Zebra own the routing control plane and the kernel routes. Cilium advertises to local FRR only. No BIRD. | fabric, kube | `routed-fabric`, `<distro>-data-plane` |
| D49 | proven | Cilium runs native routing, multi-pool, `auto-direct-node-routes = false`. The native-routing CIDRs are an option (`network.nativeRoutingCIDRv4/v6`, defaults `10.0.0.0/8`, `fd10::/16`); the pod and Service CIDRs must lie inside them (D89). The tunnel half is revoked by D72. | kube | `<distro>-data-plane` |
| D50 | superseded by specs/netif.md | The inventory owns host networking through `netif`. `specs/netif.md` is the authority where they differ. | netif | `specs/netif.md` |
| D51 | proven | Derived spine/leaf is the only topology. Spines relay with next-hop-self; leaves never relay. Two spines are the HA profile. No VRRP, no shared gateway VIP. MTU: underlay minus 80, floor 1280; the pod MTU is 16 below the smallest link (T22, DP-F16). | fabric | `routed-fabric` (spine failure and restore) |
| D52 | built | The service name is `routed-fabric`. Its topology rules are D33, D56, D59. | fabric | the tree |
| D53 | superseded by specs/netif.md | netif is multi-link and multi-instance. Still current here: a machine joins at most one `routed-fabric` instance. | netif, fabric | `specs/netif.md`; eval assertion |
| D54 | proven | ClusterMesh: full peering by default inside one fabric instance. Selective peers are explicit, symmetric, not transitive, and bound the route policy. Separate fabric instances never mesh. The mesh group is the fabric instance: no `meshGroup` option (D84). | kube | `<distro>-clustermesh-selective` |
| D55 | proven | The host firewall is nftables only; kube-proxy off. Cilium's datapath rules are on (`install-iptables-rules = true`, set in the pkgs profile, D95): iptables-nft, so native nftables tables in the kernel, no legacy x_tables. KPR, BPF masquerade and the L7 proxy's TPROXY rules need them (netkit refuses BPF TPROXY). | kube | `<distro>-data-plane`; probe 1206 P4 |
| D56 | proven | Two roles, `leaf` and `spine`, no default. `access` is a setting, not a role. | fabric | `routed-fabric` |
| D57 | built | `clan.networkFacts`: versioned, non-secret, read-only facts per node. No nix-topology dependency. Revised by H9: schema version 1. | all | nix-unit; no VM suite |
| D58 | built | `node_transport` is the only seam between routed-fabric and the kube services. `network.fabric` names the routed-fabric instance, and a cluster reads that instance's export (D84: no `service`, `instance`, `port` or route-exchange field; the endpoint is a bare address). Revised by D72 (no mode field), D71 (devices), D77 (`outside` interfaces), H9 (schema version 1), D83 (no exposure capabilities), D84. | fabric, kube | nix-unit (third-party transport, `services/k3s/tests/eval-tests.nix`) |
| D59 | proven | Roles are `leaf` and `spine`. The graph is derived: every spine pair is adjacent; a leaf attaches every spine unless it names a subset. Revised by H9: schema version 1. | fabric | `routed-fabric` |
| D60 | proven | ClusterMesh placement (`voters`, `workers`, `all`, `labels`). The control-plane endpoint is IPv4 only. Revised by D78 (LoadBalancer type and source ranges), H9 (`kube_cluster` schema version 1), D83 (one exposure: the internal VIP; `auto`, `node-port` and `external-load-balancer` are gone), D84 (peers dial `mesh.exposure.vip4`; no `published` list). | kube | `<distro>-clustermesh-selective` |
| D61 | superseded by specs/netif.md | IfState 2.5.1 is the only static network renderer in IfState modes (netif N2, N5, N6). `wireguard-mesh` left with D72. | netif, fabric | `netif`, `netif-dhcp`; `specs/netif.md` |
| D62 | built | `org-pkgs` owns artifacts and shared inputs. VM suites never enter `checks`. | repo | `checks` are static only |
| D63 | proven | BGP and BFD are never open globally, also not to a local user: only root and FRR send BGP or BFD on a fabric link, and BGP on a Cilium member's loopback is root's (R6, 2026-12-08; `hostile-fabric` F34 is `built`). Timer profiles `site` and `wan`. No DelayOpen (DP-F31). A hard prefix limit per family on every session (DP-F5). Graceful restart covers a bgpd restart only. A hostname endpoint is an eval error. Per-adjacency overrides bind both ends. The deploy target never names a fabric address. Revised by D73 (sessions per link), D75 (`firewall.trust` gone), D77 (`externalTransit`, `sourceReturn` gone). | fabric | `routed-fabric`, `k3s-v6only` (its FRR phases), `hostile-fabric` F34 |
| D64 | proven | Fabric loopbacks, ASNs, ports and transfer prefixes are public clan vars, generated once. A collision is an eval error that names the generator. The `wireguard-mesh` half left with D72. Keys: D77. | fabric | `routed-fabric` (`ROUTED_FABRIC_ALLOCATED_OK`) |
| D65 | built | `remote-builder` is a fleet utility outside the cluster contracts. Contract: `specs/remote-builder.md`. Redesigned in part 2 (H18): an own sshd per instance, named trust, a slice. Hardened (DP-B4): every key line `restrict` with the forced command, modern algorithms and ed25519 keys only, a sandboxed sshd unit; the slice is one per machine (the instances of a machine set the same `resources`); the CI key is one more key of the instance, with its trust. | remote-builder | nix-unit; the `remote-builder` suite |
| D66 | built | The repo follows the org standard: one `org-pkgs` input, devenv shell, org CI, `clanTests` on the org runner. Current numbers (code): 57 suites, 45 min timeout. | repo | `checks.lock-sync`, `checks.treefmt` |
| D67 | proven | Clusters run on an IPv6-only underlay and stay dual-stack inside. | kube, gateway | `<distro>-v6only`, `<distro>-clat` |
| D68 | built | `router` and `nat-gateway` are governed by `specs/gateway.md`. Both services exist. | gateway | `specs/gateway.md` |
| D69 | proven | NodePorts answer on the node addresses only (`nodePort.addresses`). Revised by D78: the list cannot be overridden. | kube | `<distro>-clat` (`CLAT_NODEPORT_OK`); nix-unit `test_nodePortAddresses` |
| D70 | proven | CoreDNS replicas never share a node in a cluster of two or more members. | kube | `<distro>-ha`; nix-unit `test_coreDNSSpread` |
| D71 | proven | The kube services render Cilium's `devices` from the transport and from netif facts. A VPN link in `devices` is an eval error. | kube | `<distro>-clat`, `nat-gateway-kube`, `router-kube` |
| D72 | proven | Native routing only. Cilium tunnel mode and `wireguard-mesh` are removed (tag `tunnel-mode-final`). | all | `k3s-v6only` (`K3S_FRR_FAILURE_OK`); tunnel override is an eval error |
| D73 | proven | One link contract per adjacency (`sources`, `destinations`) feeds the WireGuard ACL, the BGP filters and the guard table `inet routed-fabric-<instance>`. FRR does not start without the table. | fabric | `hostile-fabric`; nix-unit `test_contractMirror` |
| D74 | proven | Guard table `inet kube-<instance>`: the pod and Service CIDRs are reached only by fabric links, pod links, loopback and declared inside links. The rke2 supervisor answers members only. | kube | `<distro>-hostile` |
| D75 | proven | Fabric options are typed. `firewall.trust` is gone. Pinned loopbacks lie in their pool. A member originates only its own pools. The fabric's pools are `unreachable` until BGP says otherwise. | fabric | `hostile-fabric` (its fail-closed phases) |
| D76 | proven | `network.fabric` is required: the routed-fabric instance name (D84). HAProxy fronts bind loopback only. One firewall matrix by source; no link is trusted. | kube | `<distro>-hostile`; nix-unit `test_readmeQuickStart` |
| D77 | superseded by D82 | A transit tunnel was its own outside link (`border.transit`). Kept: a key pair per end and a preshared key per fabric link, consumption by pool, the export `fabric_origin`. The tunnel is gone (D82). | fabric | see D82 |
| D78 | proven | Join tokens carry the CA pin. Pods refuse the outside unless labelled `clan.lol/outside=allow`. Service fronts answer their source ranges only. The init decider asks every member; an etcd directory counts as data only after a good start of this server (the started mark), so a failed join made `clusterInit` asks the members and never founds. Pod Security `baseline` and an audit log by default. | kube | `<distro>-hostile`, `<distro>-decider`, `rke2-v6only` (CIS profile) |
| D79 | proven | The fabric origin is an allowed source of a Service front, never a default one. Under rke2's CIS profile a Cilium policy admits ClusterMesh peers. | kube | `router-kube` ("H21"); nix-unit `test_serviceSourcesFabricOrigin`. ClusterMesh under CIS is not booted |
| D80 | proven | `cilium.version` picks one Cilium release that org-pkgs ships (`lib.cilium.versions`); the default is the org-pkgs default. It is set on the cluster, never per machine. An upgrade stages the new images on a node before the new manifest is applied. FRR keeps a restarting Cilium agent's routes for 300 s, the time Cilium advertises (`lib/kube-cluster/graceful-restart.nix`); fabric sessions keep 60 s. The upgrade suite names no release: it goes from the release just below the default to the default. | kube | `<distro>-cilium-upgrade`; nix-unit `test_ciliumVersion` |
| D81 | built | Cilium agent (9962), operator (9963), Envoy (9964) and Hubble (9965) serve Prometheus metrics on host ports. No `ServiceMonitor`, no CRD. The node firewall keeps them closed until a row names the scraper (D97). | kube | probe run V (`specs/evidence/2026-12-03/`); probe 1206; nix-unit `test_yamlPlainScalarOverLines` |
| D82 | built | routed-fabric has no border: no upstream BGP session, no owned prefixes, no transit tunnel, no proxy NDP. Outside traffic for a cluster enters by the `edge` service (`specs/edge-ecmp.md`): an entry on a border's uplink, spread over edge tunnels. A pool with `public = true` is no fabric space. Supersedes D77's tunnel, H5, H11, R7, R9 (part 2 plan §3.2). | fabric, edge | nix-unit `routed-fabric`; `<distro>-data-plane` (VIPs seen by a fabric spine outside the cluster); `<distro>-edge` |
| D83 | built | ClusterMesh is reached on the internal VIP only, and every cluster has its private fabric pool and BGP. The options `mesh.exposure`, `mesh.nodePort`, `fabric.enable` and `bgp.enable` and the `node_transport` capabilities `internalLoadBalancer` and `nodePort` are removed: a cluster always rides routed-fabric (D72), so the private pool always exists (owner, 2026-12-04). `<distro>-clustermesh-nodeport` is deleted. | kube | nix-unit; `<distro>-clustermesh-selective` |
| D84 | proven | Cleanup of options that only ever had one value and of export fields nobody read (owner, 2026-12-05). The BGP plane is always on; Cilium dials the fabric's node ASN (no `bgp.hostASN`). `network.fabric` is the routed-fabric instance name; the mesh group is that instance (no `meshGroup`). `coredns.helmValues`, the `routed_fabric` export, routed-fabric's `port`, `firewall.openPort` and per-adjacency `port`/`underlayMtu`/`timerProfile` are gone; the transfer pool, port range, default underlay MTU and `maxServiceRoutes` are constants. `kube_cluster` keeps only the fields consumers read. The kube vars generators are `kube-*` (were `rancher-*`). | kube, fabric | nix-unit; the full VM run of PR #63 |
| D85 | built | One bundle writer (owner, 2026-12-05): only the `clusterInit` server applies and prunes the bundle; its apply stores the guard objects (admission policies and bindings, the guard CCNPs) and Cilium's Nix-owned objects (R23) in one ConfigMap `kube-system/clan-guards`. Every server's guards timer applies the guards from that copy with server-side apply (R20: a missing or edited guard is put back), never from its own generation, verifies by behaviour (DP-K11) and reports Cilium drift against the copy (DP-K30). A missing copy fails loudly (L2). A generation stamp was rejected: a clock or a commit time is neither deterministic nor monotonic; the bundle id (`clan.lol/config-hash`) only tells whether live objects and the copy are of one apply. | kube | nix-unit `test_guardCopy`, `test_guardsKeeperWiring`; `<distro>-hostile`, `<distro>-ha` |
| D86 | built | An `admin` leaf reaches every pod and every ClusterIP (owner, T19). The pod guard admits the admin leaves' exact addresses (both families) as a source class; the destination guard of the tcx source filter, first on every Cilium link, passes a packet to the Service CIDRs only from an admin leaf, so the sender is judged before Cilium answers a ClusterIP and SNATs it to a remote backend. `member` and `client` leaves stay refused on every path. Cilium DSR was rejected (header bytes on full-MTU links, asymmetric replies, UDP still SNATed). | kube, guards | nix-unit `test_outsidePolicyAdmitsAdmins`, `test_adminReachesAll`, `test_destinationGuard`; `<distro>-hostile` |
| D87 | built | The Cilium datapath (owner, 2026-12-05): netkit, BPF host routing set explicitly, socket LB on, the bandwidth manager with BBR, BPF TPROXY off (netkit refuses it); BGP and LB-IPAM resources on `cilium.io/v2`. A datapath check on every node fails visibly when the agent runs anything else; `cilium.helmValues` cannot switch these off. Kernel at least 6.7 (an assertion). | kube | nix-unit `test_ciliumDatapathProfile`; `<distro>-single`; probe `rke2-single` 2026-12-05 |
| D88 | built | Admission round 2: a `hostPort` off the host network is refused in every namespace, `kube-system` included; the `status` subresources of pods, Services and namespaces are judged for annotations and the pool label; the re-judge reports a Service a mutating policy would change; `clan-no-helm-charts` admits the update of an object being deleted; `nodePorts.admission` is gone (every policy renders always). | kube | nix-unit `test_admissionHostPortsStatusHelm`, `test_serviceSources`; `<distro>-hostile` |
| D89 | built | Options round 2 (owner, 2026-12-05). Removed: routed-fabric `maximumPaths` (R8), netif `endpointSources`, guards `lockdown.tcpPorts`, the other distro's `packages.*`, `bgp.advertiseClusterIPs`, `nodePorts.admission`. Added: routed-fabric `drained` and `underlayMtu`; edge per-entry `allow` and `slot`; `host_service` `protocol`; kube `nodeTaints`, `registries`, `network.nativeRoutingCIDRv4/v6`. Not chosen: etcd snapshots to S3, typed floating-ip addresses. | all | nix-unit per service |
| D90 | built | No cloud controller on rke2 either: `disable-cloud-controller` and the kubelet's `node-ip` from the inventory (DP-K16). | kube | nix-unit `test_noCloudController`; probe `rke2-single` 2026-12-05 |
| D91 | built | The fabric hashes per flow (L4, both families) on every member; a deploy never drains (`fabric-drain` is not restarted on a change) and a planned drain is the persistent `drained` setting. | fabric | nix-unit `test_multipathHashPerFlow`, `test_drainedSetting`; `routed-fabric` F41, F42, F45 |
| D92 | built | Edge and floating-ip round 2: the border's router id is its own slot; anchors from a /16 and reply tables at 2^28 plus a slot, with an optional pin; the uplink opens no connection to a tunnel address; the decider judges a Lease on its own monotonic clock and re-asserts its anchor every tick. | edge, floating-ip | nix-unit `edge`, `checks.floating-ip-decider`; `<distro>-edge` E32 |
| D93 | built | Test honesty (owner, 2026-12-05): `checks.contract` also requires every verdict id a proof cell cites to be mapped to that clause, and a `proven` clause to have a mapped verdict or a named check; suites that share a shape are merged (one boot fewer each) with every verdict id kept: `<distro>-join` into `<distro>-v6only`, `<distro>-host-services` into `<distro>-hostile`, `hostile-router` into `router`, `routed-fabric-fail-closed` into `hostile-fabric`, `netif-match` into `netif`, `netif-containers`, `netif-vmhost` and `netif-registry` into `netif-owners`, `netif-wifi` into `netif-modes`. | this repo | `checks.contract` |
| D94 | proven | An edge tunnel takes entry addresses only, judged ahead of Cilium: the tcx source filter has a per-link admit list (`clanServices.guards.sourceFilter.admit`, the link joins the filtered links), and the edge service gives each backend tunnel and the self link's backend end the entry addresses, its own addresses, IPv6 link-local and multicast. Found by E73 (2026-12-06): Cilium handed a packet for a pod's own address to the pod past netfilter, and the clusterwide policy admits `world` to a pod labelled for the outside. | edge, guards | nix-unit `test_tunnelAdmit`, `test_sourceFilter`; `<distro>-edge` E70 to E73 |
| D95 | built | The pkgs profile (`pkgs/cilium/values.nix`) is the single source of every static Cilium value (owner, 2026-12-06). clanServices sets only per-cluster facts: cluster name and id, the API endpoint, `devices`, the direct routing device, NodePort addresses, MTU, the native-routing CIDRs, operator replicas and the mesh size. `cilium.helmValues` may name those keys only. `validateBundle` checks every promise on the rendered ConfigMap, so a pkgs change that breaks one fails at eval. The `ipam.mode: kubernetes` override is gone. | kube | nix-unit `test_ciliumValues_perClusterOnly`, `test_ciliumConfigStaticProfile`, `test_ciliumDatapathProfile`; `<distro>-single` |
| D96 | built | Hubble, Relay and UI always on, no off switch, mesh-wide (owner, 2026-12-06). TLS from clan vars: one Hubble CA per mesh group (`kube-hubble-ca-<group>`) and per cluster a server certificate (`*.<cluster>.hubble-grpc.cilium.io`) and Relay's client certificate (`kube-hubble-<cluster>`), applied before the bundle by the clusterInit server. Every node opens 4244 to the pod ranges of every cluster of its mesh group (a node firewall row). The UI has no auth and stays a ClusterIP Service; exposing it is day 2 through Envoy Gateway with auth. Flows redact URL queries, user info, `Authorization` and `Cookie`; metrics carry workload labels only. Relay starts before the mesh is up and was never told of a peer's nodes, though the agent listed them (Cilium 1.20's node manager tells its subscribers of a new node only when the node's ipcache update wins, `dpUpdate`; a new subscriber gets every node: a Relay restart fixed it every time, VM runs 2026-12-08/09). So every server of a cluster with peers runs `<prefix>-<instance>-hubble-peers` every 5 minutes: the holder of the kube-controller-manager Lease restarts Relay when it was never told of a node the agent holds, whatever that node's state (`HUBBLE RELAY RESTARTED`); a Relay that lists every node is left alone (CM06). | kube | `<distro>-single` K37; `<distro>-hostile` K29 (a pod reaches 4244 and gets no data without the client certificate), K107 (Relay gives a pod without a certificate of the Hubble CA no TLS session and serves no plaintext port; control: the UI's client certificate gets one); `<distro>-clustermesh-selective` (`…_CLUSTERMESH_HUBBLE_OK`); probe 1206 part B |
| D97 | built | Monitoring (owner, 2026-12-06): exactly one server per instance, no HA. What Nix deploys is scraped; what GitOps deploys pushes (remote-write stays the day-2 path). Tier A, no credential: the targets' node, FRR, WireGuard and systemd exporters, and every node's Cilium (9962–9964), Hubble (9965) and, on servers, etcd (2381, bound to loopback and the fabric addresses). Tier B: the kubelet's `/metrics`, cAdvisor, resource and probes and the API server's `/metrics`, read with a client certificate of the cluster's client CA (`O=clan-monitoring,CN=clan-monitoring`, a clan var) whose ClusterRole reads metrics only. Every port is a node firewall row for the server only. Alertmanager runs without its cluster port. Review 2026-12-08: pods push to a write-only front that sets their cluster label (R13, `specs/host-services.md` §9.6); a minimal alert rule set, one webhook receiver and a clan state probe on every target (R33, §9.7). | monitoring, kube | nix-unit `monitoring`; `monitoring` M20–M25 |
| D98 | built | The ClusterMesh runs on fabric IPv4; the underlay may be IPv6-only (B9 closed, not built). clustermesh-apiserver's etcd listens on IPv4 only upstream (`0.0.0.0:2379`, hardcoded), and inside the fabric every member is dual-stack. | kube | `specs/kube.md` §7 |
| D99 | built | No Cilium XDP acceleration (owner, 2026-12-07): `loadBalancer.acceleration = "disabled"`, stated in the pkgs profile, checked on the rendered ConfigMap. `native` makes every agent fatal (WireGuard links in `devices` take no driver XDP); `best-effort` and `testing-only` translate a ClusterIP at the driver, ahead of the source filter's destination guard (DP-F21), and drop a remote backend's packet in the redirect into WireGuard; an `externalTrafficPolicy: Local` Service (every public one) is handed to tc anyway. XDP on a border's uplink, by a program of our own, stays open. | kube | `validateBundle` (D99 check); nix-unit `test_ciliumDatapathProfile`; probe `specs/evidence/2026-12-07/probe-xdp.md` |
| D100 | proven | Cilium tuning-guide items chosen at cluster creation (owner, 2026-12-07): the CT clock from jiffies (`bpfClockProbe`), per-CPU CT and NAT pools (`bpf.distributedLRU.enabled`) with the maps sized from 1 % of the node's memory (`bpf.mapDynamicSizeRatio = 0.01`; about 330 MiB on 32 GiB, Cilium's minimum sizes on small nodes). Stated in the pkgs profile, checked on the rendered ConfigMap; the datapath check also compares the clock source. A switch on a running cluster recreates the CT maps and misreads their timestamps: change them only with a new cluster. | kube | `validateBundle` (D100 check); nix-unit `test_ciliumDatapathProfile`; `<distro>-single` K93, K94c, K94d |
| D101 | proven | Host tuning is a clan service of this repo, `host-tuning` (owner, 2026-12-07): a consumer tunes its machines from the inventory with no `modules` input. One instance per machine; sysctls at plain priority (a `lib.mkDefault` elsewhere loses). It refuses at evaluation what would touch the Cilium datapath or another qdisc owner (DP-H4) and never writes a forwarding, reverse-path, redirect or ARP sysctl. | host-tuning | `specs/host-tuning.md`; `host-tuning` HT01 to HT20; HT30 in `<distro>-{data-plane,hostile,edge}`; nix-unit `host-tuning` |
| D102 | proven | Headscale is a clan service, `headscale` (owner, 2026-12-13): Headscale serves its own TLS (Let's Encrypt TLS-ALPN-01 or files; no proxy; a Cloudflare Origin CA certificate is no option), one server per instance, one Headscale and one tailscaled per machine. Clients join with a reusable pre-auth key in a shared prompted clan var (filled from 1Password); another clan joins with a client-only instance (`loginServer`) and a key of its own user. A subnet router forwards from `tailscale0` only into the guard groups it names (`forwardTo`); the generated policy approves the instance's routes for the instance's user only. | host services | `specs/headscale.md` §8: suite `headscale` (`HEADSCALE_OK`), nix-unit |
| D103 | proven | A `floating-ip` candidate on Hetzner Cloud names no server id (2026-12-15): `target` is null by default and the decider reads the server's own id from the metadata service (`instance-id`) when it starts; an explicit `target` wins; Robot and an own provider program still need it (eval error). Why: infra repos stop committing provider server ids as facts (external-systems/infrastructure's terranix design: facts hold only addresses and prefixes), and a rebuilt server gets a new id without a change in any repo. A decider that cannot read its id exits with the reason and moves nothing. | floating-ip | `specs/floating-ip.md` §3, §4 item 11; `checks.floating-ip-decider` (own-target cases), `checks.floating-ip-contract`; nix-unit `floating-ip` `test_config`, `test_assertions`; `floating-ip` F04 |
| D104 | planned | An edge entry per provider, each with its own public pool (owner, 2026-12-15; external-systems/infrastructure D49, org-pkgs "Terranix design"). Three parts: (1) `floating-ip` gets an `aws` provider that moves an entry between the borders' network interfaces through the EC2 API (an IPv6 prefix with `AssignIpv6Addresses`, an Elastic IP with `AssociateAddress`), with the borders' own IAM user key as a clan var; (2) an IPv6 entry may be a /80 (what AWS delegates to an interface), not only a /64; (3) superseded by D106: a cluster is one site, so a public pool belongs to one site already and needs no region rule; the first text was "a public pool's Services are advertised only by the nodes of the pool's region (`topology.region`) with the external traffic policy `Local`, unless a Service opts out". Parts 1 and 2 stand, and are built after a first field cycle with an AWS cluster beside a Hetzner cluster (was: AWS workers in a Hetzner cluster). Why: AWS has no floating IPv6, speaks no BGP with instances for public traffic and has one target per VPC route, so one holder with ECMP inside the fabric is the model that carries over; traffic leaving AWS is billed, so each side's ingress stays on its own nodes by default. | edge, floating-ip, kube | none yet |
| D105 | planned | Transport (owner, 2026-12-15): the host WireGuard fabric (`routed-fabric`) stays the only transport, also for autoscaled nodes and on a provider's private network. Cilium's encryption stays off. XDP stays off (D99 stands, with one more reason: XDP only speeds up Service traffic that a node forwards to another node, that traffic would leave the node unencrypted, and `externalTrafficPolicy: Local` (DP-K2) removes the case). Node addresses stay fabric loopbacks; native routing, pod routes by BGP, edge ECMP, BGP pools and the ClusterMesh are kept. Cilium's own WireGuard was probed as the transport on a source-checked IPv4 network and rejected: pod to pod worked, every path that involves a node failed until node encryption ran on every node with the control-plane exception removed, a forwarded NodePort lost the client's address, and a Service address by BGP was not reachable under a strict source check (`specs/evidence/2026-12-15/run-a.md` P1, P2, P5, P6). From this session's reading, not probed here: node encryption is beta upstream, and Cilium issue 44915 (multi-pool). Kept from the probe: its join model (a node publishes its key, its peers add it, P3) is the model for elastic leaves (D110). | fabric, kube | `specs/evidence/2026-12-15/run-a.md` (a plain NixOS probe, not the clan services) |
| D106 | planned | Sites, and one cluster per site (owner, 2026-12-15). A site is one provider plus one network zone or region: Hetzner `eu-central` (hel1, fsn1 and nbg1 together), one AWS region. A provider's private network cannot cross sites. One cluster per site; clusters are joined by the ClusterMesh over the fabric (D83, D98). A Service is local to its cluster by default; an annotation makes it global, with local backends preferred. A public pool belongs to one cluster, so each site's ingress stays on its own nodes. Supersedes D104 part 3. Mixed clusters (DP-K19) still work and stay proven; they are no longer the shape the owner's fleets use. | kube, edge | none yet; topology only, with existing options (phase 1, D114) |
| D107 | planned | Underlays (owner, 2026-12-15). Inside a site the fabric's links run over the provider's private network, in a range outside `10.0.0.0/8`. Between sites they run over public IPv6 between edge nodes (D108). No provider peering product. Every node has a public IPv6 address with inbound closed except what its role needs: egress, SSH from the admin addresses, cross-site links. A public IPv4 address only on edge nodes. "No public address at all" is no goal, and so there is no IPv4 NAT gateway role for such nodes; IPv4 egress of an IPv6-only node stays NAT64 and CLAT (`specs/gateway.md`). From Hetzner's documents, not field-checked: its private network is IPv4-only, routed, source-checked, MTU 1450 (limit L14). | fabric, netif | none yet; field checks of external-systems/infrastructure |
| D108 | planned | Edge nodes (owner, 2026-12-15). A few small public edge nodes per cluster are the fabric spines, the edge borders and the NAT64 gateways. Managers (the cluster's servers) become private leaves. One edge entry per cluster, moved by `floating-ip`: a floating IP on Hetzner, a reserved `/80` (optionally an Elastic IP) on AWS (D104 parts 1 and 2). Before: managers were the spines and borders, with IPv4. | fabric, edge, floating-ip, nat-gateway | none yet; topology only (phase 1, D114) |
| D109 | planned | Static and elastic nodes (owner, 2026-12-15). A static node is a clan machine: edge nodes, managers, base workers. An elastic node is an anonymous leaf from one NixOS image per node class: no clan vars, replaced, never updated in place. The ingress tier stays on static nodes; an elastic node is no edge backend at first. | kube, fabric | none yet; `specs/elastic-leaves.md` |
| D110 | planned | Elastic leaves: a proposal, to be proven in VMs before any clause changes (owner, 2026-12-15; `specs/elastic-leaves.md`). The node runs FRR like a static leaf. At boot it makes a WireGuard key and presents key and join token to the spines of its site over the private network. Each spine adds one link with the link contract of a static Kubernetes leaf (D73). Loopbacks, link addresses and the AS number are derived from the node's provider private address, which is unique and vouched for by the provider's source check (a reviewed exception to D64 for elastic leaves only). The Kubernetes BGP config and the node firewall take one address range per node group. A spine removes a silent link. A small controller deletes the Node object of a vanished server. No part is built or probed. | fabric, kube | none yet; a probe suite first (AGENTS.md: a design question starts as a probe) |
| D111 | planned | Trust of an elastic node (owner, 2026-12-15). The join token is the cluster's agent token, handed to the node in the provider's user data. It is the trust anchor of an elastic node: whoever holds it and sits on the site's private network can join as a leaf (limit L13). Pods must not reach the metadata service, which serves the user data (DP-K17 already keeps pods off it; the proof on an elastic node is owed). | kube, fabric | none yet |
| D112 | planned | Autoscaling (owner, 2026-12-15): Karpenter is the target on both providers; Cluster Autoscaler is the simpler fallback. An infra repo's tofu owns the envelope (network, firewall, image, credentials); the autoscaler owns the nodes; an elastic node carries the stack's label so a teardown check finds it. Consequences the owner accepts: a Hetzner cluster runs Hetzner's cloud controller, which the community `karpenter-provider-hetzner` needs, and an AWS cluster puts an IAM role on its nodes. Open, and a conflict until phase 3 decides (§5): DP-K16 and the contract's §6.1 say no cluster runs a cloud controller. Unverified: whether Hetzner's cloud controller overwrites the node address; Karpenter on AWS outside EKS with static controller keys and an empty node role. | kube | none yet |
| D113 | planned | Outside hosts (owner, 2026-12-15; later than phase 3). A machine on a site's private network that runs none of this repo's services is declared as a host in the infra repo's fleet. It reaches an internal Service pool through a provider route to one node; pods reach it through their node's private address. No design yet. | kube, fabric | none yet |
| D114 | planned | The order of work for D105 to D113 (owner, 2026-12-15). Phase 0: live cycles of the waiting infra branches (external-systems/infrastructure). Phase 1: one cluster per site, the mesh, the fabric over the private network, private managers behind edge nodes: topology only, with existing options. Phase 2: elastic leaves, the spec first, then the VM proof. Phase 3: Karpenter on Hetzner, then on AWS. Later: outside hosts. Every promise of `specs/data-plane-contract.md` stays; mechanisms change for elastic leaves; the new stated limits are L13 to L15. | all | `specs/data-plane-contract.md` §11, §13 |

## 3. Owner decisions H1 to H23

Defined in round 61 (the old `SPEC.md` (git commit `07b4427`)). Code comments cite
them as "SPEC.md H..".

| Id | Status | Decision | Built as |
| --- | --- | --- | --- |
| H1 | built | Best design first. Tests prove behaviour and may be rewritten. A safety behaviour is never dropped. | `specs/testing.md` §2 |
| H2 | superseded by H13 | NodePorts answer members only by default. | D78 |
| H3 | proven | Inside links: the fabric's own, the CLAT and NAT64 links always, a router zone only with `fabric = true`. | D73, `hostile-fabric` |
| H4 | proven | `access` is enforced on the spine. | D73, `hostile-fabric` |
| H5 | revoked | routed-fabric originated no `ownedPrefixes`. The border is gone (D82). | D77 |
| H6 | proven | netif ignores DHCP classless routes unless a link opts in. | `specs/netif.md`, `netif-hostile` |
| H7 | built | The README quick start evaluates. | nix-unit `test_readmeQuickStart` |
| H8 | built | A rogue RA between two LAN neighbours is out of scope for the router. A documented limit. | `specs/gateway.md` |
| H9 | built | Every export and fact schema is version 1. No migration. | code: every `schemaVersion = 1` |
| H10 | built | The target design is the direction: allow-lists, not drop-lists. Open: fabric step 9, gateway step 7. | `specs/target-design.md` |
| H11 | superseded by D82 | A transit tunnel was its own outside link. The edge tunnel of the `edge` service replaces it. | D77 |
| H12 | proven | A non-member never reaches a pod, also on a kube spine. | D78 (`clan-outside-to-pods`) |
| H13 | proven | No custom eBPF. Every outside-facing Service is a LoadBalancer with source ranges. | D78, D79 |
| H14 | proven | Pod Security: enforce `baseline`, warn `restricted`. | D78 |
| H15 | proven | netif: a new configuration proves itself or the machine stays on the last good one. | netif N51, `netif-guard` |
| H16 | proven | No `accept_dad = 0`. `arp_ignore = 1`, `arp_announce = 2`. | D75, netif N53 |
| H17 | proven | A CLAT host forwards IPv6 only for the CLAT and declared `forwardLinks`. | gateway G28, `nat-gateway-hostile` |
| H18 | built | remote-builder is redesigned (part 2, slice 12). The change in external-systems/home is its own PR, by the owner's go. | `specs/remote-builder.md` §8 |
| H19 | built | Every hostile verdict has a positive control. A missing control fails the suite. | `specs/testing.md` §3 |
| H20 | proven | No GTSM on fabric sessions. Sessions are pinned by link, peer address and own address. | D73 |
| H21 | proven | A host of a router zone with `fabric = true` is `world` for Cilium. | D78, D79, `router-kube` |
| H22 | proven | The ClusterMesh API Service is a LoadBalancer with source ranges. | D78, `<distro>-clustermesh-selective` (DP-K2 verdicts) |
| H23 | built | CoreRAD is the router's RA daemon. radvd is a test fixture only. | `specs/gateway.md` |

## 4. Review findings K1 to K15 and R1 to R11

Findings of the hardening review, round G11 (round 58 in
the old `SPEC.md` (git commit `07b4427`)). All are fixed. Each fix is part of a
decision above.

| Id | Fix (current rule) | Lives in |
| --- | --- | --- |
| K1 | A machine holds only the secrets its role reads. | `specs/kube.md` §8 |
| K2 | Cluster ports open by source, from one matrix. | D76 |
| K3 | The init guard fails closed. Replaced by the init decider. | D78 |
| K4, K5, K8 | The bundle is re-applied on change, prunes its own objects, retries are bounded. | D40 |
| K6, K7, K9, K11, K12, K14, K15 | CIDR, voter and name assertions; two servers refused; k3s secrets encryption; rendered keys cannot be overridden; HAProxy stats on loopback. | `specs/kube.md` §11 |
| K10 | Admin certificate 365 days; random serials; rke2 stages a new CA set. | `specs/kube.md` §8, §9 |
| K13 | k3s and rke2 are one implementation, `lib/kube-cluster/service.nix`. | `specs/kube.md` §1 |
| R1 | A spine pair carries one transit set, the same on both ends. | `specs/routed-fabric.md` §6 |
| R2 | Graceful restart covers a bgpd restart only. | D63 |
| R3 | Route limits are hard per family, counted from the contract; a session over its limit is torn down and restarts after five minutes (DP-F5). | D63 |
| R4 | A hostname endpoint is an eval error. | D63 |
| R5 | The fabric is no trust zone. | D63, D75 |
| R6 | Per-adjacency overrides bind both ends. | D63 |
| R7 | External transit ends on its border. Replaced by the `edge` service: an entry ends on an edge border, never on the fabric. | D82 |
| R8 | No `maximum-paths` line: FRR's eBGP default (its compile-time limit, 64) is the width; a rendered default makes every reload's diff non-empty. No option (2026-12-05). | D63 |
| R9 | Revoked with the border (D82). An edge border takes no route from the provider. | D82 |
| R10 | One shared prefix-list per distinct set. About 30 adjacencies per machine is the supported size. | D63 |
| R11 | Pod route length comes from the cluster's `podMaskSizeV4/V6`. | D63 |

## 5. Contradictions and gaps

Decisions that conflict:

- D112 accepts Hetzner's cloud controller in a Hetzner cluster with
  Karpenter. DP-K16 and the contract's §6.1 say no cluster runs one.
  Both stay as written until phase 3 (D114) decides; nothing is built.
- D110 derives an elastic leaf's addresses and AS number from its
  provider address. D64 says clan vars allocate them. D64 stays the
  rule for static members.
- D25 says "CIS by default". The code and D78 say opt-in. D25 stays `planned`.
- D58 and the round-17 text say `node_transport` schema version 2; D57
  and D59 say `networkFacts` and `routed_fabric` version 2; D60 says
  `kube_cluster` version 4. H9 reset all of them to 1. The code says 1.
- D11 says "`wireguard-mesh` is a supported tunnel transport". D72 removed it.
- D47 and D51 allow a 0/0 crypto ACL on an external-transit adjacency.
  D77 said no fabric link has one; D82 removed the transit tunnel too.
- D63 holds three layers that later rows replaced (`firewall.trust`,
  the forward filter, `externalTransit`). Read D73, D75, D77 first.
- D66 says a 2-hour timeout and 24 suites. The code says 45 minutes and 57.
- D68 says "planned". Both services exist.
- D21 says "eval-asserted". No assertion exists: there is no option to set.
- D35 and the old invariant 13 name a lint against application-secret
  vars. No lint was found.
- D51 names 80 bytes (IPv4) and 96 (IPv6) of WireGuard overhead. The
  code subtracts 96 for every link.

Decisions with no proof in this repo:

- D30, D38, D43: the control domain, mirror Services and the read-only
  credential are not built. Old §3.1, §6.14 and the old invariants 12
  and 15 described them as if they were.
- The old `cloudController` knob (old §3.1, §6.11) has no decision id
  and no code.
- D34: the three-minor policy lives in external-systems/pkgs.
- D40: the GitOps handoff ("first reconcile is a no-op") has no suite.
- D10: the offset-79 capacity rule has no suite of its own; nix-unit only.
- D79: a ClusterMesh between rke2 clusters under the CIS profile was never booted.
- PKI rotation and the rotation runbooks (old §6.10) have no suite.
