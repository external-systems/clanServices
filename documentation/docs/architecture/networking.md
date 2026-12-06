# Networking

The data plane is inventory-owned host networking (`netif`), an encrypted
routed fabric (`routed-fabric`: per-adjacency WireGuard, FRR/Zebra routing),
and Cilium with native routing only (D72). IfState 2.5.1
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
`underlayMtu`, else 1500; Cilium uses the WireGuard MTU directly (D58).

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
D84). There is no route-exchange or mode field: routing is always native. The Cilium MTU is the minimum interface MTU.
`cilium.helmValues` may not set tunnel mode or contradict the derived
devices, `directRoutingDevice` or MTU.

## Native-routed Cilium

The canonical Cilium 1.20+ profile uses kube-proxy replacement with
socket LB, `routing-mode: native`, BPF host routing (set explicitly;
`enable-host-legacy-routing: false`), netkit pod devices, the bandwidth
manager with BBR, multi-pool pod IPAM, dual-stack, BPF masquerade,
Maglev and PMTU. There is no Node IPAM: every LoadBalancer address comes
from an LB-IPAM pool. BPF TPROXY is off (it does not work with netkit).
VXLAN/Geneve and Cilium Gateway/Ingress features are off. Multi-pool
remains mandatory unless the operator explicitly selects
`ipam.mode: kubernetes`.

Every node runs a datapath check (a timer, every five minutes). It reads
what the Cilium agent runs from its API socket and fails with
`DATAPATH CHECK FAILED` when host routing fell back to legacy, socket LB
is off, or the datapath mode or bandwidth manager differ from the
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
underlay uses 10/8, and set the pod and Service CIDRs inside. Cilium device configuration covers all fabric interfaces.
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
  address must lie in the pool the Service names (admission).
- **`externalTrafficPolicy` is `Local`** on every LoadBalancer: admission
  sets it. A front never hides the sender.

Public exposure uses **explicit pools** marked `public = true`: only a
Service in such a pool may take a source range outside the cluster's
allowed sources. There is no implicit Internet publication of fabric
VIPs. servicelb/klipper stays disabled. Cilium LB IPAM allocates
addresses; BGP or a floating controller delivers them.

## Three delivery modes

| Delivery | Delivery behavior |
| --- | --- |
| `node-bgp` | Only the owner advertises exact VIPs; no cross-node ECMP |
| `shared-bgp` | Every healthy eligible node advertises; routers ECMP |
| `floating` | A runtime controller moves the address; blackhole window without it |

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
ONLY that apiserver VIP** (D60); control-plane exposure is IPv4-only on
the pinned Cilium 1.20.3 profile. Kube-api mirror-Service VIP allocation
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
(kube-proxy off). Cilium 1.20.3 requires `install-iptables-rules=true` for
KPR/BPF masquerade; its required datapath rules use the `iptables-nft`
backend. Legacy iptables and kube-proxy rules remain forbidden. The API
listens on transport only. Public ports open only where a Service exposes
them. WireGuard is restricted to configured underlays; BGP/BFD is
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
