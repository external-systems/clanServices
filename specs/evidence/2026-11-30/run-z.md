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
| 3 | probe Z ran to the end; the same stock phase failed after it (a pod IP from before the reboots) | raw: `run-z-3.txt`. **The inhibitor drain holds; the kubelet drains the agent** |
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

## Run 3: drain on `PrepareForShutdown` with a logind delay inhibitor (VERIFIED-VM): fix HELD

Prototype: `kube-drain-watch.service` (servers only, `After=` k3s,
HAProxy) runs `systemd-inhibit --what=shutdown --mode=delay` around a
script that waits for logind's `PrepareForShutdown(true)` (`busctl
monitor`), then cordons, drains (`--timeout=60s`, every kubectl call
`--request-timeout=10s`) and exits (the lock goes). logind
`InhibitDelayMaxSec = 150`. `kube-drain.service` keeps only the boot
step (uncordon when its marker exists). Agent beta: the kubelet's
graceful node shutdown from `agent/etc/kubelet.conf.d`
(`shutdownGracePeriod: 60s`, critical pods 10s).

| Case | Router -> VIP `172.16.1.81` (one replica) | Note |
|---|---|---|
| Z2 server reboot, drain on | **3 failed requests, one gap of 1.7 s**; the pod moved to beta before alpha went down | console: `PrepareForShutdown`, `cordoned`, `drained` 11.5 s later, `lock released`; at boot `marker found`, `uncordoned` |
| Z3 control, kube step off | 470 failed, 160 s | the pod waited for alpha |
| Z4 a PDB blocks the drain | 162 s down (the pod could not leave); the drain gave up at 60 s (`global timeout reached`), the shutdown went on; uncordoned at boot | the strict limit works |
| Z5 a hand cordon | not undone at boot (no marker) | holds |
| Z6 agent: kube-drain units | skipped (no admin kubeconfig) | holds |
| **Z7 agent reboot, kubelet graceful shutdown** | **7 failed requests, one gap of 1.6 s**; the pod moved to alpha | the kubelet holds its own inhibitor ("Kubelet needs time to handle node shutdown"); events `NodeShutdown`: new pods refused |
| Z1 FRR restart on the server | not cordoned; kube units untouched | holds |

Facts:

- logind's delay inhibitor runs the drain **before** systemd stops any
  unit, with the API and the pods still up. An `ExecStop` cannot.
- **The agent needs no admin cert:** the kubelet's graceful node
  shutdown terminates the pods and marks the node not ready, so the
  replacement starts elsewhere (1.6 s gap with one replica). It does
  not honour PodDisruptionBudgets (the server's drain does).
- The log file in `/var/lib` lost lines written during power-off; the
  kernel log (`/dev/kmsg`) kept them. Log to the journal or kmsg.
- `Ctrl-Alt-Del` and `systemctl reboot -i`/`-f` skip logind's
  inhibitors (systemd documents this): a stated limit.

Design input (T18, corrected):

1. Servers: a drain service holds a logind delay inhibitor and drains
   on `PrepareForShutdown` (cordon, drain with a strict timeout,
   marker); a boot step uncordons only when the marker exists.
   `InhibitDelayMaxSec` covers the drain timeout plus margin.
2. **Every node (agents too):** the kubelet's graceful node shutdown
   (`shutdownGracePeriod`, `shutdownGracePeriodCriticalPods`) as the
   floor. The accepted agent limit shrinks to "no PDB-aware drain on
   agents".
3. The FRR step stays the `fabric-drain` unit (`PartOf=frr.service`):
   proven hitless (run S); it runs after the kube step because FRR
   stops after logind releases the shutdown.
