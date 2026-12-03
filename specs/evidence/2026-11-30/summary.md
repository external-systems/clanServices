# Probe round 2026-11-30: verdicts

All 25 probes of `specs/probe-plan.md`. One line each; the run file holds the
evidence lines, the raw `*.txt` files and the prototype `*.patch`.

Legend: **holds** = the behaviour or the fix is proven in a VM. **gap** = a
fault proven in a VM. **fix-held** = a prototype fix proven. **NOT-RUN** = no
result (reason given).

| # | Probe | Verdict | Run file |
|---|---|---|---|
| 1 | Sender-truth fixes on rke2 | gap reproduced; **fix-held** (own tcx filter ahead of Cilium; X-4 forward table). X-6 gap reproduced; its fix NOT-RUN on rke2 (same error twice) | `run-a.md` |
| 2 | LB front after 10 agent restarts | **gap**, rare: 1 of 10 dead > 120 s (the first restart after a device flap) | `run-a.md` |
| 3 | `rke2-decider` | **holds** (first boot, every phase) | `run-b.md` |
| 4 | ClusterMesh, two rke2 clusters, CIS | gap reproduced; **fix-held**: BPF ip-masq-agent + identity rule (18/18 over 3 min). `masquerade-to-route-source` refuted (Cilium refuses it) | `run-b.md` |
| 5 | Fabric fail closed on a kube node | **gap** (pod, VIP, origin leave by the LAN with BGP down; unannounced VIPs even with BGP up); **fix-held** (aggregates), k3s and rke2 | `run-c.md` |
| 6 | Forward table on a router and a gateway | **holds** on both, all controls; pod traffic never meets the forward hook on a Cilium node | `run-c.md` |
| 7 | The router as an rke2 node | **holds** (the whole router suite on rke2) | `run-c.md` |
| 8 | Full FRR restart, 20 repeats | **gap**: not hitless on a spine (~12.3 s typical); hitless on a leaf. New: systemd start limit leaves FRR down after a few restarts | `run-d.md` |
| 9 | Idle quiet, CPU baseline | **holds**: 0 BGP updates in 10 min on 7 machines; BFD is the cost | `run-d.md` |
| 10 | One flow one path; spine cut within BFD | **holds**: one path; 4.52 s (wan 5 s), 0.84 s (site 0.9 s) | `run-d.md` |
| 11 | Hop matrix = shortest path | **holds**, 42 of 42 | `run-e.md` |
| 12 | Site locality with two spines | **holds**: 0 packets on the far spine | `run-e.md` |
| 13 | Full-size packets on every path | fabric **holds** (42/42, both families); **gap**: host to remote pod at the pod MTU (1404) fails | `run-e.md` |
| 14 | One encryption, no encapsulation, BPF host routing | **holds** (k3s) | `run-e.md` |
| 15 | Fabric against plain WireGuard | measured: 0.93 of plain WireGuard; floor for the owner | `run-e.md` |
| 16 | Mixed cluster, two classes, IPv6-only node | **holds** (rke2) | `run-f.md` |
| 17 | Public IPv6 Service on a node subnet, ETP Local, source kept | **holds** (source `REMOTE_ADDR` kept, no detour) | `run-f.md` |
| 18 | Floating address moved by hand | works; **gap**: the first move to a node whose link is not a Cilium device is refused for ~5 s (2 of 2 runs) | `run-f.md` |
| 19 | Metadata reach | host-network pod reaches it (right); **gap**: an ordinary pod reached it in 1 of 2 runs; **fix-held** (CCNP egressDeny) | `run-f.md` |
| 20 | Leaf behind NAT, roaming | **holds**: 0 % loss, no BGP reset, endpoint follows | `run-g.md` |
| 21 | member, client, admin on a real cluster | pods exact; **gap**: `member` gets VIP routes; **design conflict**: admission refuses fabric leaves as Service sources, so the private-LB part is NOT-RUN (same error twice) | `run-g.md` |
| 22 | A server boots "Kubernetes off" | **withdrawn** (owner dropped the mode, T9; the facts stay as a record) — cluster survives, node clean; gap: the machine locks itself out (secret owner gone, IfState all-or-nothing). Fix NOT proven (same error twice) | `run-h.md` |
| 23 | Non-node member scrapes and receives | today nothing; a typed nft row opens exactly the named ports; pods need routes too | `run-h.md` |
| 24 | PREF64 and hop-limit attacks | **holds**: no effect in either mode (sender proven on the wire) | `run-i.md` |
| 25 | Hostile LAN, NetworkManager mode | **gap** on a default-owning DHCP link; the settings-only fix drops the default too | `run-i.md` |

## New gaps the plan did not list

1. Unannounced fabric-pool addresses leave by the LAN while BGP is up (5).
2. After a fabric link goes down and up, the IPv6 session stays down (5; cause
   not proven: IPv6 addresses dropped on link down).
3. rke2's kube-apiserver static pod outlives `rke2-server.service` (1, X-6).
4. FRR's systemd start limit (8).
5. The netif sysctl baseline does not reach NetworkManager links (24).
6. A scoped-out service's secret owner breaks every secret of the machine (22).
7. Pod Security baseline refuses host-network pods in ordinary namespaces (19):
   cloud CSI drivers need a privileged namespace (day-2).

## Upstream facts to add to `upstream-facts.md` (part 2)

- Cilium 1.20.3: `enable-masquerade-to-route-source` with BPF masquerade is a
  fatal config error (`currently not supported`).
- Cilium 1.20.3: `enable-ip-masq-agent` needs the ConfigMap mounted at
  `/etc/config` (the Helm value does it); without it the agent exits.
- NetworkManager 1.58.1: no `ipv6.clat`; it ignores the RA hop limit.
- k3s/rke2 VMs under load: the run-A option sweep does not fit 55 min on rke2.

## Round 2 (2026-11-30, owner: "find fixes for the gaps")

The owner dropped the "Kubernetes off" mode (T9): probe 22 is withdrawn.
Runs J to P; one run file each (`run-j.md` ... `run-p.md`).

| Gap (probe) | Round 2 result | Run |
|---|---|---|
| X-6 guard presence on rke2 (1) | **fix-held**: lockdown verifier (design L, restore mode) closes 179, 6443 (the static-pod API too), 10250 within 0.6 s and puts the guard back; nothing bounces | `run-j.md` |
| LB front dead after a restart (2) | **explained, new gap**: two classless Services on one port share the Node IPAM front; the owner flips at agent restarts (False, False, True, True, False, True). On its own port the front survives 6 of 6 flap+restart rounds. **fix-held**: LB-IPAM refuses a second owner (`already_allocated`, `same port and protocol`), stable over a restart (`run-l.md` run 3); Node IPAM keeps the collision | `run-j.md` |
| FRR restart on a spine (8) | cause: the leaf tears the session down on BFD down (C-bit check on both ends never holds). **fix-held, mostly**: BFD admin down before the stop, 12 of 14 restarts hitless (residual ~5.5 s, cause outside routing). Start limit: **fix-held** (`StartLimitIntervalSec=0`, 0 of 12 failed) | `run-k.md` |
| IPv6 session after a link flap (5) | cause proven: the link-local and /127 go on link down (`keep_addr_on_down` keeps only the /127). **fix-held**: reapply the link on link up, IPv6 back in 5.3 s | `run-k.md` |
| 8-flow retransmits (10) | not a fabric fault: the plain underlay retransmits more (8556 against 5322) | `run-k.md` |
| Pod MTU black hole (13) | cause: Cilium's FIB check drops pod packets over 1394 leaving the fabric link (`bpf_lxc.c`). **fix-held**: fabric link MTU 1420, pod MTU 1404: every path carries 1404 | `run-l.md` |
| Pod egress masquerade (4) | **holds** with the BPF ip-masq-agent: outside masqueraded, contract kept | `run-l.md` |
| Floating first move (18) | **not reproduced** on 4 fresh VIPs; round 1's refusal followed a backend change (folded into probe 2) | `run-p.md` |
| `member` gets VIP routes (21) | **fix-held**: routes by level (member none, client and admin the fabric pools' VIPs) | `run-m.md` |
| Client leaves as Service sources (21) | **fix-held**: client and admin leaves as their own source class; the client reaches the private LB; member and the /24 refused | `run-m.md` |
| Scrape allowance (23) | **fix-held**: routes from the member's loopback + both link contracts + a port filter in the spine's link chain; the pod guard admits fabric members, so ports belong in the link contract | `run-m.md` |
| NM default-owning DHCP link (25) | **fix-held**: a dispatcher hook adds only the lease default; rogue routes, DNS, MTU refused | `run-n.md` |

### New facts of round 2

1. FRR: `check-control-plane-failure` on both ends defeats itself (each end
   sends C-bit 1); an Up -> Admin Down is always ignored (`bgp_bfd.c`).
2. WireGuard links get no kernel link-local; FRR's IPv6 session waits for
   one; `keep_addr_on_down` does not keep it.
3. Cilium 1.20.3 BPF host routing: a pod packet larger than the fabric link
   MTU minus 10 is dropped (`FIB lookup failed`), with no ICMP error.
4. The pod guard `clan-outside-to-pods` does not refuse a non-node fabric
   leaf that has routes (UC6 "pods accept members"): routes and the spine's
   link contract are the gate for fabric leaves.
5. NetworkManager's dispatcher gets `DHCP4_ROUTERS` (option 3) even when
   option 121 is present.
6. Node IPAM gives every classless LoadBalancer the node addresses: two
   Services on one port share a front (probe 2).

### Open for the owner

0. Probe 2: LB-IPAM pools give one owner per address and port; Node IPAM
   (the D41 default for classless Services) does not. Keep Node IPAM?

1. DP-F20 floor (fabric 0.93 of plain WireGuard).
2. FRR spine restart residual (~5.5 s in about 1 of 7 with the fix): accept
   as a stated limit, or probe further.
3. Answer proposed for question 1 (client leaves): their own source class,
   as probed in run M.

### Owner answers after round 2

Recorded as T14 to T25 in `specs/use-cases.md` §5.1 and §5.2: LB-IPAM
pools only (D41 superseded), every public pool option, two admission
rules, the FRR restart design, the `fabric-drain` unit, all three access
levels with ClusterIPs for `admin`, guests through a router zone,
OpenWrt as a dumb access point, the MTU rule, no DP-F20 floor, and the
`floating-ip` service (`specs/floating-ip.md`). Open: T25 (a routed
public block against T8). Round 3 probes: `specs/probe-plan.md` §5.

## Round 3 (2026-11-30 to 12-01, owner: decisions T14 to T25, then "run round 3")

Runs Q to Y, E2, F; one run file each. Branches `probes-2026-11-30-{q,r,s,t,u,v,w,y}` (pushed, no PR).

| Probe | Round 3 result | Run |
|---|---|---|
| A, B: node-address pools, reach from outside | **holds**: per-node pools and a shared node-address pool, source kept (v4, v6); overlapping pools refused (`PoolConflict`) | `run-r.md` |
| N: admission rules (T16) | **fix-held**: 17 of 17 cases (ETP Local, no host ports, address in its pool, updates too). Without the host-port rule a Service on a node address hijacks SSH and the kubelet past the node firewall (proven) | `run-r.md` |
| A4: public Services open to all | **gap, fix-held**: `0.0.0.0/0` is refused today; a per-pool allowance admits it for public pools only | `run-r.md` |
| J: BGP graceful-shutdown | **holds**: honoured by FRR receivers with no rule; traffic moves to the other spine with 0 lost, both directions | `run-s.md` |
| K: drain a kube node | cordon, drain and the exclude label do not withdraw a VIP (Cilium ignores the label); the node's graceful shutdown does, 0 lost. Stopping a node's FRR costs a multi-node VIP nothing | `run-r.md` |
| C: the drain unit, real form | **fix-held**: `PartOf=frr.service` unit, `ExecStop` graceful-shutdown + BFD admin down: **28 of 28 restarts hitless** (single- and two-spine leaves); two-spine leaves hitless on reboot and crash too | `run-s.md`, `run-e2.md` |
| C: one-link watcher | **fix-held**: reapplies only the flapped link from IfState's config; all sessions back in 5.5 s; the other link untouched | `run-s.md` |
| L: `admin` reaches ClusterIPs | **gap, fix-held**: routes + contracts + Cilium `bpf-lb-external-clusterip`; outsiders still refused | `run-t.md` |
| M: guest on the home LAN (T20) | **gap**: a router that is a kube node blackholes a zone's packet to a VIP. **fix-held**: its `fabric = true` zone links as Cilium devices; the router's refusals hold | `run-u.md` |
| P: the small border (T25) | **gap**: the fabric's /32 beats the tunnel and a Cilium uplink rejects VIPs it cannot serve. **fix-held**: a steering rule on the upstream end and no Cilium on its uplink; replies return by the tunnel; anti-spoofing passes | `run-w.md` |
| F: MTU on other underlays (T22) | **holds** on 1450; jumbo frames not testable in VMs; a lying `underlayMtu` is a black hole (stated limit) | `run-f.md` |
| G: rke2 with the 1420 fabric link | **fix-held**: 1394 today, 1404 on every path with 1420 | `run-v.md` |
| H: netif sysctls on NetworkManager links | **gap**: no `arp_ignore`/`arp_announce` (ARP answered for another link's address). **fix-held**: per-link sysctl keys (systemd-sysctl, udev) | `run-y.md` |
| Q1 to Q4: floating-ip | **fix-held** (prototype): API facts verified from the docs; the official `hcloud` CLI works against the mock; 26 of 26 contract cases; failover on crash (14 to 18 s) and backend loss (about 17 s); self-fencing under partition; fail static; debounce (0 moves on rollout, flapping and a Kubernetes API outage); hcloud and hrobot | `run-q.md` |
| E: DP-F20 | **closed**: 0.99 of plain WireGuard over 5 alternating repeats | `run-e2.md` |
| D: FRR 5.5 s residual | not seen in 28 drain-unit restarts; cause unproven | `run-e2.md` |
| I: probe 18 order | not run: the floating design asserts the routed link is a Cilium device, and the decider proved moves need no host address (Q0b) | - |

### New facts of round 3

1. FRR 10 applies `localpref 0` to routes carrying the graceful-shutdown community by default; an explicit honour route-map is not needed.
2. Cilium 1.20.3 BGP ignores `node.kubernetes.io/exclude-from-external-load-balancers`.
3. Cilium's datapath serves a LoadBalancer on a node's own address before the node firewall: any host port can be taken.
4. Cilium's default `service-no-backend-response` is `reject`: a node with Cilium on its uplink rejects an ETP-Local VIP it has no backend for.
5. Cilium serves a ClusterIP to outside sources only with `bpf-lb-external-clusterip: true`; the kube guard still refuses the underlay.
6. Cilium serves a VIP only on its devices: a router that is a kube node blackholes zone traffic to a VIP when its zone links are not devices.
7. LB-IPAM refuses overlapping pools (`PoolConflict`) and keeps one owner per address and port.
8. A `CiliumNodeConfig` can change one node's `devices`.
9. The official `hcloud` CLI waits on actions with `GET /v1/actions?id=`.
10. Hetzner Robot: 100 reads and 50 switches per hour; Hetzner Cloud: 3600 requests per hour; hcloud floating IPs may move between locations.
11. IfState's config is a YAML store path with `!include` tags; `interfaces` is a mapping by name.
12. In these VMs, tcpdump `-i any` misses Cilium's eBPF redirects: count WireGuard bytes instead.

### Open for the owner (round 3)

1. T20: **decided (owner, 2026-12-01): the home router may be a kube
   node.** Its `fabric = true` zone links are Cilium devices (the proven
   fix).
2. T25: the small border's upstream end has no Cilium on its uplink (or
   serves the VIP itself). Confirm the shape: upstream end = a spine that
   is not a cluster node, or a node with its own backend.
3. Part 2 may start when the owner says so.
4. Not probed yet: the Kubernetes step of the drain unit (T18: cordon
   and drain before graceful-shutdown, uncordon at boot by a marker).
   Round 3 proved only the FRR step. A short probe can close it.

## Round 4 (2026-12-01, owner: "edge ECMP is my pick … probe for these use cases")

Owner decisions: edge ECMP is the default public design; the node's own
address is no pool option; the drain unit's kube step runs on servers
only (agents: an accepted limit). Evidence: `specs/evidence/2026-12-01/`
(`run-e.md`, doc checks `docs-c.md`, research `research-cilium-reply.md`)
and `specs/evidence/2026-11-30/run-z.md` (drain).

| Probe | Verdict | Evidence |
|---|---|---|
| T18 drain on a server reboot | **gap, fix held**: an `ExecStop` cannot drain (systemd stops pods and HAProxy at once); a logind delay inhibitor drains on `PrepareForShutdown`: 1.7 s gap (control 160 s); a PDB is bounded by the drain timeout; a hand cordon is kept | `run-z.md` |
| T18 drain on an agent | **holds** with the kubelet's graceful node shutdown (no admin cert): 1.6 s gap; no PDB awareness (accepted limit) | `run-z.md` |
| Edge ECMP: spread, client address, ETP Local, the border's own pods | **holds** (k3s, rke2) | `run-e.md` runs 18 to 24, rke2-1, rke2-3 |
| Edge ECMP: the return path | **gap, fix held**: Cilium routes a local backend's reply by the pod address, then (on a Cilium device) reverse-NATs and looks up again by the VIP; the design needs per-entry `from <VIP>` rules and a first hop on a Cilium device (D2) | `run-e.md` runs 9 to 18; `research-cilium-reply.md` |
| Hetzner failover IP / subnet moving between borders | **holds**: 0 to 2 failed requests per move | `run-e.md` E4 |
| Home ISP prefix rewritten to a ULA pool (G20 `translated`) | **holds** (v6 spread, client address kept) | `run-e.md` E1, E8, E11 |
| Two holders, provider BGP (two tiers), on-link provider (proxy ARP/NDP) | **hold** | `run-e.md` E11, E12, E14 |
| Hostile: outside to pods, ClusterIPs, fabric, private VIPs; spoofed sources; unused entry addresses | **hold** (unused: refused in 1 ms with unreachable routes) | `run-e.md` E9 |
| Pod egress (normal node; border through its VRF) | **holds** (border: steering before Cilium's `local` rule) | `run-e.md` E15, runs 21 to 24 |
| Flow resets on backend changes; holder FRR restart | **stated limits**: 4 to 13 of 24 long flows cut; a few requests lost | `run-e.md` E6, E10 |

### New facts of round 4

1. Cilium 1.20 routes a local backend's reply by the pod address
   (`bpf_lxc`), then `to-netdev` on a Cilium device reverse-NATs and
   looks up again by the VIP (PR 26638), redirecting or dropping ("FIB
   lookup failed"); no flag sends replies out the ingress interface
   (issues 49587, 50064 open).
2. Cilium moves the `local` rule to pref 100; a VRF needs `l3mdev` at
   pref 1, and steering for addresses local to the node goes before 100.
3. zebra counts a kernel route as distance 0: a fail-closed floor must
   be an FRR static at a high distance.
4. FRR v6 sessions over WireGuard need a link-local on the link.
5. NixOS's strict reverse-path filter needs narrow exemptions for entry
   addresses on a border.
6. A route without a gateway over a veth needs a neighbour per
   destination: give it a gateway.
7. logind's delay inhibitor runs before systemd stops any unit; the
   kubelet's graceful shutdown drains agents.
8. Hetzner Robot routes a server's /64 and extra subnets to the server;
   a single extra IP is not routed (doc check C1).

### Open for the owner (round 4)

1. The go for part 2.
2. Field checks after part 2: a Hetzner failover IP/subnet without the
   address on an interface; Hetzner's source filtering; a Hetzner Cloud
   floating IP (routed or on-link: proxy ARP proven for on-link).

## Round 5 (2026-12-01, owner: "final design review before I approve part 2")

The review: `specs/review-2026-12-01.md`. Evidence:
`specs/evidence/2026-12-01/run-g.md` (edge ECMP behind Cilium, four
runs), `run-h.md` (edge ECMP to systemd services and a Docker container,
three runs), `run-r.md` (the bgpd abort, one run). Branch
`probes-2026-12-01-g` (pushed, no PR); prototype `run-gh.patch`.

| Probe | Verdict | Evidence |
|---|---|---|
| A forged pod address through an entry address | **gap, fix held**: served like the real client (12 of 12); a border guard stops it (0 of 12) | `run-g.md` G1, `run-h.md` H9 |
| The round-2 source filter (DP-S1) on edge tunnels | **gap, fix held**: it reads an Ethernet header and is blind on WireGuard links (8 of 12 delivered); a network-header variant holds (0 of 12) | `run-g.md` G9 |
| Connection tracking on the border | **gap, fix held**: one entry per client connection; `notrack` holds, also on a kube border | `run-g.md` G2, `run-h.md` H5 |
| Path MTU discovery through the border | **gap, fix held**: L4 hash sends every ICMP error to one backend; behind Cilium an IPv4 error never reaches the pod (0 of 5 with one backend); an MSS clamp at the border holds (9 of 9, both families) | `run-g.md` G4, `run-h.md` H6 |
| A backend dies hard | measured: failures for the hold time (9 s); BFD holds on host backends (1 failed request); behind Cilium NOT-RUN | `run-g.md` G3, `run-h.md` H7 |
| **bgpd aborts when a peer comes back** (FRR 10.7.1, the fabric as built) | **gap, fix held**: 9 aborts in 13 cuts with `timers connect 10` and `timers delayopen 5`; 0 without DelayOpen; 8 aborts unseen in earlier logs | `run-r.md` |
| A resilient next-hop group beside FRR | **REFUTED**: zebra reverts outside changes | `run-h.md` H8, `run-g.md` G6 |
| A border that misbehaves; a Cilium agent restart | **hold** | `run-g.md` G7, G8 |
| Edge ECMP to a systemd service (TCP, UDP) | **holds**; a wildcard UDP socket does not (0 of 6); the address must follow readiness | `run-h.md` H1, H1b, H4 |
| Edge ECMP to a Docker container | **gap, fix held**: replies leave by the host's uplink; a connection-mark rule holds (6 of 6, TCP and UDP) | `run-h.md` H3 |
| Hetzner Robot failover time | doc fact: 90 to 110 s per switch | `specs/review-2026-12-01.md` R5-8 |

### Open for the owner (round 5)

1. O1 to O4 of `specs/review-2026-12-01.md` §6: the clamp value, host
   backends now or later, the bgpd fix and an upstream report, the build
   order of part 2.
2. The go for part 2.

## Round 6 (2026-12-02, owner: "add cilium 1.20.4 and 1.20.5 … a suite that tests cilium upgrade … probe host services … a draft FRR report")

Decisions O1 to O5 recorded in `specs/review-2026-12-01.md` §6; the
round's gaps are its §6.1 (R6-1 to R6-13). Evidence in
`specs/evidence/2026-12-02/`: `cilium-1.20.5.md` (release notes),
`run-up.md` (the upgrade suite, k3s and rke2), `run-k.md` (edge ECMP on
1.20.5, host services on a kube node), `run-p.md` (pods and host
services, scraping). Probe branch `probes-2026-12-02-k` (pushed, no
PR); prototype `run-kp.patch`. Upgrade suite and option: clanServices
branch `cilium-upgrade` (PR, not merged). pkgs PR #50 (Cilium 1.20.3,
1.20.4, 1.20.5). FRR draft report, not filed:
`specs/upstream-reports/frr-bgpd-delayopen-abort.md`.

| Probe | Verdict | Evidence |
|---|---|---|
| Upgrade 1.20.3 → 1.20.5, clusterInit server first | **gap**: nodes without the new images break (`ErrImagePull`; a node's pods lose their network) | `run-up.md` run 1 |
| Upgrade, agents first, clusterInit server last | **holds**: k3s 0 failed requests; rke2 the outside path and the guard intact, pod traffic to the server's pods cut up to 58 s (FRR `stalepath-time 60` < Cilium restart 120) | `run-up.md` runs 2, 4 |
| The pod guard through every agent restart (upstream 49091) | **holds** on 1.20.5, both distros | `run-up.md` |
| BFD behind Cilium without DelayOpen | **holds**: 1 failed of 202; no bgpd abort | `run-k.md` K1 |
| IPv4 path MTU on 1.20.5 | **still broken** (cilium#34380 open); MSS clamp 9 of 9 | `run-k.md` K2 |
| A host service / a container on a kube node behind an entry | **holds** (6 of 6, client address kept) | `run-k.md` K3, K5 |
| One entry address claimed by a Service and a host socket | Cilium wins every time; the socket is dead | `run-k.md` K4 |
| Pod → host service on a node of its cluster | **holds with one firewall row**; the service sees the pod address; the row cannot tell namespaces | `run-p.md` P1, P3 |
| Pod → host service on a non-node member | **gap**: the source arrives as the spine's link address (Cilium masquerade) | `run-p.md` P2 |
| An inside /32 announced by a host | refused by the fabric's per-peer filters (by design) | `run-p.md` P4 |
| A non-node member scrapes pods | dropped (DP-K20 still needed) | `run-p.md` P5 |
| A node of the cluster scrapes pods | reaches every port of every pod (wider than wanted) | `run-p.md` P6 |
| The outside to a pod labelled for scraping | **holds** (dropped) | `run-p.md` P7 |

### Open for the owner (round 6)

1. Merge pkgs#50 (auto-merge was refused by the session's permission
   check) and review the clanServices PR (D80).
2. D80: keep "agents first, clusterInit server last" as a rule, or a
   gate that makes the other order safe.
3. `stalepath-time` against Cilium's restart time (R6-13).
4. Pin `envoy.xdsMode` (R6-8): `split` (1.20.5's) or `ads` (1.20.3's).
5. DP-K24 to DP-K26 (`run-p.md`): pods to host services, the
   masquerade toward members, nodes reaching every pod port.
6. File the FRR report.
7. The go for part 2.

## Round 6 follow-up (2026-12-02, owner: "review the probes … a safe option to expose pods and Services to host services and vice versa … prometheus first")

The owner's answers, the evidence review (R6-14 to R6-27) and the
recommendation for `stalepath-time` are in
`specs/review-2026-12-01.md` §6.2. The design is
`specs/host-services.md` (proposed, not built). Probe branch
`probes-2026-12-02-q` (pushed, no PR); prototype `run-q.patch`. One
boot.

| Probe | Verdict | Evidence |
|---|---|---|
| Who drops a member that scrapes pods | the pod guard (`world`); run M's opposite verdict (1.20.3) is corrected | `run-q.md` Q1 |
| The guard with an exception for the scraper | works, alone too wide: every pod, every port | Q2 |
| Plus two deny rules: labelled pods only, declared ports only | **holds**: exactly the labelled pods' declared port, both families, on the spine too, after agent restarts; the outside stays closed | Q3, Q5 |
| Pods to a host service, by namespace label (egress deny) and one firewall row | **holds** on a node and on a member | Q4 |
| Pods keep their address toward a member (ip-masq-agent) | **holds** | Q5 |
| A member scrapes node targets through one row | **holds**; the kubelet answers 401 (wants a token); the API port stays closed | Q7 |
| A node's host reaches a ClusterIP | yes; a member does not (private LoadBalancer instead) | Q6 |
| Narrow nodes to declared pod ports (DP-K26) | possible, breaks kubelet probes on a denied port: withdrawn | Q8 |

pkgs#50 merged (`26f84da`); clanServices#54 is locked to it and D80 is
decided (a rule, no gate).

### Open for the owner (after the follow-up)

1. `specs/host-services.md`: accept the design; §9's three questions
   (push first or direct scrape, a scrape identity, Cilium metrics on).
2. R6-13: both timers at 300 s (recommended).
3. The go for part 2.

## Round 6 follow-up 2 (2026-12-02, owner: "close the remaining gaps … no boot cap … next session is the part 2 plan")

The owner's second answers, the xDS recommendation and the gap status
are in `specs/review-2026-12-01.md` §6.3. The design
`specs/host-services.md` is accepted and updated (the fabric rule,
Docker's rules, the admission rules, the monitoring service, push
against scrape). Evidence: `2026-12-02/run-s.md` (9 boots) and
`run-up.md` "Follow-up" (5 boots). Probe branches
`probes-2026-12-02-s` and `probes-2026-12-02-u` (pushed, no PR).

| Probe | Verdict | Evidence |
|---|---|---|
| The host-services design end to end: a `member` scraper, IPv4 and IPv6, the policies as files only, k3s and rke2 | **holds** | `run-s.md` S1 to S7 |
| Pod traffic to the outside with ip-masq-agent on | still masqueraded | S3, S4 |
| Docker at boot on kube nodes, restarts, a reboot | the node stays healthy | C0, C6 |
| A Docker published port on a fabric machine | **gap**: open to the outside past the firewall; closed by the daemon default `ip = 127.0.0.1` and by our own forward table | C1, C7 |
| A bridge container and the cluster | reaches nothing inside; a host-network container is a host socket and the gates apply | C1, C2 |
| A Docker network on a pod block or the fabric pool | **gap**: accepted; the node loses those routes and stays Ready | C3 |
| A Service on a host socket's port or nodePort | the Service wins silently; admission rules refuse it | C4, C5 |
| A monitoring stack as host services; push from an in-cluster agent | **holds**: no credential on the host, nothing lost in an outage | M1 to M4 |
| Direct pod scrape from the host | works on the network; needs the API for discovery | M5 |
| One graceful-restart time, 300 s | **fixed** (PR #54): rke2 0 of 7438 failed | `run-up.md` run 5 |
| An upgrade with three servers; a rollback | **holds**, 0 failed requests, k3s and rke2 | runs 7, 8 |
| Every suite on Cilium 1.20.5 | NOT-RUN: stopped during preparation (the workstation ran low on memory) | review R6-27 |

### Open for the owner (after follow-up 2)

1. Merge clanServices PR #54 to make 1.20.5 the default on `main`.
2. The full run of all suites on 1.20.5 (R6-27): restart it, or leave
   it to part 2's one full run.
3. Direct pod scrape: a scrape identity as a clan var and an API row,
   or push only.
4. Cilium's own metrics on (a pkgs change).
5. The go for the part 2 plan.


## Follow-up 3 (2026-12-03): runs V and UP 9, 10

Evidence: `../2026-12-03/run-v.md`, `../2026-12-03/run-up-9-10.md`.
Design: `specs/host-services.md` §7.3, §9.2 to §9.4. Decisions:
`specs/review-2026-12-01.md` §6.4.

| Question | Result | Evidence |
|---|---|---|
| Cilium 1.20.5 the default on clanServices `main` | **done**: PR #54 merged (`872fcfa`) | |
| Cilium's own metrics: are Prometheus CRDs needed | **no.** Three node ports, closed until a firewall row; on in pkgs (PR 51) | run V, M6 |
| Podman beside Docker, Kubernetes, host services and the fabric | **coexists**; the Docker checks can be built for Podman | run V, V0 to V5 |
| A rootful Podman published port | **gap**: open to the outside past the firewall; closed by our own forward table | V1 |
| Podman's default ranges | **gap**: inside `10.0.0.0/8`; a network on a remote pod block is accepted | V4 |
| Rootless Podman | in: a host socket, the firewall applies. Out: the node's reach | V2 |
| The upgrade suite follows pkgs (previous release to the default) | **holds**: 1.20.4 to 1.20.5, 0 failed, k3s and rke2 | runs 9, 10 |
| Every suite on Cilium 1.20.5 | NOT-RUN by the owner's decision: the one full run at the end of part 2 | review §6.4 |

### Open for the owner (after follow-up 3)

1. The go for the part 2 plan.


## Probes W and X (2026-12-03, before part 2; owner: "run remaining needed probes")

The plan and the owner's decisions P1 to P10: `specs/part2-plan.md`.
Evidence: `../2026-12-03/run-w.md`, `../2026-12-03/run-x.md`. Branches
`probes-2026-12-03-w`, `probes-2026-12-03-x` (pushed, no PR). Four boots.

| Probe | Verdict | Evidence |
|---|---|---|
| The helm controller on k3s | off (no CRD) | run W 1 |
| The helm controller on rke2 | **gap**: rke2 has no flag to disable it and installs four of its own charts through it; **fix held**: every packaged chart disabled plus an admission policy that refuses `helm.cattle.io` objects | run W 2, 3 |
| The verify step (a refused dry-run) | **holds**, both distros | W2 |
| Any server restores a deleted guard | **holds** (about 1 s); a timer must create only what is absent, never apply | W3 |
| Re-judging Services admitted while a guard was away | **holds** | W4 |
| `maximum-prefix` on edge sessions | **holds**: 0 failed of 128 | run X, H10 |
| A guard for container networks made by hand | **holds** as detection, Docker and Podman | run X, H11 |
| New: k3s keeps its `ccm`, `gateway-api-crd` and `runtimes` add-ons; `disable-apiserver-lb` (k3s) and `cluster-init` (rke2) are ignored keys | facts | run W 1, 2 |

### Open for the owner

1. The go for part 2.
