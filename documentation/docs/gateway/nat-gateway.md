# Cloud NAT gateway

**Built and proven in VMs.** Cloud machines in the clan get **no
IPv4 address on their network cards**, because a public IPv4 costs
money. The `nat-gateway` service gives them a way to IPv4-only sites
such as GitHub. Contract: `specs/gateway.md` §3, §4 and §6.1.

## Roles

| Role | Machine | Does |
|---|---|---|
| `gateway` | a fleet machine with a public IPv4 | translates IPv6 to IPv4 (NAT64) for its clients |
| `client` | an IPv6-only machine | runs a CLAT that sends its IPv4 to a gateway |

A gateway is a role, not a dedicated machine:

- **gateway:** a machine that **has** a public IPv4 and **lends** it;
- **client:** a machine that **has no** IPv4 and **borrows** it;
- **neither:** a machine with its own IPv4 that lends nothing. Most
  machines, for example the home box behind its ISP.

With three machines, two carry an IPv4 and the gateway role, and one is
IPv6-only and a client. A machine is never both: a gateway has its own
IPv4. The build refuses a machine in both roles.

**Kubernetes is a separate question.** A pod's IPv4 leaves through its
node. On a node with IPv4 (a gateway, or a machine with no role), Cilium
hides the pod behind that IPv4. Only a node without IPv4 is a client.
A gateway may be a Kubernetes node.

```nix
inventory.instances.nat64 = {
  module.name = "nat-gateway";
  module.input = "clanServices";
  roles.gateway.machines = {
    gw1.settings = {
      pool6 = "2001:db8:a1:0:64::/96";
      health.targets = ["1.1.1.1" "8.8.8.8" "9.9.9.9"];
    };
    gw2.settings = {
      pool6 = "2001:db8:a2:0:64::/96";
      health.targets = ["1.0.0.1" "8.8.4.4" "149.112.112.112"];
    };
  };
  roles.client.machines.node1.settings.clat.address = "2001:db8:c::c1a7";
};
```

netif must run on every machine. The gateway's public IPv4 link and the
client's uplink are in the zone `wan` (setting `uplinkZone`).

- `pool6` is the gateway's own /96. It must lie inside a prefix that is
  routed to the gateway, and each gateway needs its own.
- A client's allowed addresses are its CLAT address and the fixed IPv6
  addresses netif declares on its uplink. **A client that gets its
  address by SLAAC must list it in `sources`.** Without it the
  gateways do not answer its health questions and it never moves to
  another gateway (known gap GW-6).
- Give each gateway three or more health targets of its own.

## How a client reaches an IPv4 site

Every client runs a **CLAT**: a small Jool instance that turns the
machine's own IPv4 packets into IPv6 towards a gateway.

1. A program asks for a name. The client's normal resolver answers
   with the site's IPv4 address.
2. The program sends IPv4. The machine's IPv4 default route leads into
   the CLAT.
3. The CLAT turns the packet into IPv6, addressed into the gateway's
   own prefix.
4. The gateway translates to IPv4 and sends it from its public IPv4.

This covers names, IPv4 addresses written as numbers, and programs that
only speak IPv4. **There is no DNS64**: name lookups never depend on a
gateway.

The gateway does not sit in the path of other traffic, and no tunnel or
fabric is needed. A machine with a broken fabric can still fetch its
own fix.

## Who translates what

| Traffic | Translator |
|---|---|
| IPv6 to IPv6 | nobody; it goes direct |
| The machine itself to an IPv4 site | its CLAT, then NAT64 on a gateway |
| A pod using its IPv4 address | the same: Cilium hides the pod behind the CLAT |

Jool does all translation. **On the gateway Jool gets a network
namespace of its own.** In the machine's main namespace Jool takes
packets before the firewall's forward rules; a gateway set up that way
relayed traffic from a machine that was not a client.

## Only clients, and only so much

- The gateway's own firewall table lets through only the clients'
  addresses: each client's CLAT address, the IPv6 addresses netif
  declares on its uplink, and its `sources`. Everything else is dropped
  and counted, for every protocol.
- A destination inside a private IPv4 range is refused **before it is
  translated**: the gateway reads the IPv4 address inside
  the IPv6 destination. Loopback, Jool's own addresses and RFC 1918
  are among them. The client gets an error at once and the packet
  takes no port.
- So is a protocol other than TCP, UDP and ICMP, and an ICMPv6 type
  that has no IPv4 twin.
- A destination that is the gateway's own public IPv4 address is
  refused after translation: the translator is no way into the gateway
  itself.
- What comes back out of the translator goes to declared clients only,
  and IPv4 leaves through an uplink only.
- **The gateway itself is no client.** The allowlist is also inside the
  translator's own namespace, ahead of the translator. A program on the
  gateway, a pod there, or a pod with the host's network creates no
  translation. The one exception is the health check: echo requests to
  its own targets, nothing else.
- **A rate limit per client /64**, in two tiers:

  | Tier | New connections | Open connections | Packets |
  |---|---|---|---|
  | `default` | 50 a second, burst 200 | 4 096 | 20 000 a second, burst 40 000 |
  | `trusted` | 200 a second, burst 4 000 | 8 192 | 200 000 a second, burst 400 000 |

  Members of a Kubernetes cluster are `trusted` without a setting. A
  node's pods share its tier. The limit is on a source /64, which is
  not a credential: a spoofer of a trusted address gets the higher
  limit.
  - **Why a /64:** a client that owns a /64 could otherwise take a
    new meter entry for every address, fill the meter, and lock out
    every other client of its tier. Clients that share a /64 share
    its limit.
  - **Why a cap on open connections:** each gateway has one public
    IPv4, so about 64 000 ports per protocol. A rate alone does not
    stop a client that keeps its connections open: each one holds a
    port as long as it lives. So each client /64 may hold only so many
    connections open at once, of every protocol together. A TCP
    connection that is idle for 30 minutes is forgotten (Jool's
    timeout, pinned by the gateway; Jool's own default is 2 hours).
  - **The bound:** open connections, plus the connections that closed
    but whose port Jool keeps for 4 minutes: `trusted` 8 192 + 4 000 +
    200 a second for 4 minutes is 60 192, under the pool. One client
    cannot fill the pool alone. Evaluation refuses a limit that breaks
    this bound.
  - **The connection table:** the gateway's kernel tracks every
    translated connection twice. Its table is sized for a full pool
    (524 288 entries), and a connection lives there as long as Jool
    keeps it.
- **A full port pool is visible, not acted on.** The health check
  reads Jool's counters every 10 s: the ports it holds, every protocol
  together. It writes them to its state file and logs when they pass
  50, 80 or 95 % of one protocol's ports (an upper bound for each
  protocol). It does not withdraw the beacon for it: every client
  would move to the other gateway and fill that one.
- A client source inside another client's prefix is refused when the
  two have different limits (a client with its own limit, or the
  other tier).
- **Every number can be changed**, the most specific setting wins:

  ```nix
  # every gateway of the instance
  roles.gateway.settings.limits.default.newFlows = 100;
  # one gateway
  roles.gateway.machines.gw2.settings.limits.trusted.packets = 100000;
  # one client, on every gateway (the other numbers stay its tier's)
  roles.client.machines.node1.settings.limits.packets = 5000;
  roles.client.machines.node1.settings.limits.connections = 1024;
  ```

## Three layers inside the translator

Jool hands back to the kernel every packet it does not translate.
Unchecked, that lets a client reach `127.0.0.1` of the translator, and
one packet can cross into the translator and out again 32 times. Three
layers each stop such a packet alone:

1. **The host's table** refuses it while it is still IPv6 (above).
2. **A guard table inside each translator namespace** (the gateway's
   and the client's CLAT) drops what Jool handed back, and lets out
   only translated packets. The Jool unit loads it before Jool starts.
3. **Forwarding is off** in the namespace, and the translated prefix is
   an unreachable route there.

The health check reads the guard. A gateway without its guard asks for
it to be loaded again; if that fails, the gateway withdraws its beacon
and its clients move.

## A CLAT host is not a router

A CLAT needs IPv6 forwarding on. Alone, that would make every client
an IPv6 router between all its links. So a client forwards IPv6 only:

- for its CLAT, and only from a gateway's prefix with a public IPv4
  inside;
- between links a service declares: the pod links of a k3s or rke2
  node, a fabric's links, a router's links. Each judges them by its own
  rules.

Another link, such as a container bridge, needs the option
`clanServices.gateway.clat.forwardLinks`:

```nix
clanServices.gateway.clat.forwardLinks = ["docker0"];
```

Unsolicited IPv4 never arrives through the CLAT: a NAT64 opens no
connection inwards.

## Redundancy

- **Two gateways by default,** both active. Each translates to **its
  own** public IPv4, so answers come back to the gateway that knows the
  connection. Nothing is synchronized.
- **Stability over speed.** A healthy gateway
  never looks sick, and a sick one never looks healthy, given time to
  settle. Failover takes about a minute and a half.
- **Each gateway checks itself.** Once a second it pings its targets
  (three or more public IPv4 addresses, in different networks) through
  its own translator. A second is good when two targets answer
  (`health.quorum`; `health.down` and `health.up` set the windows
  below).
  - It counts as **sick** when half of the last 60 seconds were bad: a
    dead upstream after 30 s, a very lossy one soon after.
  - It counts as **healthy again** only after 120 clean seconds. One
    lucky ping does not bring it back.
  - One dead target, or one that flaps, changes nothing.
  - A restart of the check alone (a deploy) keeps its state.
- **A health beacon** tells clients a gateway is fine. While healthy,
  the gateway answers one name, `ipv4only.arpa`, with its own prefix.
  When sick, it stops answering at once. The beacon answers nothing
  else; it is not a DNS server for the client. Its address is inside
  the gateway's own prefix (`<pool6>::192.0.0.170`), so an answer
  also proves the route to that prefix works. It answers every address
  in the /64 of a declared client, so a client that asks from another
  of its addresses (SLAAC) still hears it. If a client asks from
  outside even that, its follower says so and stops as a failed unit.
- **A client cannot make a healthy gateway look sick.** The health
  check has ICMP ids of its own. When clients use up every other id,
  the check still answers and the beacon stays.
- **A provider's NAT64.** A client with `provider.pool6` runs its CLAT
  on the provider's prefix and follows no gateway. The instance needs
  no gateway then.
- **A client's CLAT follows a live gateway.** A small check asks the
  beacons. When its gateway's beacon has not answered for 60 s, it
  moves the CLAT to a gateway whose beacon answered 5 of the last 10
  rounds, so a little loss towards that gateway does not stop the
  move. It never moves back on its own. When no beacon answers it stays
  where it is, and the 60 s keep counting.
- **The CLAT's route MTU** is the uplink's MTU less 20 (1480 on a
  1500 link). `clat.mtu` sets it by hand.
- **A beacon is believed only for its own prefix.** The client knows
  each gateway's prefix from the inventory. An answer that names
  another prefix counts as silence, so a forged answer cannot send a
  client's IPv4 somewhere else.
- **Connections through a dead gateway hang.** Nothing tells the client
  that the gateway is gone, so a program notices through its own
  timeout. New connections go through the other gateway. This is
  failover, not seamless high availability.
- The number of public IPv4 addresses you pay for equals the number of
  gateways.

## Pods and IPv4

Clusters stay dual-stack inside. On an IPv6-only node a pod's IPv4
traffic goes through the node's CLAT:

- the k3s and rke2 services add the CLAT's link and the node's
  IPv6-only network card to Cilium's devices by themselves (SPEC.md
  D71). Nothing is set by hand. On a gateway node they add its uplink,
  so its pods leave with its public IPv4;
- Cilium then hides pods behind the CLAT's address for IPv4, and behind
  the card's address for IPv6;
- a VPN link such as `tailscale0` is never added; the services refuse
  it.

The alternative, where the CLAT maps the whole pod range one to one
into a prefix of the node, is dropped (owner, 2026-12-05): its suite
`k3s-clat-mapped` is gone; git keeps it.

## Proof

| Suite | What it shows |
|---|---|
| `nat-gateway` | two gateways, a `default`, a `trusted` and a client with its own limit, an outsider: translation, the allowlist, the limits, the beacon; the gateway's own IPv4 ports stay closed to clients; a changed prefix or CLAT address is applied; a beacon that names a foreign prefix is ignored; a failed CLAT start leaves the follower running; a full port pool is logged, and the next start repairs a broken one |
| `nat-gateway-failover` | the same machines when a gateway dies: 30 % loss towards the clients, a dead gateway, a follower restart, the gateway back without state, reboots |
| `nat-gateway-withdraw` | the same machines when health targets or the translator die: one target dead, all targets dead, a broken translator, both gateways withdrawn, a deploy of the health check |
| `nat-gateway-loss` | the same machines on a bad network: 80 % loss and a flapping upstream, a flapping target, a silent beacon with 10 % loss towards the other gateway |
| `checks.clat-follow` | the follower's rule, simulated: a move about 60 s after its gateway went silent at 10 % loss towards the other, none at 4 answers of 10, a silent round does not restart the wait |
| `nat-gateway-kube` | a gateway that is a k3s node, and a node behind it: pods on both reach IPv4; two masquerades share one public IPv4 under load; no NodePort on the public IPv4 |
| `k3s-clat`, `rke2-clat` | a two-node cluster on IPv6-only cards behind the service: pods reach IPv4 through the node's CLAT, IPv6 through the card |
| `nat-gateway-hostile` | an attacker against the same machines: private and loopback destinations, loops through both translators, a translator without Jool or without its guard, odd ICMPv6, forged sources, the IPv4 side, a full port pool, a rogue RA beside a client, a second link behind a client. Each verdict has a control that proves the attack ran |

## Not built yet

- Metrics on the fabric address (G18). The counters have stable names
  and the health check writes its state to a file
  (`/run/nat64-gateway/health.json`), read by the `monitoring` target's probe (`clan_nat64_*` series).

## Known gaps

The review of 2026-11-29 found seven. Five are closed in part 2
(`specs/gateway.md` §10): a pod on a gateway node, the full ICMP pool,
the unguarded moment at boot, the silent client with an undeclared
address, and the provider's NAT64. Open:

- **Forwarding is on for the whole machine** on a gateway and a client
  (GW-7). Only the translator's own links are judged by these services;
  the shared forward table refuses the rest.
- **The mapped CLAT mode** is dropped (owner, 2026-12-05); no suite
  keeps a stand-in CLAT.
