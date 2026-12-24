# Native sites

A site routes its own pods without a tunnel. Sites are joined at their
edge nodes.

- Status: **proposal.** Nothing here is built in the services. The data
  plane ran by hand on Hetzner Cloud (field cycles 4 to 6); no VM suite
  ran any part of it. No clause of `specs/data-plane-contract.md`
  changes until a suite proves the part it needs.
- Date: 2026-12-18 (owner). Decisions: `specs/decisions.md` D129 to
  D139. Evidence: `specs/evidence/2026-12-17/field-hetzner.md`.
- It replaces the elastic leaves proposal (removed, D161) for Hetzner Cloud: an elastic
  node needs no fabric link. It changes D72, D76 and D105 for native
  sites, and D51 for cluster nodes.
- A sentence marked *(unverified)* is a claim nobody checked.
- Later decisions change parts of this file (D148 to D169,
  `specs/production-target.md`): every node has a public IPv4 (§3.4
  goes), servers are the borders and hold the gateway (§2, §5.3), and
  only IPv4 crosses between clusters (§5.2).

## 1. Why

Measured on Hetzner Cloud (evidence §2, §3):

| Path between two pods on two nodes | Gbit/s |
| --- | --- |
| The fabric: leaf, spine, leaf | 0.5, and at most 1.4 with a strong spine |
| Any tunnel between two cloud servers | 1 to 2 |
| No tunnel | 8 to 12 |

- The virtual card has no tunnel offload. The tunnel costs, not the
  encryption.
- A spine carries the total of a cluster's traffic.
- A static mesh changes every member of a site when one machine is
  added. A node on native routing changes nothing on the others.
- An autoscaled node needs no key, no link and no join: a token and the
  CA are enough.

## 2. Words

| Word | Meaning |
| --- | --- |
| Site | Machines that reach each other without a tunnel: one Hetzner Cloud network, or one LAN. One cluster per site (D106). |
| Native site | A site whose nodes route pods without a tunnel (this file). |
| Site kind | `hcloud` (a Hetzner Cloud network) or `lan` (one switch: on-prem, or Robot servers on a vSwitch). |
| Edge node | A static machine of a site with a public address: entry border, IPv4 way out, site gateway. No kube node. |
| Site gateway | The edge node that holds its site's links to other sites. One holder at a time. |
| Holder | The edge node that `floating-ip` chose: it holds the entry, the egress route and the cross-site routes. |

## 3. A site of kind `hcloud`

### 3.1 Addresses

- A node's addresses are its private IPv4 and its public IPv6. They
  come from the provider, not from a fabric loopback.
- IPv4 pods: one cluster range, one block per node. Hetzner's cloud
  controller makes one network route per node for it. Who gives the
  block out is open (§3.2).
- IPv6 pods: a block of the node's own public /64. Hetzner routes the
  /64 to the server and lets the server send from it.
- The cluster is dual-stack. No NAT between pods.

### 3.2 The pod blocks of a node

Proven in a VM (k3s 1.36, Cilium 1.20.5;
`specs/evidence/2026-12-19/native-probe.md`):

- Cilium in Kubernetes IPAM mode takes both blocks from the Node's
  `spec.podCIDRs` and from nowhere else. The annotation
  `network.cilium.io/ipv6-pod-cidr` is not used: with an IPv4 block
  from the allocator and the annotation set, the agent waits for ever
  ("required IPv6 PodCIDR not available"). With a dual-stack allocator
  it uses the allocator's IPv6 block.
- Kubernetes refuses an IPv4-only cluster range beside dual-stack
  Services. The allocator gives both families or none.
- A node may write `spec.podCIDRs` on its own Node with its kubelet
  identity, both families, when the allocator is off. It may write them
  once: a second write is refused. It cannot read or write another
  Node.
- Cilium waits until the blocks are there, then uses exactly them.

So the first form of this section (allocator for IPv4, annotation for
IPv6) does not work. **Decided (owner, 2026-12-23, D148): the node
writes both blocks**, the allocator is off.

| | The node writes both blocks |
|---|---|
| IPv4 block | static node: inventory facts. Elastic node: derived from its private address |
| IPv6 block | a slice of the node's own public /64 |
| IPv6 pods to the internet | with their own address |
| Elastic node at boot | reads its /64 and its address, writes its blocks |
| Risk | two nodes must never derive the same IPv4 block; a block is fixed for the life of the Node object |
| Proven | VM: yes. Cloud controller with an IPv6 entry in `spec.podCIDRs`: **not yet** |

- Dropped: a dual-stack allocator with one cluster ULA range. It cannot
  run in an `hcloud` site: the private network carries no IPv6 and the
  public side drops a ULA source, so ULA pods have no path between
  nodes without a tunnel.
- Form A, IPv4 block of an elastic node: the node subnet is a /24, the
  block is `<cluster range>.<last octet of the node's address>.0/24`.
  A cluster range of /16 then holds one site of at most 254 nodes.
  *(Proposed, not decided.)*
- Multi-pool is not used for pods in a native site. LoadBalancer pools
  are another feature and stay.
- No controller holds a provider token for this.

### 3.3 The cloud controller

- It runs with its route controller. External cloud-provider mode is
  allowed: it then also sets the provider id, the zone and type labels
  and removes the Node of a server that is gone.
- Its cluster range is this cluster's IPv4 pod range and nothing wider:
  it deletes every other route inside its range.
- In external mode it tolerates every taint and is given the API
  server's address. Otherwise it and Cilium wait for each other.
- Its token is read-write for the whole project. It lives in the
  cluster. That is an accepted limit.

### 3.4 IPv4 to the outside

- Every node has a public IPv4 address and leaves with it (D149). The
  route through the holder (D133) is revoked.

### 3.5 Who may reach a pod

- IPv6 pods have public addresses. One clusterwide Cilium policy lets
  in the cluster and named mesh peers only. A pod opened for the
  outside says so by its label, as today.
- The cloud firewall filters by source and port, not by destination. It
  lets IPv6 in to the nodes. The node's own ports are guarded by the
  host firewall, by source.
- No list of node prefixes in the cloud firewall: it would change with
  every node.
- A pod opened for the outside is reachable at its own public address
  as well as through the entry.
- Nothing between the nodes of a site is encrypted by the network. A
  mesh's mTLS covers what needs it.

### 3.6 Elastic nodes

- One NixOS image per node class. No clan vars.
- User data holds the join token and the cluster's CA.
- At boot: read the provider id, the private address and the /64,
  write the node's blocks (§3.2, form A), start the agent.
- Nothing on any other node changes.
- The ingress tier stays on static nodes at first (D109).

## 4. A site of kind `lan`

- Nodes are static clan machines. No elastic nodes.
- A node's addresses are its LAN addresses.
- Pods are routed between nodes by Cilium's direct node routes: every
  node installs a route to each other node's block by itself. No FRR on
  a node, no relay, no tunnel. Proven in a VM for both families: a pod
  on another node sees the pod's own address
  (`specs/evidence/2026-12-19/native-probe.md`). BGP on the LAN is the
  fallback for a site with two subnets.
- IPv4 pods: a private range, hidden behind the node on the way out.
- IPv6 pods: a ULA range of the cluster, hidden behind the node's
  address on the way out. Not a slice of an ISP's prefix: that prefix
  changes, and the ISP's router routes no slice to a node.
- One edge node per site is allowed. It is then a single point of
  failure for the entry and the gateway.
- Robot servers on a vSwitch are a site of kind `lan` of their own. A
  dedicated server cannot be the gateway of a cloud network's route, so
  it is never a node of a cloud cluster.

## 5. Between sites

### 5.1 The gateway

As built (`specs/site.md` §5, D180): the link is the `site` service's
own, without eBGP, BFD or `routed-fabric`; the holder is the gateway
that routes into the link, a standby is silent. The proposal below is
kept as it was accepted.

- WireGuard links run between the edge nodes of different sites, one
  link per pair, over public IPv6. eBGP and BFD run on each link.
- Only the holder announces its site's ranges. A standby announces with
  a longer path, as an edge entry does when it is staged.
- A node reaches another site through its holder:
  - `hcloud`: one network route per remote range, to the holder;
  - `lan`: a static route to the edge node, or the edge node is the
    default gateway.
- Hetzner drops another site's sources that come from a server the
  route does not point at (evidence §1). So the pair is active and
  standby, never shared.

### 5.2 What goes where

| Traffic between two sites | Path |
| --- | --- |
| IPv6 between pods of two `hcloud` sites | direct, public |
| IPv4 between pods | holder, link, holder |
| Node addresses (the mesh's control plane) | holder, link, holder |
| Anything to or from a `lan` site | holder, link, holder |

### 5.3 The holder

- `floating-ip` chooses the holder and moves three things together: the
  floating entry, the egress route and the routes to other sites.
- Its lock is the `peers` mode: an edge node is no kube node, and a
  site's entry and gateway must work while its cluster is down.
- A move of a route is a delete and a create at the provider: about 8 s
  without an answer (evidence §1).
- Accepted limit: an edge node's failure interrupts the entry, IPv4
  egress and cross-site IPv4 together for about half a minute. Open
  IPv4 egress connections break; cross-site flows go on.

### 5.4 Cluster Mesh

- Pod and node ranges of all sites differ.
- The mesh API server is reached through the holders.
- A clusterwide policy names the peer clusters that may reach pods. It
  lets a peer's nodes in too.

## 6. The entry

- The entry stays edge ECMP (`specs/edge-ecmp.md`): the client's
  address is kept. The border reaches each backend by its own tunnel.
- It worked by hand on a native site (evidence §4). `edge` today reads
  a backend's AS number and MTU from the fabric's export; in a native
  site it needs another source.
- A provider's load balancer from a Service is possible and is no part
  of the design: it hides the client's address.
- Ingress is tunnelled either way, so it has a tunnel's speed.

## 7. What changes in the services

| Service | Change |
| --- | --- |
| `routed-fabric` | Keeps two roles: the site gateway (the spine role) and a roaming leaf (an admin's laptop). Cluster nodes are no members. No site mesh, no run-time join. |
| `rke2`, `k3s` | A site kind per cluster. Native sites: node addresses from the provider or the LAN, Kubernetes IPAM, the annotation unit, the gate policy, the host firewall by source on the node's addresses. The transport seam (`node_transport`) gets a second provider. |
| `edge` | Backends without a fabric membership. |
| `floating-ip` | The `peers` lock; route moves beside the address move. |
| `netif` | Expects the route to the provider's DHCPv4 gateway. |
| New | The cloud controller as a rendered part of the bootstrap bundle; an image for a node class. |

## 8. Not designed yet

- How a private LoadBalancer pool is reached from another site or a
  roaming leaf. A network route has one gateway, so no ECMP there.
- The link contract between two holders: which ranges a site may
  announce, and who checks it.
- Whether the gate policy should let a peer's nodes in.
- The guards of `specs/guards.md` on a node whose pods arrive on a
  provider's card.
- The source of an elastic node's node class and labels.
- Robot's failover address as an entry beside a cloud site.
- Elastic nodes (from the elastic leaves proposal, D161): the proof
  that a pod on an elastic node does not reach the metadata service,
  which serves the join token, also on an IPv6 metadata address
  (DP-K17, D111); what a node may log about its user data; how a
  running elastic node survives a rotation of the join token.
- How a running cluster moves from the fabric to native routing. The
  first native cluster is a new cluster.

## 9. Order of work

1. This file and its decisions.
2. VM suites: the node's blocks with Kubernetes IPAM (§3.2, done:
   the annotation form fails); direct node routes on one LAN (§4,
   done); L2 announcements and the routed private pool (§10, open). A provider's routes cannot run in a VM: a
   static stand-in routes the blocks.
3. The contract's clauses for native sites.
4. Code, service by service, each with its suite.
5. A field cycle with the real services on Hetzner Cloud.

## 10. Machines that are no node

Owner, 2026-12-19 (D140 to D146). Two cases: a clan machine that serves
the cluster and is no node (the monitoring server, UC6), and a machine
on the site's network that runs none of this repo's services (D113).

### 10.1 What changes

- On the fabric, "inside" was "holds a fabric link". A machine without
  a fabric role had no path to a node.
- In a native site, "inside" is "on the site's network". The provider's
  network or the LAN routes. Such a machine needs no FRR and no
  WireGuard.
- The guards decide as before. A machine that is no node is `world` to
  Cilium: it reaches no pod until a policy names it.

### 10.2 A site of kind `hcloud`

| Path | How |
| --- | --- |
| The machine scrapes a node's port | Private IPv4 to private IPv4; one host firewall row on the node, by source |
| A pod reaches the machine | The pod keeps its address: the network lets it out because a route points at its node, and the answer returns by that route |
| The machine reaches a Service | A private LoadBalancer pool whose source ranges name the machine (§10.4) |
| The machine reaches another site | The route to the holder covers it |

- The pod range lies inside the network's range, so the route a server
  gets for the network covers the pods.
- The edge node is such a machine, and field cycles 5 and 6 used it so
  (evidence §4): pod sources kept toward it, and from it to pods.
- Accepted limit (D140): host services inside an `hcloud` site are
  IPv4, on the private network. The network carries no IPv6. IPv6
  between a pod and such a machine goes by public addresses, and a
  firewall row for it would name every node's /64, a list that changes
  with every elastic node. A service that carries its own credential
  may still use it.
- The provider checks sources (evidence §1), so a row by source address
  holds against another server of the network.

### 10.3 A site of kind `lan`

| Path | How |
| --- | --- |
| A pod reaches a LAN machine | The pod is hidden behind its node's LAN address. No config on the machine |
| A LAN machine reaches a Service | A LoadBalancer address of the LAN's subnet, answered by Cilium's L2 announcements (D142). No config on the machine *(unverified; a VM probe next)* |
| A clan machine that pods push to with their own address | Static routes to the node blocks on that machine, rendered from the inventory: nodes are static |
| A machine that is no clan machine reaches a pod address | Never (D141) |

- A LAN has no source check: any machine can forge a source. A row by
  source is not enough on a shared LAN. A `lan` cluster sits on its own
  VLAN when the LAN is shared (D142), or the service uses a credential
  (the metrics certificate of D97 does).

### 10.4 A private Service for such a machine, `hcloud`

- Default (D143): one network route for the pool's range to one cluster
  node. Every machine of the network then reaches the pool with no
  config. Cilium on that node answers and hands the packet to a
  backend on any node. The client's address is kept.
- That node carries the pool's traffic both ways. When it dies, the
  route moves to another node: a delete and a create, about 8 s
  (evidence §1), after the failure is seen.
- The mover is `floating-ip` with its kube lock among cluster nodes: a
  second instance beside the edge nodes' one, because this gateway must
  be a node.
- Allowed per Service and not preferred: a provider's load balancer on
  the private network, made by the cloud controller. It survives a
  node without a gap, costs money, and hides the client's address.
- Possible and slow: through the holder and the edge tunnels (a
  tunnel's speed, §1).

### 10.5 What changes in the services

| Service | Change |
| --- | --- |
| `monitoring` | The server and its targets need no `routed-fabric` role in a native site. It follows `node_transport`, whose second provider gives the node's provider or LAN address. |
| `host_service` rows | The destination is the node's provider or LAN address, not a fabric loopback. |
| The infra fleet | A machine that is no clan machine is declared as a host (D113); it gets nothing by default. |

### 10.6 Scrape and push

- D97 stays: what Nix deploys is scraped, what GitOps deploys pushes.
- Scrape: the server reaches a node's ports on its provider or LAN
  address. Another site's nodes are reached through the holders.
- Static nodes are targets from the inventory. Elastic nodes are found
  through the cluster's API with the metrics certificate, which gets
  the right to list Nodes (D145).
- Push: a pod writes to the push front with its own address. The
  front's firewall row is one IPv4 range per cluster, whatever the node
  count, and the front sets the cluster label from it as today.
- Logs: pushed to Loki, a second endpoint, designed later (D146).
