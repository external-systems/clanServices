# Testing

Misconfiguration fails at evaluation where possible and is VM-proven where
it cannot be. Tests cover the Bootstrap and Data-plane contracts only.


## Current phase: best design first

Decided by the owner on 2026-11-27 (SPEC.md round 61). It holds until the
design is frozen for the 0.1.x release.

- No one consumes these services yet, and no machine runs them.
- So the suites prove behaviour. They are not regression protection yet.
- A better design may change or remove a suite, a fixture, a counter name
  or a rendered string. Amend the spec first, build the design, then make
  the suites prove its behaviour.
- The safety behaviour stays. Replace a check only with an equal or
  stronger behaviour check.
- Hostile-actor suites put an attacker VM beside the system. They are
  extended, never weakened.

## Seams and rules

- Pure renderer nix-unit tests, including kubenix determinism.
- Throwaway clans through `clanLib.clan` for the inventory boundary.
- Hermetic clan VM suites, declared per service in `clanTests.<suite>` and
  exposed as `legacyPackages.<system>.vmTests` by the org runner (org-pkgs
  `flakeModules.vmTests`). VM suites never enter `checks` or CI; `checks`
  stays a lightweight static gate.
- **Where suites live.** Each service registers its suites in its
  `flake-module.nix` (57 in all); `flake-parts/clan-tests.nix` wraps each in
  clan-core's `clanTest` and hands it to `vmTests.tests`. k3s and RKE2
  suites that test one contract share a body in
  `lib/kube-cluster/tests/vm/<suite>.nix` (`single`, `join`, `ha`,
  `data-plane`, `hostile`, `clustermesh`, `clustermesh-nodeport`, `external`,
  `selective`); the files under `services/{k3s,rke2}/tests/vm/` are thin
  wrappers that pass `distro`, and every distro difference is an explicit
  branch in the shared body.
- **Running suites,** on the remote builder (euc-hel-0):
  - `vm-test --list` lists the suites.
  - `vm-test --check <suite>` checks that a suite evaluates and fits the
    resource limits without booting it; `vm-test --check` checks every
    suite, one Nix process per suite (about 3 GB each).
  - `vm-test <suite> --remote --quiet` runs one suite, keeps the full log
    in `build.log` and prints only the run summary;
    `vm-test --summary <suite>` prints the last summary again without
    building.
  - `vm-test --all --remote --rebuild --quiet` runs every suite. Suites
    run side by side, largest first, as long as their VMs fit the
    `vmTests.parallel` budget (the vCPUs and memory of all running VMs);
    a suite larger than the budget runs alone. A suite that failed while
    others ran beside it is rerun alone: passing then is `PASS(!)`, a pass
    with a warning that the suite is timing-sensitive under load (its first
    log is `build-under-load.log`). The run ends with one line per suite
    (`PASS`, `PASS(!)`, `CACHED` or `FAIL`) and exits non-zero on any
    `FAIL`.
  - `--serial` (with `--all`) runs one suite at a time.
  - `--rebuild` boots a suite whose result is already in the store. It
    builds a fresh copy of the test, so it works with `--remote` and
    `--all`. Without it, such a suite reports `CACHED`: nothing booted, so
    it is not a pass of this run.
- **Results and logs.** Sandboxed runs are authoritative: a suite passes
  when its build exits 0. Driver and interactive modes (`--driver`,
  `--interactive`) are for debugging only, and every fix found that way is
  re-proven with a sandboxed run. Every run ends with a summary (the
  subtests started, `!!!` failures, first build errors such as the
  test-script linter). Each suite writes `.vm-tests/<suite>/build.log`,
  `summary.txt` and `result.txt` (gitignored); read the summary before the
  full log.
- **Subtests and markers.** Test scripts group their steps in
  `with subtest("...")` phases, so the summary names the phase that failed.
  Every suite still prints one final `<SUITE>_OK` (suite name upper-cased,
  `-` → `_`) as the last statement of its `testScript`, after every
  assertion, and intermediate markers remain. They are for readers; the
  runner does not check them.
- **Running some phases.** While fixing a failure, boot the suite with
  only the phases you need:

  ```bash
  VM_PHASES='rogue DHCP|guest' vm-test netif-hostile --remote --rebuild --quiet
  ```

  `VM_PHASES` holds `|`-separated words. Only the subtests whose name
  contains one of them run; every other `with subtest(...)` body is
  skipped and logged as `PHASE SKIPPED (VM_PHASES)`. Code outside
  subtests (boot, helpers, the final marker) always runs, so name the
  phases a later phase depends on too. The switch works for every suite
  (`flake-parts/clan-tests.nix` puts a filter in front of the test
  script). It is read only by an impure evaluation, so it needs
  `--rebuild`; unset, the suite derivation is unchanged. A phase-only
  run proves the phase, not the suite: the runner records it as
  `PARTIAL`, never as a pass, and `vm-test --all` exits non-zero with
  one. Run the whole suite once at the end. A skipped body does not run
  at all, also when it holds a `try:` or a `finally:`; write the body
  on the lines after its `with`. The gateway suites' `phases` argument (`nat-gateway`,
  `-failover`, `-hostile`) is a different thing: it picks the suite.
- **Soft checks.** Checks that do not depend on each other collect their
  failures and fail once at the end, so one run shows every broken
  check: `with soft_checks("label") as check:` then
  `check(ok, "what", detail)` (`tests/suite-lib.nix`). A block in
  which no check ran fails.
- **Verdicts, controls and facts.** One kernel for every suite, at the
  top of every test script (no import): `verdict(key, safe)` for "this
  cannot happen", `control(key, worked)` for its positive control (the
  same path works for the actor that is allowed), `fact(key, ok)` for
  "this works". `hostile_finish()` judges them: zero verdicts, a gap, a
  failed fact, a control that did not work and a verdict without a
  control all fail. A key starts with its id (`K05`, `K01/K02`,
  `F05..F07`); `tests/contract.nix` maps each id to a clause of the
  contract, and `checks.contract` reads the suite files against it
  without a boot.
- **The suite end.** Every suite ends with a check that no daemon
  aborted on a machine that is up (a core dump, an FRR assertion, a
  distro `Unknown flag`, a Cilium panic). A suite that aborts a daemon
  on purpose says so first: `expect_daemon_abort(r"<pattern>")`. Keep a
  hard `assert` where a later step needs the state that a check proves.
- **Pipes.** Test scripts read whole streams: `cmd | grep PAT >/dev/null`,
  never `grep -q`, whose early exit kills the writer with SIGPIPE under the
  driver's `pipefail`.
- **Resource limits,** owner-approved for euc-hel-0 because RKE2 nodes need
  at least 4 GiB and 2 vCPUs and planned topologies are larger:

  | Limit | Value |
  |---|---|
  | Per suite | 96 GiB and 36 vCPUs |
  | Per VM | 16 GiB and 8 vCPUs |
  | Suite timeout (`vmTests.globalTimeout`) | 45 minutes |
  | `--all` budget (`vmTests.parallel`) | 24 vCPUs and 96 GiB |

- Artifact source/hash/render and publish-freshness gates.
- Offline execution, dual-stack in every boot test, round trips and failure
  behavior, negative assertions, operational postconditions, and fail-fast
  diagnostics. Eval fixtures are deterministic; VM allocations are generated
  fresh and printed at suite startup for diagnosis.

go-httpbin is the standard airgapped HTTP workload. Minimal local
artifacts are mandatory.

## Vars fixtures and VM generation

Eval tests use readable public values committed as plain `value` files under
`services/<svc>/tests/fixtures/vars/per-machine/<machine>/<generator>/<file>/`
and `services/<svc>/tests/fixtures/vars/shared/<generator>/<file>/`. Expected
addresses, ASNs, ports, transfer prefixes, and reserved-port strings come from
those fixtures, never from recomputed name hashes. D64 allocation tests cover
missing node and adjacency vars, duplicate loopbacks and ASNs, same-host
port/transfer collisions, unequal or overlapping pools, explicit overrides,
and the accepted case of equal transfers on unrelated hosts.

The locked clan-core `clanTest` module uses its Nix vars executor for VM
suites. It runs shared generators first and per-machine generators afterward,
encrypts test secrets with the harness's fixed test recipient, and merges the
result into a temporary directory. `clan.varsDirectory` and each node's
`clan.core.settings.directory` point at that merged directory, so
`getPublicValue` reads the newly generated values. The merge removes the
source suite's `vars/` tree and replaces it with generated vars. Test vars
are therefore generated during evaluation, and `vm-test <suite>` is all a
suite needs: there is no `update-vars` step. Do not run one and do not commit VM
allocation files or obsolete public-key fixtures. Each run draws fresh values;
routed-fabric prints its allocated addresses at startup and asserts
those exact values with the `ROUTED_FABRIC_ALLOCATED_OK` marker. Other
suites retain explicit address
pins where they exercise override behavior.

## Proving a test refactor faithful

A change to how suites are written (subtest phases, shared k3s/RKE2
bodies, `grep` rewrites) must not change what they test. Prove it before
booting anything:

```bash
nix run .#suite-snapshot -- /tmp/base            # before editing (or in a worktree of main)
# ... edit, git add ...
nix run .#suite-snapshot -- /tmp/after --pin /tmp/base
nix run .#suite-compare -- /tmp/base /tmp/after   # exit 0: every suite faithful
```

- `suite-snapshot` records, per suite, every node's system derivation,
  the rendered test script and the `clan.directory` store path, four
  suites at a time (about 3 GB of evaluation each).
- `--pin BASE` evaluates with each suite's `clan.directory` forced to the
  baseline copy (`VM_SUITE_DIR`, impure, set in
  `flake-parts/clan-tests.nix`). `clan.directory = ./.` copies the whole
  test directory into every node closure, so without the pin any edit in
  that directory changes every node.
- `suite-compare` requires equal node derivations and equal test scripts
  once `with subtest(...)` lines (and the indent under them) and
  `| grep -<flags>q PAT` → `| grep -<flags> PAT >/dev/null` rewrites are
  normalized away. Anything else is printed for review and fails.

Then run the changed suites (`vm-test --all --remote --rebuild`).

## Current suites

- **Every suite is native** (D72): every cluster suite runs on
  `routed-fabric`. Single/join/HA per distro: `single` is a lone spine,
  `join` a spine and a leaf on a netif underlay (the former `join-netif`
  folded in, D78), `ha` and `decider` two spines and a leaf (`ha`: the
  dead manager is a spine; `decider`: the state beacon, the init decider
  and a real rejoin). `data-plane` also runs on a netif underlay (the
  former `data-plane-netif`). `rke2-cis` is the join cluster with
  `profile = "cis"`.
- **FRR failure** (`k3s-frr-failure`, `K3S_FRR_FAILURE_OK`): on the
  `k3s-join` cluster, the spine's bgpd gets SIGKILL; watchfrr restarts
  it, every BGP session (fabric and Cilium) comes back, the leaf's
  routes to the spine's pod /24 and /64 return, and pod pings recover
  in both families (`FRR_BGPD_CRASH_OK`). Then a configuration with a
  line FRR rejects: the reload refuses it but the switch exits 0 (the
  refusal is only in the journal), FRR stays active with the same
  bgpd and the old running config, and sessions and pods stay fine;
  switching back leaves `frr-reload` nothing to change
  (`FRR_BAD_RELOAD_OK`). A real deploy never gets there: the build-time
  `vtysh --dryrun` check (`lib/frr-check.nix`, `checks.frr-conf`)
  fails the build, so the suite's specialisation turns it off.
- **IfState (D61):** live static reconfiguration with apply/check/restore,
  real DHCPv4 and SLAAC/default-route convergence, one persistent DHCP
  client across reapply, and clean `ifstatecli check` output.
- **Generic transport (D58):** a third-party eval overlay proves k3s/rke2
  consume only the generic `node_transport` export and never branch on
  service names; profile validation accepts the one validated profile
  (routed-fabric → native + local-router + internalLoadBalancer/nodePort)
  and rejects every other route exchange; `cilium.helmValues` that set
  tunnel mode or contradict the derived devices/directRoutingDevice/MTU/
  exposure are eval negatives; the Cilium MTU is the minimum interface
  MTU.
- **netif:** multi-instance and multi-link inventories, static and
  DHCP/RA addressing, on-link and policy routes, conflicting-ownership
  and duplicate-default-route eval negatives, MTU derivation, exports,
  and deploy-target behavior.
- **Routed-fabric transport/FRR:** the derived spine/leaf graph — every
  spine pair automatically adjacent, leaves defaulting to all spines,
  explicit per-leaf spine subsets, no mutual lists (no iBGP, no route
  reflectors, no leaf↔leaf peering); eBGP sessions and BFD on both
  sides; RIB versus kernel FIB with no reject routes and no installed IP
  default route unless an explicit policy table requires it;
  **spine/leaf HA = 2 active-active multi-flow ECMP, single-spine
  withdrawal, and failure/restore convergence**; **FRR reload/restart
  with a stable RIB/FIB**; two NAT
  sites with no direct link via reachable spines; next-hop-self from
  spines; leaf non-transit negatives; NAT/outbound-only members; the
  external-transit 0.0.0.0/0 and ::/0 present ONLY in the WireGuard
  crypto ACL, with Internet-SOURCED inbound traffic via spine/border to a
  VIP and its source-policy return path (any installed/accepted default
  route is a negative; NAT borders have no automatic conntrack sharing,
  so existing-flow failover needs a separate state mechanism);
  route-filter negatives; MTU/PMTU.
- **Data plane per distro:** native pod-to-pod without any tunnel or
  overlay on the routed-fabric profile, multi-pool remote routes, Node
  IPAM classless Services at
  fabric scope, ETP-Local candidates, node-bgp owner-only advertisement
  and withdrawal, shared-bgp dual-stack ECMP and single-path
  withdrawal, floating-pool blackhole window, Cilium
  `install-iptables-rules=true` through `iptables-nft`, no legacy
  iptables or kube-proxy rules, and firewall positive/negative exposure.
  Single-path checks handle Linux `ip -j`
  output instead of assuming a `nexthops` array.
- **BGP/foreign router:** private fabric, MikroTik-style FRR fixture,
  upstream-router pools, and node-owned IPv6 pools.
- **ClusterMesh (D60):** full peering remains the DEFAULT within one
  fabric; explicit symmetric selective peers override it within that
  fabric — in the canonical A-B-C shape, B peers with A and C while
  A and C share no state and install no pod routes for each other
  (leaf isolation); cross-cluster pod routes and mirror-Service
  reachability for peering pairs; separate routed-fabric trust domains
  stay isolated (negative); mesh-group uniformity negatives (mixed
  maxConnectedClusters). VM proof covers
  k3s/RKE2 on the native profile: selected edges' authenticated
  health and global-Service backends, A/B/C backend sets, and native
  dual-stack route isolation on non-transit leaves. A dedicated spine carries
  the union leaves consume; that is the eval-visible routed-only exception.
  The full-peering defaults and the external suites also pass on the
  selective-aware resolver (the tunnel twins were removed by D72).
- **ClusterMesh exposure and placement (D60):** native internal
  ClusterMesh (ONE pinned IPv4 VIP locked at host offset `0x79` in the
  `<instance>-fabric` private pool's IPv4 `/24`, explicit
  `lbipam.cilium.io/ips` projection, collision-checked against other pinned
  clan VIPs and pool-contained; NO ClusterMesh IPv6 VIP and NO
  `RequireDualStack` advertisement — the pinned Cilium 1.20.3
  clustermesh-apiserver etcd listens on an IPv4 wildcard with no
  dual-stack listener knob; cert SANs carry published IPv4/DNS endpoints
  only); NodePort
  ClusterMesh, VM-proven by `<distro>-clustermesh-nodeport`
  (`<DISTRO>_CLUSTERMESH_NODEPORT_OK`; it sets `mesh.exposure =
  "node-port"` because `auto` picks the internal LB on the fabric)
  (exactly one apiserver per selected node — Deployment
  replicas = selected count, required hostname anti-affinity +
  nodeSelector — with stable selected node IPv4 addresses + default
  NodePort `32379`, optional explicit override, collision-checked per
  machine,
  maxSurge=0/maxUnavailable=1);
  external class + DNS name (explicit non-clan
  loadBalancerClass, DNS-only name, external DNS name in peers and cert
  SANs, runtime A record); placement selectors (voters/workers/all/labels)
  with clan-declared/generated labels only and zero-match eval negatives;
  LB replica rules (default min(3, eligible), positive ≤ eligible,
  required anti-affinity); auto choosing internal when capable else
  nodePort; unsupported/no-method eval negatives; ETP Local on every
  method. VM proof: `<distro>-clustermesh-external`
  (`<DISTRO>_CLUSTERMESH_EXTERNAL_OK`) for k3s and RKE2.
- **Roles and switches:** exactly two topology roles — `leaf` and
  `spine` (D59); plus the orthogonal
  per-machine `access` switch (`member` default,
  `client`, `admin`) — no `router` role,
  no default-role model. Isolation per access level (client pod-route
  isolation, admin svc/pod/ClusterIP route access, border upstream
  filtering with no automatic admin DNS), spine/border/access
  orthogonality (a border that is not a spine, a spine that is not a
  border), the
  kamrui-h1 single-node k3s + spine topology + access=admin dual-shape,
  and NO member-facing DNS assertions — member DNS is day-2 (D22 amended
  2026-10-25).
- **Network facts and diagrams (D57):** deep evaluation, JSON
  serializability, versioned/secret-free/read-only schema (version 1), parity with
  exports and functional renders, and dynamic-state labeling (nix-unit).
  Planned: a consumer-owned nix-topology wrapper build producing SVGs
  without a nix-topology dependency in clanServices.
- RKE2 CIS (`rke2-cis`) and the PKI sync (`rke2-single`).
- Planned, no suite yet: PKI rotation, a fake CCM, the GitOps SSA no-op
  handoff, distroDefaults, control-domain and read-only credential
  behaviour, MCS-API and the upstream `kubernetes` distro.

## Status evidence

**VM-proven on the final IfState tree:** netif live apply/check/restore;
DHCPv4/default-route and IPv6 SLAAC with one persistent client across live
reapply; routed-fabric transport and spine HA on a
flat underlay; transit tunnels (`routed-fabric-transit`,
`ROUTED_FABRIC_TRANSIT_OK`, T00..T08: an outside client reaches the
owner border through its own tunnel and the reply returns by it, the
fabric's own traffic never uses the tunnel, outside traffic to a fabric
address, past the owner or with our own source is dropped and counted,
the MSS fits the tunnel; D77); the fabric's guard against an outsider on the underlay and a
rogue member (`hostile-fabric`, `HOSTILE_FABRIC_OK`: every verdict has a
positive control that runs the attack without the guard or shows its
packets arrive; D73); the cluster against an
outsider on the node LAN, a fabric leaf outside the cluster, a pod and
a local user (`k3s-hostile`, `rke2-hostile`, `<DISTRO>_HOSTILE_OK`: no
gap, every verdict group with a working positive control; D74); a netif machine against a hostile LAN neighbour
(`netif-hostile`, `NETIF_HOSTILE_OK`: no open port, no redirect or
source route on any link, no answer to a spoofed source, every verdict
group with a working positive control; the RA verdicts that netif step
2 closes are `info` lines; `specs/netif.md` N47);
k3s/RKE2 single/join/HA and native data planes; and the native,
selective and external ClusterMesh variants. Since D72 the tunnel
variants are gone; `<distro>-clustermesh-nodeport` carries the
NodePort exposure on the fabric. The moved, merged and ported suites
need a new run. The selective proofs
include symmetric A↔B and B↔C edges, non-transitive A/C global-Service
isolation, and dual-stack route isolation on non-transit leaves. The
status authority is `specs/data-plane-contract.md` and the area files
under `specs/`. A `proven` status
names its test file and a unique `*_OK` marker that the test prints.
Run logs land in `.vm-tests/<suite>/` and are never committed.

No full-mesh fabric suite exists or is required.
