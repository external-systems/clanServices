# Run C: forward table, fail closed (probes 5, 6, 7)

- Branch `probes-2026-11-30-c` (from `data-plane-contract` + `2026-11-29/probe2-fabric.patch`
  + `probe2-gateway.patch`). `router-kube` takes a `distro` (new suite `router-kube-rke2`).
- Phases: `probe C6` (default-deny forward table, counted pairs) and `probe C5`
  (beta's fabric links down: does a contract destination leave by its LAN link?)
  appended to `router-kube`; `probe C6` gateway form appended to `nat-gateway-kube`.

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1 | `router-kube-rke2` | **passed** (1293 s, script 789 s) | raw: `run-c-router-kube-rke2-1.txt`. C5 fix layer 2 did not load (`fwd` is an nft keyword); two controls defective (below) |
| - | `router-kube` (k3s) | stopped by me 1 min in | same defects; restarted with the fix (`9849ff5`) |
| 2 | `router-kube` (k3s) | **passed** (726 s) | raw: `run-c-router-kube-2.txt`. All controls clean |
| 3 | `nat-gateway-kube` (k3s) | **passed** (218 s script) | raw: `run-c-nat-gateway-kube-3.txt`; prototype `run-c.patch` |

### Probe 7 verdict: VERIFIED-VM, holds

The router that is a kube node works on rke2: every stock phase of `router-kube`
passes on `router-kube-rke2` (both firewalls, D71 WAN device, NAT44 egress for
pods/nodes/LAN client, routed IPv6, default deny, H21 labelled-only, DHCPv4 and
DNS, D69 NodePort not on the WAN, nftables restart and IfState no-op).

### Probe 6, router form: VERIFIED-VM (rke2)

Default-deny forward table on alpha (router + kube spine), pairs counted:

- Every control holds with it: egress (all IPv4 seen as the WAN, IPv6 routed),
  default deny and fabric-zone reach, H21 (labelled pod True, unlabelled False,
  both nodes), beta host to alpha's pod.
- Undeclared pair `servers -> home` through alpha: refused; the table counted
  the drops (`forward: no declared pair` 1, then 3).
- Counters: `servers-wan` 159, `home(fabric zone)-cluster` 26, `home-wan` 2,
  `replies` 63. **Every pod and fabric pair counted 0** (`pods-pods`,
  `pods-fabric`, `fabric-pods`, `fabric-fabric`, `pods-wan`, `fabric-wan`).
- Fact: on a Cilium node with BPF host routing, pod and fabric-to-pod traffic
  never passes netfilter's forward hook. The forward table judges host-routed
  traffic only (zones, transit). DP-H1/DP-K9 design: the table needs no pod
  pairs on a kube node; pod-bound safety stays with the eBPF guards (X-1).

### Probe 5, kube node: gap VERIFIED-VM (rke2); fix layer 1 HELD; layer 2 pending

- Contract on beta: pod CIDR `10.1.0.0/16`, LB blocks (`172.16.1.0/24`, three
  `192.0.2.x/28`), fabric origin `192.168.10.0/24`.
- **Gap**: beta's fabric links down. BGP routes are gone at once (0.0 s). Then
  alpha's pod, a VIP of the fabric pool and the fabric origin host are routed
  `via 192.168.1.1 dev eth2`: **3 of 3 packets each leave by the LAN link**.
- **Fix layer 1** (unreachable aggregates, metric 4294967000, for the whole
  contract): 0 packets leave, `No route to host`, all three.
- With BGP back and the aggregates in place: the pod and the origin route
  over the fabric again (BGP's more specific route wins); a VIP with no
  Service (`172.16.1.10`) stays `No route to host` (right: nothing announces
  it); `172.16.1.79` (the announced one) is routed. Controls: beta host to
  alpha's pod and to its own pod True; home to the labelled pod on beta True;
  egress PASS. Cilium's local pod routes are not shadowed.
- Probe defects of run 1 (not results): layer 2 (egress set) failed to load;
  the BGP-up control capture timed out on an empty capture; the pod-to-pod
  controls used `wget` against an `httpd` with no index (404 = rc 1).
  "BGP all up" did not return within 240 s although the routes were back:
  the k3s run prints the BGP summary there.

## Run 2 (k3s, fixed probe): results

### Probe 6, router form: VERIFIED-VM on both distros

Same counters on k3s: `servers-wan` 159, `home(fabric zone)-cluster` 26,
`home-wan` 2, every pod and fabric pair 0, undeclared pair dropped (1, then 3).
All controls hold with the table (egress, default deny, H21, beta to pod).

### Probe 5, kube node: VERIFIED-VM; fix HELD (layer 1); layer 2 loaded, not exercised

- **New gap, BGP up**: a fabric-pool address no Service announces
  (`172.16.1.10`) has no BGP route, so it follows beta's LAN default:
  **3 of 3 packets leave by the LAN while the fabric is healthy**. Pod and
  origin addresses go by the fabric (0 on the LAN).
- BGP down (links down; routes gone in 0.0 s): pod, VIP and origin all leave by
  the LAN, 3 of 3 each (same as rke2).
- Fix: unreachable aggregates for the whole contract + egress set
  (`oifname "eth2" ip daddr { contract } drop`, output and forward hooks).
  BGP down: 0 packets leave, `No route to host`, all three. The egress set
  counted 0: layer 1 caught everything first (layer 2 alone was proven on a
  fabric leaf in `2026-11-29/probe2-fabric.md`, FAB-1).
- BGP back with the fix: pod and origin over the fabric (BGP's more specific
  route wins); the unannounced VIP stays unreachable (closes the new gap).
- Controls with the fix, all True: beta host to alpha's pod and to its own pod,
  beta's pod to alpha's pod, alpha's pod to beta's pod, home to the labelled
  pod on beta, egress (pods and hosts reach the internet with the WAN address).
  Cilium's local pod routes are not shadowed.
- **New gap (link flap, IPv6)**: after `ip link set <fabric link> down; up`
  the IPv6 fabric session stays `Active` 4 min 31 s later; IPv4 is back. Cause
  (hypothesis, not proven): the kernel drops IPv6 addresses on link down
  (`keep_addr_on_down = 0`), and nothing re-adds them until IfState reapplies.
  Candidate fix: `net.ipv6.conf.<fabric link>.keep_addr_on_down = 1`, or
  netif's drift watch reapplies. Probe next: one flap, check `ip -6 addr` on
  the link, then the sysctl.
- DP-F3: `broken` for pod CIDRs, VIP blocks and origins confirmed on a kube
  node (both distros); the fix holds with Cilium. Add: unannounced pool
  addresses leak even with BGP up.

### Probe 6, gateway form: VERIFIED-VM, holds (run 3)

Default-deny forward table on alpha (gateway + kube node), pairs: pods,
fabric, `inside(eth1, fabric) -> jool0`, `jool0 -> eth2`, replies.

- With the table: `egress_all` PASS (alpha's pod by eBPF masquerade; beta's
  host and pod through the CLAT and alpha's NAT64); long flows all complete:
  alpha pod 150/150, beta pod 150/150, alpha host 150/150, beta host 150/150.
- Counters: `inside-translator` 322, `translator-uplink` 352, `replies` 7010;
  every pod and fabric pair 0; `no declared pair` 0 (nothing legal dropped).
- DP-H1 on a gateway: `fix-held`. Same fact as the router: on a Cilium node the
  forward table carries only host-routed pairs (here the translator's).
