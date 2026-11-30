History. Not the contract. The contract is `specs/data-plane-contract.md` and the area files.

# Round 61 target design: what was built

The status of every item of the round-61 target design
(`specs/history/round-61/`), checked against the code on 2026-11-29
(main at 07b4427, after PRs #45 to #52).

How to read it:

- `built`: in the code, checked at evaluation or by a unit test.
- `proven`: a VM suite verdict or a check proves the behaviour. The row
  names it. It means the verdict is in the tree. No suite was run for
  this file.
- `planned`: decided, not built. Each area ends with a "Not built" list.
- `dropped`: decided against. The row says where.
- `refuted`: a probe disagreed. The row cites the probe line.

Paths of the form `specs/design-*.md` and `specs/probes/` in a cell mean
the files now under `specs/history/round-61/`.

## Index (target-design.md)

Checked against the code of `data-plane-contract` (origin/main 07b4427).
Status words: `built`, `proven`, `planned`, `dropped`, `refuted`.
Rows of other areas were checked by grep only; their area tables hold the
suite proof.

### Shared contracts (target-design §3)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Fact `clan.networkFacts.fabricInside` (§3 row 1) | built | `lib/kube-cluster/network-facts.nix`; set in `lib/gateway/{clat,nat64,router}.nix`; read in `services/routed-fabric/default.nix`, `lib/kube-cluster/service.nix` | proof is in the fabric and kube tables (`hostile-fabric`) |
| Who sets `fabricInside`; `zones.<n>.fabric`; `unzoned.zones` removed; `fabricSource` deleted (§3 row 2) | built | `lib/gateway/router.nix`, `services/router/default.nix` (`fabric_origin.prefixes`); no `fabricSource` or `unzoned.zones` option left in code | `fabricSource` was built then deleted (round 73) |
| Fact `forwardLinks`; CLAT host drops other forwarded IPv6 (§3 row 3, O7) | built | `lib/kube-cluster/network-facts.nix`; enforced `lib/gateway/clat.nix`; setters in `lib/kube-cluster/service.nix`, `services/routed-fabric/default.nix`, `lib/gateway/router.nix` | proof in the gateway table (`nat-gateway-hostile` C08) |
| "An outsider cannot reach a pod" is a kube invariant (§3 row 4) | built | `lib/kube-cluster/bundle.nix` (clusterwide policy) | proof in the kube table (`<distro>-hostile`) |
| Router zone with `fabric = true` is `world`; label `clan.lol/outside=allow`; `fabric_origin` carried by the fabric (§3 row 5, G32, D77, D79) | built | `lib/kube-cluster/bundle.nix:579`, `services/routed-fabric/fabric-origin-interface.nix`, `services/router/default.nix:241` | proof in kube and gateway tables (`router-kube` H21) |
| `arp_ignore = 1`, `arp_announce = 2`: fabric `mkDefault`, netif per link (§3 row 6) | proven | `services/routed-fabric/default.nix:2409` (`all`, mkDefault); `lib/sysctl-baseline.nix` `arp4`, `services/netif/default.nix:1232`; `netif-hostile` H19 with control | fabric writes `conf.all`, netif writes each declared link |
| `rp_filter` is nobody's; netif baseline leaves it alone (§3 row 7) | built | not in `lib/sysctl-baseline.nix`; `netif-hostile` H14 proves the firewall reverse-path check | |
| Unreachable aggregates: readers of `routing.routes` accept `type = "unreachable"` (§3 row 8) | built | writers `services/routed-fabric/default.nix:1466`, `lib/gateway/{nat64,clat}.nix`; netif's guard reads only its own manifest, never `routing.routes` | no netif reader is left that could trip |
| Units: `netif-dhcpcd@<if>`, no `netif-guard.service`; other areas' suites changed (§3 row 9) | built | `services/netif/host.nix:795`; grep finds no `netif-guard.service` or `netif-dhcpcd-<if>.service` unit name in any suite | one stale comment: `services/router/tests/vm/hostile.nix:620` |
| `ifstate.service` after `nftables.service` on a router, one transaction (§3 row 10) | built | `services/netif/host.nix:826` (ExecStart is `netif-apply`); ordering lives in the gateway code | not re-checked in `lib/gateway/router.nix` |
| RA opt-in per link; other areas' fixtures set `ra = true` (§3 row 11) | proven | `services/netif/default.nix:522` default false; `netif-hostile` H02-H04, H15, H16, H23 | |
| HAProxy `source <node address>` after `ifstate.service` (§3 row 12) | built | kube area | see kube table |
| `node_transport.fabricInterfaces`; transit tunnel not in it (§3 row 13) | built | `lib/kube-cluster/transport.nix:68`, `service.nix:551` | |
| Manual-address mode removed; `network.fabric` required (§3 row 14) | built | kube area (D76) | see kube table |
| PD file: empty = lost, absent = no answer yet (§3 row 15, N16, G31) | proven | `services/netif/host.nix` (`pdDir`), `lib/gateway/router-prefix.py`; `netif-dhcp` `NETIF_DHCP_PD_LOST_OK` | router side in gateway table |
| A spine can forge member sources: stated limit (§3 row 16) | built | docs only (SPEC.md §6.12) | a limit, not a mechanism |
| Shared hostile suite merged, kube's file is the base (§3 row 17) | built | `lib/kube-cluster/tests/vm/hostile.nix` | see kube table |

### Owner decisions (target-design §4)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| O1 transit tunnel is its own outside-class link (§4) | built | fabric area (D77); `routed-fabric-transit` | see fabric table |
| O2 non-member must not reach a pod on a kube spine (§4) | built | kube clusterwide policy (D78) | see kube table |
| O3 no custom eBPF; LoadBalancer with source ranges plus admission (§4) | built | kube area (D78) | "NodePort by source" refuted by the API; see kube table |
| O4 Pod Security baseline enforce, restricted warn (§4) | built | kube area (D78) | see kube table |
| O5 stay on last good, plus one-shot `guard.replaces` (§4) | proven | `services/netif/apply.py`, `guard.nix:169`; `netif-guard` `NETIF_GUARD_OVERRIDE_OK`, `_OUTAGE_BAD_OK`; `checks.netif-guard-logic` row 5o | |
| O6 `accept_dad = 0`: no (§4) | dropped | not in code; design-netif §3.4, O6 | never built |
| O6 ARP keys: yes (§4) | proven | N53; `netif-hostile` H19 | no probe option; always rendered |
| O7 default-deny IPv6 forwarding on a CLAT host (§4) | built | `lib/gateway/clat.nix` | see gateway table |
| O8 remote-builder redesigned apart (§4; gateway step 7) | planned | SPEC.md H18 "decided, not implemented" | gated: owner schedules it |
| O9 fabric zone reaches only labelled pods (§4) | built | `lib/kube-cluster/bundle.nix`, router zone option | `router-kube` H21; see kube and gateway tables |
| O10 ClusterMesh API Service is LoadBalancer with ranges (§4) | built | kube area (`mesh.nix`) | see kube table |
| O11 CoreRAD is the router's RA daemon; radvd only a fixture (§4) | built | `lib/gateway/router.nix`; radvd only in `tests/` | |

### Build order (target-design §6)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Wave 1: fabric 1+2, kube 1, netif 1, gateway 0-3, `hostile-router` R15 fix (§6) | built | PRs #45-#48 (rounds 62-65) | |
| Wave 2: fabric 3, 5, 7; kube 3, 4; netif 2, 3, 4; gateway 4, 5 points 1 and 3 (§6) | built | PRs #49, #50 and round 68 | |
| Wave 3: netif 5, 6, 7; kube 6, 7, 8; fabric 4, 6; gateway 6, 5 point 2 (§6) | built | PR #52 (rounds 69-72) | |
| Wave 4: kube 5, 9; fabric 8; netif 8; gateway 8 (§6) | built | PR #52 | |
| Gated: gateway 7 (remote-builder, O8) (§6) | planned | none | owner schedules it |
| Last: every interface schema version reset to 1 (H9) (§6) | built | `lib/kube-cluster/service.nix:429`, `network-facts.nix:99`, `kube-cluster-interface.nix` | README and docs still say 2 (drift) |
| Rule: every hostile verdict has a positive control; a missing control fails the suite (§6) | proven | `netif-hostile`, `netif-guard` (`assert not failed … positive control(s)`) | checked for netif suites only |

### NOT-RUN list of the index (target-design §5), netif line

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `rollback-failed` row (§5) | built | `checks.netif-guard-logic` `test_row6_rollback_failed` | table test only; never on a VM |
| `checks.netif-guard-logic` (§5) | proven | `services/netif/flake-module.nix:19`, marker `NETIF_GUARD_LOGIC_OK` | |
| Eval checks E2, E4, E5, E7-E11 (§5) | built | see netif §3.9 below | all in code with nix-unit tests |
| ARP keys with rke2 and the gateways (§5) | built | keys always rendered; no suite names it | proof is "every suite still passes"; no dedicated verdict |
| Wired NetworkManager link with SLAAC (§5) | planned | no suite has one | still NOT-RUN |

### Not built (index)

- O8 / gateway step 7: remote-builder redesign. Gated on the owner.
- Wired NetworkManager link with SLAAC under `default.accept_ra = 0`: no suite.
- `rollback-failed` (row 6): table test only, no VM run.
- ARP keys beside rke2 and the gateways: no dedicated verdict.

## Routed fabric (design-routed-fabric.md)

Checked against the code at `main` 07b4427. `default.nix` =
`services/routed-fabric/default.nix`. `hostile.nix`, `transit.nix`,
`fail-closed.nix`, `suite.nix` = `services/routed-fabric/tests/vm/`.
nix-unit = `services/routed-fabric/tests/eval-tests.nix` (run by
`checks.nix-unit`). `proven` names a suite verdict that is in the tree; this
review read the suites and did not run them.

### Invariants (§2)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| I1 outside never reaches a fabric address (§2) | proven | `hostile-fabric` F03..F07, F20; guard chain `ingress` (`default.nix:1746`) | |
| I2 fabric source from outside or inside link is dropped (§2) | proven | `hostile-fabric` F08, F09, F25 | |
| I3 outside never forwarded into a fabric link (§2) | proven | `hostile-fabric` F05; `routed-fabric-transit` T05 | |
| I4 fabric link traffic leaves by fabric, local or inside link only; a leaf never relays (§2) | proven | `hostile-fabric` F17, F19; chain `from_fabric` | |
| I5 source contract, WireGuard and nft read one set (§2) | proven | `hostile-fabric` F11, C02, C03; nix-unit `test_contractMirror` | |
| I6 destination contract, `access` (§2) | proven | `hostile-fabric` F18, F19; kube hostile K40 | Pods on the spine itself: limit L1 |
| I7 no 0/0 ACL on a fabric link (§2) | proven | `hostile-fabric` C04; `routed-fabric-transit` T08 | |
| I8 fabric destination never leaves by an outside link (§2) | proven | `hostile-fabric` F21, F21b, F22; `routed-fabric` `ROUTED_FABRIC_FORWARD_FILTER_OK` | |
| I9 BGP and BFD answer the link's peer address only; BFD single hop TTL 255 (§2) | proven | `hostile-fabric` F23, F23b, F24, F24b; nix-unit `test_bgpBfdExposureIsScoped` | |
| I10 leaf origination limits, `node-bgp` owner only (§2) | proven | `hostile-fabric` F12..F16; kube hostile K43; nix-unit `test_nodeBgpOwnerOnly` | |
| I11 I1..I9 hold with reverse-path checks off, BGP down, conntrack empty (§2) | planned | none | No suite runs `hostile-fabric` with `checkReversePath = false` on every member. The guard counts at `raw`. Open in SPEC.md H10 (fabric step 9) |
| I12 guard is stateless (§2) | proven | `hostile-fabric` S01, S02 | |
| I13 no lockout: every rule names a fabric link or address (§2) | built | by construction; `hostile-fabric` F01, F02; nix-unit `test_targetHost*Rejected` | No suite deploys over the underlay with the guard on |
| I14 FRR does not start without the guard, starts by itself after (§2) | proven | `hostile-fabric` F26, F26b; `routed-fabric-fail-closed` (`ROUTED_FABRIC_FAIL_CLOSED_OK`) | |
| I15 unchanged deploy restarts nothing; nft loads atomically; no session reset (§2) | proven | `hostile-fabric` F27, FINDING I15; `routed-fabric` subtest "daemon-preserving FRR reload"; nix-unit `test_frrDeployReloads` | |
| I16 rotating one adjacency's keys touches no other (§2) | proven | `hostile-fabric` P3d | |
| I17 member join changes config on that member and its spines only (§2) | built | nix-unit `test_memberJoinTouchesSpinesOnly` | Eval proof only; no VM join suite |
| L1 pods on a kube node are kube's to guard (§2) | proven | kube hostile K41 (verdict now); kube guard `inet kube-<instance>` and `outsideIngress.policy` (`lib/kube-cluster/service.nix`) | Kube area owns the policy; see the kube table |
| L2 a kube member can announce any pod block of its own cluster (§2) | built | accepted limit; no code | Residual R-A5 |
| L3 a rooted spine can forge member sources (§2) | built | accepted limit; spines are TCB | Must stay stated in the contract |
| L4 a member can reset its own BGP session (§2) | proven | `hostile-fabric` F23d, FINDING I9 | Accepted limit |
| L5 guard removed at run time is not noticed (§2) | built | accepted limit; no watcher in code | |

### Trust model, link contract, guard table (§3.1 to §3.3)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Four link classes: fabric, local, inside, outside (§3.1) | built | `default.nix:1688-1800` | |
| `F` = pools and ULA /48, no member list (§3.1) | built | `fabricPools` (`default.nix:525-542`), `fabricAddresses = fabricPools` (1688) | Member list dropped in round 66; plus `loopback6Pool` |
| Link contract: `sources`, `destinations`, `allowedIPs = sources` (§3.2) | proven | `default.nix:939-951`; `hostile-fabric` C01..C04 | |
| Facts `adjacencies.<r>.sources`/`destinations` (§3.2) | built | `lib/kube-cluster/network-facts.nix:53-54` | |
| `sources`/`destinations` in the `routed_fabric` export (§3.2, §3.6) | planned | `services/routed-fabric/routed-fabric-interface.nix` has `allowedIPs` only | The export never got the two lists. `allowedIPs` equals `sources` |
| Mirror pinned by nix-unit `test_contractMirror` (§3.2) | built | `eval-tests.nix` `test_contractMirror`, `test_clientContractHasNoPods` | |
| ICMP errors of a spine stay inside the contract (§3.2) | proven | `hostile-fabric` S03 | |
| One table `inet routed-fabric-<instance>` on every member with an adjacency (§3.3) | proven | `default.nix:1722-1800`; nix-unit `test_guardOnEveryMember`; every fabric suite | |
| Chains `link_<L>`, `ingress` (raw), `forward` (filter - 5), `from_fabric`, `into_fabric`, `egress` (§3.3) | proven | `default.nix:1729-1787`; `hostile-fabric` F05..F25 | |
| Default deny by a final `drop` in `from_fabric`/`into_fabric`, no base `policy drop` (§3.3) | built | `default.nix:1773-1781` | |
| BGP and BFD input rules pinned to link and transfer addresses; no 4784; no TTL rule on 179 (§3.3) | proven | `default.nix:2433-2443`; `hostile-fabric` F23, F24, F24b | Upstream peers keep 3784 and 4784 (1575-1579) |
| Sets shared by content hash for many links (§3.3 note) | planned | none | Optional. Do only if a big spine loads slowly |
| Keep `firewall.extraForwardRules` (§3.3 note) | built | `default.nix:2457` | |
| `drops(machine, table, comment)` in `tests/suite-lib.nix` (§5, §8.1) | built | `tests/suite-lib.nix:73` | |
| Positive control for every "the guard stops X" verdict (§6) | built | `control(...)` in `hostile.nix`; a failed control fails the suite | |

### Transit tunnels (§3.4)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| O1 a transit tunnel is its own outside link `rt<hash>`, no BGP (§3.4) | proven | `default.nix:1029-1111`; `routed-fabric-transit` T00..T08 (`ROUTED_FABRIC_TRANSIT_OK`) | |
| Option `border.transit.<member>.{return,table,priority,port,underlayMtu}` (§3.4) | built | `default.nix:211-250`; nix-unit `test_transitEndsDerived`, `test_return*` | |
| Ends derived (`transitUp`, `transitDown`) (§3.4) | built | `default.nix:1029-1031`; nix-unit `test_transitEndsDerived` | |
| Owner ACL 0/0, upstream ACL = owned prefixes; routes by IfState (§3.4) | proven | `routed-fabric-transit` T01, T06 | |
| Forwarding derived: spine or upstream end (§3.4, §3.8) | built | `default.nix:1111` | A leaf as upstream end: eval only (`test_transitEndsDerived`), no VM |
| nft: owner rule "transit: outside reaches ownedPrefixes only" (§3.4) | proven | `default.nix:1753`; `routed-fabric-transit` T06b | |
| nft: upstream rule "transit: our own source from outside", set `ours` (§3.4) | proven | `default.nix:1743-1765`; `routed-fabric-transit` T04 | `ours` = F + `spineTransitRoutes` + owned prefixes |
| nft: MSS clamp chain `clamp` both ends (§3.4, idea o) | proven | `default.nix:1789-1792`; `routed-fabric-transit` T07 | |
| `node_transport` interface flag `outside`; `fabricInterfaces` in kube transport (§3.4) | built | `lib/node-transport-interface.nix:54`; `lib/kube-cluster/transport.nix:68`; `service.nix:546-551`; nix-unit `test_transitGuardAndTransport` | |
| Bump `node_transport.schemaVersion` to 3 (§3.4) | dropped | SPEC.md D77 / design §8.3: no bump; H9 reset every schema to 1 | Code: `schemaVersion = 1` |
| Delete `externalTransit`, `sourceReturn*`, `transitOwners`, `guardTransit` (§3.4) | built | no match in `default.nix` | |
| Reverse path: strict check stays, tunnel exempt (§8.3) | built | `extraReversePathFilterRules` (`default.nix:2450`) | Probe ran with the check off; service keeps it on |
| Keys, PSK and port generator per tunnel (§8.3) | built | `default.nix:1045-1066`, 2296 | |
| H5 warning: border without `upstreamPeers` (§8.3) | built | `default.nix:1809-1822` warnings | |
| A9 Cilium identity of an outside packet with a pod source, owner is a kube node (§3.4, §9) | planned | none | NOT-RUN end to end. Closed at the upstream end by `ours` (T04); no suite has a kube owner |
| Leaf as the upstream end in a VM (§8.3) | planned | none | Eval only |
| Failover of a dead transit tunnel (§9 risk 3) | planned | none | Still static |

### FRR policy (§3.5)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| GTSM (`ttl-security hops 1`) on fabric sessions (§3.5 point 1, A10) | refuted | probe A5, A10 (`probes/2026-11-27/fabric.md`) | It makes BFD multihop on 4784. Not rendered; comment at `default.nix:2433`; nix-unit `test_bgpBfdExposureIsScoped` |
| Upstream sessions keep optional `ttlSecurity` (§3.5) | built | `default.nix:195` | |
| `node-bgp` owner only: `originRoutes`, `originRoutesFor`; delete `clusterRoutesFor` (§3.5 point 2) | proven | `default.nix:668-701`; kube hostile K43; nix-unit `test_nodeBgpOwnerOnly` | |
| No origination of `ownedPrefixes` (§3.5 point 3) | built | option text `default.nix:172-175`; warning H5 | |
| Upstream session policy unchanged; no password (§3.5 point 4) | built | nix-unit `test_borderUpstreamPolicy` | |
| Keep `ebgp-requires-policy`, `no-export`, exact host lists, graceful restart, `vtysh --dryrun` check (§3.5 point 5) | built | `lib/kube-cluster/frr.nix`; `checks.frr-conf`; nix-unit `test_frrConfigCheckedAtBuild` | |
| TCP-AO, MD5 (§4 d) | dropped | design §4 (d); SPEC.md D63 | |

### Option surface, exports, facts (§3.6)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `ipv4`, `ipv6`, `loopback4Pool`, `transfer4Pool` typed (§3.6) | built | `default.nix:74-98`; nix-unit `test_typedAddresses`, `test_malformedPoolsAreTypeErrors` | |
| `loopback6Pool` added (§3.6) | built | `default.nix:84` | |
| `adjacencies.<r>.extraPrefixes` (renamed from `extraAllowedIPs`) (§3.6) | built | `default.nix:53`; nix-unit `test_extraPrefixesSymmetric` | |
| `access` enforced on the spine, description (§3.6) | built | `default.nix:149-156` | |
| `border.ownedPrefixes` typed (§3.6) | built | `default.nix:172` | |
| `border.upstreamPeers.*.address` typed (§3.6) | built | `default.nix:181`; nix-unit `test_nonLiteralUpstreamPeersRejected` | |
| `acceptedPrefixes` shape asserted (§3.6) | built | `default.nix:1565`, 1999; nix-unit `test_acceptedPrefixShape` | |
| `border.forwarding` removed (§3.6) | built | not in `default.nix` | |
| `firewall.trust`, `trustedInterfaces` removed (§3.6) | proven | not in `default.nix`; `routed-fabric` `ROUTED_FABRIC_UNTRUSTED_OK`; nix-unit `test_fabricLinksNeverTrusted` | |
| `firewall.openPort` kept (§3.6) | built | `default.nix:254` | |
| `routed_fabric` export schema 3 (§3.6) | dropped | D77, H9: schema stays 1 | `routed-fabric-interface.nix` |
| `routed_fabric` export `transit.<remote> = {name, port, mtu, owner}` (§3.6) | built | `routed-fabric-interface.nix:126-145` | |
| Fact `fabricInside`; setters CLAT, NAT64, router zone with `fabric = true` (§3.6) | proven | `network-facts.nix:102`; `lib/gateway/clat.nix:150`, `nat64.nix:316`; `router-kube`, `nat-gateway-kube` | |
| Fact `forwardLinks` = every `rf…` and `rt…` link (§3.6) | built | `default.nix:2312`; nix-unit `test_fabricLinksAreForwardLinks` | Guard beside the CLAT default-deny chain in one VM: see the gateway table |
| `settings.port` (base transport port) | built | `default.nix:106`; published in `node_transport` | Not a design item. Published and unused by any reader (README drift) |

### Assertions (§3.7)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| A1 border needs owned prefixes and an upstream peer or a transit (§3.7) | built | `default.nix:1977`; nix-unit `test_transitAssertions` | |
| A2 transit keys name other members, none names back (§3.7) | built | `default.nix:2009`; nix-unit `test_transitAssertions` | |
| A3 no owned prefix shorter than /8 or /16 (§3.7) | built | `default.nix:1982`; nix-unit `test_ownedPrefixShape` | |
| A4 owned prefixes do not overlap `F` or cluster CIDRs (§3.7) | built | `default.nix:1987` | |
| A5 pinned loopbacks lie in their pool (§3.7) | built | `default.nix:1993`; nix-unit `test_pinnedLoopbackInPool` | |
| A6 transit names, ports, tables join the collision checks (§3.7) | built | `default.nix:1922-1965`, 2018-2034; nix-unit `test_return*Rejected` | |
| A7 warning: private-range pool on a DHCP underlay (§3.7) | built | `default.nix:1810` | A warning, not an assertion |
| Remove the `transitOwners`, `sourceReturn requires border` assertions (§3.7) | built | gone | |
| Hostname endpoints rejected | built | `default.nix:2046`; nix-unit `test_hostnameEndpointRejected` | Not in the design. The README uses a hostname endpoint (drift) |

### Sysctls (§3.8)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Per-link sysctls (redirects, source route, `accept_ra = 0`) (§3.8) | proven | `default.nix:1405-1412` (netif baseline `lib/sysctl-baseline.nix` + `accept_ra`); `hostile-fabric` F20c; nix-unit `test_linkSysctls` | Baseline adds `secure_redirects` and IPv6 `accept_source_route` |
| Per-link `rp_filter = 0` (§3.8) | refuted | probe A8: reads 2 afterwards | Not set; comment at `default.nix:1411` |
| Global `arp_ignore = 1`, `arp_announce = 2`, `mkDefault` (§3.8) | proven | `default.nix:2409-2410`; `hostile-fabric` F20; nix-unit `test_arpSysctls` | |
| A floating-pool or L2-announcement suite with `arp_ignore = 1` (§7, §8.8) | planned | none | Open in SPEC.md H10 (fabric step 9) |

### Keys (§3.9)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| One key pair per adjacency end; machine key removed (§3.9) | proven | `default.nix:397`, 1307-1316; `hostile-fabric` P3c, P3d; nix-unit `test_keysPerLink` | |
| Preshared key per adjacency, shared secret generator (§3.9) | proven | `default.nix:398`, 1341-1351, 1420; `hostile-fabric` P3, P3b | |
| Same for transit tunnels (§3.9) | built | `default.nix:1045-1046`, 1449 | No transit key verdict in a VM suite |
| Rotation per link documented in the services page (§7) | built | `documentation/docs/services/routed-fabric.md:296` | |

### Fail closed (§3.10)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Unreachable aggregates for `F`, IfState key `preference` (§3.10) | proven | `default.nix:1460-1475`; `hostile-fabric` F21; `routed-fabric-fail-closed` subtest "unreachable aggregates answer for a fabric address at once"; nix-unit `test_unreachableAggregates` | |
| Route key `metric` (first draft) (§0, §3.10) | refuted | IfState 2.5.1 schema: the key is `preference` | |
| FRR `ExecStartPre` fails at once when the guard is missing (first draft) (§3.10) | refuted | probe I14, run 4: `start-limit-hit` | |
| FRR waits for the guard, 40 × 2 s, `after` not `requires` (§3.10) | proven | `default.nix:2483-2485`; `hostile-fabric` F26, F26b; `routed-fabric-fail-closed` | |
| "No guard, no routes" on a running machine (§0) | refuted | FINDING I14: zebra `-r` keeps the kernel routes | True at boot only |
| `probe-fabric-boot` promoted to suite `routed-fabric-fail-closed` (§8.6) | built | `fail-closed.nix`; `flake-module.nix:56` | |

### Fabric origin (§3.12)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `fabric_origin` export and reader `fabricOriginOf` (§3.12) | built | `services/routed-fabric/fabric-origin-interface.nix`; `default.nix:685-697` | |
| Origination by the member, exact import on its spines (§3.12) | proven | `hostile-fabric` Z1, Z2, Z3; nix-unit `test_fabricOriginCarried` | |
| Consumption by every other member (§3.12) | built | `default.nix:742` | |
| Assertion: CIDR, outside `F`, outside cluster CIDRs, no other member's (§3.12) | built | `default.nix:2003` | |
| Router publishes `fabric_origin`; H21 verdict in `router-kube` (§3.12) | proven | `lib/gateway/tests/vm/kube-router.nix:485` subtest "H21" | Gateway and kube areas own it |
| Delegated (runtime) prefixes as fabric origin (§3.12) | dropped | design §3.12: a delegated network is not carried | |

### Design ideas (§4)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| (a) default-deny forwarding scoped by link | proven | `hostile-fabric` F05, F17, F19 | |
| (b) one guard model | built | one table per instance | |
| (c) key per adjacency, PSK | proven | see Keys | |
| (d) GTSM | refuted | probe A10 | TCP-AO, MD5: dropped |
| (e) nft `fib` reverse path | dropped | design §4 (e) | |
| (f) enforce `access` | proven | `hostile-fabric` F18; K40 | Limit L1 |
| (g) typed prefixes | built | see Options | |
| (h) no origination of `ownedPrefixes` | built | text and warning | |
| (i) transit tunnel = outside link | proven | `routed-fabric-transit` | |
| (j) consumption by pool (cited as §3.11): `hostPools`, `<pool> ge 32 le 32` | built | `default.nix:736-755`; nix-unit `test_memberJoinTouchesSpinesOnly`, `test_sharedHostPrefixList` | VM: `hostile-fabric` F12..F16 still hold on it |
| (k) unreachable aggregates + `egress` | proven | F21, F21b, F22 | |
| (l) FRR waits for the guard | proven | F26, F26b | |
| (m) `arp_ignore`, link sysctls | proven | F20, F20c | |
| (n) `node-bgp` owner in the spine filter | proven | K43 | |
| (o) MSS clamp on transit | proven | T07 | |
| (p) delete `firewall.trust`, `border.forwarding` | built | gone | |
| (q) VRF or netns for the fabric | dropped | design §4 (q) | |
| (r) forwarding per interface | dropped | design §4 (r) ("reject for now") | |
| (s) `notrack` for relayed traffic on a spine | planned | none in `services/` or `lib/`; only the probe lines in `lib/kube-cluster/tests/vm/hostile.nix:772-783` (FINDING P5) | The form for a NAT spine (`fib daddr oifname {…} notrack`) never ran. Open in SPEC.md H10 |
| (t) only root may speak BGP to `::1` (chain `local_out`) | proven | `default.nix:1796-1798`; kube hostile K44; nix-unit `test_bgpLoopbackForRoot` | |
| (u) pin the WireGuard port to the peer's endpoint address | dropped | design §4 (u) | |

### PR steps (§8)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Step 1 link contract, zone guard, session rules (§8.1) | proven | PR #45 (D73); `hostile-fabric` F01..F17, C01..C04, F23..F25 | |
| Step 2 contracts in nft, topology, leak guard (§8.1) | proven | PR #45; F18, F19, F21, F22, S01..S03, F26, F27; K40 | |
| Step 3 options and filters (§8.2) | proven | PR #49 (D75); nix-unit; K43 | |
| Step 4 transit tunnels (§8.3) | proven | PR #52 (D77); `routed-fabric-transit` T00..T08 | |
| Step 5 link hardening, no GTSM (§8.4) | proven | PR #49; F20, F20c; K44 | |
| Step 6 keys per adjacency (§8.5) | proven | PR #52; P3, P3b, P3c, P3d | |
| Step 7 fail closed (§8.6) | proven | PR #49; F21, F21b, F26, F26b; `routed-fabric-fail-closed` | |
| Step 8 consumption by pool (§8.7) | built | PR #52; nix-unit `test_memberJoinTouchesSpinesOnly` | |
| Step 8b one fabric suite: `routed-fabric-netif` folded into `routed-fabric` (§8.7b) | built | `suite.nix` (`NETIF_UNDER_FRR_OK`) | |
| Step 9 remaining probes (§8.8) | planned | none | P5 `notrack` (and on a NAT spine), I11 with `checkReversePath = false`, floating pool with `arp_ignore = 1` |
| Throwaway suites `probe-fabric-session`, `probe-transit-split`, `probe-fabric-boot` removed or promoted (§8.8) | built | `flake-module.nix` has 4 suites, no probe | `probe-fabric-session` is gone: rerun by hand on an FRR bump |
| `netif-guard.service` checks in fabric suites replaced (§5) | built | no match in `services/routed-fabric/tests/` | |
| `nftables.checkRuleset` fed a broken table (§7) | planned | none | NOT-RUN; low value |
| Deploy over the underlay with the guard on (§2 I13) | planned | none | No suite deploys |

### Owner decisions and assumptions (§0, §9)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| O1 transit split | proven | `routed-fabric-transit` | |
| O2 "close pods on a kube spine" by nft | refuted | probe P1 / K41: Cilium delivers before netfilter | Closed by kube's policy instead (kube area) |
| A1 `vmap` and wildcard names load | proven | every fabric suite | |
| A2 nft sees relayed traffic on a kube node | proven | kube hostile K40a, K40 | Refuted for a pod on the spine itself (K41) |
| A3 filter chain on `postrouting` sees local packets | proven | F21b, F22 | |
| A4 `nftables.service` order and atomic reload | proven | F27; FINDING A4 | |
| A5 fabric BFD single hop on 3784 | proven | F24b | Refuted with GTSM |
| A6 ARP for any local address | proven | F20 | |
| A7 spine ICMP errors carry its loopback | proven | S03 | |
| A8 IfState per-link sysctl keys | proven | F20c | `rp_filter = 0` refuted |
| A9 Cilium identity on an external device | planned | none | See Transit |
| A10 GTSM beside BFD and graceful restart | refuted | `probe-fabric-session` | |
| P2 unreachable aggregates on a kube node | proven | `k3s-data-plane` (`K3S_DATA_PLANE_OK`) | |
| P3 a secret shared by exactly two machines | proven | `hostile-fabric` P3, P3b | |
| P5 `notrack` | planned | FINDING lines only | See (s) |
| P6 root-only BGP to `::1` | proven | K44 | |

### Not built

- **I11**: no run of `hostile-fabric` with `checkReversePath = false` on every member (fabric step 9).
- **(s) / P5 `notrack` for relayed traffic on a spine**: not rendered anywhere. The NAT-spine form of the rule never ran (fabric step 9).
- **Floating-pool or L2-announcement suite with `arp_ignore = 1`**: no suite (fabric step 9).
- **A9**: a kube node as the owner of a transit tunnel (Cilium on the tunnel, a pod source from outside) has no suite. Closed at the upstream end only (`ours`, T04).
- **Leaf as the upstream end of a transit tunnel**: eval only (`test_transitEndsDerived`), no VM.
- **Failover of a dead transit tunnel**: static.
- **`sources`/`destinations` in the `routed_fabric` export**: only `allowedIPs` is published (equal to `sources`); `destinations` is in the machine fact, not in the export.
- **I13 as a deploy**: no suite deploys over the underlay with the guard on. Built by construction only.
- **I17 / step 8 in a VM**: a member join is proven by nix-unit only.
- **Transit tunnel keys and PSK**: rendered; no VM verdict reads them (P3..P3d cover adjacencies).
- **nft sets shared by content hash**: optional, not built.
- **A broken guard table against `nftables.checkRuleset`**: never run.
- **L5**: a guard table removed at run time is not noticed. Accepted limit, no watcher.

Schema note: the design asked for `node_transport` and `routed_fabric` schema 3. The code has `schemaVersion = 1` everywhere (H9 reset). Any doc that says 2 or 3 is wrong.

## Kube (design-kube.md)

Checked against the code at `07b4427` (`lib/kube-cluster/`, `services/{k3s,rke2}/`,
their suites and nix-unit tests). Suite verdicts are cited from SPEC.md rounds 63,
67, 70 and 73; no suite was run for this table. "nix-unit" tests live in
`services/{k3s,rke2}/tests/eval-tests.nix` unless a path is given.

Note on `rke2-decider`: the suite exists and SPEC.md D78 names `<distro>-decider`
as proof, but design §2 S13 and `upstream-facts.md` still say "rke2: NOT-RUN".
The lead must confirm from the round-73 full run before writing `proven` for rke2.

### §2 Invariants

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| S1 no port answers an outsider on the underlay (§2) | proven | `<distro>-hostile` K01, K02 | |
| S2 no cluster port answers outsider or fabric leaf (§2) | proven | `<distro>-hostile` K03, K04, K10, K28 | beacon row included (K28) |
| S3 no pod answers a new connection from outside (§2) | proven | `<distro>-hostile` K05, K06, K11, K05d, K06d, K05v, K11f; controls K05o, K11o | built: `bundle.nix` `mkOutsidePolicyResource`, kube nft table in `service.nix` |
| S4 no ClusterIP answers from outside (§2) | proven | `<distro>-hostile` K07, K12 | |
| S5 Service fronts answer the Service's ranges only (§2) | proven | `<distro>-hostile` K08, K10n, K13, K17, K18, K11u; controls K13m, K13p, K17m | allowed set is wider than the design: also `fabric_origin` prefixes (D79) |
| S6 ranges hold on every front, both families, ETP Cluster and Local (§2) | proven (probe only for ETP Local) | `k3s-probe-net` phase D (throwaway, not in repo); hostile K13 both families | no landed suite phase tests ETP Local with ranges by name |
| S7 a pod reaches only 6443 on servers (§2) | proven | `<distro>-hostile` K20, K21; nix-unit `test_firewallMatrixRows`, `test_firewallKubeletFromPods` | |
| S8 HAProxy fronts on loopback only (§2) | proven | `<distro>-hostile` K27; `haproxy.nix:80-132` | |
| S9 etcd answers servers only; 2381 answers nobody (§2) | proven | `<distro>-hostile` K24; `firewall.nix` row `etcd` | K35 (agent to etcd) not in suite |
| S10 kubelet/API refuse anonymous (§2) | proven | `<distro>-hostile` K22, K23, K25, K26 | |
| S11 agent holds no server token, CA key, admin kubeconfig, mesh key (§2) | proven | `<distro>-hostile` K30–K33; `<distro>-join` "the agent holds no server token and no mesh keys" | |
| S12 joiner verifies the CA before sending its token (§2) | proven | `<distro>-hostile` K34 (control: pin equals the root on `/cacerts`); nix-unit `test_tokensCarryCaPin` | wrong-pin refusal seen only in throwaway `k3s-probe-net` run 3 |
| S13 never a second cluster while a member remembers the first (§2) | proven (k3s); built (rke2, see note above) | `k3s-decider`, `rke2-decider` (`ha.nix` `part = "decider"`); nix-unit `test_initDecider`, `test_initDeciderLogic` | |
| S14 BGP and BFD answer the link's peer only (§2) | proven | `<distro>-hostile` K20/K21 (179 not open), K44 | owned by routed-fabric |
| S15 Pod Security `baseline` by default (§2) | proven | `<distro>-hostile` K50–K53; nix-unit `test_podSecurityAndAudit` | |
| T1 loss of one server, init included, leaves the API reachable (§2) | proven (non-init server only) | `<distro>-ha` "unclean loss of beta" | the suite crashes beta, never the init server alpha as a failover phase. Init-server loss as T1: planned |
| T2 cold boot of all nodes needs no operator step (§2) | planned | none | no "crash all, start all" phase in any suite |
| T3 HAProxy starts without the fabric (§2) | built | `service.nix:1281-1291` (loopback binds, `after` only) | journal evidence only in probe runs; no suite assertion |
| T4 changed token var never takes the control plane down silently (§2) | proven | `<distro>-single` "a changed server token var is refused the next start"; nix-unit `test_tokenStamp` | |
| T5 partial deploy never opens a port (§2) | built | by-source rows from the member list (`service.nix:1228-1255`) | no test; runbook line (deploy old members first) not written |

### §3.1 to §3.3 Layers L0, L1

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| L0 firewall matrix as rows of data (§3.2) | built | `lib/kube-cluster/firewall.nix` `matrix`, `renderMatrix`; nix-unit `test_firewallMatrixRows`, `test_firewallBySource`, `test_firewallRenderMatrix` (lib) | |
| Row `api` 6443 from members, pods (§3.2) | proven | `firewall.nix`; hostile K20/K21 | |
| Row `supervisor` 9345 rke2 servers from members (§3.2) | proven | `firewall.nix`; `rke2-hostile` K42 (tunnel) | |
| Row `kubelet` 10250 from servers; pods with `firewall.kubeletFromPods` (§3.2) | proven (default); built (option on) | hostile K42; nix-unit `test_firewallKubeletFromPods` | no VM phase with the option on |
| Row `cilium-health` 4240 from members (§3.2) | proven | hostile K41 | |
| Row `etcd` 2379/2380 servers from servers (§3.2) | proven | hostile K24 | |
| Row `state-beacon` 9442+id from servers (§3.2) | proven | `firewall.nix` row; `service.nix:524`; hostile K28, K28a | |
| Removed: 2381, front ports 7442+id / 8442+id rows (§3.2) | built | `firewall.nix` header; nix-unit `no2381` | |
| `guardInterfaces` never empty, asserted; `mkInputRules` deleted (§3.2) | built | `firewall.nix:91` | drift: `lib/kube-cluster/README.md:82` still documents `render.mkInputRules` |
| `trustedInterfaces` for `cilium_host`/`cilium_net` removed (§3.2) | proven | absent from `service.nix`; hostile K20 | |
| L1 nft table `kube-<i>`, prerouting raw, inside-link list (§3.3) | proven | `service.nix:1201-1216`; hostile K05, K06, K07 | always rendered (D76) |
| `filterForward = true` rejected (§3.3) | dropped | design §3.3; code uses `extraForwardRules` only | |

### §3.4 L2: pods refuse the outside

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| CCNP `clan-outside-to-pods`, `ingressDeny: world`, `enableDefaultDeny` false (§3.4) | proven | `bundle.nix:591-610`, `:1305`; hostile K05d, K06d, K11f; nix-unit `test_outsidePolicy` | |
| Selector `DoesNotExist` (§3.4 as drafted) | dropped | `bundle.nix:598,603` use `NotIn [allow]` (D78); hostile K05v | only the exact value `allow` opens a pod |
| Pod label and namespace label opt in (§3.4) | proven | hostile K05o (control) | |
| Option `outsideIngress.policy` default true (§3.4) | built | `cluster-interface.nix:432`; `service.nix:658` | no test with `false` |
| ClusterMesh API server pods labelled `clan.lol/outside=allow` (§3.4) | proven | `mesh.nix:432`; every `<distro>-clustermesh*` suite | |
| README: two gates, label what you expose (§3.4) | built | `services/k3s/README.md:85-160` (same in rke2) | |
| Record "one exposure guard is part of the data plane" as a decision (§3.4) | built | SPEC.md D78 | |

### §3.5 L3: Service fronts by source

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Part 1: `bpf-lb-source-range-all-types=true`, override refused (§3.5) | proven | `cilium.nix:109,169`; `bundle.nix:146,238,447`; hostile K13 | |
| Part 2: MutatingAdmissionPolicy fills default ranges (§3.5) | proven | `bundle.nix:681-730` (JSONPatch); hostile K18 control (`web` admitted with defaults) | defaults = members + pods only. Design text said defaults also hold `nodePorts.allowedSources`: changed by D79 (allowed, never default) |
| Part 3: ValidatingAdmissionPolicy refuses NodePort, `externalIPs`, ranges outside allowed (§3.5) | proven | `bundle.nix:750-770`; hostile K18; nix-unit `test_serviceSources`, `test_serviceSourcesFromMembers` | allowed = members + pods + fabric origins (D79) + `nodePorts.allowedSources` (`service.nix:683`) |
| Opt-out: namespace `clan.lol/service-sources=any`; `kube-system` not judged (§3.5) | built | `bundle.nix:700-707` | used by gateway suites' D69 phases; no hostile verdict of its own |
| `ApplyConfiguration` patch type (§3.5) | refuted | probe O3, `probes/2026-11-27/kube.md` line 38 | JSONPatch in code |
| Part 4: ClusterMesh API Service type LoadBalancer with ranges on every method (§3.5) | proven | `mesh.nix:273-286,472-501`; `bundle.nix:423,547`; `<distro>-clustermesh-nodeport` "node-port exposure on 32379, ETP Local, source ranges" | |
| `internal-load-balancer`: `allocateLoadBalancerNodePorts: false` (§3.5) | proven | `mesh.nix:498`; hostile K10n | |
| `node-port`: class `clan.lol/node-port`, fixed NodePort (§3.5) | proven | `mesh.nix:491-494`; `<distro>-clustermesh-nodeport` | H22 |
| `external-load-balancer` unchanged (§3.5) | built | `mesh.nix:128-141,308-310`; `<distro>-clustermesh-external` | |
| `cilium clustermesh status` as a check on node-port exposure (§3.5) | refuted | probe O3 line 41 | `cilium-dbg status` used; README says so (H22/O10) |
| Options `nodePorts.allowedSources` (typed CIDR list), `nodePorts.admission` (§3.5, §3.9) | built | `cluster-interface.nix:452,471` | `allowedSources` is `listOf ip.types.cidr` |
| Limit: UDP and SCTP fronts, K13u (§3.5) | planned | none | no UDP Service front verdict |
| Limit: IPv6 extension headers, K13x (§3.5) | planned | none | |
| K13a: suite phase with `nodePorts.allowedSources` set (§3.5) | proven | hostile fixture sets it (`hostile.nix:64`); control "K11o/K13a" | as a control, not a verdict of its own |
| Fail mode: policy cannot be evaluated refuses writes (§3.5, §7) | built | `failurePolicy: Fail` in `bundle.nix` | no phase |
| Doc: a member that joins later is not in ranges of existing Services (§3.5) | planned | not found in READMEs or `documentation/` | doc only |

### §3.6 L5: HAProxy on loopback

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Both fronts bind `127.0.0.1` and `[::1]` (§3.6) | proven | `haproxy.nix:80-81,131-132`; hostile K27 | stats front too (`:124-125`) |
| Server lines pin `source <node address>` (§3.6) | built | `haproxy.nix:70-71`; nix-unit `test_haproxyConfigRender` (lib) | |
| `extraHosts`: kubeapi name to loopback (§3.6) | proven | `service.nix:1265-1268`; `<distro>-join` | |
| No firewall row for the fronts (K-A2 closed) (§3.6) | proven | `firewall.nix`; hostile K27 | |
| "No other host dials a front" on rke2 (§3.6 as drafted) | refuted | probe P7 rke2, line 66 | |
| rke2 agent supervisor front on 9345 (§3.6) | proven | `service.nix:533`; `rke2-hostile` K27, K42; `rke2-join` | |
| Drop `after = ["ifstate.service"]` on HAProxy (§3.6 first draft, §5, §8 step 4 file list) | dropped | `service.nix:1289` keeps it; design §3.6 amended in round 67 (D76) | orders only, requires nothing |
| Derived ports 7442+id, +1000 stay; `tls-san` keeps the name (§3.6) | built | `service.nix`; nix-unit `test_haproxyPortDerivation` | |

### §3.7 L6: state beacon and init decider

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| State beacon socket + service on every member (`data`/`joined`/`empty`) (§3.7) | proven | `nixos.nix:27-75` `mkStateBeacon`; `<distro>-decider` "every member's beacon answers data, a stopped server too"; hostile K28 | sandbox: `ProtectSystem=strict`, `NoNewPrivileges`; test knob `STATE_DATA_DIR` |
| Decider script (rejoin mark, drop-in first, etcd dir, found mark, ask every member) (§3.7) | proven (k3s); built (rke2, see note) | `nixos.nix:110-205` `mkInitGuard`; `<distro>-decider` six phases | `PEERS` = every other member |
| Drop-in name `90-rejoin.yaml` (§3.7) | dropped | `service.nix:1326`: `90-rejoin-<instance>.yaml` | namespaced (hard rule 5) |
| Decider never removes the drop-in (§3.7) | built | `nixos.nix:167` | "remove the drop-in when the etcd dir exists" was refuted (probe P4 line 55) |
| "The guard may let a rejoining server start once" (§3.7 draft) | refuted | probe P4 line 54 | |
| "Node-password secret needs its own delete" (§7 Rejoin row) | refuted | probe P4 line 53 | §7 row "next start: drop-in removed" is stale too |
| `services.k3s.clusterInit = false`, `cluster-init: true` in config (§3.7) | proven | `services/k3s/default.nix:113`; nix-unit `test_clusterInitInConfigOnly`; every k3s suite | |
| Guard's port probing and `INIT_GUARD_PORT` deleted (§5) | built | absent from `nixos.nix` | |
| Wiped init server refuses, then rejoins after `kubectl delete node` + marker (§3.7, §7) | proven (k3s); built (rke2, see note) | `<distro>-decider` "a wiped init server refuses, then rejoins once its node is deleted" | |
| What stays: PKI seeding, bootstrap-apply, clustermesh-secrets units (§3.7) | built | `nixos.nix`, `bootstrap.nix` | |

### §3.8 L7: tokens

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Format `K10<pin>::server|node:<64 hex>` (§3.8) | proven | `vars.nix:31-42`; hostile K34; nix-unit `test_tokensCarryCaPin` | |
| Pin = hash of the `server-ca.crt` file (§3.8 draft, K-A6) | refuted | probe P5 line 48 | pin is the root's DER hash, `ca-hash` (`vars.nix:173`) |
| `ca-hash` kept in the PKI generator, comment fixed (§3.8, §5) | built | `vars.nix:86-87,111` | |
| Wrong pin fails closed (§3.8) | built | upstream behaviour; `k3s-probe-net` run 3 (throwaway) | no landed suite boots a wrong pin; rke2 NOT-RUN |
| T4 token stamp (§3.8) | proven | `nixos.nix:214` `mkTokenStamp`; `service.nix:1348`; `<distro>-single` | stamp file is `token-stamp-<i>` (design text said `.token-stamp-<i>`) |

### §3.9 Option surface

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Remove `network.ipv4`, `network.ipv6` (§3.9) | built | `node-interface.nix` has neither | manual mode gone (D76) |
| `network.fabric` required submodule `{service, instance}` (§3.9) | built | `cluster-interface.nix:18` | |
| `domain` typed `nullOr strMatching` (§3.9) | built | `cluster-interface.nix:7-9` | |
| `network.{pod,service}CIDRv{4,6}` typed CIDR (§3.9) | built | `cluster-interface.nix:51-77` | |
| rke2 `profile` `nullOr (enum ["cis"])`, in parity (§3.9) | proven | `services/rke2/default.nix:15-31`; `rke2-cis`; nix-unit `test_profileEnum` | |
| `outsideIngress.policy` (§3.9) | built | `cluster-interface.nix:432` | |
| `nodePorts.allowedSources`, `nodePorts.admission` (§3.9) | built | `cluster-interface.nix:452,471` | |
| `podSecurity.enforce` enum, default `baseline` (§3.9) | proven | `cluster-interface.nix:487`; hostile K50–K53 | |
| `firewall.kubeletFromPods` (§3.9) | built | `cluster-interface.nix:522` | |
| `audit.enable` default true (§3.9) | proven | `cluster-interface.nix:506`; hostile K54 | |
| `clusterInit` kept, new meaning (§3.9) | built | `node-interface.nix:7` | |
| `configOverrides` refusal list extended (§3.9) | built | `assertions.nix:284-330` | |
| Parity over `nodePorts`, `outsideIngress`, `firewall`, `audit`, `podSecurity`, distro options (§3.9, K-A8) | built | `assertions.nix:126-145,257`; `service.nix:1031` | |

### §3.10 Eval assertions

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `network.fabric` set; every member has a `node_transport` export, unconditional (§3.10) | built | `assertions.nix:225` | "bgp needs fabric" assertion and manual branches deleted |
| Every `nodePorts.allowedSources` entry parses as a CIDR (§3.10) | built | option type `ip.types.cidr` | by type, not by assertion |
| `cilium.helmValues` may not turn off `bpf-lb-source-range-all-types` (§3.10) | built | `cilium.nix:109-110` | |
| Same for `nodePort.addresses` (§3.10) | built | `cilium.nix:112-113` | |
| Same for `bpf.hostLegacyRouting`, `extraConfig."bpf-lb-external-clusterip"`, `hostFirewall` (§3.10) | built (other mechanism) | not in `contradictions`; none of the three is in `bundle.nix` `knownProfilePaths`, so any such helm value throws as unsupported | no named test for these three keys |
| `configOverrides` may not set `pod-security-admission-config-file`, `profile`, owned `kube-apiserver-arg` prefixes (§3.10) | built | `assertions.nix:305-328` | also `audit-policy-file` |
| k3s: merge `kube-apiserver-arg`, owned first (§3.10) | built | `service.nix:876-877` | |
| Bundle check: clustermesh-apiserver Service type LoadBalancer on every method (§3.10) | built | `bundle.nix:423,547` | |
| rke2 `profile` equal on every member (§3.10) | built | parity via `distro.extraOptions` (`service.nix:1031`) | |
| Keep: one `clusterInit`, instance-name regex, CIDR rules (§3.10) | built | `assertions.nix:161` | |

### §3.11 L8: Pod Security and audit

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Admission configuration file, real file mode 0644 (§3.11) | proven | `service.nix:767-790,1153`; hostile K50–K53 | |
| k3s `kube-apiserver-arg admission-control-config-file` (§3.11) | proven | `services/k3s/default.nix:60-61`; `k3s-hostile` | |
| rke2 `pod-security-admission-config-file` (§3.11) | proven | `services/rke2/default.nix:79`; `rke2-hostile` | |
| `kube-system` exempt; namespace label opts out (§3.11) | proven | hostile K52, K53 | |
| Audit log, metadata level, rotated (§4 i, step 9) | proven | `service.nix:798-855`; k3s flags `default.nix:63-69`; hostile K54 | |

### §3.12 Contracts with the other areas

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Every member sets `clan.networkFacts.forwardLinks = ["cilium*" "lxc*"]` (§3.12) | built | `service.nix:970`; nix-unit `test_forwardLinksFact` | `k3s-clat` is the VM proof (gateway area) |
| nft table reads `clan.networkFacts.fabricInside` (§3.12) | built | `service.nix:1205` | `router-kube` (gateway area) |
| Open: `fabricInside` zone host vs the policy (§3.12) | built (decided) | SPEC.md D79, round 73; `router-kube` "H21"; nix-unit `test_serviceSourcesFabricOrigin` | README path chosen: a zone with `fabric = true` reaches labelled pods only; its networks are allowed Service sources via `fabric_origin` |
| Kube suites drop `netif-guard.service` assertions (§3.12) | built | no match in `lib/kube-cluster/tests/vm/` | |
| Kube IPv6 fixtures set `ra = true` where an RA gives the default route (§3.12) | built (not verified per fixture) | `ra = true` appears in netif and gateway fixtures only | no kube fixture under `lib/kube-cluster/tests/vm/` sets it; suites pass per SPEC |
| Kube keeps `rp_filter = 2` and `extraReversePathFilterRules` (§3.12) | built | `service.nix:1143,1220` | |
| Rule: a hostile verdict needs a positive control (§3.12) | built | `control(...)` gates in `hostile.nix` | K08 control: K13m/K13p |

### §4 and §5 Ideas, deletions, test rewrites

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| (a) default-deny node firewall (§4) | proven | see L0, L1 | |
| (b) NodePort / LB by source, no new component (§4) | proven | see L3 | |
| (c) fronts off the network (§4) | proven | see L5 | |
| (d) beacon + decider (§4) | proven (k3s) | see L6 | |
| (e) tokens with CA pin (§4) | proven | see L7 | |
| (f) delete manual-address mode (§4, §5) | built | D76; no `fabric == null` branch | |
| (g) Pod Security; rke2 `cis` typed with a suite (§4) | proven | hostile K50–K53; `rke2-cis` | |
| (h) typed options (§4) | built | §3.9 rows | |
| (i) etcd 2381 dropped, kubelet servers only, audit (§4) | proven | hostile K24, K42, K54 | |
| (j) keep HAProxy, on loopback (§4) | proven | see L5 | |
| Own idea: deploy order rule in the runbook (§4, T5) | planned | not found in READMEs or `documentation/` | doc only |
| NodePort tcx guard (custom eBPF), probe P3 (§5, §9) | dropped | owner decision O3 | |
| README quick start on a one-machine fabric + README-evaluates test (§5, step 3) | built | `services/<distro>/tests/readme-inventory.nix`; nix-unit `test_readmeQuickStart` | |
| nix-unit on matrix rows instead of nft text (§5) | built | `test_firewallMatrixRows`, `test_firewallBySource` | |
| nix-unit on HAProxy loopback binds and `source` (§5) | built | `test_haproxyConfigRender`, `test_haproxyStatsLoopbackVerifyhost` | |
| nix-unit on token regex and `clusterInit` false (§5) | built | `test_tokensCarryCaPin`, `test_clusterInitInConfigOnly` | |
| Bundle/mesh tests expect type LoadBalancer (§5) | built | `bundle.nix:423`; mesh exposure tests | |
| `ha.nix` init-guard phases become real phases (§5) | proven | `<distro>-decider` | port 2399 stopgap is gone |
| `single.nix` deny-list of closed ports becomes allow-list scans (§5) | planned (partly) | `single.nix:379` still loops a fixed port list; full scans live in `hostile.nix` | |
| Suites stop creating NodePort Services, or label the namespace (§5) | built | gateway D69 phases label `clan.lol/service-sources=any`; `<distro>-data-plane` uses ranges and labels | |
| `test_manualClusterBgpRequiresFabric` deleted (§5) | built | absent | |

### §6 Hostile verdicts

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| K05d, K06d, K05o, K08, K10n, K11f, K13, K13m, K13p, K17, K18, K20, K21, K27, K34, K41, K42, K50–K53 (§6 first table) | proven | `lib/kube-cluster/tests/vm/hostile.nix`; `k3s-hostile`, `rke2-hostile` | |
| Added beyond the design: K05v, K11u, K17m, K43, K44, K40a, K54 (§8 notes) | proven | `hostile.nix` | K43/K44/K40a come from the fabric design |
| K11o (both opt-ins together) (§6 to add) | proven | `hostile.nix:579-604,746-752` | a control, not a verdict |
| K13a (`nodePorts.allowedSources` with a real outside source) (§6 to add) | proven | `hostile.nix:604` "K11o/K13a" | a control |
| K13u (UDP Service front) (§6 to add) | planned | none | |
| K13x (IPv6 extension headers to a NodePort) (§6 to add) | planned | none | |
| K28 (pod and mallory do not reach the beacon) (§6 to add) | proven | `hostile.nix:913-930` | |
| K28a (compromised agent and the beacon) (§6 to add) | proven | `hostile.nix:925,933` | as built: an agent does not reach a server's beacon at all |
| K29 (`server-bootstrap` without / with a wrong token) (§6 to add) | planned | none | k3s serves the supervisor on 6443; the token is the only guard |
| K35 (compromised agent: etcd ports, API with kubelet cert) (§6 to add) | planned | none | |
| K36 (join as a server with the agent token) (§6 to add) | planned | none | |
| K40 as drafted (outsider full TCP scan + UDP probes of the underlay after all changes) (§6 to add) | planned | none under that meaning | the id K40 in `hostile.nix` is the fabric verdict "client leaf does not reach a pod through the kube spine". K01/K02 cover the TCP part |

### §7 Failure modes

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Init server lost (powered off), others keep serving (§7) | planned (as a failover phase) | `<distro>-ha` crashes beta only | alpha is crashed only inside the decider wipe phase |
| Init server back with its data (§7) | proven | `<distro>-decider` "back to normal, the server with data starts" | |
| Init server back without data: refuses (§7) | proven (k3s) | `<distro>-decider` wipe phase | |
| Rejoin (§7) | proven (k3s) | `<distro>-decider` wipe phase | only `kubectl delete node` + marker; drop-in stays |
| Init server without data, peers' services stopped (K-A3) (§7) | proven (k3s) | `<distro>-decider` "a member remembers the cluster ... (a peer's server stopped)" | |
| First install, all members empty: founds (§7) | proven (k3s) | `<distro>-decider` "every member says empty, it founds"; every suite's boot | |
| First install, a peer silent: waits, refuses, names the marker (§7) | proven (k3s) | `<distro>-decider` "silent members ..."; "the found marker allows one start" | |
| Cold boot of all nodes (§7) | planned | none | T2 |
| One-server cluster, disk lost, agents alive: refuses (§7) | built | decider asks agents (`joined`); nix-unit `test_initDeciderLogic` | no VM phase with a one-server cluster |
| Token var regenerated without rotation (§7) | proven | `<distro>-single` | |
| Token with a pin that does not match (§7) | built | probe only (`k3s-probe-net` run 3) | |
| Agent token changed (§7) | planned | doc only; not found | |
| Partial deploy, member added / removed (§7) | planned | doc only; not found. No nix-unit named for "member set per node" beyond `test_firewallBySource` | |
| HAProxy down on a node (`systemctl kill haproxy` phase in `<distro>-join`) (§7) | planned | none | |
| A server's API down: failover (§7) | proven | `<distro>-ha` "survivors mark it DOWN and keep serving" | |
| Cilium agent restart window (§7) | built | L1 + L2 both present | observed in probe only |
| Admission policy cannot be evaluated (§7) | built | `failurePolicy: Fail` | no phase |
| Policy objects deleted by a cluster admin (§7) | planned | doc only; not found | bundle re-applies on change (`<distro>-single` "a changed bundle is re-applied") |

### §8 Implementation steps

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Step 1: hostile suites and the minimal prototype (§8) | proven | PR #46, D74; `<distro>-hostile`; nix-unit `test_packageOverrideIsRuntime` | |
| Step 2: probes; facts recorded in `upstream-facts.md`; probe suites not landed (§8) | built | `documentation/docs/reference/upstream-facts.md` "Probe round of 2026-11-27"; no `probe-*.nix` under kube | |
| Step 3: delete manual mode, type the options, README test (§8) | built | PR #50, D76 | |
| Step 4: HAProxy on loopback, firewall matrix, rke2 agent front on 9345 (§8) | proven | PR #50, D76; hostile K20, K21, K27, K41, K42 | |
| Step 5: state beacon and decider (§8) | proven (k3s); built (rke2, see note) | PR #52, D78; `<distro>-decider`; hostile K28, K28a | the `-join` phase of §7 (HAProxy kill) did not land |
| Step 6: tokens with CA pin, token stamp (§8) | proven | PR #52, D78; hostile K34; `<distro>-single` | |
| Step 7: outside-to-pods policy (§8) | proven | PR #52, D78; hostile K05d, K06d, K05v, K11f | |
| Step 8: Service fronts by source (§8) | proven | PR #52, D78/D79; hostile K08, K10n, K13, K17, K18, K11u | K13u, K13x of the step's proof list did not land |
| Step 9: Pod Security, audit, `rke2-cis` (§8) | proven | PR #52, D78; hostile K50–K54; `rke2-cis` (`join.nix` with `profile = "cis"`) | |
| Step 9 open item: ClusterMesh under the CIS profile (§8) | built | `bundle.nix:615-630` CNP `clan-clustermesh-apiserver` (D79); nix-unit `test_cisMeshPolicy` | never booted: no suite runs a mesh between rke2 CIS clusters |

### §9 Probes, side findings, open risks; owner decisions

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| P1 nft bypass on a Cilium device (§9) | proven | probe; hostile K05d | fact in `upstream-facts.md` |
| P2 clusterwide policy (§9) | proven | hostile K05d, K06d, K11f | |
| P3 tcx guard (§9) | dropped | O3 | |
| P4 rejoin behaviour (§9) | proven | `<distro>-decider`; facts recorded | two draft rules refuted (lines 54, 55) |
| P5 tokens (§9) | proven | hostile K34 | wrong pin on rke2: NOT-RUN |
| P6 4240 members only, 10250 servers only (§9) | proven | hostile K41, K42 | |
| P7 host-network pods read `/etc/hosts` (§9) | proven | every suite runs Cilium through the loopback front | |
| O2 a fabric member outside the cluster is outside (§2, §3.4) | proven | hostile K11f | |
| O3 no custom eBPF; Service fronts by contract (§3.5) | proven | see L3 | |
| O4 Pod Security `baseline`, warn `restricted` (§3.11) | proven | hostile K50–K53 | |
| O10 / H22 keep LoadBalancer + ranges on node-port exposure (§9 open risks) | proven | `<distro>-clustermesh-nodeport` | plain NodePort behind mTLS rejected |
| Side finding: rke2 ignores `cluster-init` and `disable-helm-controller` (§9) | planned (not fixed) | `service.nix:843,846` still renders both for both distros | helm-controller runs on rke2 |
| Side finding: k3s ignores `disable-apiserver-lb` (§9) | planned (not fixed) | `services/k3s/default.nix:73,81` still renders it | |
| Open risk: README table of day-2 switches (§9) | built | `services/k3s/README.md:143-150` (same in rke2) | |
| Open risk: spines can forge member sources; state it in SPEC §6.12 (§9) | built (doc) | SPEC.md §6.12 | lead to keep this line in the contract |
| Open risk: k3s serves the supervisor on 6443, token is the only guard (K29) (§9) | planned | no verdict | no design change intended |
| `rke2-probe-net` phase-by-phase probe (§9) | dropped | throwaway; end state via `rke2-hostile` | |
| `router-kube` with the policy and `fabricInside` together (probes §4) | proven | `router-kube` "H21" (round 73) | |

### Not built

- T1 for the init server: no failover phase crashes the init server (`<distro>-ha` crashes beta).
- T2 / §7 cold boot of all nodes: no "crash all, start all" phase.
- T3: HAProxy starting without the fabric is built, with no suite assertion.
- §7 HAProxy down on a node: the `systemctl kill haproxy` phase in `<distro>-join` did not land.
- §7 one-server cluster with agents, disk lost: logic and nix-unit only, no VM phase.
- K13u: UDP (and SCTP) Service fronts by source. No verdict.
- K13x: IPv6 extension headers before L4 to a NodePort. No verdict.
- K29: `server-bootstrap` on 6443 without or with a wrong token. No verdict.
- K35: compromised agent to etcd and to the API with the kubelet certificate. No verdict.
- K36: join as a server with the agent token. No verdict.
- K40 as drafted: outsider UDP probes (WireGuard range, 4789, 8472) of the underlay. No verdict (the id K40 is reused for a fabric verdict).
- S6 with ETP Local: seen only in the throwaway probe; no landed phase names it.
- A wrong CA pin: no landed suite boots one (k3s seen in a throwaway probe, rke2 NOT-RUN).
- `rke2-decider`: suite exists; design and `upstream-facts.md` still say rke2 NOT-RUN. Confirm the run.
- ClusterMesh between rke2 clusters under `profile = "cis"`: policy rendered (D79), never booted.
- `firewall.kubeletFromPods = true`, `outsideIngress.policy = false`, `nodePorts.admission = false`, namespace `clan.lol/service-sources=any` as a hostile verdict: eval-only, no VM phase of their own.
- `single.nix` still has a fixed list of closed ports (design: allow-list scans).
- Contradiction guards for `bpf.hostLegacyRouting`, `bpf-lb-external-clusterip`, `hostFirewall`: refused only as "unsupported helm value", no named assertion or test.
- Side findings not fixed: rke2 still gets `cluster-init` and `disable-helm-controller` (helm-controller runs on rke2); k3s still gets `disable-apiserver-lb`.
- Runbook/doc lines not written: deploy existing members before a new member (T5); deploy all members after a removal; a later member is not in the ranges of existing Services (re-apply them); agent token change; policy objects deleted by an admin.

### Doc drift facts

- **schemaVersion:** every export and fact schema is `1`. `kube_cluster` export: `lib/kube-cluster/service.nix:429` (`schemaVersion = 1;`), type in `lib/kube-cluster/kube-cluster-interface.nix:17`. `node_transport`: only 1 is accepted (`lib/kube-cluster/transport.nix:44`). `clan.networkFacts`: `lib/kube-cluster/network-facts.nix:99`. The only `schemaVersion = 2` in the tree is a negative test fixture (`lib/kube-cluster/tests/eval-tests.nix:3044`). Any doc that says 2 is wrong.
- **Names:** the export is `kube_cluster` (76 matches in `lib/` and `services/`), the lib is `lib/kube-cluster/`. `rancher_cluster` survives only in one comment as the old name (`kube-cluster-interface.nix:2`). The clan vars generators keep the `rancher-` prefix on purpose: `rancher-pki-<i>`, `rancher-server-token-<i>`/`rancher-agent-token-<i>` (`rancher-${role}-token-…`), `rancher-haproxy-<i>`, `rancher-clustermesh-<i>`, `rancher-clustermesh-ca-<group>`, `rancher-admin-kubeconfig-<i>` (`lib/kube-cluster/vars.nix:19,31,92,218,287,351,420`). Docs must not rename those.
- **`nodePorts.allowedSources`:** it governs every Service front, LoadBalancer addresses and NodePorts alike. It is one part of the allowed set of the admission policy `clan-service-sources`: `allowed = defaults ++ fabricOrigins ++ settings.nodePorts.allowedSources` (`lib/kube-cluster/service.nix:659-685`, the line itself is `:683`). The validating policy checks `loadBalancerSourceRanges` of LoadBalancer Services against it (`lib/kube-cluster/bundle.nix:750-770`); type NodePort is refused outright (`bundle.nix:757`), and Cilium enforces the ranges on the LoadBalancer address and on the Service's NodePort (`cilium.nix:169`). It is never a default: a Service without ranges gets members and pods only (D79). Option: `lib/kube-cluster/cluster-interface.nix:452`.
- **Other drift seen:** `lib/kube-cluster/README.md:82` documents `render.mkInputRules`, which is deleted (the functions are `firewallMatrix` / `renderFirewallMatrix`). `specs/design-kube.md` §2 S13 and `upstream-facts.md` say "rke2-decider: NOT-RUN" while SPEC.md D78 cites `<distro>-decider` as proof. Design §3.8 names the stamp `.token-stamp-<i>`; the code writes `token-stamp-<i>`. Design §7 "Rejoin" says the drop-in is removed at the next start and the node-password secret is deleted by hand; the code never removes the drop-in and only `kubectl delete node` is needed.

## Gateway (design-gateway.md)

Checked against the code at `07b4427` (`lib/gateway/`, `services/nat-gateway/`,
`services/router/`, `services/remote-builder/`, their suites and nix-unit
tests). Status words: `built`, `proven`, `planned`, `dropped`, `refuted`.
A `proven` row names the suite and the verdict or marker that is in the
suite's script today. The last full run is the one of PR #52 (session
note: 54 PASS, 3 CACHED, 0 FAIL; which three were cached is not recorded
in the repo).

### §0 The design in one page

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| 1 Jool stays in a namespace behind a veth (§0.1, §4b) | proven | `lib/gateway/nat64.nix`, `clat.nix`; `nat-gateway` `NAT_GATEWAY_BASIC_OK` | G2 kept |
| 2 Policy before translation (§0.2, §3.3) | proven | `nat64.nix` chains `to_translator`, `from_translator`; `nat-gateway-hostile` N05, N07, N12, N13 | G27 |
| 3 Default-deny guard in each namespace (§0.3, §3.4) | proven | `guard.nix`, `nat64.nix`, `clat.nix`; `nat-gateway` `NAT_GATEWAY_GUARD_RESTARTS_OK`; hostile N10, C06, N17 | G26 |
| 4 Namespace forwards nothing; `unreachable` routes; no IPv4 default in CLAT netns (§0.4) | proven | unit scripts `sysctl -w …forwarding=0`; IfState routes; `nat-gateway` (forwarding 0 asserted), hostile N06, N11 | |
| 5 Table `inet clat`; CLAT host forwards IPv6 for its CLAT only, O7 (§0.5, §3.5) | proven | `clat.nix`; `nat-gateway-hostile` C01, C02/C03/C07, C08; `k3s-clat` subtest "O7 on a kube node" | G28 |
| 6 Health check checks the guard (§0.6, §3.7) | proven | `nat64-health.py` `guard()`; hostile N11 (6 verdicts) | |
| 7 Router: one value renders both firewalls; `zones.<name>.fabric` (§0.7) | proven | `router.nix` `offered`; `hostile-router` R17; `router-kube` `ROUTER_KUBE_DENY_OK` | G29, G32 |
| 8 Prefix hook validated and sandboxed; boot grace by empty file (§0.8) | proven | `router-prefix.py`, `router.nix`; `hostile-router` R18, R23, R24 | G30, G31. The design text says NOT-RUN; the suite phases exist now |
| 9 remote-builder: a build sshd of its own (§0.9) | planned | not in `services/remote-builder/default.nix` | owner-gated O8 |
| 10 pool4 bound asserted at eval; Jool timeouts pinned (§0.10) | built | `nat64.nix` `overBound` assertion, four `global update` lines; nix-unit `test_limitBound`, `test_joolGlobals` | "fail fast on full pool4": refuted (P3) |

### §2 Invariants

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| I1 only declared, translatable, public-embedded IPv6 enters the translator | proven | `nat64.nix` `to_translator`; `nat-gateway` basic phase; hostile N05, N07, N12, N13, N15 | |
| I2 one crossing of `jool0`/`jool1` per direction | proven | hostile N06 (4), N07 (2), N10, N11 | |
| I3 namespace kernel never answers, forwards, delivers | proven | guard `leftover` chain, forwarding 0; hostile N10, N11 | |
| I4 only pool4-source IPv4 and pool6-source IPv6 leave the namespace | proven | guard `leaving` chain; hostile N17; `nat-gateway` `guard_quiet` | accept for Jool's own ICMP errors is unproven (R11) |
| I5 translator is no way into the gateway | proven | `nat64.nix` `input` chain (`nat64-host`, `nat64-host6`); `nat-gateway` basic phase; hostile N05 | |
| I6 translated IPv4 leaves by an uplink only, masqueraded | built | `from_translator` `nat64-not-uplink`, `postrouting` `nat64-masquerade`; nix-unit `test_table` | no hostile verdict of its own |
| I7 one /64 cannot exhaust pool4, eval assertion | built | `nat64.nix` assertion (`overBound`); nix-unit `test_limitBound`, `test_trustedBound` | |
| I8 full pool4 never withdraws the beacon, never loops | proven | hostile N16 (`FINDING P3`); `nat-gateway` `NAT_GATEWAY_POOL4_OK` | |
| I9 beacon only while rounds are good and the guard is loaded | proven | `nat64-health.py`; hostile N11 | |
| I10 no gap across nftables restart, IfState apply, Jool restart | proven | `nat-gateway` `NAT_GATEWAY_GUARD_RESTARTS_OK`, `NAT_GATEWAY_IFSTATE_OK` | |
| I11 only gateway /96 with public embedded IPv4 reaches the CLAT | proven | `clat.nix` `to_clat`; hostile N06, C01 | ICMPv6 errors from any source are let in (design change) |
| I12 one crossing of `clat0`/`clat1` per direction | proven | hostile N06, C06 | |
| I13 nothing unsolicited arrives as IPv4 from `clat0` | proven | `clat.nix` `input` `clat-unsolicited`; hostile C02/C03/C07 | not 0 on a kube node (R12) |
| I14 CLAT `pool6` is always an inventory gateway; only `clat-follow` moves it | proven | `clat-follow.py`; hostile C04; `nat-gateway` `NAT_GATEWAY_FOREIGN_PREFIX_OK` (C05) | |
| I28 CLAT namespace kernel never answers, forwards, delivers | proven | CLAT guard, forwarding 0; hostile C06, N06 | |
| I29 (O7) CLAT host forwards IPv6 for the CLAT and forward links only | proven | `clat.nix` `clat-forward`, fact `forwardLinks`; hostile C08 (2 verdicts + INFO negative proof); `k3s-clat` | |
| I15 follower move rule (unchanged) | proven | `checks.clat-follow`; `nat-gateway-failover`, `-withdraw`, `-loss` | suite split in round 72 |
| I16 WAN input: fixed list, `wanPorts` connect | proven | `router.nix` input chain; `hostile-router` R17, R19, R20 | |
| I17 WAN to LAN: established and `expose` only | proven | `hostile-router` "wan: the LAN behind the router" (R01 to R08) | unchanged by the design |
| I18 zone to zone default deny; zone to fabric only with `fabric = true` | proven | `router` subtest G11; `router-kube` `ROUTER_KUBE_DENY_OK`, `ROUTER_KUBE_H21_OK` | |
| I19 both firewalls from the same data | built | `router.nix` `offered`; nix-unit `test_bothFirewallsAgree`, `test_wanPortsBothFirewalls`; VM: R17 | |
| I20 delegated set: global unicast /32 to /64, not own, at most 8 | proven | `router-prefix.py` `delegated()`; `hostile-router` R18 | test writes the PD file; no rogue DHCPv6 server fixture |
| I21 hook restart in the boot window never retires the prefix | proven | `router-prefix.py` `BOOT_WINDOW = 120`; `hostile-router` R23 | |
| I22 `ifstate.service` after `nftables.service` | proven | `nat64.nix`, `clat.nix`, `router.nix` `ifstate.after`; nix-unit `ifstateAfter`; `hostile-router` "probe P5" | |
| I23 a router has one zone or more | built | `services/router/default.nix` assertion; nix-unit `test_noZones` | |
| I24 service changes nothing of the machine's sshd | planned | code still sets `services.openssh`, `nix.sshServe` | O8 |
| I25 build port: keys only, `nix-ssh` only, `nix-daemon --stdio` only | planned | | O8 |
| I26 one build host key per server | planned | generator is still `<instance>-host-key` | O8 |
| I27 client alias `<instance>-<server>`, no bare `Host <machine>` | planned | code still writes `Host ${server.name}` | O8 |

### §3.1 to §3.2 Facts and namespace layout

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Jool hook at prerouting -75; guard at priority 0 / postrouting (§3.1) | proven | `nat64.nix` guard text; `nat-gateway` `FINDING P6` | |
| `pool6` `unreachable` route in netns `nat64` (§3.2) | proven | `nat64.nix` IfState routes; `NAT_GATEWAY_IFSTATE_OK`; nix-unit `test_gatewayRenders` | |
| CLAT address `/128` `unreachable` route in netns `clat` (§3.2) | proven | `clat.nix`; same marker | |
| IPv4 default route removed from netns `clat` (§3.2, §3.5) | proven | `clat.nix` (namespace routes hold `::/0` and the unreachable only); `nat-gateway` CLAT phases | the host's `0.0.0.0/0 via 192.0.0.2` stays, as designed |
| forwarding 0 in both namespaces (§3.2) | proven | unit scripts; `nat-gateway` asserts both sysctls | |
| Three layers, each alone ends a packet (§3.2) | proven | hostile N06 (4 verdicts), N07, N11 | |
| Namespace loopback without IPv4: not taken over (§3.2) | dropped | design §3.2, §5 | refused by `nat64-private` and the guard instead |

### §3.3 Host table `inet nat64`

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `lib/gateway/private.nix` (`private`, `embedded`, `private6`, `sets`) | built | file exists; nix-unit `test_embedded` | |
| Sets `trusted`, `default`, `custom`, `private4`, `private6`, meters | built | `nat64.nix`; nix-unit `test_table`, `test_meterPer64` | |
| Chain `forward` jumps `to_translator` / `from_translator` | built | `nat64.nix` | |
| `nat64-unsolicited4` | proven | hostile N14 (counter 0, conntrack refuses first) | |
| `nat64-not-pool6` | built | `nat64.nix` | no verdict names it |
| related ICMPv6 errors accept, `nat64-undeclared` drop (two rules) | proven | `nat-gateway` basic phase, negative proof; hostile N13 | |
| `nat64-protocol` (reject admin-prohibited) | proven | hostile N07 | |
| `nat64-icmp-type` | proven | hostile N12 | |
| `nat64-private` before translation | proven | `nat-gateway` (twelve embeddings, curl code 7); hostile N05, N09, N15; `k3s-clat` `CLAT_PRIVATE_REFUSED_OK` | |
| Meters in `to_translator`, without `oifname` | proven | `nat-gateway` `NAT_GATEWAY_LIMITS_OK`; nix-unit `test_instanceLimits`, `test_clientOverride` | |
| `nat64-return-undeclared` | proven | `nat-gateway` "G2 negative proof" (two stages) | |
| `nat64-jool-error` | built | `nat64.nix` | never moved in a run (R11) |
| `nat64-return-source`, `nat64-pool4-source`, `nat64-not-uplink` | built | `nat64.nix` | no verdict names them |
| `nat64-private-post` stays 0 | proven | `nat-gateway` basic phase; hostile N05 | |
| `input`: `beacon-undeclared` | built | `nat64.nix` (on `fd64::1:5364` since G33) | text differs from the design (beacon moved) |
| `input`: established IPv6 only, ND, `nat64-host`, `nat64-host6` | proven | `nat-gateway` (public IPv4 hits `nat64-host`); hostile N05 | |
| `postrouting` `nat64-masquerade` | proven | `nat-gateway`; `nat-gateway-kube` `NAT_GATEWAY_KUBE_SHARED_IPV4_OK` | |
| Documentation ranges are not in `private` | built | `private.nix` | |
| nix-unit `embedded` cases (§3.3 notes) | built | `test_embedded` | was NOT-RUN in the design |

### §3.4 Namespace guard (gateway) and the Jool unit

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `lib/gateway/guard.nix` with build-time `nft --check` | built | `guard.nix` | |
| `names.guard = "guard"` | built | `names.nix` | |
| Chains `leftover`, `leaving`; `guard-noise-in/out`; counters | proven | `nat64.nix`; nix-unit `test_guardText`; `nat-gateway` `guard_quiet`, `FINDING P6` | |
| Suite asserts `guard-leftover == 0 and guard-leaving == 0` | proven | `nat-gateway` (`guard_quiet`); hostile N17 | |
| Kube node amendment: log what the guard stops, assert none is CLAT traffic | proven | `lib/gateway/tests/vm/kube-clat.nix` (`FINDING guard-leaving`); `k3s-clat`, `rke2-clat` | |
| Unit order: modprobe, guard, forwarding 0, port range, instance, pool4, globals | built | `nat64.nix` script; nix-unit `test_unitsRetry`, `test_pool4Reconciled` | |
| Four Jool `global update` lines | built | `nat64.nix`; nix-unit `test_joolGlobals` | |
| Same unit, not a second oneshot | built | `nat64.nix` | |
| Guard byte-equal across nftables restart, Jool restart, IfState apply; a flow goes on | proven | `nat-gateway` `NAT_GATEWAY_GUARD_RESTARTS_OK`, `NAT_GATEWAY_IFSTATE_OK` | |

### §3.5 Client table `inet clat`, CLAT guard, O7

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `names.clat.table = "clat"`; `networking.nftables.enable = true` | built | `names.nix`, `clat.nix` | |
| Set `gateways`; chains `forward`, `to_clat`, `from_clat`, `input` | built | `clat.nix`; nix-unit `test_clat` | |
| Forward chain stateless | built | `clat.nix` | |
| `clat-not-address`, `clat-spoof`, `clat-not-gateway`, `clat-host6` | built | `clat.nix` | read as 0 in `FINDING O7`; no attack names them |
| `clat-foreign-source` | proven | hostile N06 | |
| `clat-private-source` | proven | hostile C01 | |
| `clat-unsolicited` | proven | hostile C02/C03/C07 | on a kube node not 0 and not asserted 0 (R12) |
| ICMPv6 errors from any source reach the CLAT | proven (partly) | `clat.nix`; `k3s-clat` `CLAT_PRIVATE_REFUSED_OK` (gateway's refusal reaches a pod) | "packet too big" from a router on the path: no suite |
| `clat-forward` default deny (O7) | proven | hostile C08; `k3s-clat` "O7 on a kube node" (`clat-forward` 0) | |
| Fact `clan.networkFacts.forwardLinks` | built | `lib/kube-cluster/network-facts.nix`; nix-unit `test_forwardLinks` | cross-area |
| Setter: k3s, rke2 `["cilium*" "lxc*"]` | built | `lib/kube-cluster/service.nix`; `test_forwardLinksFact` (k3s, rke2) | |
| Setter: routed-fabric, its links | built | `services/routed-fabric/default.nix` (`forwardLinks = linkNames`); routed-fabric eval tests | |
| Setter: router, zone links and WAN | built | `router.nix`; router `test_forwardLinks` | |
| Option `clanServices.gateway.clat.forwardLinks` | built | `clat.nix`; nix-unit `test_forwardLinks` | Docker or Tailscale on a CLAT host: no suite (R10) |
| CLAT guard (no `pool6` named) loaded first in `clat` unit | proven | `clat.nix`; hostile C06; `nat-gateway` | |

### §3.6 Units and ordering

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `ifstate.after = ["nftables.service"]` on gateway, client, router | proven | three modules; nix-unit `ifstateAfter`; `hostile-router` P5 | |
| `nat64-jool`, `clat`: `After=` and `PartOf=ifstate`, no `Wants`, `Restart=on-failure` | built | `nat64.nix`, `clat.nix`; nix-unit `test_unitsRetry` (`joolStartsNoApply`) | round 73 removed `Wants` |
| `nat64-health` `After=`/`Wants=nat64-jool` | built | `nat64.nix` | |
| `nat64-beacon` `BindsTo=nat64-health` | proven | `nat64.nix`; `nat-gateway` subtest "health check fail-safe" | |
| `clat-follow` `Wants=clat`, never `Requires` | proven | `clat.nix`; `nat-gateway` `NAT_GATEWAY_CLAT_RETRY_OK` | |
| Hook tables `router_svc`, `router_src` by sandboxed `router-prefix.service` | proven | `router.nix`; `router` `ROUTER_HOOK_OK` | |
| Build sshd unit | planned | | O8 |

### §3.7 Health check

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `guard()` reads the table and both counters, every `POOL_EVERY` rounds | built | `nat64-health.py` | |
| A round is good only with the guard loaded | proven | hostile N11 | |
| Missing guard: journal line, `systemctl --no-block restart nat64-jool`, at most every 60 s | proven | `nat64-health.py` (`GUARD_RETRY = 60`); hostile N11 | |
| `health.json` gains `guard`, `guard_dropped` | proven | `nat64-health.py` `save()`; `nat-gateway` (`"guard": true`) | |
| Health config gains `guard`, `restart`; `nftables` in path | built | `nat64.nix`; nix-unit `test_healthSettings` | |
| Guard cannot load: beacon withdrawn after the `down` window; back after `up` rounds | proven | hostile N11 | |

### §3.8 Option surface, nat-gateway

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Eval assertion I7 | built | `nat64.nix`; `test_limitBound` | the failing case test exists now |
| `names.guard`, `names.clat.table` | built | `names.nix` | |
| `clat.forwardLinks` option | built | `clat.nix` | |
| Fact `forwardLinks` | built | `network-facts.nix` | |
| Remove CLAT namespace IPv4 default route | built | `clat.nix` | |
| Keep `allow`, `custom`, `limits`, `health.*` | built | `nat64.nix`, `services/nat-gateway/default.nix` | role option `address` is gone (G33) |
| Step 8: beacon at `pool6::192.0.0.170` | proven | `lib/gateway/beacon.nix`, `nat64.nix` chain `beacon` (DNAT to `fd64::1:5364`); nix-unit `test_beaconInPool6`; `nat-gateway-kube` `NAT_GATEWAY_KUBE_BEACON_OK` | G33. `net.ipv6.ip_nonlocal_bind = 1` is still set (the design said it would go) |

### §3.9 Router

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| (a) `offered`: one value for both firewalls | proven | `router.nix`; `test_bothFirewallsAgree`; `hostile-router` R17; `router-kube` "DHCPv4 and the zone's resolver answer through both firewalls" | G29 |
| (b) `zones.<name>.fabric`, default false | proven | `services/router/default.nix`, `router.nix`; `test_fabricDefaultOff`, `test_fabricZoneFact`; `router-kube` `ROUTER_KUBE_DENY_OK` | G32 |
| (b) remove `unzoned.zones` | built | gone from code | |
| (b) rename `unzoned.source` to `fabricSource` | dropped | SPEC.md round 73: `fabricSource` deleted | nothing is translated towards the fabric |
| (b) no translation towards Cilium's links | proven | `router.nix` (comment block, nothing translated); `router-kube` `ROUTER_KUBE_H21_OK` | round 73 widened it to every unzoned link via `fabric_origin` (D77) |
| (b) fact `fabricInside = zonesOf fabricZones` | built | `router.nix`; `test_fabricZoneFact` | D73 |
| (b) "translation stays towards other machines; H21 open there" | dropped | SPEC.md round 73 ("G32 closed"), D77, D79 | superseded: router exports `fabric_origin`; nix-unit `test_fabricOrigin` |
| (c) empty LAN: `zones != {}` assertion; rpfilter rule guarded | built | `services/router/default.nix` assertion; `router.nix` `extraReversePathFilterRules`; `test_noZones` | |
| (d) `servicePrefix` without an advertised zone (`hookWanted`) | built | `router.nix`; `test_serviceWithoutAdvertisedZone` | no VM phase |
| (e) ICMP type list; echo limit ahead of `established` | proven | `router.nix` input chain; `test_icmpAndRedirects`; `hostile-router` R19, R20; `router` `ROUTER_RA_OK` | |
| (e) draft: echo limit as `accept` behind `established` | refuted | probe file, `hostile-router` run 05 (R20 GAP, 200 of 200) | |
| (e) six redirect sysctls | proven | `lib/sysctl-baseline.nix` (netif N46), not `router.nix`; `hostile-router` R19 (second verdict) | moved to the shared baseline; forged redirect packets are not sent |
| (f1) hook validation, `own`, `MAX_PREFIXES = 8` | proven | `router-prefix.py`; `test_hook`; `hostile-router` R18 | G30 |
| (f2) boot grace: uptime 120 s, empty file = lost, recheck timer 125 s | proven | `router-prefix.py` `BOOT_WINDOW`; `router.nix` `router-prefix-recheck` timer; `test_hookRecheckTimer`; `hostile-router` R23, R24 | G31; netif N16 writes the empty file only after a delegation was seen in this boot (round 73) |
| (f3) hook sandbox | proven | `router.nix`, `sandbox.nix`; `test_hookSandboxed`; `hostile-router` R18 INFO line; `router` `ROUTER_HOOK_OK` | |

### §3.10 remote-builder

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Per-machine `remote-builder-sshd`, own config and host key | planned | | O8, owner-gated |
| Remove `services.openssh.*`, `nix.sshServe.*` from the server | planned | still in `services/remote-builder/default.nix` | |
| Options `port` (2222), `openFirewall`, `interfaces` | planned | | |
| `ciKey.enabled` default false | planned | check the current default in code before writing a contract | |
| Nix settings as `mkDefault` | planned | | |
| Client alias `<instance>-<server>`, `HostKeyAlias`, strict checking, no bare host block | planned | code writes `Host ${server.name}` | |
| Fixed generator `remote-builder-host-key` | planned | code: `${instanceName}-host-key` | |
| Suite `remote-builder` (B01 to B07) | planned | no VM suite for remote-builder | |

### §4 The ideas

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| (a) default-deny ruleset in the namespaces | proven | see §3.4 | |
| (b) keep namespace + veth; tayga is the named fallback | built | `checks.jool-available` exists (`flake-parts/spec-checks.nix`) | fallback not built, by design |
| (b) alternatives (host-namespace Jool, iptables mode, VRF, nft-native, eBPF) | dropped | design §4b | host-namespace Jool: `nat-gateway` "G2 negative proof" |
| (c) host filter set as one model | proven | see §3.3 | |
| (d) follower trust kept; host filters added | proven | hostile C04, C05 (`NAT_GATEWAY_FOREIGN_PREFIX_OK`) | |
| (d) beacon inside `pool6` | proven | see §3.8 | |
| (e) windows kept; guard in "healthy"; boot grace | proven | see §3.7, §3.9 f | pool4 wholeness is repaired at unit start, not part of a round (I9) |
| (e) withdraw on a full pool4 | dropped | design §4e; `specs/gateway.md` §17 G4 | |
| (f) router: all accepted | see §3.9 | | |
| (f) router links as `trustedInterfaces` | dropped | design §4f | two judges fail closed |
| (f) "forwarding gate" unit | dropped | design §4f; probe P5 | |
| (g) remote-builder redesign | planned | | O8 |
| (g) keep main sshd, read clan-core's host key | dropped | design §4g | |
| (h) keep meters; assert the bound; pin timeouts | built | see I7 | |
| (h) more pool4 addresses as the scale knob | dropped | design §4h; `specs/gateway.md` §17 G4 (one address) | "not built now" |
| (i) translate-or-drop as a namespace property | proven | guard `leaving`; hostile N17 | |
| (j) `from_translator`, `nat64-return-undeclared` | proven | `nat-gateway` negative proof | |
| (k) no IPv4 default route in the CLAT namespace | proven | see §3.2 | |
| (l) `ifstate` after `nftables` | proven | see I22 | |
| (m) forwarding 0 in both namespaces | proven | see §3.2 | |
| (n) O7 | proven | see I29 | |

### §5 Deleted code and re-pinned checks

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| post-translation-only private check replaced | built | `nat64-private` + `nat64-private-post` | |
| `ct state != related` split into two rules | built | `nat64.nix` | |
| `BOOT` marker, `GRACE`, runtime `systemd-run` deleted | built | `router-prefix.py` has none | |
| `unzoned.zones` deleted | built | | |
| `wanPortRules`, DHCP and SSH lines replaced by `offered` | built | `router.nix` | `dnsRules` stays for the zone-address DNS rule, as designed |
| remote-builder deletions (`openssh`, `sshServe`, per-instance host key, header claim) | planned | | O8 |
| Suite: namespace ruleset is exactly `table inet guard`, equal across restarts | proven | `nat-gateway` "nftables ownership" subtest, `NAT_GATEWAY_GUARD_RESTARTS_OK` | |
| Helper `counted(machine, comment, table=…)` | built | `services/nat-gateway/tests/vm/default.nix`, `kube-gateway.nix` | |
| `192.0.0.1` at `nat64-private`, public IPv4 at `nat64-host` | proven | `nat-gateway` basic phase | |
| eval `test_table` as structure tests | built | `services/nat-gateway/tests/eval-tests.nix` | |
| eval `test_address*` deleted with the `address` option | built | gone; `test_beaconInPool6` | |
| eval `test_unknownUnzoned` → `test_fabricZoneFact`, `test_fabricDefaultOff` | built | router eval tests | |
| eval `test_forwardRules`, `test_ownLinksOnly` kept; `test_bothFirewallsAgree` added | built | router eval tests | |
| Router suite boot-grace phases rewritten | proven | `hostile-router` R23, R24; `router` G22 phases | |
| `kube-router.nix`: `zones.home.fabric = true` and the H21 phase | proven | `router-kube` `ROUTER_KUBE_H21_OK` | |
| remote-builder eval tests replaced (`test_oneHostKey` …) | planned | old tests (`test_sshServe`, `test_generatorsNamespacedByInstance`, `test_sshAliasFailsFast`, `test_buildMachine`) still there | O8 |

### §6 Hostile verdicts

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| N01 to N04, N08 | proven | `nat-gateway-hostile` | unchanged scans |
| N05 | proven | `nat-gateway-hostile` N05 (per target + mechanism verdict) | |
| N06 | proven | same, 4 verdicts | |
| N07 | proven | same, 2 verdicts | |
| N09 | proven | same | UDP half; TCP half covered by N05 |
| N10 | proven | same | |
| N11 | proven | same, 6 verdicts in the script | |
| N12, N13, N14, N15 | proven | same | |
| N16 | proven | same, `FINDING P3` | |
| N17 | proven | same | |
| C01 | proven | same | |
| C02, C03, C07 | proven | same, one verdict | |
| C04 | proven | same (+ `HOSTILE INFO C04`) | 20 s, not the draft's 90 s |
| C05 | proven | `nat-gateway` `NAT_GATEWAY_FOREIGN_PREFIX_OK` | in the function suite |
| C06 | proven | `nat-gateway-hostile` | |
| C08 (O7) | proven | same, 2 verdicts + INFO negative proof | |
| R01 to R14, R16 | proven | `hostile-router` | R09 has no `verdict(` line found by grep: check before citing |
| R15 with a control | proven | `hostile-router` R15 | |
| R17 | proven | `hostile-router` R17 | |
| R18 | proven | `hostile-router` R18 (+ control, + sandbox INFO) | the test writes the PD file; the draft's rogue DHCPv6 server is not built |
| R19 | proven | `hostile-router` R19, 2 verdicts | forged redirect packets: planned, never sent |
| R20 | proven | `hostile-router` R20 | |
| R21, R22 | proven | `router-kube` `ROUTER_KUBE_DENY_OK`, `ROUTER_KUBE_OK` | not in `hostile-router`; a fabric address as target is not tried |
| R23, R24 | proven | `hostile-router` subtest "(R23, R24)" with controls | design text still says NOT-RUN |
| B01 to B07 | planned | | O8 |

### §7 Failure modes

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| nftables restart on a gateway | proven | `NAT_GATEWAY_GUARD_RESTARTS_OK` | |
| IfState apply | proven | `NAT_GATEWAY_IFSTATE_OK` | |
| IfState fails on another link: Jool unit still runs | built | `After`/`PartOf` only; `test_unitsRetry` | the design row says `Wants`; code has no `Wants` (round 73) |
| Jool unit restart; instance removed; guard deleted | proven | hostile N10, N11 | |
| Jool module fails to load at boot ("VM: block `modprobe jool` once") | planned | eval `test_unitsRetry` only | no VM phase blocks `modprobe` |
| Gateway dies, reboots; both lose upstream; health crash | proven | `nat-gateway-failover`, `-withdraw`, `-loss` markers `NAT_GATEWAY_CRASH_OK`, `_LOSSY_OK`, `_FLAPPING_OK`, `_LOSSY_CANDIDATE_OK` | |
| pool4 full | proven | N16; `NAT_GATEWAY_POOL4_OK` | |
| Meter set full: fail closed | built | `nat64.nix` `-full` rules; nix-unit | |
| Client `clat` restart; follower dies | proven | `NAT_GATEWAY_CLAT_RETRY_OK`; C06 | |
| Router boot, ISP slow; LAN link late | proven | `hostile-router` R23, R24 | |
| WAN prefix change; delegation lost; rogue delegation | proven | `router` G22 phases; R24; R18 | |
| Boot order on a router | proven | `hostile-router` P5 | |
| Build sshd crashes | planned | | O8 |
| Builder host key not generated: no `knownHosts` entry | built | nix-unit `test_noKnownHostBeforeGeneration` | current code, not the redesign |

### §8 Implementation order (PR steps)

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Step 0 hostile suites | proven | `nat-gateway-hostile`, `hostile-router` registered | PR #48 |
| Step 1 guard, forwarding off, loop breakers, health | proven | PR #48; G26 | |
| Step 2 host table rework | proven | PR #48; G27 | |
| Step 3 `inet clat` and O7 | proven | PR #48; G28 | |
| Step 4 router firewalls from one value (a, c, d, e) | proven | round 68; G29 | |
| Step 5 prefix hook (points 1, 2, 3) | proven | G30, G31 | point 2 landed with netif N16 in PR #52 |
| Step 6 zones to the fabric | proven | G32, PR #52; round 73 closed H21 on every node | |
| Step 7 remote-builder | planned | | O8 |
| Step 8 beacon inside `pool6` | proven | G33, PR #52 | |
| Dependency: netif unit renames, RA opt-in | built | suites adapted in PR #52 | netif's area |
| Rule: every hostile group has a positive control | built | `hostile-router` uses `control(…)`; `nat-gateway-hostile` has no `control(` call | partly: the nat-gateway hostile groups rely on in-verdict counters |

### §9 Probes, claims, risks

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| P1 bitwise set lookup | proven | N05, N15, C01 | |
| P2 Jool with forwarding 0 | proven | `nat-gateway` | |
| P3 full pool4: silent drop | proven | N16 | "fail fast" refuted |
| P4 DNAT of the beacon on a kube gateway | proven | `nat-gateway-kube` subtest "G33", `NAT_GATEWAY_KUBE_BEACON_OK` | probe file says NOT-RUN (older) |
| P5 no boot window on a router | proven | `hostile-router` "probe P5" | |
| P6 guard chains see exactly Jool's leftovers | proven | `nat-gateway` `FINDING P6` | |
| Claim: Jool's own ICMP errors pass the guard | planned | accept rules exist, no run made Jool send one | unproven (R11) |
| Claim: `127.0.0.1` packet re-enters prerouting on `lo` | dropped | moot (N05) | |
| Claim: `clat-unsolicited` beside Cilium, `rke2-clat` | proven | `k3s-clat`, `rke2-clat` (`K3S_CLAT_OK` / `RKE2_CLAT_OK`) | `rke2-clat` ran in the PR #52 full run; no per-suite record in the repo |
| Claim: "packet too big" from a router on the path reaches the CLAT | planned | no suite has such a router | |
| Claim: Linux 6.18 has no nf_tables NAT64 | planned | not checked | re-check per kernel bump |
| Claim: empty PD file means "delegation lost" | proven | netif N16 + G31; `hostile-router` R24 | |
| Claim: throughput cost of the rules (R2) | planned | not measured | |
| Refuted: `guard-leftover` 0 with the two-rule chain | refuted | probe file "What the probes changed" 1 | noise rules added |
| Refuted: namespace keeps forwarding 1 | refuted | P2 | |
| Refuted: `to_clat` only from a gateway /96 | refuted (reasoned) | design §9 | ICMPv6 errors let in |
| Refuted: `input` accepts established IPv4 from `jool0` | refuted | probe file point 4 | IPv6 only |
| Refuted: single-chain negative proof | refuted | probe run 01 | two-stage proof |
| R1 guard hides a Jool regression: no production alert | planned | `health.json` carries `guard_dropped` | an exporter is day-2 |
| R3 `ct state related` for foreign ICMPv6 errors | proven | N13 | |
| R4 step 8 changes the failover signal | proven | failover suites pass with G33 (PR #52 full run) | |
| R5 | proven | closed by O7 | |
| R6 netif contract change | proven | R23, R24 | |
| R7, R8 remote-builder | planned | | O8 |
| R9 ICMP type list | proven | `router` `ROUTER_OK` | |
| R10 `forwardLinks` for Docker / Tailscale on a CLAT host | planned | option exists, no suite | |
| R11 guard accept for Jool's own ICMP errors | planned | unproven | |
| R12 `clat-unsolicited` on a kube node: name the packets | built | `kube-clat.nix` comment "R12" captures them; counter not asserted 0 | |
| R13 gateway without a guard keeps translating | built | accepted risk, by design | |

### Owner decisions in this file

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| O7 CLAT host does not forward IPv6 machine-wide | proven | hostile C08; `k3s-clat` | G28, H17 |
| O8 remote-builder redesigned apart, with `home` | planned | | not scheduled |
| H3 zones reach the fabric by opt-in | proven | `router-kube` | G32, D73 |

### Not built

- remote-builder redesign, all of §3.10: own `remote-builder-sshd`, one host key per machine (`remote-builder-host-key`), options `port`/`openFirewall`/`interfaces`, `ciKey.enabled` default false, `mkDefault` nix settings, alias `<instance>-<server>` with `HostKeyAlias`, no bare `Host <machine>` block (I24 to I27, step 7, O8).
- Suite `remote-builder` with B01 to B07, and the eval tests `test_oneHostKey`, `test_oneDaemonTwoInstances`, `test_mainSshdUntouched`, `test_aliasNamespaced`, `test_noBareAlias`, `test_keysOnly`.
- VM proof for "Jool module fails to load at boot" (§7: block `modprobe jool` once). Eval only.
- A rogue DHCPv6 server fixture for R18 (the test writes netif's PD file instead).
- Forged ICMP redirect packets for R19 (only the sysctls are read).
- R21 with a fabric address as the target (only pods are tried).
- "Packet too big" from a router between client and gateway reaching the CLAT (§3.5).
- Proof that Jool's own ICMP errors pass the guard and `nat64-jool-error` (R11).
- `forwardLinks` for Docker or Tailscale on a CLAT host (R10): option built, no suite.
- A positive `control(…)` per hostile group in `nat-gateway-hostile` (§8 rule; `hostile-router` has them).
- An alert on a moving guard counter (R1; day-2 exporter).
- Throughput measurement of the rules before the meters (R2).
- Kernel check "no nf_tables NAT64" per kernel bump (§4b).
- tayga fallback (§4b): named, not built, by design.
- Partly built against the text: `net.ipv6.ip_nonlocal_bind = 1` is still set on a gateway though step 8 said it goes; I6 and five `inet nat64` / four `inet clat` counters have no attack that names them.

### Drift between the design file and the code

- Status header says "steps 4 to 8 are not implemented on `main`": steps 4, 5, 6 and 8 are built.
- §3.6 and §7 say the Jool units have `Wants=ifstate`: the code has `After` and `PartOf` only (round 73).
- §3.9 b keeps `fabricSource` and a translation towards other machines: both are gone (round 73, D77, D79).
- §3.9 e puts the redirect sysctls in the router module: they are in `lib/sysctl-baseline.nix`.
- §6 results and §9 call R23, R24, G31, G32, G33, R4, R6 "NOT-RUN until the one-shot full run": the phases exist and PR #52 ran them.
- `.nix` and `.py` comments cite `specs/design-gateway.md` (§3.3, §3.4, §3.5, §3.7, I7, I29, O7, R1, R12) in: `lib/gateway/{guard,nat64,clat}.nix`, `lib/gateway/nat64-health.py`, `lib/kube-cluster/network-facts.nix` (an option description), `lib/gateway/tests/vm/kube-clat.nix`, `services/nat-gateway/tests/{eval-tests.nix,vm/default.nix}`, and the eval tests of k3s, rke2, routed-fabric and router. A move to `specs/history/round-61/` breaks these paths.

## netif (design-netif.md)

### §0 The design in one page

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| 1 One transaction (`netif-apply` is `ifstate.service`) (§0) | proven | `services/netif/apply.py`, `host.nix:826`; `netif-transaction` `NETIF_TRANSACTION_BOOT_OK` | N51 |
| 2 One bundle (§0) | proven | `host.nix` (`bundle`); `netif-guard` `NETIF_GUARD_ROLLBACK_OK` | |
| 3 dhcpcd template unit never changes between generations (§0) | proven | `host.nix:795`; `netif-transaction` `NETIF_TRANSACTION_NOCHANGE_OK`, `_ONE_CLIENT_OK` | |
| 4 Guard tests only what netif declared (§0) | proven | `guard.nix` manifest; `netif-guard` `NETIF_GUARD_FOREIGN_DEFAULT_OK`; logic test `test_only_own_evidence` | |
| 5 B must prove itself; `guard.replaces` (§0) | proven | `apply.py:45-58`; `netif-guard` `_OUTAGE_BAD_OK`, `_OVERRIDE_OK` | |
| 6 Bad mark (§0) | proven | `apply.py:449`; `netif-guard` `NETIF_GUARD_ROLLBACK_OK` (rows 4, 7) | |
| 7 One sysctl baseline (§0) | proven | `lib/sysctl-baseline.nix`, `lib/ifstate.nix:171`; `netif-hostile` H06-H08, H20 | N47 |
| 8 RA opt-in per link (§0) | proven | `default.nix:522`; `netif-hostile` H02-H04, H15, H16, H23 | N48 |
| 9 DHCP is untrusted input (§0) | proven | `host.nix:286-312`, `382-398`; `netif-hostile` H09-H13, H18 | N50 |
| 10 Guard state per mode; mode switch refused (§0) | proven | `apply.py:29`, `lib/modes.nix:79-82`; `netif-modes` `NETIF_MODES_SWITCH_REFUSED_OK` | N52 |

### §1 Threat model

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| T1 hostile LAN host (§1) | proven | `netif-hostile` H01, H05-H08, H14, H19, H20 | ARP poisoning of the gateway is a stated limit |
| T2 rogue DHCP on a declared link (§1) | proven | `netif-hostile` H09-H13 | |
| T3 rogue DHCP on a hot-plug link (§1) | proven | `netif-hostile` H18a-c | |
| T4 rogue RA sender (§1) | proven | `netif-hostile` H02-H04, H16a-d, H23 | |
| T5 hostile Wi-Fi access point (§1) | planned | none | iwd's client is outside the DHCP policy; R6, no rogue-lease verdict in `netif-wifi` |
| T6 guest on a guest-ports bridge (§1) | proven | `netif-hostile` H15 | DHCP towards the host from a guest: no verdict |
| T7 bad deploy (§1) | proven | `netif-guard` rows 4, 5, 7; H22 | |
| T8 bad deploy in another mode (§1) | proven | `netif-modes` subtest "I12" | |

### §2 Invariants

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| I1 No lockout by deploy (§2) | proven | `netif-guard` `_ROLLBACK_OK`, `_OUTAGE_BAD_OK`, `_TARGET_OK`, H22 | |
| I2 Do no harm (§2) | proven | `netif-guard` `NETIF_GUARD_FAILED_APPLY_OK`; `netif-transaction` `_MISSING_SWITCH_OK` | |
| I3 Only proven bundles are recorded (§2) | proven | `netif-guard` `_FAILED_APPLY_OK`, `_OVERRIDE_OK`; `netif-transaction` ("nothing recorded") | |
| I4 A bad bundle is not retried (§2) | proven | `netif-guard` `_ROLLBACK_OK`, `_SECOND_RUN_OK`; `netif-guard retry` used there | |
| I5 Own evidence only (§2) | proven | `netif-guard` `NETIF_GUARD_FOREIGN_DEFAULT_OK` | |
| I6 A missing NIC blocks nothing (§2) | proven | `netif-transaction` `_MISSING_BOOT_OK`, `_MISSING_SWITCH_OK`; `netif-match` `NETIF_MATCH_MISSING_LOUD_OK` | |
| I7 No redirect, no source route on every link (§2) | proven | `netif-hostile` H05-H08, H20 | "in every mode": NM modes rely on the `boot.kernel.sysctl` glob; no hostile verdict in an NM mode |
| I8 RA only where declared (§2) | proven | `netif-hostile` H15, H16a-d, H20, H23 | |
| I9 A lease sets a closed list (§2) | proven | `netif-hostile` H09-H13 | |
| I10 One default per family from netif (§2) | proven | `netif-dhcp` `NETIF_DHCP_DEFAULT_OK`; nix-unit `test_secondDhcp4DefaultRejected` | kept from N21 |
| I11 DNS scope (§2) | proven | `host.nix:181-186`; `netif-hostile` H12, H18b | |
| I12 One manager per boot (§2) | proven | `lib/modes.nix:81`; `netif-modes` `NETIF_MODES_SWITCH_REFUSED_OK`; nix-unit `test_oneManagerPerBoot` | |
| I13 Firewall stays closed; only UDP 546 (§2) | proven | `netif-hostile` H01; `netif-dhcp` `NETIF_DHCP_TRUST_OK`; nix-unit `test_dhcp6PortOpenedPerLink` | |
| S1 Unchanged dhcpcd file, no client restart (§2) | proven | `netif-transaction` `_NOCHANGE_OK`, `_ONE_CLIENT_OK`; `netif-dhcp` `NETIF_DHCP_GUARD_SWITCH_OK` | |
| S2 A reapply changes nothing (§2) | proven | `netif` (`assert_ifstate_noop`), `netif-dhcp` `NETIF_DHCP_NOOP_OK` | |
| S3 Bounded time (§2) | built | `host.nix:828` `TimeoutStartSec = 300 + 2 × timeout`; one deadline in `apply.py` | no suite measures the bound |
| S4 One writer per kernel object and sysctl key (§2) | built | `lib/ownership.nix`; `boot.kernel.sysctl` is the only writer of `all`/`default`; nix-unit `test_extraSettingsCollisionRejected` | `ra_defrtr_metric` default is written in `host.nix:734` |
| S5 Stable source addresses (`use_tempaddr = 0`) (§2) | built | `default.nix:1259` | no suite verdict |

### §3.1 The bundle

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Bundle (`ifstate.yaml`, `manifest.json`, `dhcpcd/*.conf`, hot-plug conf), option `clanServices.netif.bundle` (§3.1) | proven | `host.nix`; nix-unit `transaction.test_transactionUnit`; `netif-guard` | |
| `netif-runtime.json` outside the bundle (§3.1) | built | `host.nix:74-95`, option `runtime` | as built it also carries `raOff` (R11 fix), not in the design |
| `guard.manifest` and its rules (§3.1) | built | `guard.nix`; nix-unit `test_manifestStatic`, `_DhcpDefault`, `_NotRequired`, `_Lease*`, `_TargetsTyped` | |
| Manifest: only `required` links; `leases`; per-family `any` obligation (§3.1, round 73) | built | `guard.nix:34`; logic tests `Reachability.*` | changed after the design: reachability, not every path |
| Host facts `static4`, `static6`, `defaultSource4/6`, `dhcpDns`, `classlessRoutes`, `onLink`, `policyTable` (§3.1, §3.7) | built | `host.nix:591-596` | |

### §3.2 The transaction

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `apply.py` program (`main`, `activate`, `reconcile_dhcp`, `verify`) (§3.2) | proven | `services/netif/apply.py` (525 lines); `netif-guard`, `netif-transaction` | |
| Runtime state paths (`/run/netif/active`, `lock`, `guard/status.json`, `/var/lib/netif/guard/<mode>/{good,bad}`, GC root) (§3.2) | proven | `apply.py:29-30`; `netif-guard` (GC-root readlink) | "`nix-store --gc` then rollback works" is not run; only the readlink |
| Obligation tests (address, gateway, default static/dhcp/ra, tcp, neigh, ping) (§3.2) | proven | `apply.py`; logic tests `Obligations.*`; `netif-guard` `_TARGET_OK`, `_SPOOF_OK` | |
| `decide`, `decide_after_rollback` (§3.2) | proven | `apply.py:45-58`; `checks.netif-guard-logic` | |
| Row 1 committed (§3.2) | proven | `netif-guard` `NETIF_GUARD_BOOT_OK`, `_KEPT_OK` | |
| Row 2 unclean (§3.2) | proven | `netif-guard` `_FAILED_APPLY_OK`; `netif-transaction` `_MISSING_*_OK` | a YAML that IfState rejects at run time: not run |
| Row 3 unverified (§3.2) | proven | `netif-guard` `_FIRST_BOOT_OK`; `netif-v6only` `NETIF_V6ONLY_GUARD_OK` | |
| Row 4 rolled-back (§3.2) | proven | `netif-guard` `_ROLLBACK_OK`, `_OWNERS_OK`, `_SECOND_RUN_OK`; `netif-transaction` `_STATIC_ROLLBACK_OK` | |
| Row 5 undecided (§3.2) | proven | `netif-guard` `_TARGET_OK`, `_OUTAGE_BAD_OK`, `_OUTAGE_GOOD_OK` | |
| Row 5o committed-unproven (§3.2, O5) | proven | `netif-guard` `_OVERRIDE_OK` | |
| Row 6 rollback-failed (§3.2) | built | logic test `test_row6_rollback_failed` | no VM run |
| Row 7 still-rolled-back (§3.2) | proven | `netif-guard` `_ROLLBACK_OK` | |
| Failure line names outcome, obligations, next step (§3.2) | built | `apply.py:449-500`; logic test `Describe.test_texts` | |
| `guard.replaces`: typed, one-shot, eval warning, not in the bundle (§3.2) | proven | `guard.nix:169`, `228-230`; `netif-guard` `_OVERRIDE_OK` | |
| CLI `netif-guard status` (§3.2) | proven | `guard.nix:117`; used in `netif-guard` | |
| CLI `netif-guard retry` (§3.2) | proven | `guard.nix:130`; `netif-guard` (rows 4, 7 subtest) | |
| CLI `netif-guard force` (§3.2) | built | `guard.nix:135` | no suite calls the verb; `--no-guard` runs in `netif` |
| Every switch starts `ifstate.service` and waits (P2) (§3.2) | proven | `netif-guard` `NETIF_GUARD_FIREWALL_OK` | |
| Unknown manifest version counts as no L (§3.2, §7) | built | `apply.py:234`; logic test `Manifest.test_unknown_version_is_no_manifest` | |

### §3.3 Units and ordering

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `ifstate.service` ExecStart override, `TimeoutStartSec` (§3.3) | proven | `host.nix:826-828`; nix-unit `test_transactionUnit` | |
| Template `netif-dhcpcd@` (§3.3) | proven | `host.nix:795`; `netif-transaction` `_NAMES_OK`; `netif-dhcp` `_UNIT_OK`, `_SUPERVISED_OK` | |
| `netif-dhcp-reconcile` and udev rules (`add|move`, `KERNEL==`) (§3.3) | proven | `host.nix:752-753`, `830`, `862-863`; `netif-transaction` `_RENAME_OK` | |
| `netif-hotplug@` reads the active bundle (§3.3) | proven | `host.nix:869`; `netif-hotplug` | |
| `clanServices.networking.transaction`; `physicalCheck` only without it (§3.3) | built | `lib/ifstate.nix:91`, `209` | |
| `netif-guard.service` deleted; `netif-online` after `ifstate.service`; `netif-dns` stays (§3.3) | built | `host.nix:776`; no guard unit in code | |
| nftables `ExecReload` hook deleted (§3.3, §4a) | built | not in `guard.nix` | |
| No second unit (`netif-verify` fallback, R1) (§3.3) | dropped | design §9 R1; P1 VERIFIED-VM | not needed |
| Firewall-only change that closes a TCP target exits 4, `unverified` (§3.3, §5) | planned | `netif-guard` P2 subtest only opens a port | still NOT-RUN |

### §3.4 Sysctl baseline

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `lib/sysctl-baseline.nix` one source (§3.4) | built | file exists | |
| Sink 1: `boot.kernel.sysctl` `all`, `default`, glob `*` (§3.4) | proven | `lib/ifstate.nix:171-183`; `netif-hostile` H20, subtest "P3, P10"; nix-unit `test_sysctlBaseline` | |
| Sink 2: IfState per-interface `sysctl` (§3.4) | proven | `default.nix:1232-1259`; `netif-hostile` H06, H07; `netif` noop | |
| Sink 3: `hotplugUp` RA keys (§3.4) | proven | `host.nix:416-420`; `netif-hostile` H18, `netif-hotplug` | |
| IPv4 keys redirects, source route (§3.4) | proven | `netif-hostile` H05-H08 | |
| `arp_ignore = 1`, `arp_announce = 2` per declared link (§3.4, step 8) | proven | `default.nix:1232`; `netif-hostile` H19 | |
| `rp_filter` not set by netif (§3.4) | built | absent from code; `netif-hostile` H14 | |
| IPv6 RA keys per link and `default` (§3.4) | proven | `netif-hostile` H02-H04, H16a-d | |
| `use_tempaddr = 0` (§3.4) | built | `default.nix:1259` | no verdict |
| `ra_defrtr_metric` by the `preApply` hook (§3.4) | built | `host.nix:75`, `734`; nix-unit `test_raDefaultMetric` | |
| `accept_dad` not set; step 9, H17 (§3.4) | dropped | O6 | |
| Residual: undeclared boot link keeps `accept_ra = 1` (§3.4, R11) | proven | `host.nix:82-91` (`raOff`), `apply.py:339`; `netif-hostile` "H20 the next transaction turns RAs off on an undeclared boot link" | the design left it open; the code closed it |
| IfState top-level `sysctl.all`/`default` not used (§3.4) | built | not rendered | |

### §3.5 DHCP option policy

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Router only on the default-owning link (`nogateway`) (§3.5) | proven | `host.nix`; `netif-dhcp` `_DEFAULT_OK` | |
| Routes 33/121/249 off; opt-in `dhcp.classlessRoutes` (§3.5) | proven | `host.nix:312`; `netif-hostile` H09, H10, H13 | |
| MTU option 26 off (§3.5) | proven | `host.nix:290`; `netif-hostile` H11 | |
| DNS only with a default route or `dhcp.dns` (§3.5) | proven | `host.nix:305`; `netif-hostile` H12, H13 | |
| Hot-plug conf: no hostname, no routes, no MTU, IPv4 only (§3.5) | proven | `host.nix:382-398`; `netif-hostile` H18a-c | |
| `noipv4ll`, `noipv6rs` kept (§3.5) | built | `host.nix` | |
| DNS scope: `resolvectl default-route` yes/no, hot-plug rule (§3.5) | proven | `host.nix:181-186`; `netif-hostile` H18b | |
| `set -f` in `dhcpcdScript` and `dnsApply` (§3.5, N-A14) | built | `host.nix:149`, `163`, `169`, `225` | |
| `/32` lease with off-subnet router needs nothing (P5) (§3.5) | proven | `netif-transaction` `NETIF_TRANSACTION_CLOUD_LEASE_OK` | |

### §3.6 RA policy

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `links.<n>.ra` default false (§3.6) | proven | `default.nix:522`; nix-unit `test_raOffByDefault`, `test_raOptIn` | |
| `v6Default` rule (§3.6) | built | `default.nix:207`; nix-unit `test_raOffIsNoDefaultSource`, `test_secondRaDefaultRejected` | |
| Undeclared links get `accept_ra = 0` (members, VLAN parents, guest bridges) (§3.6) | proven | `netif-hostile` H15, H23; nix-unit `test_raOffOnGuestBridgeAndMember` | |
| `ra` link not owning the default takes prefix only (§3.6) | proven | `netif-hostile` H16a-d | |
| Static IPv6 gateway never joined by an RA default (N-A5) (§3.6) | proven | `netif-hostile` H02; nix-unit `test_raBesideStaticGateway` | |
| Controls before every verdict group; `hostile-router` radvd fix (§3.6) | proven | `netif-hostile` controls; `hostile-router` R15 (round 65) | |

### §3.7 Option surface

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| `links.<n>.dhcp.classlessRoutes` (§3.7) | built | `default.nix:442` | |
| `links.<n>.dhcp.dns` (§3.7) | built | `default.nix:188` | |
| Rename `requiredForOnline` to `required` (§3.7) | built | `default.nix:509` | no old name left in code |
| `links.<n>.routes` text "always in the main table" (N-A9) (§3.7) | built | `default.nix:628` | |
| `guard.timeout` default 45, 5..300 (§3.7) | built | `guard.nix:164` | |
| `guard.replaces` (§3.7) | proven | `guard.nix:169` | see §3.2 |
| Remove `guard.script`, `guardGeneration`, `dhcpcdConfs` (§3.7) | built | not in code | |
| Internal `bundle`, `guard.manifest`, `transaction`, `applyCommand` (§3.7) | built | `host.nix:537`, `553`; `guard.nix` | plus `runtime` |
| Probe option `arpHardening` (§3.7) | dropped | never on `main`; keys always rendered (N53) | |
| Schema versions reset (§3.7) | built | `lib/kube-cluster/network-facts.nix:99` | H9, round 73 |

### §3.8 Modes and the registry

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Guard state per mode (§3.8) | proven | `apply.py:29`, `guard.nix:115`; `netif-modes` ("the last good network is per mode") | |
| `/run/netif/mode` tmpfiles and `preSwitchChecks.netif-mode` (§3.8) | proven | `lib/modes.nix:79-82`; `netif-modes` `NETIF_MODES_SWITCH_REFUSED_OK` | both directions |
| `netif-status` prints `UNOWNED` (§3.8) | built | `services/netif/tools.nix:159`, `202` | no suite asserts the word `UNOWNED` |
| No overlap check between two owners' regexes (§3.8) | dropped | design §3.8 "Not added" | |

### §3.9 Evaluation checks

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| E1 gateway inside a static subnet (§3.9) | built | `default.nix` "E1 (N49)"; nix-unit `test_gatewayChecks` | |
| E2 the same per route gateway (§3.9) | built | `default.nix` "E2 (N49)"; nix-unit `test_routeGatewayChecks` | |
| E3 DHCPv6 default needs `ra` (§3.9) | built | `default.nix` "E3 (N48)"; nix-unit `test_dhcp6NeedsRouter`, `test_dhcp6WithRa` | |
| E4 `ra` on a member (§3.9) | built | `default.nix` "E4 (N48)"; nix-unit `test_raOnMember` | |
| E5 `ra` on a guest-ports bridge, warning (§3.9) | built | `default.nix:1481`; nix-unit `test_raOnGuestBridgeWarns` | |
| E6 opt-ins without DHCP (both halves) (§3.9) | built | `default.nix:825-830`; nix-unit `test_dhcpOptInsNeedDhcp` | |
| E7 two instances set `targetHost` (§3.9) | built | `default.nix:1818`; nix-unit `test_twoTargetHostsRejected` | |
| E8 guard has nothing to test, warning (§3.9) | built | `guard.nix:231-233`; nix-unit `test_deployLinkOpensSsh` block (`guardEmpty`, `eval-tests.nix:2126`) | |
| E9 links and firewall off, warning (§3.9) | built | `default.nix:1789`; nix-unit `firewallOff` (`eval-tests.nix:2128`) | |
| E10 deploy link opens no sshd port (§3.9) | built | `default.nix:1448-1459`; nix-unit `test_deployLinkOpensSsh` | |
| E11 network or broadcast address (§3.9) | built | `default.nix:859-870`; nix-unit in `test_routeGatewayChecks` (`eval-tests.nix:2100`) | |
| E12 hot-plug prefix regex kept (§3.9) | built | modes nix-unit `test_hotplugPatternMustBeAPrefix` | |
| N-A12 odd guest-port names (§8.4) | proven | `host.nix:440`; `netif-vmhost` (port `gp(1`), `NETIF_VMHOST_GUEST_PORTS_OK` | |

### §4 Verdict on each idea

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| (a) Guard redesign (§4) | proven | see §3.2 | |
| (a) Firewall-reload check removed (§4) | built | no hook in `guard.nix` | |
| (a) Commit-confirm (§4) | dropped | design §4 (a) | revisit if clan gains a confirm step |
| (a) Automatic retry / flip-flop (§4) | dropped | design §4 (a) | `netif-guard retry` is the manual form |
| (b) One sysctl baseline (§4) | proven | see §3.4 | |
| (c) RA only where declared (§4) | proven | see §3.6 | |
| (d) DHCP as untrusted input (§4) | proven | see §3.5 | |
| (d) `whitelist <server>`; option-121 allow-list (§4) | dropped | design §4 (d) | |
| (e) Missing NIC, no `optional` option (§4) | proven | `netif-transaction` `_MISSING_*_OK` | |
| (f) Evaluation checks (§4) | built | see §3.9 | |
| (g) Keep dhcpcd; `noconfigure` and other clients (§4) | dropped | design §4 (g) | dhcpcd kept |
| (h) Modes and registry (§4) | proven | see §3.8 | |
| Own: `required` as one concept; address obligation; bad mark (§4) | proven | `guard.nix`, `apply.py`; `netif-guard` | |

### §5 Deleted code and replaced checks

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Deleted: `netif-guard.service`, markers, `beforeApply`, kept dhcpcd files, transient units, `last-good-defaults`, default scan, "fault is outside" re-apply, `ExecReload` hook, per-link units, `ExecStartPre/Post` lists, netcat (§5) | built | none of them in `services/netif/` | `guard.nix` is 235 lines |
| `/etc/netif/dhcpcd/<link>.conf` kept (§5) | built | `host.nix:281` | |
| Suite checks rewritten as behaviour checks (§5 table) | built | `tests/vm/{guard,dhcp,hotplug,match}.nix`, `modes/tests/vm/default.nix`, `v6only-host.nix` | no old unit name or `/run/netif-guard` path left |
| `NETIF_GUARD_FIREWALL_OK` replaced by "firewall-only change breaks a TCP target" (§5) | planned | marker kept with the P2 meaning | see §3.3 |
| GC check: `nix-store --gc`, then the rollback still works (§5) | planned | `netif-guard` only reads the GC-root link | |
| Eval tests on `guard.manifest`, bundle file list, template `ExecStart` (§5) | built | nix-unit group `transaction` (`test_manifest*`, `test_transactionUnit`) | |
| `checks.netif-guard-logic` (§5) | proven | `services/netif/flake-module.nix:19`; `tests/apply-test.py` (8 rows, obligations, describe, manifest) | lives in the service's `flake-module.nix`, not `flake-parts/` |

### §6 Hostile-suite verdicts

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| H01 TCP scan (§6) | proven | `netif-hostile` H01 | control: an open port on the gateway |
| H02, H03, H04 rogue RA beside a static gateway (§6) | proven | `netif-hostile` H02-H04 with controls | |
| H05 forged redirect (§6) | proven | `netif-hostile` H05, control H05-H08 | |
| H06, H07, H08 sysctls (§6) | proven | `netif-hostile` | |
| H09, H10, H11, H12 rogue DHCP on `side` (§6) | proven | `netif-hostile`, control H09-H12 | H12 verdict at `hostile.nix:474` |
| H13 declared opt-in (§6) | proven | `netif-hostile` subtest "the declared opt-in" | |
| H14 spoofed source (§6) | proven | `netif-hostile` H14 with control | |
| H15 guest RA (§6) | proven | `netif-hostile` H15 | |
| H16a-d RA on `ral` (§6) | proven | `netif-hostile` H16a-d | |
| H17 `accept_dad` (§6) | dropped | O6 | |
| H18a-c rogue DHCP on hot-plug (§6) | proven | `netif-hostile` H18a-c with control | |
| H19 ARP for another link's address (§6) | proven | `netif-hostile` H19 with control | |
| H20 every link (§6) | proven | `netif-hostile` H20 (three verdicts) | |
| H21 guard under a spoofed gateway (§6) | proven | `netif-guard` subtest "H21", `NETIF_GUARD_SPOOF_OK` | limit kept: no TCP target, the spoof passes (a control) |
| H22 bad deploy during an outage (§6) | proven | `netif-guard` subtest "H22", `_OUTAGE_BAD_OK` | |
| H23 RA on a VLAN parent (§6) | proven | `netif-hostile` H23 with control | |
| `netif-modes` I12 both directions (§6) | proven | `netif-modes` `NETIF_MODES_SWITCH_REFUSED_OK` | |

### §7 Failure modes

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Lockout table rows 1-5o, 7 (§7) | proven | see §3.2 | |
| Row 6 and "killed by TimeoutStartSec" (§7) | built | code only | no suite |
| Guard off (`--no-guard`) (§7) | proven | `netif` (guard off) | |
| Boot with a missing NIC (§7) | proven | `netif-transaction` `_MISSING_BOOT_OK` | |
| DHCP server down at boot: row 3, lease later (§7) | built | code path | no suite boots without a DHCP server |
| Gateway down during a switch (§7) | proven | `netif-guard` `_OUTAGE_GOOD_OK` | |
| Planned renumbering (§7) | proven | `netif-guard` `_OVERRIDE_OK` | |
| A deploy that changes one dhcpcd file restarts that client only (§7) | proven | `netif-transaction` `_ONE_CLIENT_OK` | |
| dhcpcd package update: template restarts once (`stopIfChanged = false`) (§7) | built | `host.nix` | no suite |
| Two runs at once: `/run/netif/lock` (§7) | built | `apply.py` | no suite |
| Garbage collection: `good` is a GC root (§7) | proven | `netif-guard` (readlink of the GC root) | no `nix-store --gc` run |

### §8 Steps

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| Step 0 spec (§8.1) | built | `specs/netif.md` N46 | round 64 |
| Step 1 sysctl baseline and `netif-hostile` (§8.2) | proven | N47; `netif-hostile` | PR #47 |
| Step 2 RA only where declared (§8.3) | proven | N48; `netif-hostile` | round 68 |
| Step 3 evaluation checks (§8.4) | built | N49; nix-unit | round 68 |
| Step 4 DHCP option policy and DNS scope (§8.5) | proven | N50; `netif-hostile`, `netif-dhcp` | round 68 |
| Step 5 the program and its table test (§8.6) | proven | `apply.py`, `checks.netif-guard-logic` | round 71 |
| Step 6 wire the transaction (§8.7) | proven | N51; `netif-guard`, `netif-transaction`, `netif-dhcp` | round 71 |
| Step 6 detail: probe cases go into `netif-match` and `netif-dhcp`, delete `probe-tx.nix` (§8.7) | dropped | design header "As built" | became the real suite `netif-transaction` |
| Step 7 modes (§8.8) | proven | N52; `netif-modes` | round 71 |
| Step 8 ARP keys (§8.9) | proven | N53; `netif-hostile` H19 | round 71 |
| Step 9 `accept_dad` (§8.9) | dropped | O6 | |

### §9 Probes and risks

| Design item (file §) | Status | Where in code or suite | Note |
|---|---|---|---|
| P1 boot, no cycle (§9) | proven | `netif-transaction` subtest "P1", `_BOOT_OK` | |
| P2 every switch runs the unit (§9) | proven | `netif-guard` subtest "P2"; `netif-transaction` "P2, N36, S1" | |
| P3 sysctl glob (§9) | proven | `netif-hostile` subtest "P3, P10" | |
| P4 Wi-Fi and hot-plug IPv6 default with `default.accept_ra = 0` (§9) | proven | `netif-wifi`, `netif-hotplug` | |
| P4 wired NetworkManager link with SLAAC (§9) | planned | none | NOT-RUN; `netif-desktop` uses static IPv6 |
| P5 `/32` lease (§9) | proven | `netif-transaction` subtest "P5", `_CLOUD_LEASE_OK` | |
| P6 unrequested options (§9) | proven | `netif-hostile` subtest "P6" | |
| P7 `resolvectl default-route` (§9) | proven | `netif-hostile` H18b | |
| P8 `-` in a link name (§9) | proven | `netif-transaction` subtest "P8", `_NAMES_OK` | |
| P9 udev `move` (§9) | proven | `netif-transaction` subtest "P9", `_RENAME_OK` | |
| P10 `default` copied to new links (§9) | proven | `netif-hostile` subtest "P3, P10" | |
| P11 ARP keys on a kube underlay, k3s (§9) | proven | probe round: `k3s-join-netif`, `k3s-data-plane-netif` | now always on, so every suite runs with them |
| P11 rke2, gateways, `/32` lease with the keys, Cilium L2 (§9) | built | keys always rendered | no dedicated verdict; `netif-transaction` cloud lease runs with the keys |
| R1 boot-time coupling (§9) | dropped | closed by P1 | |
| R2 evidence-triggered single retry (§9) | planned | none | only "if outages hurt"; not decided to build |
| R3 RA default off breaks fixtures (§9) | built | fixtures set `ra = true` (round 68) | |
| R4 `arp_ignore` (§9) | proven | step 8 | |
| R5 `accept_dad` (§9) | dropped | O6 | |
| R6 hostile Wi-Fi: iwd route-option switch, rogue-lease verdict in `netif-wifi` (§9) | planned | none | NOT-RUN, not built |
| R7 one YAML for all IfState writers (§9) | proven | `netif-guard` `NETIF_GUARD_OWNERS_OK` | kept behaviour |
| R8 every deploy re-proves the network (§9) | built | SPEC.md round 71 states it | a stated cost |
| R9 a down guard target makes changes `undecided` (§9) | proven | `netif-guard` `_TARGET_OK` | a stated cost |
| R10 `noarp` to cut the 10 s boot cost (§9) | planned | no `noarp` in `host.nix` | NOT-RUN, optional |
| R11 undeclared boot link keeps `accept_ra = 1` (§9) | proven | `apply.py:339`; `netif-hostile` H20 third verdict | closed in round 71 |

### Not built

- T5 / R6: hostile Wi-Fi. iwd's DHCP client is outside the option policy. No iwd setting, no rogue-lease verdict in `netif-wifi`.
- P4 (part): a wired NetworkManager link with SLAAC under `default.accept_ra = 0`. No suite.
- §3.3 / §5: a firewall-only change that closes a TCP target (expected exit 4, `unverified`). Not in `netif-guard`; `NETIF_GUARD_FIREWALL_OK` still means "the unit ran".
- §5: GC check with a real `nix-store --gc` before a rollback. Only the GC-root link is read.
- Row 6 `rollback-failed`: table test only, never on a VM.
- `netif-guard force` as a verb: in code, no suite calls it.
- `UNOWNED` in `netif-status`: in code, no suite asserts the word.
- S3 bounded time, S5 `use_tempaddr = 0`, "DHCP server down at boot", "dhcpcd package update", "two runs at once": in code, no suite proves them.
- P11 (part): ARP keys beside rke2, the gateways and a `/32` lease have no dedicated verdict (they run in every suite because the keys are always on).
- R2: evidence-triggered single retry. An idea, not decided.
- R10: `noarp` in the dhcpcd file. Optional, not run.
- I7 "in every mode": no hostile verdict in a NetworkManager mode.
