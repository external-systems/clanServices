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
| `border` | A VRF `edge`, one edge tunnel per backend, BGP in the VRF, the steering rules, the border guard, the MSS clamp, `edge-entry` |
| `backend` | One edge tunnel per border (a Cilium device), a reply table per entry |

A border that is a kube node holds both roles. Its own pods join its
ECMP set over a self link.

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
- A backend is a `routed-fabric` member.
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
