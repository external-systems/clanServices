# site: machines that reach each other without a tunnel

The design of the `site` clan service (D162).

- Status: `planned`. No code. Decisions D129 to D146, D148 to D170 and
  D172 to D174 (`specs/decisions.md`); the reasons are in
  `specs/native-sites.md` and `specs/production-target.md`.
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
| IPv6 pods | a slice of the node's public /64 (D148) | a block of the cluster's ULA range; hidden behind the node on the way out (D134) |
| Who gives a node its blocks | the node itself (D148) | the allocator |
| Elastic nodes | yes (D139) | no |
| MTU | the private link's (1450) for both families | the LAN's |
| Size | fewer than 100 nodes (D158) | no limit of ours |

- A one-machine cluster (a laptop, a home router) is a `lan` site with
  one node (D160). It needs no route to another node.

## 3. Roles and settings

| Role | A machine that | Exports |
| --- | --- | --- |
| `node` | is, or may become, a node of the site's cluster | `node_transport` |
| `host` | is on the site's network and is no node: the monitoring server, a clan machine that pods push to | `node_transport` with `access = "member"` |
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
| `endpoint` | the public address | the LAN address |
| `interfaces` | both links, each with its MTU | `links.node` |
| `directRoutingDevice` | `links.node` | `links.node` |
| `insideRanges` | `network4` | empty (§6) |
| `access` | `member` | `member` |
| `site.kind` | `hcloud` | `lan` |
| `site.prefix6` | the node's routed /64 | null |

### 4.2 What the kube services do with it

- Node address, HAProxy members, certificate names, the firewall
  matrix: from `ipv4` and `ipv6`, as today.
- Cilium: the `native` profile of external-systems/pkgs; `devices` and
  the MTU from `interfaces`; direct node routes on for `lan`, off for
  `hcloud`.
- The pod blocks of a node in an `hcloud` site (D148). A unit that runs
  before the agent writes both blocks into `spec.podCIDRs` of its own
  Node, with the kubelet's identity. A second write is refused by the
  API, so the unit only ever sets an empty field.
  - IPv4: block number N of the cluster's range, where N is the host
    part of the node's address in the node subnet. Two nodes of one subnet cannot get
    one block. The node subnet is a /24 at most (eval).
  - IPv6: one /80 of `site.prefix6`.
  - A static node takes both from the evaluation. An elastic node
    reads its address and its /64 from the metadata service (D169).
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

| Check | Error when |
| --- | --- |
| One site per machine | a machine has a role in two instances |
| One cluster per site | two kube instances name one site |
| Whole cluster in one site | a member of a cluster is no `node` of the site it names |
| Static addresses | a static node's site link has DHCP addressing, or no address of a needed family |
| `hcloud` links | `links.public` is unset, or a node's public link has no /64 |
| `hcloud` size | the node subnet is wider than a /24; static nodes plus routes to other sites and pools exceed the network's route limit |
| Ranges differ | the node, pod, Service or pool ranges of two sites that may meet overlap |
| Routes survive | a remote range or a pool lies inside the cloud controller's cluster range |
| A gateway exists | a cluster with mesh peers in another site has no `gateway` |
| Not both transports | a cluster names a site and a fabric |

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
| `site` (nix-unit) | the export per kind, every check of §7 | nothing |
| `k3s-native-lan` | a `lan` site: pods across nodes on both families with their own address, a dual-stack Service, a machine that is no node kept off pods | the probe of 2026-12-19 (`specs/evidence/2026-12-19/native-probe.md`) |
| `k3s-native-hcloud` | an `hcloud` site against a stand-in provider (routes per node, the source check, a routed /64, no IPv6 on the private side): the node's own blocks, public IPv6 pods, the gate policy, a late node that changes nothing on the others | the probe of 2026-12-23 |
| `<distro>-native-hostile` | the guards of §6: a forged pod source on the public card, a machine of the network that is no node, the internet at a pod's public address | `<distro>-hostile` |
| `site-gateway` | two sites, one link: a node reaches the other site's nodes and pods on IPv4 only; a standby announces nothing usable | `routed-fabric` |

rke2 twins follow the k3s suites (D159).

Only a field cycle proves: the cloud controller beside an IPv6 entry in
`spec.podCIDRs`; the provider's source check; a route move.

## 10. Order of build

1. external-systems/pkgs: the `native` Cilium profile.
2. `site` with kind `lan`, the export, nix-unit; the kube services take
   a site instead of a fabric; `k3s-native-lan`.
3. Kind `hcloud` with the stand-in provider; the node's own blocks;
   `k3s-native-hcloud`.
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
- The node subnet rule of §4.2 holds 254 nodes per /24. An elastic
  group in a subnet of its own needs a second rule.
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
