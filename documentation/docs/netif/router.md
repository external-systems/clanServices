# Home router

The router has four SFP+ ports on a PCIe card and one 10G RJ45 port. One
port is the WAN, through an XGS-PON stick. It does NAT, hands out DHCP and
IPv6 addresses to the house, and runs headless. It is also the fleet's
edge: FRR sends traffic for pod and Service IPs to the Kubernetes nodes
behind it over several equal paths.

Wi-Fi for the house comes from separate access points on the LAN. The
router has no radio.

## Who owns what

| Owner | Objects | Lives in |
|---|---|---|
| netif (IfState) | the five ports, found by permanent MAC; VLANs and bridges; LAN addresses; forwarding sysctls; static routes | inventory |
| dhcpcd, started by a netif hook | WAN DHCPv4 lease; DHCPv6 prefix delegation; the delegated `/64`s on LAN links | inventory (netif link settings) |
| nftables | NAT and the zone firewall | the `router` service |
| kea | the DHCP server for the house | the `router` service |
| corerad | router advertisements | the `router` service |
| CoreDNS | DNS for the house, with a blocklist | the `router` service |
| pppd | PPPoE, only if the ISP needs it | the `router` service |

netif publishes each link's Linux name and a zone (`wan`, `lan`, `mgmt`) as
read-only NixOS options. The `router` service uses those names and
never reads the inventory.

Since 2026-11-20 the router's services are planned as a clanService in
this repo, not in the `modules` repo, so a consumer needs one flake. The
design (zones, DNS, IPv6, a backup WAN) is on
[Router and NAT gateway](../gateway/index.md).

## What the probe showed

A router VM ran IfState with a dhcpcd hook on the WAN, nftables NAT, kea and
radvd, behind a simulated ISP that delegates a `/56`. The router:

- got its WAN lease and a delegated `/60`;
- put a `/64` on the LAN;
- served a LAN client DHCPv4 and SLAAC, and NATed the client to the ISP.

Rerunning IfState afterwards changed nothing: dhcpcd kept running, and the
delegated addresses and their routes stayed.

Two rules follow:
- **Declare every NIC.** IfState sets undeclared NICs down, so every port
  must be declared, even unused ones.
- **Nothing configures LAN links but IfState and dhcpcd.** Kea, radvd and
  nftables only read them.

## Ports by MAC

Each SFP+ port is declared with `match.mac` and a short logical name
(`wan`, `lan1`, …). IfState finds the NIC by its permanent MAC and renames
it, so a kernel or driver change cannot swap ports. If a declared port is
missing, `ifstate.service` fails and the journal names it
(`netif-match` suite).

## Prefix delegation (planned, P3b)

The WAN link asks for a prefix and hands `/64`s to LAN links, which may
sit in another netif instance:

```nix
links.wan.dhcp = {
  ipv4 = true;
  ipv6 = true;
  prefixDelegation = {
    enable = true;
    hint = 56;
    assign = [
      { instance = "lan"; link = "lan1"; subnet = 0; }
      { instance = "lan"; link = "lan2"; subnet = 1; }
    ];
  };
};
```

The delegated prefix only exists at runtime. netif publishes that a
link gets a delegation, never the prefix itself; the router module reads
the live prefix from the LAN link.

dhcpcd only handles leases and delegations here. The kernel's router
advertisement handling stays with IfState. A netif unit puts each link's
DNS servers into systemd-resolved.

A probe on 2026-11-16 confirmed that dhcpcd still gets a DHCPv6 address
and a delegated prefix when it is told to ignore router advertisements.

A second probe that day found a weakness that matters for a WAN port:
after the link lost and regained carrier, dhcpcd 10.3.2 did not get both
its DHCPv4 and its DHCPv6 lease back. It is a bug in dhcpcd, fixed
upstream. Our pkgs repo builds the upstream release that has the fix
(10.5.2, as `dhcpcd_latest`), and with it every flap recovered
([Plan and evidence](plan.md)).

## Zones (built 2026-11-17)

Each link can carry a `zone` label (`wan`, `lan`, `mgmt`). netif does not
interpret it. It publishes two read-only options, and the router module
uses those:

- `clanServices.netif.zones.<zone>`: the interface names of every link
  with that zone, for example `zones.wan = ["enp1s0f0np0"]`;
- `clanServices.networking.links.<instance>.<link>`: one link's Linux
  name, kind and zone.

## Lockout guard

The router is headless and remote changes are risky. Since round 71
(2026-11-28) one program, `netif-apply`, is the whole network step of
a deploy. It runs as `ifstate.service` and does, in this order:

1. apply the new network configuration with IfState;
2. start the DHCP clients whose file changed (the others keep running);
3. write DNS;
4. check what netif declared on the links you marked `required`: the
   static addresses, the addresses in `guard.targets`, and at least one
   way out per family (a gateway that answers ARP or neighbour
   discovery, so a gateway that ignores ping still passes; the default
   route; a DHCP lease, on a link that does not carry the default);
5. keep the new configuration, or go back to the last one that passed.

**A new configuration must prove itself.** If it fails the check, the
last good configuration is applied again:

- it passes: the new one is marked bad and is not tried again, also
  not at the next boot, until you deploy a changed one or run
  `netif-guard retry`;
- it fails too (an outage outside the machine): the machine **stays on
  the last good configuration**. It never goes back to the failed new
  one. Deploy again, or run `systemctl restart ifstate.service`, when
  the outage is over.

### Every deploy re-proves the network

`ifstate.service` runs at the end of every deploy, also one that
changed nothing in the network, and the deploy waits for its verdict.
So:

- **a deploy during an outage fails** (`switch-to-configuration` exits
  4, and `clan machines update` reports a failure), even when it did
  not touch the network. Nothing is changed then;
- a good deploy during an outage is refused and must be repeated after
  the outage;
- a guard target that is down for its own reasons blocks every network
  change. Pick targets that are as available as the gateway.

The check proves that the machine can reach out, not that every path
works (round 73). A router with two WANs and one of them dead still
deploys: the other WAN is a way out. With both dead the deploy fails
and the verdict names every path it tried. A link with
`required = false` is not checked at all.

A failed deploy here means "not proven", not always "broken": read
`netif-guard status`.

### A planned renumbering

A move to a network where the old one can never work again (a new
uplink, new addresses) would be refused, because the last good network
fails too. For that one deploy, set

```nix
clanServices.netif.guard.replaces = "/nix/store/…-netif-bundle";
```

to the `good` line of `netif-guard status`. When the new network fails
and the old one fails too, the new one is kept "without proof". While
the old network still answers, the override does nothing. It works
once, warns while it is set, and should be removed in the next change.

### Commands

- `netif-guard status`: the mode, this generation's bundle, the active,
  last good and bad bundles, and the last verdict;
- `netif-guard retry`: try a bundle marked bad again;
- `netif-guard force`: apply without the check (for a console session).

### Limits

- The check looks outwards. A firewall rule that closes inbound SSH is
  not seen (an evaluation check catches the usual case).
- A neighbour that answers ARP for the gateway's address fools a
  layer-2 check. A TCP target (for example the deploy machine's SSH
  port) does not get fooled.
- A first boot has nothing to roll back to: the check only fails
  loudly.

## Done since

- the `router` service ([design](../gateway/router.md)), with its RA
  daemon CoreRAD (never radvd; radvd is only a test fixture);
- a MAC override on the WAN port, so it can stand in for the ISP's
  gateway, and a check of VLAN 0 on the WAN (`gateway-wan`);
- the `router` suite with a prefix change and a reboot. It replaces
  the planned `netif-router` suite.

These were phase P5 of the [plan](plan.md).
