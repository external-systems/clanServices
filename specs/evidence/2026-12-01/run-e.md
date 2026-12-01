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
