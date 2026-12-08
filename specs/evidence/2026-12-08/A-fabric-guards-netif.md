# Review A (2026-12-08): fabric, guards, netif, modes, host-tuning

- Base: `review-2026-12-08` = origin/main `a3e7653`. Read-only. Nothing built or booted.
- Read in full: `services/routed-fabric/default.nix`, `lib/kube-cluster/frr.nix`,
  `lib/kube-cluster/fabric.nix`, `lib/wireguard.nix`, `lib/frr-check.nix`,
  `flake-parts/frr-checks.nix`, `lib/guards/{default.nix,source-filter.bpf.c,source-filter.py}`,
  `services/netif/{apply.py,guard.nix,host.nix}` (default.nix: the option
  surface), `services/modes/default.nix`, `lib/modes.nix`,
  `services/host-tuning/default.nix`, `specs/{routed-fabric,guards,host-tuning}.md`,
  `specs/netif.md` §3 to §5, the DP-S/F/H/N rows and L1/L12 of the contract,
  D72 to D101, the FRR sections of `upstream-facts.md`.
- The 2026-12-05 items of this area (baton 1205 items 1, 2, 10, 11, 15, 16, 19)
  were checked in code and are done right: the verifier keeps `filter_ok`
  (`lib/guards/default.nix:154-191`); `apply` holds a flock and recovers
  `next/` and `old/` (`source-filter.py:216-258`); L12 is stated;
  `fib_multipath_hash_policy = 1` both families (`routed-fabric/default.nix:1914-1915`);
  `fabric-drain` has `restartIfChanged = false` (`:2059`) and `drained`
  renders into `frr.conf` (`frr.nix:396-438`); `maximumPaths`,
  netif `endpointSources`, `lockdown.tcpPorts` are gone; `underlayMtu`
  exists; the prefix limit counts LB routes per cluster (`fabric.nix`
  `serviceRoutes`); the spec keepalive text and the transit/upstream text
  are fixed. They are not re-reported.

## Score: 84 / 100

The fabric is a coherent, fail-closed design: one link contract feeds
WireGuard, FRR and nft; unreachable aggregates cover the whole contract;
FRR waits for its guard; prefix-lists are stable; limits are hard; the
drain is now deploy-safe; the tcx filter is correct for both families
(fixed-header addresses, network-relative reads, ifindex-keyed maps
synced before attach). The 1205 fixes landed cleanly. Points are lost on
one real local-privilege gap (any unprivileged user on a member can
restart that member's BGP sessions), on the verifier (it checks table
existence only, pauses during an apply, and costs a Python start per
0.9 s forever), on a Service-CIDR origination that does not follow
Cilium's health, on a fixed 1024 cap nothing enforces, and on a contract
whose status column is now stale for eleven rows: verdicts that two full
runs already passed still read "waits for the full VM run".

## Findings

### A1. Any unprivileged local user on a member can restart that member's BGP sessions
- Aspect: security. Severity: medium.
- Evidence: `services/routed-fabric/default.nix:1426-1431` rejects non-root
  TCP 179 only `oifname "lo"` and only when `ciliumNeighbor`:
  `oifname "lo" tcp dport 179 meta skuid != 0 counter reject`. The peer
  accepts TCP 179 from this end's transfer address on the link
  (`:1979`, `:1981`). `upstream-facts.md` (FRR 10.7.1 and its nixpkgs
  unit): "With graceful restart, a second TCP connection to 179 from an
  Established peer's address restarts that session (`hostile-fabric`
  F23d)". The suite's control does exactly this with `nc -z -s
  <transfer> <peer> 179` (`services/routed-fabric/tests/vm/hostile.nix:836`)
  and sees the session restart; nothing in it needs root (the source
  address is chosen by the /31 route anyway).
- Why it matters: a looping `nc` from any user or compromised
  unprivileged process (a game on the Deck leaf, a CI job on a builder
  member, a pod with hostNetwork is root anyway) flaps every session of
  that member, both families, every spine: a self-DoS that L1/"a member
  can reset its own session" was meant to cover for the machine's
  operator, not every local uid. On a spine it flaps every leaf's path
  through that spine.
- Fix: one output chain on every member with adjacencies (not only
  Cilium ones): `oifname { <fabric links> } tcp dport 179 meta skuid != { 0, frr } counter reject`
  plus the same for `udp dport { 3784, 4784 }` (bfdd runs as root or frr),
  and keep the `lo` rule. Add a hostile verdict: as `nobody`,
  `nc -z <peer transfer> 179` fails and no session restarts (control:
  as root it restarts, which F23 already shows).
- Confidence: verified by reading (rule scope, input rules, the probed GR
  behaviour). The unprivileged run itself is a one-line addition to F23d.

### A2. Contract and decision status is stale for verdicts that already passed two full runs
- Aspect: design (truthfulness). Severity: medium.
- Evidence: every verdict below exists in a suite since `1d7ee55` (#66)
  or `452224f` (#56), and both later full runs passed them (#66: 43/51
  then each failure passed alone; #67: 51/51 with `--rebuild`). The
  rows still say otherwise: DP-S1 "its kube phase (K73, K74) waits for
  the full VM run"; DP-S5 "stuck filter (G17) and lock (G18) wait";
  DP-H3 "the filter cause (G17) waits"; DP-F4 "its suite phase (F31)
  waits"; DP-F5 "the flood phase (F32) waits"; DP-F15 "(K95, K97) wait";
  DP-F10, DP-F13, DP-F18 "a probe boot of this round" for F43, F40,
  F41/F42 that are suite verdicts (`services/routed-fabric/tests/vm/suite.nix:332-428`);
  DP-F19 `built` with K93, K94, K98 in `single.nix`/`data-plane.nix`;
  DP-F22 `built` with F44, F45 in `suite.nix:576-630`. D91 is `built`
  while its proof cell is F41, F42, F45. The contract header still says
  "The status at `4214cb3`" (`specs/data-plane-contract.md:24`).
- Why it matters: the owner reads `built` as "no VM proof". Eleven
  clauses are under-claimed; a reader cannot tell which are really owed.
- Fix: move those rows (and D91) to `proven` citing the verdicts; drop
  "waits for the full VM run" everywhere; update the `Today` header to
  the commit of the last full run. Optionally let `checks.contract` fail
  on the phrase "waits for the full VM run" in a row whose cited ids are
  all mapped.
- Confidence: verified by reading (grep of every id in suites,
  `tests/contract.nix`, `git log -S`).

### A3. The verifier sees a guard table's existence, not its content
- Aspect: safety. Severity: medium.
- Evidence: `lib/guards/default.nix:126-140` matches `table <family> <name>`
  lines of `nft list tables`; nothing else is checked. `nft flush table
  inet routed-fabric-<i>` (or `inet kube-<i>`, `inet clan-forward`)
  empties every chain, keeps the table, and the loop stays happy
  forever. Same for a deleted chain or rule.
- Why it matters: DP-H3 promises "a machine whose guard is gone closes".
  A flushed table is a guard that is gone. The realistic causes are not
  attacks (root can stop the loop) but tooling: an `nft flush table`
  in a debug session, a script that resets a table, an agent that
  rewrites tables it believes it owns. The fabric's FRR gate
  (`ExecStartPre`, `:2028-2037`) has the same blind spot.
- Fix: record a digest per guard table at build time (the rendered
  content is known; or count the rules: `nft -j list table` → number of
  `rule` objects) and compare once every N rounds (for example every
  10th, so the cost stays low); a mismatch is "missing" (lock, restore).
  Extend `guards` G20-G24 with `nft flush table` and `nft delete rule`.
- Confidence: verified by reading.

### A4. The verifier is a forever busy loop with a Python start per 0.9 s and blocks during an apply
- Aspect: performance/efficiency, safety. Severity: medium.
- Evidence: `lib/guards/default.nix:158-193`: every 0.3 s one `nft list
  tables`; every third round `clan-source-filter check`, a Python start
  plus `bpftool prog show` plus one `bpftool net show dev` per link
  (`source-filter.py:335-344`, `:83-102`). On a kube node the program
  is on every outside device AND every fabric link plus the loopback
  dummy (`lib/kube-cluster/service.nix:1398-1410`: `guard.links =
  transportInterfaces`), so a kube spine with ten leaves forks 12+
  bpftools and one interpreter every 0.9 s. When the check fails the
  loop runs `apply` inline (`:176`), which can wait 30 s for the lock
  (`LOCK_WAIT`) and then fork one bpftool per changed map key: during
  that time no guard table is checked at all.
- Why it matters: DP-F17 wants a bounded, recorded idle cost; the
  recorded baseline (`2026-11-30/run-d.md`) predates the filter check.
  On a 2-vCPU cloud node this is plausibly several percent of a core,
  forever, on every guarded machine. And DP-H3's "within a second" does
  not hold while an apply runs in the loop.
- Fix: (a) attach through a pinned tcx `bpf_link` (`BPF_LINK_CREATE`,
  pinned under `/sys/fs/bpf/clan-source-filter/links/<ifname>`): it
  cannot be detached by a plain `BPF_PROG_DETACH`, and "attached" is a
  stat of the pin plus the link's `ifindex`; ordering is checked by one
  `bpftool -j net show` for all devices; (b) run `apply` in the
  background (`systemctl start --no-block clan-source-filter`) and keep
  the loop checking tables; (c) or make the verifier one resident Python
  process that listens on rtnetlink for links and checks nft by
  netlink. Record the idle CPU in the DP-F17 proof.
- Confidence: suspected for the CPU figure; the blocking is verified by
  reading. Probe: boot `k3s-data-plane` (or a kube spine with 4 fabric
  links), idle 10 minutes, read `systemctl show -p CPUUsageNSec
  clan-guard-verifier` at start and end; also `systemctl kill
  clan-source-filter` the lock holder pattern: hold the lock with
  `flock /run/clan-source-filter/lock sleep 25`, detach the filter, then
  `nft delete table inet routed-fabric-<i>` and time the lockdown.

### A5. Every kube node originates the Service CIDRs even with a dead Cilium agent
- Aspect: safety (availability). Severity: low-medium.
- Evidence: `networks = localRoutes.hosts ++ ownFabricOrigin ++ serviceAggregates machine.name`
  (`routed-fabric/default.nix:983`). The Service CIDRs are in
  `contractCidrs` (via `originRoutesFor` → `spineTransitRoutes`,
  `:551-557`, `:643-660`), so IfState installs an `unreachable` route for
  each (`:1182-1188`). FRR's `bgp network import-check` is on (the
  suites turn it off to hijack: `services/routed-fabric/tests/vm/hostile.nix:494`),
  and that route satisfies it. So the `network` line is valid whether or
  not Cilium runs.
- Why it matters: an `admin` leaf ECMPs ClusterIP traffic over every
  node of the cluster (DP-F21, D86). A node whose agent is dead, or not
  yet ready after boot, keeps attracting its share and blackholes it
  (the unreachable route answers "no route"). VIPs follow Cilium's own
  session; the Service aggregate does not.
- Fix: make the aggregate conditional on the Cilium session: FRR
  conditional advertisement (`neighbor <spine> advertise-map
  SVC exist-map CILIUM_UP`, with `CILIUM_UP` matching a route learned
  from `::1`, for example the node's own pod block), or let Cilium
  announce the Service CIDR itself. Prove it: stop the agent on one
  node, the admin leaf's paths for the Service CIDR drop that node.
- Confidence: suspected — needs a probe: in `<distro>-hostile` (it boots
  an admin leaf per DP-F21), `systemctl stop k3s` on one agent node and
  read `vtysh -c 'show bgp ipv4 <serviceCIDR> json'` on the admin leaf;
  today that node should stay as a path.

### A6. The fixed 1024 LoadBalancer cap is counted but never enforced
- Aspect: safety, usability. Severity: low-medium.
- Evidence: `maxServiceRoutes = 1024` (`routed-fabric/default.nix:29`);
  `fabric.nix` `serviceRoutes` caps each cluster at `perCluster`, and a
  pool of /22 or larger counts as 1024. No assertion bounds the
  fabric-delivered pools or the number of LoadBalancer Services
  (`grep 1024 lib/kube-cluster` finds nothing).
- Why it matters: a cluster with a /21 shared-bgp pool and its 1025th
  LoadBalancer Service pushes every fabric session that carries the
  cluster over `maximum-prefix`; FRR tears all of them down at once
  (spine-spine and spine-node), restart in 5 minutes, again and again.
  The protection against a flooding neighbour then partitions the
  fabric because of an honest cluster. The Cilium session's own limit is
  4096 (`frr.nix:44`), so Cilium happily announces them.
- Fix: either an eval error when the summed IPv4 size of a cluster's
  non-public `shared-bgp`/`node-bgp` blocks exceeds the cap (simple,
  matches "fixed value" in `specs/routed-fabric.md` §2), or count the
  real pool size for IPv4 (no cap below a /16) and keep the cap only for
  IPv6 /64 blocks. Document the cap in the kube pool options either way.
- Confidence: verified by reading.

### A7. A persistent drain also switches BFD off for its whole duration
- Aspect: design. Severity: low.
- Evidence: `frr.nix:396-415`: `drained = true` writes `shutdown` into
  both BFD profiles beside `bgp graceful-shutdown`.
- Why it matters: BFD admin-down is right for the seconds before FRR
  stops (ExecStop). For a maintenance drain that lasts days it removes
  fast failure detection from the drained member's sessions, which are
  still the fallback (and the only path of a single-spine leaf). A
  failure of another spine during the drain then waits for the BGP hold
  timer (9 s site, 30 s wan) instead of BFD.
- Fix: `drained` renders `bgp graceful-shutdown` only; keep BFD admin
  down in `fabric-drain on` (the stop path). Adjust `checks.frr-conf`
  and `test_drainedSetting`.
- Confidence: verified by reading.

### A8. netif: every boot judges every path, so a boot can roll back or fail on a dead watched link
- Aspect: safety, usability. Severity: low-medium.
- Evidence: `services/netif/apply.py:524-526`: `prior = readlink(ACTIVE)`;
  `/run/netif/active` never exists at boot, so `before = None` and every
  watched path is judged. `specs/netif.md` §4.4 says "At first boot
  every path is judged". With `good == bundle` and `prior == None`,
  `decide` returns `unverified` (`:72-75`): exit 1, ifstate.service
  failed at every boot while, say, a watched second NIC is unplugged; the
  retry timer ignores `unverified` (`:100`). With a new generation (a
  `boot` deploy, or a mode change, which is always a reboot, N3) a dead
  watched path rolls back to the old network, then `undecided`, and
  `retry_step` never proves (it judges without `before`, `:649`).
  Carried from review 2026-12-05 §1.5; not decided then.
- Why it matters: DP-N2 ("a path already down does not block") does not
  hold at boot, which is when modes change. The failure is loud but
  misleading.
- Fix: write the last snapshot per mode to `/var/lib/netif/guard/<mode>/before.json`
  at every committed run and use it as `before` at boot (a path that was
  down at the last commit stays "down before"); or judge only deploy,
  required and address obligations at boot. Fix the spec word "first".
- Confidence: verified by reading.

### A9. The shared forward table silently drops forwarding of common host roles on every fabric member
- Aspect: usability. Severity: low-medium.
- Evidence: routed-fabric turns the guards on for every member
  (`routed-fabric/default.nix:1923-1950`); `inet clan-forward` is policy
  drop (`lib/guards/default.nix:385-395`). Only Docker and Podman get
  automatic groups (`:338-349`). A fabric leaf that is a Tailscale
  subnet router or exit node, a NixOS container host (`ve-*`, `vb-*`),
  a libvirt NAT network (`virbr*`) or Incus has its forwarding dropped,
  with only a counter (`forward: no declared pair`) to say why.
- Why it matters: the owner's use cases put desktops and the Deck on the
  fabric (U1: containers, Tailscale). The safe default is right; the
  silence is not.
- Fix: an eval warning (or assertion) on a guarded machine when
  `services.tailscale.useRoutingFeatures` is `server`/`both`,
  `virtualisation.libvirtd.enable`, `virtualisation.incus.enable` or any
  `containers.<n>.privateNetwork` is on and no `forward.allow` pair names
  their links; or automatic outbound-only groups like Docker's.
- Confidence: verified by reading.

### A10. `underlayMtu` is silently ignored when a netif export gives an MTU
- Aspect: usability. Severity: low.
- Evidence: `underlayMtuOf` (`routed-fabric/default.nix:684-696`) takes the
  netif export (`pathMtu`, else `mtu`) first and `underlayMtu` only when
  none exists; the spec says so (`specs/routed-fabric.md` §4).
- Why it matters: an operator who sets `underlayMtu = 1450` on a member
  whose netif link reports `mtu = 1500` (no `pathMtu`) gets 1420-byte
  links over a 1450 path, the black hole the option exists to prevent,
  with no message.
- Fix: an assertion when both are set and differ ("set netif `pathMtu`
  instead"), or let an explicit `underlayMtu` win.
- Confidence: verified by reading.

### A11. The link MTU always budgets the IPv6 outer header
- Aspect: performance. Severity: low.
- Evidence: `fabric.nix` `adjacencyMtu = underlayMtu: lib.max 1280 (underlayMtu - 80)`
  for every adjacency; the endpoint family is known at eval
  (`endpointFamily`, `routed-fabric/default.nix:176-183`, used only for
  the mismatch assertion).
- Why it matters: an IPv4-only underlay pays 20 bytes per packet on every
  link and, through `podMtu`, on every pod (1404 instead of 1424 on a
  1500 underlay): about 1.4 % of TCP throughput.
- Fix: subtract 60 when the adjacency's literal endpoint (or the remote's,
  for a NAT member) is IPv4, else 80; keep both ends equal (R6). Only
  worth it if the owner's underlays are mostly IPv4.
- Confidence: verified by reading.

### A12. Small items (each one line)
- `cilium*` and `lxc*` count as local and pod links on every member
  (`routed-fabric/default.nix:1326-1327`), so a non-kube member's
  `lxcbr0` (LXC's default bridge) is "local" to the fabric guard; render
  them only when `ciliumNeighbor`. Carried from 1205 (§5.5), low.
- `clan-source-filter.service` has no `before` on the distro unit
  (`lib/guards/default.nix:418-429`); "first from the first pod packet"
  rests on timing. Add `before = [ "k3s.service" "rke2-*.service" ]` via
  the kube service. Carried from 1205, low.
- Prefix-list `seq` numbers are positional (`frr.nix:89-93`): adding a
  pool renumbers later entries and `frr-reload` deletes and re-adds
  them. Fail-closed (F31), but a moment of withdraw/re-add on every
  member. Sort so new blocks land last, or hash the seq. Low.
- netif's role `endpoint` is a free string with a name example
  (`services/netif/default.nix:929-939`) that routed-fabric refuses far
  away (R4). Type it `ip.types.address` or say so. Low.
- The tcx program runs up to five map lookups per packet on outside links
  and three on fabric links (`source-filter.bpf.c:154-216`), the
  guarded-destination LPM first even on links where `gdst` is empty.
  One per-link flags lookup first would save two. Low, perf.

## Contract drift (status and proof text that is wrong)

| Where | What is wrong | Should say |
| --- | --- | --- |
| DP-S1 Today | "its kube phase (K73, K74) waits for the full VM run of this round" | `proven` (K73, K74 in `lib/kube-cluster/tests/vm/hostile.nix`, passed in #66 and #67) |
| DP-S5 Today | "stuck filter (G17) and lock (G18) wait for full VM run" | `proven` (G14, G17, G18, K75) |
| DP-H3 Today | "the filter cause (G17) waits for the full VM run" | `proven` |
| DP-F4 Today | "the reload loop is `built` … (F31) waits for the full VM run" | `proven` (F31, `hostile.nix:575-581`) |
| DP-F5 Today | "the flood phase (F32) waits for the full VM run" | `proven` (F32 is in `hostile-fabric` since #56) |
| DP-F10, DP-F13, DP-F18 Today | "a probe boot of this round" for F43, F40, F41/F42 | `proven`: they are `routed-fabric` suite verdicts |
| DP-F15 Today | "(K95, K97) wait for the full VM run" | `proven` |
| DP-F19 Today | `built` | `proven` for K93, K94, K98 (kube owner: confirm K94 really judges netkit and BBR) |
| DP-F22 Today | `built` for the fabric | `proven` for the fabric (F44, F45); the kube cordon step stays `planned` |
| `specs/decisions.md` D91 | `built` | `proven` (F41, F42, F45) |
| `specs/data-plane-contract.md:24` | "The status at `4214cb3`" | the commit of the last full run |
| DP-H3 Promise | "closes within seconds" | true only while no `apply` runs inside the loop (A4); and only for a deleted table, not a flushed one (A3): either fix or state both |
| DP-F17 Today | the idle baseline (`run-d.md`) | predates the verifier's filter check; re-record with the verifier (A4) |
| `specs/netif.md` §4.4 (`watched` row) | "At first boot every path is judged" | every boot (A8), unless the code changes |
| `specs/guards.md` §5 "Cost" | "one filter check (a Python start and one `bpftool` run per link) every third round" | correct, but on a kube node "per link" includes every fabric link and the loopback dummy (`guard.links`); say so |

## Good, keep

- One link contract per adjacency feeding AllowedIPs, prefix-lists and nft
  sets; one WireGuard interface per adjacency (overlapping AllowedIPs
  across spines just work).
- Fail closed in depth: unreachable aggregates for the whole contract,
  the egress drop, FRR's 80 s guard wait with no start limit.
- Stable, session-named prefix-lists with both route-map entries always
  present (the FAB-9 lesson), and the build-time `vtysh --dryrun` check
  with its own self-test.
- The tcx filter: fixed-header reads relative to the network header,
  ifindex-keyed allow/admit/inside maps synced before attach, exact
  detach by fd (never `bpftool net detach`), crash recovery of
  `next/old`, the flock.
- Spine `notrack` for relayed traffic; stateless guard table in its own
  table, only drops.
- `restartIfChanged = false` plus the `drained` setting; the relink unit
  for the IPv6 address loss.
- Per-adjacency generators (keys per end, PSK per pair), private keys by
  `!include`, nothing secret in the store; every global name derived from
  the instance.
- netif's transaction: pure decision functions with a table test,
  pending marker plus SIGTERM rollback, DNS in the bundle.
- host-tuning refuses at eval what would touch Cilium's qdisc or GRO, and
  claims its CAKE in the ownership registry.
