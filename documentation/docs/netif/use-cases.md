# Use cases

Every machine class netif must serve, what each needs, and the VM test
that proves it. A use case is finished when home runs it on a real
machine. No real machine runs netif yet.

| | Machine | Needs from netif | Status |
|---|---|---|---|
| U1 | **Steam Deck** | default boot: gamescope with NetworkManager, Wi-Fi and wired ad hoc, Tailscale. `developer` mode: IfState, Wi-Fi through iwd, a dock, Tailscale, Docker or Podman, routed access to pod and Service IPs | proven in VMs. Open: Steam's own network settings, one check on the Deck |
| U2 | **kamrui-h1** | default boot: KDE desktop with NetworkManager. `developer`: as the Deck. `kubernetes`: plus a single-node k3s server | proven in VMs. Planned: that cluster in a ClusterMesh while the machine roams |
| U3 | **Home router** | five ports found by MAC, one of them WAN; prefix delegation; zones for the `router` service; no lockout | proven in VMs |
| U4 | **Headless servers** (euc-hel-0) | a stable address, path MTU, untrusted links, no lockout | proven in VMs |
| U5 | **VM host with provider MACs** (Hetzner Robot) | a bridge that sends from the uplink's MAC, guest ports left to the hypervisor | proven in VMs with simulated guests. Open: a real KubeVirt or Incus guest |
| U6 | **Cloud VMs** (Hetzner Cloud, AWS, GCP, Azure) | DHCP on two NICs with one default route, path MTU, NICs found by slot, no cloud-init networking | proven in VMs. Open: a run on a real cloud |
| U7 | **Proxmox VMs** | static or DHCP underlay, path MTU for the fabric | proven in VMs |
| U8 | **Bare-metal Kubernetes nodes at home** | as U4, on the LAN behind the router | proven in VMs |
| U9 | **Machines behind a gateway** | a static default gateway; the gateway's NAT is not netif's | proven in VMs |
| U10 | **One machine, several roles** | modes that differ in kind: a server in one, a gamescope box in another | proven in VMs |
| U11 | **VM tests in other repos** | a fixture other repos can import | planned |
| U12 | **Gaming desktop** | default boot: KDE with NetworkManager on a static wired LAN, no Wi-Fi. `developer` mode: IfState, the same link, Tailscale, a fabric leaf | proven in VMs |
| U13 | **IPv6-only cloud machine** | one public IPv6 link, no IPv4 on any NIC; reaches IPv4 through the [NAT gateway](../gateway/nat-gateway.md) | proven in VMs (netif's part) |
| U14 | **Cloud gateway** | as U6, with a public IPv4; carries the NAT gateway role | proven in VMs |
| U15 | **On-prem site with two carriers** | two routers, each with its own WAN | planned, design only |
| U16 | **Router with a backup WAN** | U3 plus a second WAN link; one default route per WAN | planned: netif does not yet install the backup WAN's DHCP default (known gap NETIF-3) |
| U17 | **A public address for a Kubernetes Service at home** | one subnet of the ISP's block kept free of links. See [Exposing services](../gateway/exposure.md) | the router keeps that subnet itself; netif's own option is planned |
| U18 | **Your own address block** | nothing new: the machine that announces it is an ordinary fabric border | planned, design only |
| U19 | **Mixed Hetzner cluster** | Robot bare-metal machines and Cloud VMs in one Kubernetes cluster. The Hetzner cloud controller gives node metadata and lifecycle only; Cilium keeps routes and LoadBalancer Services | planned |
| U20 | **Mixed on-prem cluster** | bare-metal machines and Proxmox VMs in one Kubernetes cluster, no cloud controller | planned: the parts are proven, the mix has no suite |

## What is proven, per machine

"Open" is what no test shows yet.

| Machine | Part | Proven by | Open |
|---|---|---|---|
| **kamrui-h1** | default: KDE, NetworkManager, Tailscale | `netif-desktop` | Steam itself (cannot run in a VM) |
| | joins unknown Wi-Fi and wired networks, any mode | `netif-wifi`, `netif-desktop`, `netif-hotplug` | |
| | `developer`: fabric leaf with FRR and WireGuard in one mode | `netif-modes` | reaching another cluster's pod and Service IPs from that leaf, in one test |
| | `developer`: Tailscale, Docker, Podman, virtual machines | `netif-registry`, `netif-containers`, `netif-vmhost` | all of them on one machine at once |
| | `kubernetes`: a single-node k3s with Cilium in one mode | `k3s-modes` | that cluster in a ClusterMesh while its machine roams |
| **Steam Deck** | default: NetworkManager, Tailscale, Wi-Fi and wired ad hoc | `netif-desktop`, `netif-wifi` | gamescope and Steam's network settings: one check on the Deck |
| | `developer`: fabric leaf, Tailscale, a dock | `netif-modes`, `netif-registry`, `netif-hotplug` | |
| **euc-hel-0** | RKE2 with Cilium on netif, FRR, static addresses | `rke2-data-plane` | |
| | guests with their own public address and MAC | `netif-vmhost` | a real KubeVirt with Multus guest |
| | a bad change does not lock you out | `netif-guard`, `netif-transaction` | the known gaps of the guard ([Home router](router.md#known-gaps)) |
| **Gaming desktop** | default: KDE, NetworkManager, static LAN | `netif-desktop` | |
| | `developer`: fabric leaf, Tailscale | `netif-modes`, `netif-desktop` | |
| **Home router** | WAN by DHCP with prefix delegation, zones, untrusted WAN | `netif-dhcp` | |
| | the ISP gateway's MAC on the WAN, a VLAN 0 WAN | `gateway-wan` | |
| | NAT, DHCP server, advertisements | `router` (the [router service](../gateway/router.md)) | |
| **Cloud VMs** | DHCP and static addresses, two NICs, NICs by slot, a `/32` lease | `netif-dhcp`, `netif-match`, `netif`, `netif-transaction` | a run on a real cloud |
| **IPv6-only machine** | boot, apply, reboot, the guard over IPv6 | `netif-v6only` | |
| **Any machine** | a hostile host on the LAN gains nothing | `netif-hostile` | the same in a NetworkManager mode |

kamrui-h1's `developer` and `kubernetes` modes use IfState, not
NetworkManager. The fabric's WireGuard links and FRR routes can only be
rendered by IfState. Joining unknown Wi-Fi and wired networks works in
those modes too (`iwctl`, and the hot-plug owner for a dock).

Across all of them:

- **Tailscale** is supported in every mode. NetBird and Cloudflare WARP
  are planned.
- **WireGuard** is `routed-fabric` only. netif has no hand-written
  WireGuard links.
- **Docker and Podman** get one `containers` preset.

## Notes per use case

**Steam Deck and kamrui-h1.** The default mode uses NetworkManager, so
Steam's network settings and the KDE applet work. Developer and kubernetes
modes use IfState, because the fabric needs it. Wi-Fi is iwd's in every
mode ([Wi-Fi](wifi.md)).

**Home router.** Wi-Fi for the house comes from separate access points on
the LAN. The router has no radio, and netif does not do access points.

**VM host.** IfState gives a bridge a generated MAC. A provider that
filters by MAC would then drop the host's own traffic. netif gives the
bridge its uplink's MAC, and leaves ports it did not declare to the
hypervisor. The guest's public address and its provider MAC are set in the
guest and the hypervisor, not in netif.

**Cloud VMs.** Two DHCP NICs are normal. One keeps the default route. The
other sets `defaultRoute.ipv4 = false` and keeps its lease. If the private
network's routes come in the lease, that NIC also sets
`dhcp.classlessRoutes = true`; otherwise declare them in `routes`.

A cloud NIC is found by its slot (`match.path`, for example
`pci-0000:00:03.0`), because its MAC is unknown before the VM exists.
netif does this with a udev rename, not with IfState: for the virtio NICs
most clouds use, IfState only sees a counter (`virtio3`) that changes when
a disk is added.

**Machines behind a gateway.** For netif this is one static default
gateway, often on-link (`gateway.onLink = true`). The machine doing the
NAT runs the [NAT gateway](../gateway/nat-gateway.md) service.
