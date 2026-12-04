# Home router

The router has four SFP+ ports on a PCIe card and one 10G RJ45 port. One
port is the WAN. It does NAT, hands out DHCP and IPv6 addresses to the
house, and runs headless. It is also the fleet's edge.

Wi-Fi for the house comes from separate access points on the LAN. The
router has no radio.

## Who owns what

| Owner | Objects | Declared in |
|---|---|---|
| netif (IfState) | the five ports, found by permanent MAC; VLANs; LAN addresses; static routes | inventory |
| dhcpcd, in netif's unit `netif-dhcpcd@wan` | the WAN DHCPv4 lease; DHCPv6 prefix delegation; the delegated `/64`s on LAN links | inventory (netif link settings) |
| nftables | NAT and the zone firewall | the `router` service |
| kea | the DHCP server for the house | the `router` service |
| CoreRAD | router advertisements | the `router` service |
| CoreDNS | DNS for the house | the `router` service |

The `router` service is in this repo. Its design is on
[Router and NAT gateway](../gateway/index.md).

Two rules follow:

- **Declare every NIC.** IfState sets undeclared NICs down, so every port
  is declared, even unused ones.
- **Nothing configures the links but IfState and dhcpcd.** kea, CoreRAD
  and nftables only read them.

## Ports by MAC

Each port is declared with `match.mac` and a short logical name (`wan`,
`lan1`, …). IfState finds the NIC by its permanent MAC and renames it, so
a kernel or driver change cannot swap ports. If a declared port is
missing, `ifstate.service` fails and the journal names it. The other links
still get their addresses, DHCP and DNS (tests `netif-match`,
`netif-transaction`).

`mac` on the WAN link changes the address the port shows on the wire, for
a WAN port that stands in for the ISP's gateway. `match.mac` still finds
the NIC by its real address. An ISP that wants VLAN 0 frames gets a VLAN
link with `vlan.id = 0` on the WAN port; it needs `mac` too (test
`gateway-wan`).

## Prefix delegation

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
links.wan.ra = true; # DHCPv6 carries no router: the default comes from advertisements
```

The delegated prefix only exists at runtime. netif publishes that a link
gets a delegation, never the prefix itself. The live prefix is in a file,
`/run/netif/pd/<interface>`:

| File | Means |
|---|---|
| absent | no delegation in this boot yet |
| empty | the delegation is lost |
| lines | the prefixes the ISP prefers now, sorted, one per line |

The file changes only when the prefixes change, so the `router` service
watches it. It is never removed while the machine runs.

dhcpcd only handles leases and delegations. Router advertisements are the
kernel's, set per link by IfState. Test: `netif-dhcp`.

## Zones

Each link can carry a `zone` label (`wan`, `lan`, `mgmt`). netif does not
interpret it. It publishes read-only options, and the `router` service
uses those:

- `clanServices.netif.zones.<zone>`: the interface names of every link
  with that zone, for example `zones.wan = ["wan"]`;
- `clanServices.networking.links.<instance>.<link>`: one link's Linux
  name, kind and zone;
- `clanServices.netif.links.<interface>`: every resolved fact of a link.

## The network step of a deploy

The router is headless, and a bad network change cuts the only way in.
One program, `netif-apply`, is the whole network step of a deploy. It runs
as `ifstate.service` and does, in this order:

1. ask every path of the running network once: what answers now?
2. apply the new network configuration with IfState;
3. start the DHCP clients whose file changed (the others keep running);
4. write DNS;
5. check what netif declared (below);
6. keep the new configuration, or go back to the last one that passed.

The check is on by default on a machine without a desktop
(`clanServices.netif.guard.enable`). It waits up to 45 seconds
(`guard.timeout`).

### What is checked

Every path is judged on its own: a static address, a gateway (it must
answer ARP or neighbour discovery, so a gateway that ignores ping still
passes), a default route, the DHCP default of a second WAN in its own
table, an address in `guard.targets`. How strictly depends on the link's
role:

| Role | Which link | The rule |
|---|---|---|
| deploy | the link that holds the machine's deploy address (`targetHost`); if that is a name, every link with a default route | must work after every change. Always. |
| `guardRole = "required"` | a link you name | must work after every change. |
| watched (the default) | every other link, and every target | what answered before the change must answer after it. What was already down does not block the change. |
| `guardRole = "exempt"` | a roaming link | not checked. The deploy link cannot be exempt. |

**A new configuration must prove itself.** If it fails the check, the last
good configuration is applied again:

- it passes: the new one is marked bad and is not tried again, also not at
  the next boot, until you deploy a changed one or run `netif-guard retry`;
- it fails too (an outage outside the machine): the machine **stays on the
  last good configuration**. It never goes back to the failed new one. A
  timer tries the new one again when the outage is over.

The network is rolled back as a whole: IfState's configuration, the DHCP
clients and the links' static DNS servers. The NixOS generation and the
firewall stay those of the new deploy.

### What the deploy tells you

| Verdict (`netif-guard status`) | Deploy | The machine is on | Meaning |
|---|---|---|---|
| `committed` | ok | the new network | everything answered |
| `committed-unproven` | ok | the new network | the override below was used |
| `unchanged-unproven` | ok | the same network | nothing changed in the network and something outside does not answer; a timer checks again |
| `unclean` | fails | the new network | everything answered, but the apply had an error (a missing NIC, a lost guest port) |
| `unverified` | fails | the new network | the check failed and there is nothing else to go back to (first boot) |
| `rolled-back` | fails | the last good network | the new one failed, the old one works; the new one is marked bad |
| `rolled-back-unclean` | fails | the last good network | as above; the apply of the old one had an error, and it answers |
| `still-rolled-back` | fails | the last good network | this configuration is marked bad and was not tried |
| `undecided` | fails | the last good network | both failed: an outage outside the machine; a timer tries again |
| `interrupted-rolled-back` | fails | the last good network | the step was stopped or timed out half-way |
| `interrupted` | fails | the new network | stopped half-way with nothing to go back to |
| `pending` | – | the new network, unproven | a step is running, or it was killed; the timer recovers it |
| `rollback-failed` | fails | unknown, read the journal | the last good network could not be applied and does not answer |

A failed deploy exits 4. It means "not proven", not always "broken".

### Outages and interruptions

- **A deploy that changes nothing in the network never fails because of
  the network.** During an outage it ends `unchanged-unproven` and the
  deploy succeeds.
- A real network change during an outage of the deploy link is refused
  (`undecided`): the machine cannot tell a bad change from a dead
  gateway. Nothing is lost, and nobody has to repeat the deploy:
  `netif-guard-retry.timer` looks every two minutes and tries the new
  network again once the old one answers.
- A step that is stopped, times out or is killed ends on the last good
  network. A stop rolls back at once. After a kill or a power loss the
  next run (the timer, or the boot) puts the last good network back
  first.
- A guard target that is down before a change does not block it. One
  that worked before and not after does. Pick targets that are as
  available as the gateway.

The check proves that the machine can reach out, not that every path
works.

### A planned renumbering

A move to a network where the old one can never work again (a new uplink,
new addresses) would be refused, because the last good network fails too.
For that one deploy, set

```nix
clanServices.netif.guard.replaces = "/nix/store/…-netif-bundle";
```

to the `good` line of `netif-guard status`. When the new network fails and
the old one fails too, the new one is kept "without proof". While the old
network still answers, the override does nothing. It works once, warns
while it is set, and should be removed in the next change.

### Commands

- `netif-guard status`: the mode, this generation's bundle, the active,
  last good and bad bundles, and the last verdict;
- `netif-guard retry`: try a bundle marked bad again;
- `netif-guard force`: apply without the check (for a console session).

Tests: `netif-guard`, `netif-transaction`, and the check
`netif-guard-logic` for every row of the table above.

### Limits

- The check looks outwards. A firewall rule that closes inbound SSH is not
  seen. A build check catches the usual case: the deploy link's NixOS
  firewall must let an sshd port in.
- A neighbour that answers ARP for the gateway's address fools a layer-2
  check. A TCP target with `required = true` (for example the deploy
  machine's SSH port) is not fooled: it must answer after every change.
  The price: no network change passes while that target is down.
- A first boot has nothing to roll back to: the check only fails loudly.

### Known gaps

The gaps the review of 2026-11-29 found in this step (NETIF-1 to NETIF-7,
NETIF-10, NETIF-11) are closed. What they were: `specs/netif.md` §11.

| Id | What happens today |
|---|---|
| NETIF-9 | A machine whose apply is never clean (a NIC that is always missing) never records a new last good network. |
| X-2 | The build check for sshd reads only the NixOS firewall. The `router` service has its own input table: open SSH there with `zone.ssh` or `wanPorts`. |
