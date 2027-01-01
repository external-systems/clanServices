# Glossary

One term per concept. The decisions (D..) are in `specs/decisions.md`.

## The words of the data plane contract

- **Underlay** — the links a machine has under the tailnet: provider
  network, LAN, Wi-Fi.
- **Tailnet** — the one network between the clan's machines: Tailscale's
  WireGuard, run by the clan's own Headscale (D264, D300).
- **Node** — a machine of a cluster.
- **Entry** — a machine that takes a cluster's public addresses in and
  spreads them over the nodes (role `entry` of `edge`, D274).
- **Relay** — a machine that carries the tailnet's packets when two
  machines find no direct path (DERP, role `relay` of `headscale`, D267).
- **Elastic worker** — a worker that joins from an image and leaves
  without a deploy (D280).
- **Mode** — a NixOS specialisation of a machine, changed by reboot.
- **Zone** — a segment behind a router. Default deny between zones.
- **Entry address** — a public address of a cluster that arrives on its
  entry and goes from there to every node with a ready backend.
- **Floating address** — a public address a provider can move between
  machines. The `floating-ip` service moves it.
- **Dual-stack** — every machine has an IPv4 and an IPv6 address (D149).
- **Sender truth** — a packet's source address proves which class of
  machine sent it.
- **Efficient** — the meaning of "performant" here: shortest path, no
  loops, no double encryption or encapsulation, no avoidable CPU.
- **hrobot, hcloud** — a Hetzner bare-metal machine; a Hetzner Cloud VM.

## Other terms

- **Bootstrap contract** — distro install/join, PKI, HAProxy kubeapi HA,
  bootstrap bundle, and control-domain substrate.
- **Data-plane contract** — Cilium (native routing only, D72), LB
  IPAM pools, FRR/BGP/Zebra, ClusterMesh,
  in-cluster CoreDNS (cluster.local), and the tailnet under it.
- **Day-2 GitOps** — everything in-cluster outside those contracts.
- **Bootstrap bundle** — one kubenix manifest set applied by SSA on
  the clusterInit node at boot and on each deploy that changes it; it
  prunes only its own labelled objects (D40).
- **Cluster services** — the public `rke2` and `k3s` clanServices over
  the private shared library; not Rancher Manager.
- **Shared lib** — `lib/kube-cluster/`: interfaces, renderers, vars, and
  assertions shared by distro services.
- **Artifact flake** — `external-systems/pkgs`: nixpkgs/flake-parts
  authority, distro and IfState overlays, runtime packages, committed
  manifests, per-system airgap images, and test fixtures (D62).
- **Distro** — `rke2`, `k3s`, or reserved upstream `kubernetes`.
- **Minimal base** — no packaged add-on of rke2 or k3s runs, and no
  option turns one back on (D42, DP-K15).
- **CNCF posture** — CNCF projects for clan-rendered in-cluster components;
  host FRR, Tailscale, and HAProxy are exempt.
- **Kubenix rendering** — typed Nix module resources; chart inflation only
  in the artifact flake at update time.
- **IFD** — import-from-derivation, forbidden in clanServices evaluation.
- **Base manifest** — a chart rendered with the canonical fleet-uniform
  profile and committed as source in the artifact flake (D26, layer 1).
- **Managed base** — the labelled clan-rendered objects installed by the
  bootstrap bundle; Nix-owned for the cluster's whole life (D43); tenant
  resources are GitOps-owned.
- **Bundle writer** — the `clusterInit` server: the one server that
  applies the bundle, at its start, on a deploy and on a 5-minute repair
  timer, while it holds the writer Lease (D40, D85).
- **Guard copy** — the ConfigMap `kube-system/clan-guards`: the guard
  objects and Cilium's safety keys as the writer applied them. Every
  server restores guards and judges Cilium drift from it.
- **Control domain** — a GitOps hub that manages spoke clusters. Out of
  scope (D43); every cluster is standalone.
- **Read-only credential** — a per-cluster client certificate (CN
  `readonly-<instance>`, O `cluster-readers`) and kubeconfig for read
  access without Secrets, meant for AI agents (D38; planned).
- **Mirror Service** — selectorless ClusterMesh-global Service and
  EndpointSlice exposing a cluster's kube-apiserver.
- **Bootstrap plane** — clan vars custody for cluster CAs, tokens,
  kubeconfigs, ClusterMesh material, Hubble certificates and HAProxy
  checks.
- **IfState** — the exclusive static network renderer (D61), 2.5.x (the
  exact pin is in the upstream-facts versions table). It reconciles links, addresses, static/policy routes,
  rules, and sysctls live without reboot; no systemd-networkd, netdevs, or
  scripted network units. FRR/Zebra and Cilium retain dynamic ownership.
- **netif contract** — `specs/netif.md` (decisions N1–N45; its own
  glossary is `netif/glossary.md`): netif is the
  only network contract in the inventory; IfState renders it in IfState
  modes and NetworkManager in NetworkManager modes, never both in one
  system configuration; iwd owns Wi-Fi in every mode.
- **Mode** — a NixOS specialisation of a machine (gaming, developer,
  kubernetes); the parent configuration is the default boot entry, and
  switching is by reboot only (N3).
- **Ownership registry** — `clanServices.networking.owners`: interfaces,
  namespaces, tables and rules owned by other software (iwd, Tailscale,
  Cilium, VM taps), rendered into IfState ignores and NetworkManager
  unmanaged devices (N6).
- **netif instance** — one site or segment declared with the netif
  service: shared defaults and per-machine, per-link overrides; several
  may coexist on one host.
- **netif** — inventory-owned, multi-instance/multi-link host attachments:
  physical/VLAN/bond/bridge links, addressing, routes, MTU, DNS, firewall
  trust, and endpoint/deploy-target exports, rendered through IfState.
- **Entry tunnel** — the WireGuard link between an entry and a node. It
  carries the cluster's public addresses and nothing else (D275).
- **Tag** — what a machine is on the tailnet (`tag:k3s-…`). The policy
  between machines is written in tags, from each service's exports (D266).
- **node_transport** — the export of a service that owns a link other
  services may use: `ingress` and `monitoring` read it. No service of this
  repo writes it since D300.
- **Mesh group** — the clusters that may form one ClusterMesh. No two
  clusters are linked today (D54, D300).
- **ClusterMesh placement** — which nodes run the clustermesh-apiserver:
  `voters` (default, the servers), `workers` (agents), `all` or `labels`
  (clan-declared labels only; no match is an eval error) (D60).
- **ClusterMesh exposure** — one method (D60, D83): ONE pinned IPv4 VIP
  at host offset `0x79` of the `<instance>-fabric` private pool
  (`lbipam.cilium.io/ips`). The control-plane endpoint is IPv4 only; the
  data plane stays dual-stack. Cert SANs carry the VIP and the DNS name.
  ETP Local and source ranges (D78). `node-port` was removed (D83).
- **Network facts** — the per-node `clan.networkFacts` NixOS interface
  (D57): versioned, JSON-serializable, non-secret, producer-owned
  build-time topology facts populated through `readOnly = true` options by the service
  owning each fact; read by consumer-owned diagram wrappers and
  complementary to exports. The schema is version 1 (the reset of H9).
- **Underlay and ClusterMesh graphs** — two separate graphs: netif
  links and ClusterMesh peering edges (D54).
- **nix-topology wrapper** — a consumer-owned integration that turns
  network facts into diagrams; never a clanServices dependency (D57).
- **Alternative overlays** — official mycelium/yggdrasil/wireguard meshes;
  overlays, never underlays; the standard `peer` export set is the seam.
- **Pool scope** — cluster-wide, declared in `pools` (D8).
- **Delivery** — `shared-bgp`, the only one: every node with a ready
  backend announces. A floating address is moved by `floating-ip`, it is
  not a delivery.
- **Node IPAM** — a Cilium feature that gives a Service its nodes' own
  addresses. Not used: every LoadBalancer address comes from an LB-IPAM
  pool (DP-K21).
- **LB IPAM pool** — CiliumLoadBalancerIPPool serving Cilium-handled
  LoadBalancer classes.
- **Shared BGP VIP** — every healthy eligible node advertises; ETP-Local
  withdraws unhealthy paths; routers ECMP.
- **Floating delivery** — a runtime controller moves one address; without
  it, the documented blackhole window remains.
- **Private pool** — `<cluster>-fabric`, the default shared-bgp pool:
  reached from inside the cluster, not over the tailnet. It holds the
  pinned clustermesh-apiserver internal IPv4 VIP (host offset
  `0x79` — that apiserver VIP ONLY; kube-api mirror Services allocate
  separately and cannot share it, D30) — never a
  member-facing DNS VIP; member DNS is day-2.
- **Private-domain zones** — day-2 member-facing DNS (NOT in the MVP):
  instance, service, and pod zones published by Kubernetes-side automation
  such as external-dns; `cluster.local` never appears on clients.
- **Selective ClusterMesh** — explicit symmetric `mesh.peers`;
  non-transitive. No two clusters are linked today (D300).
- **Airgap-ready** — every artifact pinned and local at boot.
- **VM-proven** — behavior passed fresh, sandboxed, hermetic on the final
  tree.
