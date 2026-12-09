# D: test honesty (read-only), main at a3e7653, 2026-12-08

Scope: the verdict kernel (`tests/suite-lib.nix`), `tests/contract.nix`,
`tests/contract-check.py` / `flake-parts/contract.nix`,
`flake-parts/clan-tests.nix`, `specs/testing.md`, every suite body that
proves a clause of the target (kube shared bodies, routed-fabric,
guards, gateway kube suites), and the pkgs runner
(`pkgs/flakeModules/vm-tests.nix`) where it judges pass or fail.
Nothing booted. One local static build: `checks.contract` passes
(`102 clauses: 57 built, 2 planned, 38 proven, 5 withdrawn`; `234
verdict ids in 16 suite files, 14 control(s) still owed`). One local
eval: `legacyPackages.x86_64-linux.vmTests` has 52 names.

Prior review (`.baton-pass/20261205-review/D-suites.md`, items 17 and 18
of the 1205 baton): checked, and the done items are not repeated below.
Done since then: K17 (now a labelled backend on the entry node, same-path
control), K11u, K65, K05v, H14 (waits on the endpoint identity instead of
sleeps), H04 (same-actor control), G03 (listener control), DP-F22 path
check (F44 control), R13/R15, the DP-T7 regexes (CRI prefix, FRR
`Received signal`, coredump, Go panic, all self-tested except two, D12),
`checks.contract` cites-must-be-mapped rule, rke2 nodes at 4096 MB in
every kube body, the new phases K73-K75, K80-K82, K87-K89, K93-K99,
F30-F32, F40-F45, G17/G18, the merges join->v6only,
host-services->hostile, router+hostile-router, fail-closed->hostile-fabric.

Severity: high / medium / low / nit. Confidence: H / M / L.

## Score: 74 / 100

The kernel, the contract check and the hostile suites are honest: almost
every "cannot" verdict now has a same-path positive control that would
fail if the probe or the topology were broken (counter deltas, captures
inside the pod's namespace, guard-off reruns). The data plane's own
promises (no encapsulation, source filter, fabric contracts, edge
guards) are proven by packets on both distros.

What holds the score down:

1. The owner's core target is not in the contract. "Cilium BGP announces
   an LB-IPAM address into the fabric, ECMP over every node with a ready
   backend, withdrawn when the last ready backend goes" has no `DP-`
   clause. It is checked in `<distro>-data-plane` and `<distro>-clustermesh`
   as bare `wait_until_succeeds` on route next-hop counts: no verdict id,
   no control, and the spread of flows over nodes is never observed (D1).
2. Public-pool versus private-pool separation is not tested at all (D2).
3. A few verdicts measure something weaker than the promise: E60 (BFD
   drain judged by the longest run of consecutive failures, which an
   ECMP mix of good and dead backends breaks up, D3), K98 (true on any
   datapath, D4), S02 (5 s stall allowed against a BFD bound, D7), K75
   and G14 (10 s against "within a second", and only at verifier start,
   D6).
4. The record lags the runs: nine clauses still say "waits for the full
   VM run of this round" and seven more say "a probe boot" although
   their verdicts passed in the full runs of PR #66, #67 and #69 (D8).
   `checks.contract` cannot see this drift.

## 1. Clause table

Legend: strong (packets or counters, same-path control, cannot pass
for the wrong reason); adequate (real behaviour, a gap in family, node or
control); weak (observes state or config, or the control is on another
path); vacuous-risk (can pass when the promise is broken); missing.

| Clause | Verdict ids (suite) | What is really observed | Judgement | Fix |
| --- | --- | --- | --- | --- |
| DP-S1 | K73, K74 (`<d>-hostile`); G10-G13, G15, G16 (`guards`) | Forged member and pod sources sent on beta's Cilium device eth2; capture inside the pod's netns sees 0, capture on eth2 sees them arrive, the filter's hit counter rises by at least the arrivals; the real outsider reaches the labelled pod on the same link; both families. K75's control shows the forged source DOES reach the pod with the filter detached | strong | Status: `proven` (D8). Run K73/K74 on alpha (the spine, server) too: one node only today |
| DP-S5 | K75 (`<d>-hostile`); G14, G17, G18 (`guards`) | Filter detached with the verifier stopped, then the verifier started: re-attach within 10 s; forged source refused again, hit counter rises. G17 lockdown sampled 40x10 s; G18 two applies | adequate | Promise says "within a second"; the tests allow 10 s and only measure the verifier's start, never a detach while it runs (D6). Status `proven` (D8) |
| DP-S6 | E30, E31 (`<d>-edge`) | Forged pod/member/tunnel SYNs captured arriving on the uplink and leaving toward no tunnel; control: guard chain flushed, they leave | strong (IPv4 only) | Add the IPv6 forged round (the inside set has v6 pools; one family today) |
| DP-F1 | F05-F09, F11, F17-F19, F25 (+C01-C04 pending) (`hostile-fabric`) | Captures and guard counters, guard-off controls on the same path | strong | C01-C04 compare eval JSON at run time: make them nix-unit or facts (prior item, open) |
| DP-F2 | F30, F30a, F30b | Spine contract, leaf guard, next spine's WireGuard each refuse; controls widen each layer | strong | none |
| DP-F3 | F21, F21b, F21c (`hostile-fabric`); bogus route phase (`routed-fabric`) | "No route to host", nothing reaches the LAN gateway, counter rises; control: without aggregates the LAN default route is taken | strong (fabric only) | Owed: a kube node (pod CIDR and VIP aggregates beside Cilium), as the clause says |
| DP-F4 | F12-F16, F31 (`hostile-fabric`); K14-K16, K43 (`<d>-hostile`) | `ip monitor route` through 12 reloads with a changed contract: 0 installs; control: a route-map entry without its match line installs the hijack | strong | K14/K15/K43 judge after a fixed `sleep 15` (low risk, BGP is fast here): poll for the own /32 first, then judge. Status `proven` (D8) |
| DP-F5 | F32, F32b, F32c | 8 flood prefixes installed first (inside the contract); over the limit the session is torn down, 0 flood routes, only that session restarts at each receiver, 149/150 pings | strong | Status `proven` (D8) |
| DP-F13 | F40 (`routed-fabric`) | TTL matrix between every pair, both families, against BFS of the derived graph; control TTL 1 dies at the spine | strong | Status: `built` "probe boot" -> `proven` (D8) |
| DP-F15 | K97 (`<d>-data-plane`); K95 (`<d>-single`) | Capture inside every WireGuard link of alpha: at least 8 lines with pod addresses as outer addresses (control), no VXLAN/Geneve/GRE/ESP/IPIP line. A tunnel or Cilium WireGuard would make the control fail. K95 reads cilium-config keys | strong for "never encapsulated"; "encrypted once" half not observed | Add: the same pod flows show 0 packets with pod addresses on eth1 (the underlay is a Cilium device here); count the control per family (D9) |
| DP-F16 | S03 (`hostile-fabric`); data-plane 200 kB bodies | A PTB/frag-needed reaches the sender (IPv4 via capture, IPv6 via ping text only); TCP bodies adapt MSS, so they do not test DF | adequate (status `built` is honest) | The DF matrix in the clause is still owed |
| DP-F18 | F41, F42 (`routed-fabric`); S02 (`hostile-fabric`) | 32 UDP flows: both spines used, no flow on two spines (control: all 32 captured). S02: iperf survives a spine crash with up to 5 stalled seconds | per-flow strong; loss window weak | S02's 5 s bound is not "the BFD bound" (D7). Relink is VM-proven but the cell says `built` |
| DP-F19 | K93, K94 (`<d>-single`); K98 (`<d>-data-plane`) | K93: the datapath unit's JSON from the agent's healthz says hostRouting BPF (real agent state, one node). K98: same-node pod flow shows 0 packets on fabric and underlay links | K93 adequate; K98 vacuous-risk | K98 holds with legacy host routing too (D4). Run the datapath check on every node of data-plane (beta is an agent) |
| DP-F21 | none in VM; nix-unit | hostile boots `client` (mallory), `member` (mon) and `admin` leaves, but only prints their routes (`observe`) | missing (VM) | Assert each leaf's route set by level (one `fact` per leaf, both families); the cell's "no suite boots leaves of the three levels yet" is stale (D8, D10) |
| DP-F22 | F44, F45 (`routed-fabric`) | Flow crosses the carrier spine only (control), at most 1 of 400 lost across a drain+restart; a changed unit does not drain on switch (control: restart drains) | strong | Status `proven` (D8) |
| DP-F23 | E01, E02, E03 (`<d>-edge`) | 40 new connections: both backends (border's own pod too) serve >= 4; httpbin `origin` equals the client, both families; 12 requests on one keep-alive connection hit one pod | strong (E03 weak: one TCP connection can only reach one pod) | E03: judge a flow that lasts past a route change, or drop the claim to "per-packet spraying would break E01" |
| DP-F24 | E10 (+E11-E13) | Provider's anti-spoof counter stays 0; control: reply rule removed, counter rises and requests fail | strong | none |
| DP-F25 | E20 | curl to an unused entry fails in under 1 s | adequate | none needed; a control is the E01 path |
| DP-F26 | E32, E70-E73 | Captures on beta's tunnel and alpha's self link show every probe entered; none answered; controls: steering+uplink-new off, a client's entry request through the tunnel | strong (IPv4 only) | Add one IPv6 probe |
| DP-F27 | E40 | 60 connections: 0 conntrack entries for the entry; control: chain flushed, >= 30 | strong | none |
| DP-F28 | E50, E51 | 9 downloads of 100 kB behind a 1300 byte hop complete, both families; clamp counters move | adequate | The no-clamp case is printed, not judged: make it a control (expected to fail for IPv4) or say why it is not |
| DP-F29 | E60, E61 | Request loop over a hard backend crash: "longest run of consecutive failures <= 3 s"; afterwards one backend serves all | vacuous-risk | The metric is broken up by successes from the live backend (D3); `paths left` is printed, never judged |
| DP-K1 | K05, K06, K11 (+d/o/f/u variants), K80-K82 (`<d>-hostile`) | Kube-table counters with table-off control (K05); captures; destination-guard counter plus `admin` leaf served on the same paths, pod sees the admin's own address (K80-K82) | strong; K11 and K12 alone are vacuous (mallory has no pod route) | K11/K12 rely on K11f for force (a forced route): fold K11/K12 into K11f or mark them `info` (D11). K80-K82 IPv4 only. Status `proven` (D8) |
| DP-K2 | K60 | Admission stores `Local` over an explicit `Cluster` | weak (admission only) | Add a packet fact on the private path: the router curls 172.16.1.80/ip in data-plane and sees its own fabric address (E02 covers only the public path) |
| DP-K3 | K17, K18, K55, K61 | K17: labelled backend on the entry node, only the range rule stands; control: mallory added to the ranges, same front answers | strong | "proven on k3s" is stale: the body runs on rke2 too |
| DP-K5 | K07, K12, K40 | K07 kube-table counter on alpha; K40 forced route through the kube spine with contract-drop counter and guard-off control | adequate | K12 is vacuous (no route), see D11 |
| DP-K8 | `<d>-clustermesh`, `-selective` markers | KVStoreMesh ready for exactly the peers, held; control: peer apiserver scaled to 0 is seen not-ready; selective: capture on the far node sees no packet for unpeered pairs | strong | none (no verdict ids: the check cannot guard the cell, see D12) |
| DP-K9 | K99 (`<d>-data-plane`) | Router policy-routes ICMP for beta via alpha; beta's capture sees no frame with alpha's MAC; controls: packets reach alpha, the direct path reaches beta | adequate | No guard-off control: without `inet clan-forward` alpha must forward them (proves the table is the wall); IPv4 only (D13) |
| DP-K10 | K65-K67, K71 (`hostile`); K87-K89 (`ha`); K96 (`single`) | Policy object gone from both agents yet the outsider is refused (file guard), control: labelled pod answers; restore from the copy only | strong | Status `proven` (D8) |
| DP-K11 | K69 | Copy and binding deleted: unit fails with both messages; control: after apply it succeeds and a NodePort is refused | strong | none |
| DP-K20 | H01-H05 (`hostile`); M01, M13 (`monitoring`) | Scraper reads 9100 on both nodes, both families; no pod, no other port; mallory refused, control: port opened for all, mallory reads it | strong | none |
| DP-K21 | K64; `DATA_PLANE_NO_NODE_IPAM_OK` | Admission refuses an address outside its pool; two pool-less Services stay without an address after a fixed `sleep 20` | weak for "public pool only serves Services that name it" | See D2: no suite has a public and a private pool together |
| DP-K23 | `ROUTER_KUBE_GUEST_LB_OK` (soft_checks) | Guest reaches 172.16.1.96 (labelled, names the zone); 95 (unlabelled), 97 (other ranges), router host refused; curl timeouts count as refusals | adequate (IPv4, k3s only) | Make them verdicts with ids so the contract maps them; add IPv6 |
| DP-K24 | H10, H12-H14, H20, H21 | Labelled namespace reaches 9090 on mon and 9191 on alpha (controls), unlabelled refused, 9099 has a listener and stays closed, label-only waits for the identity | strong | none |
| DP-K25 | H11 (`hostile`), `<d>-clat` | The member's whoami sees the pod's own address, both families | strong | none |
| DP-H1 | G01-G04 (`guards`); K99 | Forward table refuses undeclared pairs, counters move, listener control | strong (guards); K99 see above | none |
| DP-H3 | G20-G24 (`guards`); F27-F29 (`hostile-fabric`) | A stopped, flushed or deleted guard closes within two seconds; SSH answers; sshd not restarted | strong for guards and a spine | The cell cites "`<distro>-hostile` ... stop and flush": no such phase exists (D5). F27 (reload keeps sessions) is a stability claim mapped here and still owes a control |

## 2. Findings

### D1 The target's core behaviour has no clause and no verdict
- Aspect: contract coverage. Severity: high. Confidence: H.
- Evidence: `specs/data-plane-contract.md` §4-§6 has no clause for
  Cilium BGP announcement, ECMP over nodes, or ETP Local withdrawal. The
  checks are bare asserts: `lib/kube-cluster/tests/vm/data-plane.nix:965-971`
  (`jq -e '.[0].nexthops | length == 2'`), `:1087-1110` (withdrawal on
  `beta.shutdown()`), `lib/kube-cluster/tests/vm/clustermesh.nix:413-424`
  (scale the apiserver to 1, next hops 2 -> 1). Decisions D8/D9 cite the
  suite, but `checks.contract` maps no id to them.
- Why: the owner's first question ("do the suites test the behaviour I
  want") is about exactly this path. Today: (i) ECMP is a FIB count, never
  a spread of flows; (ii) withdrawal on "last ready backend gone, node
  alive" is proven only for the clustermesh-apiserver VIP and only from
  2 to 1 next hops, never to 0; (iii) the data-plane withdrawal happens by
  killing the node (session loss), which is BFD, not ETP Local; (iv) the
  client source on the private path is never read.
- Fix: add a clause (say DP-K28: "A private LoadBalancer address is
  announced into the fabric by every node with a ready backend and by no
  other; a flow from a fabric member spreads over them and keeps its
  source; when the last ready backend of a node goes, that node's next
  hop leaves within N s while the node stays up"). In
  `<distro>-data-plane`, with the existing router spine: K-ids for
  (a) next hops == the nodes with a ready backend; (b) 40 new connections
  from the router hit pods on both nodes (`/hostname`, as E01);
  (c) `/ip` shows the router's fabric address; (d) delete the httpbin pod
  on beta (or a nodeSelector patch) with beta up: the router's next hops
  become alpha only and no request fails after the bound; control: the
  pod back, two next hops again; (e) scale to 0: route gone, curl
  refused fast. All in the boot that exists.

### D2 Public pool and private pool separation is not tested
- Aspect: missing behaviour (e). Severity: high. Confidence: H.
- Evidence: `specs/routed-fabric.md:347` "A pool with `public = true` is
  no fabric space: the fabric carries no route to it"; `specs/edge-ecmp.md:310`
  says the same. `grep -i public` over the kube bodies: only `edge.nix`
  declares a public pool, and it has no private Service and no fabric
  member that is not a backend. No suite checks that 203.0.113.16/28 is
  absent from any fabric member's main table, that a private Service
  cannot draw a public address, or that a private VIP (172.16.x) answers
  no outsider: `hostile.nix` never routes the outsider to `web_lb`
  (only `api_vip`, `:1045`), not on the underlay and not on the Cilium
  device eth2, where Cilium serves LB addresses in eBPF ahead of
  netfilter.
- Why: two different exposures share one LB-IPAM and one FRR. A leak in
  either direction (public entry routed inside the fabric; private VIP
  served to the outside on a Cilium device) is exactly the class of bug
  the review of 2026-11-29 found by packets.
- Fix: in `<distro>-edge` add a private Service (fabric pool) beside
  `web`: verdict "the fabric carries no route to the public pool"
  (`ip route show 203.0.113.16/28` on beta's main table and on a fabric
  spine: empty) with control "the VRF holds it"; verdict "the provider,
  routed to the private VIP through the border, gets no answer" with
  control "beta reaches it"; verdict "a Service naming the fabric pool
  that asks for a public address is refused". In `<distro>-hostile` add
  K-ids for the outsider to `web_lb` on eth1 and on eth2 (control: the
  outsider added to the ranges and the pod labelled answers on eth2).

### D3 E60 (DP-F29) can pass while a dead backend stays in the ECMP set
- Aspect: vacuous risk. Severity: medium. Confidence: H.
- Evidence: `lib/kube-cluster/tests/vm/edge.nix:427-440` `loop_result`
  returns `longest`, the longest run of CONSECUTIVE failures; `:720-726`
  `fact("E60 ...", total >= 60 and longest <= 3.0, ...)`; `left =
  paths(gamma, V4)` is only printed.
- Why: each request is a new connection, hashed L4 over two backends, so
  with a dead backend still in the set about half the requests succeed
  and break every failure run. Each failure costs 1 s (`curl -m 1`), so
  a run of 3 already exceeds 3.0 s, yet in ~36 requests after the crash
  the chance of never seeing 3 failures in a row is about 5 %. More
  important, the number the promise names (time from the cut to the last
  failure) is never measured.
- Fix: record the crash time (`date +%s.%N` on the provider before
  `beta.crash()`); judge `last_failure - crash <= bound`; add a verdict
  that `paths(gamma, V4) == 1` within the bound; keep "every request
  after the bound succeeds".

### D4 K98 cannot fail for the reason DP-F19 states
- Aspect: vacuous risk. Severity: medium. Confidence: H.
- Evidence: `data-plane.nix:835-848`: "a flow between two pods on alpha
  shows 0 packets on any fabric or underlay link".
- Why: a same-node pod flow never leaves the node with legacy host
  routing either; the verdict holds on any Cilium datapath. The real
  proof of the fast path is K93 (agent's own report), which runs on one
  node in `<distro>-single`.
- Fix: map K98 to nothing or rewrite it as a fact of "no fabric cost";
  run the datapath check unit on alpha and beta in `<distro>-data-plane`
  (K93 there), so "on every node" is observed. Optionally a behavioural
  check: with BPF host routing, a same-node flow does not traverse the
  host's netfilter (`nft` counter on a probe rule in `forward` stays 0;
  control: legacy routing cannot be turned on, so read the agent).

### D5 DP-H3 cites a kube phase that does not exist
- Aspect: dishonest proof cell. Severity: medium. Confidence: H.
- Evidence: contract DP-H3 proof: "`guards` G20 to G24; `<distro>-hostile`,
  `hostile-fabric`: stop and flush". `grep -n -i 'lockdown\|systemctl stop nftables\|flush ruleset' lib/kube-cluster/tests/vm/hostile.nix`
  returns nothing. The prior review raised it; the cell was not changed.
- Why: `checks.contract` only checks cited ids, so a phrase citation
  escapes it. On a Cilium node the lockdown closes host sockets only
  (L12); a kube phase would show that the node's host ports close while
  the pod paths stay guarded by the source filter.
- Fix: either add the phase to `<distro>-hostile` (stop nftables on
  beta with the verifier running: 10250 closes within 2 s, SSH answers,
  K73's forged source still refused; control: verifier stopped, 10250
  opens) or remove `<distro>-hostile` from the cell.

### D6 DP-S5's "within a second" is measured at 10 s and only at verifier start
- Aspect: weaker than the promise. Severity: medium. Confidence: H.
- Evidence: `lib/guards/tests/vm/default.nix:251-258` stops the verifier,
  detaches, then STARTS the verifier and allows `limit=10`;
  `hostile.nix:1872-1886` the same pattern ("re-attaches it within 10 s"
  in the cell). The promise: "attached again within a second".
- Why: the steady-state loop (a detach while the verifier runs) is never
  tested, and its period is the promise.
- Fix: with the verifier running, detach (only ours) and poll
  `clan-source-filter check` every 0.1 s: verdict back within 1.5 s;
  send forged packets during the window and count them at the pod
  (states the exposure). Keep the stopped-verifier case as the control.

### D7 S02 accepts 5 stalled seconds against "within the BFD bound"
- Aspect: loose bound. Severity: medium. Confidence: H.
- Evidence: `services/routed-fabric/tests/vm/hostile.nix:1168`
  `len(stalled) <= 5`; DP-F18 promise "a link loss moves it within the
  BFD bound", status "the loss window on a cut is `proven` (S02)".
  Prior review noted it.
- Why: on the lab profile BFD detects in about a second; a 5 s stall
  passes with BFD broken and BGP hold timers doing the work.
- Fix: derive the bound from the rendered profile (`bfd` interval x
  multiplier + 1 s) and judge `len(stalled) <= bound`; read the BFD
  "down" event time on the victim and judge it against the crash time.

### D8 Statuses lag the full runs (list)
- Aspect: record honesty. Severity: medium. Confidence: H (verdict
  commits: `git log -S`; runs: PR #66 one full run plus reruns, PR #67
  51/51, PR #69 one full run plus reruns of the 11 tuned suites).
- "waits for the full VM run of this round", while the verdicts were
  added in #66 (1d7ee55) or part 2 (452224f) and have passed since:
  - DP-S1 (K73, K74), line 71
  - DP-S5 (G17, G18; K75), line 75
  - DP-F4 (F31), line 85
  - DP-F5 (F32), line 86
  - DP-F15 (K95, K97), line 104
  - DP-K1 (K80-K82), line 126
  - DP-K10 (K87-K89, K96), line 140
  - DP-K19 (`<d>-v6only`, `NODE_CLASSES_OK`), line 160
  - DP-H3 (G17), line 218
- `built` with "a probe boot of this round" although the suite verdict
  passed in a full run: DP-F10 (F43), DP-F13 (F40), DP-F18 (F41, F42;
  relink), DP-F19 (K93, K94), DP-F22 (F44, F45), DP-K9 (K99), DP-K16
  (K90-K92).
- "proven on k3s" where the shared body ran on rke2 in the same runs:
  DP-K2, DP-K3, DP-K4, DP-K10, DP-K11, DP-K13, DP-K17, DP-K21, DP-S4;
  DP-K14 "built on rke2" (rke2-decider passed).
- DP-F21 "No suite boots leaves of the three levels yet": hostile boots
  `client`, `member` and `admin` leaves.
- Counts: DP-T1 says "227 verdict ids of 15 suite files" (now 234 in
  16); `AGENTS.md:110` and `specs/testing.md:21` say 51 suites (52 are
  registered: `host-tuning` is missing from `specs/testing.md` §4); the
  contract's column header says "the status at `4214cb3`".
- Fix: one pass over the contract; then make `checks.contract` refuse
  the phrase "waits for the full VM run" in a `Today` cell (a status is
  a word, the run is the evidence), so the lag cannot return.

### D9 K97's control does not separate the families, and "encrypted once" is not observed
- Aspect: partial proof. Severity: low. Confidence: H.
- Evidence: `data-plane.nix:818-833` (`len(pod_pairs) >= 8`) over both
  families together; nothing captures eth1 (a Cilium device in this
  suite, `:291`).
- Why: an IPv6 pod flow that took another path (or none) would not fail
  the control; a pod flow leaking in clear on the underlay would pass.
- Fix: control per family (>= 4 each); a verdict "0 packets with pod
  addresses on eth1 during the same flows" with the K97 control as its
  control.

### D10 DP-F21's route sets per access level are printed, not judged
- Aspect: missing VM proof. Severity: low. Confidence: H.
- Evidence: `hostile.nix:875-876` `observe("mon: its routes ...")`,
  `observe("mallory: no pod route", ...)`.
- Fix: facts per leaf, both families: `client` has the fabric pool VIPs
  and no pod/Service routes; `member` has the members only (plus the
  pod routes its scrape allowance gives, DP-K20); `admin` has pods and
  Service CIDRs. Then DP-F21 can move to `proven`.

### D11 K11 and K12 pass because mallory has no route
- Aspect: vacuous verdict covered elsewhere. Severity: low. Confidence: H.
- Evidence: `hostile.nix:1100-1109`; the suite's own observe line at
  `:876` says "mallory: no pod route"; the control (`:1109`) is alpha, a
  different actor.
- Why: "unreachable" is trivially true; the real proof is K11f/K40 with a
  forced route and counters.
- Fix: delete K11/K12 or turn them into `info` lines; keep the ids on the
  forced-route phase.

### D12 `checks.contract` cannot see phrase citations, markers and soft checks
- Aspect: checker blind spot. Severity: low. Confidence: H.
- Evidence: `tests/contract-check.py:28` `CITED` matches one capital and
  two digits only, so `HT30`, `*_OK` markers and phrases ("stop and
  flush", "the boot without the guard") are unchecked; DP-K8, DP-K19,
  DP-K21 (marker), DP-K23 (`soft_checks`) carry no verdict ids. All five
  cited markers exist today (checked by grep).
- Also: the DP-T7 self-test (`tests/suite-kernel.nix:115-133`) covers
  `code=dumped`/ABRT, FRR assertion and `Received signal`, `Unknown flag`,
  distro and CRI panics, but not the `systemd-coredump` line nor
  `level=fatal`. Cilium 1.20 logs through slog; whether its fatal line
  is `level=fatal` or `level=FATAL` is unverified (L) and `grep -E` is
  case-sensitive.
- Fix: make CITED also match `[A-Z]{1,3}[0-9]{2,3}` and `[A-Z0-9_]+_OK`
  (a marker must exist in a registered suite file); convert the K23
  soft checks and the DP-K8 assertions to verdicts with ids; add the
  coredump and Cilium-fatal lines to the self-test with the pinned
  agent's real spelling; use `grep -iE` for `level=fatal`.

### D13 K99 (DP-K9) has no guard-off control
- Aspect: control on another layer. Severity: low. Confidence: M.
- Evidence: `data-plane.nix:906-933`: controls show the packets reach
  alpha and that beta's capture works, not that alpha would forward them
  without `inet clan-forward`.
- Why: another drop (rp filter, Cilium on eth1, kube table) could make
  the verdict pass while the forward table is broken.
- Fix: a control with the verifier stopped and `inet clan-forward`
  deleted: beta's capture sees frames with alpha's MAC; restore. Add the
  IPv6 echo.

### D14 Fixed sleeps before negative judgements (residual)
- Severity: low. Confidence: M.
- Evidence: `hostile.nix:1323` and `:1358` `sleep 15` before K14/K15/K43;
  `data-plane.nix:894` `sleep 20` before "no address for a pool-less
  Service"; `routed-fabric/tests/vm/hostile.nix:1026`
  `fact("F29 the fabric works again after the lockdown", True)` (a
  tautology after hard waits).
- Fix: poll the positive side first (the own /32 accepted, the pool
  Services addressed), then judge once; drop the `True` fact or give it
  the ping result.

### D15 Single-family verdicts against "every boot suite asserts both families"
- Aspect: doc claim versus reality. Severity: nit. Confidence: H.
- Evidence: `specs/testing.md:76`. IPv4 only: E10, E30, E32, E40, E60,
  E70-E73 (edge); K80-K82, K75, K05/K06, K99, K70, K23 phase.
- Fix: say "both families where the clause says so" or add the IPv6
  round to E30, E32 and K80-K82 (the cheapest ones with a v6 promise).

### D16 Suite end skips machines that a suite shut down or crashed
- Severity: nit. Confidence: M.
- Evidence: `tests/suite-lib.nix:325-327` "not up, not read"; data-plane
  shuts beta down, edge crashes beta, hostile-fabric crashes a spine.
- Why: a bgpd abort on beta before its shutdown is never scanned.
- Fix: scan a machine right before the suite stops it (a
  `scan_before_stop(machine)` helper called before `shutdown()`/`crash()`).

### D17 Runner: a CACHED `--all` run exits 0
- Severity: nit. Confidence: H.
- Evidence: `pkgs/flakeModules/vm-tests.nix:731` only FAIL and PARTIAL set
  status 1.
- Why: a CACHED result is the same derivation that passed earlier, so it
  is honest about the code; but a reader of the exit code alone may count
  it as "this run booted". AGENTS.md already asks for `--rebuild`.
- Fix (pkgs PR, optional): exit 3 when any result is CACHED and
  `--rebuild` was not given, or print "N CACHED: not booted" last.

## 3. The six key behaviours

| | Behaviour | Proven by packets? | Where | Gap |
| --- | --- | --- | --- | --- |
| (a) | Pod-to-pod across nodes over the fabric natively, no encapsulation, both distros | Yes | `<d>-data-plane` K97 (capture inside the WireGuard link, pod addresses outer, no tunnel header; both distros); `<d>-v6only` tx counter on the adjacency; 200 kB bodies both families | Control not per family; underlay not checked for clear pod packets (D9) |
| (b) | Private LB address announced by Cilium BGP reaches a fabric member via FRR; withdrawn when the last ready backend goes (ETP Local) | Partly | Reach: data-plane router (a spine outside the cluster) curls 172.16.1.80 and fd11:1::80; node-bgp VIP only via beta. Withdrawal: by node death only (data-plane `beta.shutdown()`), and for the clustermesh VIP 2 -> 1 next hops on scale-down | No clause, no verdict; withdrawal with the node alive never reaches 0 next hops for a user Service; no timing; client source on the private path not read (D1) |
| (c) | ECMP across several nodes for one private LB address | FIB only | data-plane `nexthops | length == 2` both families; clustermesh 2 next hops | No flow spread is observed (D1) |
| (d) | Edge ECMP: spread, one flow one backend, source kept, dead backend drained within BFD | Mostly | `<d>-edge` E01 (spread), E02 (source kept, both families), E03 (one connection one pod), E60/E61 (drain) | E60's metric can pass without a drain (D3); E03 weak |
| (e) | Public pool vs private pool separation | No | none | D2 |
| (f) | Failure of a spine or link moves traffic | Yes, loosely | `hostile-fabric` S02 (TCP stream survives a spine crash, <= 5 s stall); `routed-fabric` spine-b stop converges and pings; F44 planned drain (<= 1 of 400 lost); `k3s-frr-failure` spine death (routes gone within 15 s); data-plane VIP re-homes to alpha on beta's death | Bounds above BFD (D7); a single link down (not a whole spine) is only checked for addresses and sessions coming back, not for traffic moving |

## 4. Suite merges that save boots

Already done since the prior review: join->v6only, host-services->hostile,
router+hostile-router, fail-closed->hostile-fabric. The kube bodies now
need 4 GiB per rke2 node, so each saved kube boot is 7 to 16 GiB.

| Merge | Boots saved per full run | Verdicts kept by | Risk | Confidence |
| --- | --- | --- | --- | --- |
| `k3s-frr-failure` into `k3s-v6only` (both run `lib/kube-cluster/tests/vm/join.nix`; `frr-failure.nix:30` imports the same body) | 1 suite, 2 kube VMs (~7 GiB) | Run the FRR failure phases last, after the agent reboot phase; keep its `expect_daemon_abort` patterns scoped to those phases | The v6only underlay changes the bgpd-crash timing; the 45 min timeout on k3s is wide | M |
| `<d>-clustermesh` into `<d>-clustermesh-selective` | 2 suites; 4 VMs each become one 5-VM suite per distro (saves ~3 VMs per distro, ~11-12 GiB) | Give cluster B a second node (an agent); run clustermesh's phases (VIP over mTLS from every node, global Service merge, apiserver placement 2/2, ETP withdraw/restore, Hubble across the mesh, scale-to-0 control) on the A-B edge | rke2 time: five nodes, three clusters; check the 45 min budget alone first | M |
| `rke2-cis` into `rke2-v6only` (both run the join body) | 1 suite, 2 rke2 VMs (~8 GiB) | v6only runs under `profile = "cis"`; the non-CIS rke2 join is still booted by `rke2-single`, `-hostile`, `-data-plane` | The owner may want one non-CIS IPv6-only rke2 join; a trade, not a free merge | L |
| The five `nat-gateway*` suites (5 x 7 VMs, 1 GiB each) | Up to 4 suites, ~28 GiB of boots, at the cost of wall time | Run `function`, `hostile`, `loss`, `withdraw`, `failover` phases in one boot, failover last | Long serial run; prior review called it the owner's trade | L |
| Delete the dead capture in data-plane (`data-plane.nix:698`, a `tcpdump -i any -w /tmp/fabric.pcap` read only in the failure dump) | 0 boots, a little CPU per run | nothing depends on it | none | H |

Kept split on purpose (unchanged reasons): `<d>-ha` vs `<d>-decider`
(rke2 timeout), `floating-ip` vs `monitoring` (their failure phases
interfere).

New checks that need no new boot (each lands in a suite that already
boots the topology): D1 (data-plane), D2 (edge, hostile), D3 (edge), D4
(data-plane), D5 (hostile), D6 (guards, hostile), D7 (hostile-fabric),
D9, D10, D13.
