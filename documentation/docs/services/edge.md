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
| `floating` | Routed to the current holder. `edge-entry hold <name>` on the new holder, `edge-entry release <name>` on the old one |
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

The cluster declares the same blocks as an LB-IPAM pool with
`public = true`. A Service names the pool (`clan.lol/pool`), sets
`externalTrafficPolicy: Local`, and its pods carry
`clan.lol/outside=allow`.

## Rules

- A border's uplink is never a Cilium device. Give it a name no other
  cluster member uses for a default-route link (netif `match.mac`).
- A backend is a `routed-fabric` member.
- One edge instance per machine.
- An entry address lies outside every fabric, pod and Service range.

## Limits

See `specs/edge-ecmp.md` §7: all traffic of an entry passes its border;
a change in the backend set resets some flows; UDP has no MSS clamp.
Proxy ARP and NDP for an on-link provider are not built.
