# Run E (round 4): edge ECMP (specs/edge-ecmp.md §8)

- Branch `probes-2026-12-01-e` (from `probes-2026-11-30-r`). Suite
  `k3s-data-plane` cut to: boot, cluster, then `probe E`. Nodes: alpha
  (k3s server, fabric spine, border), beta (agent, leaf, border), zeta
  (agent, leaf, backend only; named so the router keeps `.3`), router
  (the provider and the internet client `198.51.100.7`,
  `2001:db8:ff::7`). Prototype `run-e.patch`.
- Cilium devices: the fabric links, the loopback, `ei+` (edge tunnels
  and the border's self link); **not** `eth1` (the uplink).
- The owner's cases:
  - Hetzner: a failover IP (`fip`, `172.16.1.100/32`) and a failover
    subnet (`fsub`, `172.16.1.112/28`, `fd11:1::200/120`) that move
    between the borders.
  - Home: the ISP prefix `2001:db8:5::100/120` routed to the home router
    (alpha), rewritten to the ULA `fd11:1::100/120` (G20 `translated`).

## Prototype (set up by the probe at run time)

| Piece | Where | What |
|---|---|---|
| Edge tunnels | border `eo-<node>` (in VRF `edge`) ↔ node `ei-<border>` (a Cilium device) | WireGuard; the node accepts any source; the border accepts only the node's tunnel address and entry sources |
| Self link | border `eo-self` (VRF) ↔ `ei-self` (Cilium device) | a veth: the border's own pods join its ECMP set |
| VRF `edge` (table 4300) | borders | BGP from every backend over the tunnels, `maximum-paths 8`, L4 hash; a default via the uplink's gateway; unreachable routes for unused entry addresses |
| Steering | borders | `iif eth1 to <entry> lookup 4300` (pref 900); `l3mdev` at pref 940 |
| Backend announcements | every node | over its edge sessions only the entry VIPs its own Cilium announced (`as-path` of the local Cilium session) |
| Return path | every node | per entry a table: `default` resolved through the entry's **anchor** (a /32 only the holder announces), throw routes for fabric and pod ranges, a blackhole default as the floor; `from <entry VIPs> lookup <table>` (pref 950) |
| Provider | router | routes each entry to its holder; anti-spoofing: an entry source only from the holder's MAC |

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed before the probe: zeta had no uplink (the k3s wrapper's netif instance lacked zeta; IfState left `eth1` an orphan, down) | probe defect, not a result |
| 2 | suite passed; probe E ran to the end but **no edge BGP session came up** (all `Connect`), so no entry answered | raw: `run-e-2.txt`. Causes below; E9 and E5 are results |

### Run 2: what it showed (VERIFIED-VM)

- **Self link blocked by the shared local table:** the border's VRF
  instance connected to the border's own default-side address
  (`ei-self`). Rule 0 (`lookup local`) comes before the VRF's `l3mdev`
  rule, so the kernel delivered it over `lo`, and the fabric guard's
  "BGP on the loopback is for root" rule rejected it (`bgpd` runs as
  `frr`): 180 rejects on alpha, 164 on beta. Fix: `l3mdev` at pref 1,
  `local` at pref 2 (the usual VRF order); default-VRF traffic is
  unchanged (no `l3mdev` master: it falls to `local`).
- **Remote sessions:** the host firewall opens BGP only on fabric
  links; the edge links need `tcp dport 179` (on `ei-*`, `eo-*`, the
  VRF device).
- IPv4 over every edge tunnel answers ping; IPv6 over none (run 3
  diagnoses).
- **E9 holds** without the edge path: outside → a pod, a ClusterIP, a
  fabric loopback or a private VIP through the border's uplink is
  dropped by the existing guards (`outside to the cluster's pods and
  Services`: 6, `outside to a fabric address`: 2 on alpha). A backend
  sending a non-public source into its edge tunnel: nothing reached the
  router (WireGuard's allowed IPs on the border end).
- E5: the border's own address answers as before.
- Cilium picks up `ei+` devices created at run time (`ei-self`,
  `ei-alpha`, `ei-beta` listed as devices).
- Probe defect: the home rewrite's heredoc ended inside the shell
  wrapper (rc=2).
| 3 | suite passed; **IPv4 edge sessions up** (anchors learned on every node, the borders' VRF holds 2 then 3 ECMP paths to `.100`); entries still did not answer | raw: `run-e-3.txt`. Cause: the border setup ran as one `&&` chain; `ip rule del pref 0 lookup local` failed (Cilium had already moved `local` to pref 100), so the steering rules and the rest never ran (probe defect). E2 path counts, E8 (3 paths with the self link) and E9 again hold |

### Run 3 facts (VERIFIED-VM)

- Cilium moves the `local` rule to pref 100 (its proxy rule sits at
  pref 9). The VRF rule `l3mdev` at pref 1 is enough for the self link:
  it matches only traffic with a VRF master, so default traffic keeps
  Cilium's order. The edge design must not touch `local`.
- IPv6 over the edge tunnels works (run 2's failure was the chain).
- With `l3mdev` only at pref 1000 (v6 in this run), the v6 self session
  again went over `lo` (82 "BGP on the loopback is for root" rejects).
- ECMP paths follow the backends: 2 (beta, zeta), 3 with the border's
  own pod through the self link (E8), 3 on beta after the move (E4).
| 4 | suite passed; every setup step ran (rules in place, VRF ECMP routes to `.100`, `.113`, `.115` via `eo-beta` and `eo-zeta`, anchors learned); **entries still did not answer**; the v6 anchors were missing | raw: `run-e-4.txt`. Run 5 traces one request per hop (nftrace, Cilium drops, WireGuard counters, the static return tables) |
