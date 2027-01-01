# edge

Public addresses for a cluster, spread over every node with a ready pod.
An address lands on one machine, the **entry**. The entry spreads each
connection over the cluster's nodes and keeps the client's address.
Answers leave by the entry.

Design: `specs/tailnet-services.md` §6. Promises: the clauses for `edge`
in `specs/data-plane-contract.md`.

## Roles

| Role | What it gets |
|---|---|
| `entry` | A tunnel to the cluster's nodes, BGP with them, the flow keeper, the guard of the tunnel, `edge-entry` |

There is no role for the nodes: a node of the cluster takes part because
it is one.

## On the tailnet: `entry`

For a cluster with `network.tailnet`. The machine takes the cluster's
public addresses and spreads each connection over the nodes with a ready
pod, over the tailnet (`specs/tailnet-services.md` §6). It may be a node
itself, and a cluster may have several; `floating-ip` moves the addresses
between them.

A Service takes public traffic with four things:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: web
  labels: {clan.lol/pool: public} # a pool with `public = true`
spec:
  type: LoadBalancer
  loadBalancerClass: io.cilium/bgp-control-plane
  externalTrafficPolicy: Local
  loadBalancerSourceRanges: ["0.0.0.0/0", "::/0"] # who may ask
  selector: {app: web} # pods with the label clan.lol/outside=allow
  ports: [{port: 443}]
```

**Without `loadBalancerSourceRanges` only the cluster's own pods get in:**
the cluster fills it with their ranges, and a client outside times
out. Name fewer ranges to open a Service to some networks only.

### Long connections

A connection belongs to one node, and every entry of the cluster knows the
same one: a move of the addresses leaves it where it is (D298). What still
breaks:

- connections to a node that goes;
- some older ones after a node came back: its share moves to it when that
  share is idle for 20 seconds, and the entry that carries the traffic may
  wait longer than the others. An address that moves in that time can take
  those connections to another node.

## Use it

A cluster on the [tailnet](../k3s/README.md) uses the role `entry`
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
  keep theirs. When it comes back, see [long connections](#long-connections).
- **Limits:** one cluster per entry and at most 8 entries per cluster.

### An entry that is a node

A server or a worker may be an entry too (D277, D278): give the machine
both roles. Its pods serve the addresses like every other node's.

- **Its uplink needs a link name that no other node's uplink has.**
  Cilium runs on the uplink of a plain node and must not on this one, and
  Cilium's setting is the same on every node. In [netif](../netif/README.md) a link
  found by `match.mac` gets the name of its key, here `public`.
- **With two entries or more, somebody must say who holds the
  addresses.** Until then some answers leave by an entry the provider
  takes nothing from, and those connections fail.
  [floating-ip](../floating-ip/README.md) says it by itself and moves the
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

## Limits

- All traffic of an address passes its entry.
- An answer goes back through the tunnel. Where a cloud limits tunnels,
  each node sends less to the outside than its link can. More nodes add up.
- UDP has no MSS clamp: an application keeps its own packets small.
- One `edge` instance per machine.
- An address outside the cluster's public pools is refused.
