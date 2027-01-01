# clanServices: use cases, fleet shape and words

The owner's use cases (2026-11-30, brought to the tailnet with D300).
Every clause of `specs/data-plane-contract.md` serves one of them. A
feature that serves none is a candidate to delete. Status words are those
of the contract §1.

## 1. The goal

A data plane contract that is safe, stable, efficient and usable, and
that can be enforced:

- One network between the clan's machines: its tailnet (D264, D300).
- Cilium native routing over it. No tunnel of Cilium's own.
- FRR on the nodes and entries of a cluster. BGP carries the pods' routes
  and the public addresses.
- Public addresses reach a cluster through an `entry` (`edge`); a public
  pool is no inside space (DP-K29).
- IfState renders static networking. NetworkManager only in modes that
  need a desktop's ad hoc networking.
- NixOS specialisations (modes) change what a machine is, by reboot.

"Efficient" is the owner's meaning of "performant": packets take the
shortest path the design allows, nothing loops, and nothing adds
avoidable CPU or delay. It is not a raw throughput number.

## 2. Words

| Word | Meaning |
| --- | --- |
| Underlay | The links a machine has under the tailnet: provider network, LAN, Wi-Fi. |
| Tailnet | The one network between the clan's machines, run by its own Headscale. |
| Entry | A machine that takes a cluster's public addresses in and spreads them over the nodes (`specs/tailnet-services.md` §6). |
| Entry machine | A machine that takes public traffic for an `ingress` instance: Traefik as a host service (`specs/ingress.md`, D182). |
| Floating address | A public address a provider can move between machines by an API call. The `floating-ip` service does that. |
| Mode | A NixOS specialisation of a machine. Changed by reboot only. |
| Zone | A segment behind a router (trusted, IoT, guest). Default deny between zones. |
| Dual-stack | Every machine has an IPv4 and an IPv6 address, the home network too (D149). |
| Sender truth | A packet's source address proves which machine sent it. |
| Efficient | See §1. |

## 3. Use cases

| Id | Use case | Machine classes (`specs/netif.md` §2) | Evidence today | Open |
| --- | --- | --- | --- | --- |
| UC1 | A cluster of cloud VMs and bare-metal machines, dual-stack (D149). Public addresses arrive on an entry and spread over the nodes with a ready backend. | U4, U5, U6, U19 | `<distro>-tailnet-ha`, `-tailnet-hostile`, `-tailnet-entry-node`, `k3s-tailnet-floating-ip` | A bare-metal machine in a suite |
| UC2 | A home router that replaces the ISP box, serves segmented zones over VLANs to switches and access points, and may be a Kubernetes node. | U3, U8, U9, U17, U20 | `router`, `gateway-wan` (MAC override, VLAN 0), `netif-dhcp` (prefix delegation) | The router as a node: its suite went with the fabric. A LAN peer for Service addresses (option B of `specs/tailnet.md`) |
| UC3 | Personal devices that reach the clan from networks never seen before. | U1, U2, U12 | `headscale`, `headscale-policy`, `netif-modes`, `netif-hotplug` | none |
| UC4 | A Steam Deck: default mode gamescope (Jovian, NetworkManager); `developer` mode with the normal kernel. | U1 | `netif-modes` (Wi-Fi too), `netif-desktop` | Jovian and gamescope cannot run in a VM |
| UC5 | Developer machines with KDE: a gaming default mode, a `developer` mode, a `kubernetes` mode (single-node cluster). | U2, U10, U12 | `netif-modes`, `k3s-modes` | none |
| UC6 | Clan machines outside Kubernetes that serve it: Prometheus, Grafana, Headscale as systemd services. They scrape node ports; pods push to them. No host scrapes a pod (owner 2026-12-05). | U4, U6 | `monitoring-tailnet`, `headscale` | none |

## 4. Decided by the owner, and standing

- Outside-facing Services use `externalTrafficPolicy: Local`.
- A floating address is moved by its own clanService, `floating-ip`. It is
  not part of the kube services.
- Names are day-2: external-dns writes records. Machines resolve through
  MagicDNS, their gateway or a public resolver. No member DNS (D22).
- Modes change by reboot. A live switch into another mode stays refused.
- Wi-Fi access points are separate devices on VLANs. The router is not
  an access point.
- No cloud controller. Cloud CSI drivers are day-2 (contract §6.1).
- Cilium, its BGP and LB-IPAM objects and the guards are always Nix-owned,
  applied by the `clusterInit` server; GitOps owns the day-2 products
  (R23, D43).

## 5. The T decisions

Other files cite them by number. Those that only shaped the fabric (T1 to
T6, T8, T11, T17 to T19, T22, T23) ended with it (D300). Git keeps the
texts.

| # | Topic | Decision |
| --- | --- | --- |
| T7 | Home IPv4 ingress | IPv6 and Cloudflare first. No port forwards. |
| T9 | "Kubernetes off" mode | Dropped: not needed, adds complexity. |
| T10 | Scrape allowance (UC6) | A typed list of source machine and ports, rendered into the firewall matrix. |
| T12 | Dual WAN | Not now. Needed later for an office with two carriers: G16 and G17 stay `planned`. |
| T13 | Steam Deck `developer` mode | IfState with iwd. |
| T14 | Load balancer addresses | LB-IPAM pools only. Node IPAM let two Services own one address and port; LB-IPAM refuses a second owner. Private is the default (D10). Public is opt-in: a Service carries the label of one public pool. |
| T15 | Public addresses | Addresses that arrive on an `entry`. A node's own address is no pool (an eval assertion refuses it): a Service there would take SSH and the kubelet past the node firewall. |
| T16 | Admission rules for public Services | (1) `externalTrafficPolicy: Local`; (2) a requested address lies in the named pool; (3) a Service in a public pool may take any source range. |
| T20 | Guests on the home LAN | A router zone of their own; each Service opts in by naming that zone in its source ranges, and its backends carry `clan.lol/outside=allow`. Split DNS: the router's `dns.records`. |
| T21 | OpenWrt | A dumb access point in bridge mode behind the clan router. Nothing to build. |
| T24 | Floating mover | Its own clanService, `floating-ip`: one tested decider and a pluggable provider program. |
| T25 | Public design | A public address spreads from the machine it arrives on over every node with a ready backend, client address kept. First built as borders and backends; today the `entry` (D274). |

## 6. Not in this repo

- Cloud CSI drivers. Cloudflare tunnels, external-dns.
- A NetBird or Pangolin service.
