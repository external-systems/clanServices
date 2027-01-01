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
- A cluster's nodes ride one transport: a fabric (D76) or a site
  (D162, D176). Exactly one of `network.fabric` (the routed-fabric
  instance, D84) and `network.site` (the `site` instance) is set; an
  evaluation error otherwise. The services read only that instance's
  `node_transport` export (D58).
- This file describes a cluster on a fabric. What differs on a site
  (the `native` Cilium profile, Kubernetes IPAM, no BGP object, no
  FRR; on an `hcloud` site no allocator: every node writes its own
  pod blocks) is `specs/site.md` §4.2, and the gates of a node of a
  site (the matrix per link and family, the source filter on the
  site's links, Cilium's host policy) are its §6; the kinds `lan` and
  `hcloud` are built.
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
| `network.fabric` | `null` | The routed-fabric instance the nodes are members of (D76, D84). It is also the mesh group (D54). Exactly one of this and `network.site` |
| `network.site` | `null` | The `site` instance the nodes hold the role `node` of (`specs/site.md`, D162). For Cilium ClusterMesh the cluster is then a mesh group of its own (D176); which sites it is linked to is `mesh.group` |
| `network.podCIDRv4`, `podCIDRv6` | `null` (derived from `cilium.id`) | Set both or neither |
| `network.serviceCIDRv4`, `serviceCIDRv6` | `null` (derived) | Set both or neither |
| `network.nativeRoutingCIDRv4`, `nativeRoutingCIDRv6` | `10.0.0.0/8`, `fd10::/16` | Cilium's native-routing CIDRs (D49). The pod and Service CIDRs lie inside them (eval error otherwise); equal on one fabric (fleet check). Change them when an underlay uses 10/8, and set the CIDRs inside |
| `cilium.id` | `null` (hash of the instance name, 1 to 127) | Cilium cluster id, 1 to 255 |
| `cilium.version` | the org-pkgs default (`lib.cilium.default`) | One Cilium release org-pkgs ships (`lib.cilium.versions`). Cluster-wide: it picks the manifest and the airgap images (D80) |
| `cilium.helmValues` | `{}` | Overrides, validated after the merge (§4) |
| `pools.<name>.{blocks,public,delivery,owner}` | `{}` | LB pools (§5). A Service draws from a pool by the label `clan.lol/pool: <name>` |
| `bgp.ciliumASN` | `null` (hashed from the instance name) | Pin to escape a fleet ASN collision. The node side is always the fabric's node ASN (D64, D84) |
| `fabric.ipv4Block`, `fabric.ipv6Block` | `null` (`172.16.<id>.0/24`, `fd11:<id>::/120`) | Fabric pool blocks (D10). The pool is always rendered (D83) |
| `mesh.group` | `null` | A cluster on a site names its mesh group (D166): the sites whose clusters name the same group are linked by their gateways, IPv4 only (`specs/site.md` §5). The cluster then never masquerades toward the other sites' machines and pod ranges, admits their pod ranges at the pod guard as its own, and drops a sender that claims one of them where the gateway does not hand it on. Null: linked to nobody. On a fabric it is an evaluation error: the group is the fabric (D54). ClusterMesh between such clusters is not built |
| `mesh.peers` | `null` (full peering) | Selective peers, symmetric |
| `mesh.placement` | `voters` | `voters`, `workers`, `all`, `labels` |
| `mesh.placementLabels` | `{}` | For `labels` |
| `mesh.replicas` | `null` (min of 3 and eligible) | Replicas behind the internal VIP |
| `mesh.maxConnectedClusters` | `255` | `255` or `511`; equal on one fabric |
| `kubelet.args`, `apiServer.args` | `{}` | Allowlisted distro flags (DP-K12) |
| `serviceSources.allowed` | `[]` | More sources a Service may name (D78) |
| `podSecurity.enforce` | `baseline` | `privileged`, `baseline`, `restricted` |
| `network.people` | `[]` | On a tailnet: groups of people whose devices reach the API port (§11.1, D301) |
| `developers` | `[]` | People who change apps, not the cluster: a certificate each (§9.5, D301) |
| `audit.enable` | `true` | API audit log |
| `firewall.kubeletFromPods` | `false` | Open 10250 to the pod CIDRs |
| `firewall.hostPolicy` | `audit` | On a site only: Cilium's host policy from the firewall matrix, `off`, `audit` or `enforce` (`specs/site.md` §6.2, D151, D178). Nothing on a fabric |
| `coredns.rewrites` | `[]` | Extra Corefile rewrite lines |
| `packages.k3s` (k3s), `packages.rke2` (rke2) | `null` (nixpkgs' package) | The distro package, type package; each distro has only its own |
| `registries.mirrors.<host>.{endpoints,rewrite}` | `{}` | The distro's `registries.yaml` mirrors |
| `registries.configs.<host>.{auth,tls}` | `{}` | Per-host auth and TLS. A password comes from a clan vars prompt (`auth.passwordPrompt`) or a file on the machine (`auth.passwordFile`), never the store; the file is written before the distro starts |
| `packages.images` | `[]` | Airgap image set override |
| `kubelet.args`, `apiServer.args` | `{}` | Distro flags as `flag = "value"`. Only the flags of `lib/kube-cluster/flags.nix`; any other flag is an eval error. There is no free-form distro config (DP-K12) |
| `profile` (rke2 only) | `null` | `"cis"` turns on `cisHardening` (D78) |

### 2.2 Per machine

| Option | Default | Meaning |
| --- | --- | --- |
| `clusterInit` | `false` | Exactly one server sets it |
| `nodeLabels` | `{}` | Extra node labels |
| `nodeTaints` | `[]` | Typed taints `{ key; value; effect; }`, rendered as `node-taint`; set when the node registers. Keys under `node.kubernetes.io/`, `node.cloudprovider.kubernetes.io/`, `node.cilium.io/`, `node-role.kubernetes.io/` are refused |
| `region`, `zone` | `null` (the instance name) | Topology labels; never empty |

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
- Pod and Service CIDRs lie inside the native-routing CIDRs
  (`network.nativeRoutingCIDRv4/v6`, default `10.0.0.0/8` and
  `fd10::/16`), explicit or derived. Every cluster of one fabric uses
  the same native-routing CIDRs (fleet check).
- Node addresses come from `node_transport` and are unique.
- `region` and `zone` default to the instance name. The cluster domain
  is `cluster.local` (D21).

## 4. Cilium profile

Status: `proven` by `<distro>-data-plane` and `<distro>-single`, unless
a line says otherwise.

- One upstream Cilium 1.20 profile on both distros. RKE2's bundled
  Cilium is off.
- Always: kube-proxy replacement, multi-pool pod IPAM, BPF masquerade,
  Maglev, path-MTU, kube-proxy off. No Node IPAM (DP-K21). The BPF ip-masq-agent: a pod keeps its address toward the native ranges and the fabric's ranges (DP-K25).
- The fast path, explicit (DP-F19, decision 9 of 2026-12-05):
  `enable-host-legacy-routing: false` (BPF host routing) and
  `bpf-lb-sock: true` (socket LB; kube-proxy replacement turns it on
  anyway). `cilium.helmValues` cannot turn either off. Every node runs
  `<distro>-<instance>-datapath-check` (a timer: a minute after boot,
  then every five minutes): it reads the agent's status from its API
  socket and fails with `DATAPATH CHECK FAILED` when host routing is not
  BPF, socket LB is off, or the datapath mode, bandwidth manager or CT clock
  differ from the profile. It waits for the agent at most 20 minutes
  after boot, then 2 minutes a round. `built`.
- The CT clock is jiffies (`enable-bpf-clock-probe`) and the CT and NAT
  maps have per-CPU pools (`bpf-distributed-lru`) sized from 1 % of the
  node's memory (D100). The datapath check compares the clock source.
  Chosen at cluster creation only. `proven` by `<distro>-single` K94c,
  K94d.
- No XDP acceleration (`bpf-lb-acceleration: disabled`, D99): WireGuard
  links are always in `devices` and take no driver XDP (`native` makes
  every agent fatal), and XDP would translate a ClusterIP ahead of the
  destination guard (DP-F21). Checked on the rendered ConfigMap at eval.
  `built`.
- Pod devices are netkit (`datapath-mode: netkit`, Linux 6.7 or newer,
  eval-asserted). BPF TPROXY is off (Cilium: incompatible with netkit);
  the L7 proxy uses iptables TPROXY rules on the nft backend (D55). The
  host side keeps the `lxc` names. `built`.
- The bandwidth manager with BBR for pods (Linux 5.18 or newer): fq
  qdiscs on Cilium's devices. A bandwidth limit does not apply to a pod
  that an egress L7 policy selects. `built`.
- The BGP and LB-IPAM resources are `cilium.io/v2`;
  `CiliumPodIPPool` stays `v2alpha1` (no v2 in 1.20).
- Routing is native (D72): `routing-mode: native`,
  `auto-direct-node-routes: false`. Tunnel mode is an eval error.
  `gatewayAPI` and `ingressController` are off (D1).
- `install-iptables-rules = true` through iptables-nft (D55): native
  nftables tables in the kernel, no legacy x_tables, no kube-proxy
  rules. KPR, BPF masquerade and the L7 proxy's TPROXY rules need it.
- The L7 proxy is on (D1): HTTP and DNS policy rules, through Envoy as
  its own DaemonSet (`external-envoy-proxy`). Envoy rolls one node at a
  time with a 15 s drain; the DNS proxy listens on 10094. The node
  firewall lets the redirected connection through (DP-K27, §11.1).
  North-south L7 is never Cilium's: Gateway API, the ingress controller,
  CiliumEnvoyConfig and L7 Service load balancing are off. `built`.
- An ingress L7 rule removes a pod's egress bandwidth limit for the
  traffic Envoy answers (probe 1206 P8). Bandwidth limits are day-2
  pod annotations.
- Hubble, Relay and UI are always on (D96). TLS from clan vars: one
  Hubble CA per mesh group, the agents' server certificate
  (`*.<cluster>.hubble-grpc.cilium.io`) and Relay's client certificate,
  applied as Secrets before the bundle. Every Relay of the group reads
  every node of the group (4244, §11.1). Flows redact URL queries, user
  info, `Authorization` and `Cookie`; metrics (9965) carry workload
  labels, no address. The UI has no auth and stays a ClusterIP
  Service: exposing it is day 2, through Envoy Gateway with auth.
  `built`: `<distro>-single` K37, `<distro>-clustermesh-selective`.
- `devices`, `directRoutingDevice` and MTU come from `node_transport`
  and netif facts (D58, D71). The direct routing device is the fabric
  loopback, equal on every node. Cilium MTU is the smallest interface MTU.
- `devices` per node: the fabric links, a router's WAN link, the link
  of the default route. A VPN link is an eval error.
- `nodePort.addresses` is every member's node addresses as host
  prefixes (D69). `cilium.helmValues` cannot change it (D78).
- `bpf-lb-source-range-all-types = true`. `cilium.helmValues` cannot
  turn it off (D78).
- Cilium talks BGP to node-local FRR only: one session to `::1` for
  both families, hold 9 s, keepalive 3 s, connect-retry 5 s, graceful
  restart 300 s on both sides (D80,
  `lib/kube-cluster/graceful-restart.nix`). FRR installs remote routes.
- The agent (9962), the operator (9963), Envoy (9964) and Hubble
  (9965) serve Prometheus metrics on host ports. The firewall matrix
  keeps them closed until a row names the scraper (D81). `built`.
- The release is `cilium.version` (D80). `proven` by
  `<distro>-cilium-upgrade`: from the release just below the default to
  the default, 0 failed requests.
- Every static value is the pkgs profile's (`pkgs/cilium/values.nix`,
  D95). clanServices sets the per-cluster facts only: cluster name and
  id, the API endpoint, `devices`, the direct routing device, NodePort
  addresses, MTU, the native-routing CIDRs, operator replicas and
  `clustermesh.maxConnectedClusters`. `cilium.helmValues` may name
  those keys only (any other is an eval error) and cannot contradict a
  derived one. Every promise of this section is checked on the rendered
  ConfigMap at eval (`validateBundle`), so a pkgs change that breaks one
  fails the build.
- The underlay is dual-stack (D149): proven by `<distro>-join`.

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
- The BGP resources are always rendered: the fabric pool is a
  `shared-bgp` pool (D83).

| Delivery | Who delivers |
| --- | --- |
| `node-bgp` | Only the owner advertises the exact VIPs. No ECMP across nodes |
| `shared-bgp` | Every healthy eligible node advertises. ECMP |
| `floating` | A runtime controller moves one address. A blackhole window without it |

- `node-bgp` needs exactly one owner that is a member.
- `floating` needs candidates that are members.
- Pool blocks never overlap each other or the pod and Service CIDRs.
- The fabric pool `<instance>-fabric` is always rendered, a
  `shared-bgp` pool (D10, D83). Its IPv4 block holds at least 128 addresses (offset 79 exists).
- `externalTrafficPolicy` is `Local` on every LoadBalancer (admission
  sets it): a VIP is withdrawn from a node with no local backend, and a
  front never hides the sender. One VIP is never advertised by two
  clusters.
- The floating-address mover is its own service
  (`specs/floating-ip.md`). There is no cloud controller (contract §6.1;
  planned, D115: a provider's one may run with only its node lifecycle
  controller, which touches no address, route or Service).
- Removed in part 2: Node IPAM, the per-machine pools of node addresses,
  `poolBlocks`, the deliveries `node-fate-bound` and `external-class`,
  the pool option `serviceSelector`.

## 6. ClusterMesh

Status: `proven` by `<distro>-clustermesh-selective` and
`-clustermesh-selective`.

- The clusters on one fabric instance form one mesh group (D54, D84).
  There is no separate group option, so full peering and the fabric's
  route bounds always agree. Different fabric instances never mesh.
- Peering is full by default. `mesh.peers` makes it selective:
  explicit, symmetric, not transitive. Peering also bounds the
  cross-cluster route policy in the fabric filters.
- Known limit: a spine carries the union its leaves consume. Route
  isolation between non-peered clusters holds on leaves only.
- The clusters of one fabric share `maxConnectedClusters`.
- The mesh runs on fabric IPv4 (D98).
  clustermesh-apiserver's etcd listens on IPv4 only upstream, and
  inside the fabric every member is dual-stack.
- Peers are rendered from exports. No CLI step.
- Placement: `voters` (servers, default), `workers`, `all`, `labels`.
  A selector that matches no node is an eval error.

- Exposure: one IPv4 VIP at offset 79 of the fabric pool
  (`172.16.<id>.79`), pinned with `lbipam.cilium.io/ips` (D83). There is
  no other method: `node-port` and the `mesh.exposure` option were
  removed (D83), with `<distro>-clustermesh-nodeport`.

- `external-load-balancer` (a cloud's load balancer) was removed by the
  owner, 2026-11-30, and the code and `<distro>-clustermesh-external` with it in part 2.
- The control-plane endpoint is IPv4 only (Cilium 1.20.3 etcd listens
  on IPv4). The mesh data plane is dual-stack. Certificate SANs carry
  published IPv4 and DNS endpoints only.
- The API Service is type LoadBalancer, ETP Local, with
  `loadBalancerSourceRanges` (D78, H22): this cluster's members, the
  members of every cluster in the group, and their IPv4 pod CIDRs.
- The mesh suites read KVStoreMesh in every apiserver replica
  (`kvstoremesh-dbg status`) and `cilium clustermesh status` (DP-K8).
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
  node's fabric address, health-checked with a client certificate and
  `verifyhost`. The certificate is one per cluster, shared by every
  node (the shared generator `kube-haproxy-<instance>`, CN
  `haproxy-healthcheck`); it only reads `/readyz`.
- Planned (D117, owner 2026-12-16; not built): the API server allows
  anonymous requests on `/readyz`, `/livez` and `/healthz` only. A
  front then checks `/readyz` with no client certificate and still
  verifies the server's certificate and name. The shared certificate
  goes away once a suite proves it on both distros, RKE2's CIS profile
  included. Fallback: no credentials, `401` counts as alive. Why: an
  elastic node has no clan vars (D109).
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
  the admin kubeconfig, ClusterMesh and Hubble material, HAProxy check
  material.
- Nothing secret is in the Nix store or an export. A machine holds
  only what its role reads (K1):

| Material | On |
| --- | --- |
| Agent token, HAProxy check certificate | every node |
| Server token, admin kubeconfig | servers |
| A developer's kubeconfig (D301) | no machine: the owner hands it over |
| PKI (rke2) | every server |
| PKI seed (k3s) | the `clusterInit` server |
| ClusterMesh CA and leaves | the `clusterInit` server |
| Hubble CA (per mesh group) and leaves (D96) | the `clusterInit` server |
| A monitoring server's metrics certificate (D97, from the client CA) | the monitoring server |

- Both join tokens carry the CA pin: `K10<pin>::server:<secret>` and
  `K10<pin>::node:<secret>` (D78). The pin is the hash of the root
  certificate.
- Secrets are encrypted at rest in etcd on both distros.
- Certificate lives: admin and developer kubeconfigs 3650 days (D304); HAProxy check
  certificate, ClusterMesh and Hubble leaves 3650 days; the monitoring
  certificate 365 days; CAs 3700 and 7300 days.
  Every serial is random.
- rke2 installs the vars CAs before a server's first start only. A
  later, different set is staged in `<tls>-staged`, never copied into
  the live directory (K10).
- The airgap image set is the default. `packages.images` replaces it.
- Read-only kubeconfig: `planned` (§14). No `gitops-hub` identities: GitOps never owns the bundle (D43).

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
| A drop-in, or etcd data with the started mark `<dataDir>/server/started-<instance>` (written after every good start) | Starts |
| Etcd data without the started mark (a failed join, a crash before the first start) | Asks the members, as with no data |
| Found marker `<dataDir>/server/allow-new-cluster-<instance>` | Starts once |
| Any member `data` or `joined` | Refuses and names the members |
| Every member `empty` | Founds |
| A silent member after 300 s | Refuses |

- What a server applies after its start (the bundle, the Secrets of
  Hubble, ClusterMesh, TopoLVM and the ingress instances) is wanted by
  the server's unit, not by the boot alone: a server that was refused
  at boot and started later applies it too (D231).
- A first install, one machine after the other: the `clusterInit`
  server is up first, and members without this configuration cannot say
  `empty`, so it refuses after 300 s. Start its server again once the
  others are deployed; the marker is not needed.
- A closed port proves nothing; only a member's own `empty` counts.
  Rejoin a wiped server: `kubectl delete node`, the marker, restart.
- Moving `clusterInit` to another server: pick a Ready etcd member. A
  server whose join failed has an etcd directory but no started mark,
  so the decider asks the members and refuses beside a live cluster.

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
  kube-admin-kubeconfig-<instance>`, then deploy the servers.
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

### 9.5 Developers (D301)

Status: `proven` by the VM suite `tailnet-people`. Source:
`lib/kube-cluster/developers.nix`.

Each name in `developers` has a client certificate of ten years in the clan
var `kube-developer-<name>-<instance>`. The binding names the user of that
certificate, new at every generation, so a new one and a deploy of the
`clusterInit` server revoke the old.

| | |
| --- | --- |
| Read, in every namespace | workloads, pods and their logs, Services, ConfigMaps, events, nodes, namespaces, routes |
| Write, in an open namespace | Deployments and the like, pods, exec, port-forward, Services, ConfigMaps, volume claims, Ingresses, NetworkPolicies, Jobs |
| Never | Secrets, roles and bindings, service accounts and their tokens, nodes, namespaces, admission policies, custom resource definitions |

- It is a role of its own. Kubernetes' `edit` reads every Secret and may act
  as any service account.
- **An open namespace** has the label `clan.lol/developers=allow`. RBAC
  cannot leave a namespace out, so an admission policy refuses every other
  write of a developer, exec too. `kubectl auth can-i` knows RBAC only and
  says yes there. `kube-system` is never open.
- The policy refuses an open namespace that admits privileged pods, and Pod
  Security refuses privileged pods and host paths in the others: such a pod
  is root on its node.
- **What stays open:** who runs a pod in a namespace has what is in it. A
  developer mounts a Secret of an open namespace whose name they know, reads
  one in a running pod, and uses the namespace's service accounts. Keep
  cluster credentials and a GitOps controller out of open namespaces.

### 9.6 Pod and Service addresses from a person's device

Not open today, for nobody, a super-admin neither. What a connection to a pod
address would have to pass:

| Step | Today |
| --- | --- |
| The route | each node offers its pod blocks as subnet routes of the tailnet |
| The laptop | takes them only with `tailscale set --accept-routes` |
| Headscale's policy | `reach = ["*"]` is every tailnet address, and a pod range is none. `reach` has no form for a range |
| `clan-outside-to-pods` (§11.3) | refuses the device as `world`, unless the pod or its namespace has `clan.lol/outside=allow` |

- That label opens the pod to the whole outside, not to the tailnet only.
- Service addresses have no route on the tailnet.
- Until then: `kubectl port-forward`, which the API server authorizes.
- **Open point:** a narrower label that admits people of the tailnet only,
  and with it a form of `reach` for a cluster's pods.

## 10. The bootstrap bundle

Status: `proven` by `<distro>-single`, `<distro>-ha`; the one writer
and the guard copy are `proven` by `<distro>-ha` K87 to K89. The repair
timer, the writer Lease, the drift report and the repair of an edited
guard (R20, R23, DP-K30): `built` (nix-unit `test_guardCopy`,
`test_writerAndRepair`).

Owner (2026-12-08, R23, D43): Cilium, its BGP and LB-IPAM objects and the
guards are always Nix-owned, applied by the `clusterInit` server; GitOps
never owns them. There is no option to hand them away.

- One kubenix-rendered manifest set per cluster (D26, D40): Cilium, the
  clan CoreDNS, pools, BGP resources, ClusterMesh configuration, the
  guard policies, the admission policies, the ip-masq-agent ConfigMap
  and the guard copy.
- **One writer** (D40): only the `clusterInit` server holds the bundle
  and its oneshot, `<distro>-<instance>-bootstrap-apply`. It applies
  with `kubectl apply --server-side --force-conflicts
  --field-manager=clan-bootstrap` at every start of that server, on
  every deploy that changes the bundle (after its images are imported
  and tagged), and on a repair timer, `<distro>-<instance>-bootstrap-repair`,
  every 5 minutes: a hand edit of an object the bundle sets is put back
  within one tick, and an unchanged apply changes nothing (no agent
  restarts). One lock serialises the deploy unit and the timer. No other
  server holds a bundle, so a server on an older generation can never
  write an old object over a new one, nor bring back one the writer
  pruned.
- **The writer Lease** (R23): `kube-system/clan-writer-<instance>`,
  duration three repair intervals. The writer applies only while the
  Lease is free, expired or its own, and renews it at each apply; held
  by another server, the unit says `WRITER CONFLICT` and applies
  nothing. The apply unit's stop releases it (the units leave the
  server, or it shuts down). So a move of `clusterInit` has one writer
  at a time.
- Order: non-CR documents (the guard copy among them), wait for the
  CRDs, then the CRs.
- It prunes an object only when it carries `clan.lol/cluster=<instance>`,
  has a `clan-bootstrap` field manager entry, and left the bundle.
- Retries are bounded (10 s to 2 min, at most 12 starts an hour), then
  the unit is `failed`. Nothing goes to the distro's manifests directory.
- **The guard copy**: the ConfigMap `kube-system/clan-guards`, key
  `guards.json`, a `List` of the guard objects exactly as the writer
  applies them: every admission policy and binding, and the guard
  policies' API objects (`clan-outside-to-pods`, `clan-pods-off-limits`,
  `clan-host-service-*`). Key `cilium.json` (R23): the bundle id, the
  safety keys of `cilium-config` the bundle sets (`kube.render.ciliumDrift`)
  and the spec of every BGP, LB-IPAM and pod pool object.
  It is part of the bundle, so the writer's apply stores it and its
  prune keeps it. An eval assertion keeps it under 512 KiB (a ConfigMap
  holds 1 MiB); the test bundle's copy, with the helm policy, is 14 KB.
- **The guards keeper** (`<distro>-<instance>-guards`, a timer on every
  server, the writer included, every 5 minutes):
  - restore (DP-K10, R20): the copy's guard objects are applied again
    with server-side apply as `clan-bootstrap` (force): an absent guard
    is created and an edited one put back, each logged as `GUARD
    RESTORED`; the writer's prune owns what was restored. Never from
    this server's own generation: the copy is the writer's. A copy that
    is gone fails the unit ("GUARD COPY MISSING", limit L2): the writer
    stores it again at its next apply;
  - drift (DP-K30, R23): the copy's `cilium.json` against the live
    objects, cluster against cluster (a server deployed earlier or later
    gives the same answer). Judged only when every live object carries
    the copy's bundle id (`clan.lol/config-hash`); mixed ids mean an
    apply in progress and are skipped. A difference counts when two runs
    in a row see it: `CILIUM DRIFT`, the unit fails. Only the writer
    repairs; a report locks nothing down and fails no deploy (the unit
    is timer-only). The admin certificate is reported 30 days before it
    expires (B12);
  - verify (DP-K11): dry-run creates that each policy must refuse, by
    name: a NodePort Service in `default` and in `kube-system`, a pod
    with a Cilium annotation in `default` (it passes Pod Security
    `restricted`), a pod with a `hostPort` in `kube-system`, on rke2 a
    `HelmChart`; and a LoadBalancer without ranges and with the traffic
    policy `Cluster` must come back with the default ranges and
    `Local`. The node's policy files must be there. Otherwise the unit
    fails ("GUARD DOES NOT HOLD"). It tries for 20 s: a policy that was
    just put back needs a few seconds;
  - re-judge (DP-K13): every existing Service is offered to admission
    again, all in one dry-run update. A Service is reported when a
    validating policy refuses it, or when a field a mutating policy owns
    (`spec.loadBalancerSourceRanges`, `spec.externalTrafficPolicy`)
    comes back changed: a mutation would otherwise hide a LoadBalancer
    without ranges or with `Cluster` from the validating rules. Reports
    go to `/run/clan-kube/<instance>/services-refused` and the log; the
    Service is never changed. Only the server that holds the
    `kube-controller-manager` Lease re-judges (one per tick, B13).
- **Writer down**: no new bundle is applied (correct: only a deploy of
  the writer changes the bundle); every other server still restores and
  proves the guards from the copy.
- **Writer lost**: move `clusterInit` to another server that is a Ready
  etcd member and deploy every server; when the old writer still runs,
  deploy it first (its units stop and release the writer Lease; else
  the new writer waits for the Lease to expire, 15 minutes). Every
  server writes the started mark after a good start (R8), so the new
  `clusterInit` server's init guard starts it. That server restarts with its
  etcd data and stays a member: `cluster-init` and a missing `server:`
  are ignored once data exists (upstream facts, `<distro>-probe-rejoin`
  P4d). A server without etcd data refuses to found (§9.1). Never move it
  to a server whose join failed: a failed join leaves `server/db/etcd`
  behind, and a server with that directory and no `server:` founds a new
  cluster (`k3s-probe-rejoin` run 2).
- A non-guard bundle object that is deleted or edited comes back at the
  writer's next apply: its restart, a deploy or the repair timer.
- CoreDNS (D46): one clan-rendered CoreDNS for `cluster.local`, pinned
  to the derived cluster DNS address. Its Corefile imports nothing:
  `coredns.rewrites` folds into it. In a cluster of
  two or more members the replicas never share a node (D70, `<distro>-ha`).
- Every packaged add-on of the distro is off, with no option to turn
  one back on (DP-K15): the distro's CoreDNS, ingress, storage, metrics,
  snapshots, the Gateway API CRDs and the RuntimeClasses. Both run
  without their cloud controller (`disable-cloud-controller`; rke2 ran
  one as a static pod and set `--cloud-provider=external` on every
  kubelet until 2026-12-05). k3s also runs without its helm controller.
  rke2 cannot
  switch its helm controller off: all twelve charts are disabled and
  admission refuses every `helm.cattle.io` object.
- The node is named like the machine (`node-name`, DP-K18). No kubelet
  cloud flag exists (DP-K16). With the cloud controller off the distro
  passes the kubelet no `node-ip` for a dual-stack node, so both
  distros pass `node-ip=<v4>,<v6>` themselves.
- **Drain** (probe Z; on the tailnet also D288): every node carries the kubelet's graceful node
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
| `api` | 6443 | servers | members, pod CIDRs; on a tailnet also the devices of `network.people` (D301) |
| `supervisor` (rke2) | 9345 | servers | members |
| `kubelet` | 10250 | every node | servers (pod CIDRs only with `firewall.kubeletFromPods`) |
| `hubble` | 4244 | every node | the pod CIDRs of every cluster of the mesh group (D96); the server wants the group's client certificate (hostile K29) |
| `cilium-health` | 4240 | every node | members |
| `etcd` | 2379, 2380 | servers | servers |
| `state-beacon` | `9442 + id` | every node | servers |

- Every rule also needs a fabric link or a local pod link (`lxc*`,
  `cilium*`).
  On a site the node link stands for the fabric link; on an `hcloud`
  site an IPv4 rule names the node link and an IPv6 rule the public
  link (`specs/site.md` §6.1, D178).
- No link is trusted. A pod is a source like any other. The NixOS
  firewall stays on.
- The HAProxy fronts are on loopback: no row. etcd's metrics (2381)
  listen on loopback and the node's fabric addresses; only a
  scraper's row opens them (D97).
- A scraper (`host_service.scrape`) gets one row on every node: its
  `hostPorts`, plus with `kubeMetrics` the kubelet (10250) and, on a
  server, the API port (D97).
- DP-K27: one rule in `nixos-fw` rpfilter and in input, on every link:
  `meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept`.
  It lets the connection Cilium's L7 rules redirect to Envoy or the DNS
  proxy reach the proxy's socket (the redirect routes to `lo` by table
  2004 and keeps the pod's destination port). Nothing else carries the
  mark: Cilium overwrites a pod's own mark. `built`; hostile K35, K36.
  On a cluster on the tailnet, IPv4 needs
  `net.ipv4.conf.all.src_valid_mark = 0`: tailscaled sets it to 1 for a
  strict `rp_filter`, and then the kernel drops every redirected packet.
  No kube node has a strict one, so tailscaled is told to leave it
  (`TS_DEBUG_DISABLE_SRC_VALID_MARK`); `<distro>-tailnet-l7`.

### 11.2 The kube guard table

Status: `proven` by `<distro>-hostile` (D74).

- Table `inet kube-<instance>` on every member.
- A packet to the pod or Service CIDRs is accepted from the fabric
  links, `lo`, `cilium*`, `lxc*` and `clan.networkFacts.fabricInside`.
  From any other link it is dropped and counted (comment "outside to
  the cluster's pods and Services").
- Limit: a packet that a Cilium device hands to a local pod, or a
  ClusterIP that Cilium answers, never enters netfilter. §11.3 guards
  those paths.

### 11.3 The exposure guards (Cilium and admission)

Status: `proven` by `<distro>-hostile` and `router-kube` (D78, D79;
DP-K1 to K4, K7, K10, K11, K13, K17, K21, DP-S4).

- **Guard policies**, each a file on every node (`/var/lib/clan-cnp`,
  Cilium's static policy directory, written before the distro unit
  starts) AND an API object. A deleted object changes nothing: the file
  holds. The agent does not start on a node without the directory.
  - `clan-outside-to-pods`: a pod refuses `world` unless it, or its
    namespace, is labelled `clan.lol/outside=allow`. `world` is every
    address that is no node of this cluster, no pod of it and no mesh
    peer: a fabric member that is no node is `world`. The one exception
    is the fabric's `admin` leaves, by their exact addresses from the
    inventory, both families (DP-K1, DP-F21, owner 2026-12-05 "admin
    reaches all"): the deny is then `world` as CIDRs (`0.0.0.0/0`,
    `::/0`) with those addresses as `except`. Without admin leaves it
    is `fromEntities: [world]`.
- **The destination guard** (in the source filter program, ahead of
  Cilium on every Cilium link of every node, fabric links included):
  a packet to the cluster's Service CIDRs passes only from an `admin`
  leaf, and is dropped and counted otherwise (`clan-source-filter hits`,
  suffix `guarded`). Cilium answers a ClusterIP from outside
  (`bpf-lb-external-clusterip`) before netfilter and, for a backend on
  another node, forwards it with the entry node's address: the backend
  then cannot tell the sender (probe 2026-12-05). So the sender is
  judged before that: a `member` or `client` leaf, an outside host, a
  node of another cluster never reaches a ClusterIP, on any backend
  placement. A non-kube spine's link guard also drops a leaf's packet
  to a destination outside its contract (D73); on a kube node that is a
  spine, Cilium runs first, so the destination guard is the judge
  there. The fabric's routes agree: only `admin` leaves get the Service
  CIDRs (DP-F21).
  - `clan-pods-off-limits`: no pod sends to a cloud's metadata address
    (`169.254.169.254`, `fd00:ec2::254`) or to a range another service
    exports as `offLimits` (a router's zones that are no part of the
    fabric). A pod with the host's network is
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
    ranges, `serviceSources.allowed`;
  - `clan-cilium-annotations` (validating, pods and namespaces): no
    Cilium annotation but the pod pool choice (`ipam.cilium.io/*-pool`).
    Two of them switch source verification off (DP-S4);
  - `clan-status-annotations` (validating, `pods/status`,
    `services/status`, `namespaces/status`, UPDATE): a status write
    stores metadata too. It may not add or change a Cilium annotation
    off the allowlist, nor a Service's `clan.lol/pool` label. Only a
    change is judged, so a kubelet's status write of a pod passes;
  - `clan-host-ports-pods` (validating, pods): no `hostPort`, in every
    namespace, `kube-system` included. Cilium serves a hostPort in eBPF
    on every node address with no source range, ahead of the firewall
    matrix. A pod on the host's network is exempt: its ports are host
    sockets behind the firewall (the API server copies each
    `containerPort` into `hostPort` there; the Cilium agent, envoy and
    operator carry them). No bundle pod off the host network has one.
    It also refuses a hostPort a host service owns (DP-K24);
  - rke2: `clan-no-helm-charts` refuses every `helm.cattle.io` object,
    but an update of an object that is being deleted (its finalizer
    goes, run W §W1).
- Every admission policy renders always: no option switches one off
  (DP-K12). The main policies do not match the status subresources: a
  status write cannot change the spec they judge.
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
- cluster-level settings that differ between members;
- `kubelet.args` and `apiServer.args` take allowlisted flags only
  (`lib/kube-cluster/flags.nix`); a flag outside the list fails the
  evaluation with the list of allowed flags;
- pool overlap, scope and mode violations, `node-bgp` without one member owner, a fabric block without offset 79;
- a Cilium ASN equal to a member's fabric node ASN;
- tunnel mode, `auto-direct-node-routes`, kube-proxy, a VPN link in
  `devices`, an override of `nodePort.addresses` or the source-range key;
- empty topology labels; a placement selector that matches no node;
  mixed `maxConnectedClusters` on one fabric.

Fleet checks (`lib/kube-cluster/fleet-checks.nix`, read from exports):
duplicate names, ids and Cilium ASNs, overlapping CIDRs on one fabric,
a node in two clusters (D16), selective peers (known, same fabric,
symmetric), mixed `maxConnectedClusters`, mesh VIP collisions.

## 12. Exports and facts

Status: `built`. Every schema is version 1 (H9).

- `kube_cluster` (`lib/kube-cluster/kube-cluster-interface.nix`):
  only what a consumer reads (D84): name, `apiPort`, `ciliumId`,
  `network.fabric` (the instance), pod and Service CIDRs,
  `podMaskSizeV4/V6`, `mesh.{peers,maxConnectedClusters}`,
  `mesh.exposure.vip4` (peers dial `https://<vip4>:2379`), members
  (name, node IPv4, whether a server: the monitoring server reads etcd
  and the API there), pools (blocks, public, delivery, owner),
  `bgp.ciliumAsn`, the native-routing CIDRs, the fabric blocks.
- No control-domain field until D43 is built (§14).
- No secret is in an export. Every leaf has a default.
- Facts: the services set `clan.networkFacts` cluster facts and
  `forwarding`.

## 13. Out of the contract (day-2)

Never clan-rendered: Gateway API, Ingress, any proxy, cert-manager, a
GitOps controller, external-dns, Sealed Secrets, storage, KubeVirt,
Multus, provider CCMs, member-facing DNS
(D22). The contract gives the substrate: pools, BGP, firewall, guards.

## 14. Planned, not built

| Item | Decision | What exists today |
| --- | --- | --- |
| Control domain (`standalone`, `hub`, `spoke`) | D43 | Out of scope: GitOps never owns the bundle (D43) |
| API mirror Services | D30 | Nothing |
| Read-only credential | D38 | Nothing |
| `gitops-hub` identities, hub secret sync | D43 | Out of scope (D43) |
| No cloud controller: assertions and the metadata-reach proof | contract §6.1 (DP-K16 to DP-K19) | The behaviour, unasserted. In part 2 |
| RKE2 CIS by default | D25 | `profile = "cis"` opt-in, `rke2-join` (CIS profile) |
| Upstream `kubernetes` distro | D23 | Nothing |
| PKI rotation proof | none | No suite |
| ClusterMesh between rke2 clusters under CIS | D79 | Rendered, never booted |
| No compile after a restart of tailscaled: Cilium builds its program anew for the new `tailscale0`, and a Service address on the tailnet waits for it | D302 | The gap is measured (`specs/tailnet-services.md` §6a). Whether the compile can be avoided is unknown |

## 15. Invariants (status in brackets)

1. Dual-stack inside, always: nodes, pods, Services. [proven: every boot suite]
2. Cilium is the only CNI: one profile, native routing, multi-pool, networking only. [proven: `<distro>-data-plane`]
3. Every LoadBalancer address comes from an LB-IPAM pool; a Service that names no pool gets none; `node-bgp` and `shared-bgp` pools are announced by BGP, the pool `private` to the tailnet (D302). [proven: `<distro>-data-plane`]
4. ETP Local on every clan-rendered external-facing Service. [proven: `<distro>-clustermesh-selective`]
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
16. The bundle has one writer, the `clusterInit` server; every server restores the guards from the cluster's copy, never from its own generation. [built: nix-unit]

## 16. Suites

The 25 kube suites and the kube suites of the gateway area are listed,
with what each proves, in `specs/testing.md` §4.1 and §4.4.
