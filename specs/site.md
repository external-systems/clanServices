# site: machines that reach each other without a tunnel

The design of the `site` clan service (D162).

- Status: kind `lan` is `proven` (step 2 of §10; the suite
  `k3s-native-lan`, nix-unit `site`). Kind `hcloud` is `proven`
  against a stand-in provider (step 3; the suite `k3s-native-hcloud`),
  with static nodes and the provider's routes written by the suite.
  The guards of a site under attack are `proven` for both kinds on k3s
  (step 4; the suites `k3s-native-hostile-lan` and
  `k3s-native-hostile-hcloud`), with the limits §6 states.
  The entry of an `hcloud` site is `proven` on k3s against the
  stand-in (step 5; the suites `k3s-native-edge` and
  `k3s-native-edge-local`); the entry of a `lan` site has no suite.
  The role `gateway` and the mesh group are `proven` on k3s for one
  link between an `hcloud` site (against the stand-in) and a `lan`
  site (step 6; the suite `site-gateway`, D180), with the limits §5
  states.
  Everything else is `planned`: the cloud
  controller, elastic nodes, the rke2 twins. The service refuses what is not built at evaluation.
  §12 lists what is built, line by line.
- Decisions D129 to D146, D148 to D170, D172 to D174 and D176 to D180
  (`specs/decisions.md`); the reasons are in `specs/native-sites.md`
  and `specs/production-target.md`.
- The owner accepted this file's proposals on 2026-12-23 (D170). A
  line marked *(to prove)* names the suite or field check it waits for.
- Nothing here is fixed (owner, 2026-12-23): when a probe or a suite
  shows that a rule cannot work, or that two rules cannot hold
  together, the rule is replaced by one that works, in a new decision
  row that names the evidence.
- Words: `specs/native-sites.md` §2.

## 1. Model

- A site is the machines that reach each other without a tunnel: one
  provider network, or one LAN. One instance of `site` is one site.
- A site holds at most one cluster (D106) and the machines that serve
  it and are no node (D141, D144).
- `site` takes over what `routed-fabric` did for a cluster's nodes: it
  says which address a node has, which links carry node and pod
  traffic, their MTU, and which sources are true on them. It builds no
  link. The links are netif's.
- `site` is the second provider of the `node_transport` export (D58).
  The kube services read that export and nothing else of a site.
- A machine is a member of at most one site, and of a site or of a
  fabric as a node's transport, never both.

| | `routed-fabric` (until D160) | `site` |
| --- | --- | --- |
| Node address | a fabric loopback | the node's own address on the site's network |
| Path between two nodes | WireGuard links, a spine | the network itself |
| Pod routes | BGP to the node's FRR | `hcloud`: the provider's routes. `lan`: Cilium's direct node routes |
| Sender truth | the link contract | `hcloud`: the provider's source check. `lan`: none (§6) |
| FRR on a node | always | only on an edge backend, for the entry (`specs/edge-ecmp.md`), and only with the entry kind `ecmp` (D172) |

## 2. Kinds

| | `hcloud` | `lan` |
| --- | --- | --- |
| Is | one Hetzner Cloud network | one switch or VLAN: on-prem, Robot servers on a vSwitch, a home LAN, one machine alone |
| Node IPv4 | the private address | the LAN address |
| Node IPv6 | the public address of its routed /64 | the LAN address (ULA or global) |
| IPv4 pods | a block per node; one network route per node, made by the cloud controller (D154) | a block per node; direct node routes |
| IPv6 pods | the /80 numbered 1 of the node's public /64 (D148, D170) | a block of the cluster's ULA range; hidden behind the node on the way out (D134) |
| Who gives a node its blocks | the node itself (D148) | the allocator |
| Elastic nodes | yes (D139) | no |
| MTU | the private link's (1450) for both families; a pod's is 16 under it (1434, DP-F16) | the LAN's |
| Size | fewer than 100 nodes (D158) | no limit of ours |

- A one-machine cluster (a laptop, a home router) is a `lan` site with
  one node (D160). It needs no route to another node.

## 3. Roles and settings

| Role | A machine that | Exports |
| --- | --- | --- |
| `node` | is, or may become, a node of the site's cluster | `node_transport` |
| `host` | is on the site's network and is no node: the monitoring server, a clan machine that pods push to | `node_transport` with `access = "member"` and `site.role = "host"` |
| `gateway` | may hold the site's links to other sites (§5). On top of `node` or `host` (an evaluation error alone) | `site_gateway` |

Instance settings:

| Setting | Default | Meaning |
| --- | --- | --- |
| `kind` | none, required | `hcloud` or `lan` |
| `links.node` | none, required | The netif link (its logical name) that carries node traffic and IPv4 pods: the private card, or the LAN card |
| `links.public` | `null` | `hcloud` only, required there: the netif link with the routed /64. It carries the IPv6 pods |
| `network4` | none, required for `hcloud` | The network's IPv4 range. The provider checks sources inside it |

The role `gateway` adds three settings, the same on every gateway of
a site:

| Setting | Default | Meaning |
| --- | --- | --- |
| `endpoint` | `null` | The address another site's gateway dials: an IP literal. Null: the machine's public IPv6 address on an `hcloud` site; none on a `lan` site, whose gateway then only dials |
| `port` | 51820 | The first UDP port of the site's links: one port per linked site, counted in the order of the sites' names |
| `underlayMtu` | `null` | The MTU of the path the links are dialled over, when it is not the link's own |

Per machine: nothing. A machine's addresses are read from its netif
export: static addresses on both cards (D169). A link with DHCP
addressing on a static node is an evaluation error.

- The settings are the site's: every machine of every role sets the
  same ones (an evaluation error otherwise).
- `links.node` is the logical name of a netif link. Exactly one netif
  instance of the machine declares it. The same holds for
  `links.public`, which names another link.
- The node addresses of a `lan` site are the link's first static IPv4
  address and its first static IPv6 address that is not link-local. In
  an `hcloud` site the IPv4 address is the first static one of
  `links.node`, and the IPv6 address the first static one of
  `links.public` that is not link-local; it is declared with the
  prefix length 64, and that /64 is the node's (`site.prefix6`).
- A cloud server's private address is declared as the provider hands
  it out: a /32, with the route to `network4` through the provider's
  gateway (on-link) as a netif route. The node subnet is therefore not
  read from the address (D177).
- The MTU is the link's path MTU when netif declares one, else the
  link's MTU, else 1500 (the order `routed-fabric` reads them in, N17).
  netif's export carries both per link (D176).
- A `lan` site sets neither `links.public` nor `network4` (an
  evaluation error).
- A machine whose facts are incomplete exports nothing. Its own
  assertions say why; a cluster names it as a member without a
  transport.

There is no option for an address, an MTU, an AS number or a pod range.
Addresses and MTU are netif's; pod ranges are the cluster's.

## 4. What a node gets

### 4.1 The export

`node_transport`, schema version 2.

| Field | `hcloud` | `lan` |
| --- | --- | --- |
| `ipv4` | the address on `links.node` | the same |
| `ipv6` | the address on `links.public` | the address on `links.node` |
| `asn` | null | null |
| `endpoint` | the public IPv6 address | the LAN address |
| `interfaces` | both links and the nodes' link (§4.3), each with its MTU | `links.node` |
| `directRoutingDevice` | `links.node` | `links.node` |
| `insideRanges` | `network4` | empty (§6) |
| `access` | `member` | `member` |
| `site.kind` | `hcloud` | `lan` |
| `site.role` | `node` or `host` | the same |
| `site.prefix6` | the node's routed /64 | null |
| `site.nodeLink6` | the nodes' link for IPv6: `name`, `port` (§4.3); null on a `host` and on a site's only node | null |

- Schema version 2 is a site's; version 1 stays a routed-fabric
  member's. `site` is set in version 2 only. The fleet check reads the
  version by that field, and a cluster refuses a version that does not
  fit the transport it names (D176).
- `site.role` is how a cluster knows that a member is a `node` of the
  site and not a `host` (D176): the kube services read the export and
  never a role name of the `site` service (D58).

### 4.2 What the kube services do with it

- Node address, HAProxy members, certificate names, the firewall
  matrix: from `ipv4` and `ipv6`, as today.
- Cilium: the `native` profile of external-systems/pkgs; `devices` and
  the MTU from `interfaces`; direct node routes on for `lan`, off for
  `hcloud`; IPv6 masquerade on for `lan`, off for `hcloud`.
- A cluster names its site in `network.site`, or its fabric in
  `network.fabric`: exactly one.
- No pod pool object and no BGP object are rendered: the blocks are
  the Nodes' `spec.podCIDRs`, and no FRR runs on a node. The one
  exception is a node that is an `edge` backend of a cluster with a
  public pool: `edge` runs FRR there, and Cilium announces the public
  pools to it, nothing else (D179; `specs/edge-ecmp.md` §12).
- An `edge` border's uplink is no Cilium device on any member (entry
  kind `ecmp`); with the kind `local` it stays one (D172).
- The pod blocks of a node in a `lan` site: Kubernetes' allocator
  gives one IPv4 /24 and one IPv6 /64 of the cluster's ranges (D170).
  The distro already passes both ranges as its cluster range.
- A pod keeps its own address toward the cluster's native-routing
  ranges (`network.nativeRoutingCIDRv4/v6`) and leaves behind its
  node's address toward everything else: both families on a `lan`
  site, IPv4 only on an `hcloud` site (an IPv6 pod is public there and
  is never hidden). On a `lan` site the node addresses lie outside
  those ranges (an evaluation error otherwise): the LAN's other
  machines have no route to a pod. On an `hcloud` site a node's private
  address lies inside `network4`, and a pod reaches it with its own
  address on purpose: the provider's route per node brings the answer
  back (D177).
- The guards (`specs/guards.md`) as on a fabric, with the node link in
  the place of the fabric links: the forward table (pods and the node
  link), the kube table, the firewall matrix by member address, the
  destination guard for the Service ranges, and the source filter on
  the link where forged senders arrive (§6, D178). Cilium's host
  firewall gets one policy per node from the same matrix (§6.2).
- LoadBalancer pools are handed out by LB-IPAM and reached from nodes
  and pods. Nothing announces them to the LAN (D142, planned). The
  cluster's private pool still holds the ClusterMesh API's address.
- A cluster on a site is a mesh group of its own (its vars are named
  by the site). Meshing two sites is step 6.
- The pod blocks of a node in an `hcloud` site (D148). A unit
  (`<distro>-<instance>-pod-blocks`) that starts after the node's
  distro unit writes both blocks into `spec.podCIDRs` of its own Node,
  with the kubelet's identity. Cilium starts no pod before they are
  there. A second write is refused by the API, so the unit only ever
  sets an empty field. A Node that holds other blocks than the node
  computes is refused and reported, never overwritten (D177).
  Kubernetes' allocator is off (`allocate-node-cidrs=false`).
  - IPv4: block number N of the cluster's range (a /24), where N is
    the last octet of the node's private address: its host part in a
    node subnet of a /24 at most. No two nodes of a site share it
    (eval), wherever in `network4` they are (D177). The cluster's range
    holds block N (eval), and lies inside `network4` (eval).
  - IPv6: the /80 numbered 1 of `site.prefix6`.
  - A static node takes both from the evaluation. An elastic node
    reads its address and its /64 from the metadata service (D169,
    planned).
- In an `hcloud` site the cluster's IPv6 pod range holds no pod. It is
  still passed to the distro: Kubernetes refuses a dual-stack Service
  range beside a cluster range of one family. Where a guard names the
  pods' IPv6 sources (the firewall matrix, the Service sources) it
  names the nodes' /80 blocks (D177).
- The provider routes each node's IPv4 block to that node. The cloud
  controller writes the routes (D154, step 7); until then they are the
  operator's, and the suite's helper writes them from each Node's
  `spec.podCIDR`.
- The provider id and the kubelet's external mode come with the
  cluster's provider (D154), not with the site.

### 4.3 IPv6 between the nodes of an `hcloud` site (D260)

The provider's private network carries IPv4 only. A node's IPv6 address
and its pods' are public, and on the public card the internet can claim
to be any of them (D232). So IPv6 between nodes, and only that, travels
in WireGuard over the private network.

- One interface per `node`, `sn-<8 hex digits of the instance name's
  hash>`, UDP port 51819, one peer per other node of the site, dialled
  at its private IPv4 address. Nothing is set for it. A `host`, a
  site's only node and a `lan` site have none.
- A peer's AllowedIPs, and the routes into the link, are its node
  address (/128) and its IPv6 pod block (/80), nothing else. A node
  that is taken over can still name no other node and no other pod.
- One key per node (the var `site-node-<instance>-key`). The public
  keys are read at evaluation: a new node needs its key before the
  others are deployed.
- The link's MTU is the smallest private card's less 60 (1390 for
  1450). Cilium has one MTU for both families, so a pod's is 16 under
  the link's (1374), on IPv4 too: about 4% under the 1434 of an IPv4
  only path.
- It is no Cilium device: the kernel forwards there, as on a gateway's
  link. The forward table and the firewall matrix judge what comes out
  of it, and the port is a row of the matrix (members, on the private
  address), so Cilium's host policy opens it too.
- An `edge` border (entry kind `ecmp`) sends its own pods' packets
  into the edge VRF; toward what lies behind the link they stay on the
  main table (the rules at 940, `specs/edge-ecmp.md`).
- Measured on real servers (2026-12-28,
  `specs/evidence/2026-12-28/node-ipv6-hcloud.md`): everything works, and
  IPv6 between two nodes reaches about 0.9 Gbit/s where IPv4 has 5 to 8.
  The provider hands a server about 145 thousand packets a second and
  merges TCP only. No host setting helps by more than 10%.
- IPv4 stays on the private network with no tunnel, and so do the API
  servers' own connections (HAProxy, etcd).

## 5. The gateway

- Between sites only IPv4 crosses (D152), through one WireGuard link
  per pair of sites. `site` builds the link itself, from the pieces
  every WireGuard link of this repo shares: keys as clan vars, IfState,
  the shared guards. No routing daemon runs for it, and a gateway is no
  member of `routed-fabric` (D180, which replaces the eBGP and BFD of
  D135 and D137).
- Which sites are linked: those whose clusters name the same mesh
  group (`mesh.group` of the cluster, D166). A cluster that names none
  is linked to nobody, and its site's gateways hold no link.
- A link's two ends are the two sites, not two machines. Every gateway
  of a site holds the site's key (one clan var, shared by the site's
  gateways); a pair of sites has one pre-shared key. A link is named
  `sg-` and eight hex digits of the other site's name.
- What a link admits (its AllowedIPs, and the sets of the gateway's
  table): the addresses of the other site's machines, one /32 each,
  and its cluster's IPv4 pod range. Never a Service range, never IPv6,
  no private pool yet (D143: planned).
- IPv6 toward the other cluster is not carried and not refused with a
  message: a pod's packet for an IPv6 pod address of the other cluster
  follows its node's default route, and nothing answers (a timeout; an
  error only where the node has no IPv6 route out). Stated limit; the
  suite prints which it was.
- One gateway holds a site at a time (D163):

| Kind | The gateways | The holder | A standby |
| --- | --- | --- | --- |
| `lan` | one (an evaluation error otherwise) | that machine, for good: static routes into the link | none |
| `hcloud` | the candidates of the `floating-ip` instance that names the site in `gateway` | the one the Lease names. The decider calls the site's hook: `hold` puts the routes to the other sites into the links (protocol 201, which IfState leaves alone) and makes the link speak every 5 s; `release` takes both back | holds the same link and the same key, and sends nothing into it: no route, no keepalive |

- A move of the holder needs no word to the other site: the new
  holder's first packet is a handshake with the site's key, and
  WireGuard then sends to where it came from.
- Who dials: a cloud site's holder dials the `lan` gateway's
  `endpoint`. A `lan` gateway dials another `lan` site's endpoint when
  that one has it. A link between two `hcloud` sites is not built (an
  evaluation error): each holder moves, and neither knows where the
  other is.
- How a machine reaches another site:

| Kind | Mechanism | Who writes it |
| --- | --- | --- |
| `hcloud` | Every machine: a static route per remote range to the provider's gateway (the first address of `network4`). The provider: one network route per remote range, to the holder | IfState, from the evaluation; `floating-ip`, with the Lease (D163): it asks its provider `holder <range>` and `move <range> <target>` as it does for an address. The built-in providers know no routes yet (step 7): a `provider.command` does |
| `lan` | A static route per remote range to the gateway's LAN address; on the gateway, into the link | IfState, from the evaluation. With one gateway nothing moves |

- The remote ranges of a site: the `routes` of the other sites'
  `site_gateway` (§8). A cloud site offers its `network4` (which holds
  its pod range), a `lan` site its LAN's subnet and its cluster's IPv4
  pod range.
- The MTU of a link is the smaller underlay of its two ends less 80
  (DP-F16; floor 1280). The underlay is the public link's MTU on an
  `hcloud` site and the node link's on a `lan` site, or `underlayMtu`.
  The link is a datapath interface of the gateway (`node_transport`),
  so the cluster's pod MTU is 16 under it. A gateway clamps the MSS of
  every TCP connection through a link to the link's MTU less 40.
- A link is no Cilium device and no public link: the kernel forwards
  there, and the site's own nftables table judges it (§6.1).
- A gateway forwards between the site's node link and its links, and
  between pod links and its links (the cluster's pairs). Nothing else:
  the shared forward table refuses every other pair (`specs/guards.md`).
- A `lan` site with two gateways needs an address that moves on the
  LAN. Not designed; a `lan` site has one gateway for now (D134).

What the mesh group delivers today, and what it does not:

| Delivered (step 6) | Left |
| --- | --- |
| The link between the sites of a group, its keys, its routes on both kinds | Cilium ClusterMesh between the clusters of a group on sites: the shared CA, the mesh API on a private pool (D143, D166), identities, global Services |
| A pod of one cluster reaches a pod of another with its own address, IPv4 | A Service of another cluster: a Service range never crosses |
| The pod guard admits the other clusters' pod ranges as it admits the cluster's own (D132) | A policy by label across clusters: the other cluster's pods are a range here, not identities |
| A machine reaches the other sites' machines (ICMP, and what a pod opened for the outside offers) | Node ports for another site's machines: none is opened |
| | A private pool's route to the holder (D143); an admin's roaming leaf (D164) |

Stated limits:

- A holder's health is its node's: the decider moves the link when the
  node is not Ready or the Lease expires. It does not probe the link,
  so a holder whose public link is dead keeps the site's link.
- A new holder's handshake carries a timestamp, and WireGuard refuses
  one that is not newer than the last it saw from that key. Two
  gateways of one site with clocks further apart than the time since
  the last handshake delay a move by that difference. Servers keep
  their clocks in step.
- The gateway beside an edge entry of the kind `ecmp` on the same
  server (the public link in the edge VRF) is not built as a claim: no
  suite boots it.

## 6. Sender truth and the guards

| Question | `hcloud` | `lan` |
| --- | --- | --- |
| Can a machine of the network forge a node's address? | No: the provider drops it | Yes |
| Can it forge a pod's address? | No: only the node a route points at may send it | Yes |
| What `insideRanges` says | `network4` and the pod range are true on `links.node` | Nothing is true by the link alone |
| The kube guard (D74): who may reach the pod and Service ranges | `links.node`, pod links, loopback | the same, and the site is its own VLAN when the LAN is shared (D142) |

- Nodes and pods of an `hcloud` site speak to each other on
  `links.node` by IPv4, and by IPv6 on the nodes' WireGuard link over
  it (§4.3, D260). On `links.public` nobody is a node or a pod (D232).
  So:
  - pods, dual-stack Services and the cluster's own public addresses
    work on both families from every node;
  - HAProxy dials the API servers on IPv4;
  - an `ingress` machine reaches pods on IPv4, and no label opens a pod
    to its public IPv6 address.
- IPv6 traffic of an `hcloud` site arrives on `links.public`, beside the
  whole internet. The gate there is one clusterwide policy (D132), the
  source filter (§6.1) and the firewall matrix, not a link. On a border
  with the entry kind `ecmp` the public link is no Cilium device:
  Cilium's host firewall does not guard it, the nftables matrix does
  (D173; a client reached the kubelet and API ports there in the probe
  of 2026-12-23, and finds them closed on both families in
  `k3s-native-edge`).
- On a `lan` site the source filter cannot tell a node from a forger.
  A credential (the kubelet's client certificate, the metrics
  certificate, a mesh's mTLS) covers what needs more than the VLAN.

### 6.1 The nftables gates on a site (D178)

- The firewall matrix has the rows of a fabric cluster (`specs/kube.md`
  §4): the API and etcd rows, the kubelet, Cilium's health and Hubble
  ports, the state beacon, each by member address and pod range.
- `lan`: every row names the node link. Both families of a member's
  address arrive there.
- `hcloud`: a row is guarded per family. An IPv4 row names
  `links.node` only (the provider checks the sender there). An IPv6
  row names the nodes' link only (§4.3), where a sender is proven by its
  key. A member's address that arrives on the public card opens no
  port: no row names that card.
- Pod sources: the cluster's IPv4 pod range, and on IPv6 the cluster's
  range (`lan`) or the nodes' /80 blocks (`hcloud`, D177).
- The source filter is attached first on the link where forged senders
  arrive:

| Kind | Link | Dropped there | At home there |
| --- | --- | --- | --- |
| `hcloud` | `links.public` | the private network (`network4`), the IPv4 pod range, the members' addresses, every node's /64 and so every pod, the node's own addresses (D232) | nothing |
| `lan` | `links.node` | the node's own addresses | the other members' addresses, the pod ranges |

- The destination guard for the Service ranges is in the same program,
  on the same links.
- Linked sites (§5). The addresses of another site's machines and its
  cluster's pod range are true only where the gateway hands them on:

| Where | A sender that claims an address of a linked site |
| --- | --- |
| A gateway's link | at home: the link's AllowedIPs and the site's table admit exactly the other site's machines and pods, toward this site's machines and pods |
| `hcloud`, `links.node` | at home on every node: the provider takes these ranges from the holder only (its route), as it takes a pod block from its node only |
| `hcloud`, `links.public` | dropped and counted by the source filter |
| `lan`, `links.node` of the gateway | dropped and counted by the source filter: the gateway takes them from its link |
| `lan`, `links.node` of a node that is no gateway | at home: the gateway hands them on there. The filter cannot tell the gateway from a forger (the LAN limit below) |
| Any other link of the machine | dropped and counted by the site's table `inet site-<instance>` |

- A gateway's table `inet site-<instance>` judges its links on both
  ways: into a link only a sender of this site toward an address of
  the linked sites; out of a link only the reverse; never IPv6. A
  machine of the site's network that is no member of the site is
  therefore not forwarded, whatever route it makes. The table is one
  of the guard tables the verifier keeps (`specs/guards.md`).
- The firewall matrix has no row for a linked site: its machines get
  no node port. A pod admits the linked clusters' pod ranges as its own
  cluster's (D132) and their machines only when it is opened for the
  outside. A pod keeps its own address toward both (no masquerade).
- What the filter cannot do, stated (D170 for a LAN):
  - `hcloud`: nothing of a node or a pod. Until D232 a frame with
    another node's address was let in.
  - `lan`: a machine of the LAN can send a frame that carries another
    node's address or a pod's address. A closed pod receives it, and a
    node's kubelet port answers a SYN that carries the server's
    address. The answer goes to the true owner. The site is its own
    VLAN when the LAN is shared (D142).
  - `lan`, linked sites: on a node that is no gateway the same
    machine can also claim a pod or a machine of a linked site; a
    closed pod receives it as it would the linked cluster's. The
    gateway itself drops it (`site-gateway` measures both).
- Not the cluster's: a port the machine's own NixOS configuration
  opens to every sender (sshd's, the deploy path) stays open on every
  link. The scans of the suites name it and judge every other port.
- A NodePort Service is refused by admission on a site as on a fabric
  (K17); a ClusterIP has no route from outside the cluster and is
  dropped by the destination guard when a route is made.

### 6.2 Cilium's host firewall (D151, D173, D178)

- Every node loads one policy, `clan-host-firewall`, from the agent's
  static policy directory, beside the pod guard. It is no API object:
  it holds before the API answers and nothing in the cluster edits it.
- It is rendered from the node's own rows of the firewall matrix, plus
  the ports the node's NixOS firewall opens to every sender, plus ICMP
  echo. A class of the matrix becomes a Cilium sender:

| Class of the matrix | Sender in the policy |
| --- | --- |
| `members`, `servers` | the entities `host` and `remote-node` |
| `pods` | endpoints of this cluster |
| `meshPods` | endpoints of this cluster, and the peers' pod ranges |
| a scraper | its address |

- Coarser than nftables, stated: Cilium cannot tell a server from an
  agent, so the etcd and supervisor rows are open to every node in the
  policy. The nftables row keeps `servers` only. A row's destination
  address has no counterpart. A port another service opens with its
  own nftables rule by source is not in the policy: such a service
  sees an audit verdict in `audit` and needs its own policy before
  `enforce`.
- `firewall.hostPolicy` of the cluster: `off`, `audit` (default) or
  `enforce`. Ignored on a fabric: Cilium's host firewall is off there.
- The mode is per host endpoint (`PolicyAuditMode`), never the
  agent-wide switch. The unit `<distro>-<instance>-host-policy-mode`
  reads it from the agent's socket every half second and sets it when
  it differs: after every agent start in `audit`, and back to off in
  `enforce`.
- In `audit` a packet the policy would drop passes and is logged as an
  `audit` verdict (`cilium-dbg monitor -t policy-verdict`, Hubble).
  The nftables matrix still drops it.
- An agent restart (measured, Cilium 1.20.5, D178): the endpoint's
  setting reads off after the restart, as upstream documents, and the
  unit sets it again within a round. While the agent restores its
  endpoints it may answer the write with an error; the next round
  succeeds or finds the setting on. Stated limit: the setting is what
  the agent was asked for, and the host endpoint's programs follow it
  with the endpoint's next build. When the new agent's first build of
  the host endpoint began ahead of the write, its programs enforce
  until the build after it: the node refused an audited port for 5 to
  12 s in 5 of 14 runs, and for no time in the other 9 (probes every
  0.2 s). So a node in `audit` may enforce its host policy for some
  seconds after an agent restart: it drops more for that time, never
  less. The suite waits until the loaded programs audit and allows
  60 s (NH08, NH08b).
- A TCP connection opened before Cilium held state for it (a node's
  connection to the API from before the agent started) gets the
  verdict of a new connection for its later packets: `audit` in audit
  mode, a drop in `enforce` until the client opens it again (D178).
- An ICMP error about a long-lived UDP flow gets the verdict of a new
  sender: Cilium makes the entry that ties the two when the flow
  starts, and does not renew it with the flow. Seen on an `edge`
  tunnel (2026-12-28, also without D260): the "port unreachable" of a
  border whose BFD daemon restarts. BFD finds the peer down by its own
  timer, so nothing depends on that packet.
- From `audit` to `enforce`: read the audit verdicts of a full cycle of
  the cluster's own work first. A verdict for a sender that must reach
  the node names a row that is missing.

### 6.3 What `<distro>-hostile` proves on a fabric, on a site

| Claim on a fabric | On a site |
| --- | --- |
| An outsider's scan finds no port of a node, both families | Proven for both kinds: a machine of the LAN (`lan`); the internet on both families and a machine of the private network (`hcloud`) |
| An outsider reaches no pod and no ClusterIP through a node | Proven: with a route (`lan`), at the pods' public addresses and from the private network (`hcloud`). A ClusterIP from the internet is not applicable: no route leads there |
| Forged member and pod sources on a Cilium device reach no pod (DP-S1) | `hcloud`: proven: the private network, IPv4 pods and every node's /64 (D232); on the nodes' link a node can name only itself and its own pods (D260). `lan`: NOT held, the limit of a LAN (D170) |
| A forged source equal to the node's own address reaches no pod (R2) | Proven for both kinds, with the control |
| The source filter detached is back within seconds (DP-S5) | The same code (the verifier); the `lan` suite sees it come back in its control. Not timed again |
| A pod reaches the API and nothing else of a node; no data without a credential | The same matrix and the same code; the site suites prove the allowed half (a pod at the API, at Hubble's port) and not the refused half again |
| Admission refuses a Service that answers every source, a NodePort, a host port | The same policies; a NodePort Service is proven refused on a `lan` site |
| A leaf of the fabric (`admin`, `member`, `client`), a scraper, BGP hijacks, a forced route through a spine, BGP on loopback | Not applicable: a site has no fabric member, no access level and no FRR on a node that is no `edge` backend. BGP on an edge backend of a site under attack: no suite |
| A private LoadBalancer address answers no outsider (DP-K29) | Not proven on a site: nothing announces a pool address there (D142, planned) |
| Host services, the L7 proxy mark, Hubble Relay, Pod Security, secrets of a local user, the state beacon by sender, tokens, drift and repair of the guards | The same code on a site; no site suite runs them. The state beacon's row is in the scanned ports |
| A node whose agent is gone stops announcing the Service ranges (R19) | Not applicable: a node of a site announces nothing |

## 7. Evaluation checks

| Check | Error when | Status |
| --- | --- | --- |
| One site per machine | a machine has a role in two instances | `built` (nix-unit `test_oneSitePerMachine`) |
| One cluster per site | two kube instances name one site | `built` (a fleet check; `test_oneClusterPerSite`) |
| Whole cluster in one site | a member of a cluster is no `node` of the site it names | `built` (`test_memberOutsideTheSite`, `test_memberIsHostOfTheSite`) |
| Static addresses | a static node's site link has DHCP addressing, or no address of a needed family | `built` (`test_dhcpRefused`, `test_missingFamilyRefused`, `test_missingLinkRefused`) |
| `hcloud` links | `links.public` or `network4` is unset; `links.public` names the node link or no netif link; a node's public link has no static /64 | `built` (`test_hcloudNeedsPublicLink`, `test_hcloudNeedsNetwork4`, `test_hcloudLinksDiffer`, `test_hcloudPublicLinkMissing`, `test_hcloudPublicNeedsSlash64`) |
| `hcloud` addresses | a node's private address lies outside `network4`; it is declared in a subnet wider than a /24 | `built` (`test_hcloudNodeOutsideNetwork4`, `test_hcloudNodeSubnetTooWide`) |
| `hcloud` blocks | two nodes of a site share the last octet of their private address; the cluster's IPv4 pod range does not hold a member's block, or lies outside `network4` | `built` (`test_hcloudSameHostPart`, `test_hcloudBlockOutsideRange`, `test_hcloudPodRangeOutsideNetwork`; the controls `test_hcloudBlocksAccepted`, `test_hcloudHostSharesNoBlock`) |
| `hcloud` size | static nodes plus routes to other sites and pools exceed the network's route limit | `planned` |
| Ranges differ | the node, pod, Service or pool ranges of two sites that may meet overlap | inside one site `built`: on a `lan` site a node address inside the cluster's native-routing ranges (`test_nodeAddressInsideNativeRange`), a pool over a node address (kube). Between linked sites `built` for the ranges a gateway offers and the Service ranges (`test_gatewayRangesOverlap`); pools `planned` |
| Routes survive | a remote range or a pool lies inside the cloud controller's cluster range | `planned` |
| A gateway exists | a cluster that names a mesh group with other sites has no `gateway` on its site; the other site has none | `built` (`test_gatewayMissing`) |
| One gateway per `lan` site | two machines of a `lan` site hold the role `gateway` | `built` (`test_gatewayTwoOnLan`) |
| A link can be dialled | the `lan` gateway a cloud site's holder dials has no `endpoint`; neither of two `lan` gateways has one; an `endpoint` is no IP literal | `built` (`test_gatewayNoEndpoint`, `test_gatewayEndpointIsAName`) |
| No link between two cloud sites | two `hcloud` sites are in one mesh group | `built` (`test_gatewayTwoCloudSites`) |
| A Lease names the holder | a gateway of a linked `hcloud` site is no candidate of a `floating-ip` instance whose `gateway` names the site; that instance has a built-in provider; its candidate is no gateway of the site | `built` (`test_gatewayCloudWithoutLease`, `test_gatewayBuiltInProvider`, `test_gatewayCandidateIsNoGateway`) |
| A gateway is a member | a machine holds `gateway` and neither `node` nor `host` | `built` (`test_gatewayIsNoMember`) |
| The mesh group is a site cluster's | `mesh.group` is set on a cluster of a fabric | `built` (nix-unit `k3s`: `test_meshGroupOnFabricRefused`) |
| Only IPv4 is offered | nothing to check: what a link admits is derived (the machines' IPv4 addresses, the IPv4 pod range), and no setting names a range | `built` (`test_gatewayLinks`, `test_gatewayExports`) |
| Not both transports | a cluster names a site and a fabric, or neither | `built` (`test_notBothTransports`, `test_transportKindIsChecked`) |

Also errors today:
`links.public` or `network4` on a `lan` site; gateways of one site
with different `port`s; settings that differ
between machines of one site; a machine that is `node` and `host`.

A warning, not an error: an `hcloud` site whose static nodes come close
to the limit (80 of 100).

## 8. Exports

| Export | Scope | Fields |
| --- | --- | --- |
| `node_transport` | machine in instance | §4.1 |
| `site_gateway` | gateway machine in instance, schema version 1 | `kind`, `group` (the cluster's mesh group), `address` (the gateway's IPv4 address on the node link), `endpoint`, `ports` (per linked site), `linkMtu`, and the site's own IPv4 ranges: `routes` (what another site routes here), `nodes` (/32 each), `pods`, `services` (never carried; for the overlap check) |

`node_transport` of a site carries two more fields for linked sites:
`site.gatewayLinks` (the machine's links to other sites; also in
`interfaces`, with their MTU) and `site.remote` (`nodes`, `pods`: the
linked sites' machines and pod ranges). The kube services read these
and nothing of `site_gateway` (D58).

`site` reads: `netif` (links, addresses, MTU), `kube_cluster` (the
site's cluster, its mesh group and ranges), the `site_gateway` of the
linked sites, `floating_ip` (which instance moves a cloud site's
gateway). A site's own `site_gateway` does not depend on another
site's.

## 9. Suites

| Suite | Proves | Stands on |
| --- | --- | --- |
| `site` (nix-unit) | the exports of both kinds, the checks of §7 that are `built`, the rule of a node's own blocks, a cluster's rendered bundle and distro flags on a site of each kind. `built` | nothing |
| `k3s-native-lan` | `proven`. Three nodes and a machine that is no node on one dual-stack LAN: every node Ready on its LAN addresses; no tunnel link, no FRR, native routing; one block per family per node from the allocator and direct node routes to them; pods across nodes on both families with their own address, the packet on the LAN with the pod addresses in its outer header; a dual-stack Service through backends on other nodes; a pod behind its node toward a machine that is no node, both families; that machine kept off pods and off the nodes' Kubernetes ports; an IfState reapply keeps the pod routes; a node's reboot keeps its blocks. Each with a control | the probe of 2026-12-19 (`specs/evidence/2026-12-19/native-probe.md`) |
| `k3s-native-hcloud` | `proven`. Three servers against a stand-in provider (a routed private network without IPv6 and with MTU 1450, a source check by sender, a routed /64 per node, a client on the internet): every node Ready on its private IPv4 and public IPv6 address with exactly the two blocks the rule gives, written by itself; no other tunnel link, no FRR, no IPv4 route between nodes; pods across nodes on IPv4 through the provider's route (dropped and counted without it) and on IPv6 inside the nodes' WireGuard link (D260), with no such packet on a card; a dual-stack Service on both families; a pod behind its node's public IPv4 address and with its own IPv6 address toward the internet; a pod's public address closed to the internet unless the pod is opened; forged sources dropped by the provider on both cards; the MTU; an IfState reapply; a node's reboot. Each with a control. Not in it: a late node, the guards under attack (step 4) | the probe of 2026-12-23 |
| `k3s-native-hostile-lan` | `proven`. A server, an agent and a machine of the same LAN that is no member and forges addresses: the source filter first on the node link and the host policy in audit mode on every node, with no audit verdict for the cluster's own flows; no port of a node open to that machine on either family (a port opened on purpose is found) and an audit verdict for what nftables drops; with a route to them no pod and no ClusterIP (an opened pod answers; the destination guard counts); a NodePort Service refused; a frame with a node's own address dropped and counted (it reaches the pod without the filter). The limits of §6.1 are asserted as they are | `k3s-native-lan`, `k3s-hostile` |
| `k3s-native-hostile-hcloud` | `proven` against the stand-in provider. Three servers, a client on the internet and a server of the private network that is no node: the rendered guards; no port of the matrix open on a public address, IPv4 or IPv6; the host policy in `audit` (a wrong policy logs audit verdicts and drops nothing), in `enforce` (the cluster's flows work; a port open in nftables is dropped by Cilium) and across an agent restart; the pod gate at the pods' public addresses, default closed; forged sources on the public card dropped and counted by the filter, by entry; the machine of the private network kept off node ports and pods | `k3s-native-hcloud`, `k3s-hostile` |
| `k3s-native-edge` | `proven` against the stand-in provider. Three servers that are each k3s server, edge border and edge backend (D150), a floating address per family moved by `floating-ip`, a client on the internet. The entry spread over the three servers on both families with the client's own address; the entry follows the ready pods; pod egress; the D173 port closure on the public link; the gate policy; the host policy in `audit` and `enforce` with BGP and BFD up; a drain move, a backend's death and the holder's death with the loss measured (`specs/edge-ecmp.md` §12). Each with a control | `k3s-native-hcloud`, `k3s-edge`, `floating-ip` |
| `k3s-native-edge-local` | `proven` against the stand-in provider. The same three servers with the entry kind `local`: the public card is a Cilium device, no edge link, no VRF, no FRR, no BGP object; every connection answered by the holder's own pod with the client's own address, both families; the holder without a ready pod refuses and no other server answers; pod egress; the node ports and the gate policy; the holder's death, after which the new holder serves. The limit of `specs/edge-ecmp.md` §11 is asserted as it is | `k3s-native-edge` |
| `site-gateway` | `proven` (k3s) against the stand-in provider. Two clusters of one mesh group: an `hcloud` site of three servers that are all gateways, a `lan` site of a server and an agent that is its gateway, a machine of the LAN that is no member, a client on the internet. One WireGuard link, held on the cloud side by the Lease's holder with the provider's routes at it, a standby silent, no tunnel inside a site; pods of each cluster reach the other's on IPv4 with their own address and no Service range crosses; nodes reach nodes and no node port; only WireGuard between the sites and the same flow in clear inside each; IPv6 gets no answer and the link refuses it; the link's MTU and the MSS clamp; the guards of §6.1 for linked sites with the LAN limit measured; the holder's death and the LAN gateway's death; an IfState reapply. Each with a control | `k3s-native-lan`, `k3s-native-hcloud`, `floating-ip` |

rke2 twins follow the k3s suites (D159).

Only a field cycle proves: the cloud controller beside an IPv6 entry in
`spec.podCIDRs`; the provider's source check (the suite's stand-in
checks by the sender's MAC: it shows that the cluster sends no source
a provider would refuse, and what happens to one that is refused); the
provider's own MTU handling; a route move (how long the provider takes
to move a route to another server, and that it takes a linked site's
range as a source from the route's server only: the suite's route hook
does both at once).

## 10. Order of build

1. external-systems/pkgs: the `native` Cilium profile. Done.
2. `site` with kind `lan`, the export, nix-unit; the kube services take
   a site instead of a fabric; `k3s-native-lan`. Done (§12).
3. Kind `hcloud` with the stand-in provider; the node's own blocks;
   `k3s-native-hcloud`. Done (§12).
4. The guards and the gate policy; `k3s-native-hostile-lan` and
   `k3s-native-hostile-hcloud` (two suites: the two kinds share no
   topology, D178). Done (§12).
5. `edge` with backends that are no fabric member (D138); servers as
   borders (D150); the entry kind per site, `ecmp` or `local` (D172);
   the `local` rule and the IPv4-only masquerade (D174).
   Probe: `specs/evidence/2026-12-23/native-border-probe.md`.
   Done for kind `hcloud` on k3s (§12, D179; `specs/edge-ecmp.md` §11
   and §12). Left: the entry of a `lan` site, the rke2 twins.
6. The gateway; `site-gateway`; the mesh group (D166). Done for one
   link between an `hcloud` and a `lan` site on k3s (§12, D180). Left:
   two cloud sites, the provider's own route API (step 7), Cilium
   ClusterMesh over the link, the roaming leaf (D164), the rke2 twin.
7. The cloud controller, the CSI driver, tokens (D154, D155, D167).
8. Elastic nodes (D156). TopoLVM for `lan` sites (D157).
9. rke2 twins. Then nodes as fabric leaves go (D160).

## 11. Open

- A second gateway on a `lan` site: one gateway is a stated limit for
  now (D170). The cluster runs on without it; only traffic to other
  sites stops.
- The block rule of §4.2 holds 256 nodes per site: the last octet
  names the block, also across two node subnets (D177). An elastic
  group in a subnet of its own needs a second rule.
- An elastic node's IPv6 block is not known at evaluation, so the
  firewall matrix and the Service sources of §4.2 do not name it
  (step 8).
- The cluster's IPv6 pod range of an `hcloud` site holds no pod and is
  still exported (`kube_cluster`): a reader that takes it for the pods'
  IPv6 sources (a mesh peer) is wrong there. IPv6 does not cross
  between clusters (D152), so nothing reads it so today.
- How a roaming leaf's address is routed inside a `lan` site whose
  nodes use the ISP's router as their default gateway. The roaming
  leaf itself (D164) did not fall out of step 6: the link is `site`'s
  own and no `routed-fabric` spine (D180), so an admin machine has
  nothing to be a leaf of. Left as designed, not built.
- A link between two `hcloud` sites: each holder moves, and neither
  knows where the other is. It needs an address that moves with the
  holder (a floating IP as the link's endpoint) or a link per gateway
  pair.
- Cilium ClusterMesh between two clusters of a mesh group: the mesh
  API's address in a private pool (D143, D166), the group's CA, the
  peers' identities at the pod guard. The link carries what it needs
  on IPv4 except a Service range.
- The holder of a cloud site's link is healthy when its node is Ready.
  Nothing probes the link itself: a holder whose WireGuard peer never
  answers keeps the Lease.
- Whether `host` needs to be a role, or whether a machine that only
  reads the site's ranges can do so from the export.

Not proven by the probe of 2026-12-23
(`specs/evidence/2026-12-23/native-border-probe.md`):

- The border guard, `notrack` and the MSS clamp of `specs/edge-ecmp.md`
  §4 items 11 to 13 on a border of a native site: rendered there, and
  the entry works through them (`k3s-native-edge`), but no suite
  attacks them on a site.
- All of it on a real provider *(to prove: a field cycle)*.

## 12. What is built

| Part | Status | Proof |
| --- | --- | --- |
| The service `site`, kind `lan`, the roles `node` and `host` | `proven` | `k3s-native-lan` (`K3S_NATIVE_LAN_OK`); nix-unit `site` |
| The export `node_transport` version 2 from netif's facts | `proven` | the same suite (the nodes' addresses, the node link as Cilium's device); `test_exportNode`, `test_exportHost`, `test_mtuFromNetif` |
| A cluster on a site: `network.site`, the `native` profile, Kubernetes IPAM, direct node routes, no BGP object | `proven` (k3s) | `k3s-native-lan`; `test_kubeCiliumNative`, `test_kubeNoPodPoolNoBgp` |
| Pods hidden behind the node toward the LAN, both families (D134) | `proven` | `k3s-native-lan` (`NATIVE_LAN_EGRESS_OK`) |
| A machine of the LAN that is no node reaches no pod (D141) and no Kubernetes port of a node | `proven` | `k3s-native-lan` (`NATIVE_LAN_OUTSIDE_OK`) |
| The checks of §7 marked `built` | `built` | nix-unit `site` |
| Kind `hcloud`, the roles `node` and `host`: the export from both netif links | `proven` (`node`, k3s); `built` (`host`) | `k3s-native-hcloud` (`K3S_NATIVE_HCLOUD_OK`); `test_hcloudExportNode`, `test_hcloudExportHost` |
| A node writes its own two pod blocks; no allocator (D148, D170, D177) | `proven` (k3s, static nodes) | `k3s-native-hcloud` (`NATIVE_HCLOUD_POD_BLOCKS_OK`, `NATIVE_HCLOUD_REBOOT_OK`); `test_podBlockRule`, `test_hcloudPodBlocksUnit`, `test_hcloudKubeDistroConfig` |
| Pods across nodes in an `hcloud` site: IPv4 by the provider's route per node, no direct node routes; IPv6 in the nodes' WireGuard link (D260) | `proven` against the stand-in | `k3s-native-hcloud` (`NATIVE_HCLOUD_PODS_OK`, `NATIVE_HCLOUD_ROUTE_OK`, `NATIVE_HCLOUD_SERVICE_OK`); `test_hcloudKubeCilium` |
| Pod egress of an `hcloud` site: IPv4 behind the node's public address, IPv6 with the pod's own | `proven` against the stand-in | `k3s-native-hcloud` (`NATIVE_HCLOUD_EGRESS_OK`); `test_hcloudKubeMasquerade` |
| A pod's public IPv6 address is closed to the internet unless the pod is opened (D132, the cluster's guard policy) | `proven` against the stand-in, one client | `k3s-native-hcloud` (`NATIVE_HCLOUD_OUTSIDE_OK`); under attack `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_GATE_OK`) |
| Sender truth of an `hcloud` site (§6) | `proven` for the stand-in's check only: the provider's own check is a field cycle's | `k3s-native-hcloud` (`NATIVE_HCLOUD_SENDER_TRUTH_OK`) |
| The MTU of an `hcloud` site | `proven` against the stand-in | `k3s-native-hcloud` (`NATIVE_HCLOUD_MTU_OK`) |
| The provider's routes written by the cloud controller (D154); elastic nodes; the route limit check; a late node | `planned` | none (steps 7, 8) |
| The role `gateway` and the export `site_gateway`; the mesh group names the linked sites (D166, D180) | `proven` (k3s) for an `hcloud` and a `lan` site | `site-gateway` (`SITE_GATEWAY_OK`: `SITE_GATEWAY_SITES_OK`, `SITE_GATEWAY_LINK_OK`); `test_gatewayExports`, `test_gatewayTransport`, `test_gatewayLinks`, `test_gatewayCluster`, `test_gatewayClean`, `test_gatewayWithoutGroup`, `test_gatewayOneSidedGroup` |
| Pods of two linked clusters reach each other on IPv4 with their own address; no Service range and no IPv6 crosses (D152) | `proven` (k3s) | `site-gateway` (`SITE_GATEWAY_PODS_OK`, `SITE_GATEWAY_IPV6_OK`) |
| A machine reaches the other site's machines, no node port there, and a pod only when it is opened | `proven` (k3s) | `site-gateway` (`SITE_GATEWAY_NODES_OK`) |
| The link is encrypted and nothing inside a site is tunnelled | `proven` | `site-gateway` (`SITE_GATEWAY_ENCRYPTED_OK`) |
| The link's MTU (underlay less 80), the pods' MTU 16 under it, the MSS clamp (§5) | `proven` on a 1500 underlay: 1420, 1404, 1380 | `site-gateway` (`SITE_GATEWAY_MTU_OK`) |
| Routes to other sites (D170): IfState static routes on a `lan` site; on an `hcloud` site every node to the provider's gateway and the provider's routes at the holder | `proven` against the stand-in's route hook | `site-gateway` (`SITE_GATEWAY_LINK_OK`, `SITE_GATEWAY_IFSTATE_OK`); `test_gatewayRoutes` |
| The holder of a cloud site's link: a Lease of `floating-ip`; the provider's routes, the link and the holder's routes move together; a standby is silent (D163) | `proven` (k3s) against the stand-in's route hook, for a holder's death | `site-gateway` (`SITE_GATEWAY_HOLDER_MOVES_OK`); `floating-ip-decider`; `test_gatewayCloudWithoutLease` |
| The LAN gateway's death: nothing crosses, each cluster works, the link returns with the gateway (the one-gateway limit, D170) | `proven` (k3s) | `site-gateway` (`SITE_GATEWAY_LAN_GATEWAY_OK`) |
| The guards of linked sites (§6.1): a gateway forwards only between its site and its links; a forged sender of a linked site | `proven` (k3s) for the rows of §6.1; the LAN limit holds as stated and is measured | `site-gateway` (`SITE_GATEWAY_GUARDS_OK`); `test_gatewayCluster` |
| A link between two `hcloud` sites; a second gateway on a `lan` site | not built: evaluation errors | `test_gatewayTwoCloudSites`, `test_gatewayTwoOnLan` |
| The provider's own route API as `floating-ip`'s provider for a gateway | `planned` (step 7): an evaluation error today | `test_gatewayBuiltInProvider` |
| Cilium ClusterMesh over the link; the roaming leaf (D164) | `planned` | none |
| The firewall matrix of a site: per link, and per family on `hcloud` (§6.1, D178) | `proven` (k3s) | `k3s-native-hostile-lan` (`NATIVE_HOSTILE_LAN_NODE_PORTS_OK`); `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_NODE_PORTS_OK`, `NATIVE_HOSTILE_HCLOUD_STRANGER_OK`); `test_hcloudMatrixLinks` |
| The source filter on a site's links (§6.1, D178) | `proven` (k3s) for what the table of §6.1 drops; the limits of §6.1 hold as stated | `k3s-native-hostile-lan` (`NATIVE_HOSTILE_LAN_FORGED_OK`); `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_FORGED_OK`); `test_siteSourceFilter` |
| The pod gate on a site under attack (D132, D141) | `proven` (k3s) | `k3s-native-hostile-lan` (`NATIVE_HOSTILE_LAN_PODS_OK`); `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_GATE_OK`, `NATIVE_HOSTILE_HCLOUD_STRANGER_OK`) |
| Cilium's host policy from the matrix, `audit` and `enforce` (§6.2, D151) | `proven` (k3s) | `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_AUDIT_OK`, `NATIVE_HOSTILE_HCLOUD_ENFORCE_OK`); `k3s-native-hostile-lan` (`NATIVE_HOSTILE_LAN_RENDERED_OK`); `test_hostPolicyFromMatrix`, `test_hostPolicyMode` |
| The audit mode of a host endpoint across an agent restart (D173) | `proven` (k3s, Cilium 1.20.5) | `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_AGENT_RESTART_OK`) |
| A provider that drops a forged sender on its private network (§6) | `proven` for the stand-in's check only | `k3s-native-hostile-hcloud` (`NATIVE_HOSTILE_HCLOUD_STRANGER_OK`); a real provider: a field cycle |
| `edge` on a site of kind `hcloud`, entry kind `ecmp`: every server border, backend and server (D138, D150, D179) | `proven` (k3s) against the stand-in | `k3s-native-edge` (`K3S_NATIVE_EDGE_OK`: `NATIVE_EDGE_ENTRY_OK`, `NATIVE_EDGE_PODS_OK`, `NATIVE_EDGE_MOVE_OK`, `NATIVE_EDGE_BACKEND_DEATH_OK`, `NATIVE_EDGE_HOLDER_DEATH_OK`); `test_hcloudEdgeConfigClean`, `test_hcloudEdgeDevices`, `test_hcloudEdgeBgp`, `test_hcloudEdgeTunnels`, `test_hcloudEdgeSessions`, `test_hcloudEdgeChecks` |
| Pod egress on a border: IPv4 behind the node's public address, IPv6 with the pod's own (D174) | `proven` (k3s) against the stand-in | `k3s-native-edge` (`NATIVE_EDGE_EGRESS_OK`); `test_hcloudEdgeOwnPods` |
| The public link of an `ecmp` border: no Cilium device, guarded by the nftables matrix (D173) | `proven` (k3s) for a client on the internet, both families | `k3s-native-edge` (`NATIVE_EDGE_PORTS_OK`) |
| The gate policy at a gated Service of the entry | `proven` (k3s): a client on the internet gets no answer, a pod of the cluster does | `k3s-native-edge` (`NATIVE_EDGE_GATE_OK`) |
| BGP and BFD on edge tunnels under the host policy, `audit` and `enforce` (D173, D179) | `proven` (k3s) | `k3s-native-edge` (`NATIVE_EDGE_AUDIT_OK`, `NATIVE_EDGE_ENFORCE_OK`) |
| The entry kind `local` on a site of kind `hcloud` (D165, D172) | `proven` (k3s) against the stand-in, with the limit of `specs/edge-ecmp.md` §11 (the open Service's NodePort answers on a public IPv6 address) | `k3s-native-edge-local` (`K3S_NATIVE_EDGE_LOCAL_OK`); `test_hcloudLocalConfigClean`, `test_hcloudLocal` |
| The entry of a `lan` site, either kind | not built as a claim: the same code, no suite | none |
| A LoadBalancer address announced to the LAN (D142) | `planned` | none |
| rke2 on a site of either kind | `built` (the same code; no suite booted it) | none; the twins are step 9 |

