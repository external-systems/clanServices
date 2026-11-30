History. Not the contract. The contract is `specs/data-plane-contract.md` and the area files.

## 4. Decision record (D1–D79)

Statuses: **active** | **REVISED** (round noted) | **REVOKED** (round 13
unless noted) — revoked entries keep one-line reasons for history.

### Active decisions (rounds 1–12, with round-14/15/16/17 revisions)

- **D1 Cilium is networking-only.** (REVISED round 13: reaffirmed, and now
  the ONLY in-cluster Cilium surface.) `gatewayAPI.enabled=false`,
  `ingressController.enabled=false` permanently. Reasons: no Gateway
  HTTP/3 (cilium#28497), no Gateway mTLS (GEP-91), no DaemonSet mode, no
  multi-Gateway IP sharing (cilium#25567). Round-13 consequence: the
  Cilium dummy-Endpoints Node-IPAM limitation never applies here (D41).
- **D8 Pool model: 2 scopes × 5 delivery modes.** (REVISED round 14;
  narrowed round 15; round 16: border-owned prefixes.) Pool = address inventory + `serviceSelector`.
  Scope: *per-machine* → node-named pools with exactly one owner;
  *cluster-global* → generic pools. Delivery: `node-fate-bound`
  (provider/static route, no BGP) | `node-bgp` (only where BGP delivery
  actually exists; only the owner advertises exact /32+/128 VIPs; for
  node-owned IPv4 extras and routed IPv6-subnet carve-outs;
  provider-static node-bound extras remain node-fate-bound) | `floating`
  (runtime controller moves one address; blackhole window) |
  `shared-bgp` (every healthy eligible node advertises; upstream ECMP;
  ETP-Local withdrawal) | `external-class` (cloud CCM). REVISED
  2026-10-25 after the k3s runtime probe: every explicit pool draw pins
  `io.cilium/bgp-control-plane`; `io.cilium/lb-ipam` is not Cilium-handled.
  With Node IPAM as the unset-class default, an unset class cannot draw
  from a pool. The BGP class requests LB-IPAM allocation; advertisement
  remains selector-driven, so non-BGP pools stay unannounced. Assertions:
  non-overlap; scope⇒mode
  validity; `node-bgp` exactly one owner and never shared; `shared-bgp`
  only cluster-global; floating candidate coverage; BGP pool blocks ⊆
  `border.ownedPrefixes` when a border is declared. Classless Node-IPAM
  Services are fabric-scoped and public exposure uses explicit pools
  (D41/D55). One VIP is never advertised by two clusters.
- **D9 BGP topology + foreign-router contract.** (REVISED round 14;
  round 15; round 16: border configuration replaces the router role;
  round 17: leaf/spine naming + local-router exchange, D58/D59.) Every
  fabric node runs FRR/bgpd+bfdd+Zebra with a
  deterministic unique private 32-bit node ASN and a stable mesh IPv4
  router ID. eBGP runs per declared fabric adjacency (D51/D59) — one
  session per address family over each adjacency's WireGuard interface —
  with unique node ASNs, `next-hop-self` toward leaves, and no iBGP,
  route reflectors, or route servers. `bgp ebgp-requires-policy`,
  explicit AF activation, prefix-lists/route-maps, maximum-prefix,
  `maximum-paths`, `bgp bestpath as-path multipath-relax`, and fast
  convergence are mandatory. BFD monitors every fabric adjacency;
  Cilium uses hold 9 / keepalive 3 / connect-retry 5 because Cilium
  1.20 has no BFD. Each cluster has a separate deterministic
  Cilium-side ASN. Cilium dials only its node-local FRR at `::1` in one
  session carrying both address families (no `localPort`) — the
  daemon-neutral `local-router` route-exchange profile (D58); FRR is not
  passive, sets `allow-reserved-ranges` and `bgp allow-martian-nexthop`,
  and rewrites the loopback next hop to the node's stable transport
  address. Spines forward and readvertise with next-hop-self so every
  readvertised path has a directly resolvable next hop; leaves never
  provide transit. Zebra installs accepted remote routes. Cilium agents never
  peer with each other. Foreign routers consume the published
  ASN/CIDR/pool facts, accept only approved exact VIPs and opted-in
  prefixes, and peer through `border.upstreamPeers` (orthogonal to
  spine/leaf topology, D56/D59); cluster-side `bgp.upstreamPeers`
  duplication is removed. Shared VIPs ECMP across advertisers; `node-bgp` VIPs have one
  advertiser.
- **D10 Private fleet routing fabric DEFAULT ON; internal VIPs pinned at
  offset 79.** (REVISED round 17: no private CoreDNS VIP — member-facing
  DNS is wholly day-2, D22.) Per cluster by
  default: local Cilium↔FRR + BGP v2 resources and one private
  `shared-bgp` pool (ULA + RFC1918 from derived cluster CIDR space), with
  a pinned internal VIP for the clustermesh-apiserver (D60).
  Mirror-Service VIP allocation is SEPARATE and FUTURE — it must NOT
  share offset 79 (D30).
  Public `shared-bgp` and `node-bgp` are opt-in; preconditions are
  upstream-routed space plus a controlled router. Non-goals: single
  dynamic residential IPv4 public BGP; heterogeneous multi-WAN inbound
  failover (DNS failover instead). Hetzner public edge = node-bound,
  node-bgp, floating + DNS failover. The fabric pool remains
  `<instance>-fabric` with blocks `172.16.<ciliumId>.0/24` +
  `fd11:<ciliumId>::/64` (overridable; non-overlap and capacity asserted
  — the IPv4 block MUST contain host offset 79, i.e. hold at least 128
  addresses; the default /24 satisfies this, and the old offset-53/
  64-address rule is retired).
  The clustermesh-apiserver VIP is a pinned literal at host offset 79
  decimal
  / 0x79 — `172.16.<ciliumId>.79`, IPv4 ONLY (the pinned Cilium 1.20.3
  clustermesh-apiserver etcd listens on an IPv4 wildcard with no
  dual-stack listener knob, D60) — drawn by
  explicit `lbipam.cilium.io/ips` projection, asserted pool-contained and
  collision-checked against every other pinned clan VIP (D60). No CoreDNS
  VIP is pinned or rendered, and no ClusterMesh IPv6 VIP /
  `RequireDualStack` advertisement exists. `bgp.enable` ⇔
  "any node-bgp or shared-bgp pool exists" is eval-locked (§6.12).
- **D11 routed-fabric is the flat-L3 fabric.** (REVISED round 14:
  fleet-routing; round 15: renamed + routed-hub; round 16: composable
  roles; round 17: leaf/spine naming, D59.) The service (renamed from
  `fleet-routing`, D52) is one trust
  domain per instance; it owns per-adjacency WireGuard (leaf↔spine
  attachments, automatic spine↔spine pairs), FRR, BFD, Zebra route
  installation, topology/access/
  border policy, and fleet route consumption for Kubernetes and
  non-Kubernetes machines (member DNS is day-2, D22 amended). Derived
  spine/leaf is the only supported MVP
  topology (D51/D59); full mesh is deferred, and spine-only full peering
  is not a full fabric mesh (no leaf-leaf edges, D59). `wireguard-mesh`
  is a supported tunnel transport (D58); only its
  ordinary-mesh-plus-auxiliary-routed-interface extension is retired.
  Roles per D33/D56/D59.
- **D12 ClusterMesh apiserver exposure.** (REVISED round 17: exposure
  methods and placement per D60.) Exposure follows the D60 contract —
  `auto | internal-load-balancer | node-port | external-load-balancer` —
  with ETP Local on every method: mTLS identity does not depend on
  source IP, but Local preserves the source, avoids a second hop,
  supports ClientIP affinity, and enables internal-LB withdrawal. The
  same shape generalizes to the kube-apiserver mirror Services (D30)
  and their selectorless-Service DNS fan-in.
- **D13 Pod/ClusterIP consumption is access-scoped.** (REVISED round 14;
  round 15: roles; round 16: `access` setting; 2026-10-25: client/admin
  semantics sharpened; round 17: pod-route exchange is native-mode-only,
  D58.) On native transports Cilium advertises local multi-pool
  allocations to node-local FRR because native routing requires them;
  on tunnel transports pod traffic is encapsulated and no pod routes are
  exchanged. FRR distributes pod routes to all Kubernetes members in the trust
  domain, and every Kubernetes machine installs remote pod-pool blocks
  and advertised-VIP routes REGARDLESS of `access` — native routing
  delegates non-local pod traffic to the kernel FIB (D49), so this is a
  transport requirement, not a consumption choice; ClusterIP routes are
  never installed on Kubernetes nodes (kube-proxy replacement handles
  ClusterIP in eBPF locally). For non-Kubernetes hosts, `access =
  "client"` receives routes to shared-bgp fabric-pool VIPs only — exact
  /32+/128 advertisements for `type: LoadBalancer` Services that drew
  from an explicit pool (pool `serviceSelector` or explicit address
  projection) — never pod blocks, never ClusterIP CIDRs. `access =
  "admin"` consumes every explicitly advertised prefix: pod-pool
  allocation blocks (per-node allocations of every advertised
  `CiliumPodIPPool`), authorized ClusterIP CIDRs, and the pool VIPs.
  Pod-advertisement granularity is the pool's per-node allocation
  block; per-pod selection is not a Cilium BGP feature — bounding pod
  reachability is done by pool design or a deliberate FRR route-policy
  exception (D54). No access level receives cluster DNS in the MVP —
  member name resolution is day-2, delivered by Kubernetes-side
  automation such as external-dns (D22 amended 2026-10-25). `border`
  carries NO automatic admin DNS or pod/ClusterIP consumption; access
  remains an independent least-privilege choice (D56). There is no
  default direct pod/ClusterIP access for ordinary hosts.
- **D14 Raw L4 (games).** Plain `type: LoadBalancer` Services, never
  Gateways. Round-13 note: these are tenant/day-2 objects; the contract
  only guarantees the LB data plane they rely on (D41/D8).
- **D16 One cluster per node.** Inventory-wide eval assertion.
  routed-fabric membership may coexist with cluster membership (D33).
- **D19 One integrated FRR configuration per host.** (REVISED round 14.)
  `routed-fabric` atomically renders `services.frr.config` from inventory
  and exports; distro services publish facts and render Cilium resources,
  never a second routing stack or independent FRR text fragments. Zebra
  owns kernel installation. `bgpd` and `bfdd` are enabled from the first
  implementation. Configuration previews use `frr-reload.py --test`; a
  non-empty add/delete delta still exits zero, so convergence checks inspect
  the delta rather than only the exit status. The 2026-10-24 FRR 10.7.1
  probe proved that NixOS reload starts newly enabled daemons while bgpd
  keeps its PID; a full `frr` restart is not required for daemon-set changes.
  The legacy `clan.bird.fragments` renderer is removed after migration.
- **D21 The internal cluster domain is pinned to `cluster.local`.**
  Never changed, eval-asserted. Aliasing via CoreDNS rewrites (D22).
- **D22 Private-domain routing contract.** (REVISED 2026-10-25, twice:
  member-facing DNS is wholly day-2 — the MVP renders NO member DNS
  zones, NO private DNS service, and NO private CoreDNS VIP; members
  receive routes only, D13.) The day-2 pattern (operator-owned,
  e.g. external-dns publication): client machines resolve ONLY the zone
  `<instance>.<meta.domain>`; the zone's wildcard target is whatever
  day-2
  proxy the operator installs. Per-client opt-ins (default-on for
  `access = "admin"`,
  D33): (a) service zone `<instance>.svc.<meta.domain>` → rewrites to
  `<name>.<ns>.svc.cluster.local` with answer-name reversal;
  (b) pod zone (`pods insecure` + dash-form rewrites + D13 pod
  advertisement). `cluster.local` is NEVER served to clients. MVP: admin
  machines reach pod/Service IPs via D13 routes and resolve their names
  via day-2 automation (e.g. external-dns); nothing in the fabric or the
  bootstrap bundle renders member DNS zones, a private DNS service, or a
  private CoreDNS VIP.
- **D23 Upstream `kubernetes` distro = first-class target, Reserved.**
  kubeadm-based; same shared-lib interfaces, invariants, and rendering
  pipeline. Spec'd fully; implementation Reserved after rke2/k3s
  stabilize. Hard requirement, not optional scope.
- **D24 CNCF in-cluster posture.** Every clan-rendered in-cluster
  component is a CNCF project (Cilium, CoreDNS). Host-level components
  (FRR, WireGuard, HAProxy) exempt. rke2 = documented distro-layer
  exception; `k3s` and `kubernetes` are the CNCF distro paths.
- **D25 RKE2 hardened by default (CIS).** *Status (round G11): planned.
  The `rke2` service's `profile` defaults to `null`; `profile = "cis"` is
  opt-in and maps to the nixpkgs `cisHardening`; no suite runs it, and
  there is no `security.cis` option.* `profile: cis` (v1.29+): PSA
  `restricted` cluster-wide (except `kube-system`),
  protect-kernel-defaults, etcd user/group, CIS sysctls — host
  prerequisites rendered by the NixOS module. Explicit `security.cis =
  false` opt-out. Tenants get a namespace-exemption runbook. k3s/
  kubernetes get equivalent PSA defaults where the distro supports them.
- **D26 Kubenix is the manifest renderer; inflation is an UPDATE-time
  act in the artifact flake.** (REVISED round 13: scope shrinks to the
  bootstrap bundle — Cilium, pools, ClusterMesh config, CoreDNS, mirror
  Services, RBAC — but both layers and the zero-IFD rule are unchanged.)
  Layer 1: the atomic updater renders each pinned chart with the
  canonical fleet-uniform profile via `helm template` semantics and
  COMMITS the manifest into the pkgs repo (`manifests/cilium/
  <version>.yaml`); consumers read committed source — zero IFD.
  Layer 2: kubenix imports the base manifest and applies cluster
  variation by Nix module merging over the typed resource tree (cluster
  name/id, pod CIDRs, nodeipam, mesh peers land in `cilium-config` and
  sibling CRs, NOT in re-run helm values). Post-merge validation rejects
  invariant violations. **IFD defined**: evaluation reading a
  derivation's output — forbidden in clanServices (breaks `--no-build`
  gates).
- **D27 Rancher helm-controller disabled by default** on both distros.
  (REVISED round 13: folded into `distroDefaults`, D42 — the controller
  returns only when the operator opts into stock distro behavior.)
- **D30 Hub → spoke API reachability via ClusterMesh mirror Services.**
  Never touch the real `kubernetes.default` Service. Per cluster that
  exports its API (mandatory for `controlDomain.role = "spoke"`):
  clan-rendered selectorless mirror Service `kube-api-<cluster>` +
  EndpointSlice of API endpoints (D12 fan-in), annotated
  `service.cilium.io/global: "true"`, with `loadBalancerClass` pinned per
  D41/D8. Mirror-Service allocation is separate from D60 and MUST NOT use
  the clustermesh-apiserver's offset-79 VIP.
  Consumers render the same-name Service; ClusterMesh merges endpoints.
  Consumer CoreDNS rewrite (rendered from exports):
  `kubernetes.<cluster>.<meta.domain>` → `kube-api-<cluster>.<ns>.
  svc.cluster.local`. Kubeconfigs (D37/D38) use the mirror DNS name
  directly as `server`; the cluster's API certificate SANs MUST include
  it (eval-asserted). NetworkPolicy restricts mirror-Service access to
  GitOps namespaces. Mesh connectivity is symmetric.
- **D33 routed-fabric topology, access, and border are composable.**
  (REVISED round 14; round 15; round 16: two roles plus settings, D56;
  round 17: roles renamed leaf/spine + symmetric derivation, D59.)
  Two mutually exclusive topology roles, with no default role: `leaf`
  is the non-transit base = fabric membership (per-adjacency WG,
  FRR/BFD/Zebra) and, on a Kubernetes machine, automatic native
  pod-route exchange on native transports (D58); `spine` adds authorized
  forwarding and readvertisement between adjacencies. Per-machine
  `access = "member" | "client" | "admin"`
  defaults to `member` (membership, not topology): `client` adds
  fabric-pool LoadBalancer-VIP routes
  only (D13: Services that drew from an explicit private pool — never
  pods or ClusterIPs); `admin` adds D13 pod/ClusterIP route consumption
  (kamrui-h1); Kubernetes nodes on native transports install pod/VIP
  routes regardless of
  access (native-routing requirement, D49); the D22 zones are day-2, not
  MVP. Optional `border` adds upstream prefix
  ownership, filtered route exchange, forwarding, optional NDP, and
  authorized external/fabric transit — explicitly NOT automatic admin
  DNS. Topology, access, and border are orthogonal. Leaves attach to
  spines — every leaf attaches every spine by default and may declare an
  explicit spine subset; spines are declared directly by the spine role;
  every unordered spine pair is adjacent automatically (symmetric
  derivation, no mutual lists, D59). Every interface has
  one peer and a deterministic instance/adjacency-derived collision-
  checked name ≤15 characters. One machine joins at most one
  `routed-fabric` instance (one trust domain) and holds one topology role
  there. **Node duality is legal** (D16): the same FRR handles local
  Cilium and fabric peers; no self-interface or second BGP stack.
  Kubernetes managers are not spines by default (D51). Canonical test
  shape: kamrui-h1 = single-node k3s + spine role + admin access.
- **D34 Version policy: last 3 minors, latest + support-window gate.**
  Artifact flake packages the last 3 k8s minors per distro, latest patch
  each; servers upgrade first, agents lag per version-skew policy.
  Release-tag pins ONLY. k8s minor parity across distros enforced per
  minor. Eval WARNING when pinned Cilium support matrices don't list a
  pinned k8s minor.
- **D35 Secrets planes: clan vars = bootstrap plane only.** (REVISED
  round 13: the bootstrap plane shrinks to cluster CAs, join tokens,
  admin + read-only kubeconfigs, ClusterMesh CA/certs, HAProxy
  health-check material, and `gitops-hub` control-plane identities.
  Sealed-Secrets sealing keys LEAVE the vars plane — Sealed Secrets is
  wholly day-2, keys included.) All in-cluster application credentials
  are GitOps-owned (A3). Rule of thumb: if k8s/GitOps can rotate or
  serve it, clan vars does not store it — unless clan is the issuer.
- **D36/D37 → superseded by D43** (kept for history): Flux control
  domain modes and hub credential plane — renamed and de-Fluxed in
  round 13; semantics carried into D43.
- **D38 Read-only cluster credential (AI-agent access).** Every cluster
  auto-renders a read-only, no-secrets identity. ClusterRole
  `cluster-readonly` = aggregated `view` PLUS cluster-scoped reads
  (nodes, namespaces, persistentvolumes, storageclasses, ingressclasses,
  gatewayclasses, CRDs, clusterroles, clusterrolebindings,
  priorityclasses) — NEVER `secrets`, never any write verb;
  ClusterRoleBinding `cluster-readonly` binds group `cluster-readers`.
  Shared dependent vars generator `cluster-readonly-<instance>` signs a
  client cert with the cluster CA (CN=`readonly-<instance>`,
  O=`cluster-readers`, 365-day, `validation` pins instance); kubeconfig
  deploys alongside the admin one on server machines. Primary consumer:
  AI agents (handout via `clan vars get`). Hub extension: each spoke's
  read-only kubeconfig synced as Secret `kubeconfig-readonly` in
  `gitops-spoke-<spoke>` (D43). Caveat documented: read-only ≠ harmless;
  the `secrets` exclusion is the hard line. VM-proven positive + negative.

### Revoked in round 13 (retained for history)

- **D2 REVOKED** — Envoy Gateway as clan-rendered base ingress/Gateway.
  Reason: data-plane-only scope; EG is a day-2 GitOps recipe.
- **D4 REVOKED** — Ingress API deprecation posture. Moot: no
  ingress/Gateway surface remains in the contract to deprecate.
- **D5 REVOKED** (already scrapped round 5–7) — HAProxy edge-proxy.
  Unrelated to the retained per-node kubeapi HAProxy (§6.6).
- **D6 REVOKED** — three-layer Gateway ownership / zero-churn contract.
- **D7 REVOKED** — default NS+EW Gateway pair and `web` listener profile.
- **D15 REVOKED** — one IP:443 all-TLS-modes rule set (belongs to the EG
  layer). The underlying principle (one proxy implementation per IP:port)
  survives as the day-2 recipe's constraint.
- **D17 REVOKED** — `gateway.classes`/`gateway.instances` 0–N structure.
- **D18 REVOKED** — fleet CA + browser trust. No clan-issued in-cluster
  TLS remains; ClusterMesh CA (bootstrap plane) is unaffected.
- **D20 REVOKED** — fleet-wide east-west mTLS path (gated, never proven;
  its fleet CA prerequisite is revoked).
- **D28 REVOKED** — clan-rendered flux-operator + FluxInstance. Clan
  never installs a GitOps controller (D43).
- **D29 REVOKED** — replaced by D40 (same Kustomization-handoff idea,
  generalized to any GitOps tool and pinned to the bootstrap-bundle
  mechanism; HelmRelease adoption remains rejected unless the operator
  bootstraps via plain `helm install` themselves — day-2 choice).
- **D31 REVOKED** — external-dns as optional Flux component with
  clan-provided annotation knobs. Wholly day-2; no clan-rendered objects
  remain to annotate.
- **D32 REVOKED** — OLM rejection record. Moot under day-2 scope (the
  reasoning stands if ever re-proposed).

### Round 13 decisions (2026-10-22) — active

- **D39 Two-contract scope.** The clanServices promise exactly two
  verifiable contracts: the Bootstrap contract (§3.1) and the Data-plane
  contract (§3.2). Everything else in-cluster is a documented day-2
  GitOps pattern (§3.3), never clan-rendered, never host-churned.
  Rationale: keeping uniform state through host-resident YAML manifests
  on multiple manager nodes is bad practice — untracked, unsynchronized,
  and redundant once a GitOps repo exists. Test surface narrows to the
  two contracts (D44).
- **D40 Cilium lifecycle: rendered bootstrap bundle → GitOps adoption.**
  The whole day-1 in-cluster surface is ONE kubenix-rendered bundle per
  cluster (D26 layers), applied by a systemd oneshot on the
  `clusterInit` node: wait for apiserver health, then
  `kubectl apply --server-side --force-conflicts
  --field-manager=clan-bootstrap`. Never the distro manifests dir
  (nothing host-resident to track or redeploy); idempotent (SSA no-op
  when state matches); `bootstrap.apply = false` removes the unit on
  day 2. (REVISED round G11, K4/K5.) The unit runs at every start of the
  server and again on every deploy that changes the deployed bundle
  file (`restartTriggers`), without restarting the server; a regenerated
  ClusterMesh leaf re-runs the mesh secrets unit (`restartUnits`). It
  applies the non-CR documents first, waits (bounded) until the CRDs of
  the CR documents are `Established`, then applies the CRs. While
  `bootstrap.apply` is true clan owns the bundle, so after a successful
  apply it prunes: it deletes an object only when it carries
  `clan.lol/cluster=<instance>`, has a `clan-bootstrap` managed-fields
  entry, and is no longer in the bundle. A hand-made object, or one
  another manager owns alone, is never pruned; after the GitOps handoff
  (`bootstrap.apply = false`, D43) nothing is pruned because the unit is
  gone. Retries are bounded and grow (10 s up to 2 min, at most 12 starts
  an hour); then the unit stays `failed`, visible in `systemctl --failed`.
  Peer Secrets render as `data`, so SSA removes a key that left the
  bundle. Handoff: the identical set is published to
  the GitOps repo; Flux Kustomization (prune on) or Argo CD adopts it.
  First reconcile is a no-op BY CONSTRUCTION (identical bytes, one Nix
  source). Evidence (2026-10-22 research): Flux prune garbage-collects
  only its own `.status.inventory`, so adopting pre-applied objects is
  safe; the Cilium chart ships no `crds/` dir (the operator manages CRDs
  at runtime), so manifest rendering loses nothing and no helm hooks are
  needed; SSA bootstrap (`--server-side`) avoids CSA→SSA field-ownership
  friction. Alternatives rejected: `cilium install` CLI (hidden
  environment-autodetected values make HelmRelease parity fragile —
  documented crash-loop migrations; cert-generation mode skew
  cilium-cli#300); Rancher helm-controller (off per D42); HelmRelease
  adoption without helm release storage (impossible) — operators who
  want HelmRelease ownership bootstrap with plain `helm install` from
  the pinned chart themselves (Flux-maintainer-recommended pattern), a
  documented day-2 variant. Upgrades post-handoff: pkgs bump → rebuild →
  republish → GitOps applies. Publish-freshness gate (published ≡ fresh
  render) lives in the artifact/CI checks, not eval.
- **D41 Node IPAM default; pools keep the VIP plane.** (REVISED round 15:
  fabric-scoped.) Canonical profile sets `nodeIPAM.enabled=true` +
  `defaultLBServiceIPAM=nodeipam`: classless `type: LoadBalancer` Services
  receive node IPs (ExternalIP preferred, else InternalIP), the
  k3s-ServiceLB experience on every distro — including stock Traefik
  under `distroDefaults` — **fabric-scoped**: classless Services are a
  fabric-internal exposure and never a public-exposure mechanism; public
  exposure uses explicit pools (D8/D52). With
  `externalTrafficPolicy: Local` the advertised node set follows real
  EndpointSlices (pod placement); the documented Cilium dummy-Endpoints
  limitation affects only Cilium's own Gateway/Ingress implementations,
  which are permanently disabled (D1) — third-party proxies with real
  backends (Envoy Gateway day-2) are unaffected. Clan-rendered VIP
  consumers (ClusterMesh apiserver, mirror Services)
  draw from pools (D8/D9/D10): every explicit pool draw pins
  `io.cilium/bgp-control-plane`, because the Node-IPAM default owns every
  unset-class Service. This class selects LB-IPAM allocation, not automatic
  advertisement; only `node-bgp` and `shared-bgp` pools are selected by the
  rendered BGP advertisements. `bgpControlPlane.enabled=true` registers
  the class independently of `bgp.enable`, which controls BGP resources.
  KubeVirt Hetzner/provider-MAC attachment is netif host-bridge
  plumbing, never a Cilium pool/BGP delivery; KubeVirt stays day-2
  (D52). Multi-pool remains the
  default pod IPAM with
  derived non-clashing CIDRs; `ipam.mode: kubernetes` is an allowed
  explicit override (the old Node-IPAM ban referred to pod IPAM; both
  readings are now permitted/overridden explicitly).
- **D42 `distroDefaults` knob; servicelb permanently off.** Default
  `distroDefaults.enable = false` gives a uniform minimal base across
  rke2/k3s/kubernetes: no helm-controller, no Traefik, no servicelb, no
  distro add-ons. (Phase-3 reality note: rke2 deploys every packaged
  component as a HelmChart — including rke2-coredns — so D46's uniform
  clan-rendered CoreDNS is also what gives minimal rke2 cluster DNS at
  all; k3s's CoreDNS is a plain AddOn manifest but is disabled too, for
  uniformity.) `true` (rke2/k3s only): the service refrains from
  passing the distro `--disable`/`disable-helm-controller` flags, so the
  distro's packaged components deploy stock and are configured through
  the distro's own HelmChartConfig surface — the operator's day-2
  concern, not clan's. The `kubernetes` distro has no such knob (no
  distro defaults exist — which keeps the minimal base honest).
  servicelb/klipper stays disabled in BOTH modes: Node IPAM (D41) is its
  replacement and two controllers racing on `status.loadBalancer.ingress`
  is a contract violation. Traefik is no longer "removed" (old D3) — it
  is simply never clan-rendered and only exists when the distro itself
  ships it under `distroDefaults`.
- **D43 GitOps-neutral control domain.** (Supersedes D36/D37 naming and
  D28's controller install; REVISED round 15: meshGroup default.)
  `controlDomain.role = standalone | hub | spoke` per cluster instance
  (default `standalone`), bounded by the mesh trust domain (meshGroup
  defaults from the fabric instance — no repeated value; hub+spokes same
  fabric instance; ≤1 hub per group; spoke ⇒ hub exists; eval-asserted). Clan renders ONLY the
  tool-agnostic substrate: mirror Services (D30), in-spoke
  ClusterRoleBinding `gitops-hub` binding group `gitops-hub` →
  `cluster-admin` (configurable role) plus optional per-tenant
  impersonation SAs; per-spoke shared dependent vars generator
  `gitops-hub-client-<spoke>` (CN=`gitops-hub-<spoke>`, O=`gitops-hub`,
  365-day, signed by the SPOKE's cluster CA, `validation` pins
  spoke+group); hub-side namespace `gitops-spoke-<spoke>` holding Secret
  `kubeconfig` (admin) + `kubeconfig-readonly` (D38), delivered via
  vars→hub-machines→in-cluster secret-sync; kubeconfigs use the mirror
  DNS name as `server`. Any GitOps tool consumes this: Flux via
  `KubeConfig.secretRef`, Argo via cluster secrets — day-2 wiring
  documented, not rendered. Rotation = `clan vars generate --regenerate`
  + secret-sync re-apply; spokes unaffected (same CA). Alternatives
  rejected remain rejected (manual SA-token extraction = emergency
  runbook only; offline-minted SA JWTs; expiring bearer tokens + refresh
  CronJobs). Flux-specific hub tree conventions (tenants →
  infra-controllers → …) move to the day-2 docs as examples.
- **D44 Test-surface reduction.** (REVISED rounds 14–17; suite list
  updated for composable roles, network-facts parity, and the round-17
  transport/ClusterMesh contract. Round 20: the routed-fabric NAT-site,
  source/return and filter-negative items are target scope; §7 holds
  their status.) VM suites kept: single/join/HA per distro; netif
  (multi-NIC, VLAN/bond/bridge, multi-instance on one host,
  static/DHCP/RA, exports, cross-instance conflict negatives);
  routed-fabric transport/FRR (two spines + leaves, one WG interface per
  adjacency incl. automatic spine↔spine pairs, two NAT sites via spines,
  BFD both sides,
  RIB-to-FIB, next-hop-self, spine readvertise/leaf no-transit,
  route-filter and default-route negatives, 0/0 crypto ACL without IP
  default route, Internet source/return path, MTU floor + path-MTU);
  data-plane suite per distro (pool allocation + nodeipam + ETP-Local +
  native pod routes + node-bgp ownership + shared-bgp ECMP/withdrawal +
  firewall positive/negative + iptables-nft assertion + dual-AF local
  Cilium↔FRR session); bgp-ecmp (two spines active-active + single-spine
  failure/restore, upstream ECMP, border-not-spine, MikroTik-style FRR
  foreign-router fixture); selective ClusterMesh (full-peering default +
  explicit selective peers + selective isolation); native
  ClusterMesh + mirror-Service reachability; fabric topology/access/border
  (leaf/spine, border-not-spine, composable admin-border and the cluster-node
  dual-shape, client pod isolation, admin svc/pod/ClusterIP, border
  filtering, border-without-automatic-admin-DNS); network-facts eval
  parity across every networking service and a consumer-wrapper diagram
  render test (D57);
  PKI rotation; **GitOps-handoff
  proof** (bootstrap bundle applied, then re-applied SSA under a second
  field manager — strict no-op, dataplane green before/after; no Flux in
  VMs, Flux artifacts were cut from pkgs); rke2 CIS profile. Round-17
  additions (status by suite; k3s/RKE2 native and tunnel external class+DNS
  are VM-proven):
  eval third-party
  node_transport overlay with NO provider service-name branching;
  native internal-load-balancer ClusterMesh (pinned IPv4 VIP + class +
  SANs);
  tunnel NodePort ClusterMesh (one pod per selected node, deterministic
  collision-checked NodePort); external class+DNS exposure on both
  profiles; ClusterMesh placement (voters/workers/all/labels + zero-match
  negative) and group-uniformity negatives; internal-VIP pool membership/
  collision checks; spine/leaf HA ECMP failure/restore with FRR
  reload/restart keeping RIB/FIB stable. Retired:
  full-mesh transport suite (superseded by derived spine/leaf, D51/D59;
  historical), EG gateway matrix, QUIC/Caddy fixtures, flux
  control-domain suite, external-dns, OpenEBS, KubeVirt, Multus,
  sealed-secrets suites.
  go-httpbin remains the one workload fixture.
- **D45 Shared lib renamed `lib/kube-cluster/`.** Supersedes the D23
  rename gate (was: on kubernetes-distro landing). The lib serves all
  three distros' bootstrap+data-plane; "rancher" is the misleading name.
  Code rename landed in phase 1 (§8).
- **D46 Uniform clan-rendered CoreDNS (2026-10-23).** The minimal base
  ships ONE clan-rendered CoreDNS on every distro — rke2, k3s, and the
  Reserved `kubernetes` (kubeadm addon phase skipped) — rendered into the
  bootstrap bundle via kubenix typed resources (no chart, no IFD):
  Deployment + Service (pinned to the derived clusterDNS IP) + Corefile
  ConfigMap + RBAC, digest-pinned image airgap-carried by the artifact
  flake. The distro's bundled CoreDNS is disabled in minimal mode (k3s
  `--disable=coredns`, rke2 `rke2-coredns` always disabled);
  `distroDefaults.enable = true` restores the distro's stock CoreDNS for
  `cluster.local` and skips the clan one. Either mode renders ONLY the
  in-cluster `cluster.local` CoreDNS; member-facing DNS (D22) is wholly
  day-2 — no private CoreDNS service or VIP is rendered in either mode.
  Rationale:
  rke2's bundled CoreDNS cannot carry the rewrite/custom-import
  uniformly; one DNS implementation makes the base identical across
  distros and anticipates D23. NOT bundled, ever: etcd (the distro's
  datastore, not an addon), metrics-server (kubectl top/HPA only,
  non-CNCF, day-2), local-storage/snapshot controllers (day-2). The
  uniform minimal base = distro runtime + Cilium + clan CoreDNS. The clan
  CoreDNS serves `cluster.local` in-cluster only; member-facing private
  zones (D22) are day-2, never in the bootstrap bundle.
  **Custom-config seam (2026-10-25 amendment, k3s convention):** the
  clan-rendered Corefile MUST support the k3s `coredns-custom` import
  convention so day-2 GitOps can extend DNS without clan: the main
  `:53` server block ends with `import /etc/coredns/custom/*.override`;
  additional server blocks are imported via `import /etc/coredns/custom/
  *.server` at Corefile top level; the Deployment mounts ConfigMap
  `coredns-custom` (`kube-system`) read-only at `/etc/coredns/custom`
  as an OPTIONAL volume — pods must boot cleanly with the ConfigMap
  absent. Clan NEVER renders `coredns-custom` itself; it is a
  GitOps-owned day-2 object, exactly as with k3s. Under
  `distroDefaults`, k3s's stock CoreDNS already follows this
  convention; rke2's stock chart does not import `coredns-custom`,
  which is another reason the minimal base renders the clan CoreDNS.

### Round 14 decisions (2026-10-24) — active

- **D47 Per-adjacency routed WireGuard is the only fabric datapath.**
  (REVISED round 15: per-remote-machine full mesh superseded; round 17:
  leaf/spine naming, D59; round 22: committed vars allocate transfers, D64.)
  Every fabric machine has a stable
  dual-stack `/32` + `/128` on a fabric loopback/dummy interface and
  exactly one point-to-point WireGuard interface per **fabric
  adjacency** (leaf↔spine attachments; every unordered spine pair
  automatically, D59) — never one per remote
  machine. Each interface has one peer and transfer prefixes allocated once
  in shared public vars; duplicate prefixes on one host are rejected, while
  overlapping peers on one interface are forbidden. One UDP session per
  adjacency removes the legacy shared-identity roaming collision.
  AllowedIPs is both outbound cryptokey selection and the inbound source
  ACL: it carries the remote stable host addresses plus every approved
  transit source/destination prefix on that adjacency, and
  external-transit adjacencies may include 0.0.0.0/0 and ::/0 as crypto
  ACL without creating or accepting an IP default route (D51). NAT
  members dial reachable members with keepalive 25; two NAT sites never
  peer directly — they communicate through spines; an adjacency with no
  reachable endpoint on either side is an eval error. Per-link WG MTU
  derives from the underlay MTU minus WireGuard overhead with a safe
  floor, and VMs assert path MTU (D51). Endpoint reachability is per
  declared adjacency; private endpoints are allowed when actually
  reachable; netif peer exports provide automatic endpoint selection
  with explicit overrides. Derived spine/leaf is the supported MVP
  topology (D59); full mesh is deferred. (Round-14 history: one interface per
  remote machine in an encrypted full mesh, identical prefixes as ECMP,
  hidden hub-and-spoke/route-reflector variants excluded.)
- **D48 FRR + Zebra owns the routing control plane and kernel FIB.** FRR
  10.7+ uses one integrated config, eBGP per AF per WG link, BFD on every
  FRR path, strict bidirectional policy, and ECMP across interfaces.
  Cilium only advertises to local FRR. Rejected: BIRD (superseded),
  Cilium agents peering directly across the fleet (couples manifests to
  transport and lacks BFD), and treating BGP itself as the datapath
  (Zebra/kernel forwarding is the datapath).
- **D49 Native-routed multi-pool Cilium is mandatory on native
  transports.** (REVISED round 17: datapath mode is transport-derived,
  D58.) On a native transport (routed-fabric): `routing-mode:
  native`, no tunnel, `auto-direct-node-routes=false`, dual-stack
  mesh-wide native-routing CIDRs, and Cilium devices covering every
  fabric WG interface (one per adjacency, D51/D59). FRR distributes
  remote `CiliumPodIPPool` routes over the `local-router` exchange (D58);
  native ClusterMesh groups need non-overlap and working pod routes in
  every member (D60). On a tunnel transport (wireguard-mesh): Cilium
  tunnel/VXLAN with node connectivity only; no pod routes are exchanged.
  Multi-pool remains the default pod IPAM on both; `ipam.mode: kubernetes`
  remains an explicit override. Cilium stays networking-only and no L7
  feature is enabled.
- **D50 Inventory owns the core host data plane.** (REVISED round 15:
  multi-link, multi-instance; round 18: IfState-only rendering, D61;
  round 25: `specs/netif.md` is the authority for host networking, and its
  N5 replaces the Wi-Fi sentence below.)
  `netif` declares links, static/DHCP/RA addressing, gateways, routes,
  MTU, DNS, firewall trust, underlay policy routing, and deploy-target
  exports in `inventory.nix` — multi-link and multi-instance, including
  multiple netif instances on one host (D53). An instance is a
  site/segment with shared defaults plus per-machine and per-link
  overrides; links may be physical, VLAN, bond, or bridge. `netif` owns
  underlay policy routing; `routed-fabric` owns fabric-specific policy
  routing (D53). `routed-fabric` consumes its peer facts. Cross-instance
  assertions: unique link ownership (one link, one instance), no
  default-route conflicts, no DNS conflicts, and instance-namespaced
  DHCP hooks (rule 5). Supporting NixOS modules may handle Wi-Fi
  association or platform quirks, but cannot own static core
  addresses/routes or enable a competing network manager. Home's
  `hostSpec.networking`/`machines.json` static-IP ownership is removed;
  borg's `lan` is a behavioral reference, not code to preserve.

### Round 15 decisions (2026-10-24) — active

- **D51 Derived spine/leaf is the only MVP transport topology.** (REVISED
  round 16: direct hub role and member attachment; round 17: renamed
  leaf/spine with a symmetric derived graph, D59; round 22: node ASNs are
  allocated public vars, D64.) Exactly one WireGuard
  interface per fabric adjacency — leaf↔spine attachments plus automatic
  spine↔spine pairs (D59) — never one per remote machine; full mesh
  is deferred beyond MVP and leaves the supported and tested surface
  (round-14 per-pair full-mesh text retained historically in D47). Every
  fabric node keeps its stable dual-stack `/32`+`/128` loopback (D47) and
  runs FRR bgpd+bfdd+Zebra (D48). eBGP per adjacency with committed,
  fleet-unique private 32-bit node ASNs, one session per address family per
  adjacency interface, BFD on every adjacency, and `next-hop-self` on
  spine
  readvertisement so every distributed next hop is directly resolvable.
  Spine-role machines forward and readvertise; leaf-role machines never
  transit except for explicitly authorized border traffic. No iBGP, no
  route reflectors, no route servers. The graph is derived symmetrically:
  every leaf attaches every spine by default (an explicit spine subset is
  allowed) and every unordered spine pair is adjacent automatically — no
  mutual hub lists. One spine is the minimum, two are the HA profile, and
  there is no arbitrary
  maximum: additional spines must be an explicit capacity/failure-domain
  choice. Spine-only full peering is NOT a full fabric mesh: there are no
  leaf-leaf edges. Public endpoints alone do not imply spine or border
  placement.
  Kubernetes managers are not spines by default. Active-active spine HA is
  pure fabric ECMP — every leaf links both spines, eBGP/BFD on both, FRR
  `maximum-paths` + multipath-relax; no shared gateway VIP, no VRRP.
  Upstream active-active requires upstream ECMP. Transparent active-active
  default gateway for ordinary non-fabric LAN clients is OUTSIDE MVP: it
  needs client routing or an L2/VRRP-like mechanism. AllowedIPs is both
  outbound cryptokey selection and the inbound source ACL, so it carries
  every approved transit source/destination prefix on the adjacency;
  external-transit adjacencies may include 0.0.0.0/0 and ::/0 as crypto
  ACL WITHOUT creating or accepting an IP default route. Internet ingress
  through a border requires source-policy return routing through the
  correct fabric egress — no asymmetric local-WAN reply. Pure routed HA
  does not imply stateful NAT failover: multiple NAT borders do not
  preserve conntrack state or guarantee existing-flow continuity without
  a separate state mechanism. Fabric-originated routes are stable
  /32+/128. NAT members keepalive 25; two NAT sites never peer directly —
  they communicate through spines. Per-link WG MTU derives from the underlay
  MTU minus WireGuard overhead (80 bytes v4 / 96 v6) with a 1280 floor,
  and VMs assert path MTU. Endpoint reachability is evaluated per
  adjacency; private endpoints are allowed when actually reachable; netif
  peer exports provide automatic endpoint selection with explicit
  per-adjacency overrides. Making every node a spine and linking every
  pair is full mesh, not a way around the deferred-topology boundary.
- **D52 `routed-fabric` replaces `fleet-routing`.** (REVISED round 16:
  four-role model superseded by D56; round 17: spine/leaf naming, D59.)
  The service name and trust-domain
  boundary remain; topology/access/border semantics are defined by
  D33/D56/D59. Fabric spine/leaf is distinct from control-domain hub/spoke of
  D43 (GitOps control, §6.14 naming note). Pool/exposure scope: Node IPAM
  classless Services are fabric-scoped; public exposure uses explicit
  pools; `node-bgp` exists only where BGP delivery actually exists and
  provider-static node-bound extras remain node-fate-bound;
  Hetzner/provider-MAC KubeVirt attachment is netif host-bridge plumbing,
  never a Cilium pool/BGP delivery — KubeVirt remains day-2
  (D8/D41 revised).
- **D53 netif is multi-link and multi-instance.** An instance = one
  site/segment with shared defaults plus per-machine and per-link
  overrides; multiple netif instances may coexist on one host. Links:
  physical, VLAN, bond, bridge; addressing static/DHCP/RA; gateways,
  MTU, DNS, underlay routes, endpoint exports. Cross-instance
  assertions: unique link ownership (one link, one instance), no
  default-route conflicts, no DNS conflicts, instance-namespaced units
  (rule 5). Ownership split: netif owns underlay policy routing;
  `routed-fabric` owns fabric-specific policy routing. Multiple
  `routed-fabric` instances are separate trust domains, and a machine
  joins at most one (its meshGroup defaults from it, D43/D54).
- **D54 ClusterMesh: full peering by default, selective peers
  supported.** (REVISED round 17: group datapath uniformity, D60.)
  Within one fabric instance the default is full peering
  among its clusters; explicit symmetric selective peers are supported —
  a central cluster may peer A↔B and B↔C while A and C do not peer.
  ClusterMesh groups require identical datapath mode, tunnel protocol,
  and maxConnectedClusters across members: native groups need
  cross-cluster pod routes and mesh-wide native CIDRs (D49); tunnel
  groups need node connectivity.
  Peering state is non-transitive. Peering alone is not isolation:
  selective peers also bound the automatic cross-cluster pod/Service
  route policy rendered into fabric filters; a routed-only exception
  between non-peered clusters must be deliberate and eval-visible. Spine
  transit is that exception: a spine carries the union its attached leaves
  consume, even when a cluster on that spine does not peer with the route's
  origin. A single kernel FIB cannot both withhold such a route locally and
  forward it, so leaf-local route isolation is proven on non-transit leaves;
  ClusterMesh/global-Service isolation still applies on every node.
  Separate `routed-fabric` instances provide HARD trust-domain
  separation (no mesh, no routes, no DNS across instances). Three
  distinct graphs: the **underlay graph** (netif links), the **fabric
  graph** (routed-fabric adjacencies), the **ClusterMesh graph**
  (peering edges) — similar shapes, independent edges. `meshGroup`
  defaults from the fabric instance; no repeated value required.
- **D55 Host datapath hygiene: nftables-only firewall + dual-AF local
  Cilium session.** (REVISED 2026-10-25 from the k3s data-plane VM failure.)
  (i) Host firewall is nftables-only; kube-proxy is off. Cilium 1.20.3
  rejects KPR/BPF masquerade with `install-iptables-rules=false`, so the
  canonical profile sets the supported `extraConfig."install-iptables-rules"
  = true` key and layer 2 preserves it. Cilium's required datapath rules use
  `iptables-nft`; legacy iptables and kube-proxy rules are forbidden.
  Cilium 1.20.3 exposes no `installIptablesRules` Helm value. Official
  mycelium/yggdrasil/wireguard overlays are NOT dependencies or underlays —
  peer exports are the integration seam.
  (ii) The local Cilium↔FRR `::1` session carries BOTH address
  families; advertisement selectors and the `CiliumPodIPPool` type are
  pinned; explicit `extended-nexthop` capability and v4-over-v6 /
  v6-over-v4 next-hop behavior must be PROBED before the renderer locks
  (5R2); the Cilium GR posture (timers, restart behavior, capability
  fallback) is explicit enough for tests.

### Round 16 decisions (2026-10-24) — active

- **D56 Two fabric topology roles plus orthogonal access and border.**
  (REVISED round 17: roles renamed `leaf`/`spine`, D59.)
  `routed-fabric` roles are exactly `leaf` and `spine` (rounds 15–16
  called them `member`/`hub`); no role is
  selected by default. `leaf` is a non-transit participant; `spine`
  forwards and
  readvertises between authorized adjacencies. Spine↔spine adjacencies
  are automatic for every unordered spine pair; every leaf attaches every
  spine by default and may declare an explicit spine subset; the graph is
  derived symmetrically — no mutual lists (D59). Spine-ness is directly
  visible in the spine machine's role, not inferred only from the union
  of leaf settings. Per-machine `access =
  "member" | "client" | "admin"` defaults to `member` — membership, not
  topology — and implements
  D13/D22; it does not alter topology. Optional `border` configuration
  contains upstream peers, `ownedPrefixes`, filtered route exchange,
  forwarding/NDP policy, and authorized external/fabric transit. Border
  is not a role and grants no automatic admin DNS or route consumption.
  Topology, access, and border may be combined on one machine without
  weakening least-privilege defaults. A fabric spine is internal transit; a
  border is external transit; a default gateway is a route next hop; DHCP
  and NAT are separate functions; Kubernetes Gateway API is day-2
  application traffic management. None is a synonym for another. A border
  is not necessarily a spine, is not inherently a public-WAN node, and does
  not automatically supply public addresses, NAT, or a default route. A
  border leaf remains non-transit for ordinary fabric routes; only its
  explicitly authorized upstream policy is added. Kubernetes leaves can
  originate private pod/VIP pools without any border; border configuration
  is needed only when selected prefixes cross the fabric boundary through
  an upstream router, and public reachability requires actual upstream
  routing and return policy. Automatic spine-pair and leaf-spine adjacency
  derivation is instance-scoped: spines in different routed-fabric
  instances never auto-peer, even when an operator describes them as one
  administrative domain. Separate instances remain hard trust-domain
  boundaries; cross-instance connectivity requires deliberate external
  routing through border/upstream policy.
- **D57 Dependency-free network facts; consumer-owned nix-topology.**
  (REVISED round 17: `networkFacts` moves to schemaVersion 2 with
  leaf/spine fabric facts, D59.)
  ClanServices expose a versioned, JSON-serializable, non-secret,
  per-node `clan.networkFacts` NixOS interface. Producers populate only
  facts they own; leaves use `readOnly = true`, have safe defaults for
  deep evaluation, and derive from the SAME resolved configuration that
  renders functional NixOS networking and public exports. Consumers never
  define or override them. The schema is declared without importing
  nix-topology and covers node identity; netif networks/links/interfaces/
  addressing/gateways/routes/policy routes/MTU/DNS/firewall trust; fabric
  topology/access/border, stable addresses, per-adjacency WireGuard
  interfaces/transfer prefixes/public endpoints/MTU/AllowedIPs, ASNs,
  upstreams, FRR prefix policy, NAT/source-return intent; Kubernetes
  distro/cluster membership/CIDRs/pools/Node-IPAM facts and
  API/mirror endpoints; and the independent underlay, fabric, ClusterMesh,
  and control-domain graphs. No private keys, certificates, tokens,
  kubeconfigs, or other secrets enter facts. Facts are complete and
  accurate for build-time-declared configuration, not a claim about
  runtime: DHCP/RA modes, learned routes, handshakes, reachability,
  health, and failover state are represented as declared intent or left
  unknown, never invented. ClanServices never depend on nix-topology,
  set its `topology.*` options, supply icons/renderers, or own diagram
  packages. A consumer-owned wrapper supplies nix-topology and its
  NixOS/flake integration, translates `clan.networkFacts` into
  `topology.*`, and may expose `topology.<system>.config.output` and
  `packages.<diagram>` as buildable SVG artifacts. Automatic NixOS
  extraction may supplement, but never replace or contradict, these
  authoritative facts. Facts/export/render parity is eval-tested; one
  consumer-wrapper build proves the translation seam.

### Round 17 decisions (2026-10-25) — active

- **D58 Generic `node_transport` schemaVersion 2 — the only transport
  seam.** Supersedes the ad-hoc per-service transport exports: k3s/rke2
  consume ONLY `node_transport` and never branch on provider service
  names. The schema is shared, neutral, and declared OUTSIDE
  `lib/kube-cluster` so third-party overlays can implement it. Per
  instance and endpoint it pins: stable dual-stack node addresses; the
  service and instance identity used for targeted allocation remedies;
  every datapath interface keyed by its Linux
  interface name, each with its MTU; exactly one `directRoutingDevice`
  naming one of the exported interfaces; `datapath.mode = native |
  tunnel` with sibling `datapath.tunnelProtocol` (vxlan for the only
  supported tunnel initially) and, for native mode, `native.routeExchange
  = local-router` — daemon-neutral, never `local-frr`/`local-bgp`
  (`native.routeExchange` is null on tunnel transports); and the
  independent
  exposure capabilities `internalLoadBalancer` and `nodePort`; and
  `port`. The
  schema is open — other route-exchange or tunnel modes are
  representable — but strict validated profiles are the initial
  surface: unsupported profiles are eval-rejected until implemented and
  tested. Provider-specific `routed_fabric` remains the source for
  ASN/topology/adjacencies/ACL/access/border. Admin overrides cannot
  contradict the derived mode, protocol, devices, `directRoutingDevice`,
  MTU, or exposure. Supported profiles: `routed-fabric` ⇒ Cilium native
  + `local-router` route exchange + `internalLoadBalancer` AND
  `nodePort` capabilities; `wireguard-mesh` ⇒ Cilium tunnel/VXLAN +
  `nodePort`. Native-mode Cilium MTU = the minimum interface MTU; VXLAN
  = minimum minus 50. Because `cilium-config` is cluster-wide,
  `directRoutingDevice` must be identical and present on every cluster node;
  routed-fabric therefore always exports its stable loopback and uses it as
  the direct device, while the broader `devices` set also retains every
  per-adjacency interface. Machine-local adjacency names must not be copied
  from the cluster-init node into the shared direct-device value.
  - **Revoked in part by D72 (round 53):** the tunnel profile, the
    `datapath.mode`/`datapath.tunnelProtocol` fields and the
    `wireguard-mesh` profile are gone. Every transport is native
    routing with `local-router`; the Cilium MTU is the minimum
    interface MTU. The text above is kept as history.
- **D59 Spine/leaf symmetric fabric graph; schema renames.** Fabric
  topology roles are `leaf` and `spine` (renamed from `member`/`hub` in
  rounds 15–16; the rename is breaking and ships without migration
  shims — no external consumers or deployments exist). Per-machine
  `access = member|client|admin` is unchanged and is membership, not
  topology. The adjacency graph is DERIVED symmetrically: every
  unordered spine pair is adjacent automatically; every leaf attaches
  every spine by default and may declare an explicit spine subset; there
  are no mutual hub lists to drift. One WireGuard interface per
  adjacency (D47). Making every node a spine and linking every pair is
  full mesh, not a way around the topology boundary — spine-only full
  peering is not a full fabric mesh: there are no leaf-leaf edges.
  Spines forward and readvertise with next-hop-self; leaves never
  provide transit; two spines are the HA profile with no arbitrary
  maximum. `routed_fabric` and `networkFacts` move to schemaVersion 2.
- **D60 ClusterMesh placement and exposure.** ClusterMesh groups
  require identical datapath mode, tunnel protocol, and
  maxConnectedClusters across members (D54 uniformity; since D72 only
  maxConnectedClusters can differ, routing is always native); full peering
  remains the default and explicit selective peers stay symmetric and
  non-transitive. Native groups need cross-cluster pod routes and
  mesh-wide native-routing CIDRs (D49); tunnel groups need node
  connectivity only. The clustermesh-apiserver runs with ETP Local on
  EVERY exposure method: mTLS identity does not depend on source IP, but
  Local preserves the source, avoids a second hop, supports ClientIP
  affinity, and enables internal-LB withdrawal. Placement = `voters`
  (default — server nodes), `workers` (agent nodes), `all`, or `labels`;
  label selection uses only clan-declared/generated labels and a
  selector matching zero nodes is an eval error. Exposure = `auto |
  internal-load-balancer | node-port | external-load-balancer`, default
  `auto`: `auto`
  picks internal-load-balancer when the transport exposes that
  capability, else node-port; unsupported or no-method selections are
  eval errors. Node-port has NO replica knob: the Deployment replicas
  equal the selected node count with required hostname anti-affinity +
  nodeSelector (one pod per selected node), all selected nodes' stable
  IPv4 addresses are advertised; the NodePort defaults to 32379 with an
  optional explicit port override, collision-checked per machine; and
  rolling updates use maxSurge=0 /
  maxUnavailable=1. Internal (and external) LB exposure has an
  independent replica count: default min(3, eligible), user positive ≤
  eligible, required anti-affinity, no per-node remote endpoints, and
  the same rolling update. Explicit external always wins on every
  overlay: it requires an explicit non-clan `loadBalancerClass` and a
  `dnsName` (DNS name ONLY — no literal IP), allows provider annotations
  (external-dns is day-2), needs no internal capability — it works
  regardless of transport capabilities — and puts the
  DNS name in peers and certificate SANs; DNS (A record) resolution is a
  runtime prerequisite. Internal exposure (clustermesh-apiserver ONLY —
  mirror
  Services get a separate, future allocation and must NOT share offset
  79, D30) pins ONE IPv4-only literal VIP at
  the D10-locked host offset 79 / 0x79 — `172.16.<id>.79` — drawn from
  the existing `<instance>-fabric` private pool's IPv4 block by explicit
  `lbipam.cilium.io/ips` projection, class
  `io.cilium/bgp-control-plane`; the VIP is asserted pool-contained and
  collision-checked against every other pinned clan VIP; remote peers
  consume the VIP
  directly (no DNS needed); pool names are unchanged and pool
  membership/collision assertions stay. Control-plane exposure is
  IPv4-only on the validated Cilium 1.20.3 profile (the pinned chart's
  clustermesh-apiserver Deployment embeds etcd with
  `--listen-client-urls=https://0.0.0.0:2379` and no dual-stack
  listener knob): there is NO ClusterMesh IPv6 VIP and NO
  `RequireDualStack` advertisement, while the ClusterMesh data plane
  stays dual-stack; certificate SANs carry published IPv4/DNS endpoints
  only, never unreachable IPv6. Normalized settings: `mesh.peers`
  (explicit symmetric selective peers; default full),
  `mesh.placement = voters | workers | all | labels` (default `voters`),
  `mesh.placementLabels` (clan-declared/generated only),
  `mesh.exposure = auto | internal-load-balancer | node-port |
  external-load-balancer` (default `auto`), `mesh.replicas`
  (internal/external LB only;
  null default = min(3, eligible); FORBIDDEN on node-port),
  `mesh.nodePort` (default 32379, optional explicit override), and
  `mesh.external.{loadBalancerClass, dnsName, annotations}` (external
  only). The `kube_cluster` export uses schemaVersion 4 for the revised
  datapath/exposure facts — no shims.

### Round 18 decisions (2026-10-27) — active

- **D61 IfState is the only static host-network renderer.** (REVISED
  round 25: `specs/netif.md` N2/N5/N6 — IfState is the renderer in IfState
  modes; NetworkManager renders NetworkManager modes and is never enabled
  together with IfState; iwd owns Wi-Fi. The rest of D61 stands for IfState
  modes.) IfState 2.5.1
  owns physical/VLAN/bond/bridge/dummy/WireGuard links, static addresses,
  static and policy routes, rules, and network sysctls for every machine
  managed by these clanServices. `netif`, `routed-fabric`, and
  `wireguard-mesh` compose one shared per-machine base through
  `lib/ifstate.nix`; `inputs.org-pkgs.overlays.ifstate` supplies the pinned
  pure-pyroute2 package and the base asserts IfState >= 2.5. systemd-networkd, netdevs, scripted network units,
  NetworkManager, global `networking.useDHCP`, and parallel
  `networking.interfaces` ownership are forbidden — no compatibility
  renderer or migration shim. Changes apply through `ifstate.service`
  during normal NixOS activation and converge live without reboot; dry-run
  `ifstatecli check` is the convergence assertion. DHCP clients run in
  per-link IfState hooks and persist across the oneshot via
  `KillMode=process`; IPv6 SLAAC uses per-link RA sysctls. WireGuard
  private keys are root-owned `0400` clan-vars files referenced only by
  runtime `!include`, never store text. FRR/Zebra owns dynamic routes;
  IfState's built-in protocol ignores preserve them. Cilium-owned
  interfaces and table 200 are explicitly ignored, while netif's DHCP
  routes and other declared static ownership remain reconciled. Global
  forwarding uses `sysctl_conf`. The hermetic proof covers live static
  reconfiguration, DHCPv4/default-route and SLAAC convergence with one
  persistent client, real WireGuard handshakes, fabric HA, and every
  dependent k3s/RKE2 native/tunnel/selective/external suite.

### Round 19 decisions (2026-10-28) — active

- **D62 `pkgs` owns artifacts and shared inputs; VM tests stay out of
  `checks`** (REVISED round 24, D66: the input is named `org-pkgs`; suites
  are declared in `clanTests` and run on the org runner).
  `external-systems/pkgs` pins nixpkgs and flake-parts;
  clanServices follows `org-pkgs/nixpkgs` and `org-pkgs/flake-parts` so artifact and
  nixpkgs updates do not require an independent clanServices update. The
  artifact flake owns the composed/default, Kubernetes, and IfState overlays,
  the committed Cilium manifest, distro runtime packages, and amd64/arm64
  airgap outputs for x86_64-linux and aarch64-linux. clanServices re-exports
  those overlays and consumes the published manifest and per-system image
  outputs; consumers may replace the transitive `org-pkgs` input but do not need
  to declare it. Distro defaults come from the receiving machine's overlaid
  `pkgs.k3s`/`pkgs.rke2`, with explicit package and image overrides retained.
  `clanTests` is the declaration interface, and org-pkgs `flakeModules.vmTests`
  emits `legacyPackages.<system>.vmTests`; `checks` contains only lightweight
  static checks. VM derivations must never return to `checks`.

### Round 21 decisions (2026-10-29) — active

- **D63 Correct exposure, collision-free ownership, and stable convergence.**
  TCP 179 and UDP 3784/4784 are never opened globally by routed-fabric:
  they are allowed on fabric WireGuard interfaces and, for external
  sessions, only from declared literal `border.upstreamPeers` addresses.
  Hostnames, zones, and malformed upstream literals are eval errors.
  **Amended round G11 (R5): the fabric is no trust zone.**
  `firewall.trust` defaults to false: a fabric link opens 179 and BFD
  only, and each service opens its own ports there (k3s/rke2: the
  cluster's ports and Cilium health 4240). `trust = true` never reaches an
  `externalTransit` link (D75 removed `firewall.trust`: the fabric is
  never a trust zone). Forwarding nodes carry a stateless forward
  filter in their own table `inet routed-fabric-<instance>` (it only
  drops; stateless so ECMP that splits a flow over two spines passes): an
  `externalTransit` link forwards only to the border's `ownedPrefixes`, and
  a forwarding border forwards nothing from outside the fabric (any link
  but its fabric links and Cilium's) to the fabric's own addresses
  (member loopbacks, transfer pool, ULA /48). Where another service turns
  on the NixOS forward filter, routed-fabric accepts fabric↔fabric transit.
  **Amended round 60 (R7): external transit ends on its border.** An
  `externalTransit` adjacency has `border.ownedPrefixes` on exactly one
  end, the *owner*; the other end is the *upstream* end (where the
  outside is). External sources cross that one WireGuard link and end on
  the owner: its own addresses, or VIPs its Cilium delivers. They are
  never forwarded on into the fabric: every other link's crypto ACL
  drops a source outside the fabric, so the owner drops it first and
  counts it (`externalTransit: ends on this border`). Replies leave the
  owner by `sourceReturn` over the same link. The transit filter is
  rendered on the owner only; on the upstream end it would drop every
  packet the link forwards, fabric traffic too (probe, round 60). On the
  owner, fabric-to-fabric traffic (source and destination in the
  fabric's own addresses) still crosses the link; cluster pod and VIP
  routes do not. Multi-hop external transit (derived `sourceReturn` and
  0/0 ACLs on every hop) is not built; a case that needs it starts as a
  new probe. **Superseded by D77 (round 69):** a transit tunnel is its
  own outside link; `externalTransit` and `sourceReturn` are gone.
  **Superseded in part by D73 (round 62):** BGP and BFD of a fabric
  link answer that link's peer address only (no port per interface, no
  4784 on fabric links), and the forward filter above is replaced by
  D73's guard table on every member. The R7 transit rules stay until
  transit tunnels become their own link class.
  **Amended round G11 (R9): upstream policy.** A border announces its
  `ownedPrefixes` and accepts only the peer's `acceptedPrefixes` (default
  nothing). `ttlSecurity` (GTSM, both ends) is per peer, default off. No
  session password: FRR reads it from `frr.conf`, which is in the Nix
  store, and a password added at runtime would be removed by the next
  reload. The
  shared IfState base has a stable module key so repeated service imports
  deduplicate, requires globally unique rendered WireGuard listen ports, and
  reserves them, together with entries from the composable clanServices-owned
  `clanServices.networking.reservedPorts` list, in
  `net.ipv4.ip_local_reserved_ports`.

  Source-return and netif policy tables never use the shared kernel/Cilium
  reserved set `{0,200,201,253,254,255,2004,2005}`. Source-return tables also
  avoid same-host netif policy tables and other source-return tables. Their
  independent rule priorities occupy a deterministic band below kernel `main`
  (32766) and are unique across all source-return and effective netif rules.
  `sourceReturnTable` and `sourceReturnPriority` pin either derived value.
  Netif policy tables and effective rule priorities are unique across
  instances. Every adjacency with two
  declared literal endpoints must share an address family. **Amended
  round G11 (R4): a hostname endpoint is an eval error.** IfState 2.5.1
  resolves a WireGuard endpoint name once, at apply, drops the endpoint
  when DNS fails then, and never resolves it again. The side whose address
  changes sets `endpoint = null` and dials out to the fixed side; a
  re-resolve timer is built only when a real case needs it.
  **Round G11 (R6): per-adjacency overrides bind both ends.** Two
  different `port` overrides are an eval error, the smaller `underlayMtu`
  override of the two ends applies to both, and `extraAllowedIPs` (D75:
  `extraPrefixes`, also a contract entry) is the union of both ends' lists, in both ACLs and in both ends' import and
  export prefix-lists (exact match). This is a
  declared-endpoint check, not the phase-5 per-host underlay reachability
  matrix. Wireguard-mesh rejects pairs with no endpoint on either side,
  overlapping `extraAllowedIPs`, and same-host routed-fabric listen-port
  clashes. The final literal `clan.core.networking.targetHost`, including an
  explicit override on a machine without netif, never names a fabric
  loopback, transfer, or tunnel address; optional user/brackets/port are
  parsed and IPv6 is normalized before comparison.
  `clan.networkFacts.forwarding` exports actual host forwarding intent from
  spines, the upstream ends of transit tunnels (D77; `border.forwarding`
  is gone), and k3s/rke2 nodes without a
  sysctl evaluation cycle; RA-enabled links on forwarding machines use
  `accept_ra = 2`.

  Each fabric adjacency has a symmetric timer profile: `site` = BFD 300 ms
  x3, `wan` = BFD 1000 ms x5 plus BGP keepalive/hold 10/30 seconds. Equal
  non-null `settings.site` values default to `site`; every other pair,
  and a member that names no site (the default, round 57), defaults to
  `wan`; an explicit per-adjacency profile overrides the default and two
  conflicting overrides are eval errors. Border upstream sessions always
  use `wan`. Both fabric ends and upstreams render FRR 10.7
  `neighbor <peer> timers delayopen 5`: DelayOpen applies on each inbound
  and outbound session recovery and delays establishment for up to five
  seconds. FRR 10.7.1 `bgp_bfd.c` starts BFD strict hold-time only when the
  effective BGP hold timer is zero, so strict hold-time is not this recovery
  hold-down. DelayOpen is fixed, not exponential flap damping; FRR route
  dampening is not substituted because upstream discourages it and its
  dual-stack coverage is incomplete. Periodic-flap behavior belongs to the
  phase-6 WAN soak. **Amended round G11 (R3):** fabric and Cilium
  sessions render `maximum-prefix 4096 warning-only` (a reset fabric session
  takes the node's loopback, API and etcd with it); an eval warning names
  an adjacency whose countable prefixes (members plus Kubernetes nodes)
  reach 80 % of the limit. Upstream sessions keep `restart 10`.
  `maximum-paths` is rendered once per address family, from
  `maximumPaths` (R8). Each distinct prefix set is one shared prefix-list
  (R10). Pod routes take their length from the cluster's published
  `network.podMaskSizeV4/V6` (`lib/kube-cluster/pod-mask.nix`, the
  CiliumPodIPPool `maskSize`, R11). **Supported size (R10):** about 30
  adjacencies on one machine; random ports and transfer /31s then collide
  on one machine with about 2 % and 1 % chance (an eval error naming the
  generator), at 100 about 22 % and 14 %. **Graceful restart (round G11,
  R2, accepted):** it is promised for a bgpd restart only. A restart of
  all of FRR stops bfdd too; whether the peers then drop the node at once,
  as for a dead node, or hold its routes stale is a race (`k3s-frr-failure`
  saw both). Accepted: BFD must still find a dead node fast. Drain a node
  before restarting FRR by hand. A deploy reloads FRR (nixpkgs
  `reloadIfChanged`) and restarts nothing.
  Every profiled neighbor also renders plain `bfd`; site profile defaults
  stay implicit and `use-underlays-nexthop-weight` is explicit, matching FRR
  running-config serialization. A no-op FRR reload therefore has an empty
  `frr-reload.py --test` diff, preserves peer uptimes, and leaves the RIB
  immediately identical; DelayOpen must never excuse reload-induced
  recovery. Stability takes precedence over faster reconvergence.

### Round 22 decisions (2026-10-30) — active

- **D64 Fabric and mesh allocations are committed public clan vars.** Every
  routed-fabric loopback IPv4/IPv6 address, node ASN, per-adjacency UDP port
  and transfer prefix, and every wireguard-mesh node IPv4/IPv6 address is
  generated once and read from vars at eval; none is recomputed from a
  machine or instance name. All allocation files set `secret = false` and
  `deploy = false`. Generator scripts use Python `ipaddress` and `secrets`,
  never shell arithmetic. Services receive the module-level `directory`
  argument and read values with `clanLib.getPublicValue` in `perInstance`;
  shared reads pass `machine = null`, selecting
  `vars/shared/<generator>/<file>/value`. Every value is trimmed and every
  missing value throws the exact `clan vars generate <machine> --generator
  <generator>` remedy rather than flowing into an address as null.

  `routed-fabric-<inst>-ula` is shared, has no validation, and is the only
  generator that writes the random RFC 4193 `fdXX:XXXX:XXXX::/48` `ula48`.
  `routed-fabric-<inst>-loopback4-pool` and
  `routed-fabric-<inst>-transfer4-pool` are separate shared generators, each
  writing one public non-deployed `pool` file with string-only
  `validation.pool`. Pool defaults are `198.18.0.0/17` and `198.19.0.0/16`.
  Member settings `loopback4Pool` and `transfer4Pool` must be equal on every
  member and must equal their recorded pool vars. Each per-machine
  `routed-fabric-<inst>-node4` depends only on `-loopback4-pool` and writes
  `ipv4` (a random non-network/non-broadcast host in the loopback pool);
  `routed-fabric-<inst>-node6` depends only on `-ula` and writes `ipv6` (a
  random host in `<ula48>:0::/64`). `routed-fabric-<inst>-asn` is an
  independent per-machine generator writing `asn` randomly in
  4200000000..4294967294, so repairing an address collision cannot reset BGP
  sessions or ASN-derived source-return defaults.

  Each sorted adjacency `<a>`, `<b>` declares three byte-identical shared
  generators on both endpoints, where the short hash names the canonical
  adjacency key and cannot alias hyphenated machine-name pairs:
  `routed-fabric-<inst>-adj-<hash>-port` has no dependencies, validates only
  `portStart`/`portEnd`, and writes `port`;
  `routed-fabric-<inst>-adj-<hash>-transfer4` depends only on
  `-transfer4-pool` and writes a `/31` `transfer4` from the transfer pool;
  `routed-fabric-<inst>-adj-<hash>-transfer6` depends only on `-ula` and
  writes a `/127` `transfer6` from `<ula48>:1::/64`. The `portRange` setting
  defaults to 10000–29999, below both the Kubernetes NodePort range and the
  kernel ephemeral range, and is member-uniform. Custom ranges must be
  disjoint from `clanServices.networking.reservedPorts` and, on Kubernetes
  members, 30000–32767. No machine name or machine-local value may differ in
  a shared generator's script, files, dependencies, or validation.

  `wireguard-mesh-<inst>-ula` and `wireguard-mesh-<inst>-prefixes` have the
  same independent lifecycle; the latter writes `ipv4-pool`, defaulting to
  `198.18.128.0/17`, disjoint from the routed-fabric loopback default. The
  per-machine `wireguard-mesh-<inst>-node4` depends only on `-prefixes` and
  writes `ipv4`; `wireguard-mesh-<inst>-node6` depends only on `-ula` and
  writes `ipv6`. A `loopback4Pool` or mesh `ipv4Pool` change therefore
  re-rolls only unpinned IPv4 loopbacks through `node4`; a `transfer4Pool`
  change re-rolls only adjacency `transfer4` prefixes; a `portRange` change
  re-rolls only adjacency ports. None re-rolls ULA, IPv6, ASNs, or unrelated
  adjacency values. Drift remedies state these exact effects. Explicit
  `ipv4`, `ipv6`, and `adjacencies.<remote>.port`
  settings override vars and remain the collision escape. Source-return
  table and rule-priority defaults use the allocated remote ASN with their
  existing formulas and retain all D63 collision assertions; their collision
  remedies name the existing per-adjacency pins rather than ASN
  regeneration. The generic `node_transport` export carries that allocated
  host ASN for local-router consumers, so k3s/RKE2 never recompute it. On a
  local-router member, `bgp.hostASN` is only a consistency pin: it must be
  null or exactly equal to the transport's allocated `asn`. It cannot renumber
  FRR, whose `router bgp` always uses the routed-fabric allocation. A differing
  pin is an eval error naming the machine, both ASNs, and the remedies (remove
  the pin or regenerate the member's `<service>-<instance>-asn` generator,
  with both name parts read from its resolved `node_transport` facts). A
  Cilium/host ASN collision remedy offers `bgp.ciliumASN` or that same
  facts-derived targeted ASN regeneration, never a `bgp.hostASN` pin or a
  hard-coded transport service name.

  IPv4 pool validation checks the lexical shape first: exactly one slash, a
  dotted-quad address, and prefix length 0–30. Only a matching value is parsed
  and checked for canonical network address and capacity, so malformed input
  produces the canonical-CIDR assertion rather than an uncatchable Nix error.

  Eval rejects missing allocations; allocated values outside their recorded
  pool or ULA `/64`; recorded pools that differ from current settings;
  fleet-wide duplicate loopback IPv4, loopback IPv6, and ASNs within an
  instance; per-host adjacency-port collisions with every other rendered
  WireGuard port; per-host duplicate transfer prefixes; unequal member
  pools; and allocation-pool overlap with each other, the ULA-derived `/64`s,
  member netif static underlay prefixes, and member kube-cluster
  pod/service/fabric-pool CIDRs. Network facts publish allocation pools and,
  in each adjacency's `generator` list, all three adjacency generator names
  (port, transfer4, transfer6) so same-host checks also reject overlaps across
  instances and services and explicit addresses in foreign pools. Duplicate
  transfer prefixes on unrelated hosts are valid. k3s/RKE2 reject a
  local-router host ASN equal to their Cilium ASN. Duplicate messages name
  both owners and direct regeneration at the newer machine; an adjacency
  command may name either endpoint. Regenerating a ULA is an explicit
  instance-wide IPv6 loopback/transfer renumber, never the remedy for an
  IPv4 pool edit. Orphaned `vars/shared/routed-fabric-*-adj-*` directories
  require an operator cleanup check because eval cannot enumerate the vars
  tree; the exported generator names provide the expected set.

  Random collisions are resolved once at generation time and then remain
  stable. With `k` random picks among `N` slots, the birthday approximation
  is `P(any collision) ≈ 1 − exp(−k(k−1)/2N)`: 102 loopbacks in a `/17` have
  about a 15% collision probability; a spine with 100 adjacencies has about
  22% for ports in 20000 slots and 14% for transfer `/31`s in 32768 slots.
  A generator cannot enforce cross-machine uniqueness because it sees only
  declared dependencies; a single whole-instance allocator is forbidden
  because adding a member would renumber everyone. Renaming a machine creates
  a new clan identity and new vars; no migration or rename shim exists.

  Hash-derived by design, and therefore outside D64: `adjacencyName`,
  `rflo<hash>`, FRR symbol names, per-adjacency IPv6 link-local addresses,
  the kube-cluster Cilium cluster id, Cilium ASNs, fallback local-router host
  ASNs, and pod/service CIDRs. Fabric-member local-router ASNs are allocated
  vars, not hashes. These remaining names and cluster-level values have
  separate pins and fleet checks.

### Round 23 decisions (2026-11-02) — active

- **D65 `remote-builder` is a fleet utility outside the cluster contracts.**
  Moved from external-systems/home. A `server` serves its store over
  `ssh-ng` to the restricted `nix-ssh` user (trusted, write) for every
  client key and an optional shared CI key whose private half is never
  deployed; `client`s get `nix.buildMachines`, a fail-fast ssh alias and the
  server's pinned host key. Every generator, alias and known-hosts entry is
  named `<instance>-…` (rule 5), so an instance named `remote-builder` keeps
  the vars it had in home. It touches no network renderer, FRR, Cilium or
  cluster object, and no D1–D64 decision constrains it. Eval-tested
  (`tests.systems.<system>.remote-builder`); no VM suite.

### Round 24 decisions (2026-11-11) — active

- **D66 The repo follows the external-systems org standard.**
  - **Inputs.** One org input, `org-pkgs` (`github:external-systems/pkgs`).
    `nixpkgs`, `flake-parts` and `import-tree` follow it; clan-core and
    kubenix follow those and `org-pkgs/treefmt-nix`.
  - **No dev partition.** `inputs.org-pkgs.flakeModules.default` supplies:
    - the formatter (`checks.treefmt`, every nixf-diagnose rule);
    - the docs site and deck (`documentation/docs`, `documentation/slides`,
      settings in `flake-parts/docs.nix`);
    - `checks.lock-sync`;
    - the VM-test runner.

    `checks.nix-unit` uses nixpkgs' `nix-unit` and walks `flake.lock` for its
    offline overrides.
  - **VM suites.** Each service registers its suites in the top-level
    `clanTests.<suite>` (24 today). `flake-parts/clan-tests.nix` wraps each
    one in clan-core's `clanTest` and passes it to `vmTests.tests`, so
    suites stay under `legacyPackages.<system>.vmTests` (D62). k3s and RKE2
    suites that test one contract (`single`, `join`, `ha`, `data-plane`,
    `clustermesh`, `external`, `selective`) share one
    body in `lib/kube-cluster/tests/vm/<suite>.nix` behind thin per-service
    wrappers; every distro difference is an explicit `distro` branch. Test
    scripts group their steps in `with subtest(...)` phases, so a run
    summary names the failing phase, and still end with their `<SUITE>_OK`
    marker. Test vars are generated during evaluation by clan-core's
    `clanTest`; there is no update-vars step.
  - **Owner-approved limits for this repo,** sized for euc-hel-0 (128 GiB,
    36 threads):
    - 96 GiB and 36 vCPUs per suite;
    - 16 GiB and 8 vCPUs per VM;
    - a 2-hour default timeout.

    RKE2 nodes need at least 4 GiB and 2 vCPUs, and planned topologies are
    larger than today's. Raising the limits needs the owner's yes.
  - **Parallel runs.** `vm-test --all --remote` boots suites side by side,
    largest first, while their VMs fit `vmTests.parallel` (24 vCPUs and
    96 GiB); a suite larger than the budget runs alone. A suite that fails
    beside others is rerun alone; passing then is `PASS(!)`, a pass with a
    warning that it is timing-sensitive under load. A result already in the
    store is `CACHED`: nothing booted, so it is not a pass of this run.
    `--rebuild` boots a fresh copy and works with `--remote`; `--serial`
    runs one suite at a time; `--resume` continues an interrupted `--all`
    run, skipping suites whose last result passed for the same test
    derivation.
  - **Faithful test refactors.** A refactor of suites (subtests, shared
    k3s/RKE2 bodies, rewrites) is proven with `nix run .#suite-snapshot`
    before and after (`--pin` the baseline's `clan.directory`) and
    `nix run .#suite-compare`: every node derivation and every normalized
    test script equal the baseline. `vm-test --check` rejects `| grep -q`
    in test scripts.
  - **Evaluation warnings.** `check` and CI run `nix run .#flake-check`:
    warnings matching org-pkgs `evalWarnings.deny` (ignored, removed or
    insecure config) fail; the rest are listed.
  - **Eval checks off in CI.** `vmTests.flakeChecks.enable = false` keeps the
    whole-suite evaluation out of CI. `vm-test --check` runs the same checks
    one suite per process.
  - **Results.** The result is the exit status of the sandboxed build. Each
    suite writes `.vm-tests/<suite>/{build.log,summary.txt,result.txt}`
    (gitignored). This replaces the
    `.baton-pass/vm-logs` path and the runner's marker check from round 20.
  - **Editor, CI and dev shell.** The dev shell is devenv (`devenv.yaml`
    imports `org-pkgs/devenv`). CI is the org `ci.yml` (`ci / flake-check`;
    Pages at `clanservices.external.systems`; `0.0.<commits>` releases).
    nixd settings are in `.vscode/`.

- **D67 Clusters run on an IPv6-only underlay.** *(suite-verified, no
  service code needed for the join; `<distro>-v6only`,
  `<distro>-clat-<transport>`. The CLAT itself and its `devices` entry
  are still set by the suites, not rendered by a service:
  `specs/gateway.md` G5, planned)*
  - **Why.** A public IPv4 costs money in the cloud. Clan machines
    there have no IPv4 address on any NIC (`specs/netif.md` U13, N45).
  - **Clusters stay dual-stack inside** (§3.2): applications hard-code
    IPv4, so single-stack IPv6 clusters are not a goal.
  - **How.** Node addresses stay the stable dual-stack fabric loopbacks
    (D47); the control-plane endpoint stays IPv4 on the fabric (D60).
    The IPv4 a node needs is a private fabric address. IPv4 routes ride
    IPv6 BGP sessions (`extended-nexthop`) and tunnels with IPv6
    endpoints.
  - **IPv4 egress.** The host uses `nat-gateway` (NAT64 and DNS64). Pod
    IPv4 egress is `specs/gateway.md` G5: a CLAT on the node, or NAT44
    over the fabric as the fallback.
  - Proven by suites on both transports and both distros (rounds 49
    to 51): see the status line. What they do not cover is listed in
    `specs/gateway.md` §13.

- **D68 `router` and `nat-gateway` are governed by `specs/gateway.md`.**
  *(planned, 2026-11-20)* Two clanServices over the private
  `lib/gateway/`: the edge of a LAN, and IPv4 reach for machines that
  have none. They are host networking, outside the two cluster
  contracts (D39). That file is their contract and status authority
  (decisions G1–G23), as `specs/netif.md` is for netif.

- **D69 NodePorts answer on the node addresses only.** *(implemented,
  2026-11-21; eval `test_nodePortAddresses`; suites `<distro>-clat`,
  subtest "a NodePort answers on the node addresses from the other
  node, and not on a NIC address from outside the cluster (D69)",
  `CLAT_NODEPORT_OK`; the former `<distro>-data-plane-tunnel` proof
  went with D72)*
  - **Why.** Cilium serves a NodePort in eBPF, before nftables, on the
    first address of every link in `devices`. A link in `devices` that
    faces the outside (the underlay for a floating address, the CLAT
    link of `specs/gateway.md` G5) therefore opened every NodePort to
    the outside, past the node firewall. Every `LoadBalancer` Service
    allocates a NodePort, so this was the common case, not a corner.
  - **How.** The profile renders `nodePort.addresses` (ConfigMap key
    `nodeport-addresses`): each member's node addresses as host
    prefixes (`/32`, `/128`). A NodePort answers there and on no other
    address. A packet to another address of a `devices` link reaches
    the host stack, where the node firewall decides.
  - **Unchanged.** LoadBalancer addresses (LB-IPAM pools, floating
    addresses, Node IPAM) are their own frontends, not NodePorts.
    ClusterMesh `node-port` exposure publishes node addresses (D60),
    which are in the list.
  - `cilium.helmValues.nodePort.addresses` overrides the list. Cilium's
    host firewall was the rejected alternative: it needs node policies
    and can lock out SSH, WireGuard and BGP.

- **D70 CoreDNS replicas never share a node.** *(implemented,
  2026-11-21; eval `test_coreDNSSpread`; suites
  `<distro>-ha`)*
  - **Why.** The anti-affinity was soft and the bundle applies before
    the second node is Ready: both replicas started on the first node
    and stayed. When that node died, cluster DNS was gone.
  - **How.** A cluster with two or more members renders
    `topologySpreadConstraints` on the clan CoreDNS Deployment: one
    replica per node, `DoNotSchedule`, `minDomains: 2`. The second
    replica stays Pending until a second node is Ready. A one-member
    cluster keeps the soft rule and both replicas.
  - While a node is down its replica is Pending, not moved: one replica
    serves. That is the price of never sharing a node in a two-node
    cluster.
  - Not covered: `distroDefaults.enable = true` keeps the distro's own
    CoreDNS and its placement.

- **D71 The kube services render Cilium's `devices` from netif facts.**
  *(owner, 2026-11-23; implemented round 54)* Amends D58, where
  `devices` derive from the transport only. Full rules:
  `specs/gateway.md` §14.2.
  - Per node: the transport link(s), the CLAT link where a CLAT runs
    (G5), the underlay link(s) where the underlay has no IPv4, and on
    a `nat-gateway` gateway the links of its uplink zone (round 55),
    and on a `router` its WAN link (round 56; `specs/gateway.md` G25).
    On every node: the link that owns its default route (round 56).
  - Names come from netif's zones (N10), so a mixed fleet works:
    `eno1`, `enp0s1`, `wlp2s0` in one cluster.
  - A VPN link (`tailscale0` and the like) is never in `devices`; an
    eval assertion refuses it.
  - Settled (round 54): one cluster-wide list, the union of exact
    names, as the transport's links already were. Rejected for now: a
    `CiliumNodeConfig` per node, wildcards.
  - Built in `lib/kube-cluster/devices.nix`; the CLAT link comes from a
    member's `nat_gateway` export, the IPv6-only underlay from its
    `netif` export (links of the client's uplink zone with no static
    IPv4 and no DHCPv4). A VPN link (zone `vpn` or `tailnet`, or a name
    starting `tailscale`, `wt`, `nb-`, `zt`, `tun`) fails eval, also
    when set in `cilium.helmValues.devices`.
  - Hand-set `cilium.helmValues.devices` is gone from `<distro>-clat`.
    `k3s-clat-mapped` keeps it: it proves the alternative in which the
    CLAT link is not a device. `<distro>-data-plane` still adds `eth1`
    by hand for its foreign router's VIP ingress (allowed: a superset).

- **D72 Native routing only; Cilium tunnel mode and `wireguard-mesh`
  are removed.** *(owner, 2026-11-23; implemented round 53)* Revokes D58's tunnel
  profile and "`wireguard-mesh` is a supported tunnel transport".
  - **Why (owner):** native routing is always preferred; VXLAN adds
    overhead and sits inside WireGuard anyway; FRR makes BGP, outside
    services and the flat layer-3 fabric easy; tunnel mode cannot use
    BGP pools, fabric pools, G20's service prefix or the router as a
    fabric member; two modes double the suites, wall time and code for
    every new feature (CLAT, D71).
  - **Accepted cost:** FRR is on every node, with no second data plane
    to fall back on. Answered by suites for FRR failure (bgpd crash,
    bad reload), not by a second mode. Upstream users who want VXLAN
    are not a goal (AGENTS.md rule 10).
  - **What goes:** `services/wireguard-mesh`; Cilium `routingMode:
    tunnel` and `tunnelProtocol`; the tunnel branches in
    `lib/kube-cluster` (`cilium.nix`, `bundle.nix`, `assertions.nix`,
    `fleet-checks.nix`, `mesh.nix`, `transport.nix`); `mode` and
    `tunnelProtocol` in `node_transport` (one mode needs no field, no
    shim); the suites `<distro>-data-plane-tunnel`,
    `<distro>-clustermesh-tunnel`, `<distro>-clustermesh-selective-tunnel`,
    `<distro>-clat-mesh`, `k3s-clat-mesh-mapped`, `wireguard-mesh`.
  - **What moves onto `routed-fabric`:** the suites that use the mesh
    only as their base: `<distro>-single`, `-join`, `-join-netif`, `-ha`,
    `-clustermesh-external`, `k3s-modes`, and `routed-fabric` as base in
    `selective` and `data-plane-fixtures`. They keep their contract and
    their `*_OK` marker. Where a `-fabric`/`-native` twin already exists
    (`ha-fabric`, `clustermesh-external-native`, `modes-fabric`), the
    two merge into one suite under the plain name.
  - **Nothing is lost:** before the removal, tag the last `main` commit
    that has tunnel mode `tunnel-mode-final` and push the tag.
  - **Order:** after PR 35 merges, the removal is the first PR of the
    next session, before any service code, so the CLAT and D71 are
    built once.
  - **Done (round 53):** the code above is gone. The suites moved or
    merged as listed; `<distro>-clat-fabric` became `<distro>-clat`
    and `k3s-clat-fabric-mapped` became `k3s-clat-mapped`. The FRR
    failure suite is `k3s-frr-failure` (`K3S_FRR_FAILURE_OK`).
    `<distro>-clustermesh-tunnel` was not dropped but ported to the
    fabric as `<distro>-clustermesh-nodeport`. The tag
    `tunnel-mode-final` is pushed.

### Round 62 decisions (2026-11-27) — active

- **D73 Link contracts and one guard table** *(round 62; design
  `specs/design-routed-fabric.md` §2, §3.2, §3.3, §3.10; owner H3, H4,
  H10, H20)*. A link carries a packet only if BGP may carry its route.
  - **Contract.** Per adjacency `sources` = cidrs of `import` plus the
    peer's transfer /32 and /128; `destinations` = cidrs of `export`
    plus this end's transfer addresses. WireGuard AllowedIPs =
    `sources` (an `externalTransit` link adds 0/0 until transit tunnels
    land). The FRR lists read `import`/`export` as before. Both sets
    are in the fact `clan.networkFacts.fabric.<i>.adjacencies.<r>`. The
    two ends mirror (nix-unit `test_contractMirror`, `hostile-fabric`
    C01).
  - **Guard.** One table `inet routed-fabric-<instance>` on every
    member with an adjacency. `F` = loopback pool, transfer pool, ULA
    /48 and every member's stable address (D75 removed the member
    list: pinned loopbacks lie in their pool). Chains: `ingress` (filter,
    prerouting, priority raw) jumps each fabric link to its
    `link_<L>` chain (source not in `src_<L>` or destination not in
    `dst_<L>`: counted drop), accepts local links (`lo`, the fabric
    dummy, `cilium*`, `lxc*`), drops a fabric source from any other
    link, accepts `fabricInside` links, drops any other link's packet to
    `F`; `forward` (priority filter − 5) sends packets from a fabric
    link to `from_fabric` (a spine relays to fabric links; pod and
    inside links pass; else counted drop) and packets into a fabric link
    to `into_fabric` (pod and inside links pass; else counted drop);
    `egress` (postrouting) drops a packet to `F` that leaves by a link
    outside the fabric. Stateless, default deny only by a final drop in
    the two link chains (never `policy drop`: a router's LAN to WAN is
    not the fabric's, G25). Rules are found by their comment.
  - **Sessions.** Per adjacency four input rules: TCP 179 and UDP 3784
    (TTL / hop limit 255) from the peer's transfer address to this
    end's, on that link. No 4784 and no `ttl-security` on fabric
    sessions (H20). Upstream peers keep D63's rules.
  - **Fail closed.** FRR is ordered after `nftables.service` and its
    `ExecStartPre` waits up to 80 s for the guard table (the unit's
    start limit would end a check that fails at once). A guard removed
    at run time is not noticed; on a running machine zebra `-r` keeps
    the kernel routes while FRR waits.
  - **Inside links.** `clan.networkFacts.fabricInside` lists links whose
    hosts may reach fabric addresses through this machine: the CLAT and
    NAT64 host links always, a router zone with `fabric = true`.
  - **Limits.** L1: a packet for a pod on a kube node enters Cilium
    before netfilter, so pods are kube's to guard (H12). L3: a rooted
    spine can forge member sources (§6.12). L4: a member can reset its
    own BGP session.

### Round 63 decisions (2026-11-27) — active

- **D74 The kube guard table; the rke2 supervisor front for members**
  *(round 63; design `specs/design-kube.md` §3.3, §8 item 1; owner H1,
  H10, H19)*.
  - **Guard.** One table `inet kube-<instance>` on every member with
    fabric links (a manual-address node had none until kube step 3
    removes that mode). Chain `ingress` (filter, prerouting, priority
    raw, policy accept): `iifname` in the fabric links, `lo`,
    `cilium*`, `lxc*` and `clan.networkFacts.fabricInside` accepts;
    a packet to the pod or Service CIDRs from any other link is a
    counted drop with the comment "outside to the cluster's pods and
    Services". Readers find the rule by that comment.
  - **Limit.** A packet that a Cilium device delivers to a local pod
    never enters netfilter (design §3.1, probe P1): the table guards
    non-Cilium links and packets for a pod on another node. The
    clusterwide policy (kube step 7, H12) guards the rest.
  - **Supervisor front.** The rke2 supervisor's HAProxy front
    (`8442 + cilium.id`) is in `memberOnlyPorts` with the supervisor
    (9345): members only, never the pod CIDRs (K-A2).
  - **Runtime.** `services.rke2.package` is the effective
    `packages.rke2`, as k3s already did (K-A1).
  - **Suites.** `<distro>-hostile`, one body; every verdict group has a
    positive control that gates the suite like a verdict (H19).

### Round 66 decisions (2026-11-28) — active

- **D75 Fabric options, link hardening, fail closed** *(round 66;
  design `specs/design-routed-fabric.md` §3.5 point 2, §3.6, §3.7,
  §3.8, §3.10; owner H5, H16)*. Amends D73.
  - **Options.** Addresses and prefixes typed (`lib/ip.nix` types).
    `adjacencies.<r>.extraPrefixes` replaces `extraAllowedIPs`.
    `firewall.trust` removed. `acceptedPrefixes` entries asserted:
    `<prefix>( (ge|le) N){0,2}`.
  - **Pins (A5).** A pinned `ipv4` lies in `loopback4Pool`; a pinned
    `ipv6` lies in `loopback6Pool` (new, member-uniform, null = the
    generated `<ula>:0::/64`). `F` = loopback4 pool, transfer4 pool,
    ULA /48 and `loopback6Pool`: D73's member list is gone.
  - **Origin (R-A5, I10).** What a member may originate
    (`originRoutes`): every `shared-bgp` pool of its clusters and the
    `node-bgp` pools it owns. It feeds the spine's import from a leaf,
    the leaf's export, the spine pair, and the import from the local
    Cilium session. Consumption reads every pool.
  - **Owned prefixes (A3, A4).** No prefix shorter than /8 (IPv4) or
    /16 (IPv6); no overlap with `F` or a cluster's pod or Service
    CIDRs. A7 is a warning: a pool in 10/8, 172.16/12, 192.168/16 or
    100.64/10 on a member whose underlay takes DHCP.
  - **Link hardening.** Per fabric link (IfState `sysctl`): the netif
    baseline (N47) and `accept_ra = 0`; no `rp_filter` (a per-link value
    does not hold). Global `arp_ignore = 1`, `arp_announce = 2` with
    `mkDefault`. On a member with a Cilium neighbor the guard has a
    chain `local_out` (output): TCP to port 179 on `lo` from a non-root
    user is a counted reject.
  - **Fail closed.** IfState routes `type = "unreachable"`,
    `preference = 4294967000`, for every prefix of `F`, main table, no
    `dev`. Readers of `routing.routes` accept routes without `dev` and
    `table`.

### Round 67 decisions (2026-11-28) — active

- **D76 A fabric always; HAProxy on loopback; one firewall matrix**
  *(round 67; design `specs/design-kube.md` §3.2, §3.6, §3.9, §8 items 3
  and 4; owner H7, H10)*. Amends §6.3, §6.6, §6.12 and D74.
  - **Fabric.** `network.fabric` is required; there are no manual
    addresses. Every member's node addresses, links and MTU come from
    its `node_transport` export; a member without one is an eval error.
    The mesh group defaults to the fabric instance.
  - **Options.** `domain` matches `[a-z0-9]([-a-z0-9.]*[a-z0-9])?`; the
    pod, Service and fabric-pool CIDRs are `lib/ip.nix` prefixes. The
    parity check covers `firewall` and a distro's own options (K-A8).
  - **README (H7).** The quick start evaluates in a nix-unit test with no
    failed assertion of the services.
  - **HAProxy.** Fronts bind `127.0.0.1` and `::1` only; the kubeapi name
    resolves there. Server lines pin `source` to the node's fabric
    address. A server's fronts are `7442 + id` and `+1000`; an rke2
    agent's supervisor front is 9345. haproxy stays ordered after
    `ifstate.service` (ordering, not a requirement; the `source`
    contract of `specs/target-design.md` §3).
  - **Firewall.** One matrix of rows (`matrix`, `renderMatrix`); each row
    names ports and source classes (`members`, `servers`, `pods`).
    Rows: `api`, `supervisor`, `kubelet`, `cilium-health`, `etcd`. Every
    rule is guarded by the fabric links and the local pod links; no link
    is trusted. New option `firewall.kubeletFromPods` (default false).

### Round 69 decisions (2026-11-28) — active

- **D77 Transit tunnels, keys per link, consumption by pool, fabric origin**
  *(round 69; design `specs/design-routed-fabric.md` §3.4, §3.9, §3.11, §3.12;
  owner O1, H5, H11)*. Supersedes D63's R7 paragraph and the transit
  exemptions of D73.
  - **Transit tunnel.** `border.transit.<upstream> = { return ? true;
    table; priority; port; underlayMtu; }` on the owner (a border).
    The upstream end is derived (`transitDown`). One WireGuard link
    `rt<13 hex of sha256 "transit:<adjacency key>">` per tunnel, beside
    any fabric adjacency of the same two machines; a shared port
    generator and a key pair per end (`routed-fabric-<i>-transit-<16
    hex>-{port,key}`). No address, no BGP, no transfer prefix.
    Owner: ACL 0/0; with `return`, a rule `from <owned>` per prefix to
    a table whose default is `dev rt…` (no `via`). Upstream end: ACL =
    the owner's `ownedPrefixes`, routes `<owned> dev rt…` in main.
    The tunnel is in no list of the guard (an outside link) and gets
    three rules: owner `ingress` "transit: outside reaches
    ownedPrefixes only"; upstream `forward` "transit: our own source
    from outside" (`ours` = `F`, every prefix a member may originate
    or consume, the owners' prefixes); both ends a `clamp` chain
    (`forward`, priority mangle, `maxseg size set rt mtu`). The tunnel
    is exempt from the strict reverse-path check (I11: the guard and
    the ACL judge its sources). It is a `forwardLinks` entry and a
    `node_transport` interface with `outside = true`; the kube service
    reads `fabricInterfaces` (without it) for its guard, reverse-path
    accept and firewall matrix, and `interfaces` (with it) for Cilium
    `devices`.
  - **Derived forwarding.** `forwarding` = spine, or upstream end of a
    tunnel. A border ends outside traffic and relays none.
  - **Assertions.** A1: a border has `ownedPrefixes` and
    `upstreamPeers` or `transit`. A2: a tunnel names another member,
    and no member names the owner back. A6: tunnel names, ports and
    return tables and priorities join the collision checks (reserved
    tables, netif tables and priorities, below 32766). H5: a warning
    when a border has no upstream session.
  - **Keys.** Every WireGuard link (adjacency or tunnel) has a key
    pair per end, generator `<base>-key` (not shared, same name on both
    ends; `privatekey` deployed `0400`, `publickey` public, read by the
    other end with `getPublicValue`), and a preshared key, generator
    `<base>-psk` (`share = true`, one secret file `psk`, declared by
    the two ends only), rendered as IfState `private_key`,
    `preshared_key` with `!include`. The machine generator
    `routed-fabric-<instance>` is gone. Both restart `ifstate.service`.
    The facts `adjacencies.<r>.keyGenerator`, `pskGenerator` name them.
  - **Consumption by pool.** `consumptionRoutes` carries `hosts = []`
    and `hostPools` = loopback4 pool, `<ula>:0::/64` and
    `loopback6Pool` (A5 puts every loopback there): the prefix-list
    entry `<pool> ge 32 le 32` (`ge 128 le 128`), the WireGuard ACL and
    the guard's sets name the pool. A spine's import from a leaf and a
    leaf's export stay exact. `frr.nix` route sets have the field
    `hostPools`.
  - **Fabric origin.** Export `fabric_origin = { prefixes; }` (routed-
    fabric's interface, an `exports.inputs` of the service). Per member
    `fabricOriginOf` (inventory only): rendered as `network` on the
    member, in the `extra` field of its `originRoutes` (the spine's
    exact import from it and its export) and of every other member's
    `consumptionRoutes`; so in that link's sources only, and in every
    other member's consumption. Asserted: CIDRs, no overlap with `F`,
    a cluster's pod or Service CIDRs, or another member's origin. The
    producer is the router (its fabric zones, G32).
  - **Removed:** `adjacencies.<r>.externalTransit`, `sourceReturn`,
    `sourceReturnTable`, `sourceReturnPriority`, `border.forwarding`;
    the facts `externalTransit`, `sourceReturn`.

### Round 70 decisions (2026-11-28) — active

- **D78 The kube services after the target design: tokens, policy,
  Service fronts, the init decider, Pod Security** *(round 70; design
  `specs/design-kube.md` §3.4, §3.5, §3.7, §3.8, §3.11, §8 items 5 to 9;
  owner O2, O3, O4, H21, H22)*. Amends §3.3, §6.5, §6.9, §6.10, §6.12.
  - **Tokens (step 6, S12, T4).** Both join tokens have the full form
    `K10<pin>::server:<secret>` / `K10<pin>::node:<secret>`, 32 random
    bytes of secret. The pin is `rancher-pki-<i>/ca-hash`, the SHA-256 of
    the DER of the root certificate (k3s `hashCA` hashes the root of a
    bundle of more than one certificate; our `server-ca.crt` is a chain
    of three). Both token generators depend on the PKI generator. A
    server's unit `<distro>-<i>-token-stamp` runs before the server: with
    etcd data and a stamp that differs from the hash of the token file it
    refuses, naming `<distro> token rotate`; the server unit writes the
    stamp (`<dataDir>/server/token-stamp-<i>`) after each good start.
  - **Pods refuse the outside (step 7, O2, H21).** The bundle renders
    `CiliumClusterwideNetworkPolicy/clan-outside-to-pods`: endpoint
    selector `clan.lol/outside NotIn [allow]` and
    `io.cilium.k8s.namespace.labels.clan.lol/outside NotIn [allow]`,
    `enableDefaultDeny` off for both directions, `ingressDeny:
    [{fromEntities: [world]}]`. Only the exact value `allow` opens (the
    probe's `DoesNotExist` opened on any value; `NotIn` is stricter).
    `world` is every address that is no member, no pod of this cluster
    and no mesh peer: an outsider, a fabric member outside the cluster
    (O2), a host of a router zone with `fabric = true` (H21). The deny is
    stateful: a pod's own connections and their replies pass. The
    `clustermesh-apiserver` pod template carries the label. Option
    `outsideIngress.policy` (bool, default true, cluster-level parity).
    Amends §3.3: one exposure guard is part of the data plane.
  - **The init decider (step 5, S13).** Every member renders
    `<distro>-<i>-state.socket` (`ListenStream` on its node addresses,
    port `9442 + cilium id`, `FreeBind`, `Accept`, 8 connections) and the
    template service (root, read-only sandbox, no capabilities, no
    network of its own) that prints `data`, `joined` or `empty`. Firewall
    row `state-beacon`: every node, from the servers. The decider is unit
    `<distro>-<i>-init-guard` on the `clusterInit` server (§6.10): it asks
    every other member, agents too. A closed port proves nothing; only a
    member's own `empty` lets it found. k3s renders `clusterInit = false`
    for the nixpkgs module and `cluster-init: true` in `config.yaml`. The
    rejoin drop-in carries the instance in its name (hard rule 5).
  - **Pod Security and audit (step 9, O4).** Options
    `podSecurity.enforce` (`privileged` | `baseline` | `restricted`,
    default `baseline`) and `audit.enable` (default true), cluster-level.
    Every server gets `/etc/rancher/<distro>/pod-security.yaml` (an
    `AdmissionConfiguration`: enforce the option, warn and audit
    `restricted`, `kube-system` exempt) and, with audit,
    `/etc/rancher/<distro>/audit-policy.yaml` (`omitStages:
    [RequestReceived]`; `None` for `/healthz*`, `/readyz*`, `/livez*`;
    `Metadata` for the rest), both real files (mode 0644). k3s:
    `kube-apiserver-arg` `admission-control-config-file`, `audit-policy-file`,
    `audit-log-path=<dataDir>/server/logs/audit.log`, maxage 30, maxbackup
    10, maxsize 100. rke2: `pod-security-admission-config-file`,
    `audit-policy-file` (rke2 writes and rotates the log itself). A
    namespace label `pod-security.kubernetes.io/enforce` opts out.
    `configOverrides.kube-apiserver-arg` is appended after the service's
    entries; an entry starting with `admission-control-config-file` or
    `audit-` is refused, as are the keys
    `pod-security-admission-config-file`, `audit-policy-file`, `profile`.
    rke2 `profile` is `nullOr (enum ["cis"])`, cluster-level; `"cis"` sets
    the module's `cisHardening`. Amends D25 (CIS by default stays
    planned; Pod Security is the default now).
  - **Service fronts by source (step 8, O3, H22).** A Service front (a
    LoadBalancer address or a NodePort) answers the Service's
    `loadBalancerSourceRanges` only:
    - `cilium-config` `bpf-lb-source-range-all-types: "true"` (Cilium
      judges ranges on every front, NodePort included, both families,
      ETP Cluster and Local); `cilium.helmValues` may not turn it off,
      nor change `nodePort.addresses` (D69);
    - the bundle renders `clan-service-sources`: a MutatingAdmissionPolicy
      (JSONPatch) gives a LoadBalancer Service without ranges the allowed
      set, and a ValidatingAdmissionPolicy (`failurePolicy: Fail`,
      `Deny`) refuses type NodePort, `externalIPs`, a LoadBalancer
      Service without ranges and a range outside the allowed set. The
      allowed set is every member's node addresses, the pod CIDRs and the
      new option `nodePorts.allowedSources` (prefixes, both families).
      A namespace labelled `clan.lol/service-sources=any` and
      `kube-system` are not judged. Option `nodePorts.admission` (default
      true). Both are cluster-level (parity).
    - Ranges judge sources outside the cluster only: a member or a pod is
      translated at `connect()` and never judged.
    - The ClusterMesh API Service: §6.5.
    - Exposing a workload to an outside source takes both gates: the
      source in the Service's ranges (inside `nodePorts.allowedSources`)
      and the backends labelled `clan.lol/outside=allow`.

### Round 73 decisions (2026-11-28) — active

- **D79 The fabric origin is a default allowed source of a Service
  front; the ClusterMesh API server under rke2's CIS profile**
  *(round 73; the integration of D77, D78 and G32)*. Amends D78.
  - **Allowed sources.** `serviceSources` (the admission policy
    `clan-service-sources`) is the members' node addresses, the pod
    CIDRs, **the `fabric_origin` prefixes of every machine on the
    cluster's fabric** (`network.fabric`; a router's zones with
    `fabric = true`, G32) and `nodePorts.allowedSources`. Derived from
    the exports: a zone the owner opened to the fabric is a source a
    Service may name, with no second list to keep in step. The second
    gate is unchanged: the backends need `clan.lol/outside=allow` (H21).
  - **Defaults stay the least** (full VM run, round 73). The mutating
    policy gives a Service without ranges the members and the pods
    only; the fabric origins and `nodePorts.allowedSources` are
    allowed, never default. The first build gave the whole allowed set
    as the default, and `<distro>-hostile` K10n, K13 and K17 caught it:
    mallory (in `nodePorts.allowedSources` for K11o) reached `web`'s
    NodePort and LoadBalancer addresses. `bundle.nix` takes
    `serviceSources = { defaults; allowed; }`; nix-unit
    `test_serviceSourcesFabricOrigin` checks the default patch.
  - **ClusterMesh under CIS.** RKE2's CIS profile renders a
    NetworkPolicy in `kube-system` that admits pods of `kube-system`
    only, which would cut every ClusterMesh peer off the
    clustermesh-apiserver. With `profile = "cis"` the bundle renders the
    CiliumNetworkPolicy `clan-clustermesh-apiserver` in `kube-system`:
    ingress to `k8s-app=clustermesh-apiserver` on TCP 2379 from the
    ClusterMesh API Service's own source ranges (D78) and from the
    entities `host` and `remote-node` (a front that forwards to another
    node's backend hands the flow over as that node). Policies add up:
    the profile's policy still refuses the rest. Not rendered without
    the profile.
  - **Not booted yet:** a ClusterMesh between rke2 clusters under the
    CIS profile (open item; `rke2-cis` runs one cluster).

