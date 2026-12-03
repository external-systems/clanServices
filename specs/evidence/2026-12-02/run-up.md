# Run UP: a Cilium patch upgrade under load, 1.20.3 → 1.20.5 (round 6, W3)

- Branch `cilium-upgrade` (clanServices PR, not merged), suite
  `<distro>-cilium-upgrade` (`lib/kube-cluster/tests/vm/upgrade.nix`).
- pkgs PR external-systems/pkgs#50 ships 1.20.3, 1.20.4 and 1.20.5; the
  clanServices branch locks `org-pkgs` to its head `bb4087e`.
- The option `cilium.version` (proposed, SPEC.md D80) picks the release.
  Each node carries the specialisation `upgraded`: the same machine with
  the per-machine seam `clan.kubeClusters.<instance>.ciliumVersion` set
  to 1.20.5. A step is `switch-to-configuration test` of that
  specialisation: a deploy of one machine.
- Topology: `alpha` server (clusterInit, spine), `beta` and `gamma`
  agents (leaves), `outside` a fabric leaf with `access = "client"`
  (Cilium sees it as `world`). Versions: k3s v1.37.1+k3s1, FRR 10.7.1,
  kernel 6.18.59.
- Workload: DaemonSets `web` (labelled `clan.lol/outside=allow`) and
  `quiet` (unlabelled), LoadBalancer Services with ETP Local and
  `outside` in their ranges, a pod loop (`inloop`: every pod to every
  `web` pod and the ClusterIP `web-in`, five times a second), an outside
  loop (each node's NodePort of `web`), a guard loop (each node's
  NodePort of `quiet` and each `quiet` pod directly, three times a
  second), six slow 3 MB downloads per step.

## Runs

| # | Suite | Order | Result | Raw |
|---|---|---|---|---|
| 1 | `k3s-cilium-upgrade` | clusterInit server first (`initLast = false`) | **gap** (failed at the first step, as designed) | `run-up-1.txt` |
| 2 | `k3s-cilium-upgrade` | agents first, clusterInit server last (`initLast = true`) | **pass** (`K3S_CILIUM_UPGRADE_OK`) | `run-up-2.txt` |
| 3 | `rke2-cilium-upgrade` | agents first, clusterInit server last | stopped in the last step on a probe defect (a 340 KB `kubectl get pods -o json` came back garbled through the driver); the upgrade itself had progressed (alpha's and beta's agents Ready on 1.20.5) | build log only |
| 4 | `rke2-cilium-upgrade` | the same, the pod listing filtered with `jq` on the VM | **pass** (`RKE2_CILIUM_UPGRADE_OK`) | `run-up-3.txt` |

## Results

| Question | Verdict | Evidence |
|---|---|---|
| Is the upgrade path 1.20.3 → 1.20.5 possible? | **VERIFIED-VM**, in one order: the agents first, the clusterInit server last | run 2: `UPGRADE_STEP_BETA_OK`, `..._GAMMA_OK`, `..._ALPHA_OK`, `UPGRADE_END_ON_NEW_OK` |
| The airgap risk: the first upgraded server applies the new manifest for the whole cluster; other nodes lack the images | **VERIFIED-VM: a real gap** | run 1, `step-alpha +10s` to `+90s cilium pods`: the operator pods on beta and gamma and Envoy on gamma `ErrImagePull`/`ImagePullBackOff`; beta's new agent stuck in `PodInitializing` (its old agent was deleted); gamma's old agent kept. `step-alpha requests recovered …: NOT within 120 s`: two pods could not reach the ClusterIP `web-in` (one backend of three is on beta) |
| An agent's deploy before the clusterInit server's | **VERIFIED-VM**: it only stages the images; nothing restarts | run 2 `step-beta`, `step-gamma`: the alias unit ends (every new image is on the node), the agent stays on 1.20.3 and Ready; 0 failed requests |
| k3s imports new airgap tarballs on a switch without a restart | **VERIFIED-VM** (k3s) | run 1 `step-alpha switch`: the switch started only `bootstrap-apply` and `image-digest-aliases`; the new agent on alpha was Ready |
| 1. Every Cilium pod on 1.20.5 in the end; `cilium-dbg status` OK | **VERIFIED-VM** (asserted) | run 2: `cilium pods after`, `cilium-dbg status on alpha/beta/gamma: OK` |
| 2. No pod lost its network | **VERIFIED-VM** (asserted, recover ≤ 120 s): measured **0 failed requests** in every step | run 2: `outside loop, whole run`: 3 × 1288 requests, 0 failed; `step-* pod loop`: 0 failed (pod to pod, pod to ClusterIP) |
| 3. The outsider guard (DP-K1) holds during every agent restart | **VERIFIED-VM** (asserted) | run 2: `guard loop, whole run`: 6 targets × 116 tries, 0 connected; the `web` loop on the same NodePorts is the positive control (all answered) |
| 4. BGP sessions back after each step; no FRR abort | **VERIFIED-VM** (asserted) | run 2: every session Established after each step; no `assertion`, `terminated abnormally` or `core dumped` in the log |
| 5. Failed requests during the upgrade | measured: 0 (run 2) | `RECOVER = 120` s is the bound; nothing came near it (recovery after the agent was Ready: 0.5 to 4.2 s) |
| rke2: the same path | **VERIFIED-VM** (asserted): every pod on 1.20.5, `cilium-dbg status` OK on every node, the guard held (6 targets × 126 tries, 0 connected), the outside loop 0 failed of 4200, 18 of 18 long flows | run 4 (`run-up-3.txt`) |
| rke2: pod to pod during the clusterInit server's step | **gap**: 155 failed of 5124 pod-loop requests, all to or from alpha's pods, one span of up to 58 s; beta ↔ gamma and the outside path lost nothing. alpha's Cilium BGP session to its FRR was down 117 s (`::1` Down "NSF peer closed the session" at 494 s, Up at 611 s). FRR keeps a restarting peer's routes for `stalepath-time 60` (rendered by `lib/kube-cluster/frr.nix`), while Cilium advertises `restartTimeSeconds = 120`: alpha's pod block was withdrawn from the fabric about 60 s into the gap, and came back with the session. Our reading from the timing; the 57 s match is close | run 4: `step-alpha pod loop`; the build log's `ADJCHANGE` lines |
| Long TCP flows across agent restarts | **VERIFIED-VM**: 18 of 18 completed (6 per step, 3 MB each) | run 2: `step-* long flows: 6 200:3145728` |
| The init server's own images | **finding**: for about 10 s alpha's new Envoy pod showed `ErrImagePull`, then ran | run 2 `step-alpha +10s cilium pods`: the bootstrap apply raced k3s's import of the new tarballs on the same node |

Upstream issue 49019 (restored endpoints lose label-selected rules,
1.20.2 to 1.20.4) did not show on this path: the guard held at every
agent restart, on 1.20.3 → 1.20.5. The suite restarts each agent once.

## What it means

1. The upgrade works with 0 failed requests and the guard held, but only
   in one order: **every other machine first, the clusterInit server
   last**. The other order breaks an airgapped cluster until every node
   is deployed.
2. The cause is structural: images are per-node airgap tarballs, and only
   the clusterInit server applies the manifest (D40).
3. Smallest fix, proven: the order (no code). Proposed as SPEC.md D80.
4. Better fix, a design choice for the owner: make the wrong order safe.
   Either the clusterInit server's apply of a new release waits until
   every member holds the release's images (a gate in
   `bootstrap-apply`), or every node preloads the next release before the
   version flips (two deploys per upgrade).
5. Small fix found on the way (not built): order `bootstrap-apply` after
   the `image-digest-aliases` unit, so the init server applies the
   manifest only once its own new images are imported.
6. On rke2 the clusterInit server's agent needed about 117 s to get its
   BGP session back, longer than FRR's `stalepath-time 60`. Fix
   proposed (not built): FRR's helper keeps stale routes at least as long
   as Cilium's restart time (`stalepath-time` ≥ `restartTimeSeconds`,
   120), or both lower together. The k3s agents came back within 60 s
   and lost nothing.
7. The xDS mode flip (`ads` → `split`, `cilium-1.20.5.md` §3) cost
   nothing visible: Envoy restarted on every node with 0 failed requests.

## Follow-up (2026-12-02, after the owner's answers)

The owner decided 300 s for both graceful-restart timers. No boot cap.

| # | Suite | Change | Result | Raw |
|---|---|---|---|---|
| 5 | `rke2-cilium-upgrade` (branch `cilium-upgrade`) | Cilium `restartTimeSeconds` and FRR `stalepath-time` both 300 (`lib/kube-cluster/graceful-restart.nix`) | **pass.** The server's session to its own Cilium was down 119 s again (490 s to 609 s) and **0 of 7438 pod-loop requests failed** in that step (run 4: 155 of 5124). Outside loop 0 of 4200, the guard held, 18 of 18 long flows | `run-up-5-rke2-300s.txt` |
| — | `k3s-cilium-upgrade` | the same | every upgrade step passed with 0 failed requests; the run then stopped on a suite defect: the final status check piped into `head` and the writer got SIGPIPE (exit 141) | not kept |
| 6 | `k3s-cilium-upgrade` | the status check reads through `sed` | **pass.** 0 failed: pod loop 3 × about 4600, outside 3897, guard 698 | `run-up-6-k3s-300s.txt` |
| 7 | `k3s-cilium-upgrade-ha-rollback` (branch `probes-2026-12-02-u`) | three servers; `bootstrap-apply` ordered after the image alias unit (R6-2); then a rollback to 1.20.3 in the same order | **pass.** Upgrade: 0 failed requests in every step. A server that is not the clusterInit server only stages images, like an agent. No `ErrImagePull` on the clusterInit server at +10 s (run 2 had one). Rollback: 0 failed requests, the guard held, every pod back on 1.20.3 | `run-up-7-k3s-ha-rollback.txt` |
| 8 | `rke2-cilium-upgrade-ha-rollback` | the same | **pass.** The same results on rke2: 0 failed requests in the upgrade and in the rollback, no `ErrImagePull` | `run-up-8-rke2-ha-rollback.txt` |

What it adds:

1. R6-13 is fixed and proven: one restart time, 300 s. In PR #54.
2. The order rule holds with three servers: every machine except the
   clusterInit server first (servers and agents alike), that server
   last.
3. A rollback is the same procedure with the old release: the same
   order, 0 failed requests. The old images are still on the nodes
   (the deploy of the old configuration stages them again).
4. R6-2's fix (order `bootstrap-apply` after the node's own image
   import) holds on both distros. It is on the probe branch only; it
   belongs in part 2.
5. Not proven: a minor upgrade (no 1.21 release exists yet).

## Probe defects

- Run 3: `cilium_pods()` read a full `kubectl get pods -o json` of
  rke2's kube-system (about 340 KB) through the driver; it came back
  garbled. Run 4 filters with `jq` on the VM. The k3s runs used the
  earlier helper (same behaviour, smaller output).
- none in k3s run 2. Run 1 failed by design (the gap). The suite then
  changed to the proven order (`initLast = true`, the default); the run-1
  order stays available as `initLast = false`.
