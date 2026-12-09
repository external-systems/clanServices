# Networking

The data plane is inventory-owned host networking (`netif`), an encrypted
routed fabric (`routed-fabric`: per-adjacency WireGuard, FRR/Zebra routing),
and Cilium with native routing only (D72). IfState 2.5.x
owns every static link, address, route, rule, and sysctl and reconciles them
live; systemd-networkd, netdevs, and scripted networking are gone. The
fabric uses **`leaf`/`spine`** roles and a generic neutral `node_transport`
export consumed by both distros. There is no Cilium tunnel mode and no
`wireguard-mesh` service (D72).

## Host links: `netif`

`netif` declares the core host network in `inventory.nix`, multi-instance
and multi-link (D53): one instance per segment — a site LAN, a public
uplink, an SFP+ group — with segment defaults and per-machine/per-link
overrides. Links may be physical, VLAN, bond, or bridge, with DHCP/RA or
static addressing, prefixes, gateways (on-link and default), static and
policy routes, MTU, DNS, and firewall trust. A host may join several
instances (public + private NICs, multi-NIC routers); cross-instance checks
enforce unique link ownership, a single host default route, and
non-conflicting DNS. See [netif](../services/netif.md) for the contract and
inventory example.

`routed-fabric` consumes `peer` endpoint exports from `netif` or another
underlay service and owns all fabric policy routing. `netif` links never
become a shared-L2 Kubernetes datapath.

## Flat L3 transport: one WireGuard interface per derived adjacency

Every fabric machine has stable dual-stack `/32` and `/128` addresses on a
fabric loopback/dummy interface. These are the node InternalIPs, FRR
router ID, and API/HAProxy transport addresses.

The topology is **spine/leaf** (D59): the adjacency graph is derived, not
mutually listed — every unordered spine pair is automatically adjacent,
every leaf attaches to every spine by default (an explicit per-leaf spine
subset is allowed), and leaves never peer with leaves. Two spines are the
HA default with no arbitrary maximum; spines forward and readvertise
between leaves, and leaves never provide transit. For every adjacency in
the derived graph — leaf↔spine and spine↔spine —
`routed-fabric` renders exactly one point-to-point WireGuard interface with
one peer, deterministic transfer prefixes, and a deterministic
instance/peer-derived name of at most 15 characters. There is no
multi-peer interface and no second set of auxiliary routed interfaces.

This shape is required by WireGuard's cryptokey routing: `AllowedIPs`
selects the peer inside one interface, so duplicate entries across two
peers on that interface cannot provide ECMP. The same prefixes on
*different* one-peer interfaces are valid; Linux ECMP selects an interface
per flow, then WireGuard finds the one peer.

`AllowedIPs` is both **outbound selection and the inbound source ACL**
(D51), and it must include the transit prefixes a peer is authorized to
carry through this machine — a spine's leaf-facing interfaces carry the
other leaves' prefixes, or readvertised traffic dies in cryptokey routing
even with BGP accepted. AllowedIPs and FRR route filters come from one
resolved policy. Shared VIPs are allowed on each advertiser interface,
node-owned BGP VIPs only on the owner interface, pod routes on
Kubernetes/admin interfaces, and ClusterIPs only on admin interfaces. A
default route never enters the fabric, as a route or as an ACL entry
(D77). Outside traffic enters by the `edge` service, never by the fabric
(D82).

Every link keeps a 25-second WireGuard keepalive. NAT or outbound-only
leaves omit an endpoint and dial reachable spines; the keepalive holds
their NAT mapping open. Two NAT sites both work through the spines.
Private endpoints are acceptable when actually reachable — every adjacency
needs at least one reachable side, checked before peering is advertised.
MTU derives from the underlay link export, else from the member's
`underlayMtu`, else 1500. The pod MTU is 16 bytes under the smallest
WireGuard link MTU (D58, DP-F16).

## FRR and Zebra

Every fabric machine runs one integrated `services.frr` configuration with
`bgpd`, `bfdd`, and Zebra. `routed-fabric` renders it atomically from
inventory and exports. Distro services publish cluster facts and render
Cilium resources; they do not contribute a second routing stack.

Fabric FRR instances use unique private 32-bit node ASNs and eBGP, one
session per address family over each adjacency, with `next-hop-self` on
spine readvertisement. There is **no iBGP and no route reflector** (D51) —
the spine topology replaces them. Policy is mandatory: `bgp
ebgp-requires-policy`, explicit address-family activation, prefix-lists/route-maps, and
maximum-prefix limits. FRR's default ECMP width (64, its compile-time limit; no option) and
`bgp bestpath as-path multipath-relax` preserve shared-VIP and dual-spine
ECMP; every member hashes ECMP per flow (L4,
`fib_multipath_hash_policy = 1`). BFD monitors every FRR-FRR path.

Cilium has no BFD in 1.20, so its local session uses 3-second keepalive,
9-second hold, and 5-second connect retry. Cilium dials only local FRR at
`::1`, without `localPort`. FRR enables reserved-range and martian-next-hop
handling and rewrites the loopback next hop to the node's stable transport
address before redistribution.

Zebra installs accepted remote routes into the kernel. Normal eBGP
next-hop rewriting makes each path resolve through its corresponding
WireGuard interface. BGP distributes reachability; the kernel and Cilium
forward the packets.

NixOS reload behavior matters: configuration-only changes reload through
`frr-reload.py`. On FRR 10.7.1, reload also starts newly enabled daemons
without restarting bgpd (probe-verified); a full `systemctl restart frr` is
not required for daemon-set changes. Preview with
`frr-reload.py --test --confdir /etc/frr /etc/frr/frr.conf`; a non-empty
add/delete delta still exits zero, so convergence checks inspect the output.
The NixOS module does not open BGP or BFD firewall ports automatically.

## The transport seam (D58)

The transport is routed-fabric's **`node_transport` export
(schemaVersion 1)** — stable dual-stack node addresses, the node ASN, the
bare underlay endpoint, datapath interfaces keyed by Linux interface name
with MTU, and one `directRoutingDevice`. A cluster names its fabric
instance in `network.fabric` and reads only that instance's export (D72,
D84). There is no route-exchange or mode field: routing is always native.
Cilium's MTU (the pod MTU) is 16 bytes under the minimum interface MTU.
`cilium.helmValues` may not contradict the derived devices,
`directRoutingDevice` or MTU.

## Native-routed Cilium

Cilium is networking, L7 policy and Hubble (D1).

**One profile (D95).** The pkgs profile (`pkgs/cilium/values.nix` in
org-pkgs) holds every static Cilium value. clanServices adds only
per-cluster facts:

- cluster name and id, the API endpoint;
- `devices`, the direct routing device, NodePort addresses, MTU;
- the native-routing CIDRs;
- operator replicas and `clustermesh.maxConnectedClusters`.

`cilium.helmValues` may name only those keys. Any other key is an eval
error. The bundle check (`validateBundle`) reads every promise back
from the rendered `cilium-config`, so a pkgs change that breaks one
fails at eval.

**What the profile runs:**

- kube-proxy replacement with socket LB, `routing-mode: native`;
- BPF host routing (set explicitly; `enable-host-legacy-routing: false`);
- netkit pod devices; BPF TPROXY off (netkit refuses it);
- the bandwidth manager with BBR;
- multi-pool pod IPAM, always; dual-stack; BPF masquerade;
- Maglev and PMTU discovery;
- connection tracking with a jiffies clock and per-CPU table pools, the
  tables sized from 1 % of the node's memory (D100; set at cluster
  creation);
- no XDP acceleration (D99): the WireGuard links take no driver XDP, and
  XDP would answer a ClusterIP before the destination guard judges the
  sender;
- LB-IPAM only: there is no Node IPAM, every LoadBalancer address comes
  from a pool;
- no VXLAN or Geneve.

**L7 policy, east-west only (D1).** The L7 proxy stays on: HTTP and DNS
policy rules go through Envoy, which runs as its own DaemonSet.

- Envoy rolls one node at a time, drains for 15 s and has a memory
  limit.
- The DNS proxy listens on a fixed port, 10094.
- North-south L7 is never Cilium's: Gateway API, the ingress
  controller, CiliumEnvoyConfig and L7 Service load balancing are off.
  Envoy Gateway does that on day 2.
- With netkit the L7 redirect is netfilter TPROXY. The node firewall
  needs one exemption for it (DP-K27, see Firewall posture).

**Hubble (D96).** Hubble, Relay and UI are always on, mesh-wide.

- TLS from clan vars: one Hubble CA per mesh group
  (`kube-hubble-ca-<group>`). Per cluster a server certificate (SAN
  `*.<cluster>.hubble-grpc.cilium.io`) and Relay's client certificate
  (`kube-hubble-<cluster>`).
- The clusterInit server applies them as Secrets
  `hubble-server-certs` and `hubble-relay-client-certs` before the
  bundle.
- Each cluster's Relay reads every node of its mesh group: every node
  opens TCP 4244 to the pod ranges of the group's clusters.
- The UI has no auth. It stays a ClusterIP Service; expose it on day 2
  through Envoy Gateway with auth.
- Flows drop the URL query, user info, `Authorization` and `Cookie`.
- Metrics on 9965 carry workload labels only, no IP labels.

**Bandwidth limits** are day-2 pod annotations
(`kubernetes.io/egress-bandwidth`, `kubernetes.io/ingress-bandwidth`).
A namespace-wide limit is a MutatingAdmissionPolicy that sets them.
One trap: an ingress L7 rule on a pod removes that pod's egress limit
for the traffic Envoy answers (probe 1206). An egress HTTP or DNS rule
keeps both limits.

Every node runs a datapath check (a timer, every five minutes). It reads
what the Cilium agent runs from its API socket and fails with
`DATAPATH CHECK FAILED` when host routing fell back to legacy, socket LB
is off, or the datapath mode, bandwidth manager or CT clock differ from the
profile. Netkit needs Linux 6.7 or newer (an evaluation error
otherwise); the pinned NixOS kernel is 6.18.

`auto-direct-node-routes` is false because the per-adjacency WireGuard
fabric is routed L3, not shared L2. Cilium advertises local
`CiliumPodIPPool` allocations to local FRR; FRR distributes them and Zebra
installs remote routes. Native Cilium delegates non-local pod traffic to
that FIB.

Dual-stack native-routing CIDRs (`network.nativeRoutingCIDRv4/v6`,
default `10.0.0.0/8` and `fd10::/16`) cover every pod and Service CIDR
in the ClusterMesh trust domain: an evaluation error otherwise, and a
fleet check keeps them equal on one fabric. Change them when an
underlay uses 10/8, and set the pod and Service CIDRs inside. The
underlay check reads them in both families: a member's netif link
address inside a native-routing CIDR is an evaluation error, since pods
would reach that network unmasqueraded (R25). Cilium device configuration covers all fabric interfaces.
A ClusterMesh group shares one `maxConnectedClusters` (D54 revised):
members need non-overlapping pod CIDRs and working cross-cluster pod
routes before readiness.

## LoadBalancer arbitration

- **Every LoadBalancer address comes from an LB-IPAM pool.** There is no
  Node IPAM. A Service that names no pool gets no address; it still has a
  NodePort for its source ranges. (Node IPAM let two Services own one
  node address and port, and a Service on a node address took the node's
  own ports past its firewall.)
- **A Service draws from a pool** by the label `clan.lol/pool: <pool name>`
  and the class `io.cilium/bgp-control-plane`. The class requests an
  address, not an advertisement; BGP selectors announce only `node-bgp`
  and `shared-bgp` pools. `io.cilium/lb-ipam` is not a Cilium-handled
  class.
- **No pool holds a node's own address** (a build error), and a requested
  address must lie in the pool the Service names (admission). Only
  `kube-system/clustermesh-apiserver` may request the internal mesh VIP
  (B8).
- **A pool never gives out a CIDR's first or last address** (R38): no
  network address and no IPv6 subnet-router anycast address.
- **At most 1024 addresses per family** in a cluster's private pools
  together (the fabric pool included), and again in its public pools
  together (R1, DP-F5): the fabric counts at most 1024 LoadBalancer
  routes per cluster and family, so no tenant can push a fabric session
  past its limit. More is an evaluation error.
  The default fabric blocks are `172.16.<id>.0/24` and
  `fd11:<id>::/120`.
- **`externalTrafficPolicy` is `Local`** on every LoadBalancer: admission
  sets it. A front never hides the sender.

Public exposure uses **explicit pools** marked `public = true`: only a
Service in such a pool may take a source range outside the cluster's
allowed sources. A public pool is no fabric space: the fabric carries
no route to it, and `edge` brings its addresses in (DP-K29). There is no
implicit Internet publication of fabric VIPs. servicelb/klipper stays
disabled. Cilium LB IPAM allocates addresses; BGP delivers them.

## Two delivery modes

| Delivery | Delivery behavior |
| --- | --- |
| `node-bgp` | Only the `owner` machine advertises exact VIPs; no cross-node ECMP |
| `shared-bgp` | Every node with a ready backend advertises; routers ECMP |

A floating address is no delivery mode: it is an `edge` entry, moved
between borders by the `floating-ip` service (D8, DP-K22).

Use `node-bgp` for node-owned public IPv4 extras and carve-outs of the
node's routed IPv6 subnet, where BGP delivery exists. Per-node
advertisements select only that owner's pool. ETP Local withdraws the VIP
when no eligible local backend exists, so consumers must keep eligible
backends on the owner.

Use `shared-bgp` for private fabric VIPs. Every healthy eligible node
advertises the same `/32` or `/128`; FRR keeps all equal paths (up to
64, its default) and hashes per flow. One VIP is never advertised from
two clusters.

The default private `<instance>-fabric` pool is shared-bgp and carries the
pinned clustermesh-apiserver internal IPv4 VIP — **host offset `0x79` is
ONLY that apiserver VIP** (D60); control-plane exposure is IPv4-only:
clustermesh-apiserver's etcd listens on IPv4 only. The mesh runs on
fabric IPv4, which every member has; the underlay may be IPv6-only
(D98). Kube-api mirror-Service VIP allocation
(D30) is separate and planned; it cannot share the ClusterMesh VIP. The
pool never carries a member-facing DNS VIP: member DNS is day-2 entirely
(D22 amended).
Public BGP pools
require upstream-routed address space and a controlled router. Dynamic
residential IPv4 BGP and heterogeneous multi-WAN inbound failover are not
goals; use DNS failover for the latter.

## Route consumption (member DNS is day-2)

Route consumption is the per-machine `access` switch, orthogonal to
topology (D56) — `access = member` (the default) provides fabric transport
and automatic native pod routes on Kubernetes nodes. `access = client` adds
fabric-pool LoadBalancer-VIP routes only. `access = admin` adds explicit
pod/ClusterIP route consumption. There is no border (D82): public
addresses enter by the `edge` service, never by the fabric.

Ordinary clients do not receive pod or ClusterIP routes, and
`cluster.local` is never served to them. No cluster DNS is served to
fabric members in the MVP (D22 amended 2026-10-25): members get routes
only and resolve cluster names day-2 via Kubernetes-side automation such
as external-dns.

## Firewall posture

The host firewall is **nftables** (D55): kube-proxy is replaced by Cilium
(kube-proxy off). The pkgs profile sets `install-iptables-rules=true`:
kube-proxy replacement, BPF masquerade and the L7 proxy's TPROXY rules
need it. Cilium writes them with `iptables-nft`, so they are native
nftables tables in the kernel. Legacy iptables and kube-proxy rules
remain forbidden.

The L7 proxy needs one exemption in the node firewall (DP-K27). A
redirected connection carries Cilium's proxy mark, routes through table
2004 to `lo`, and enters the input hook with the pod's destination
port. NixOS's rpfilter and the input chain's drop policy would drop it.
So both `nixos-fw` rpfilter and input accept exactly:

```text
meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept
```

- On every link: a remote client's redirect arrives on a fabric link.
- A pod cannot forge the mark the host sees: Cilium overwrites it, and
  `NET_ADMIN` needs a `privileged` namespace. The hostile suites prove
  it (K35, K36).

Hubble's peer port 4244 opens to the pod ranges of the mesh group only
(row `hubble`). The metrics ports (9962 to 9965, etcd's 2381) open to
a monitoring server's row only.

The API listens on transport only. Public ports open only where a
Service exposes them. WireGuard is restricted to configured underlays; BGP/BFD is
restricted to the node-local Cilium session on the loopback and to the
peer of each fabric link, on that link. The fabric is
no trust zone: each fabric link carries only its link contract, enforced
by one guard table per member (D73), and the cluster ports open by
source from one matrix (D76). VM tests assert positive connectivity and
negative exposure (`hostile-fabric`, `<distro>-hostile`).

The official `mycelium`, `yggdrasil`, and `wireguard` meshes are
alternative **overlays**, not underlays (D55) — none can replace the
routed, filtered, ACL'd fabric datapath. The useful seam for any
alternative transport is the standard `peer` export set that `netif`
already publishes.
