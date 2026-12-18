# Native sites

A site routes its own pods without a tunnel. Sites are joined at their
edge nodes.

- Status: **proposal.** Nothing here is built in the services. The data
  plane ran by hand on Hetzner Cloud (field cycles 4 to 6); no VM suite
  ran any part of it. No clause of `specs/data-plane-contract.md`
  changes until a suite proves the part it needs.
- Date: 2026-12-18 (owner). Decisions: `specs/decisions.md` D129 to
  D139. Evidence: `specs/evidence/2026-12-17/field-hetzner.md`.
- It replaces `specs/elastic-leaves.md` for Hetzner Cloud: an elastic
  node needs no fabric link. It changes D72, D76 and D105 for native
  sites, and D51 for cluster nodes.
- A sentence marked *(unverified)* is a claim nobody checked.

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
- IPv4 pods: one cluster range, one block per node, given out by
  Kubernetes' allocator. Hetzner's cloud controller makes one network
  route per node for it.
- IPv6 pods: a block of the node's own public /64. Hetzner routes the
  /64 to the server and lets the server send from it.
- The cluster is dual-stack. No NAT between pods.

### 3.2 The IPv6 block of a node

- Cilium runs in Kubernetes IPAM mode. Multi-pool is not used for pods
  in a native site. LoadBalancer pools are another feature and stay.
- The node sets the annotation `network.cilium.io/ipv6-pod-cidr` on its
  own Node object, with its kubelet identity, before Cilium starts.
- A static node takes the block from its inventory facts. An elastic
  node reads its /64 from the provider's metadata service.
- No controller holds a provider token for this.

*(Unverified: the annotation beside an IPv4 block from the allocator;
that a kubelet identity may write the annotation. Both in a VM suite
first.)*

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

- A node without a public IPv4 leaves through the holder: a network
  route `0.0.0.0/0` to it and a masquerade there.
- This replaces NAT64 and CLAT in a site of kind `hcloud`. `nat-gateway`
  stays for a site that has no such route.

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
- At boot: read the provider id and the /64, write the annotation,
  start the agent.
- Nothing on any other node changes.
- The ingress tier stays on static nodes at first (D109).

## 4. A site of kind `lan`

- Nodes are static clan machines. No elastic nodes.
- A node's addresses are its LAN addresses.
- Pods are routed between nodes by Cilium's direct node routes: every
  node installs a route to each other node's block by itself. No FRR on
  a node, no relay, no tunnel. *(Unverified in this setup; a VM suite
  first. BGP on the LAN is the fallback for a site with two subnets.)*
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
| `nat-gateway` | Unused in an `hcloud` site; a plain IPv4 gateway role on the holder. |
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
- How a running cluster moves from the fabric to native routing. The
  first native cluster is a new cluster.

## 9. Order of work

1. This file and its decisions.
2. VM suites: the annotation with Kubernetes IPAM (§3.2); direct node
   routes on one LAN (§4). A provider's routes cannot run in a VM: a
   static stand-in routes the blocks.
3. The contract's clauses for native sites.
4. Code, service by service, each with its suite.
5. A field cycle with the real services on Hetzner Cloud.
