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
| 2 | **passed** (674 s script) | raw: `run-f-2.txt`. F17 source and F19 host-network half not proven (method); F18 first round failed |

### Probe 17 (run 2): VERIFIED-VM, holds; "source kept" NOT proven yet

- `public6` (node-bgp, beta's routed /64) got `2001:db8:b::50`. The provider
  routes beta's /64 to beta (`client6`: `via 2001:db8:1::2`).
- client6 to the VIP: 3 of 3 answered by beta's pod. Inside the fabric the VIP
  is a BGP /128 via beta (alpha: `proto bgp`); alpha's pod reaches it (beta).
- Controls: port 81 refused (rc 28); beta's unlabelled anchor pod refused.
- ETP Local: with the backend moved off beta, client6 gets `connection
  refused` (rc 7): no detour through alpha. Restored afterwards.
- Source: a capture `-i any` on beta saw 0 packets at the pod port: Cilium's
  eBPF redirect skips it. Not a result. Run 3 reads `REMOTE_ADDR` in the pod.

### Probe 18 (run 2): manual move works; first round failed

- Provider route to beta: 4 of 4 answered by beta's pod. Back to alpha: 4 of 4
  answered by alpha's pod. A move is one route change, no cluster action.
- The FIRST round to alpha (right after the DaemonSet rollout of F17's
  restore): 0 of 4 (`connection refused`). Cause not shown (likely the new
  pod not ready). Run 3 repeats the first round with a readiness wait.
- Inside the cluster the floating VIP answers from every node (beta's host
  reached it through alpha while alpha held it). "Only the holder answers"
  holds for outside traffic only because the provider sends it to one node.

### Probe 19 (run 2): gap VERIFIED-VM; fix HELD; host-network half pending

- beta's host reaches the metadata server (source `169.254.0.2`).
- **Gap**: an ordinary pod on beta reaches it too (`::ffff:169.254.0.2`: the
  pod is masqueraded to the node's link-local address). A pod on alpha does
  not (no route).
- **Fix HELD**: CCNP `endpointSelector: {}`, `enableDefaultDeny: {egress:
  false, ingress: false}`, `egressDeny: toCIDR 169.254.169.254/32`: the pod on
  beta times out. Controls with the fix: beta's pod to the internet over the
  CLAT, alpha pod to beta pod, client6 to the public VIP: all work.
- Host-network pod: refused by Pod Security baseline in `default`
  (`host namespaces (hostNetwork=true)`). Run 3 uses a privileged namespace.
| 3 | **passed** (524 s script) | raw: `run-f-3.txt`; prototype `run-f.patch` |

### Final verdicts (runs 2 and 3)

- **Probe 17: VERIFIED-VM, holds.** The pod reads `REMOTE_ADDR =
  2001:db8:1::66` (client6) on 3 of 3 requests: the source is kept through a
  node-bgp VIP on beta's own routed /64 with ETP Local. No detour when the
  local backend is gone (connection refused). DP-K19 and the public-ingress
  clause hold for a node-bound IPv6 subnet.
- **Probe 18: works, with a first-move gap on alpha (2 of 2 runs).** After the
  DaemonSet is ready, the FIRST time the provider routes the floating VIP to
  alpha, 4 of 4 requests are refused (`connection refused`). 5 s later alpha
  answers 4 of 4; moves to beta and back answer at once, source kept
  (`2001:db8:1::66`). Only alpha shows it; alpha's `eth1` (the inside zone)
  is not one of its Cilium devices (D71 picks eth2 and the fabric), beta's is.
  Hypothesis (not proven): until something primes the path, the packet on a
  non-device link meets the host stack, which refuses. Probe next: capture
  on alpha's eth1 and the host's RST source on the first move.
- **Probe 19: gap intermittent, fix HELD.** Host-network pod on beta (in a
  namespace labelled `pod-security.kubernetes.io/enforce=privileged`):
  reaches the metadata server, with and without the fix (right). Ordinary
  pod on beta: reached it in run 2 (`::ffff:169.254.0.2`), timed out in run 3
  before any fix. Pods on alpha never (no route). The CCNP `egressDeny`
  (default deny off) blocks it in both runs; controls hold. Note: Pod
  Security baseline refuses host-network pods in ordinary namespaces, so a
  cloud CSI driver needs a privileged namespace (day-2).
