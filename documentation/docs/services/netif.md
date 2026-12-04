# netif

`netif` is the clanService for host network configuration. You declare a
machine's links in the inventory. netif renders them with IfState 2.5.1,
or with NetworkManager in a NetworkManager mode, and applies changes live.

- The concepts are in [Host networking](../netif/index.md).
- The contract is `specs/netif.md`. This page lists the settings as the
  code has them.
- No real machine runs netif yet.

## Shape

- **Multi-instance.** One instance is one network segment: a site LAN, a
  public uplink, an SFP+ group. A machine joins as many instances as it
  has attachments.
- **Multi-link.** In each instance a machine declares one or more logical
  links under `roles.default.machines.<name>.settings.links.<logical>`.
- **Segment defaults.** Settings on `roles.default.settings` are defaults
  for every link of the instance: `mtu`, `nameservers`, `dhcp`, `gateway`,
  `defaultRoute`. A bond or bridge member inherits none
  of them.
- Static addresses and routes live in `inventory.nix`. They are public on
  the deployed machine and are not clan vars.

## Instance settings

| Setting | Default | Meaning |
|---|---|---|
| `links` | `{}` | The machine's links in this segment. |
| `modes` | `[]` | The machine's modes this instance is active in. Empty: all. See [Modes](../netif/modes.md). |
| `endpoint` | null | An explicit address other machines dial. |
| `endpointSources` | `[]` | Other instances whose peer hosts give the endpoint. First match wins. |
| `targetHost` | false | Export this machine's deploy target from this instance. One instance per machine. |
| `targetUser` | `root` | SSH user of the deploy target. |
| `mtu`, `nameservers`, `dhcp.ipv4`, `dhcp.ipv6`, `gateway.ipv4`, `gateway.ipv6`, `defaultRoute.ipv4`, `defaultRoute.ipv6` | none, DHCP off, default route allowed | Segment defaults for the link settings of the same name. |

## Link settings

| Setting | Default | Meaning |
|---|---|---|
| `interface` | null | Kernel name of a NIC. Set exactly one of `interface`, `match.mac`, `match.path` on a physical link. |
| `match.mac` | null | Find the NIC by its permanent MAC. It gets the link's name (15 characters at most). |
| `match.path` | null | Find the NIC by its slot (udev `ID_PATH`), for cloud machines. It gets the link's name. |
| `kind` | derived | `physical`, `vlan`, `bond` or `bridge`. Set `bridge` for a bridge with no members. |
| `vlan.id`, `vlan.parent` | null | A VLAN on another link of the instance. Named `<parent>.<id>`. |
| `bond.members`, `bond.mode` | `[]`, `802.3ad` | A bond over physical links. |
| `bridge.members` | `[]` | A bridge over NICs, VLANs or bonds. |
| `bridge.guestPorts` | false | Other ports on the bridge belong to a hypervisor and are left alone. |
| `mac` | null | The MAC the link shows. On a bridge over one NIC found by `match.mac` it defaults to that NIC's MAC. |
| `static.ipv4`, `static.ipv6` | `[]` | Static addresses with prefix length. |
| `dhcp.ipv4`, `dhcp.ipv6` | segment | DHCP on the link. Not together with static addresses of the same family. |
| `dhcp.classlessRoutes` | false | Install the routes a DHCPv4 lease carries. |
| `dhcp.subnetRoute` | false | Keep the on-link route of the subnet a DHCPv4 lease names. Off: host routes to the lease's server and router only. |
| `dhcp.dns` | null | Use the lease's DNS servers. Null: only when the link owns a default route. |
| `dhcp.prefixDelegation` | off | `enable`, `hint` (56), `assign = [{ instance; link; subnet; length; }]`. See [Home router](../netif/router.md#prefix-delegation). |
| `ra` | false | Accept IPv6 router advertisements. |
| `gateway.ipv4`, `gateway.ipv6` | segment | Default gateway. |
| `gateway.onLink` | false | The gateway is outside the link's subnets (a `/32` on a cloud). |
| `defaultRoute.ipv4`, `defaultRoute.ipv6` | segment (true) | May this link carry the machine's default route. One link per family. |
| `routes` | `[]` | Static routes: `{ destination; gateway; onLink; }`. Always in the main table. |
| `routingPolicy` | off | `table`, `from`, `to`, `priority` (100): the link's default gateway in its own table. Tables 0, 200, 201, 253, 254, 255, 2004, 2005 are reserved. |
| `mtu` | segment | Link MTU. |
| `pathMtu` | null | The largest packet the path really carries, when below the MTU. Tunnels are sized from it. |
| `nameservers` | segment | DNS servers for this link. |
| `zone` | null | A free label (`wan`, `lan`) other services read. |
| `guardRole` | `watched` | How the lockout guard judges the link: `required` (must work after every change), `watched` (what answered before must answer after), `exempt` (not checked, and "online" does not wait for it). The deploy link is always checked and cannot be exempt. |
| `endpoint` | false | Publish the link's static addresses as peer hosts for the fabric. |
| `extraSettings` | `{}` | Extra IfState settings for the link. A key netif already renders fails the build. |

## Machine options

Set in the machine's NixOS configuration.

| Option | Default | Meaning |
|---|---|---|
| `clanServices.netif.guard.enable` | on without a desktop | The lockout guard. |
| `clanServices.netif.guard.timeout` | 45 | Seconds the guard waits. |
| `clanServices.netif.guard.targets` | `[]` | Extra addresses that must answer: `{ address; port; }` (TCP), `{ address; interface; }` (ARP or neighbour discovery), `{ address; }` (ping). A target is watched: one that was down before a change does not block it. With `required = true` it must answer after every change. |
| `clanServices.netif.guard.replaces` | null | The one-shot override for a planned renumbering. |
| `clanServices.netif.routeMetric` | 100 | Metric of netif's default routes. |
| `clanServices.netif.hotplug.interfaces` | `[]` | Name prefixes (`^enx`) of docks and USB adapters. |
| `clanServices.netif.onlineTimeout` | 30 | Seconds "online" waits for DHCP. |
| `clanServices.netif.dhcpBackoffCutoff` | 16 | Longest wait between two DHCPv4 tries. |
| `clanServices.netif.driftInterval` | `1h` | How often the drift watch runs. |
| `clanServices.networking.owners.<name>` | presets | The [ownership registry](../netif/ownership.md). |

## What runs on the machine

In an IfState mode:

| Unit or command | Does |
|---|---|
| `ifstate.service` | The network transaction, `netif-apply`: apply, DHCP, DNS, check, keep or roll back. Runs at boot and at the end of every deploy. See [Home router](../netif/router.md#the-network-step-of-a-deploy). |
| `netif-dhcpcd@<link>.service` | One dhcpcd per DHCP link, sandboxed, restarted after a crash. A deploy restarts it only when its own file changed. Its restart never re-runs the apply. |
| `netif-hotplug@<link>.service` | dhcpcd on a plugged-in dock. |
| `netif-dns.service` | Sets each link's DNS in systemd-resolved: the link's `nameservers` plus what its leases bring. |
| `netif-online.service` | "Online" means the DHCP links that are not exempt have an address. Gives up with a warning after 30 seconds. |
| `netif-guard-retry.timer` | Every two minutes: try an unproven network again once the outage is over, and recover a step that was killed. |
| `netif-drift.timer` | Every hour: fails `netif-drift.service` when something else changed the network. Never applies. |
| `netif-guard status\|retry\|force` | The guard's state and controls. |
| `netif-status [--json]` | Every link with its live state, the guard's verdict, default routes, the owner of every kernel link. |
| `netif-preview [system]` | What an apply would change, without applying. Exit 0 nothing, 2 changes. |

In a NetworkManager mode netif writes one NetworkManager profile per plain
wired link and none of the units above.

## Checks across instances

The build fails when:

- two instances claim the same interface;
- more than one link may carry the IPv4 default, or the IPv6 default
  (a DHCPv4 link, a static gateway, or an `ra` link without a static IPv6
  gateway each count);
- two instances use the same policy table or rule priority;
- two instances set `targetHost`;
- a delegated prefix goes to a link that does not exist, to the
  delegating link itself, or to one link from two sides;
- the deploy target is a fabric or tunnel address.

DNS is per link, so instances cannot conflict over it. `routed-fabric`
owns fabric policy routing; netif never renders fabric rules.

## Exports and consumers

| Export | Content |
|---|---|
| `peer` | `user` and `hosts`: the endpoint first, then each `endpoint = true` link's first static IPv4 and IPv6 address. |
| `netif` (schema version 1) | Per machine: `endpoint`, the smallest `mtu` and `pathMtu`. Per link: `kind`, `interface`, `mtu`, `pathMtu`, `addresses`, `dhcp4`, `dhcp6`, `ra`, `gateway4`, `gateway6`, `gatewayInMain`, `defaultRoute`, `zone`, `trusted`, `nameservers`, `routes`, `prefixDelegation`, `endpoint`. |
| `networking` | Priority 1100: the direct underlay is tried before VPN overlays. |

- `routed-fabric` dials the peer hosts and sizes its tunnels from
  `pathMtu`, then `mtu`.
- `nat-gateway`, `k3s` and `rke2` read the `netif` export.
- The same facts are in `clan.networkFacts.netif.<instance>` on the
  machine ([Network diagrams](../architecture/network-diagrams.md)).
- Other modules on the machine read
  `clanServices.netif.zones.<zone>`,
  `clanServices.networking.links.<instance>.<link>` and
  `clanServices.netif.links.<interface>`.
- A delegated prefix is never exported. It is in
  `/run/netif/pd/<interface>` on the running machine.

A link with `ra = true` uses `accept_ra = 2` on a machine that forwards
(spines, routers, k3s and rke2 nodes), so its advertised default route
survives forwarding. Every WireGuard listen port and
`clanServices.networking.reservedPorts` are kept out of the ephemeral port
range.

## Inventory example

Segment defaults with per-machine NIC names, plus a router that joins two
instances with one default route across the whole machine:

```nix
inventory.instances = {
  home-net = {
    module.input = "clanServices";
    module.name = "netif";
    roles.default.settings = {              # segment defaults
      dhcp.ipv4 = true;
      mtu = 1500;
    };
    roles.default.machines = {
      kamrui-h1.settings.links.dock.interface = "enp4s0"; # Wi-Fi is iwd's
      nas.settings.links.eth.interface = "enp3s0";
    };
  };

  uplink-a = {
    module.input = "clanServices";
    module.name = "netif";
    roles.default.machines.edge-1.settings = {
      targetHost = true;
      links.sfp0 = {
        interface = "enp1s0f0np0";
        static.ipv4 = [ "203.0.113.2/30" ];
        gateway.ipv4 = "203.0.113.1";        # the machine's one default route
        endpoint = true;                     # exported to routed-fabric
      };
    };
  };
  uplink-b = {
    module.input = "clanServices";
    module.name = "netif";
    roles.default.machines.edge-1.settings.links.sfp1 = {
      interface = "enp1s0f1np1";
      static.ipv4 = [ "198.51.100.2/30" ];   # no gateway: one default per family
    };
  };
};
```

A second instance may add static routes without another default route:
`routes = [ { destination = "192.0.2.0/24"; gateway = "198.51.100.1"; } ];`
instead of `gateway.ipv4`.

## Tests

`netif`, `netif-dhcp`, `netif-transaction`, `netif-guard`, `netif-hostile`,
`netif-hotplug`, `netif-match`, `netif-registry`, `netif-containers`,
`netif-vmhost`, `netif-modes`, `netif-wifi`, `netif-desktop`,
`netif-v6only`. What each proves: `specs/netif.md` §9.
