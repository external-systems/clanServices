# edge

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
- A planned shutdown or reboot of a node does that by itself, on a site
  and on a fabric: `edge-drain-watch` drains when the shutdown begins,
  before the pods stop. A restart of FRR on a site drains first too
  (`edge-drain`). The next start of FRR serves again.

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

## Limits

See `specs/edge-ecmp.md` §7: all traffic of an entry passes its border;
a change in the backend set resets some flows; UDP has no MSS clamp.
Proxy ARP and NDP for an on-link provider are not built.
