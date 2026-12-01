# Run Z (round 3): the drain units with Kubernetes (T18)

- Branch `probes-2026-11-30-z` (from `probes-2026-11-30-r`). Suite
  `k3s-data-plane`; the R3 phase is replaced by `probe Z`. alpha (k3s
  server, has the admin kubeconfig), beta (agent, has none), the router
  (outsider, curls the VIP every 0.2 s). Prototype `run-z.patch`.
- Workload: Deployment `drainweb`, 1 replica, alpha preferred (not
  required), VIP `172.16.1.81` (fabric pool, ETP Local).
- Owner (2026-12-01): agents have no admin cert, so the unit cannot drain
  them; accepted as a limit (agents: by hand or an outside tool).

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe Z ran to the end; a stock phase after it failed (`beta is gone`: a pod IP from before alpha's reboots) | raw: `run-z-1.txt`. **The kube step did not drain** (below) |
| 2 | failed before the probe: beta's kubelet refused `--shutdown-grace-period` (probe defect: the kubelet takes it only from a config file; k3s reads `agent/etc/kubelet.conf.d`) | not a result |

## Run 1: the kube step as an `ExecStop` (VERIFIED-VM): gap

| Check | Result |
|---|---|
| Z0 units | alpha: `fabric-drain`, `kube-drain` active. beta: `kube-drain` skipped (`ConditionResult=no`: no admin kubeconfig) |
| Z1 FRR restart on alpha | `fabric-drain` ran (`drained`); alpha **not** cordoned; `kube-drain` untouched: **holds** |
| Z2 reboot with the kube step | **no drain**: the pod stayed on alpha; 158 s of failed requests; no `cordoned` line |
| Z3 control (kube step off) | 159 s of failed requests: the same as Z2 |
| Z4 a PDB blocks | `stop: begin` logged, nothing after |
| Z5 a hand cordon at boot | not undone (no marker): **holds** |
| Z6 beta | kube step skipped: **holds** (the accepted limit) |

Cause, from alpha's console at power-off: in the same 0.2 s systemd stops
**every pod container scope and HAProxy** and starts stopping
`kube-drain`. `After=k3s.service` orders only against k3s itself; the
container scopes and HAProxy (the API on loopback) have no order against
the unit. So `kubectl` lost the API and the pods were already going.
An `ExecStop` cannot drain a node.

Design input: drain on `PrepareForShutdown` from logind, holding a
**delay inhibitor** (as the kubelet's graceful node shutdown does):
logind signals before systemd stops any unit and waits until the lock is
released or `InhibitDelayMaxSec` passes (default 5 s; must be raised).
Run 2 tests it, and the kubelet's own graceful node shutdown on the
agent (it needs no admin cert).

Side fact: every power-off of alpha took about 91 s (a 90 s stop timeout
elsewhere), with and without the kube step.
