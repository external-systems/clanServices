# The production target

What the owner wants the services to be before the first production
cluster, what that changes, and what is still open.

- Status: **rounds 1 and 2 answered.** The owner said yes to Q1 to Q24
  on 2026-12-23: they are D148 to D169 in `specs/decisions.md`,
  `planned` but D149 (`built`, PR #105) and D161 (`built`). The probe of
  2026-12-23 gave D172 to D174. No clause of `specs/data-plane-contract.md` changes
  until a suite proves the part it needs.
- Date: 2026-12-23 (owner's statement; review of the same day).
- It built on `specs/native-sites.md` (D129 to D139; gone with D300, git keeps it) and on the draft
  PR #95 (D140 to D146, the VM probe of 2026-12-19).
- A sentence marked *(to check)* is a claim nobody proved.

## 1. What the owner stated

| # | Statement |
| --- | --- |
| S1 | Cilium native routing, dual-stack inside and edge ECMP are hard requirements for every cluster. |
| S2 | Every machine is dual-stack: it has an IPv4 and an IPv6 address. The home network too. CLAT, Jool and NAT64 are no longer needed. |
| S3 | Inside the Hetzner Cloud cluster nothing is tunnelled: pod traffic between nodes is as fast as the network. A tunnel there costs 7 to 10 Gbit/s down to about 1. |
| S4 | Ingress may be tunnelled: the return path of edge ECMP needs it. |
| S5 | Between clusters, traffic runs in encrypted WireGuard tunnels (`routed-fabric`). |
| S6 | Public addresses are LoadBalancer pools: a cloud floating IPv4, a floating IPv6 subnet, and a routed subnet of a Robot machine. A Service takes an address from them. The client's address is kept. |
| S7 | Every node is a router: each node can be an edge ECMP border for the Services behind it. |
| S8 | A Robot machine's routed subnet can serve a Service of the Hetzner Cloud cluster. |
| S9 | The cloud cluster runs its provider's cloud controller: node lifecycle and the routes controller. The routes carry Cilium's native routing. |
| S10 | The cloud cluster is k3s with Hetzner's cloud controller and CSI driver. |
| S11 | Cilium's host firewall, CiliumNetworkPolicies and clusterwide policies guard the cluster from its workloads and from the internet. |
| S12 | Elastic nodes: Karpenter (preferred) or Cluster Autoscaler. |
| S13 | Cluster Mesh joins the cloud cluster, a Robot bare-metal cluster and on-prem clusters in DFW. |
| S14 | TopoLVM is a first-class CSI driver of this repo: tested and deployed here. `lvmd` is a package of external-systems/pkgs and runs on the host. |
| S15 | Host networking is `netif` (IfState) on every machine. |
| S16 | An admin machine reaches Service addresses, ClusterIPs and pod addresses directly. |
| S17 | Safe by default: a bad configuration is an evaluation warning or error. |
| S18 | Suites prove behaviour while the shape moves. They become regression checks once the shape is stable. No interface versions yet. |

## 2. The fleet it is for

| Site | State | Shape |
| --- | --- | --- |
| Hetzner Cloud, the first production cluster (a private infra clan of the owner) | Servers run, on the bare org image. Not in production use | Three k3s servers in one location, schedulable, no workers. Each has a public IPv4, a public IPv6 /64 and a private IPv4. One floating IPv4, one floating IPv6 /64. No edge nodes |
| Hetzner Robot | Planned | A bare-metal cluster of its own; routed subnets |
| On-prem, DFW | Planned | Clusters on a LAN |
| Home | Planned | A router, personal devices, dual-stack |

The test bed is external-systems/infrastructure. It holds the field
cycles, and an inventory of the design before native sites (rke2, the
fabric on every node, NAT64).

## 3. What the target changes

| Statement | It changes | In code today |
| --- | --- | --- |
| S2 | D67, D107 (IPv4 only on edge nodes), D133 (IPv4 out through the holder), `specs/gateway.md` (NAT64, CLAT), UC1 "IPv6-mostly", T3, T5 | Removed (D149, PR #105). Was: `nat-gateway`, `lib/gateway/{nat64,clat}*`, 11 suites, two checks: about 7,500 lines of code and tests, 1,100 of spec and docs (§7) |
| S3, S9 | D72, D76, D83, D84, D105 (the fabric is the only transport), D115 (lifecycle controller only), DP-K16 (no external mode), contract §6.1 | `network.fabric` is required; every node address, link, MTU and AS number comes from the fabric's export. Both distros set `disable-cloud-controller`; the flag list refuses `cloud-provider`. The Cilium profile these services render is multi-pool, with no host firewall; pkgs now also ships the `native` profile (Kubernetes IPAM, the host firewall on), which no service uses yet |
| S7 | D108 (a few edge nodes, managers private), `specs/native-sites.md` §2 ("an edge node is no kube node") | A border may be a kube node (the self link). A border's uplink is no Cilium device |
| S8 | D139 as far as it is read as "Robot never serves a cloud cluster" (it speaks of nodes) | A border may sit outside the cluster. A backend must be a fabric member (D138 plans to lift it) |
| S10, S14 | D39, D88, `SPEC.md` §3.3 and §5 (storage and CSI are day-2), contract §6.1 ("CSI is day-2") | No CSI, TopoLVM or `lvmd` in these services. pkgs ships the artifacts: TopoLVM, `lvmd`, Hetzner's cloud controller and CSI driver, the snapshot controller |
| S11 | The node gate today is the NixOS nftables matrix and `lib/guards` | Cilium's host firewall is off |
| S12 | D112 (stands), D139 (stands) | Nothing. The org image reads no user data |
| S13 | D54 ("the mesh group is the fabric instance") | Peers dial a VIP of the fabric pool |
| S16 | D13, T19 (stand); D137 (a roaming leaf to the site gateway) | An admin is a fabric leaf of a spine |

What stands as it is: LB-IPAM pools only (T14), `externalTrafficPolicy:
Local` (T16), the exposure guards (D78), one bundle and one writer
(D40, D85), Nix owns Cilium (D43), cloud is additive (D119), IfState
only (D61), one cluster per site (D106).

## 4. Facts that bound the design

Measured on Hetzner Cloud (`specs/evidence/2026-12-17/field-hetzner.md`)
unless a source is named.

| # | Fact |
| --- | --- |
| B1 | The private network carries IPv4 only. MTU 1450. |
| B2 | A server may send, on the private network, from its own address and from a range a network route points at this server. On public IPv6 it may send from its own /64 only. |
| B3 | A network route has one gateway. Moving it is a delete and a create: about 8 s. |
| B4 | A floating address or subnet is routed to one server at a time. |
| B5 | Any tunnel between two cloud servers runs at 1 to 2 Gbit/s, encrypted or not. No tunnel: 8 to 12. |
| B6 | The cloud firewall filters inbound by source and port, never by destination. A pod's IPv6 address and its node's share one /64. |
| B7 | A network holds at most 100 routes and 100 attached servers and load balancers (Hetzner's documentation, "Networks", read 2026-12-23). |
| B8 | Hetzner's routes controller makes IPv4 routes only and deletes every route inside its cluster range that is no node's. It logs an error per IPv6 block every 30 s. A pod range outside the network's range works (cycle 5). |
| B9 | Cilium in Kubernetes IPAM mode reads a node's blocks from `spec.podCIDRs` only. A node may write them once, with its kubelet identity (PR #95). |
| B10 | Robot switches a failover address in 90 to 110 s (Hetzner's documentation). |
| B11 | The org image's root partition fills the disk. There is no volume group. |
| B12 | Karpenter has no provider for Hetzner from Karpenter's or Hetzner's own projects. Several community providers exist, each calls itself alpha or is a fork of another (GitHub, read 2026-12-23). Cluster Autoscaler ships a Hetzner provider *(to check: its state for the pinned Kubernetes minors)*. |

## 5. What the review found

Each finding is a reason for a question of §8.

| # | Finding |
| --- | --- |
| R1 | **Form B of PR #95 cannot run on Hetzner Cloud.** ULA pods need a path between nodes for IPv6. The private network has none (B1) and the public side drops a ULA source (B2). Without a tunnel, IPv6 pods take a slice of the node's public /64: form A. |
| R2 | **Form A needs the cloud firewall open for IPv6.** Pod traffic between nodes on IPv6 arrives on the public card (B6). A rule per node's /64 changes with every node, so the rule is "IPv6 from anywhere", and the gate is the host firewall and one clusterwide policy (D132). SSH on a node's IPv6 address is then guarded by the host alone. |
| R3 | **An entry is as fast as a tunnel.** Edge ECMP forwards over one WireGuard link per border and backend (S4). All traffic of an entry passes its holder both ways, at 1 to 2 Gbit/s in total (B5). Only a backend on the holder itself is reached without a tunnel. Spread over more entries (one per border, names by DNS) adds capacity; one entry does not. |
| R4 | **"Every node is a border" was unproven beside form A and the host firewall; the probe of 2026-12-23 proved it in VMs (D150 holds; D172 to D174).** A border's uplink is no Cilium device (`specs/edge-ecmp.md` §4 item 1). On a node of a native `hcloud` site the uplink carries the IPv6 pods and is the link Cilium's host firewall would guard. The border's own pods leave through the self link and a masquerade; public IPv6 pods must not be masqueraded. Field cycle 2 ran borders as tainted nodes with no workloads. With three managers and no edge nodes, every node is server, border and backend at once. |
| R5 | **IPv6 between pods of two clusters is not encrypted and cannot be sent through a gateway.** Public IPv6 pods reach each other directly (cycle 5: 8.5 to 12.3 Gbit/s). S5 asks for WireGuard between clusters. A cloud node has no IPv6 path to its gateway but the public one (B1), so IPv6 cannot be steered into the link. IPv4 can (a network route per remote range). |
| R6 | **A cloud cluster holds fewer than 100 nodes** (B7): one route and one attachment per node, less the routes to other sites and to a private pool (D143). |
| R7 | **A Robot border for a cloud cluster is close.** The code lets a border sit outside the cluster. Missing: a backend without a fabric membership (D138), and for a Robot failover address a lock that is no Kubernetes Lease of the cloud cluster (D136 `peers`). A `routed` subnet needs neither mover nor lock. One machine holds one `edge` instance today; a Robot machine that is a border for two clusters needs that lifted. |
| R8 | **The mesh has no transport-free group.** The mesh group is the fabric instance and peers dial a fabric-pool VIP. Native sites need a mesh group of their own and a way to reach the mesh API of a site: D143's routed private pool inside a site, the gateways between sites. |
| R9 | **Two firewalls would guard one node.** The nftables matrix works before Cilium runs and covers a link that is no Cilium device. Cilium's host firewall covers Cilium devices only, and a wrong host policy locks a node out. S11 asks for the host firewall; the matrix cannot simply go. |
| R10 | **TopoLVM has no disk on the cloud servers** (B11). They were never installed and are never reinstalled (the infra clan's rule). A volume group there is an attached Hetzner volume, which the provider's CSI driver already serves. On Robot and on-prem, disko makes the volume group. |
| R11 | **TopoLVM needs no cert-manager and no scheduler extender**: storage capacity tracking is its default, and the pod webhook stays off. `lvmd` as a host unit is a supported mode (`lvmd.managed: false`). |
| R12 | **Every cloud piece holds a token for the whole project**: the cloud controller, the CSI driver, `floating-ip`, the autoscaler. Hetzner has no narrower token. The bundle is built in the store, so these Secrets need a path that is no store path (as the Hubble certificates have). |
| R13 | **The Cilium profile is one committed manifest in pkgs.** A native site needs Kubernetes IPAM, direct node routes on a LAN, the host firewall and other native ranges: a second profile in pkgs, and bundle checks per profile. pkgs comes first. |
| R14 | **Nothing reads user data.** An elastic node needs an image that takes the join token, the CA and the API servers from it, and writes its own pod blocks (form A) before the agent starts. |
| R15 | **The fabric as a node transport may have no user left.** If every cluster is a native site (S1, S3), no node is a fabric leaf. `routed-fabric` keeps the site gateway and the roaming leaf (D137). The node path, its BGP session to `::1`, the fabric pool and most of `<distro>-data-plane` then describe nothing the owner runs. |
| R16 | Open from the review of 2026-12-08: a public address is declared three times (entry, pool, mover) with no pool-equals-entry check (its R16); two BGP and BFD sessions per edge tunnel (its R30). |
| R17 | A floating IPv6 /64 as one pool is far over the 1024 addresses per family of DP-F5. A public pool is no fabric space, so the bound may not apply; the assertion has to say so. |

## 6. The shape the statements describe

Not decided. It is what §8 asks about, in one picture.

```text
              internet
                 |
   floating IPv4, floating IPv6 /64            a Robot routed subnet
                 |  (one holder, moved)                 |
        +--------+---------+                     Robot machine
        |  m0    m1    m2  |  <-- edge tunnels --  (border, outside
        |  server, border, |      (WireGuard,       the cloud cluster)
        |  backend         |       public)
        |  + elastic nodes |
        +---+----------+---+
            |          |
   private network     public IPv6
   IPv4 pods: one      IPv6 pods: a slice of
   route per node      each node's own /64
   (cloud controller)  (no route object)

   site gateway (a manager, the holder)
        |  WireGuard, eBGP, BFD
   Robot cluster's gateway, on-prem gateway, an admin's laptop
```

## 7. Cleanup this target allows

The owner approved each line (the question named); each is a PR of its
own. The last column says what is done.

| What goes | Size | Approved by | State |
| --- | --- | --- | --- |
| `services/nat-gateway`, `lib/gateway/{nat64,clat,clat-follow,nat64-health,beacon}*`, the suites `nat-gateway*` (6), `netif-v6only`, `<distro>-clat`, the v6-only half of `<distro>-v6only` (its join, CIS and FRR-failure phases move), `checks.jool-available`, `checks.clat-follow`, the `Nat64Withdrawn` alert, the router's `pref64` | about 7,500 lines | Q2 | done (D149, PR #105) |
| `specs/gateway.md` NAT64 and CLAT parts, D67, D69, D71, the Jool facts of `upstream-facts.md`, `documentation/docs/gateway/nat-gateway.md` | about 1,100 lines | Q2 | done (D149, PR #105) |
| `specs/elastic-leaves.md` (replaced by native sites; D112 and D117 to D120 keep their rows) | 255 lines | Q14 | done (D161) |
| `specs/part2-plan.md` (part 2 merged as PR #56; its §9 moves to an open list) and `specs/review-2026-11-29.md`, `review-2026-12-01.md`, `review-2026-12-08.md` (their open items: R16 above) | about 1,080 lines | Q14 | done (D161): the open items are in the area files |
| The old `§6.x` section numbers in code comments and the two mapping tables | scattered | Q14 | open |
| Nodes as fabric leaves: the fabric export as the kube services' only source, the `::1` session, the fabric pool, the leaf half of `routed-fabric` | most of `lib/kube-cluster` changes | Q13 | open |
| external-systems/infrastructure: its plan, inventory and fleet of the design before native sites (rke2, NAT64) and the decisions they rest on | its own PR | Q14 | not checked here |
| external-systems/pkgs: "NAT64 gateway" and the fabric over the private network in `terranix-design.md`; "not yet started on Hetzner" in `nixos-cloud-image.md` | its own PR | Q14 | not checked here |

Stale and fixed by this file's PR: the decision id D129 was used twice
(the tailnet as a clan network is D147 now), and four files named four
different id ranges.

## 8. Open questions

Round 1, answered: the owner said yes to every recommendation
(2026-12-23). The decision each became is in the last column.

| # | Question | Recommendation, accepted | Decision |
| --- | --- | --- | --- |
| Q1 | Pod blocks in an `hcloud` site: form A (the node writes both blocks; IPv6 pods are a slice of its public /64; the cloud firewall lets IPv6 in)? | Yes. Form B cannot run there (R1). Prove the cloud controller beside an IPv6 entry in `spec.podCIDRs` in a field cycle first (B8) | D148 |
| Q2 | Remove NAT64, CLAT and Jool everywhere: the `nat-gateway` service, the v6-only suites, D67, and D133's IPv4 exit through a holder; every node, elastic ones too, has a public IPv4? | Yes. `router` stays (zones, NAT44, prefix delegation) | D149 |
| Q3 | In the first production cluster the three managers are servers, borders and backends, with no edge nodes; elastic nodes are backends at most, never borders? | Yes, after a VM suite proves a border that is a node of a native site (R4). The fallback is two small edge nodes. Probe done (`specs/evidence/2026-12-23/native-border-probe.md`): a server can be server, border and backend, so D150 holds; no fallback needed | D150, D172 to D174 |
| Q4 | The node gate: keep the nftables matrix and the guards as the gate that always holds, and add Cilium's host firewall with policies rendered from the same matrix, in audit mode first? | Yes (R9). One source for both, so they cannot disagree | D151 |
| Q5 | Between clusters only IPv4 crosses, in the gateways' WireGuard links; the gate policy admits a mesh peer on IPv4 only, and a global Service is IPv4? | Yes: S5 says encrypted, and Robot and on-prem pods are ULA, so direct IPv6 would only ever join two cloud sites. The price is a tunnel's speed between clusters (R5) | D152 |
| Q6 | A Robot machine is a border for the cloud cluster with `routed` subnets first; a Robot failover address later? | Yes (R7) | D153 |
| Q7 | The cloud controller runs in full form with the kubelet in external mode: node, lifecycle and routes controllers on, the Service controller off (no provider load balancer from a Service)? | Yes. A provider load balancer hides the client's address and costs money. This rewrites D115 and DP-K16 | D154 |
| Q8 | Nix owns what touches the host or holds a provider token: the cloud controller, the provider's CSI driver, TopoLVM with `lvmd` on the host. Each is off unless the cluster names it. Everything else stays day-2? | Yes. This rewrites D39 and D88 for these three. The autoscaler's controller stays day-2 (D118); its node image and user data are ours | D155 |
| Q9 | Elastic nodes: build the node side once (image, user data, own pod blocks) so both autoscalers can use it, and run Cluster Autoscaler first; Karpenter follows when one provider is stable? | Yes (B12). The owner prefers Karpenter; no provider is ready to depend on | D156 |
| Q10 | TopoLVM is for Robot and on-prem, where disko makes the volume group; the cloud cluster uses Hetzner's CSI driver and gets TopoLVM only on an attached volume, later? | Yes (R10) | D157 |
| Q11 | Accepted limits: under 100 nodes per cloud cluster (R6); project-wide tokens in the cluster, one token per component so each can be revoked alone (R12); an entry at a tunnel's speed (R3)? | Yes, stated as limits in the contract | D158 |
| Q12 | Order: prove native sites on k3s first, rke2 follows before the design is called stable; the first real cluster is the test stack of external-systems/infrastructure in the shape of the production cluster, then the production cluster alone, then the Robot cluster with the mesh and its borders, then on-prem and home? | Yes | D159 |
| Q13 | Every cluster is a native site, so nodes as fabric leaves are removed once the native suites prove the same behaviour; `routed-fabric` keeps the site gateway and the roaming leaf? | Yes (R15). One model instead of two. It is the largest deletion and the largest risk: the home router as a node (UC2) and a laptop cluster (UC5) become one-node sites | D160 |
| Q14 | Delete the finished history of §7 from the tree (git keeps it), with the open items moved into the files that own them? | Yes | D161 |

Round 2, answered: the owner said yes to each (2026-12-23).

| # | Question | Decision |
| --- | --- | --- |
| Q15 | A clan service `site` (kinds `hcloud`, `lan`) is the second provider of `node_transport` and owns the gateway, the ranges of other sites and the private pool's route? | D162 |
| Q16 | A server holds the site gateway; `floating-ip` picks it with the Kubernetes Lease and moves entry, cross-site routes and private pool route together? | D163 |
| Q17 | An admin is a roaming leaf to the site gateway: pods and ClusterIPs on IPv4, LoadBalancer addresses on both families? | D164 |
| Q18 | An entry may be local: the holder's own backends only, no tunnel, no spread, if the probe shows it works? | D165; the probe showed it works, as an entry kind per site (D172) |
| Q19 | A cluster names its mesh group; the mesh API is a private pool address, on IPv4? | D166 |
| Q20 | A provider token is a clan var per component, written as a Secret by a oneshot on the servers? | D167 |
| Q21 | The public pool is derived from the edge entry; the 1024 bound is for private pools? | D168 |
| Q22 | Static addresses from the facts on a static cloud server, no DHCP; the first deploy is a boot? | D169 |
| Q23 | PR #95 merges once it names D148 as the decision of its open form; the test bed's old draft is closed after its field checks and decisions move to a fresh PR? | no row: repo work |
| Q24 | This session the review may merge its own PRs in clanServices, pkgs and infrastructure once `check` is green and the touched suites passed? | no row: a session grant |

Round 3 opens with the results of the first native suites. The probe
of 2026-12-23 is done (`specs/evidence/2026-12-23/native-border-probe.md`):
D172 (the entry kind per site), D173 (what Cilium's host firewall
guards on a border), D174 (the `local` rule, IPv4-only masquerade).
The owner also confirmed TopoLVM's scoring choice (D175).

## 9. What each repo owes

| Repo | Work |
| --- | --- |
| external-systems/pkgs | Shipped: the `native` Cilium profile (R13); the pinned artifacts TopoLVM, `lvmd`, Hetzner's cloud controller and CSI driver, the snapshot controller. Still owed. In the hcloud module: an inbound IPv6 rule, a label or subnet for elastic nodes, the network's name as a fact *(to check: what the cloud controller and the autoscaler need)*. An image that reads user data (R14). A Robot provider for the fleet |
| clanServices | The answers of §8 as decision rows and contract clauses; then the site kinds, service by service, each with its suite (`specs/native-sites.md` §9) |
| external-systems/infrastructure | The test stack in the shape of the production cluster; the field checks as scripts (D120) |
| The production infra clan | `clan.inventory.instances`, the clan's vars and sops key, the fleet checks module; a planned change of the cloud firewall (Q1). No object is replaced by any of it *(to check with `plan`)* |
