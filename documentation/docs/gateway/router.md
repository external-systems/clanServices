# Home and on-prem router

**Built and proven in VMs, with one WAN.** The `router` service turns
a NixOS machine with several network ports into the edge of a LAN. The
ports, their names, their addresses and the WAN lease are netif's
([Home router](../netif/router.md)); the router reads them and never
repeats them.

```nix
inventory.instances.edge = {
  module.name = "router";
  module.input = "clanServices";
  roles.router.machines.router.settings = {
    zones = {
      dev.allowTo = ["servers" "mgmt"];
      servers = {};
      home.allowTo = ["iot"];
      iot = {};
      guest = {};
      mgmt.internet = false;
    };
    domain = "home.arpa";
  };
};
```

Each zone name is a netif zone label. From netif the router takes:

- the zone's links;
- its own address in the zone (the first IPv4 and IPv6 address of the
  zone's link): the gateway, the DHCP router and the zone's resolver;
- the zone's /64 of the delegated prefix (netif's
  `prefixDelegation.assign`).

DHCP hands out the upper half of the zone's IPv4 subnet. SSH to the
router is open from every zone (`ssh = false` closes it for a zone), on
the ports your sshd really listens on (`services.openssh.ports`).

The router cannot lock out its own deploys. The link that holds the
machine's deploy address must offer sshd, or the build fails. If the
deploy address is a name or comes from DHCP, the build cannot find the
link: say it with `deployZone` (a zone, the WAN zone, or `"unzoned"`
for a VPN or a fabric).
Proof: the suite `router` runs the service: leases, advertisements,
NAT, default deny, the resolver, the service prefix and every case of
a prefix change. Its last phases, on the same boot, put a hostile
ISP, an intruder in a zone and a host of another zone beside the
router: scans, zone crossing, forged sources and a rogue router
advertisement on a LAN link. Each refusal is judged on the router's own
counters where it has one, and each attack has a control that proves
it ran: the same scan finds the declared WAN port and the service
pinhole; the intruder's own sources reach the ISP on the same path; the
rogue advertisement is captured on the router's link and a LAN
neighbour takes its prefix, while the router's routes (also those it
learned from advertisements) and addresses stay the same. The
router's own advertisements come from CoreRAD; radvd is only the
attacker's tool in the test.

## A router that is also a Kubernetes node

Your home box is both. The service is built for it.

- **The router judges its own links only.** A router link is the WAN
  port or a zone's port. Every other link of the machine is *unzoned*:
  the cluster's WireGuard links, Cilium's links, a VPN. The normal
  NixOS firewall judges those, as on any machine.
- **Both firewalls run.** On a router link a packet must pass both.
- **Nothing crosses between the two sides unless you say so:**

| Setting | Default | Meaning |
|---|---|---|
| `zones.<zone>.fabric` | off | zone `<zone>` and the cluster's pods and Services may reach each other, both ways. It does three things: it opens the router's firewall both ways; it declares the zone's port inside the cluster network (D73), so that firewall lets the zone's hosts through; it publishes the zone's fixed networks to the cluster network (D77), so a device keeps its own address on every node. Without it the router drops what the zone sends to the cluster |
| `zones.<zone>.hostPorts` | off | the zone may reach the ports the machine opens to everyone, such as the cluster network's WireGuard ports. Turn it on for the zone that holds your other nodes |
| `wanPorts.tcp`, `wanPorts.udp` | empty | ports of the router itself that the internet may reach. Both firewalls open them (G29) |

- **The cluster always reaches the internet.** And a zone with
  `fabric` is open in both directions: Cilium sends a pod's packets
  straight out of the zone's port, past the router's firewall, so the
  router cannot tell who started a connection.
- **Label what a zone may reach (SPEC.md H21).** For the cluster a
  device in a `fabric` zone is "the outside": it reaches only pods
  labelled `clan.lol/outside=allow`, or pods in a namespace with that
  label. A pod on any node sees the device's own address: the router
  translates nothing towards the cluster. A LoadBalancer Service that
  should admit the zone names the zone's networks in its source
  ranges.
- **A zone host cannot forge its source.** The router drops a packet
  from a zone link whose source is not routed back to that link: a
  pod's address, a fabric address, another zone's address. On a router
  that is a cluster node the zone's link is also a Cilium device, with
  a source filter ahead of Cilium.
- **Guests reach private LoadBalancers.** On a router that is a cluster
  node a guest of a `fabric` zone reaches a LoadBalancer whose source
  ranges name the zone and whose pods carry `clan.lol/outside=allow`.
  Nothing else: not another Service, not a pod without the label.
- **Deploys over the WAN need the sshd port in `wanPorts.tcp`** and
  `deployZone` set to the WAN zone. The build fails when the deploy
  link does not offer sshd, so a deploy cannot close its own way in.
- **A forged router advertisement on the WAN moves nothing.** A WAN
  with a DHCPv6 address takes no prefix from an advertisement, and the
  zones' own prefixes are looked up ahead of everything the WAN could
  add.
- **One list of ports per port, two firewalls.** What the router offers
  on a port (DNS, SSH and DHCPv4 on a zone, `wanPorts` on the WAN) is
  one value; the router's table and the NixOS firewall both open
  exactly that (G29).
- **ICMP by type.** The router answers pings, errors and neighbour
  discovery, and drops every other ICMP type (timestamps, redirects).
  Pings over 20 a second (burst 40) are dropped, also during one long
  flood.
- **A router needs a zone.** The build fails without one.
- **The ISP cannot hand the router a bad prefix.** The prefix hook
  uses a delegated prefix only when it is a public IPv6 /32 to /64 and
  none of the router's own networks, at most eight; it logs and skips
  the rest (G30). It runs in a sandbox: it can change firewall tables
  and restart CoreRAD, nothing else.
- **A zone may keep a public prefix of its own.** A zone link with a
  static public IPv6 prefix (one your provider routes to the router)
  reaches the internet with it, beside the delegated /64 of the other
  zones (G44).
- **Pods on the router leave with the WAN address.** The cluster
  service adds the WAN port to Cilium's device list by itself.
- **Pods on the router stay out of the zones' delegated /64.** A zone
  without `fabric = true` is closed to pods. Its static networks are
  closed by the cluster's policy; its delegated /64 changes with the
  ISP, so the prefix hook keeps a live list and drops a packet from
  the router node's own pods to it on the zone port (G44).
- **Port names must differ between the router's zones and other nodes'
  uplinks.** Cilium gets one list of port names for the whole cluster.
  If a zone port of the router has the same name as another node's
  uplink (two identical mini PCs, both `enp2s0`), Cilium would attach
  to the zone port and pass traffic by the router's firewall. The build
  refuses this and names the port; rename one of the two in netif.
- Four checks stop a broken setup before it is deployed: a zone is one
  port (use a bridge for several), a zone port does not accept router
  advertisements (`ra = false`), the router's own address is in the
  lower half of the zone's IPv4 range (the upper half is handed out),
  and a public Service pinhole (`servicePrefix.expose`) is inside the
  stable Service /64.
- **The WAN cannot pretend to be inside.** A packet from the WAN whose
  source is one of the router's own networks (a zone's range, the
  stable Service /64, the delegated prefix), a loopback or a multicast
  address is dropped and counted (`WAN spoofed source`).
- **A zone keeps its DHCPv4 leases when another zone is added.** Each
  zone's subnet id in kea comes from its name, not its place in the
  list.
- **The prefix hook tries again** when a run fails (a LAN port not
  there yet at boot), every 10 s. Its two tables load one at a time,
  so a missing port does not stop the Service rewrite. When the hook
  goes (the router or its last advertised zone is removed), its tables
  go with it.

The build fails when the NixOS firewall is off on a router.

Proof: suite `router-kube`, a k3s server that is the router, a second
node in a zone behind it, a LAN client and an internet host.

## What runs on it

| Job | Tool |
|---|---|
| IPv4 addresses for devices | kea |
| IPv6 router advertisements | corerad |
| DNS, with ad blocking | CoreDNS |
| Firewall between zones, NAT | nftables |

## Dual-stack is the base

Every zone offers IPv4 (DHCP, private addresses, NAT) and IPv6 (public
addresses from the prefix your ISP delegates). This is the default.

IPv6 has no NAT in front of devices, so the firewall drops inbound IPv6
unless you open something.

The suite `router` proves this base: leases, a delegated prefix on the
zones, advertisements from corerad, NAT, and no traffic between zones
unless allowed.

## When the ISP changes your prefix

Your devices build their IPv6 addresses from the ISP's prefix. When the
ISP hands out another one, devices keep using the old addresses for
hours, and IPv6 to the internet stops working for them. corerad and
radvd both behave this way.

The router therefore reacts to the change itself:

- it tells devices that the old prefix is retired (they switch within
  seconds);
- it moves the public Service addresses to the new prefix;
- it refuses at once a packet that still uses an old address, so the
  device tries its next address without a timeout;
- it remembers the last prefix across a reboot;
- at boot it tells "the ISP has not answered yet" from "the ISP took
  the prefix away" (G31). netif writes an empty prefix file when the
  ISP answers without a prefix; no file at all means no answer yet. The
  router keeps its last prefix for the first two minutes after a boot
  while there is no file, and looks again at 125 s. An empty file
  retires the prefix at once.

## Zones

The LAN is split into zones. Traffic between two zones must pass the
router's firewall, and the default is deny.

| Zone | Who | Internet | May reach |
|---|---|---|---|
| `dev` | developer computers | yes | `servers`, `mgmt` |
| `servers` | Kubernetes nodes | yes | nothing |
| `home` | phones, watches, laptops | yes | `iot` |
| `iot` | smart speakers, TVs, consoles | yes | nothing |
| `guest` | visitors | yes | nothing |
| `mgmt` | switch, access points, the optical module | no | nothing |

So a smart speaker or a phone cannot reach a Kubernetes node or a
developer computer, and both still have internet.

What to know:

- **A zone is a port or a VLAN.** A router port is a zone by itself. A
  port can also be a trunk that carries several zones as VLANs.
- **Wi-Fi: one network name per zone.** The access point maps each name
  to a VLAN. You pick the name once per device; nothing else is set up.
- **The router cannot separate two devices in the same zone.** Turn on
  client isolation on the access point for `guest` and `iot`.
- **Finding a TV from a phone** across zones needs an mDNS reflector.
  Planned; there is no setting for it yet.
- **Each zone needs its own IPv6 /64.** A delegated /60 gives 16.

## Hardware

```
router ── port 1 ── WAN (optical module)
       ── port 2 ── servers (Kubernetes nodes)
       ── port 3 ── dev
       ── port 4 ── trunk ── PoE switch ── access points
                                            ├ network "home"  → VLAN home
                                            ├ network "iot"   → VLAN iot
                                            └ network "guest" → VLAN guest
```

- A managed switch is not strictly needed: a trunk port can go straight
  to one access point.
- You need one when several zones share a cable through a switch, which
  is the case with two or more access points. Access points also need
  power over Ethernet, so one small managed PoE switch is the usual
  answer.
- An unmanaged switch on a router port puts all its devices in that
  port's zone.

## DNS

CoreDNS answers for the house and forwards to Cloudflare over TLS.

- Your ISP cannot read the queries. It still sees which addresses you
  connect to.
- **Ad blocking** takes a hosts file today (setting `dns.blocklist`).
  The plan: HaGeZi's blocklists, which are free and open source
  (GPL-3.0), pinned in the `pkgs` repo and updated with a lock bump,
  with a strictness tier (default Pro++). That package does not exist
  yet. A list of 300 000 names cost about 140 MB of memory in a test
  and answered at once.
- Each zone has its own resolver address, and only that zone may ask
  it. Nothing on the WAN side can.
- A device that uses its own encrypted DNS skips the blocklist.
- Device names come from mDNS and from static records. Machines you
  name are kept in Cloudflare.

## Options

| Option | Default | What it does |
|---|---|---|
| Private IPv6 prefix (ULA) | what netif declares | A second, stable prefix beside the public one: give each zone link a ULA address in netif. Service addresses and firewall rules survive a change of the ISP's prefix. A generated /48 is planned |
| IPv6-mostly | off, **frozen** | Devices that can cope drop IPv4 by themselves (DHCP option 108). Not built; `pref64` only advertises a NAT64 prefix |
| Service prefix | off | `servicePrefix`: one /64 of the ISP's block (`subnet`) for public Kubernetes Service addresses, rewritten to a stable private /64 (`stable`); `expose` opens pinholes. Set `subnet` and `stable` together. A LAN host that calls a public Service address is answered through the router (hairpin). See [Exposing services](exposure.md) |
| Metrics | localhost only | CoreDNS on `[::1]:9153`, corerad on `[::1]:9430`. On a machine that is a `monitoring` target both move to the fabric loopback and the monitoring server scrapes them (G18) |

IPv6-mostly brings no speed. It saves IPv4 leases, which matters on
large sites, not at home.

## A second WAN

Planned, not built. The service takes exactly one WAN port. The
mechanism below was proven once on a test stand-in (the deleted suite
`gateway-dual-wan`, in git), not on the service.

**One router, two WANs** (fiber plus a SIM or satellite modem):

- IPv4: both WANs get a default route; the backup has a higher metric.
  A health check tests the upstream, not just the cable.
- IPv6: the LAN keeps one prefix. On the backup WAN the router rewrites
  the prefix (NPTv6).
- Open connections reset on failover.
- The stand-in took 6 seconds to the backup and 4 seconds back, for
  both IPv4 and IPv6. The switch changes one firewall rule and no
  route, so nothing else on the router can undo it.
- Not good enough yet: with 30 % packet loss on the main WAN it moved
  0 to 4 times a minute. The rule for the real build is stable before
  fast: move only when every target fails for several rounds, move
  back after minutes.
- A modem that offers plain Ethernet with DHCP is the simplest: to netif
  it is just one more WAN port.

**Two routers, two carriers** (an office with two fibers), design only:

- Devices see one gateway: a shared virtual IPv4 address (VRRP), IPv6
  advertisements from both routers, and a DHCP server pair.
- A router whose fiber fails steps back and can still forward through
  the other.
- Two ways to face the carriers:

| Mode | How | Inbound addresses on failover |
|---|---|---|
| `dhcp` | each router NATs to its own carrier | change |
| `bgp` | the site has its own AS number and prefixes; FRR peers with both carriers | stay |

The `bgp` mode is planned: an `edge` border would announce the block
(D82), see
[Your own address block](exposure.md#your-own-address-block).

## What netif gives the router

- A MAC override on the WAN port, so the router can stand in for the
  ISP's gateway (built; suite `gateway-wan`).
- VLAN 0 on the WAN, which some ISPs use (built; suite `gateway-wan`).
- A file with the delegated prefix that changes when the ISP changes
  it (built; the section above).
- Still missing: one default route per WAN, for a second WAN.
- The service prefix needs no netif setting: the router refuses a
  `servicePrefix.subnet` that netif also assigns to a link.
