# Kube services: the current contract

The contract of `k3s`, `rke2` and their shared library
`lib/kube-cluster/`. Decision ids point to `specs/decisions.md`. History
is git (git commit `07b4427` holds the old files). Status words: `planned`, `built`, `proven`
(`specs/decisions.md` §1).

Code comments cite old `SPEC.md` sections. The map:

| Old SPEC.md | Now |
| --- | --- |
| §6.1 ownership | §1 |
| §6.2 identity, CIDRs, exports | §3, §12 |
| §6.4 Cilium base | §4 |
| §6.5 ClusterMesh | §6 |
| §6.6 HAProxy | §7 |
| §6.7 pools, LB, BGP | §5 |
| §6.8 day-2 proxy | §13 |
| §6.9, §6.10 secrets, rotation, init decider | §8, §9 |
| §6.11 manifests, GitOps | §10 |
| §6.12 assertions and firewall | §11 |
| §6.14 control domain | §14 |
| §6.3, §6.13, §6.15 | `specs/routed-fabric.md` |

## 1. Model and ownership

- Two public clan services: `k3s` and `rke2`. Roles: `server`, `agent`.
- One implementation: `lib/kube-cluster/service.nix` (K13).
  `services/{k3s,rke2}/default.nix` pass a distro record only: unit
  names, supervisor port, add-ons, config keys, how the CA tree is
  seeded. A fix goes in `service.nix` unless it is a distro field.
- `lib/kube-cluster/` is private, not a clan service.
- A cluster always rides a fabric (D76). `network.fabric` is required.
  The services read only the `node_transport` export of that fabric
  (D58). They never branch on the provider's name.
- Cilium is the only CNI and is networking only (D1).
- The services render no FRR text. `routed-fabric` owns FRR (D19).
- IfState owns static host networking (`specs/netif.md`). Cilium owns
  its own links and table.
- One cluster per node (D16). Scope: bootstrap and data plane only
  (D39); day-2 is §13.

## 2. Options

Status: `built`. Source: `lib/kube-cluster/cluster-interface.nix`
(cluster level, on both roles) and `node-interface.nix` (per machine).
Cluster-level options must be equal on every member; drift is an eval
error.

### 2.1 Cluster level

| Option | Default | Meaning |
| --- | --- | --- |
| `domain` | `null` | Domain for names; matches `[a-z0-9]([-a-z0-9.]*[a-z0-9])?` |
| `network.fabric.{service,instance}` | required | The transport instance to ride (D76) |
| `network.podCIDRv4`, `podCIDRv6` | `null` (derived from `cilium.id`) | Set both or neither |
| `network.serviceCIDRv4`, `serviceCIDRv6` | `null` (derived) | Set both or neither |
| `cilium.id` | `null` (hash of the instance name, 1 to 127) | Cilium cluster id, 1 to 255 |
| `cilium.version` | the org-pkgs default (`lib.cilium.default`) | One Cilium release org-pkgs ships (`lib.cilium.versions`). Cluster-wide: it picks the manifest and the airgap images (D80) |
| `cilium.helmValues` | `{}` | Overrides, validated after the merge (§4) |
| `pools.<name>.{blocks,public,delivery,owner,candidates}` | `{}` | LB pools (§5). A Service draws from a pool by the label `clan.lol/pool: <name>` |
| `bgp.enable` | `true` | Render BGP resources |
| `bgp.advertiseClusterIPs` | `false` | Advertise ClusterIPs to `admin` members |
| `bgp.ciliumASN`, `bgp.hostASN` | `null` | Pins. `hostASN` must equal the transport's ASN (D64) |
| `fabric.enable` | `null` | The private fabric pool; `null` follows the transport |
| `fabric.ipv4Block`, `fabric.ipv6Block` | `null` (`172.16.<id>.0/24`, `fd11:<id>::/64`) | Fabric pool blocks (D10) |
| `meshGroup` | `null` (the fabric instance) | ClusterMesh group |
| `mesh.peers` | `null` (full peering) | Selective peers, symmetric |
| `mesh.placement` | `voters` | `voters`, `workers`, `all`, `labels` |
| `mesh.placementLabels` | `{}` | For `labels` |
| `mesh.exposure` | `auto` | `auto`, `internal-load-balancer`, `node-port` |
| `mesh.replicas` | `null` (min of 3 and eligible) | Not on `node-port` |
| `mesh.nodePort` | `32379` | 30000 to 32767 |
| `mesh.maxConnectedClusters` | `255` | `255` or `511`; equal in a group |
| `kubelet.args`, `apiServer.args` | `{}` | Allowlisted distro flags (DP-K12) |
| `bootstrap.apply` | `true` | The bundle oneshot (§10) |
| `outsideIngress.policy` | `true` | Policy `clan-outside-to-pods` (D78) |
| `nodePorts.allowedSources` | `[]` | More sources a Service may name (D78) |
| `nodePorts.admission` | `true` | Policies `clan-service-sources` (D78) |
| `podSecurity.enforce` | `baseline` | `privileged`, `baseline`, `restricted` |
| `audit.enable` | `true` | API audit log |
| `firewall.kubeletFromPods` | `false` | Open 10250 to the pod CIDRs |
| `coredns.rewrites` | `[]` | Extra Corefile rewrite lines |
| `coredns.helmValues` | `{}` | Refused with a message: the HelmChartConfig path is gone |
| `packages.{k3s,rke2}` | `null` (the overlaid package) | Runtime package |
| `packages.images` | `[]` | Airgap image set override |
| `kubelet.args`, `apiServer.args` | `{}` | Distro flags as `flag = "value"`. Only the flags of `lib/kube-cluster/flags.nix`; any other flag is an eval error. There is no free-form distro config (DP-K12) |
| `profile` (rke2 only) | `null` | `"cis"` turns on `cisHardening` (D78) |

### 2.2 Per machine

| Option | Default | Meaning |
| --- | --- | --- |
| `clusterInit` | `false` | Exactly one server sets it |
| `nodeLabels` | `{}` | Extra node labels |
| `region`, `zone` | `null` (the instance name) | Topology labels; never empty |
| `nodeLabels` | `{}` | More node labels |

`controlDomain`, `security.cis` and mirror-Service options do not exist
(§14). There is no `cloudController` option, by decision (contract §6.1).

## 3. Identity and CIDRs

Status: `built` (eval assertions, nix-unit).

- The cluster name is the instance name: at most 32 lower-case letters,
  digits and `-`, starting and ending with a letter or digit.
- `cilium.id` defaults to a stable hash of the instance name, 1 to 127.
  A collision is an eval error. An explicit id above 127 needs explicit
  IPv4 CIDRs.
- One resolved dual-stack CIDR set feeds the distro, Cilium, DNS,
  pools, assertions, exports and facts.
- The pod and Service CIDRs never overlap. The pod CIDRs are at least a
  /24 and a /64.
- Pod CIDRs lie inside the native-routing CIDRs `10.0.0.0/8` and
  `fd10::/16`.
- Node addresses come from `node_transport` and are unique.
- `region` and `zone` default to the instance name. The cluster domain
  is `cluster.local` (D21).

## 4. Cilium profile

Status: `proven` by `<distro>-data-plane` and `<distro>-single`, unless
a line says otherwise.

- One upstream Cilium 1.20 profile on both distros. RKE2's bundled
  Cilium is off.
- Always: kube-proxy replacement, multi-pool pod IPAM, BPF masquerade
  and tproxy, Maglev, path-MTU, kube-proxy off. No Node IPAM (DP-K21). The BPF ip-masq-agent: a pod keeps its address toward the native ranges and the fabric's ranges (DP-K25).
- Routing is native (D72): `routing-mode: native`,
  `auto-direct-node-routes: false`. Tunnel mode is an eval error.
  `gatewayAPI` and `ingressController` are off (D1).
- `install-iptables-rules = true` through iptables-nft (D55). No legacy
  iptables rules and no kube-proxy rules.
- `devices`, `directRoutingDevice` and MTU come from `node_transport`
  and netif facts (D58, D71). The direct routing device is the fabric
  loopback, equal on every node. Cilium MTU is the smallest interface MTU.
- `devices` per node: the fabric links, the CLAT link where one runs,
  IPv6-only underlay links, a gateway's uplink links, a router's WAN
  link, the link of the default route. A VPN link is an eval error.
- `nodePort.addresses` is every member's node addresses as host
  prefixes (D69). `cilium.helmValues` cannot change it (D78).
- `bpf-lb-source-range-all-types = true`. `cilium.helmValues` cannot
  turn it off (D78).
- Cilium talks BGP to node-local FRR only: one session to `::1` for
  both families, hold 9 s, keepalive 3 s, connect-retry 5 s, graceful
  restart 300 s on both sides (D80,
  `lib/kube-cluster/graceful-restart.nix`). FRR installs remote routes.
- The agent (9962), the operator (9963) and Envoy (9964) serve
  Prometheus metrics on host ports. The firewall matrix keeps them
  closed until a row names the scraper (D81). `built`.
- The release is `cilium.version` (D80). `proven` by
  `<distro>-cilium-upgrade`: from the release just below the default to
  the default, 0 failed requests.
- `cilium.helmValues` is limited to keys the profile can express and is
  validated after the merge. An override cannot contradict routing mode,
  devices, MTU, IPAM, dual-stack or exposure. `ipam.mode: kubernetes`
  is an allowed override (`built`, no suite).
- IPv6-only underlay: proven by `<distro>-v6only` and `<distro>-clat`
  (D67).

## 5. Pools, LoadBalancers, BGP

Status: `proven` by `<distro>-data-plane` and `<distro>-hostile` (DP-K21).

- Every LoadBalancer address comes from an LB-IPAM pool. There is no
  Node IPAM: a Service that names no pool gets no address (it still has
  a NodePort for its source ranges).
- A Service draws from a pool by the label `clan.lol/pool: <pool name>`
  and the class `io.cilium/bgp-control-plane`. The class asks LB IPAM
  for an address; it does not announce.
- A requested address (`lbipam.cilium.io/ips`, `spec.loadBalancerIP`)
  must lie in the pool the Service names (admission).
- No pool holds a node's own address: a member's node address or a
  static address of its netif links (eval). A Service there would take
  SSH, the kubelet and the API past the node firewall.
- `public = true`: the pool's addresses are reached from outside the
  fabric. A Service in a public pool may take any source range.
- BGP advertisements select `node-bgp` and `shared-bgp` pools only.
- `bgp.enable` is true exactly when such a pool exists (eval).

| Delivery | Who delivers |
| --- | --- |
| `node-bgp` | Only the owner advertises the exact VIPs. No ECMP across nodes |
| `shared-bgp` | Every healthy eligible node advertises. ECMP |
| `floating` | A runtime controller moves one address. A blackhole window without it |

- `node-bgp` needs exactly one owner that is a member.
- `floating` needs candidates that are members.
- Pool blocks never overlap each other or the pod and Service CIDRs.
- The fabric pool `<instance>-fabric` is the default `shared-bgp` pool
  (D10). Its IPv4 block holds at least 128 addresses (offset 79 exists).
- `externalTrafficPolicy` is `Local` on every LoadBalancer (admission
  sets it): a VIP is withdrawn from a node with no local backend, and a
  front never hides the sender. One VIP is never advertised by two
  clusters.
- The floating-address mover is its own service
  (`specs/floating-ip.md`). There is no cloud controller (contract §6.1).
- Removed in part 2: Node IPAM, the per-machine pools of node addresses,
  `poolBlocks`, the deliveries `node-fate-bound` and `external-class`,
  the pool option `serviceSelector`.

## 6. ClusterMesh

Status: `proven` by `<distro>-clustermesh`, `-clustermesh-nodeport`,
`-clustermesh-selective`.

- The clusters on one fabric instance form one mesh group (D54).
  Different fabric instances never mesh.
- Peering is full by default. `mesh.peers` makes it selective:
  explicit, symmetric, not transitive. Peering also bounds the
  cross-cluster route policy in the fabric filters.
- Known limit: a spine carries the union its leaves consume. Route
  isolation between non-peered clusters holds on leaves only.
- Group members share `maxConnectedClusters`.
- Peers are rendered from exports. No CLI step.
- Placement: `voters` (servers, default), `workers`, `all`, `labels`.
  A selector that matches no node is an eval error.

| Exposure | Rule |
| --- | --- |
| `auto` | `internal-load-balancer` when the transport can, else `node-port` |
| `internal-load-balancer` | One IPv4 VIP at offset 79 of the fabric pool (`172.16.<id>.79`), pinned with `lbipam.cilium.io/ips` |
| `node-port` | One pod per selected node. Port 32379 by default. Publishes the nodes' IPv4 addresses. No replica option |

- `external-load-balancer` (a cloud's load balancer) was removed by the
  owner, 2026-11-30, and the code and `<distro>-clustermesh-external` with it in part 2.
- The control-plane endpoint is IPv4 only (Cilium 1.20.3 etcd listens
  on IPv4). The mesh data plane is dual-stack. Certificate SANs carry
  published IPv4 and DNS endpoints only.
- The API Service is type LoadBalancer on every method, ETP Local, with
  `loadBalancerSourceRanges` (D78, H22): this cluster's members, the
  members of every cluster in the group, and their IPv4 pod CIDRs.
- On `node-port` the class is `clan.lol/node-port`, which no controller
  serves. Use `cilium-dbg status` on the agents, not
  `cilium clustermesh status`.
- Under rke2 `profile = "cis"` the bundle adds the policy
  `clan-clustermesh-apiserver` (D79). `built`; never booted between two
  rke2 clusters.
- The mesh CA is a shared vars generator; mesh material is on the
  `clusterInit` server only. Global Services are opt-in per Service.

## 7. HAProxy and the kube API

Status: `proven` by `<distro>-join`, `<distro>-ha`, `<distro>-hostile`.

- Every node runs a clan-rendered HAProxy in front of the cluster's
  servers.
- Fronts bind `127.0.0.1` and `::1` only (D76). The kubeapi name
  resolves there through `/etc/hosts`. No other host and no pod reaches
  a front.
- Backends are every server's node address, with `source` set to this
  node's fabric address, health-checked with a per-node client
  certificate and `verifyhost`.
- Ports: `7442 + cilium.id` for the API; `+1000` for the rke2
  supervisor front on a server; 9345 for the supervisor front on an
  rke2 agent.
- The join URL and agent kubeconfigs point at the local front.
- haproxy starts after `ifstate.service`. A backend is down until the
  fabric carries the node's address. Stats: read-only, loopback, 8404.

## 8. Secrets and PKI

Status: `built`; token and placement rules `proven` by `<distro>-join`
and `<distro>-hostile`.

- Clan vars hold the bootstrap plane only (D35): cluster CAs, tokens,
  the admin kubeconfig, ClusterMesh material, HAProxy check material.
- Nothing secret is in the Nix store or an export. A machine holds
  only what its role reads (K1):

| Material | On |
| --- | --- |
| Agent token, HAProxy check certificate | every node |
| Server token, admin kubeconfig | servers |
| PKI (rke2) | every server |
| PKI seed (k3s) | the `clusterInit` server |
| ClusterMesh CA and leaves | the `clusterInit` server |

- Both join tokens carry the CA pin: `K10<pin>::server:<secret>` and
  `K10<pin>::node:<secret>` (D78). The pin is the hash of the root
  certificate.
- Secrets are encrypted at rest in etcd on both distros.
- Certificate lives: admin kubeconfig 365 days; HAProxy check
  certificate and ClusterMesh leaves 3650 days; CAs 3700 and 7300 days.
  Every serial is random.
- rke2 installs the vars CAs before a server's first start only. A
  later, different set is staged in `<tls>-staged`, never copied into
  the live directory (K10).
- The airgap image set is the default. `packages.images` replaces it.
- Read-only kubeconfig and `gitops-hub` identities: `planned` (§14).

## 9. Lifecycle

### 9.1 The init decider

Status: `proven` by `<distro>-decider` and `<distro>-hostile` (K28).

- A `clusterInit` server without etcd data founds a cluster only when
  every other member says it remembers none (D78).
- Every member runs a state beacon, `<distro>-<instance>-state.socket`,
  on its node addresses, port `9442 + cilium.id`. It answers one word:
  `data`, `joined` or `empty`. Firewall row `state-beacon`: from the
  servers.
- Unit `<distro>-<instance>-init-guard` runs before the server:

| It finds | It does |
| --- | --- |
| Rejoin marker `<dataDir>/server/rejoin-<instance>` | Writes the drop-in `90-rejoin-<instance>.yaml` and joins |
| A drop-in or etcd data | Starts |
| Found marker `<dataDir>/server/allow-new-cluster-<instance>` | Starts once |
| Any member `data` or `joined` | Refuses and names the members |
| Every member `empty` | Founds |
| A silent member after 300 s | Refuses |

- A closed port proves nothing; only a member's own `empty` counts.
  Rejoin a wiped server: `kubectl delete node`, the marker, restart.

### 9.2 Tokens

- Unit `<distro>-<instance>-token-stamp` refuses a server start when
  the server token var changed under existing data (D78).
- Rotate: `<distro> token rotate --new-token=<new>` on a live server,
  remove the stamp, restart.

### 9.3 Rotation

Status: `built`; no suite runs a rotation.

- Leaf certificates: upstream 365 days, renewed at start;
  `<distro> certificate rotate`.
- CA: a staged directory and `rotate-ca`.
- Admin kubeconfig: `clan vars generate --regenerate --generator
  rancher-admin-kubeconfig-<instance>`, then deploy the servers.
- Removing a machine from the inventory drains nothing: a runbook.

### 9.4 Pod Security and audit

Status: `proven` by `<distro>-hostile` (K50 to K53).

- Every server gets a Pod Security admission file: enforce
  `podSecurity.enforce`, warn and audit `restricted`, `kube-system`
  exempt. A namespace label opts out.
- With `audit.enable` every server gets an audit policy: metadata for
  all requests but the health paths.
- No option sets these keys: there is no free-form distro config
  (DP-K12).

## 10. The bootstrap bundle

Status: `proven` by `<distro>-single`, `<distro>-ha`.

- One kubenix-rendered manifest set per cluster (D26, D40): Cilium, the
  clan CoreDNS, pools, BGP resources, ClusterMesh configuration, the
  guard policies, the admission policies, the ip-masq-agent ConfigMap.
- A oneshot on EVERY server applies the bundle of its own generation
  with `kubectl apply --server-side --force-conflicts
  --field-manager=clan-bootstrap` (DP-K10). It runs at every server
  start and on every deploy that changes the bundle, after the node's
  images are imported and tagged.
- Order: non-CR documents, wait for the CRDs, then the CRs.
- It prunes an object only when it carries `clan.lol/cluster=<instance>`,
  has a `clan-bootstrap` field manager entry, and left the bundle.
- Retries are bounded (10 s to 2 min, at most 12 starts an hour), then
  the unit is `failed`. Nothing goes to the distro's manifests directory.
- **The guards unit** (`<distro>-<instance>-guards`, a timer on every
  server, every 5 minutes):
  - restore: every bundle object that is absent is created again. Never
    an update: a server on an older generation must not put an old
    object back over a new one;
  - verify (DP-K11): a dry-run create of a NodePort Service must be
    refused by the admission policy, and the node's policy files must be
    there. Otherwise the unit fails ("GUARD DOES NOT HOLD"). It tries
    for 20 s: a policy that was just put back needs a few seconds;
  - re-judge (DP-K13): every existing Service is offered to admission
    again (a dry-run update). One that today's rules refuse is written
    to `/run/clan-kube/<instance>/services-refused` and logged, never
    changed.
- `bootstrap.apply = false` removes both units: the GitOps off-ramp. The
  handoff no-op is `built`, not proven.
- CoreDNS (D46): one clan-rendered CoreDNS for `cluster.local`, pinned
  to the derived cluster DNS address. It imports the optional
  `coredns-custom` ConfigMap, which clan never renders. In a cluster of
  two or more members the replicas never share a node (D70, `<distro>-ha`).
- Every packaged add-on of the distro is off, with no option to turn
  one back on (DP-K15): the distro's CoreDNS, ingress, storage, metrics,
  snapshots, the Gateway API CRDs and the RuntimeClasses. k3s also runs
  without its helm controller and its cloud controller. rke2 cannot
  switch its helm controller off: all twelve charts are disabled and
  admission refuses every `helm.cattle.io` object.
- The node is named like the machine (`node-name`, DP-K18). No kubelet
  cloud flag exists (DP-K16).
- **Drain** (probe Z): every node carries the kubelet's graceful node
  shutdown (60 s; a drop-in of `agent/etc/kubelet.conf.d`). A server
  also holds a delay inhibitor: on logind's `PrepareForShutdown` it
  cordons and drains itself (60 s at most), and the next boot uncordons
  when its own marker is there. A restart of FRR alone is
  `fabric-drain`'s and touches none of this.

## 11. Firewall, guards and assertions

### 11.1 The firewall matrix

Status: `proven` by `<distro>-hostile`. Source:
`lib/kube-cluster/firewall.nix` (D76).

| Row | Ports | On | From |
| --- | --- | --- | --- |
| `api` | 6443 | servers | members, pod CIDRs |
| `supervisor` (rke2) | 9345 | servers | members |
| `kubelet` | 10250 | every node | servers (pod CIDRs only with `firewall.kubeletFromPods`) |
| `cilium-health` | 4240 | every node | members |
| `etcd` | 2379, 2380 | servers | servers |
| `state-beacon` | `9442 + id` | every node | servers |

- Every rule also needs a fabric link or a local pod link (`lxc*`,
  `cilium*`).
- No link is trusted. A pod is a source like any other. The NixOS
  firewall stays on.
- The HAProxy fronts and etcd metrics (2381) are on loopback: no row.

### 11.2 The kube guard table

Status: `proven` by `<distro>-hostile` (D74).

- Table `inet kube-<instance>` on every member.
- A packet to the pod or Service CIDRs is accepted from the fabric
  links, `lo`, `cilium*`, `lxc*` and `clan.networkFacts.fabricInside`.
  From any other link it is dropped and counted (comment "outside to
  the cluster's pods and Services").
- Limit: a packet that a Cilium device hands to a local pod never
  enters netfilter. §11.3 guards that path.

### 11.3 The exposure guards (Cilium and admission)

Status: `proven` by `<distro>-hostile` and `router-kube` (D78, D79;
DP-K1 to K4, K7, K10, K11, K13, K17, K21, DP-S4).

- **Guard policies**, each a file on every node (`/var/lib/clan-cnp`,
  Cilium's static policy directory, written before the distro unit
  starts) AND an API object. A deleted object changes nothing: the file
  holds. The agent does not start on a node without the directory.
  - `clan-outside-to-pods`: a pod refuses `world` unless it, or its
    namespace, is labelled `clan.lol/outside=allow`. `world` is every
    address that is no member, no pod of this cluster and no mesh peer.
  - `clan-pods-off-limits`: no pod sends to a cloud's metadata address
    (`169.254.169.254`, `fd00:ec2::254`) or to a range another service
    exports as `offLimits` (a NAT64 translator's /96, a router's zones
    that are no part of the fabric). A pod with the host's network is
    the host and is not selected.
- **Admission policies** (CEL in the API server), bound in every
  namespace, `kube-system` included, no exemption:
  - `clan-service-sources` (mutating): a LoadBalancer without ranges
    gets the defaults: the pod CIDRs. No member, no fabric range: a join
    changes nothing, and no fabric member outside the cluster is inside;
  - `clan-service-local` (mutating): `externalTrafficPolicy: Local` on
    every LoadBalancer, also over an explicit `Cluster`;
  - `clan-service-sources` (validating): type NodePort and
    `externalIPs` are refused; a LoadBalancer has ranges, all inside the
    allowed set, unless it names a public pool; it is `Local`; a
    requested address lies in the pool it names; a Cilium annotation is
    on the allowlist (`lbipam.cilium.io/ips`, `sharing-key`,
    `service.cilium.io/global`, `shared`, `affinity`,
    `global-sync-endpoint-slices`);
  - allowed set: the defaults, the members' node addresses, the
    `client` and `admin` leaves of the cluster's fabric (DP-F21; a
    `member` leaf never), the `fabric_origin` prefixes, the mesh peers'
    ranges, `nodePorts.allowedSources`;
  - `clan-cilium-annotations` (validating, pods and namespaces): no
    Cilium annotation but the pod pool choice (`ipam.cilium.io/*-pool`).
    Two of them switch source verification off (DP-S4);
  - rke2: `clan-no-helm-charts` refuses every `helm.cattle.io` object.
- To expose a workload to an outside source you need both: the source
  in the Service's ranges, and the backends labelled.
- Limit: by-source rules hold against leaves and outsiders. A spine
  can forge a member source; against a spine, TLS, tokens and mTLS hold.
- Limit: labels on a Service (`service.cilium.io/node`) are not judged.

### 11.4 Eval assertions

Status: `built` (nix-unit). Eval refuses:

- no `clusterInit` server, or more than one; exactly two servers (an
  even count above two warns);
- an instance name that is no Cilium cluster name;
- half-set CIDR pairs, overlapping CIDRs, pod CIDRs smaller than /24
  and /64, pod CIDRs outside the native-routing CIDRs;
- a member without a `node_transport` export; duplicate node addresses;
  differing transport profiles in one cluster;
- cluster-level settings that differ between members;
- `kubelet.args` and `apiServer.args` take allowlisted flags only
  (`lib/kube-cluster/flags.nix`); a flag outside the list fails the
  evaluation with the list of allowed flags;
- pool overlap, scope and mode violations, `floating` without
  candidates, `node-bgp` without one member owner, BGP pools without
  `bgp.enable`, a fabric block without offset 79;
- a `bgp.hostASN` that differs from the transport's ASN; a Cilium ASN
  equal to a host ASN;
- tunnel mode, `auto-direct-node-routes`, kube-proxy, a VPN link in
  `devices`, an override of `nodePort.addresses` or the source-range key;
- empty topology labels; a placement selector that matches no node;
  mixed `maxConnectedClusters` in a group; external exposure without a
  class and a DNS name.

Fleet checks (`lib/kube-cluster/fleet-checks.nix`, read from exports):
duplicate names, ids and CIDRs, a node in two clusters (D16), duplicate
mesh NodePorts per machine, mesh-group consistency.

## 12. Exports and facts

Status: `built`. Every schema is version 1 (H9).

- `kube_cluster` (`lib/kube-cluster/kube-cluster-interface.nix`):
  name, `ciliumId`, the fabric source, pod and Service CIDRs,
  `podMaskSizeV4/V6`, cluster DNS, mesh group, mesh settings and the
  published exposure, datapath facts, members (role, addresses,
  topology), pools, BGP facts, the fabric pool.
- `kube_cluster.controlDomain.role` is always `standalone` (a
  placeholder, §14).
- No secret is in an export. Every leaf has a default.
- Facts: the services set `clan.networkFacts` cluster facts,
  `forwarding`, and `forwardLinks = ["cilium*" "lxc*"]`.

## 13. Out of the contract (day-2)

Never clan-rendered: Gateway API, Ingress, any proxy, cert-manager, a
GitOps controller, external-dns, Sealed Secrets, storage, KubeVirt,
Multus, provider CCMs, a floating-address controller, member-facing DNS
(D22). The contract gives the substrate: pools, BGP, firewall, guards.

## 14. Planned, not built

| Item | Decision | What exists today |
| --- | --- | --- |
| Control domain (`standalone`, `hub`, `spoke`) | D43 | The export field, always `standalone` |
| API mirror Services | D30 | A fact field only |
| Read-only credential | D38 | Nothing |
| `gitops-hub` identities, hub secret sync | D43 | Nothing |
| No cloud controller: assertions and the metadata-reach proof | contract §6.1 (DP-K16 to DP-K19) | The behaviour, unasserted. In part 2 |
| RKE2 CIS by default | D25 | `profile = "cis"` opt-in, `rke2-cis` |
| Upstream `kubernetes` distro | D23 | Nothing |
| GitOps handoff proof | D40 | No suite |
| PKI rotation proof | none | No suite |
| ClusterMesh between rke2 clusters under CIS | D79 | Rendered, never booted |

## 15. Invariants (status in brackets)

1. Dual-stack inside, always: nodes, pods, Services. [proven: every boot suite]
2. Cilium is the only CNI: one profile, native routing, multi-pool, networking only. [proven: `<distro>-data-plane`]
3. Every LoadBalancer address comes from an LB-IPAM pool; a Service that names no pool gets none; only `node-bgp` and `shared-bgp` pools are announced. [proven: `<distro>-data-plane`]
4. ETP Local on every clan-rendered external-facing Service. [proven: `<distro>-clustermesh`]
5. Topology labels are never empty. [built]
6. One cluster per node; no Node IPAM; servicelb never. [built]
7. `cluster.local` is never served to clients. [built]
8. Kubenix renders every clan manifest; no IFD; one bundle, server-side apply. [proven: `<distro>-single`]
9. Clan vars hold the bootstrap plane only. [built]
10. The host firewall is nftables only; no kube-proxy rules. [proven: `<distro>-data-plane`]
11. The services read only `node_transport`; an override cannot contradict it. [built]
12. A packet for the pod or Service CIDRs from a link that is not a fabric link, a pod link, loopback or a declared inside link is dropped and counted. [proven: `<distro>-hostile`]
13. A pod refuses the outside unless labelled; a Service front answers its source ranges only. [proven: `<distro>-hostile`]
14. The rke2 supervisor and every HAProxy front answer members or loopback only. [proven: `<distro>-hostile`]
15. A `clusterInit` server never founds a second cluster beside a live one. [proven: `<distro>-decider`]

## 16. Suites

The 25 kube suites and the kube suites of the gateway area are listed,
with what each proves, in `specs/testing.md` §4.1 and §4.4.
