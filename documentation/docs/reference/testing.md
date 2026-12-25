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
  `flake-module.nix` (the count is in `specs/testing.md` §1; `vm-test
  --list` prints them); `flake-parts/clan-tests.nix` wraps each in
  clan-core's `clanTest` and hands it to `vmTests.tests`. k3s and RKE2
  suites that test one contract share a body in
  `lib/kube-cluster/tests/vm/<suite>.nix` (`single`, `join`, `ha`,
  `data-plane`, `hostile`, `selective`, `edge`; `join` takes the FRR
  failure phases of `frr-failure.nix` on k3s); the files under
  `services/{k3s,rke2}/tests/vm/` are thin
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
  on the lines after its `with`. The kernel does not fail a partial run
  on what a skipped phase holds (no verdict, a verdict whose control is
  in a skipped phase); a gap, a failed fact or a dead control still
  fails.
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
  distro `Unknown flag`, a Cilium panic or `level=fatal` line). A suite
  that aborts a daemon on purpose says so first:
  `expect_daemon_abort(r"<pattern>")`. The suite end cannot read a
  machine that is down or a boot that is gone, so a suite calls
  `scan_before_stop(machine)` right before every `shutdown()` or
  `crash()`. Keep a hard `assert` where a later step needs the state
  that a check proves.
- **Poll, then judge.** No fixed sleep before a negative verdict: wait
  for the positive side (the UPDATE received, the other Services
  addressed), then judge once.
- **Families.** A verdict covers both address families where its
  clause promises both; a verdict of one family names it in its key.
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

- **TopoLVM** (`specs/topolvm.md`, [TopoLVM volumes](../guides/topolvm.md)):
  two suites of one body, one per scoring kind (D175), each on four
  nodes: the server without a device class, two with a volume group
  and a thin pool, one whose volume group is missing.
  `k3s-topolvm` (`K3S_TOPOLVM_OK`, scoring `capacity`): `lvmd` as a host
  unit, a thick volume on its node, placement and refusal by capacity,
  scoring by the scheduler's `StorageCapacityScoring` gate, online
  expansion, thin over-provisioning up to the ratio, a snapshot
  restored and a clone, an `lvmd` restart and a node reboot, deletion.
  `k3s-topolvm-extender` (`K3S_TOPOLVM_EXTENDER_OK`, scoring
  `extender`): the TopoLVM scheduler, the pod webhook and its
  certificate from the clan vars CA; no cert-manager.

- **A cluster on a site** (`specs/site.md`, [site](../services/site.md)):
  the two cluster suites without a fabric.
  `k3s-native-lan` (`K3S_NATIVE_LAN_OK`): three nodes and a machine
  that is no node on one dual-stack LAN; pods are routed between the
  nodes by Cilium's direct node routes.
  `k3s-native-hcloud` (`K3S_NATIVE_HCLOUD_OK`): three servers against a
  stand-in for a cloud provider (a routed private network with a
  source check and MTU 1450, a public /64 per node, a client on the
  internet). Every node writes its own pod blocks; the provider routes
  the IPv4 blocks, and the suite writes those routes as the cloud
  controller will; IPv6 pods are public.
- **A cluster on a site under attack** (`specs/site.md` §6):
  `k3s-native-hostile-lan` (`K3S_NATIVE_HOSTILE_LAN_OK`): a machine of
  the same LAN that is no member scans the nodes, makes itself routes
  to the pods and Services and forges addresses.
  `k3s-native-hostile-hcloud` (`K3S_NATIVE_HOSTILE_HCLOUD_OK`): the
  internet at the nodes' public addresses and the pods' public IPv6
  addresses, forged sources on the public card, a server of the
  private network that is no node, and Cilium's host policy in audit
  mode, in enforce mode and across an agent restart. Both assert the
  stated limits as they are, so a change that closes one fails the
  suite and asks for new text.
- **The entry of a cluster on a site** (`specs/edge-ecmp.md` §11, §12):
  `k3s-native-edge` (`K3S_NATIVE_EDGE_OK`): three servers of an
  `hcloud` site that are each k3s server, edge border and edge
  backend, against the stand-in provider. The entry spread over all
  three on both families with the client's own address, pod egress,
  the node ports closed on the public link, the gate policy, the host
  policy in audit and enforce mode with BGP and BFD up, and three
  failures with the loss measured: a drain, a backend's death, the
  holder's death.
  `k3s-native-edge-local` (`K3S_NATIVE_EDGE_LOCAL_OK`): the same
  servers with the entry kind `local`. Only the holder of the floating
  address answers, with its own pods and the client's own address;
  without a ready pod it refuses; when it dies the next holder serves.
- **Two sites, linked by their gateways** (`specs/site.md` §5):
  `site-gateway` (`SITE_GATEWAY_OK`): a k3s cluster on an `hcloud`
  site (three servers, all gateways, against the stand-in provider) and
  a k3s cluster on a `lan` site (one gateway), with one WireGuard link
  between the cloud site's holder and the LAN gateway. Pods of each
  cluster reach the other's on IPv4 with their own address; nodes
  reach nodes and get no node port; only WireGuard is on the wire
  between the sites and nothing is tunnelled inside one; IPv6 does not
  cross; the MTU and the MSS clamp; the guards against a machine that
  is no member and against forged senders, with the LAN limit
  measured; the holder's death, with the loss measured, and the LAN
  gateway's death.
- **Every other suite is native on a fabric** (D72): every other
  cluster suite runs on `routed-fabric`. Single/join/HA per distro: `single` is a lone spine,
  `join` the join cluster (a spine and a leaf) on a dual-stack netif
  underlay with two machine classes (the former `join-netif` folded
  in), `ha` and `decider` two spines and a leaf (`ha`: the
  dead manager is a spine, then the writer is lost and another server
  restores deleted guards; `decider`: the state beacon, the init decider
  and a real rejoin). `data-plane` also runs on a netif underlay (the
  former `data-plane-netif`). `rke2-join` runs `profile = "cis"`
  and its CIS phases (`RKE2_CIS_OK`; the former `rke2-cis`).
- **FRR failure** (the last phases of `k3s-join`,
  `K3S_FRR_FAILURE_OK`; the former `k3s-frr-failure`): on the join
  cluster, the spine's bgpd gets SIGKILL; watchfrr restarts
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
- **Transport seam (D58):** a fake-transport eval overlay proves k3s/rke2
  read only the `node_transport` export of the instance named in
  `network.fabric` (D84); profile validation refuses another schema
  version, an empty interface set and a direct-routing device that names
  no interface; `cilium.helmValues` that name a key outside the
  per-cluster facts (D95), or contradict the derived
  devices/directRoutingDevice/MTU, are eval negatives; the Cilium MTU is
  16 bytes under the minimum interface MTU (DP-F16).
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
  spines; leaf non-transit negatives; NAT/outbound-only members; no
  0.0.0.0/0 or ::/0 on any fabric link (public traffic enters by the
  `edge` service, `<distro>-edge`); route-filter negatives; MTU/PMTU.
- **Data plane per distro:** native pod-to-pod without any tunnel or
  overlay on the routed-fabric profile, multi-pool remote routes,
  LB-IPAM pool Services at fabric scope, ETP-Local candidates, node-bgp owner-only advertisement
  and withdrawal, shared-bgp dual-stack ECMP and single-path
  withdrawal, Cilium
  `install-iptables-rules=true` through `iptables-nft`, no legacy
  iptables or kube-proxy rules, and firewall positive/negative exposure.
  Single-path checks handle Linux `ip -j`
  output instead of assuming a `nexthops` array.
- **L7 policy (DP-K27):** `<distro>-hostile` K35: an HTTP rule answers
  `/ok` and refuses `/deny` (403 from Envoy); a DNS rule resolves the
  allowed name only. Both families, same node and across nodes.
  Control: without an L7 rule both pass. K36: a privileged pod that
  marks its packets `0x200` reaches no closed host port, on its own node
  or the other. Control: it reaches the API port its pod range may
  reach.
- **Hubble (D96):** `<distro>-single` K37: Relay lists the node over
  TLS from the group's Hubble CA; the UI answers on its ClusterIP and is
  no other type. `<distro>-clustermesh-selective` CM06
  (`<DISTRO>_CLUSTERMESH_HUBBLE_OK`): each cluster's Relay lists every
  node of its cluster and its peers.
- **Monitoring (D97):** `monitoring` M20: every tier A and tier B job
  is up on every host it reads, and cAdvisor, API server, etcd, FRR,
  WireGuard, systemd and Hubble series arrive. M21: the server reaches
  9962, 9965, 2381, 10250 and 6443 on a node; another fabric member
  reaches none. M22: the metrics certificate reads `/metrics` (TLS
  verified) and lists no pod, Secret or node. M23: Alertmanager opens no
  9094.
- **VIPs seen from the fabric:** a second spine outside the cluster (the
  data-plane router) sees shared-bgp ECMP over both nodes' links,
  node-bgp from its owner only, and the withdrawal when a node dies.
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
  dual-stack route isolation on non-transit leaves, and pods by address:
  peered pairs reach each other's pods, while for the unpeered pair a capture
  on the far node sees no ICMP or UDP packet (a peer's packets are the
  control; CM03, CM04). The same suite (the former
  `<distro>-clustermesh-selective` folded in) boots B with two nodes (the full-peering
  default is nix-unit only: it cannot sit beside selective peers in one
  mesh group): KVStoreMesh ready for exactly the peers (CM01)
  and not ready once a peer's apiserver is gone (CM02), placement `all`
  (two replicas), the VIP over mTLS from every node, ETP Local
  withdrawing and restoring a node's next hop (CM05). The mesh group is
  the fabric (D84). A dedicated spine carries
  the union leaves consume; that is the eval-visible routed-only exception.
- **ClusterMesh exposure and placement (D60, D83):** one exposure, the
  internal VIP: ONE pinned IPv4 VIP at host offset `0x79` of the
  `<instance>-fabric` pool's IPv4 `/24`, explicit `lbipam.cilium.io/ips`
  projection, collision-checked against other pinned clan VIPs and
  pool-contained; no ClusterMesh IPv6 VIP (the apiserver's etcd listens
  on IPv4 only); cert SANs carry the VIP and the DNS name. Placement
  selectors (voters/workers/all/labels) with clan-declared/generated
  labels only and zero-match eval negatives; replica rules (default
  min(3, eligible), positive ≤ eligible, required anti-affinity,
  maxSurge=0/maxUnavailable=1); ETP Local. `node-port` and the external
  exposure were removed (D83, part 2).
- **Roles and switches:** exactly two topology roles — `leaf` and
  `spine` (D59); plus the orthogonal
  per-machine `access` switch (`member` default,
  `client`, `admin`) — no `router` role,
  no default-role model. Isolation per access level (client pod-route
  isolation, admin svc/pod/ClusterIP route access), spine/access
  orthogonality, the
  kamrui-h1 single-node k3s + spine topology + access=admin dual-shape,
  and NO member-facing DNS assertions — member DNS is day-2 (D22 amended
  2026-10-25).
- **Network facts and diagrams (D57):** deep evaluation, JSON
  serializability, versioned/secret-free/read-only schema (version 1), parity with
  exports and functional renders, and dynamic-state labeling (nix-unit).
  Planned: a consumer-owned nix-topology wrapper build producing SVGs
  without a nix-topology dependency in clanServices.
- RKE2 CIS (`rke2-join`) and the PKI sync (`rke2-single`).
- Planned, no suite yet: PKI rotation, a fake CCM, the GitOps SSA no-op
  handoff, control-domain and read-only credential
  behaviour, MCS-API and the upstream `kubernetes` distro.

## Status evidence

**VM-proven on the final IfState tree:** netif live apply/check/restore;
DHCPv4/default-route and IPv6 SLAAC with one persistent client across live
reapply; routed-fabric transport and spine HA on a
flat underlay; edge ECMP (`<distro>-edge`: an entry spread over every
backend, the client's address kept, replies by the holder, forged inside
sources dropped at the border, no state for entry traffic, the MSS
clamp, a backend cut within the BFD bound); the fabric's guard against an outsider on the underlay and a
rogue member (`hostile-fabric`, `HOSTILE_FABRIC_OK`: every verdict has a
positive control that runs the attack without the guard or shows its
packets arrive; D73); the cluster against an
outsider on the node LAN, a fabric leaf outside the cluster, a pod and
a local user (`k3s-hostile`, `rke2-hostile`, `<DISTRO>_HOSTILE_OK`: no
gap, every verdict group with a working positive control; D74); a netif machine against a hostile LAN neighbour
(`netif-hostile`, `NETIF_HOSTILE_OK`: no open port, no redirect or
source route on any link, no answer to a spoofed source, no LLMNR (N55), every verdict
group with a working positive control; the RA verdicts that netif step
2 closes are `info` lines; `specs/netif.md` N47);
k3s/RKE2 single/join/HA and native data planes; and the native,
selective and external ClusterMesh variants. Since D72 the tunnel
variants are gone; since D83 the NodePort exposure is gone too. The moved, merged and ported suites
need a new run. The selective proofs
include symmetric A↔B and B↔C edges, non-transitive A/C global-Service
isolation, and dual-stack route isolation on non-transit leaves. The
status authority is `specs/data-plane-contract.md` and the area files
under `specs/`. A `proven` status
names its test file and a unique `*_OK` marker that the test prints.
Run logs land in `.vm-tests/<suite>/` and are never committed.

No full-mesh fabric suite exists or is required.
