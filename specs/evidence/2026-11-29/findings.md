# Repo-wide review: findings (part 1: read, probe, report)

- Date: 2026-11-29. Main at 07b4427. Nothing on main was changed.
- Method: six read-only reviewers (netif+modes, routed-fabric, kube,
  gateway, remote-builder+pkgs+tooling, cross-service). Main session
  re-read the key code paths and ran three VM probes on euc-hel-0.
- Probe evidence: `probe-*.txt` beside this file; the probe code is
  `probes.patch` (applies to 07b4427).
- Status words: **PROBED** (VM result), **READ** (code path traced, by a
  reviewer; "READ+" = also re-read by the main session), **SUSPECTED**
  (needs a probe; not run).
- Not implemented. The owner decides direction first.

## A. Proven on VMs (this session)

| Id | Result | Evidence |
|---|---|---|
| X-1 | An outsider on the node LAN that forges a member's fabric address or a pod address gets packets into an UNLABELLED pod on the receiving node (LAN link is a Cilium device). Real source: 0 packets. Control (namespace labelled): arrives. Pods on another node: 0 (the fabric guard holds on relay). | `probe-k3s-hostile.txt` X1 |
| X-5 | A host of a `fabric = true` router zone that forges a pod address gets packets into an unlabelled pod on ANOTHER node. Real source: 0. Control: 5 packets. On the router's own node: 0. A servers-zone address forged: 0. | `probe-router-kube.txt` X5 |
| KUBE-1 | Admission takes a Service with `service.cilium.io/src-ranges-policy: deny`. A fabric member outside the ranges then connects at once (0.0 s). Same Service without the annotation: never in 60 s. | `probe-k3s-hostile.txt` KUBE1 |
| GW-1 | A pod on a NAT64 gateway node reaches the translator past the host allowlist: 300 UDP packets made 309 BIB entries; `nat64-undeclared` did not move. No two-way flow. | `probe-nat-gateway-kube.txt` GW1 |
| X-6 | `systemctl stop nftables` on a kube spine: FRR, k3s, HAProxy stay active, forwarding stays on, and 179, 6443, 10250 answer the LAN outsider. | `probe-k3s-hostile.txt` X6 |
| KUBE-2 (part) | `cilium-agent --help` on 1.20.3 shows no `static-cnp` flag. The "policy from a file" idea needs another mechanism or a doc check. | `probe-k3s-hostile.txt` KUBE2 |
| GW-4 | Behaviour is safe (a `fabric = false` zone host cannot reach even a labelled pod). The suite's check is still vacuous (targets the unlabelled pod). | `probe-router-kube.txt` GW4 |

Common cause of X-1, X-5, GW-1: **on a Cilium device, eBPF delivers to
a local pod before netfilter, and Cilium identifies the sender by
source address.** nft guards and WireGuard ACLs of other machines do not
help on the first Cilium node. The one guard there is identity, and
identity is forgeable from any link Cilium trusts by address.

## B. Safety findings

### Critical / high
- **X-1** (PROBED) above. Fix direction: source validation ahead of
  Cilium on every non-fabric Cilium device (XDP prefilter or a tc/nft
  netdev ingress drop of `saddr in {fabric pools, pod CIDRs, origins}`),
  or keep LAN links out of `devices`. Hostile verdict K05f with control.
- **X-5** (PROBED). `fabricInside` trusts a link, not its sources. Make
  the fact `fabricInside.<link>.sources`; both guards and the router
  render `iifname L saddr != @inside_L drop`.
- **KUBE-1** (PROBED). Admission must refuse (better: allowlist)
  `service.cilium.io/*` and `lbipam.cilium.io/*` annotations.
- **GW-1** (PROBED). Pods must not address a `pool6`: clusterwide
  `egressDeny toCIDR` from the `nat_gateway` exports, and the same for
  non-fabric router zones. General rule: every service whose nft table
  is a boundary exports "CIDRs pods must not reach".
- **KUBE-2** (READ+). Both kube guards (`clan-outside-to-pods`, the
  admission policies) are API objects applied by ONE node, once per
  start. Nothing restores them, nothing fails closed; first boot has a
  window; `bootstrap.apply = false` means no guard. Fix: reconcile and
  verify from every server on a timer; fail loudly; assert the switches.
- **KUBE-3** (READ+). `configOverrides` is a denylist. `data-dir` breaks
  the decider (second cluster possible), `write-kubeconfig-mode`,
  `kube-apiserver-arg=disable-admission-plugins=...`, `kubelet-arg`,
  `node-name` all pass. Fix: typed options, or allowlist.
- **KUBE-4** (READ; the repo's own probe). The label gate does not hold
  when a Service front forwards to another node (source becomes
  `remote-node`). Fix: admission requires and defaults
  `externalTrafficPolicy: Local` on judged LoadBalancer Services.
- **X-3** (READ+). netif `firewall.trust` on any link of a cluster or
  fabric member voids the kube port matrix and BGP/BFD scoping. Fix:
  delete the option, or assert it off on such members.
- **X-2** (READ+). A router can lock out its own deploy path: N49 reads
  only the NixOS firewall; the router's `policy drop` input opens SSH
  only by `zone.ssh` (hard-coded 22) or `wanPorts`. Fix: router asserts
  the deploy link offers `services.openssh.ports`.
- **NETIF-1** (READ+). The guard pools every path of a family into one
  `any`. A broken deploy link commits when any other link's gateway
  answers. Fix: `any` only inside declared alternative groups; the
  deploy link is always required on its own (or the before/after design,
  idea N-A).
- **FAB-1** (READ+). Fail-closed covers only the fabric pools. VIPs, pod
  CIDRs and fabric origins follow the default route to the underlay
  when BGP is down (boot, attack, partial deploy). Fix: unreachable
  aggregates and egress set from the whole consumed contract.
- **RB-1** (READ+). Every remote-builder client key and a default-on CI
  key are trusted Nix users (root-equivalent on the builder; can poison
  outputs for every client). home authorizes five `pc` machines. Fix:
  `ciKey.enabled = false` default; split trust domains; probe untrusted
  mode.
- **RB-2** (READ+). The service replaces the machine's sshd host keys;
  two instances on one server cannot both work. Fix: own sshd, own port,
  `HostKeyAlias` (design-gateway §3.10).

### Medium
- **X-4 / FAB-6 / GW-7** (READ+). Forwarding is on machine-wide on every
  kube node, spine, upstream end and router; only fabric links, router
  zones, the NAT64 gateway and CLAT IPv6 are judged. A node with two
  outside links is an open router. Fix: one shared default-deny forward
  table from `forwardLinks`, both families, every forwarding machine.
- **X-6** (PROBED). No guard, still forwarding. Fix: one guard-presence
  unit that kube, FRR, CoreRAD require; forwarding sysctls written by
  the unit that confirms the tables. Never tie sshd to it.
- **FAB-5** (READ+). `maximum-prefix 4096 warning-only`: a rogue leaf
  can flood host routes. Fix: hard limit with restart.
- **FAB-7** (READ+). `adjacencies.<r>.extraPrefixes` is unchecked both
  ways; `0.0.0.0/0` gives a 0/0 ACL. Fix: delete it.
- **FAB-8** (READ). Fabric origins and VIP blocks are not checked
  against underlay networks, endpoints or deploy targets (rule 11).
- **FAB-4** (SUSPECTED). Owner end of a transit takes any source.
- **FAB-9** (SUSPECTED). frr-reload may open a permit-all window when a
  content-hashed prefix-list name changes.
- **KUBE-5** (SUSPECTED). `kube-system` is exempt from admission as a
  whole; Traefik with `distroDefaults.enable = true` would be open.
- **GW-3** (SUSPECTED). A full ICMP pool4 withdraws the beacon (I8 is
  proven for UDP only).
- **GW-5** (READ). The translator namespace is born unguarded;
  `modprobe jool` runs before the guard loads.
- **NETIF-8** (READ). NetworkManager modes do not apply the DHCP/RA
  policy (classless routes, DNS, MTU). `netif-hostile` runs in IfState
  mode only.
- **NETIF-6** (READ+). One-manager-per-boot compares mode names, not
  managers.
- **NETIF-10** (SUSPECTED). A lease's own subnet mask is an unfiltered
  route (more specific than a declared link).
- **NETIF-7** (READ). `required = false` exempts in full, the option
  text says otherwise, and the deploy link may be exempt.

## C. Stability findings
- **NETIF-2** (READ+). `rollback-failed` fires when the rollback was only
  unclean (missing NIC, stopped guest). L is then never verified and B is
  never marked bad. `guard.replaces` is not consulted in row 6.
- **NETIF-5** (READ). An interrupted transaction (timeout, SIGTERM)
  leaves unproven B with a stale `committed` status. No pending marker.
- **NETIF-4** (READ). Static DNS is not in the bundle: a rollback keeps
  B's nameservers.
- **NETIF-9** (READ). `unclean` runs are never recorded, so the last
  good bundle goes stale.
- **NETIF-3** (READ). N21: no machine can pass the lease path without
  the fixture `wan-routes`. Fix: netif's dhcpcd hook installs the table
  default.
- **NETIF-11** (READ). Nothing re-proves after `undecided`; a no-change
  deploy during an outage exits 4.
- **FAB-2** (READ). A transit tunnel cannot carry outside traffic to a
  BGP-announced VIP (longest match is the fabric link, where the guard
  drops). D77's main use is unproven or dead.
- **FAB-3** (READ). The owner has no discard route for owned prefixes:
  an unused owned address loops until TTL ends.
- **FAB-10** (PROBED earlier as P5). Relayed traffic fills the spine's
  conntrack; `notrack` works (in-suite probe: 0 entries, all paths ok).
  Build it.
- **FAB-11** (SUSPECTED). Non-kube members depend on strict RPF agreeing
  with ECMP.
- **FAB-12** (READ). A non-kube border spine announces fabric-learned
  VIPs upstream, then drops their traffic.
- **KUBE-7** (READ+). The `clusterInit` server is a permanent single
  point for bundle delivery; membership is baked into objects, so a late
  member is cut off until everyone redeploys. Fix: every server applies
  under a Lease; membership-free Service defaults (pod CIDRs).
- **KUBE-6** (SUSPECTED). ClusterMesh under CIS admits peers by CIDR,
  which stops matching once identities sync (never booted).
- **GW-6** (READ). A CLAT client whose uplink address is undeclared
  never fails over, silently.
- **RB-4, RB-5** (READ). No resource bound on the builder; emulated
  systems advertised with `kvm`.
- **RB-3** (SUSPECTED, in the planned design). `UsePAM no` would lock
  out `nix-ssh`.

## D. Test honesty and enforceability
- **TOOL-1** (READ+). A `VM_PHASES` run prints and records a full pass.
  Fix: a `PARTIAL` state (clanServices + pkgs runner).
- **TOOL-2** (READ+). No CI evaluates any VM suite; nothing ties a PR to
  a real VM run. Fix: sharded `vm-test --check` job; evidence ledger.
- **TOOL-3** (READ). The eval-warning gate never sees a NixOS config of
  the services.
- **TOOL-4** (READ). Positive controls are a convention with five
  copies. A verdict with no control passes; nat-gateway's hostile
  phases have no control mechanism. Fix: one implementation in
  `suite-lib.nix` with `hostile_finish`.
- **TOOL-5** (READ+). `checks.coverage` passes with an empty test set.
- **TOOL-6, TOOL-7** (READ). nix-unit is one process (CI OOM);
  `soft_checks`/`holds_for` pass with zero checks.
- **GW-2** (READ). "IPv6-only behind a provider NAT64" runs on a fixture
  CLAT of the refuted shape; the service cannot express the use case.
  `netif-v6only` and `k3s-clat-mapped` prove code no machine runs.
- **GW-4** (PROBED) vacuous check; **KUBE-9** the D78 ICMP claim has no
  control; **KUBE-10** hostile suite is TCP SYN only (no UDP, SCTP,
  IPv6 extension headers, per-family ranges).
- **KUBE-8** (READ+). Fleet checks are opt-in and not exported: a
  consumer gets none of them.
- **FAB-14** (READ). "One source" is proven on facts, not on the three
  rendered artifacts.
- **PKG-1, PKG-2** (READ). Upstream facts carry versions but no gate
  ties them to the pin; `checks.jool-available` does not build Jool and
  only the default kernel is tested.
- **PKG-3** (READ). Org CI at `@main` with tag-pinned actions.
- **X-7** (READ+). There is no single data plane contract. SPEC §5 stops
  at D74; invariant 26 is contradicted by K41/D78.
- **X-8** (READ). Schema versions are checked by one reader of six.

## E. Usability and drift
- SPEC.md: 1335 lines of history before the contract; decisions spread
  over 15 round blocks. Status words disagree between files (target
  design "not implemented" vs done; README and docs say schemaVersion 2,
  code is 1; `rancher_cluster` names; `netif-guard.service` in docs).
- `nodePorts.allowedSources` governs LoadBalancer fronts (rename
  `serviceSources.*`); `bgp.enable` must equal a derived fact (remove).
- `fabric = true` is one boolean with three effects.
- routed-fabric README uses a hostname endpoint that the assertion
  rejects; `settings.port` is published and unused.
- netif `required` means two things (online and guard).
- kube: rke2 ignores `disable-helm-controller`, so invariant 11 is
  broken on rke2; "applied once" vs every start.
- Number space: default transit table can land on a reserved id.

## F. Design ideas bigger than a fix
1. **One data plane contract file** (`contract/data-plane.nix`): stable
   clause ids (DP-F1, DP-K1…), owner, mechanism, proofs (suite+verdict
   or check), limits. Docs generated from it. `checks.contract` fails on
   a clause without proof or stated limit, a hostile verdict without a
   clause, a verdict group without a control. Shared hostile kernel in
   `suite-lib.nix`. Optional: evidence ledger written by `vm-test`.
2. **Sender truth ahead of Cilium.** A source-validation layer on every
   Cilium device that is not a fabric link (closes X-1, X-5, the forged
   half of GW-1). To be probed: XDP prefilter vs nft netdev ingress vs
   keeping links out of `devices`.
3. **One forward-guard table** for every forwarding machine, default
   deny, opened by declared link pairs (X-4, FAB-6, GW-7, O7 generalised).
4. **Guards as node state, verified.** A guard-presence unit; kube
   guards reconciled by every server; nothing forwards without its guard
   (X-6, KUBE-2, GW-5 "namespace born guarded").
5. **Whole-contract fail-closed** in routed-fabric (FAB-1, FAB-3), hard
   prefix limits, delete `extraPrefixes`, route by link class for transit
   (FAB-2).
6. **netif guard as before/after test** (nothing that answered before
   may stop answering) with a write-ahead transaction (pending marker,
   SIGTERM rollback, `passed` vs `good`), DNS and lease routes in the
   bundle, guard roles in place of `required`.
7. **ETP Local as the only external mode**, membership-free Service
   defaults, typed distro options in place of `configOverrides`, every
   server delivers the bundle.
8. **One CLAT, three modes** (own gateways, provider pool6, mapped);
   delete the fixture CLAT and translator; retire or finish dual-WAN
   (N21).
9. **remote-builder redesign**: own sshd, untrusted mode if it probes
   well, trust-domain instances, resource slice.
10. **SPEC restructure**: SPEC.md under 300 lines; `specs/decisions.md`
    (one row per id, active or superseded); `specs/history/`; delete the
    four design files once folded into the contract; one status
    vocabulary (planned, built, proven).

## G. Not probed (candidates for part 2, with the fix)
FAB-9, FAB-4, FAB-11, KUBE-5, KUBE-6, KUBE-9, GW-3, GW-5 (IfState
adopting an existing netns), NETIF-3 (hook env), NETIF-8, NETIF-10,
RB-1 untrusted mode, RB-3, X-4 (two outside links), TOOL-5 (mistyped
test name).

## H. Housekeeping done
- Local branch `stage3-native-cilium` deleted (superseded; was 975f1e5).
- Probe worktree and branch removed.
