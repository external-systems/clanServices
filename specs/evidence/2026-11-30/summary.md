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
