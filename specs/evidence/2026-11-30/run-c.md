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
