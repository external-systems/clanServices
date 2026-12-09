# Review 2026-12-08, B: Kubernetes services and Cilium

Reviewer B. Tree: `review-2026-12-08` = origin/main a3e7653. pkgs at e1da08d.
Read in full: `lib/kube-cluster/{service,bundle,bootstrap,nixos,firewall,frr,bgp,mesh,vars,assertions,cilium,transport,fabric,flags,host-services,haproxy,cluster-interface,default}.nix`,
`services/{k3s,rke2}/default.nix`, `pkgs/cilium/values.nix`, the 1.20.5
manifest's agent and config parts, the contract rows of my area, `specs/kube.md`
§10, `specs/decisions.md` kube rows. Suites: verdict ids grepped, not booted.

## Score: 80 / 100

The design fits the target well. FRR is the one routing stack. Cilium runs
native routing with BGP v2 on `::1`. LB-IPAM pools are the only address
source. `externalTrafficPolicy: Local` everywhere gives source-keeping ECMP:
Cilium only announces a VIP from nodes with a ready local backend. The guards
are layered: a tcx source filter, a static CCNP file, CEL admission with no
webhook, and a keeper that checks behaviour. The 2026-12-05 items 3–9, 15, 16,
20 and 21 are built. Item 7 was built differently: the re-judge still uses
`replace --dry-run=server` but compares the fields the mutating policies own,
which works. Points are lost on five things:

- Any user who may create Services can make the fabric's `maximum-prefix`
  tear down sessions fabric-wide (B1).
- The documented "writer lost" recovery stops the new init server from
  starting (B2).
- A guard that someone edits is never repaired, and L2 understates this (B3).
- A new option cannot be used for its stated purpose (B4).
- Two options still turn guards off (B5).

Many contract statuses are also stale: two full runs (PR #67 and #69) passed
the verdicts they wait for.

## Findings

### B1 — A tenant can tear down the fabric's BGP sessions with LoadBalancer Services
- aspect: safety · severity: **high**
- evidence:
  - `lib/kube-cluster/bgp.nix:69` derives the fabric pool's IPv6 block
    `"fd11:${toString ciliumId}::/64"`. Every namespace may draw from it
    (`serviceSelector."clan.lol/pool"`).
  - `lib/kube-cluster/fabric.nix:43-45` (`serviceRoutes`):
    `if hostBits >= 30 then perCluster`. A /64 is counted as only
    `maxServiceRoutes = 1024` routes (`services/routed-fabric/default.nix:29`).
  - `routed-fabric/default.nix:860-871`: each fabric session's
    `prefixLimit` is that count plus members, nodes and 16, rounded up to a
    power of two.
  - `frr.nix:226`: `maximum-prefix N restart 5`. `frr.nix:44`: the node's own
    Cilium session is capped at `routeLimit = 4096`.
  - `assertions.nix` `mkPoolAssertions` has no capacity rule.
- why it matters:
  - Each LoadBalancer Service in a shared-bgp pool is one /128 (or /32) on
    every fabric session.
  - With a DaemonSet backend and about 2000 IPv6 single-stack LoadBalancer
    Services, any namespace user goes past the counted limit.
  - FRR then sends CEASE and drops the whole session (both families). Pod
    blocks and member routes go with it, fabric-wide, and the sessions flap
    every 5 minutes.
  - No ResourceQuota or admission rule bounds the count.
  - The same applies to any declared pool larger than the budget.
- fix: bound the address space, not the request rate.
  - Default the fabric IPv6 block to /118 (1024 addresses) or /120 (to match
    the IPv4 /24).
  - Add a pool assertion: the summed size of the shared-bgp and node-bgp
    blocks per family must be at most `maxServiceRoutes`. Then LB-IPAM
    cannot hand out more VIPs than the fabric counted.
  - Make `serviceRoutes` count the real (capped) size and refuse a pool
    over the cap, instead of quietly treating a /64 as 1024.
  - Keep the Cilium `routeLimit` above the fabric budget plus the pod blocks.
- confidence: the mechanism is verified by reading. A probe would confirm
  the effect:
  - Boot `k3s-data-plane`. Create a DaemonSet backend and 2100
    `ipFamilies: [IPv6]` LoadBalancer Services labelled
    `clan.lol/pool: <instance>-fabric`.
  - On the spine, watch `vtysh -c 'show bgp summary'` for `PfxRcd`
    reaching the limit and the session going Idle (MaxPfx). Check
    cross-node pod pings fail.
  - Control: with 500 Services the session stays Established.

### B2 — The "writer lost" runbook stops the new init server from starting
- aspect: safety / usability · severity: **medium**
- evidence:
  - `lib/kube-cluster/nixos.nix:552-558`: the started mark is written by an
    `ExecStartPost` that `mkInitGuard` adds to the distro unit.
  - `service.nix:1595`: `mkInitGuard` is only rendered `lib.mkIf (modeActive && isInit)`.
  - `nixos.nix:513-518`: an etcd directory without the mark means "a failed
    join … Asking the members".
  - `specs/kube.md:469-475` and `documentation/docs/guides/upgrades.md:66-75`
    tell the operator to "move `clusterInit = true` to another server that
    is a Ready etcd member".
- why it matters:
  - A server that was never the init server never wrote `started-<instance>`.
  - Once it becomes `clusterInit`, its new init guard sees etcd data with no
    mark. It asks the members, they all answer `data`, and it refuses with
    exit 1. Its `requiredBy` then blocks the distro unit, so the server
    never comes back.
  - It fails closed (no second cluster), but the documented recovery for a
    lost writer leaves a second server down. The operator only gets out by
    making the rejoin marker, which the docs do not say.
  - Item 3 asked to "CHECK FIRST" exactly this move.
- fix:
  - Write the started mark on every server, not just the init server. Move
    the `ExecStartPost` out of `mkInitGuard` into a module on all servers,
    keeping the `-d etcdDir` test.
  - Add an eval test that a non-init server's unit carries it.
  - Add a VM phase to `<distro>-ha`: flip `clusterInit` to a live member in a
    specialisation; it restarts and stays a member. Control: a member with
    no mark is refused.
- confidence: verified by reading.

### B3 — A guard that someone edits is never repaired; L2 says "for a moment"
- aspect: security · severity: **medium**
- evidence:
  - `bootstrap.nix:431-434`: the keeper only runs `kubectl create -f guards.json`
    ("Never an update").
  - The verify step (`bootstrap.nix:304-353`) only tests `default` and
    `kube-system`.
  - The writer re-applies only at its own start or when the bundle changes
    (`restartTriggers`, `bootstrap.nix:159`).
  - The prune keeps only objects that carry a `clan-bootstrap` manager entry
    (`bootstrap.nix:211`).
  - Contract L2: "can remove the API-side guards for a moment".
- why it matters:
  - An edit to a binding (a `matchResources.namespaceSelector` that leaves
    out one label, or `validationActions: [Warn]` on a policy the verify
    does not probe) passes the verify and stays until the next bundle change.
    That can be months. The CCNPs are safe because their files remain.
  - "Never update" was decided to stop an old generation overwriting a new
    one. The copy is the writer's own, so updating from it carries no such
    risk.
  - The keeper creates restored objects with `kubectl create`, so they carry
    no `clan-bootstrap` manager. If such a guard then leaves the bundle, the
    prune never removes it.
  - The copy is an ordinary ConfigMap in `kube-system`. Write access to it
    is a lower right than deleting admission policies, and nothing checks
    its content.
- fix:
  - The keeper re-applies every guard object from the copy with
    `kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap`.
    This creates absent objects and resets edited ones, and the writer can
    prune what it restored. Log each object that differed ("GUARD DRIFTED").
  - Extend the verify to a namespace that carries an unusual label.
  - Rewrite L2: removing or editing lasts until the next keeper tick;
    deleting the copy stops restores.
- confidence: verified by reading.

### B4 — `network.nativeRoutingCIDRv4` cannot be used: the underlay check hard-codes 10.0.0.0/8
- aspect: usability / safety · severity: **medium**
- evidence:
  - `service.nix:1206-1209`:
    `kube.devices.underlayViolations { … nativeRoutingCidr = "10.0.0.0/8"; }`.
  - `devices.nix:123` checks IPv4 only.
  - The option text (`cluster-interface.nix:69-77`) says to change it
    exactly "when an underlay … uses 10.0.0.0/8".
- why it matters:
  - The operator who needs the option has a 10.x underlay. The assertion
    still refuses that underlay after they move the native range.
  - An underlay inside the new range (for example 100.64/10) is not caught,
    so pods reach it unmasqueraded and lose the replies.
  - IPv6 underlays inside `nativeRoutingCIDRv6` are never checked.
- fix: pass `settings.network.nativeRoutingCIDRv4`, and add the same check
  for IPv6 with `nativeRoutingCIDRv6`. Add a nix-unit case: a 10.x underlay
  with a 100.64/10 native range evaluates, and a 100.64.x underlay is refused.
- confidence: verified by reading.

### B5 — Two options still turn guards off, against DP-K12
- aspect: safety / design · severity: **medium**
- evidence:
  - `cluster-interface.nix` `outsideIngress.policy` (default `true`):
    `bundle.nix:622` renders `clan-outside-to-pods` only
    `lib.optional outsidePolicy`. That drops the file guard and the API
    object, so DP-K1 and DP-K10 go.
  - `bootstrap.apply = false` removes the bundle and the guards keeper
    (`service.nix:1716, 1731`). DP-K12 marks its refusal without a declared
    owner as `planned`.
- why it matters:
  - Decision 4 removed `nodePorts.admission` because one switch turned off
    five guards. `outsideIngress.policy` does the same for the main pod
    guard, with nothing to say who owns it then.
- fix: remove `outsideIngress.policy` (rule 10: no shim). Or replace both
  switches with one typed `guards.dayTwoOwner = "<gitops tool/repo>"`. A
  value then disables both, and the assertion and docs name the owner.
  Build the planned refusal.
- confidence: verified by reading.

### B6 — The Cilium agent, operator, ClusterMesh apiserver and Relay have no resource requests
- aspect: performance / stability · severity: **medium**
- evidence:
  - The 1.20.5 manifest's `cilium-agent` container has no `resources`. Only
    the `install-cni-binaries` init container has them (lines 1765-1771).
    `cilium-operator`, `clustermesh-apiserver`, `hubble-relay` and
    `hubble-ui` have none.
  - `pkgs/cilium/values.nix` sets resources only for Envoy.
- why it matters:
  - A container without a CPU request gets the minimum CPU weight.
  - On a node whose pods saturate the CPU, the agent is starved. It then
    misses the 3/9 s keepalives to FRR (`bgp.nix:178-181`), delays endpoint
    regeneration and lags on policy and identity.
  - A hold-timer expiry is no graceful restart. FRR withdraws the node's pod
    blocks and VIPs fabric-wide.
  - The OOM score is fine (critical priority), CPU is not.
- fix (a pkgs PR):
  - In the profile: agent `requests: {cpu: 200m, memory: 512Mi}` with no CPU
    limit; operator `50m/128Mi`; clustermesh-apiserver and kvstoremesh
    `50m/128Mi`; relay and UI small.
  - Have `validateBundle` require a CPU request on the agent.
- confidence: suspected; needs a probe.
  - In `k3s-data-plane`, run CPU-saturating pods (stress-ng, a request equal
    to the node's allocatable) on one node for 10 minutes.
  - Watch `vtysh -c 'show bgp neighbor ::1'` for resets and
    `cilium-dbg status` latency. Cross-node pod pings must not drop.
  - Repeat with the requests set (control).

### B7 — `clan-no-helm-charts` admits any update of a HelmChart that is being deleted
- aspect: security · severity: low
- evidence: `bundle.nix:1068-1071`:
  `request.operation == 'UPDATE' && has(oldObject.metadata.deletionTimestamp)`.
- why it matters:
  - Item 8 asked only for finalizer removal. This rule also admits spec
    changes, for example `spec.jobImage` or `spec.set`.
  - rke2's helm controller runs the uninstall job for a deleted chart from
    that spec, as a privileged job in `kube-system`.
- fix: add `&& object.spec == oldObject.spec`. Optionally also require that
  the labels and annotations are unchanged.
- confidence: verified by reading. The job-spec effect is the upstream
  helm-controller's behaviour.

### B8 — ClusterMesh apiserver exposure is wider than it needs to be
- aspect: security · severity: low
- evidence:
  - `mesh.nix:322`: `template.metadata.labels."clan.lol/outside" = "allow"`
    opens every port of those pods (etcd 2379, health and metrics) to
    `world`. A fabric member with a hand-made route to a pod address can
    reach them. Only mTLS guards 2379.
  - `mesh.nix:255`: `sourceRanges` admits every cluster of the group, also
    unpeered ones under selective peering.
  - A tenant Service in the fabric pool may request the mesh VIP
    (`lbipam.cilium.io/ips`). The admission `requested` check only requires
    the address to be in the pool (`bundle.nix:983`), so the VIP can be
    squatted while the clustermesh Service is being recreated.
- fix:
  - Instead of the label, render a CCNP that denies `world` to
    `k8s-app=clustermesh-apiserver` on every port but 2379.
  - Build `sourceRanges` from `peerConfigs`, not from the whole group.
  - Add an admission rule: the mesh VIP may only be requested by
    `kube-system/clustermesh-apiserver`.
- confidence: verified by reading.

### B9 — Spoofed namespace labels on pods (Cilium label sanitising) are not proven
- aspect: security · severity: low
- evidence:
  - `bundle.nix:631` selects pods for the host-service guard by
    `io.cilium.k8s.namespace.labels.clan.lol/to-<name> NotIn allow`. The
    comment relies on "a pod label alone does not pass".
  - `io.cilium.k8s.namespace.labels.clan.lol/to-x` is a valid pod label
    key. Whether Cilium drops pod labels with that prefix is not recorded in
    `upstream-facts.md`, and no admission rule refuses it.
- fix:
  - Refuse pod labels starting with `io.cilium.k8s.` in
    `clan-cilium-annotations`. It is cheap and makes the guard independent of
    Cilium.
  - Record the upstream behaviour once with a probe.
- confidence: suspected; needs a probe.
  - In `k3s-hostile` (H10 setup), create a pod labelled
    `io.cilium.k8s.namespace.labels.clan.lol/to-<svc>=allow` in an
    unlabelled namespace and curl the host service.
  - Expect a refusal. Control: the namespace label admits it.

### B10 — The option `nodePorts.allowedSources` names a refused feature
- aspect: usability · severity: low
- evidence:
  - `cluster-interface.nix` `nodePorts.allowedSources` holds the extra
    `loadBalancerSourceRanges`, yet a NodePort is always refused.
  - DP-K3 calls it "the operator's `serviceSources` list".
- fix: rename it `serviceSources.allowed` (or `serviceSources`) with no
  alias, and align `specs/kube.md:73`, the contract and the docs.
- confidence: verified by reading.

### B11 — No runtime proof that kube-proxy is absent on agents
- aspect: safety · severity: low
- evidence:
  - `disable-kube-proxy = true` is set only in `ownedServerConfig`
    (`service.nix:929`). Agents depend on the supervisor passing it to them.
  - No suite checks for a kube-proxy process or `KUBE-SERVICES` chains
    (grep of `lib/kube-cluster/tests/vm`, `services/*/tests`).
  - DP-K15 promises "no kube-proxy".
- why it matters: kube-proxy rules running beside KPR would be silent and
  would bypass the source-range semantics.
- fix: in `<distro>-v6only` (which boots agents), add a verdict that no
  agent or server has a `KUBE-SERVICES` nft chain or a kube-proxy
  process/pod. Control: Cilium's own `CILIUM_*` chains are seen.
- confidence: suspected (upstream propagates the flag, as far as known).

### B12 — The shared admin kubeconfig is `system:masters`, valid 365 days, never renewed
- aspect: security / usability · severity: low
- evidence: `vars.nix:544`: `-subj "/O=system:masters/CN=admin"`;
  `vars.nix:554`: `-days 365`. It is a shared var on every server.
- why it matters:
  - The certificate cannot be revoked (system:masters skips RBAC).
  - It expires quietly after a year. Units use the distro's own kubeconfig,
    so only operators notice.
- fix:
  - Use `O=clan:cluster-admins` and add a `ClusterRoleBinding` to
    `cluster-admin` in the bundle, so it can be revoked by deleting the
    binding.
  - Add an eval warning or a timer that reports expiry 30 days ahead, and a
    runbook line (`clan vars generate --regenerate`).
- confidence: verified by reading.

### B13 — The keeper re-judges every Service on every server every 5 minutes
- aspect: efficiency · severity: low
- evidence: `bootstrap.nix:450-452` runs `get services -A` and a dry-run
  `replace` of the full list on each server's timer.
- why it matters: the API load is (number of servers) × (all Services)
  every 5 minutes. That is harmless now and adds up in large clusters.
- fix: run the re-judge only where the local server holds the
  `kube-controller-manager` lease (one server per tick). Restore and verify
  stay on every server.
- confidence: verified by reading.

### B14 — The pkgs manifest has a duplicate cilium-config key
- aspect: design (pkgs) · severity: low
- evidence: pkgs `manifests/cilium/1.20.5.yaml:162`
  `bpf-lb-source-range-all-types: "false"` and `:398` `… : true` (from
  `extraConfig`).
- why it matters:
  - clanServices only gets `true` because `yaml.nix` keeps the last key
    (validateBundle would throw otherwise).
  - Strict YAML parsers refuse the file, and another consumer may keep the
    first value.
- fix: in pkgs, dedupe the ConfigMap keys after rendering (keep the last)
  and add a check that a rendered manifest has no duplicate keys.
- confidence: verified by reading.

## Contract drift

Two full VM runs passed after the PR #66 statuses were written: PR #67
(51/51 with `--rebuild`, real boots) and PR #69 ("D100, D101, DP-H4 proven:
the VM suites pass"). Every verdict id below exists in a suite
(`hostile.nix`, `ha.nix`, `single.nix`, `data-plane.nix`).

**Statuses that still wait for a full run that already passed:**

| Clause | It says | Should say |
| --- | --- | --- |
| DP-S1 | K73, K74 "wait for full VM run of this round" | `proven` on k3s and rke2 |
| DP-F15 | K95, K97 wait | `proven` |
| DP-F19 | `built`; probe boot | `proven` (K93, K94, K94c/d, K98) |
| DP-K1 | admin/member leaf K80–K82 wait | `proven` (the remote ClusterIP path is SNATed: K80 `info` line; the clause already says "local and direct paths") |
| DP-K10 | K87–K89, K96 wait | `proven` |
| DP-K16 | `built`; probe boot | `proven` (K90–K92) |
| DP-K19 | v6only "waits full VM run" | `proven` |

**Statuses that are `built` although their cited verdicts passed:**

| Clause | Verdicts that passed |
| --- | --- |
| DP-S4 | K57 (status path) |
| DP-K3 | K55 (hostPort) |
| DP-K4 | K58 (status) |
| DP-K13 | K59 (mutation case) |
| DP-K15 | K72 (rke2 finalizer) |
| DP-K27 | K35, K36 |
| DP-K9 | K99 (the owed controls stay owed) |

**Text that is wrong:**

- DP-F21 says "No suite boots leaves of three levels yet". `hostile.nix:10-18,
  378, 385` boots `mallory` (client), `mon` (member) and `admin`, with
  K40 and K80–K82.
- DP-K4 says the allowlist covers `service.cilium.io/*`, `lbipam.cilium.io/*`
  and `io.cilium/*`. The code allows six exact keys and no `io.cilium/*` key
  (`bundle.nix:807-814`). Say "six keys" and list them.
- DP-K3 says "operator's `serviceSources` list". The option is
  `nodePorts.allowedSources` (B10).
- DP-K12 does not list `outsideIngress.policy` as a switch that turns a
  guard off (B5).
- L2 says "for a moment". An edit lasts until the next bundle change (B3).

**Specs and decisions:**

- `specs/kube.md` §10 status: "the one writer and the guard copy: `built`"
  should be `proven` (K87–K89).
- §10 "Writer lost" and `documentation/docs/guides/upgrades.md:66-75` are
  wrong (B2).
- `specs/decisions.md` D85, D86, D87, D88 and D90 are `built`; their suite
  phases passed in the #67/#69 runs, so they should be `proven`.
- `specs/host-services.md:3` says "built in part 2", while DP-K20 and DP-K24
  are `proven`. §9.4 "Open for the plan" and §11 "Build order (proposal)"
  are history in a spec that is meant to hold none.

## Good things to keep

- One implementation (`service.nix`) with thin distro records. The rke2/k3s
  differences really are data.
- Admission is CEL policies with no webhook. They are bound in every
  namespace, cover the status subresources, check `hostPort` on
  `containers + initContainers` (ephemeral containers cannot carry ports),
  and use the upstream regex plus the `io.cilium` aliases.
- The guard CCNPs exist twice: as a static file the agent will not start
  without (`Directory` hostPath), and as an API object.
- Admin leaves are holes in `world` (`fromCIDRSet` except), so CIDR
  selectors never match cluster entities (`policy-cidr-match-mode` is
  unset).
- BGP v2 resources are on `cilium.io/v2`. There is one ClusterConfig and
  PeerConfig per node, and `::1` with extended-nexthop. VIPs are announced
  only by nodes with a ready backend (eTP Local), and FRR spreads ECMP with
  `multipath-relax`.
- GR on the Cilium side equals FRR's `stalepath-time` (one file).
- The datapath check compares what the agent runs (BPF host routing, socket
  LB, netkit, BBR, jiffies) against the profile, on every node.
- `validateBundle` re-checks the static pkgs promises (KPR, native routing,
  no XDP, D100, source ranges on all types, Hubble TLS) at eval.
- Secrets stay out of the store: jq `--rawfile`, mesh and Hubble keys
  applied at runtime, registry passwords from prompts or files, peer Secrets
  hold endpoints only.
- The init decider fails closed. The token stamp gives a clear runbook line.
- The firewall matrix works by source class and every row also requires a
  fabric or pod link. etcd metrics are bound to the fabric address.
