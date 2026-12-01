# Run W (round 3): the small border (T25, probe P)

- Branch `probes-2026-11-30-w` (from `probes-2026-11-30-l`). Suite
  `k3s-data-plane`. beta (k3s agent, fabric leaf) owns the block
  `192.0.2.128/28` and `fd20:db8:2::/112` (`border.ownedPrefixes`) and
  declares `border.transit.alpha = {}` (D77): the return goes through a
  transit tunnel to alpha (spine, the public path). beta has **no
  upstream BGP session** (the T25 shape). alpha keeps its upstream session
  to the router. VIP `192.0.2.130` / `fd20:db8:2::130` (`httpbin-node`,
  node-bgp owner beta, ETP Local). Prototype `run-w.patch`.
- Fixture facts: the transit tunnel must be in Cilium's `devices`: the
  eval refuses a `devices` list that drops it (`drops transport datapath
  interface(s): rt64f64e1700726 (D58)`). beta's session counts change
  (3 sessions, 2 BFD peers; the router 2).

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed in a stock phase before the probe (`nodes Ready ... BGP sessions up`: it counts beta's upstream sessions) | raw: `run-w-1.txt`. Not a result |
| 2 | probe P ran; the stock phase `shared-bgp ECMP to the foreign router` failed after it (beta has no upstream session: expected) | raw: `run-w-2.txt` |

## Probe P (run 2): the small border (VERIFIED-VM): HOLDS (the reply path is proven in run 3)

| Check | Result |
|---|---|
| beta's return rule and table | table 22095: `default dev rt64f64e1700726` (the transit tunnel) |
| router's route to the VIP | via alpha only (BGP from alpha; beta has no upstream session) |
| alpha's route to the VIP | via the fabric link to beta |
| router -> VIP v4 / v6, no anti-spoofing | answered, origin kept (`192.168.1.3`, `2001:db8:1::3`) |
| router with the provider's anti-spoofing (an owned source accepted only from alpha's MAC) | **still answered, v4 and v6; 0 drops** |

- So no reply left beta's own uplink with the VIP as source: replies went
  back through alpha, as the provider requires. Cilium's ETP Local reply
  path honours the border's return rule.
- `tcpdump -i any` on beta saw nothing (Cilium's eBPF redirects skip it):
  run 3 counts the tunnel's WireGuard bytes instead.

Design input (T25): the small border is `border.ownedPrefixes` plus
`border.transit.<upstream>` on the machine that answers the block, with
no `upstreamPeers` on it. So T25's "no transit tunnel" is wrong: **the
transit tunnel is the return path** and stays; what goes is the owner's
upstream BGP session. The upstream end keeps its own session (or a
static route from the provider). The transit tunnel is a Cilium device.
