# edge

Edge ECMP as a clan service: public addresses for a cluster, spread over
every node with a ready backend. The design and its measured limits are
`specs/edge-ecmp.md`; the service code, its eval tests and the
`<distro>-edge` suites live in `services/edge/` and
`lib/kube-cluster/tests/vm/edge.nix`.

Edge ECMP: a public address lands on one machine, the **border**. The
border spreads each connection over every kube node that has a ready
backend. The client's address is kept. Replies leave by the border.

Contract: `specs/edge-ecmp.md`, clauses DP-F23 to DP-F29 and DP-S6 of
`specs/data-plane-contract.md`.

## Roles

| Role | What it gets |
|---|---|
| `entry` | On the tailnet: a tunnel to the cluster's nodes, BGP with them, the flow keeper, the guard of the tunnel |
| `border` | A VRF `edge`, one edge tunnel per backend, BGP in the VRF, the steering rules, the border guard, the MSS clamp, `edge-entry` |
| `backend` | One edge tunnel per border (a Cilium device), a reply table per entry |

A border that is a kube node holds both roles. Its own pods join its
ECMP set over a self link.

## On the tailnet

A cluster on the [tailnet](k3s.md#on-the-tailnet) uses the role `entry`
(D274, D275). The public addresses arrive on the entry, which spreads the
connections over the cluster's nodes:

```nix
inventory.instances = {
  edge = {
    module = { input = "clanServices"; name = "edge"; };
    roles.entry.machines.gate.settings = {
      cluster = "k3s";     # the cluster's instance
      uplink = "eth0";     # where the public addresses arrive
    };
  };
  k3s.roles = lib.genAttrs [ "server" "agent" ] (_: {
    settings.pools.public = {
      blocks = [ "203.0.113.10/32" "2001:db8:f::10/128" ];
      delivery = "shared-bgp";
      public = true;
    };
  });
};
```

- **The addresses are written in the cluster only**, the same pool for
  both roles. The entry reads them from there.
- **No node is named.** Entries and nodes find each other by tag, so a
  worker joins or leaves with no deploy on the entry.
- **The provider must bring the addresses** to the entry's uplink.
- **A Service** needs the label `clan.lol/pool`, `externalTrafficPolicy:
  Local` and `loadBalancerSourceRanges`; its pods need
  `clan.lol/outside=allow`, set before they start.
- **A worker that dies** takes its own connections with it. The others
  keep theirs, also when it comes back.
- **Limits:** one cluster per entry and at most 8 entries per cluster.

### An entry that is a node

A server or a worker may be an entry too (D277, D278): give the machine
both roles. Its pods serve the addresses like every other node's.

- **Its uplink needs a link name that no other node's uplink has.**
  Cilium runs on the uplink of a plain node and must not on this one, and
  Cilium's setting is the same on every node. In [netif](netif.md) a link
  found by `match.mac` gets the name of its key, here `public`.
- **With two entries or more, somebody must say who holds the
  addresses.** Until then some answers leave by an entry the provider
  takes nothing from, and those connections fail.
  [floating-ip](floating-ip.md) says it by itself and moves the
  addresses at the provider too. Without it, by hand:

  ```sh
  edge-entry hold       # on the machine the provider sends them to
  edge-entry release    # on every other entry
  edge-entry            # which state this one is in
  ```

  A reboot forgets the state. To move the addresses: change them at the
  provider, `hold` on the new entry, then `release` on the old one.
- **Its pods reach the outside** with the machine's own address, whoever
  holds the public ones.

The suites `k3s-tailnet-entry`, `k3s-tailnet-entry-node` and their
`-hostile` halves prove it.

## Without a fabric: a site

A backend is a `routed-fabric` member or a node of a `site`
(`specs/site.md`). On a site no fabric runs an FRR, so `edge` runs the
backend's BGP instance itself:

- Its AS number is `asn` on the backend role, or a private one derived
  from the machine's name. It differs from every border's and from the
  cluster's Cilium AS number.
- The node's Cilium dials it and announces the addresses of the
  cluster's public pools, nothing else. No pod range is announced.
- The edge tunnels run on the site's node link: the peer's node
  address, the link's MTU minus 80. `endpoint` names another address.
- In a cloud cluster every server is `border` and `backend` at once.
  The uplink is the public link. Every node whose public link has that
  name must be a border, or the evaluation stops.
- The public link is then no Cilium device: the nftables firewall
  guards it, Cilium's host firewall does not.
- To drain a server before maintenance:
  `vtysh -c 'configure terminal' -c 'router bgp <asn>' -c 'bgp graceful-shutdown'`.
  `floating-ip` moves the entry away, and the other borders stop
  sending to the server. `no bgp graceful-shutdown` undoes it.

## Which backend

`spread` on the border role, for the kind `ecmp`:

| | `even` (the default) | `local-first` |
|---|---|---|
| The holder has a ready pod | every backend gets an equal share | the holder's own pod gets everything |
| It has none, or it drains | the others share | the others share |
| Crosses a tunnel | all but the holder's share | only without a pod on the holder |

Choose `local-first` where the network carries tunnels badly. On one
cloud a tunnel ran near 1 Gbit/s and the holder's own pod near 8. A
proxy on the holder still balances over the app's pods on every server.
Long connections break when the holder's pod goes, and again when it is
back.

## Entry kinds

`entryKind` on the border role, one per instance:

| | `ecmp` (the default) | `local` |
|---|---|---|
| The uplink | no Cilium device, steered into the VRF | a Cilium device |
| Who serves an entry | every backend with a ready pod | the holder, with its own pods |
| Role `backend`, tunnels, VRF, BGP | yes | none (a `backend` is an eval error) |
| No ready pod on the holder | the other backends serve | refused at once |
| A `floating` entry moves | `floating-ip`, then the anchor | `floating-ip` only |
| A LoadBalancer Service's NodePort on a server's public address | closed | answers on the public IPv6 address in the VM suite (Cilium serves it on the uplink ahead of nftables) |
| A drain (`bgp graceful-shutdown`) moves the entry | yes | no: there is no FRR |

With `local` the service builds nothing on the host. It declares the
entry (the cluster's public pool and `floating-ip` read it) and
installs an `edge-entry` that changes nothing. `allow` and the kind
`translated` are not built for it.

## Entries

An entry is a set of prefixes the provider routes to a border.

| Kind | Meaning |
|---|---|
| `routed` | Routed to one border for good |
| `floating` | Routed to the current holder. `edge-entry stage <name>` on the new holder before the provider moves the entry (announced with a longer AS path: the old holder keeps the replies), `edge-entry hold <name>` once it did, `edge-entry release <name>` on the old one |
| `translated` | A public IPv6 prefix (`public6`) rewritten to a private one of the same length (a home ISP prefix) |

```nix
inventory.instances.edge = {
  module.name = "edge";
  roles.border.machines.b1.settings = {
    uplink = "uplink";
    gateway4 = "203.0.113.1";
    entries.web = {
      addresses = ["203.0.113.10/32"];
      kind = "floating";
    };
  };
  roles.backend.tags = ["kube"];
};
```

Two optional settings per entry:

- `allow = [{ protocol = "tcp"; ports = [443]; }]`: what the border
  lets through to the entry from the uplink, without state. ICMP errors
  always pass. Null (the default): everything.
- `slot = 300;`: pins the entry's anchor and reply table, so adding or
  removing other entries never moves them.

The cluster declares the same blocks as an LB-IPAM pool with
`public = true`; the fleet check `edge-entry-public-pool` refuses an
entry outside every public pool of its backends' cluster and a public
pool block outside every entry. A Service names the pool
(`clan.lol/pool`), sets `externalTrafficPolicy: Local`, and its pods
carry `clan.lol/outside=allow`. A public pool is no fabric space: no
fabric member routes it, and a Service of another pool cannot ask for
one of its addresses (DP-K29).

## Rules

- A border's uplink is never a Cilium device. Give it a name no other
  cluster member uses for a default-route link (netif `match.mac`).
- A backend is a `routed-fabric` member or a node of a `site` that is
  a member of exactly one cluster.
- `edge` puts the `local` routing rule at preference 100, behind the
  VRF's rule, on every border.
- One edge instance per machine.
- An instance with a border has at least one backend.
- A border's AS number differs from every backend's and every cluster's
  Cilium AS number. One BGP session and one BFD session per edge
  tunnel, on its IPv4 addresses, carry both families.
- An entry's `mss4` and `mss6` fit the border's smallest edge tunnel.
- An entry address lies outside every fabric, pod, Service, fabric
  origin, tunnel and anchor range.
- The uplink opens no connection to an edge tunnel address. The border
  masquerades only its own pods (its self link).
- A backend's edge tunnel takes packets to the entry addresses and to
  its own addresses only. A border that sends to a pod's own address
  reaches no pod, also one labelled for the outside (DP-F26).

## Limits

See `specs/edge-ecmp.md` §7: all traffic of an entry passes its border;
a change in the backend set resets some flows; UDP has no MSS clamp.
Proxy ARP and NDP for an on-link provider are not built.
