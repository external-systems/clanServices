# site: machines that reach each other without a tunnel

The design of the `site` clan service (D162).

- Status: kind `lan` is `proven` (step 2 of §10; the suite
  `k3s-native-lan`, nix-unit `site`). Kind `hcloud` is `proven`
  against a stand-in provider (step 3; the suite `k3s-native-hcloud`),
  with static nodes and the provider's routes written by the suite.
  Everything else is `planned`: the role `gateway`, the cloud
  controller, elastic nodes, the guards of a native site under attack,
  the rke2 twins. The service refuses what is not built at evaluation.
  §12 lists what is built, line by line.
- Decisions D129 to D146, D148 to D170, D172 to D174, D176 and D177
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
| `gateway` | may hold the site's links to other sites (§5). On top of `node` or `host` | `site_gateway` |

Instance settings:

| Setting | Default | Meaning |
| --- | --- | --- |
| `kind` | none, required | `hcloud` or `lan` |
| `links.node` | none, required | The netif link (its logical name) that carries node traffic and IPv4 pods: the private card, or the LAN card |
| `links.public` | `null` | `hcloud` only, required there: the netif link with the routed /64. It carries the IPv6 pods |
| `network4` | none, required for `hcloud` | The network's IPv4 range. The provider checks sources inside it |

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
| `interfaces` | both links, each with its MTU | `links.node` |
| `directRoutingDevice` | `links.node` | `links.node` |
| `insideRanges` | `network4` | empty (§6) |
| `access` | `member` | `member` |
| `site.kind` | `hcloud` | `lan` |
| `site.role` | `node` or `host` | the same |
| `site.prefix6` | the node's routed /64 | null |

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
  the Nodes' `spec.podCIDRs`, and no FRR runs on a node.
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
  destination guard for the Service ranges on the node link. No source
  filter: a `lan` site has no link whose senders are true (§6).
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

## 5. The gateway

- Between sites only IPv4 crosses, through one WireGuard link per pair
  of sites, with eBGP and BFD: `routed-fabric`, whose members are the
  gateways and the roaming leaves (D137, D164).
- One gateway holds a site at a time (D163). The holder announces the
  site's ranges plainly; a standby with a longer path, as a staged edge
  entry does.
- What a site announces: its node range (`network4`, or the LAN's
  subnet), its cluster's IPv4 pod range and private pools. What it
  accepts: the same of the sites its cluster's mesh names, and the
  addresses of roaming leaves by their access (D13).
- How a node reaches another site:

| Kind | Mechanism | Who writes it |
| --- | --- | --- |
| `hcloud` | One network route per remote range, to the holder | `floating-ip`, beside the entry (D163). The ranges are known at evaluation: the export `site_gateway` lists them |
| `lan` | A static route per remote range to the gateway's LAN address | IfState, from the evaluation. With one gateway nothing moves |

- A `lan` site with two gateways needs an address that moves on the
  LAN. Not designed; a `lan` site has one gateway for now (D134).
- The private pool of a cloud cluster (D143): one more network route,
  to the holder, moved with the others.
- The remote ranges lie outside the cloud controller's cluster range,
  or it deletes them (fleet check).

## 6. Sender truth and the guards

| Question | `hcloud` | `lan` |
| --- | --- | --- |
| Can a machine of the network forge a node's address? | No: the provider drops it | Yes |
| Can it forge a pod's address? | No: only the node a route points at may send it | Yes |
| What `insideRanges` says | `network4` and the pod range are true on `links.node` | Nothing is true by the link alone |
| The kube guard (D74): who may reach the pod and Service ranges | `links.node`, pod links, loopback | the same, and the site is its own VLAN when the LAN is shared (D142) |

- IPv6 pods of an `hcloud` site arrive on `links.public`, beside the
  whole internet. The gate there is one clusterwide policy (D132) and
  the host firewall (D151), not a link. On a border with the entry
  kind `ecmp` the public link is no Cilium device: Cilium's host
  firewall does not guard it, the nftables matrix does (D173; a client
  reached the kubelet and API ports there in the probe of 2026-12-23).
  *(To prove: the guards of
  `specs/guards.md` on a node whose pods arrive on a provider's card.)*
- On a `lan` site the source filter cannot tell a node from a forger.
  A credential (the metrics certificate, a mesh's mTLS) covers what
  needs more than the VLAN.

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
| Ranges differ | the node, pod, Service or pool ranges of two sites that may meet overlap | inside one site `built`: on a `lan` site a node address inside the cluster's native-routing ranges (`test_nodeAddressInsideNativeRange`), a pool over a node address (kube). Between two sites `planned` (step 6) |
| Routes survive | a remote range or a pool lies inside the cloud controller's cluster range | `planned` |
| A gateway exists | a cluster with mesh peers in another site has no `gateway` | `planned` |
| Not both transports | a cluster names a site and a fabric, or neither | `built` (`test_notBothTransports`, `test_transportKindIsChecked`) |

Also errors today: the role `gateway` (not built);
`links.public` or `network4` on a `lan` site; settings that differ
between machines of one site; a machine that is `node` and `host`.

A warning, not an error: an `hcloud` site whose static nodes come close
to the limit (80 of 100).

## 8. Exports

| Export | Scope | Fields |
| --- | --- | --- |
| `node_transport` | machine in instance | §4.1 |
| `site_gateway` | instance | the gateway candidates; the site's own ranges; the remote ranges a node needs a route for |

`site` reads: `netif` (links, addresses, MTU), `kube_cluster` (ranges),
the `site_gateway` of other instances.

## 9. Suites

| Suite | Proves | Stands on |
| --- | --- | --- |
| `site` (nix-unit) | the exports of both kinds, the checks of §7 that are `built`, the rule of a node's own blocks, a cluster's rendered bundle and distro flags on a site of each kind. `built` | nothing |
| `k3s-native-lan` | `proven`. Three nodes and a machine that is no node on one dual-stack LAN: every node Ready on its LAN addresses; no tunnel link, no FRR, native routing; one block per family per node from the allocator and direct node routes to them; pods across nodes on both families with their own address, the packet on the LAN with the pod addresses in its outer header; a dual-stack Service through backends on other nodes; a pod behind its node toward a machine that is no node, both families; that machine kept off pods and off the nodes' Kubernetes ports; an IfState reapply keeps the pod routes; a node's reboot keeps its blocks. Each with a control | the probe of 2026-12-19 (`specs/evidence/2026-12-19/native-probe.md`) |
| `k3s-native-hcloud` | `proven`. Three servers against a stand-in provider (a routed private network without IPv6 and with MTU 1450, a source check by sender, a routed /64 per node, a client on the internet): every node Ready on its private IPv4 and public IPv6 address with exactly the two blocks the rule gives, written by itself; no tunnel link, no FRR, no route between nodes; pods across nodes on IPv4 through the provider's route (dropped and counted without it) and on IPv6 with their public address; a dual-stack Service; a pod behind its node's public IPv4 address and with its own IPv6 address toward the internet; a pod's public address closed to the internet unless the pod is opened; forged sources dropped by the provider on both cards; the MTU; an IfState reapply; a node's reboot. Each with a control. Not in it: a late node, the guards under attack (step 4) | the probe of 2026-12-23 |
| `<distro>-native-hostile` | the guards of §6: a forged pod source on the public card, a machine of the network that is no node, the internet at a pod's public address | `<distro>-hostile` |
| `site-gateway` | two sites, one link: a node reaches the other site's nodes and pods on IPv4 only; a standby announces nothing usable | `routed-fabric` |

rke2 twins follow the k3s suites (D159).

Only a field cycle proves: the cloud controller beside an IPv6 entry in
`spec.podCIDRs`; the provider's source check (the suite's stand-in
checks by the sender's MAC: it shows that the cluster sends no source
a provider would refuse, and what happens to one that is refused); the
provider's own MTU handling; a route move.

## 10. Order of build

1. external-systems/pkgs: the `native` Cilium profile. Done.
2. `site` with kind `lan`, the export, nix-unit; the kube services take
   a site instead of a fabric; `k3s-native-lan`. Done (§12).
3. Kind `hcloud` with the stand-in provider; the node's own blocks;
   `k3s-native-hcloud`. Done (§12).
4. The guards and the gate policy; `<distro>-native-hostile`.
5. `edge` with backends that are no fabric member (D138); servers as
   borders (D150); the entry kind per site, `ecmp` or `local` (D172);
   the `local` rule and the IPv4-only masquerade (D174).
   Probe: `specs/evidence/2026-12-23/native-border-probe.md`.
6. The gateway; `site-gateway`; the mesh group (D166).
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
  nodes use the ISP's router as their default gateway.
- Whether `host` needs to be a role, or whether a machine that only
  reads the site's ranges can do so from the export.

Not proven by the probe of 2026-12-23
(`specs/evidence/2026-12-23/native-border-probe.md`):

- BGP and BFD on the edge tunnels while a host policy is enforced
  *(to prove: the first suite with the real `edge` service on a native
  site)*.
- The audit setting of a host endpoint across an agent restart (D173)
  *(to prove: the same suite; upstream says it is lost)*.
- The border guard, `notrack` and the MSS clamp of `specs/edge-ecmp.md`
  §4 items 11 to 13 on a border of a native site.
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
| Pods across nodes in an `hcloud` site: IPv4 by the provider's route per node, IPv6 public, no direct node routes | `proven` against the stand-in | `k3s-native-hcloud` (`NATIVE_HCLOUD_PODS_OK`, `NATIVE_HCLOUD_ROUTE_OK`, `NATIVE_HCLOUD_SERVICE_OK`); `test_hcloudKubeCilium` |
| Pod egress of an `hcloud` site: IPv4 behind the node's public address, IPv6 with the pod's own | `proven` against the stand-in | `k3s-native-hcloud` (`NATIVE_HCLOUD_EGRESS_OK`); `test_hcloudKubeMasquerade` |
| A pod's public IPv6 address is closed to the internet unless the pod is opened (D132, the cluster's guard policy) | `proven` against the stand-in, one client | `k3s-native-hcloud` (`NATIVE_HCLOUD_OUTSIDE_OK`). Under attack: step 4 |
| Sender truth of an `hcloud` site (§6) | `proven` for the stand-in's check only: the provider's own check is a field cycle's | `k3s-native-hcloud` (`NATIVE_HCLOUD_SENDER_TRUTH_OK`) |
| The MTU of an `hcloud` site | `proven` against the stand-in | `k3s-native-hcloud` (`NATIVE_HCLOUD_MTU_OK`) |
| The provider's routes written by the cloud controller (D154); elastic nodes; the route limit check; a late node | `planned` | none (steps 7, 8) |
| The role `gateway`, `site_gateway` | `planned` | an evaluation error today (`test_gatewayNotBuilt`) |
| A forged source on a `lan` site, the guards of §6 under attack | `planned` | `<distro>-native-hostile` (step 4) |
| A LoadBalancer address announced to the LAN (D142) | `planned` | none |
| rke2 on a site of either kind | `built` (the same code; no suite booted it) | none; the twins are step 9 |

