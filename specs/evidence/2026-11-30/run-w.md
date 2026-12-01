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
| 3 | probe P ran (WireGuard counters); same stock failure after it | raw: `run-w-3.txt` |
| 4 | probe ran; same stock failure after it | raw: `run-w-4.txt`. A VIP whose only backend is on beta |
| 5 | pending | the upstream end steers outside traffic for the owned block into the tunnel |

## Probe P (run 2): first look (CORRECTED by run 3)

| Check | Result |
|---|---|
| beta's return rule and table | table 22095: `default dev rt64f64e1700726` (the transit tunnel) |
| router's route to the VIP | via alpha only (BGP from alpha; beta has no upstream session) |
| alpha's route to the VIP | via the fabric link to beta |
| router -> VIP v4 / v6, no anti-spoofing | answered, origin kept (`192.168.1.3`, `2001:db8:1::3`) |
| router with the provider's anti-spoofing (an owned source accepted only from alpha's MAC) | **still answered, v4 and v6; 0 drops** |

- ~~So replies went back through alpha~~: wrong, see run 3. alpha
  served the VIP itself.
- `tcpdump -i any` on beta saw nothing (Cilium's eBPF redirects skip it):
  run 3 counts the tunnel's WireGuard bytes instead.

Design input (T25): the small border is `border.ownedPrefixes` plus
`border.transit.<upstream>` on the machine that answers the block, with
no `upstreamPeers` on it. So T25's "no transit tunnel" is wrong: **the
transit tunnel is the return path** and stays; what goes is the owner's
upstream BGP session. The upstream end keeps its own session (or a
static route from the provider). The transit tunnel is a Cilium device.

## Probe P (run 3): the counters correct run 2 (VERIFIED-VM)

20 requests of 20 kB from the router to `192.0.2.130`:

| WireGuard link | bytes moved |
|---|---|
| the transit tunnel (beta and alpha) | **0** |
| the fabric link alpha - beta | about 670 bytes (BGP keepalives) |

- The requests never reached beta. alpha's uplink is one of Cilium's
  devices and alpha runs a backend of `httpbin-node`, so alpha's Cilium
  served the VIP itself (ETP Local: a local backend), and the reply left
  alpha with alpha's MAC: that is why the anti-spoofing counted 0 drops.
  beta's return path was not used.
- beta's return route itself is right: `ip route get 192.168.1.3 from
  192.0.2.130 iif cilium_host` -> `dev rt64f64e1700726 table 22095` (the
  transit tunnel).
- Fact for the design: **when the upstream end is a Cilium node, it
  serves the owned VIPs with its own local backends**; the transit tunnel
  carries only what it does not serve. Run 4 checks a VIP with no backend
  on alpha.

## Probe P (run 4): a VIP whose only backend is on the owner (VERIFIED-VM): **gap**

`192.0.2.131` (`node-bgp` pool, ETP Local), backend pinned to beta,
labelled `clan.lol/outside=allow`:

| Check | Result |
|---|---|
| router's route | via alpha (BGP) |
| alpha's route | **via the fabric link** to beta (the fabric's BGP /32 beats the /28 that goes into the transit tunnel) |
| router -> VIP, 20 requests | **all fail** (`000`) |
| WireGuard bytes | the tunnel 0; the fabric link about 4.5 kB (the SYNs crossed it) |

- The SYNs arrive at beta on a **fabric link with an outside source**:
  D77 ("a fabric link never carries outside sources") drops them there.
  The tunnel exists, but the upstream end never puts the outside traffic
  into it, because the fabric announces the VIP /32 and the most
  specific route wins.
- So the small border is not finished by `border.transit` alone. Run 5
  tests a policy rule on the upstream end: traffic that arrives from
  outside (`iif <uplink>`) for an owned prefix uses the tunnel's table.
