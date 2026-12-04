# Run G: clients (probes 20 and 21)

- Branch `probes-2026-11-30-g` (from `data-plane-contract`). Suite
  `probe-clients` = `k3s-data-plane` + leaves `xmember`, `xclient`, `xadmin`
  (access member, client, admin; endpoints on the LAN) and `ynomad` (access
  client, NO endpoint, behind NAT router `znat1` on 10.5.0.0/24, roaming to
  `znat2` on 10.6.0.0/24). The probe variant derives Cilium `devices` (the
  extra leaves add fabric links), so the stock phases after G that need the
  hand-set eth1 device fail; they are not results.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe phases ran; the suite then failed at the stock "shared-bgp ECMP" (expected, devices) | raw: `run-g-1.txt`. My private Service was refused by admission (`192.168.77.0/24` is not inside the allowed sources): VIP reach per level not measured |

### Probe 20 verdict: VERIFIED-VM, holds

- ynomad (no endpoint) behind NAT A: BGP up; alpha sees its endpoint as the
  NAT's address `192.168.1.41:<port>`; reaches alpha's and beta's loopbacks.
- Roam A -> B (link down, other link up, new address, new default): fabric
  reachable again at once; **600 of 600 pings at 100 ms, 0 % loss**; **BGP not
  reset** (same established epoch); alpha's endpoint now `192.168.1.42:<port>`.
- Roam B -> A: the same (600/600, no reset, endpoint back to .41).
- Fabric §4 "a member without an endpoint dials out" `proven`, roaming too.

### Probe 21 (run 1): pods and ClusterIPs exact; VIP routes leak to `member`

| | member | client | admin |
|---|---|---|---|
| BGP routes received | loopbacks + `172.16.1.79`, `172.16.1.80`, `192.0.2.130` | the same | the same + `10.1.0.0/24`, `10.1.1.0/24` |
| node loopbacks | True | True | True |
| pod on beta (http) | False | False | **True** |
| ClusterIP (http) | False | False | False |
| API 6443 / kubelet 10250 | False / False | False / False | False / False |
| pod and ClusterIP with a FORCED route to the spine | refused | refused | - |

- **Gap**: a `member` leaf receives fabric-pool VIP routes (`172.16.1.79`,
  `.80`) and a node-bgp VIP (`192.0.2.130`); §7.1 says fabric addresses only.
  `client` receives the node-bgp VIP too (§7.1: fabric-pool VIPs).
- Pods: exact (admin only), and the spine enforces it on the data path
  (forced routes refused).
- No ClusterIP is advertised in this fixture, so admin's False is expected.
- Run 2: the private Service with the four leaf /32s as its ranges, and a
  forced route from the member to the VIP.
| 2 | same refusal again with the four leaf /32s as ranges; the suite then failed at the stock phase as in run 1 | raw: `run-g-2.txt`; prototype `run-g.patch`. **Same error twice: stop.** Run 2 repeated run 1's route and reach results exactly |

### Probe 21 verdict: VERIFIED-VM; two gaps

- Pods: exact per level (admin only), enforced by the spine on the data path.
  Node ports (6443, 10250): closed to every leaf. ClusterIPs: none advertised.
- **Gap 1 (routes)**: `member` receives fabric-pool VIP routes and a node-bgp
  VIP route, the same set as `client` (runs 1 and 2). §7.1: fabric
  addresses only for `member`; fabric-pool VIPs only for `client`.
- **Gap 2 (design conflict)**: admission (D78/D79 `clan-service-sources`)
  refuses a LoadBalancer Service whose `loadBalancerSourceRanges` name a
  non-node fabric leaf, as a range (`192.168.77.0/24`) and as /32s
  (`192.168.77.21/32` ...): the allowed sources are "the members (cluster
  nodes), the pods, the fabric's origins, `nodePorts.allowedSources`". So a
  `client` leaf, which §7.1 sends the private VIP routes, can never be
  admitted to a private LoadBalancer except through `nodePorts.allowedSources`
  or the namespace opt-out `clan.lol/service-sources=any`. The VIP reach per
  level stays NOT-RUN until the design says which source class `client`
  leaves are (owner).
