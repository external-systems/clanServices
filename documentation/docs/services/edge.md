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

## Use it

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
  keep theirs. When it comes back it takes its share again, and some older
  connections may break with it (D298).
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

## Limits

- All traffic of an address passes its entry.
- An answer goes back through the tunnel. Where a cloud limits tunnels,
  each node sends less to the outside than its link can. More nodes add up.
- UDP has no MSS clamp: an application keeps its own packets small.
- One `edge` instance per machine.
- An address outside the cluster's public pools is refused.
