# Run T (round 3): `admin` reaches ClusterIPs (probe L, T19)

- Branch `probes-2026-11-30-t` (from `probes-2026-11-30-m`). Suite
  `probe-clients` (k3s-data-plane + leaves xmember, xclient, xadmin, with
  the run-M prototype: routes by level, client and admin leaves as a
  Service source class). Prototype `run-t.patch`.
- The stock phases after the probe fail in this fixture (derived devices,
  as in runs G and M): not results.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe phases ran; stock phase `shared-bgp ECMP to the foreign router` failed after them (expected in this fixture) | raw: `run-t-1.txt` |

## Probe L: ClusterIPs for `admin` (VERIFIED-VM): fix HELD

curl rc: 0 answered, 7 refused or no route, 28 dropped. Target: the
ClusterIP of `httpbin-cluster`.

| Step | admin | client | member | outsider (router, forced route via a node's underlay) |
|---|---|---|---|---|
| today | 7 (no route) | 7 | 7 | 28 |
| + admin: route to the ClusterIP (source = its loopback), WireGuard allowed-ips, leaf contract; spine destination contract | **28** | - | - | 28 |
| + Cilium `bpf-lb-external-clusterip: true` (agents restarted) | **0**, source kept (`192.168.77.23`) | 7 | 7 | **28** (both nodes) |
| client and member with a FORCED route | - | 7 | 7 | - |

- Today: `admin` gets pod routes but no Service CIDR routes:
  `services` routes are only sent when the cluster advertises ClusterIPs
  (`facts.bgp.advertiseClusterIPs`), which no cluster does
  (`routed-fabric/default.nix`). D13's "admin: also ClusterIPs" is not
  met.
- With routes and contracts, the SYN reaches alpha's fabric link (capture)
  and Cilium drops it: external traffic to a ClusterIP needs
  `bpf-lb-external-clusterip`.
- With the setting on, the outsider is still refused. The kube guard
  counts it: `ip daddr { 10.1.0.0-10.2.255.255 } counter packets 8 ...
  drop comment "outside to the cluster's pods and Services"`. The setting
  does not open ClusterIPs to the underlay.
- The kubernetes API ClusterIP (443) does not answer the admin leaf (its
  backend is the host API on 6443; leaves never reach the API: run M).
- Controls with the setting on: pod to ClusterIP True, beta host to
  ClusterIP True, admin and client to the private VIP True.

Design input (T19): `admin` leaves get the Service CIDRs as routes
(always, not tied to advertising ClusterIPs), their leaf contract and the
spine's destination contract carry them, and Cilium runs with
`bpf-lb-external-clusterip: true`. `client` and `member` stay without.
The kube guard keeps outsiders out.
