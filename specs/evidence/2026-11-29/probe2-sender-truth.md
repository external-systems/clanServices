# Probe 2: sender-truth (X-1, X-5, GW-1, X-4, X-6)

- Date 2026-11-29. Base 07b4427. Throwaway branch `review-probe2-sender-truth`.
- Code: `probe2-sender-truth.patch` (beside this file).
- Kernel 6.18.59, Cilium 1.20.3, k3s, virtio NICs. All runs on euc-hel-0.
- Final state. Every line below is from the last run of its suite.

| Suite | Phases | Result | Time |
|---|---|---|---|
| `k3s-hostile` run 2 | boot, S1 (X-1, X-4), S2 (X-6) | passed | 1659 s |
| `router-kube` | boot, X-5 | passed | 248 s |
| `nat-gateway-kube` run 2 | boot, GW-1 | passed | 555 s |

Run 1 of `k3s-hostile` (failed, 2741 s) and of `nat-gateway-kube` had probe
defects of mine (a filter that stayed attached, a script without a shebang that
flooded the console, reused UDP ports). Their numbers are not used, except
option c and b4a of X-1, which were clean there and are marked "run 1".

How to read the X-1 lines: `FORGED` = packets captured INSIDE the unlabelled pod
on alpha, by the source the LAN outsider forged. Controls, short names:
`mem` member host to pod, `own` node to its own pod, `p2p`/`p2p6`/`p2pr` pod to
pod across nodes, `malL` a fabric non-member to a LABELLED pod, `outL` the real
LAN outsider to a LABELLED pod, `outLB` the outsider to a LoadBalancer front
(ETP Local, ranges = the outsider) of the labelled pod, `outU`/`malU` to the
UNLABELLED pod (must be F), `health` node to node, `egress` pod TCP to the LAN
host, `src` the source the LAN host sees.

## 1. X-1: forged source from the LAN into an unlabelled pod

Verdict: **VERIFIED-VM**. Three mechanisms hold, three do not.

The gap, same run, before any filter:

```
FINDING X1 [0: eth1 IS a Cilium device, no filter (the gap)] FORGED: {'real': 0, 'beta-fabric': 2, 'beta-pod': 2, 'beta-underlay': 0, 'mallory-fabric': 0, 'beta-fabric6': 2, 'beta-pod6': 2, 'mallory-forging-a-pod-over-the-fabric': 0}
controls: {mem: T, own: T, p2p: T, p2p6: T, p2pr: T, malL: T, outL: T, outLB: T, outU: F, malU: F, health: T, egress: T, src: ['192.168.1.1']}
```

New: the gap is also IPv6. A forged NON-member fabric address (mallory's) gets 0:
it is `world` for Cilium. Only member and pod addresses are trusted identities.
Cilium attaches with tcx: `eth1(3) tcx/ingress cil_from_netdev ... link_id 35`.

| Option | FORGED (v4 fabric, v4 pod, v6 fabric, v6 pod) | Controls | Verdict |
|---|---|---|---|
| a' Cilium prefilter flag on, LB acceleration off | 2 2 2 2 | all as baseline | **does nothing**: no XDP program is attached |
| a1 Cilium prefilter + `bpf-lb-acceleration=best-effort` + CIDRs | 0 0 0 0 | all as baseline | holds, wrong shape (below) |
| b1 nft `netdev` ingress hook, priority -500 | 2 2 2 2 | baseline | **REFUTED**: runs after Cilium |
| b2 classic tc flower pref 1, Cilium on tcx | 2 2 2 2 | baseline | **REFUTED**: runs after Cilium |
| b3 own XDP program, native (virtio) | 0 0 0 0 | baseline | **HOLDS** |
| b3 own XDP program, generic | 0 0 0 0 | baseline | **HOLDS** |
| b4a own tcx program attached before Cilium (run 1) | 0 0 0 0 | baseline | **HOLDS** |
| b4b own tcx program attached after Cilium, `prepend` | 0 0 0 0 | baseline | **HOLDS** |
| b5 `enable-tcx=false`, `bpf-filter-priority=2`, tc flower pref 1 | 0 0 (v4) | baseline | holds, but moves Cilium off tcx |
| c LAN link not in `devices` (run 1) | 0 0 0 0 | `outL` F, `outLB` F, `egress` F, `src` = pod address | holds, breaks the outside path |
| d `enable-host-legacy-routing=true` | 0 0 0 0 | `outL` F, `malL` F, `outLB` F, `egress` F | holds, breaks the label gate |

Evidence lines:

```
FINDING X1 [b1: nft netdev ingress drop on eth1 (priority -500)] FORGED: {'real': 0, 'beta-fabric': 2, 'beta-pod': 2, ... 'beta-fabric6': 2, 'beta-pod6': 2}
FINDING X1 [b1] nft netdev counters: ip daddr 10.1.0.0/16 counter packets 0 bytes 0 comment "seen: to a pod"; ip saddr { 10.1.0.0/16, 192.168.77.0/24 } counter packets 0 bytes 0 drop comment "forged v4"
FINDING X1 [b2: tc flower drop pref 1 on eth1 while Cilium uses tcx] FORGED: {... 'beta-fabric': 2, 'beta-pod': 2 ...}; tc stats: Sent 0 bytes 0 pkt
FINDING X1 [b3: own XDP program, native mode] FORGED: all 0; deny hits: {10.1.0.0/16: 2, 192.168.77.0/24: 4}
FINDING X1 [b3: own XDP program, generic mode] FORGED: all 0; deny hits: {10.1.0.0/16: 4, 192.168.77.0/24: 8}
FINDING X1 [a': prefilter with the ranges, acceleration disabled] FORGED: {... 'beta-fabric': 2, 'beta-pod': 2, 'beta-fabric6': 2, 'beta-pod6': 2}   (bpftool: no xdp on eth1)
FINDING X1 [a0: prefilter on, XDP attached, no CIDR] FORGED: {... 2, 2, 2, 2}
FINDING X1 [a1: prefilter with the pod and fabric ranges, XDP attached] FORGED: all 0 (incl. mallory-forging-a-pod-over-the-fabric: 0)
FINDING X1 [b5-0: tcx off, no filter (the gap in classic tc mode)] FORGED: {... 2, 2, 2, 2}
FINDING X1 [b5: tc flower pref 1 ahead of Cilium's classic tc filter (tcx off)] FORGED: {'beta-fabric': 0, 'beta-pod': 0, 'beta-fabric6': 2, 'beta-pod6': 2}; tc stats: 10.1.0.0/16 dropped 2, 192.168.77.0/24 dropped 4
FINDING X1 [d: legacy host routing, no filter] FORGED: all 0; controls: {mem: T, own: T, p2p: T, p2p6: T, p2pr: T, malL: F, outL: F, outLB: F, outU: F, malU: F, health: T, egress: F}; nft "outside to the cluster's pods and Services" 0 -> 22
FINDING X1 [restored: no filter (the gap again)] FORGED: {... 2, 2, 2, 2}
FINDING X1 [b4b] tcx attach with prepend, Cilium already attached: eth1(3) tcx/ingress st_tcx prog_id 1064 / eth1(3) tcx/ingress cil_from_netdev prog_id 3897 link_id 49
FINDING X1 [b4b: own tcx program prepended ahead of Cilium] FORGED: all 0; controls baseline
FINDING X1 [b4b': own tcx program after an agent restart] FORGED: all 0; order unchanged (st_tcx first, cil_from_netdev prog_id 4414)
FINDING X1 [b4b-link] link down/up: st_tcx still first
```

(In b5 the IPv6 flower filters did not load: `Protocol mismatch filter specified
priority`, my command. The v6 packets passing is an accidental control: only
the installed v4 filters dropped.)

### Answers to the key questions

- **Order on this kernel: XDP, then tcx, then classic tc, then the nft netdev
  ingress hook.** Cilium's `cil_from_netdev` redirects to the pod, so nothing
  after it sees the packet. nft `netdev` ingress with any `priority` runs
  after Cilium (0 packets counted while the packets arrived in the pod).
  `egress` on the pod link saw 0 too (a redirect does not pass it). Option b as
  nft is dead.
- **What 1.20.3 offers as a prefilter:** two flags, `--enable-xdp-prefilter`
  and `--bpf-lb-acceleration`. `prefilter-device` and `prefilter-mode` do not
  exist. `enable-xdp-prefilter` alone attaches nothing (a'). It works only with
  LB acceleration on (`best-effort` attached native XDP on virtio:
  `eth1(3) driver id 2129`, `mode=xdpdrv`; the WireGuard links were skipped:
  `operation not supported ... ignoring due to best-effort`).
  The deny list is runtime state through the agent API
  (`cilium-dbg prefilter update --cidr ...`), no Helm value, no CRD. It is ONE
  list for every XDP device, not per device: it left the fabric links alone
  only because WireGuard has no XDP. It survived an agent restart (pinned
  maps: `prefilter list after the agent restart` shows the 4 CIDRs); a reboot
  would empty it. Shape is wrong: not declarative, not per link, tied to a
  load-balancer feature, fails open (a').
- **Own program ahead of Cilium: works, both as XDP and as tcx.** Cilium
  attaches with `Anchor: link.Tail()` (`pkg/datapath/loader/tcx.go`, v1.20.3),
  so a program put first stays first: over agent restarts, config changes, a
  link down/up, and whether it was attached before or after Cilium.
  `bpftool net detach tcx_ingress` cannot remove it once Cilium is behind it
  (`Device or resource busy`): detach needs the link or program id.
- **Option c** (run 1): the kernel path and the existing nft guards drop every
  forged packet (`fabric source from outside the fabric` +4/+2 v6, `outside to
  the cluster's pods and Services` +19). But the pod leaves with its pod
  address (`src: ['10.1.0.7']`, `egress` F) and a real LAN client reaches
  neither a labelled pod nor a Service front. Right only for a link with no pod
  egress and no Service front. D71 needs the default-route link in `devices`.
- **Option d (legacy host routing):** netfilter then sees everything, and the
  kube nft guard drops the outsider BEFORE the label gate: `outL`, `malL`,
  `outLB` all F, and `egress` F. It replaces the label design, it does not add
  to it. Not a fix.
- **Other flags (READ-ONLY, `cilium-agent --help` in the VM):** no source
  verification for devices. `--policy-cidr-match-mode` only widens what a CIDR
  rule selects. `--enable-host-firewall` judges the host endpoint, not
  pod-bound traffic by link. A CCNP `fromCIDR` deny cannot help: the identity
  is taken from the forged address, which is a pod's. NOT-RUN as VM probes;
  the datapath code (`resolve_srcid_ipv4` in `bpf_host.c`: ipcache lookup of
  `saddr`) says why.

### Best design

**An own tcx (or XDP) source filter on every non-fabric Cilium device** (b4/b3).

- Holds, both families, with every control green.
- Least mechanism: one 60-line C program (`tests/probe/sender-truth.bpf.c` in
  the patch: one LPM trie per family, drop on match), built by clang at Nix
  build time, loaded by a oneshot unit, deny set = fabric pools + pod CIDRs +
  fabric origins from the facts already in the repo.
- tcx over XDP: tcx works on every link type (XDP native needs driver support;
  WireGuard has none; generic XDP works but is the slow path). XDP is the
  choice only where volume matters.
- Fail closed: order the unit before k3s/rke2 and make the kube unit require
  it. Attached before Cilium it is ahead from the first packet. Add it to the
  guard-presence check of item 5 (`bpftool net show dev <link>` lists it).
- Cheap to prove: the `FORGED` capture of this probe is the hostile verdict
  (K05f), baseline as its control.
- Does it need Cilium on tcx? Yes for the tcx form. `enable-tcx` is the default
  on this kernel; assert it in `contradictions`.
- rke2: same Cilium, same attach mode expected. NOT-RUN on rke2.

Open: one unexplained `outLB: F` in the round after the agent restart with the
filter attached (`b4b'`), where `outL` was T. The LB front was T in every other
round of run 2, with and without filters. Likely the front not yet programmed
45 s after the restart. Rerun before believing either way.

## 2. X-5: forged pod address from a `fabric = true` router zone

Verdict: **VERIFIED-VM**. Fix **HELD**.

```
FINDING X5 [0 today] packets inside the UNLABELLED pod on beta, by the home client's forged source: {'real': 0, 'a pod of alpha': 2, 'the labelled pod of beta': 2, "alpha's node address": 0, "beta's node address": 0, 'a servers-zone address': 0, 'a pod of alpha (IPv6)': 2}
FINDING X5 [0 today] packets inside the UNLABELLED pod on alpha (the router's node), forged a pod of beta and beta's node address: 2
FINDING X5 [fix: zone source validation on the router] ... on beta: all 0
FINDING X5 [fix: zone source validation on the router] ... on alpha (the router's node): 0
FINDING X5 [fix] counters: iifname "eth3" ip saddr != 192.168.10.0/24 counter packets 14 bytes 1176 drop; iifname "eth3" ip6 saddr != { ::, 2001:db8:3::/64, fe80::/10 } counter packets 2 bytes 208 drop
FINDING X5 [fix removed again (the gap is back)] ... {'a pod of alpha': 2, 'the labelled pod of beta': 2, 'a pod of alpha (IPv6)': 2}; on alpha: 2
```

Controls, identical before and with the fix: the home client reaches the
labelled pod on alpha and on beta (IPv4, and IPv6 `404`), not the unlabelled
ones; NAT44 to the internet; routed IPv6; a DHCPv4 lease; the zone's resolver;
IPv6 neighbour discovery of the router; a pod's IPv4 egress.

- New: the gap is also IPv6, and it also reaches a pod on the router's OWN
  node (part 1 saw 0 there).
- The rules that held (router, prerouting, priority raw - 10):
  `iifname <zone link> ip saddr != { zone v4 } drop` and
  `ip6 saddr != { zone v6, fe80::/10, :: } drop`, with one accept ahead for a
  DHCPv4 discover (`ip saddr 0.0.0.0 udp sport 68 dport 67`).
- The receiving-node filter of item 1 does NOT cover X-5. On beta the forged
  packet arrives on a fabric link (`10.1.1.6 via ... dev rf66cac445797bf`),
  where a pod source is legal. Only the first hop can tell.
- One rule, two link classes: an outside link denies the inside ranges (item 1);
  an inside link (a zone) allows only its own prefixes (this item). The fact is
  `fabricInside.<link>.sources`, as findings.md proposed.
- Limit: nft at prerouting is enough here only because a router zone link is
  never a Cilium device (asserted, `routerViolations`). If it ever were, the
  rule would have to be the tcx filter of item 1.

## 3. GW-1: pods and the translator

Verdict: **VERIFIED-VM**. The proposed fix holds for pods only. A better one held for all.

New BIB entries per round, by IPv6 source (fresh UDP ports every round).
`fd10:1:0:1::f3a0` = the pod on the gateway. `fd64::1` = the gateway host and a
hostNetwork pod. `2001:db8:1::c1a2` = beta's CLAT, the declared client (control).

```
[0 today]                              {'2001:db8:1::c1a2': 34, 'fd64::1': 117, 'fd10:1:0:1::f3a0': 62}   nat64-undeclared +0
[F1 egressDeny toCIDR pool6]           {'2001:db8:1::c1a2': 34, 'fd64::1': 120}
[F1b egressDeny toCIDRSet, except beacon] {'2001:db8:1::c1a2': 34, 'fd64::1': 123}
[policies removed (the gap is back)]   {'2001:db8:1::c1a2': 34, 'fd10:1:0:1::f3a0': 62, 'fd64::1': 114}
[F3 allowlist on the output hook too]  {'2001:db8:1::c1a2': 35, 'fd10:1:0:1::f3a0': 62}                   nat64-undeclared +492111
[F2 allowlist inside the namespace]    {'2001:db8:1::c1a2': 21}        in-namespace counter: 473 drops
[all fixes removed (the gap is back)]  {'fd10:1:0:1::f3a0': 62, 'fd64::1': 111}
```

- **New gap GW-1b:** the gateway HOST and any hostNetwork pod create BIB
  entries too (117). Local packets pass `output`, never `forward`, so the
  allowlist never judges them.
- **F1** (`CiliumClusterwideNetworkPolicy`, `endpointSelector: {}`,
  `enableDefaultDeny: {egress: false, ingress: false}`,
  `egressDeny: [{toCIDR: [pool6]}]`): HELD for pods, UDP, TCP and ICMP. The
  declared client still translates (beta's host and beta's pod through the
  CLAT: `::ffff:198.51.100.1`). It cannot hold for hostNetwork pods or the
  host: they are not endpoints (host endpoint policy `Disabled`).
  - Cost: it is clusterwide (a selector has no node term). A pod on a CLIENT
    node can no longer address pool6 directly (today it can), and with plain
    `toCIDR` no pod can ask the beacon (it is inside pool6).
  - F1b (`toCIDRSet: [{cidr: pool6, except: [beacon /127]}]`) gives the beacon
    back to pods on beta and still blocks the translator.
  - TRAP (run 1, VERIFIED-VM): the same policy without `enableDefaultDeny` put
    every pod into egress default deny: pod egress, cluster DNS and pod-to-pod
    all failed.
- **F3** (the host table's `to_translator` chain also from `hook output`): HELD
  for the host and hostNetwork pods. Does NOT stop the pod (62): Cilium's eBPF
  sends a pod's packet straight into `jool0`, past `forward` and `output`.
- **F2** (source allowlist inside the translator's namespace, prerouting
  priority -100, ahead of Jool's hook at -75): **HELD for pods, the host and
  hostNetwork pods at once.** One rule, no Cilium object, the last hop before
  Jool, in a place eBPF cannot bypass.
- **Side effect of F2 and F3, VERIFIED-VM:** the gateway's own health check
  probes from the host (`fd64::1`). Both fixes drop it: `health.json` went
  `"state": "down"`, `nat64-beacon` went inactive, and beta's host could no
  longer ask the beacon. The health probe needs its own identity first: a
  dedicated source address in the allowlist, and an `output` rule that only the
  health unit's uid may send from it. **NOT-RUN.** Cheapest probe: F2 plus that
  address in this suite (one 10 min run).
- Unexplained: with F3 `nat64-undeclared` rose by 492111 packets in about a
  minute. Something on the host retries hard when `output` drops its packets
  to pool6. Find it before building anything on `output`.
- Baseline oddity: a pod ON the gateway node cannot ask the beacon today (rc 1
  in every round, also round 0).

Recommendation: F2 as the wall (generated from the same three sets as the host
table), after the health probe has its own source. F1b only as depth for pods.
F1 alone leaves GW-1b open.

## 4. X-4: a kube node with two outside links

Verdict: **VERIFIED-VM**. Fix **HELD**.

```
FINDING X4 [0: eth1 a device, no forward guard] alpha forwards between its two outside links: {'outsider pings far (IPv4)': T, 'outsider TCP to far (IPv4)': T, 'outsider pings far (IPv6)': T, 'outsider TCP to far (IPv6)': T, 'far TCP to outsider (IPv4)': T}
FINDING X4 [0: eth1 a device, forward guard ON] ...: all F
FINDING X4 [0: eth1 a device] fabric relay through the spine with the guard (mallory pings beta): T
FINDING X1 [0: eth1 a device, forward guard ON] controls: {mem: T, own: T, p2p: T, p2p6: T, p2pr: T, malL: T, outL: T, outLB: T, outU: F, malU: F, health: T, egress: T, src: ['192.168.1.1']}
forward hook: "pair fabric-fabric" packets 12 accept; "forward: no declared pair" packets 10 drop; every pod pair 0 packets
```

- Today the kube spine routes between its LAN link and a second outside link,
  both families, both directions. Same with the LAN link outside `devices` and
  with legacy host routing (run 1).
- Prototype: one table, `type filter hook forward priority filter - 10; policy
  drop`, accepts for the pairs pods-pods, pods-fabric, fabric-pods,
  fabric-fabric, pods-uplink, uplink-pods (`ct state established,related`).
  Every control stayed green.
- **BPF-host-routed pod traffic never enters the forward hook** (every pod pair
  counted 0 while pod traffic flowed). The table cannot break it and cannot
  guard it. Under legacy host routing the same pairs counted (run 1: 16, 21,
  29), so the pairs must be declared anyway, or a datapath change cuts pods.
- Not covered here: router zones and the NAT64 gateway (their tables already
  default-deny their own links). Cheap probe: the same table in `router-kube`
  and `nat-gateway-kube`, pairs from `forwardLinks`.

## 5. X-6: guard presence

Verdict: **VERIFIED-VM**. Two designs held. One did not.

Port 22 in these lines is a stand-in listener (`nc`), not a real sshd: the
suite's node has none. It shows only that nothing of the designs stops or
depends on it; with `nixos-fw` present the LAN outsider does not reach it.
Short names: `fwd` the outsider reaches `far` through alpha, `outL`/`outU` the
outsider to the labelled/unlabelled pod, `p2p` pod on beta to pod on alpha.
Windows: the outsider polls each port every 0.1 s from the break on.

Today:

```
[0 today: stop nftables]    state 12 s after: nftables inactive, k3s frr haproxy active, ip_forward 1 1; open: [22, 179, 6443, 9963, 10250]; {fwd: T, outL: T, outU: F, p2p: T}; windows: 179/6443/10250 open from +0.2 s until the repair
[0 today: nft flush ruleset] state: nftables ACTIVE, all active, 1 1; open: [22, 179, 6443, 9963, 10250]; same windows
```

New: `nft flush ruleset` leaves `nftables.service` active, so nothing bound to
the unit can see it. Port 9963 (the state beacon) opens too.

| Design | stop nftables | flush ruleset | one table deleted | 8 reloads | restart nftables | Recovery |
|---|---|---|---|---|---|---|
| B `BindsTo=nftables.service` | ports never open; `fwd` T | **all open** (blind) | not run | no bounce | **bounces k3s, frr, haproxy** | **never**: units stay down after `start nftables` |
| A verifier unit, listeners `BindsTo` it, it `Upholds` them | open 1.0 to 1.4 s, then closed; `fwd` F | open 0.7 to 1.0 s; `fwd` F | never open; `fwd` F | no bounce | no bounce (the gap was shorter than the 1 s poll) | on its own, about 25 s, full cluster restart |
| L lockdown table, verifier loads it | never open; `fwd` F | open 0.2 to 0.3 s; `fwd` F | never open; `fwd` F | no bounce | no bounce | on repair, 0 to 2 s, nothing restarts |
| L + self-restore (`reload-or-restart nftables`) | open 0.5 s | open 0.4 s | not run | no bounce | no bounce | on its own in about 1 s, nothing restarts |

```
FINDING X6 [B BindsTo=nftables.service: nft flush ruleset] open to the outsider 12 s after the break: [22, 179, 6443, 9963, 10250]
FINDING X6 [B BindsTo=nftables.service] `systemctl restart nftables` (stop + start), 25 s later: bounced: ['k3s', 'frr', 'haproxy']
FINDING X6 [B BindsTo=nftables.service: stop nftables] 25 s after the repair: active inactive inactive inactive ...; units were [inactive inactive inactive]; started by hand
FINDING X6 [A verifier unit] 8 x `systemctl reload nftables` (what a switch does): bounced: []
FINDING X6 [A verifier unit + BindsTo + Upholds: stop nftables] state 12 s after: inactive inactive inactive inactive; open: [22, 9963]; {fwd: F, outL: F, outU: F, p2p: F}; windows: {179: 'open 9 times, from +0.2 s to +1.4 s', 6443: '... to +1.1 s', 10250: '... to +1.2 s'}; 25 s after the repair: all units active on their own; bounced: ['k3s', 'frr', 'haproxy']
FINDING X6 [A ...: nft flush ruleset] state: active inactive inactive inactive 0 0; windows: {179: 'to +1.0 s', 6443: 'to +0.7 s', 10250: 'never open'}
FINDING X6 [A ...: one guard table deleted] state: active inactive inactive inactive 0 0 nixos-fw routed-fabric-mesh; windows: never open
FINDING X6 [L lockdown verifier (plain): stop nftables] state 12 s after: inactive active active active 1 1 st-lockdown; open: [22]; {fwd: F, outL: T, outU: F, p2p: F}; windows: 179/6443/10250 never open; bounced: []
FINDING X6 [L lockdown verifier (plain): nft flush ruleset] windows: {179: 'open 2 times, from +0.2 s to +0.3 s', 6443: '... +0.3 s', 10250: 'open 1 times'}; bounced: []
FINDING X6 [L lockdown verifier (restore): stop nftables] state 12 s after: active active active active 1 1 kube-k3s nixos-fw routed-fabric-mesh; windows: {179: 'open 4 times, from +0.1 s to +0.5 s' ...}; bounced: []
FINDING X6 Cilium's iptables rules after the flushes: tables left: kube-k3s nixos-fw routed-fabric-mesh; CILIUM rules: 0
```

Which wiring held:

- **B does not hold.** Blind to a flush, bounces the cluster on an nftables
  restart, never recovers (`BindsTo` stops, nothing starts again).
- **A holds, at a price.** The unit: `ExecStartPre=` check that every guard
  table exists, then write the forwarding sysctls to 1; `ExecStart=` a 1 s
  check loop; `ExecStopPost=` sysctls to 0; `Restart=always`, `RestartSec=2`,
  `StartLimitIntervalSec=0`; `Upholds=` the listeners; each listener
  `BindsTo=` and `After=` it. Guard gone: listeners stopped and forwarding off
  within 1.4 s. Guard back: everything returns by itself. Reloads do not
  bounce. Price: any transient loss restarts k3s, FRR and HAProxy (about 25 s,
  BGP sessions drop), and `ip_forward = 0` also stops the eBPF pod paths
  (`outL` F, `p2p` F). 9963 stayed open (the beacon unit was not bound; bind
  it). Run 1 lesson: a verifier that restarts with no delay drives k3s' helper
  units (`k3s-*-pki-seed`, `k3s-*-token-stamp`) into `start-limit-hit`, and
  k3s then stays down. Keep `RestartSec` at 2 s or more.
- **L holds with the smallest blast.** A verifier loop loads one table when a
  guard table is missing (`input` and `forward` at priority -450, policy drop,
  accepts `lo`, tcp 22, ICMPv6) and deletes it when the guard is back. Ports
  closed within 0.3 s, forwarding dropped, no unit restarts, recovery in
  0 to 2 s. It fails closed for the node: pod-to-pod across nodes stops too (`p2p: F`;
  my reading, not measured: the lockdown's input drop cuts the fabric's
  WireGuard) until the guard is back. Limit: eBPF paths do not
  pass netfilter, so a labelled pod still answers the outsider (`outL: T`);
  the unlabelled one stays guarded by the Cilium policy.
- **L with self-restore** is the most available: the guard is back in about
  1 s without anybody. Its window was up to 0.5 s.
- sshd: no design touches it. In L, tcp 22 is accepted by the lockdown table,
  which is WIDER than `nixos-fw` (22 is closed to the LAN there). Render the
  lockdown's SSH rule from the deploy link and port, not as a bare `dport 22`.

Recommended: L with self-restore as the mechanism (a oneshot-free loop or a
1 s timer; inotify is not available for nft, `nft monitor` would remove the
0.5 s window: NOT-RUN). A only if the owner wants the listeners gone, not just
unreachable.

New fact for whoever restores a guard: **`nft flush ruleset` also deletes
Cilium's iptables-nft tables, and nothing brings them back** (0 CILIUM rules at
the end of the run, cluster still "healthy"). A guard-presence check should
count them as a guard table, and the repair is an agent restart.

rke2: units are `rke2-server`/`rke2-agent`, plus the supervisor port 9345 in
the lockdown and the scan. NOT-RUN on rke2.

## New gaps met

| Id | Fact | Status |
|---|---|---|
| GW-1b | The gateway host and hostNetwork pods reach the translator (117 BIB entries); the `output` hook is unguarded | VERIFIED-VM |
| GW-1c | Guarding the translator by source cuts the gateway's own health probe (same source as the host) | VERIFIED-VM |
| X-5b | The fabric-zone forgery also reaches a pod on the router's own node, and exists in IPv6 | VERIFIED-VM |
| X-1b | X-1 exists in IPv6 too | VERIFIED-VM |
| X-6b | Port 9963 (state beacon) opens with the tables gone; a flush leaves `nftables.service` active; a flush removes Cilium's iptables rules for good | VERIFIED-VM |
| CIL-1 | A deny-only CCNP without `enableDefaultDeny` cuts all pod egress | VERIFIED-VM (run 1) |
| CIL-2 | `enable-xdp-prefilter` without LB acceleration attaches nothing and reports no error | VERIFIED-VM |

## Open questions

1. `outLB: F` once after an agent restart with the tcx filter (item 1). Rerun.
2. The 492111 `nat64-undeclared` drops under F3 (item 3).
3. The health probe's own source for F2 (item 3). NOT-RUN.
4. The forward table on a router and on a NAT64 gateway (item 4). NOT-RUN.
5. `nft monitor` instead of a 1 s poll for the guard verifier (item 5). NOT-RUN.
6. Everything on rke2. NOT-RUN.
