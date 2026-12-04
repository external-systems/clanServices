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
| 5 | failed in probe P: my table lookup loop returned non-zero (probe defect) | |
| 6 | probe ran; same stock failure after it | raw: `run-w-6.txt` |
| 7 | probe ran; same stock failure after it | raw: `run-w-7.txt`. **The small border holds** |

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

## Probe P (run 6): the steering rule on a Cilium upstream end (VERIFIED-VM)

- alpha has no route table into the tunnel; the upstream end gets
  main-table routes `192.0.2.128/28 dev rt64...` (the fabric's BGP /32 for
  the VIP beats them). The probe made table 4242 (`192.0.2.128/28 dev
  rt64...`) and the rule `iif eth1 to 192.0.2.128/28 lookup 4242`.
- With the rule: router -> `192.0.2.131` still fails (curl rc 7: refused),
  **0 bytes** in the tunnel, the fabric link quiet. A fabric member
  (alpha's host) reaches `192.0.2.131` over the fabric (HTTP 200); the
  shared VIP `.130` answers (alpha's local backend).
- Reading: alpha's uplink is one of Cilium's devices, so Cilium sees the
  packet first. `192.0.2.131` has a frontend on every node; with ETP
  Local and no backend on alpha, Cilium answers "no backend" (its
  default `service-no-backend-response` is `reject`: an ICMP error, rc 7)
  before any routing. Run 7 checks this and emulates an upstream end
  without Cilium on its uplink.

## Probe P (run 7): the small border with a non-Cilium uplink and the steering rule (VERIFIED-VM): fix HELD

- Confirmed: Cilium's `service-no-backend-response` is `reject`; router ->
  `192.0.2.131` via a Cilium uplink with no local backend: curl rc 7.
- Emulated an upstream end without Cilium on its uplink: a
  `CiliumNodeConfig` for alpha with `devices` minus eth1 (agent
  restarted; alpha's devices: the fabric link, the loopback, the tunnel).

| `192.0.2.131`, backend only on beta | router result | the tunnel (beta rx / tx) |
|---|---|---|
| no steering rule | **000** x10 (the SYN takes the fabric /32 route; the outside source dies there) | ~0 |
| steering rule `iif eth1 to 192.0.2.128/28 lookup <tunnel table>` on alpha | **200** x10 | **+16 kB in / +214 kB out**: the requests came in by the tunnel, the replies left by it |
| with the provider's anti-spoofing on the router | answered, origin kept (`192.168.1.3`); 0 drops | |

- Cilium's reply path on beta honours the owner's return rule (`from
  192.0.2.128/28 lookup 22095` -> `default dev rt64...`): the replies left
  by the tunnel, never by beta's uplink.

Design input (T25, the small border):

1. On the owner: `border.ownedPrefixes` and `border.transit.<upstream>`
   (the transit tunnel is the return path; it is a Cilium device). No
   upstream BGP session on the owner.
2. On the upstream end, routed-fabric adds a **steering rule**: traffic
   that arrives on its uplink for an owned prefix uses a table whose route
   for the prefix is the tunnel (today it only adds main-table routes,
   which the fabric's /32 for the VIP beats).
3. **The upstream end's uplink is not a Cilium device**, or the upstream
   end serves the VIP with its own local backend (then the tunnel is not
   used for that VIP). Cilium on the uplink rejects any VIP it cannot
   serve locally (ETP Local, `reject`).
4. A fabric member still reaches the VIP over the fabric (run 6: HTTP 200
   from alpha's host).
