# clanServices: use cases, fleet shape and words

The owner's use cases (2026-11-30). Every clause of
`specs/data-plane-contract.md` serves one of them. A feature that
serves none is a candidate to delete. Status words are those of the
contract §1.

## 1. The goal

A data plane contract that is safe, stable, efficient and usable, and
that can be enforced:

- FRR on every machine. BGP carries reachability.
- WireGuard links between machines: one flat layer-3 network per clan
  (one fabric per clan).
- Cilium native routing. No overlay inside the fabric.
- Kubernetes Services announced by BGP. Public addresses owned by a
  node are announced into the fabric for public Services.
- IfState renders static networking. NetworkManager only in modes that
  need a desktop's ad hoc networking.
- NixOS specialisations (modes) change what a machine is, by reboot.

"Efficient" is the owner's meaning of "performant": packets take the
shortest path the design allows, nothing loops, nothing is encrypted
or encapsulated twice, and the fabric adds no avoidable CPU or delay.
It is not a raw throughput number.

## 2. Words

| Word | Meaning |
| --- | --- |
| hrobot | A Hetzner bare-metal machine (Robot). |
| hcloud | A Hetzner Cloud VM. |
| Underlay | The links a machine has before the fabric: provider network, LAN, Wi-Fi. |
| Fabric | The clan's one routed network: WireGuard links, FRR, BGP. |
| Spine | A fabric machine that relays between fabric links. Always clan-managed and always on. |
| Leaf | A fabric machine that never relays. It dials its spines. |
| Access | What routes a leaf is sent: `member` (fabric addresses), `client` (plus LoadBalancer addresses), `admin` (plus pod and ClusterIP addresses). |
| Mode | A NixOS specialisation of a machine. Changed by reboot only. |
| Zone | A segment behind a router (trusted, IoT, guest). Default deny between zones. |
| Node-bound address | A public address a provider routes to one machine. Not highly available: its machine is the only entry point. |
| Floating address | A public address a provider can move between machines by an API call. A mover does that. |
| IPv6-mostly | The owner's meaning: avoid public IPv4 in a cloud wherever possible. Machines have a public IPv6 subnet; IPv4 only where nothing else works. |
| Sender truth | A packet's source address proves which class of machine sent it. |
| Efficient | See §1. |

## 3. Use cases

| Id | Use case | Machine classes (`specs/netif.md` §2) | Evidence today | Open |
| --- | --- | --- | --- | --- |
| UC1 | A Hetzner RKE2 cluster of hcloud VMs and hrobot machines, IPv6-mostly. Public ingress on node-bound IPv6 subnets and on a floating IPv6 subnet (hcloud only). | U4, U5, U6, U13, U14, U19 | `rke2-v6only`, `rke2-clat`, `rke2-data-plane`, `rke2-hostile`, `nat-gateway-kube` | No suite mixes two machine classes. The sender-truth fixes never ran on rke2. A public IPv6 Service on a node subnet with `externalTrafficPolicy: Local` has no suite of its own. The floating mover does not exist. |
| UC2 | A home router that replaces the ISP box (AT&T fiber, ONT SFP+ stick), is a Kubernetes node, serves segmented zones over VLANs to switches and access points, and announces Service addresses into the fabric with ECMP to the home clusters. | U3, U8, U9, U17, U20 | `router`, `router-kube` (k3s), `gateway-wan` (MAC override, VLAN 0), `netif-dhcp` (prefix delegation) | The router as an rke2 node. A public address for a Service at home (U17). The forward table on a router. AT&T's prefix delegation on real hardware. |
| UC3 | Personal devices that are fabric clients (`client` or `admin`), switchable by mode, on networks never seen before. | U1, U2, U12 | `routed-fabric`, `hostile-fabric` (access levels), `netif-modes` (a fabric leaf in one mode), `netif-wifi`, `netif-hotplug` | A leaf behind NAT on an unknown network, and roaming. Reaching another cluster's pods and Services from that leaf in one test. |
| UC4 | A Steam Deck: default mode gamescope (Jovian, NetworkManager); `developer` mode with the normal kernel and a fabric client. | U1 | `netif-modes`, `netif-desktop`, `netif-wifi` | Jovian and gamescope cannot run in a VM. |
| UC5 | Developer machines with KDE: a gaming default mode, a `developer` mode (fabric client), a `kubernetes` mode (single-node cluster with ClusterMesh). | U2, U10, U12 | `netif-modes`, `k3s-modes`, `NETIF_MODES_SWITCH_REFUSED_OK` (a live switch into another mode is refused) | none (a "Kubernetes off" mode for servers is dropped: T9) |
| UC6 | Clan machines outside Kubernetes that serve it: Prometheus, Grafana, Headscale as systemd services. Pods and nodes are scraped by them and push to them. | U4, U6 | `admin` access is `proven`; pods accept members | No typed scrape allowance. No suite has a non-node member scrape pods, kubelets and node metrics, or receive from pods. |

## 4. Decided by the owner (2026-11-30)

- One fabric per clan. Home and cloud are one fabric.
- Public ingress at Hetzner is node-bound and not highly available. The
  owning node is the only entry point. Hetzner does not peer BGP; BGP
  carries the address inside the fabric only.
- Outside-facing Services use `externalTrafficPolicy: Local`; ingress
  controllers run on every node.
- A floating address is moved by its own clanService or by a workload.
  It is not part of the kube services.
- `client` and `admin` are both wanted. Some devices are `admin`, most
  are `client`.
- Names are day-2: external-dns writes records to Cloudflare. Machines
  resolve through their gateway or Cloudflare. No member DNS (D22).
- Tailscale stays, beside the fabric. Headscale runs on a UC6 machine.
- Modes change by reboot. A live switch into another mode stays refused.
- Wi-Fi access points are separate devices on VLANs. The router is not
  an access point.
- No cloud controller. Cloud CSI drivers are day-2 (contract §6.1).
- Deleted: the two-carrier site, the backup WAN, the owned address
  block (old U15, U16, U18; gateway G16, G17, G21), the `external-class`
  pool mode, the history folder.

## 5. Answered by the owner (2026-11-30)

| # | Topic | Decision |
| --- | --- | --- |
| T1 | Spines | The hrobot machine and the home router. Machines at home attach the home router, so home traffic stays at home. |
| T2 | Two leaves of one cluster talk through a spine | Accepted. |
| T3 | Roaming entry | Spines have a public IPv4. No hcloud VM needs one. |
| T4 | IPv4-only visitors | Mostly Cloudflare tunnels and Cloudflare's proxy (day-2). The spines' IPv4 exists for the rest. |
| T5 | IPv4 egress for IPv6-only nodes and pods | `nat-gateway` on the hrobot machine. |
| T6 | Floating mover | Later, as its own service. Part 2 states the `floating` clause and proves it with a manual move. |
| T7 | Home IPv4 ingress | IPv6 and Cloudflare first. No port forwards. |
| T8 | The fabric border (upstream BGP peers, owned prefixes, transit tunnel) | Deleted. Part 2 removes the code and DP-F6 to DP-F8. |
| T9 | "Kubernetes off" mode | **Dropped** (owner, 2026-11-30, after probe 22): not needed, adds complexity. No kube or fabric role is scoped by mode on a cluster member; N4 stays as it is. Part 2 removes the `everyMode = null` idea and builds nothing for it. |
| T10 | Scrape allowance (UC6) | A typed list of source machine and ports, rendered into the firewall matrix and the pod guards. No blanket `admin`. |
| T11 | `mesh.exposure = external-load-balancer` | Deleted. ClusterMesh is reached on a private fabric address (or node ports). |
| T12 | Dual WAN | Not now. Needed later for an office site with two carriers: G16 and G17 stay `planned`. The `gateway-dual-wan` suite is deleted (git keeps it: `lib/gateway/tests/vm/dual-wan.nix` at `07b4427`). |
| T13 | Steam Deck `developer` mode | IfState with iwd. |

Also decided: Q1 to Q7 of the contract §13 are accepted as proposed.

## 6. Not in this repo's part 2

- A monitoring service (Prometheus, Grafana) and a Headscale service.
  They start in the fleet repo and move here when a second fleet needs
  them. This repo gives them the scrape allowance (T10), fabric
  addresses and private LoadBalancer addresses.
- The Tailscale client: the NixOS module is enough. netif already
  registers it as an owner of its links.
- The floating mover (T6). Cloud CSI drivers. Cloudflare tunnels,
  external-dns.
