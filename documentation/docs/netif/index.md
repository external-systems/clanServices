# Host networking with netif

`netif` is how every machine gets its network configuration: a router with
five ports, a cloud server, a Steam Deck in gamescope mode. You declare
links, addresses and routes once in `inventory.nix`. netif renders them for
the network manager of the mode the machine is booted in.

These pages are the human version of the netif contract. The agent
edition, with the numbered decisions `N1`–`N53`, is
[`specs/netif.md`](https://github.com/external-systems/clanServices/blob/main/specs/netif.md).

## The model

| Piece | Role |
|---|---|
| `netif` | The only network contract in the inventory, for every machine and mode. |
| IfState 2.5.1 | Renders the network on routers, servers, and developer and kubernetes modes. |
| NetworkManager | Renders plain wired links in desktop and gaming modes. Never runs beside IfState. |
| iwd | Owns Wi-Fi in every mode. |
| Ownership registry | Keeps IfState and NetworkManager away from what other software owns: Tailscale, iwd, Cilium, containers. |
| Modes | NixOS specialisations. You switch by rebooting and picking an entry in the boot menu. |
| `modes` service | Names each machine's modes and the network manager of each. |
| Network transaction | One program, `netif-apply`, is the whole network step of a deploy: apply, DHCP, DNS, check, keep or roll back. |

netif owns links and how they are addressed, routed, resolved and
trusted. It does not do NAT, tunnels, Wi-Fi or cluster networking: see
[What netif is responsible for](responsibility.md).

## Status

- Everything on these pages is built and runs in VM tests, unless a line
  says "planned" or "known gap".
- No real machine runs netif yet. There are no consumers outside this repo.
- The contract lists 13 known gaps from the review of 2026-11-29
  (`specs/netif.md` §11). The ones you can feel are on
  [Home router](router.md#known-gaps).

## Defaults worth knowing

- **Firewall.** No link is trusted, and no option makes one trusted.
  Services open their own ports, by source.
- **DNS.** Each link's nameservers go to that link in systemd-resolved.
  netif writes no global list.
- **Default routes.** netif's default route has metric 100, a dock 200,
  Wi-Fi 300 or more. A cable wins and Wi-Fi stays as a fallback.
- **One default per family.** One netif link per machine may own the IPv4
  default and one the IPv6 default. A second link sets
  `defaultRoute.ipv4 = false` and keeps its lease.
- **Router advertisements.** Off unless a link says `ra = true`. Such a
  link takes prefixes and addresses. It takes the default router only when
  it may own the IPv6 default and has no static IPv6 gateway. No link takes
  a route, an MTU or a low hop limit from an advertisement. A DHCPv6 link
  that owns the IPv6 default needs `ra = true`: DHCPv6 carries no router.
- **DHCP.** A lease sets an address and, on the link that owns the
  default route, the router. The mask of a lease is no route: the link
  keeps host routes to the lease's server and router only, unless
  `dhcp.subnetRoute = true`. The lease's routes only with
  `dhcp.classlessRoutes = true`. Never its MTU. Its DNS servers only on a
  link that owns a default route or says `dhcp.dns = true`.
- **Spoofed sources.** In an IfState mode a packet is dropped when its
  answer would leave by another link (a strict reverse-path filter). A
  neighbour on one link cannot speak with an address of another link.
  The kube services and the router set their own filter.
- **Redirects and source routes.** No link takes or sends an ICMP redirect
  or accepts a source-routed packet, in every mode, also links netif does
  not declare.
- **ARP.** A declared link answers an ARP question only for its own
  addresses. A host on one LAN cannot map the machine's other addresses.
- **Build checks.** The build fails when a gateway lies outside its link's
  subnets, a static address is a network or broadcast address, two
  instances name the deploy target, or the deploy link's firewall lets no
  sshd port in. It warns when the guard has nothing to test or the
  firewall is off.
- **No lockout.** On a headless machine a new network configuration must
  prove itself, or the last good one is applied again. A deploy that
  changes nothing in the network never fails because of the network.
  See [Home router](router.md#the-network-step-of-a-deploy).

The test suite `netif-hostile` attacks a netif machine to prove the
hostile-network defaults. It runs in an IfState mode. A NetworkManager
mode applies the same DHCP and advertisement rules as connection
settings ([Modes](modes.md)).

## Pages

- [What netif is responsible for](responsibility.md): what it owns, what
  it never owns, where a change goes.
- [Use cases](use-cases.md): every machine class, what it needs, which
  test proves it.
- [Modes and reboots](modes.md): gaming, developer and kubernetes modes,
  and how to deploy to a machine with modes.
- [Wi-Fi](wifi.md): iwd in every mode, cafés and other people's homes.
- [Ownership and VPNs](ownership.md): what IfState deletes unless told not
  to, containers, VM guests, Tailscale.
- [Home router](router.md): the router's links, prefix delegation, zones,
  and the network step of a deploy.
- [Glossary](glossary.md): the words these pages use.
- [netif service reference](../services/netif.md): settings, exports,
  units and commands.
