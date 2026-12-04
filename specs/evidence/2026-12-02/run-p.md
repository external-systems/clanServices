# Run P: pods reach host services, hosts scrape pods (round 6, W4 suite B)

- Branch `probes-2026-12-02-k`, suite `probe-host-services`
  (`lib/gateway/tests/vm/probe-host-services.nix`). Prints only.
- Machines: `alpha` k3s server (clusterInit, spine), `beta` and `gamma`
  k3s agents (leaves), `mon` a fabric leaf with `access = "admin"` and no
  kube node, `outside` on the underlay LAN. Cilium 1.20.5, k3s
  v1.37.1+k3s1, FRR 10.7.1. The k3s prototype of `probes-2026-12-01-g`
  (no `timers delayopen`).
- Host services: a Python server (`who.py`) that answers and logs the
  caller's address, on `beta` and `mon`, ports 9100 and 9101.
- Pods: `client-<node>`, `metrics-<node>` (label `clan.lol/scrape=true`,
  ports 8080 and 8081), `plain-<node>` (no label, same ports), and
  `client-other` in namespace `other`.

## Runs

| # | Result | Raw |
|---|---|---|
| 1 | P1 to P5 ran; stopped in P6 (probe defect: Pod Security `baseline` refused the `hostNetwork` pod and my helper asserted) | `run-p-1.txt` |
| 2 | passed (`PROBE_HOST_SERVICES_OK`); P2 and P5 with counters at every hop and a capture at `mon` | `run-p-2.txt` |

No FRR abort in either run.

## Results

| # | Question | Verdict | Evidence |
|---|---|---|---|
| P1 | A pod reaches a systemd service on a kube node (beta), by default | **refused** (dropped by the node firewall `nixos-fw`, policy drop), from the same node and from another node, on the fabric and the underlay address | `P1 default: …: download timed out` |
| P1 | With one node-firewall row (`ip saddr <pod CIDR> tcp dport 9100 accept`) | **VERIFIED-VM**: both pods answered. The service sees the **pod's own address** (`10.1.0.181`, `10.1.1.82`): no masquerade toward a cluster node | `P1 with the row …`, `P1 source beta's service saw` |
| P2 | A pod reaches a systemd service on `mon` (no kube node), with a row on `mon` for the pod CIDR and the fabric loopbacks | **fails**: the SYN reaches `mon` with the source **`198.19.170.226`, the spine's own address on its link to `mon`**, so `mon`'s row does not match and `mon`'s firewall drops it. The host itself (beta) reaches `mon` (control) | `P2 capture on mon`, `P2 trace counters on alpha/mon`, `P2 the host itself (beta) -> mon` |
| P2 | Who rewrites the source? | our reading, not confirmed: Cilium on the spine (`alpha`, a kube node whose fabric links are Cilium devices) masquerades pod traffic that leaves toward an address outside `ipv4-native-routing-cidr` (`10.0.0.0/8`); `mon`'s loopback `192.168.77.9` is outside it. The service on `mon` cannot tell which pod or cluster called | `cilium config`, `P2 the route a pod packet takes` |
| P3 | The smallest opening for P1 | **one node-firewall row** (pod CIDR, one port). No Cilium rule (pods have no default egress deny). Controls: another port (9101) stays closed. A pod of another namespace **also** passes: the row cannot tell namespaces apart | `P3 add …`, `P3 control …` |
| P3 | The smallest opening for P2 | not reached: the row would have to name the spine's link address (every pod of the cluster, and any transit traffic, would look the same). The design question is the masquerade, below | — |
| P4 | An inside service address: a host announces a /32 in the fabric | **refused by design** (not weakened): `mon` does not advertise it, and the spine's per-peer in-filter for a leaf holds only that leaf's loopback (`ip prefix-list rf_p4_<peer> seq 5 permit 192.168.77.9/32`); the pool VIPs `172.16.1.0/24` and the pod blocks `10.1.0.0/16 ge 24` are the only other prefixes it accepts. A pod: `Network is unreachable`. The same after the address moved to `beta` | `P4 the spine's view: % Network not in table`, `P4 the spine's in-filters for mon` |
| P5 | `mon` (admin leaf, routes to the pod blocks) scrapes pods | **dropped**, every pod, both ports, labelled or not, and ICMP. The SYNs leave `mon`, pass the spine's forward hooks (14 of 14 counted at prerouting, forward and postrouting on `alpha`), and are never seen by `beta`'s netfilter (BPF host routing delivers at the device; upstream fact). No SYN-ACK. Most likely the pod guard (`mon` is `world`); the drop point was not traced with `cilium-dbg monitor` | `P5 trace counters on alpha`, `P5 capture on mon` |
| P5 | `mon` scrapes node targets of `beta`: kubelet 10250, Cilium agent metrics 9962, the node exporter 9100, Hubble 4244 | **dropped** (no row for `mon` in the node firewall; 9962 and 4244 are not served by this profile anyway: `prometheus-serve-addr` is unset) | `P5 mon -> beta :…` |
| P6 | Prometheus on a kube node of the same cluster (alpha's host) scrapes pods | **VERIFIED-VM, and wider than wanted**: the host reaches **every port of every pod** on its own node and on other nodes, labelled or not (8080 and 8081). Cilium sees the sender as `reserved:host` (own node) or `remote-node`; the pod guard admits both | `P6 alpha host -> …`, `P6 Cilium's identity …` |
| P6 | Prometheus as a `hostNetwork` pod | refused by Pod Security `baseline` in `default`; admitted in `kube-system` (exempt), and then reaches every pod port as above | `P6 a hostNetwork pod in default / kube-system` |
| P7 | A pod labelled for scraping stays closed to the outside | **holds**: the outside sender times out on both pods; `beta`'s kube table drops it (`outside to the cluster's pods and Services`, 6 packets). Control: `beta`'s host reaches `metrics-beta:8080` | `P7 …` |

## Corrected by run Q (2026-12-02, `run-q.md`)

- P5: the pod guard drops `mon` (Cilium: `Policy denied by denylist`,
  identity `world-ipv4`). Traced in Q1.
- P2: each node masquerades its own pods. The one captured packet came
  from a pod on the spine; the spine does not masquerade transit
  traffic. The fix held in Q5.
- DP-K24 and DP-K25 held (Q4, Q5). DP-K26 is withdrawn (Q8). The
  design is `specs/host-services.md`.

## Proposed contract rows (not built)

- **DP-K24 (proposed, round 6).** A pod reaches a host service on a node
  of its own cluster only on a port the owner declares, and the service
  sees the pod's own address. Owner: kube. Mechanism: a typed
  `hostServices.fromPods = [ { port, protocol } ]` that renders one
  node-firewall row (pod CIDRs, port). Proof: `<distro>-hostile`: the
  declared port answers a pod with its address; another port stays
  closed; the outside still cannot reach the port. Open: the row admits
  every namespace; a namespace filter needs a Cilium egress policy.
- **DP-K25 (proposed, round 6).** A pod reaches a host service on a
  fabric member that is no kube node with its own pod address, on a port
  that member declares. Owner: kube, routed-fabric. Mechanism: the
  member's loopback joins the ranges Cilium never masquerades (BPF
  ip-masq-agent `nonMasqueradeCIDRs`, as DP-K8 does for mesh peers); the
  member's firewall row names the pod CIDRs and the port. Proof: a probe
  that shows the pod address at the member and the row closed for
  another port. Not booted yet.
- **DP-K26 (proposed, round 6).** A node of the cluster reaches a pod
  only on ports the pod declares for scraping. Owner: kube. Mechanism:
  the pod guard also denies `host` and `remote-node` to pods except on
  ports of pods labelled for scraping (for example
  `clan.lol/scrape-ports`). Proof: P6 inverted: another port is refused
  from a node; the kubelet's probes still work. Needs a probe first:
  kubelet health probes come from `host`.
- **DP-K20 (exists)** stays the answer for P5 (a member scrapes pods):
  round 6 confirms that without it nothing reaches a pod from `mon`.
- **Inside service addresses (P4).** Today refused by the fabric's
  per-peer filters, by design. A declared "inside service range" would
  need: a typed range in routed-fabric owned by named machines, the
  per-peer in-filter entries for exactly those owners, the pods' egress
  allowed to it, and the owners' firewall rows. Not proposed as a row
  until the owner wants it.

## Probe defects

- Run 1: `pod(..., host=True)` used `succeed`; Pod Security refused it
  and the probe stopped in P6. Run 2 records the refusal and retries in
  `kube-system`.
- `P1/P5 … drop counters` print nothing for `nixos-fw` drops: its drop
  policy has no counter. The traces of run 2 replace them.

## What it means

1. Pods to a host service on a node of the cluster: one firewall row
   per port is enough, and the service sees the pod's address (DP-K24).
2. Pods to a host service on another fabric member: today the pod's
   address is lost at the spine (Cilium masquerade). That is a design
   question, not a firewall row (DP-K25).
3. An inside /32 announced by a host is refused by the fabric's filters,
   as designed.
4. A non-node member (`mon`) reaches no pod: the scrape allowance
   (DP-K20) is still needed.
5. A node of the cluster reaches every pod port: wider than "Prometheus
   scrapes pods" needs (DP-K26 proposes to narrow it).
6. The outside stays closed to a pod labelled for scraping (P7 held).
