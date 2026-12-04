# Router and NAT gateway

Two services in this repo. Both are built and tested in VMs. The
contract is `specs/gateway.md`: decisions G1 to G33, what is built, the
options, the test suites and the known gaps. The history of the design
is the old `specs/gateway.md` (git commit `07b4427`).

| Service | What it is | Who uses it |
|---|---|---|
| `router` | The edge of a LAN: DHCP, router advertisements, DNS, the zone firewall, NAT | Any device, with nothing to set up on it |
| `nat-gateway` | IPv4 reach for clan machines that have no IPv4 address | NixOS machines in the clan |

Both sit on top of [netif](../netif/index.md). netif owns the links and
labels each with a zone. These services read the labels and never
declare a link themselves. They share one private library (`lib/gateway`), so NAT, DNS
and the firewall are written once.

They live here, not in the `modules` repo, so that a consumer needs one
flake for all networking.

## Principles

1. **No IPv4-only networks.** They cannot reach IPv6-only machines.
2. **Clan machines use IPv6 only on their network cards** where
   possible. A public IPv4 costs money in the cloud.
3. **Kubernetes stays dual-stack inside.** Applications hard-code IPv4.
4. **A home or office LAN serves any device** with nothing to set up on
   the device. IPv4 stays on offer there.
5. **Systemd runs what you need to reach or repair a cluster.**
   Everything else runs in Kubernetes.
6. **The safest option wins.**
7. **Components with built-in Prometheus metrics are preferred.**

## What is possible

| Question | Answer |
|---|---|
| Can an IPv6-only machine reach IPv4 sites? | Yes, through a gateway that translates (NAT64) |
| Can an IPv4-only machine reach IPv6 sites? | No, not in general. An IPv6 address does not fit in an IPv4 one |
| Can a machine translate for itself? | Half. Reaching IPv4 needs a public IPv4 somewhere, so the last step runs on a gateway |
| Can a home LAN be IPv6-only? | No. A device that only speaks IPv4 needs IPv4 on its own link. "IPv6-mostly" is the ceiling |
| Can a dual-stack cluster run on IPv6-only machines? | Yes. The IPv4 a node needs is a private fabric address, not a card address. Proven by the suites `k3s-clat` and `rke2-clat` |

## Where each network ends up

| Network | Design |
|---|---|
| Home | Dual-stack, split into zones. IPv6-mostly is planned, not built. See [Home and on-prem router](router.md) |
| Cloud | IPv6-only cards, two gateways with a public IPv4 each. See [Cloud NAT gateway](nat-gateway.md) |
| Inside a cluster | Dual-stack, as today |

## Pages

- [Home and on-prem router](router.md): zones, hardware, DNS, IPv6, a
  second WAN.
- [Cloud NAT gateway](nat-gateway.md): IPv6-only machines, translation,
  redundancy.
- [Exposing services](exposure.md): three classes, Headscale, public
  addresses for Kubernetes Services, your own address block, metrics.

## What is built

| Part | Status |
|---|---|
| `nat-gateway`: gateways, clients with a CLAT, failover, rate limits | built, proven in VMs |
| `router`: one WAN, zones, DHCPv4, router advertisements, DNS, NAT, the prefix hook, the service prefix | built, proven in VMs |
| A router or a gateway that is also a Kubernetes node | built, proven in VMs |
| A second WAN | planned; the mechanism runs on a test stand-in only |
| IPv6-mostly, several routers on one site, metrics on the fabric address, an IPv4 port forward, your own address block | planned |
| Our own DNS64 | removed |

## Known gaps

A review on 2026-11-29 found these. Part 2 closed them; what each was
is in `specs/gateway.md` §10.

- A pod on a gateway node reached the translator past the allowlist.
  Closed: the allowlist is also inside the translator's namespace.
- A device in a `fabric` zone could forge a pod's address. Closed on
  the router: a zone host's source must be routed back to its zone.
- The router's SSH was fixed to port 22. Closed: it follows sshd, and
  the build fails when the deploy link does not offer it.
- A client with an undeclared uplink address never moved to another
  gateway. Closed: the beacon answers the client's /64.
- "IPv6-only behind a provider's NAT64" was tested with a stand-in.
  Closed: `provider.pool6`, tested on the service.
