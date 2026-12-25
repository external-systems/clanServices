# clanServices: use cases, fleet shape and words

The owner's use cases (2026-11-30). Every clause of
`specs/data-plane-contract.md` serves one of them. A feature that
serves none is a candidate to delete. Status words are those of the
contract §1.

## 1. The goal

A data plane contract that is safe, stable, efficient and usable, and
that can be enforced:

- FRR on every machine. BGP carries reachability.
- WireGuard links between machines: one flat layer-3 network per clan
  (one fabric per clan).
- Cilium native routing. No overlay inside the fabric.
- Kubernetes Services announced by BGP. Public addresses reach a
  cluster through `edge` borders; a public pool is no fabric space
  (DP-K29).
- IfState renders static networking. NetworkManager only in modes that
  need a desktop's ad hoc networking.
- NixOS specialisations (modes) change what a machine is, by reboot.

"Efficient" is the owner's meaning of "performant": packets take the
shortest path the design allows, nothing loops, nothing is encrypted
or encapsulated twice, and the fabric adds no avoidable CPU or delay.
It is not a raw throughput number.

## 2. Words

| Word | Meaning |
| --- | --- |
| hrobot | A Hetzner bare-metal machine (Robot). |
| hcloud | A Hetzner Cloud VM. |
| Underlay | The links a machine has before the fabric: provider network, LAN, Wi-Fi. |
| Fabric | The clan's one routed network: WireGuard links, FRR, BGP. |
| Spine | A fabric machine that relays between fabric links. Always clan-managed and always on. |
| Leaf | A fabric machine that never relays. It dials its spines. |
| Access | What routes a leaf is sent: `member` (fabric addresses), `client` (plus LoadBalancer addresses), `admin` (plus pod and ClusterIP addresses). |
| Mode | A NixOS specialisation of a machine. Changed by reboot only. |
| Zone | A segment behind a router (trusted, IoT, guest). Default deny between zones. |
| Entry address | A public address that reaches a cluster by edge ECMP (`specs/edge-ecmp.md`). `routed`: the provider routes it to one border, which is its only way in. `floating`: a mover moves it between borders. `translated`: the home ISP prefix rewritten to a ULA pool. |
| Floating address | A public address a provider can move between machines by an API call. The `floating-ip` service does that. |
| Entry machine | A machine that takes public traffic for an `ingress` instance: Traefik as a host service, on a cluster node or not (`specs/ingress.md`, planned, D182). |
| Dual-stack | Every machine has an IPv4 and an IPv6 address, the home network too (D149). |
| Sender truth | A packet's source address proves which class of machine sent it. |
| Efficient | See §1. |

## 3. Use cases

| Id | Use case | Machine classes (`specs/netif.md` §2) | Evidence today | Open |
| --- | --- | --- | --- | --- |
| UC1 | A Hetzner RKE2 cluster of hcloud VMs and hrobot machines, dual-stack (D149). Public ingress by edge ECMP: entry addresses (a routed block, a Hetzner failover IP or subnet, a floating IPv6 subnet) spread over the nodes with a ready backend. | U4, U5, U6, U19 | `rke2-join`, `rke2-data-plane`, `rke2-hostile` | Part 2 builds it: `<distro>-edge`, `<distro>-join` with two machine classes, the `floating-ip` suite. |
| UC2 | A home router that replaces the ISP box (AT&T fiber, ONT SFP+ stick), is a Kubernetes node, serves segmented zones over VLANs to switches and access points, and announces Service addresses into the fabric with ECMP to the home clusters. | U3, U8, U9, U17, U20 | `router`, `router-kube` (k3s), `gateway-wan` (MAC override, VLAN 0), `netif-dhcp` (prefix delegation) | The router as an rke2 node. A public address for a Service at home (U17). The forward table on a router. AT&T's prefix delegation on real hardware. |
| UC3 | Personal devices that are fabric clients (`client` or `admin`), switchable by mode, on networks never seen before. | U1, U2, U12 | `routed-fabric`, `hostile-fabric` (access levels), `netif-modes` (a fabric leaf in one mode, Wi-Fi), `netif-hotplug` | A leaf behind NAT on an unknown network, and roaming. Reaching another cluster's pods and Services from that leaf in one test. |
| UC4 | A Steam Deck: default mode gamescope (Jovian, NetworkManager); `developer` mode with the normal kernel and a fabric client. | U1 | `netif-modes` (Wi-Fi too), `netif-desktop` | Jovian and gamescope cannot run in a VM. |
| UC5 | Developer machines with KDE: a gaming default mode, a `developer` mode (fabric client), a `kubernetes` mode (single-node cluster with ClusterMesh). | U2, U10, U12 | `netif-modes`, `k3s-modes`, `NETIF_MODES_SWITCH_REFUSED_OK` (a live switch into another mode is refused) | none (a "Kubernetes off" mode for servers is dropped: T9) |
| UC6 | Clan machines outside Kubernetes that serve it: Prometheus, Grafana, Headscale as systemd services. They scrape node ports (a typed scrape allowance); pods push to them (an exported host service). No host scrapes a pod (owner 2026-12-05). An `admin` leaf reaches every pod and ClusterIP (T19). | U4, U6 | `monitoring`, `<distro>-hostile` (host-service phases), `headscale` | Fronting them on a public name: the `ingress_backend` export (`specs/ingress.md` §7, planned, D190). |

## 4. Decided by the owner (2026-11-30)

- One fabric per clan. Home and cloud are one fabric.
- Public ingress is edge ECMP (T25, `specs/edge-ecmp.md`): a border
  forwards an entry address over edge tunnels to every node with a
  ready backend. A `routed` entry's border is its only way in; a
  `floating` entry moves between borders. Hetzner does not peer BGP;
  BGP carries the entry inside the edge tunnels only.
- Outside-facing Services use `externalTrafficPolicy: Local`; ingress
  controllers run on every node.
- A floating address is moved by its own clanService, `floating-ip`
  (T24). It is not part of the kube services.
- `client` and `admin` are both wanted. Some devices are `admin`, most
  are `client`.
- Names are day-2: external-dns writes records to Cloudflare. Machines
  resolve through their gateway or Cloudflare. No member DNS (D22).
- Tailscale stays, beside the fabric. Headscale runs on a UC6 machine.
- Modes change by reboot. A live switch into another mode stays refused.
- Wi-Fi access points are separate devices on VLANs. The router is not
  an access point.
- No cloud controller. Cloud CSI drivers are day-2 (contract §6.1).
- Deleted: the two-carrier site, the backup WAN, the owned address
  block (old U15, U16, U18; gateway G16, G17, G21), the `external-class`
  pool mode, the history folder.

## 5. Answered by the owner (2026-11-30)

| # | Topic | Decision |
| --- | --- | --- |
| T1 | Spines | The hrobot machine and the home router. Machines at home attach the home router, so home traffic stays at home. |
| T2 | Two leaves of one cluster talk through a spine | Accepted. |
| T3 | Roaming entry | Spines have a public IPv4. Changed by D149: every machine has one. |
| T4 | IPv4-only visitors | Mostly Cloudflare tunnels and Cloudflare's proxy (day-2). The spines' IPv4 exists for the rest. |
| T5 | IPv4 egress of nodes and pods | Superseded by D149: every machine has its own IPv4 address. |
| T6 | Floating mover | ~~Later~~ Replaced by T24: designed now as its own clanService, `floating-ip` (`specs/floating-ip.md`). |
| T7 | Home IPv4 ingress | IPv6 and Cloudflare first. No port forwards. |
| T8 | The fabric border (upstream BGP peers, owned prefixes, transit tunnel) | Deleted. Part 2 removes the code and DP-F6 to DP-F8. |
| T9 | "Kubernetes off" mode | **Dropped** (owner, 2026-11-30, after probe 22): not needed, adds complexity. No kube or fabric role is scoped by mode on a cluster member; N4 stays as it is. Part 2 removes the `everyMode = null` idea and builds nothing for it. |
| T10 | Scrape allowance (UC6) | A typed list of source machine and ports, rendered into the firewall matrix and the pod guards. No blanket `admin`. |
| T11 | `mesh.exposure = external-load-balancer` | Deleted. ClusterMesh is reached on a private fabric address only (D83). |
| T12 | Dual WAN | Not now. Needed later for an office site with two carriers: G16 and G17 stay `planned`. The `gateway-dual-wan` suite is deleted (git keeps it: `lib/gateway/tests/vm/dual-wan.nix` at `07b4427`). |
| T13 | Steam Deck `developer` mode | IfState with iwd. |

Also decided: Q1 to Q7 of the contract §13 are accepted as proposed.

### 5.1 Answered by the owner after probe round 2 (2026-11-30)

| # | Topic | Decision |
| --- | --- | --- |
| T14 | Load balancer addresses | **LB-IPAM pools only.** Node IPAM goes (D41 superseded). Probe 2: Node IPAM let two Services own one address and port; LB-IPAM refuses a second owner. Private is the default (the fabric pool, D10). Public is opt-in: a Service carries the label of one public pool (`clan.lol/pool: <pool>`), which is the only thing that pool's `serviceSelector` matches. |
| T15 | Public pool options | An entry address of the `edge` service (T25): `routed` (a block or address the provider routes to a border), `floating` (moved by `floating-ip`, T24), `translated` (the home ISP prefix rewritten to a ULA pool). The node's own address is no pool option (T25); an eval assertion refuses it. |
| T16 | Admission rules for public Services | Checks in the Service admission policy (`lib/kube-cluster/bundle.nix`): (1) a Service that names a public pool must set `externalTrafficPolicy: Local`; (2) a requested address (`lbipam.cilium.io/ips`) must lie in the named pool; (3) a Service in a public pool may take any source range. The old rule 2 (no host port on a pool of node addresses) is an eval assertion now: no pool holds a node's own address (T25). |
| T17 | FRR restart on a spine | Accept the round-2 design: an `ExecStop` step puts the BFD profiles admin down before FRR stops; `StartLimitIntervalSec=0`. Two spines per site for anything important. The ~5.5 s residual (about 1 restart in 7) is a stated limit for a single-spine site. |
| T18 | Drain | A `fabric-drain` unit on every fabric machine. At shutdown, before FRR stops: on a kube node cordon and drain (strict timeout), then BGP graceful-shutdown, then wait until peers show another path (timeout). Every fabric machine honours the graceful-shutdown community. At boot FRR starts clean; a kube node is uncordoned once Ready only when the unit itself cordoned it (marker file). By hand: `fabric-drain on`, `off`, `status`. Kernel or initrd change: drain and reboot. Config change: a deploy (FRR reloads, no drain). |
| T19 | Access levels | `member`, `client` and `admin` all stay; a device picks its level. `admin` reaches pods **and ClusterIPs** (D13 says so; run M showed ClusterIP refused, probe L). `client` and `admin` leaves are their own Service source class (run M), so a Service can admit them; `member` never. |
| T20 | Guests on the home LAN | Accept: a separate router zone (VLAN or Wi-Fi name) with `fabric = true`; each Service opts in by naming that zone in its source ranges; the router is a fabric member at `access = "client"` (VIP routes, never pods). Names: the router's resolver answers local names (split DNS); Cloudflare serves public names only. |
| T21 | OpenWrt | A dumb access point in bridge mode behind the clan router. Its devices are in a router zone. Nothing to build; no external leaf type. |
| T22 | MTU | Fabric link MTU = underlay MTU minus 80 (was 96); the pod MTU at least 16 below the link MTU (probe 13, run L). The netif export (`pathMtu`, else `mtu`; 1500 without one) sets a site's MTU (cloud 1450 or 1460, jumbo inside one VPC); a link takes the smaller end (D84: no `underlayMtu` option). The pod MTU is one value per cluster, the smallest link: a stated limit. |
| T23 | DP-F20 floor | No floor; 0.93 of plain WireGuard is fine. Optional: re-measure after T22 with repeats. |
| T24 | Floating mover | Its own clanService, `floating-ip`, designed now (`specs/floating-ip.md`): one tested decider (Kubernetes Lease, health, hysteresis, fail static) and a pluggable provider program (hcloud, hrobot, a fake for VM suites). It exports the addresses and subnets; the kube services render a `floating` pool from the export. |

### 5.2 Open after round 2, then decided

| # | Question | Why it is open |
| --- | --- | --- |
| T25 | A routed public block at home or on hrobot (`shared-bgp`, ECMP over the fabric) | **Decided (owner, 2026-12-01): edge ECMP is the default public design** (`specs/edge-ecmp.md`): a border forwards an entry address (routed block, Hetzner failover IP or subnet, the home ISP prefix rewritten to a ULA pool; provider BGP later) over edge tunnels to every node with a ready backend, client address kept. **Proven in round 4 on k3s and rke2** (`specs/evidence/2026-12-01/run-e.md`). **Decided: the node's own address is no pool option** (T14 node-address pools go; T16 rule 2 becomes an eval assertion). |

### 5.3 What round 3 changed in T14 to T25 (probes, 2026-12-01)

The decisions stand; these are the mechanisms the probes proved, and
three corrections. Evidence: `specs/evidence/2026-11-30/run-q.md` to
`run-y.md`, `run-e2.md`, `run-f.md`.

| # | Proven mechanism or correction |
|---|---|
| T14, T15 | One address lives in one pool only (`PoolConflict`). Pools of node addresses worked in the probe and are not built: a Service on a node address hijacks SSH and the kubelet past the node firewall (T25 decides against them). (`run-r.md`) |
| T16 | The three admission rules hold (17 cases). **Added:** a Service in a public pool may take any source range (`0.0.0.0/0`, `::/0`); private pools keep today's allowed set. Without rule 2 a Service on a node address hijacks SSH and the kubelet past the node firewall (proven). (`run-r.md`) |
| T17, T18 | FRR receivers honour the graceful-shutdown community **with no rule of ours** (an explicit honour route-map is not needed and is left out). The drain unit (`After=`, `PartOf=frr.service`; `ExecStop`: graceful-shutdown, 3 s, BFD admin down) was hitless in 28 of 28 restarts. A node's graceful shutdown drains its VIPs too; Kubernetes cordon, drain and the `exclude-from-external-load-balancers` label do not (Cilium ignores the label). Round 2's ~5.5 s residual did not come back. (`run-s.md`, `run-e2.md`, `run-r.md`) **Kube step (run Z):** an `ExecStop` cannot drain (systemd stops the pods and HAProxy at once); the server drains on logind's `PrepareForShutdown` holding a delay inhibitor (1.7 s gap, the pod moved); every node also runs the kubelet's graceful node shutdown, which drains agents without an admin cert (1.6 s gap). Agents: no PDB-aware drain (accepted, owner 2026-12-01). |
| T19 | `admin` reaches ClusterIPs with: Service CIDR routes for `admin` (always, not tied to advertising ClusterIPs), both link contracts, and Cilium `bpf-lb-external-clusterip: true`. Outsiders stay refused by the kube guard. (`run-t.md`) |
| T20 | **Correction:** a router that is a kube node does not forward a zone's packet to a VIP (it ends in the loopback dummy). Fix proven: its `fabric = true` zone links are Cilium devices. A guest is `world`: the Service names the zone in its ranges and its backends carry `clan.lol/outside=allow`. Split DNS: the router's `dns.records`. (`run-u.md`) |
| T22 | Holds on rke2 and on a 1450 underlay. Stated limit: the netif MTU must be the real path MTU (a larger declaration is a black hole); two jumbo ends over a smaller path declare the path in netif `pathMtu`. Jumbo frames are a field check. (`run-v.md`, `run-f.md`) |
| T23 | The fabric runs at 0.99 of plain WireGuard (5 alternating repeats); round 1's 0.93 was noise. (`run-e2.md`) |
| T24 | The decider's rules are proven and refined: debounce (release after 10 s unhealthy, acquire after 4 s healthy), self-fencing, fail static with backoff to 30 s, the incumbent first only after an own API outage (60 s grace), the record cleared on takeover; the ingress DaemonSet rolls with `maxSurge: 1, maxUnavailable: 0`; no host address is needed on candidates. Crash failover about 14 s, backend loss about 17 s. (`run-q.md`) |
| T25 | The tunnel of the old fabric border stays as the edge tunnel: it IS the return path; only the upstream BGP session goes. The border needs a steering rule (outside traffic for an entry goes to the edge table) and its uplink is no Cilium device. The full design, which supersedes round 3's "small border", is `specs/edge-ecmp.md`. (`run-w.md`, round 4) |
| UC2 | The home router as a kube node needs the T20 fix for guests. **Decided (owner, 2026-12-01): the home router may be a kube node, with the fix.** |

### 5.4 Round 5 (2026-12-01)

The final review before part 2 (removed, D161; git keeps it). The
owner decided its questions O1 to O5 on 2026-12-02 and the plan's P1 to
P10 on 2026-12-03: the MSS clamp, host and
container backends in a later round, no DelayOpen, one PR, host
services, an `edge` service, `monitoring` and `floating-ip` built here.

### 5.5 Review 2026-12-08

The owner's answers to the review of 2026-12-08 (removed, D161; its
findings by area: `specs/evidence/2026-12-08/`), as they touch
the use cases:

- Cilium, its BGP and LB-IPAM objects and the guards are always
  Nix-owned, applied by the `clusterInit` server; GitOps owns the
  day-2 products only (R23, D43). This serves every cluster use case:
  the values come from the inventory.
- The default Kubernetes minor is 1.36 until a Cilium release lists
  1.37; an unlisted minor is refused at evaluation (R10).
- A cluster's fabric and public pools hold at most 1024 addresses per
  family (R1, DP-F5): no tenant can tear down a fabric session.

## 6. Not in this repo's part 2

- A NetBird or Pangolin service: later consumers of the
  `host_service` export and of `edge`. (`monitoring` is built in part 2:
  `specs/host-services.md` §9.)
- The Tailscale client beyond the `headscale` service's `client` role
  (D102, `specs/headscale.md`): netif registers it as an owner of its
  links.
- Cloud CSI drivers. Cloudflare tunnels, external-dns.
- Edge ECMP to systemd services and containers: its own round
  (`specs/edge-ecmp.md` §9).
