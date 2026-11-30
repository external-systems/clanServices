# Run F: public ingress (probes 16 to 19), UC1 on rke2

- Branch `probes-2026-11-30-f` (from `data-plane-contract`). `nat-gateway-kube`
  takes `distro` and `probe`; new suite `probe-ingress-rke2`: alpha (hrobot
  class, IPv4 gateway, `node.kubernetes.io`, zone hel1-dc2), beta (hcloud
  class, IPv6-only NIC, CLAT, zone hel1-dc3), `client6` (an outside IPv6
  host; the "provider" routes beta's `2001:db8:b::/64` to beta), `meta` (a
  metadata server at 169.254.169.254 on beta's link).
- A `node-bgp` pool `public6` = `2001:db8:b::/112`, owner beta. The data-plane
  `floaty` pool (`floating`, candidates alpha and beta) for probe 18.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe defect in F17 (failed, 375 s script) | capture without `-U`: the pcap stayed empty, a 20 s wait timed out. Raw: `run-f-1.txt`. Fixed in `aace83d` |

### Probe 16 verdict: VERIFIED-VM, holds (rke2)

- Labels per machine are rendered: alpha `clan.lol/class=hrobot`,
  `topology.kubernetes.io/region=hel1`, `zone=hel1-dc2`; beta `hcloud`,
  `hel1`, `hel1-dc3`. No cloud controller: no taints, both Ready.
- beta has no IPv4 on its NIC; its IPv4 default is `via 192.0.0.2 dev clat0`.
- Pod to pod across the classes: alpha pod to beta pod (v6) True, beta pod to
  alpha pod (v6) True, beta pod to alpha pod (v4, through the CLAT) True.
- DP-K19 mix proven; DP-K18 (node name = machine name) holds in passing.
