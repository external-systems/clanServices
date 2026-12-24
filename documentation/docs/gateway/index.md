# Router

One service in this repo, built and tested in VMs. The contract is
`specs/gateway.md`: its decisions, what is built, the options, the test
suites and the known gaps. The history of the design is the old
`specs/gateway.md` (git commit `07b4427`).

| Service | What it is | Who uses it |
|---|---|---|
| `router` | The edge of a LAN: DHCP, router advertisements, DNS, the zone firewall, NAT | Any device, with nothing to set up on it |

It sits on top of [netif](../netif/index.md). netif owns the links and
labels each with a zone. The service reads the labels and never
declares a link itself. Its mechanism is one private library
(`lib/gateway`).

It lives here, not in the `modules` repo, so that a consumer needs one
flake for all networking.

## Principles

1. **Every machine is dual-stack.** It has an IPv4 and an IPv6 address,
   the home network too. Nothing translates between the families.
2. **Kubernetes is dual-stack inside.** Applications hard-code IPv4.
3. **A home or office LAN serves any device** with nothing to set up on
   the device.
4. **Systemd runs what you need to reach or repair a cluster.**
   Everything else runs in Kubernetes.
5. **The safest option wins.**
6. **Components with built-in Prometheus metrics are preferred.**

## Where each network ends up

| Network | Design |
|---|---|
| Home | Dual-stack, split into zones. See [Home and on-prem router](router.md) |
| Cloud | Dual-stack: every machine has a public IPv4 and a public IPv6 address |
| Inside a cluster | Dual-stack, as today |

## Pages

- [Home and on-prem router](router.md): zones, hardware, DNS, IPv6, a
  second WAN.
- [Exposing services](exposure.md): three classes, Headscale, public
  addresses for Kubernetes Services, your own address block, metrics.

## What is built

| Part | Status |
|---|---|
| `router`: one WAN, zones, DHCPv4, router advertisements, DNS, NAT, the prefix hook, the service prefix | built, proven in VMs |
| A router that is also a Kubernetes node | built, proven in VMs |
| A second WAN | planned; the mechanism runs on a test stand-in only |
| Several routers on one site, an IPv4 port forward, your own address block | planned |

## Known gaps

A review on 2026-11-29 found these. Part 2 closed them; what each was
is in `specs/gateway.md` §10.

- A device in a `fabric` zone could forge a pod's address. Closed on
  the router: a zone host's source must be routed back to its zone.
- The router's SSH was fixed to port 22. Closed: it follows sshd, and
  the build fails when the deploy link does not offer it.
