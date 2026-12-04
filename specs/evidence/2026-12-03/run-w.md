# Run W (2026-12-03): the kube mechanisms that had no VM fact

Probe round before part 2 (owner, 2026-12-03, plan decision P3). The
owner's rule for this round: **the helm controller is not used in any
cluster and stays disabled.**

Three suites on the three-server fixture of `<distro>-ha` (alpha and
beta spines, gamma a leaf; alpha is the clusterInit server), branch
`probes-2026-12-03-w` (from main `4214cb3`). Three boots on euc-hel-0,
all passed. Prototype: `run-w.patch`
(`lib/kube-cluster/tests/vm/probe-guards.py`).

| Run | Suite | Raw lines |
|---|---|---|
| 1 | `probe-guards-k3s` (226 s) | `run-w-1-k3s.txt` |
| 2 | `probe-guards-rke2` (515 s) | `run-w-2-rke2.txt` |
| 3 | `probe-guards-rke2-nohelm` (503 s): run 2 plus six more disabled charts | `run-w-3-rke2-nohelm.txt` |

Versions: k3s v1.37.1+k3s1, rke2 v1.37.1+rke2r1, Cilium 1.20.5.
No daemon abort in any run.

## W1: the helm controller (DP-K15)

### Why it runs today

Nobody chose it. Both services render `disable-helm-controller: true`.

| Distro | What happens | Evidence |
|---|---|---|
| k3s | The flag works. No `helm.cattle.io` CRD exists, a HelmChart cannot be created | run 1: `W1.crds`, `W1.verdict` |
| rke2 | **rke2 has no such flag.** Upstream drops it on purpose (`"disable-helm-controller": dropFlag` in `pkg/cli/cmds/server.go`, v1.37.1+rke2r1), because rke2 installs its own packaged components as HelmCharts. The log says `Unknown flag --disable-helm-controller found in config.yaml, skipping` | run 2: `W1.unknown-flag`, `W1.help` |

And rke2 **uses** it on our clusters today. Our `disable` list names six
charts; rke2 1.37.1 ships more. Run 2 found four HelmCharts, each
installed by a Job of the helm controller (`rancher/klipper-helm`):

| Chart rke2 installed | What it is |
|---|---|
| `rke2-gateway-api-crd` | Gateway API CRDs |
| `rke2-runtimeclasses` | RuntimeClass objects |
| `rke2-security-responder` | Rancher's security responder |
| `rke2-snapshot-controller-crd` | Volume snapshot CRDs |

`rke2-traefik` and `rke2-traefik-crd` are written to the manifests
directory too (no HelmChart object: `ingress-controller: none`).

Control (runs 2 and 3): any HelmChart object gets a Job after 1.3 s; the
job image is on the machine, so it runs in an airgapped cluster too.

### The fix that held (run 3)

rke2 cannot switch the controller off. Two steps make it inert:

1. **Disable every packaged chart.** With all twelve names in `disable`
   the manifests directory is empty, there is no HelmChart, no helm Job
   and no helm pod. Three nodes Ready; W2 to W4 ran on that cluster.
   rke2 accepts every name (it logs "Deleting manifest" for each).
2. **Admission refuses the API group.** One ValidatingAdmissionPolicy
   on `helm.cattle.io`, every resource, CREATE and UPDATE, in every
   namespace; allowed only: an UPDATE of an object that is being
   deleted (the controller removes its finalizer that way).

| Case with the policy | Result |
|---|---|
| Create a HelmChart in `default` | refused |
| Create a HelmChart in `kube-system` | refused |
| Create a HelmChartConfig | refused |
| A HelmChart file dropped into rke2's manifests directory | no object: rke2's own apply is refused too ("Applying manifest … failed") |
| A Job for a refused chart | none within 20 s |
| Delete a HelmChart that existed before the policy | gone after 4.9 s |
| Restart `rke2-server` on a server | active, three nodes Ready, nothing refused in its log |

Run 2 showed why the delete exception is needed: with a plain "refuse
all" policy the controller could not remove its finalizer and the old
object stayed ("handler on-helm-chart-remove … denied").

What stays true: the controller process runs inside rke2 and its two
CRDs exist. It has no object to act on and nobody can give it one
while the policy stands (contract limit L2: a cluster-admin can remove
an admission policy; DP-K10 puts it back).

### New facts met on the way

| Fact | Evidence | For part 2 |
|---|---|---|
| k3s keeps four packaged add-ons with our config: `ccm` (its embedded cloud controller), `gateway-api-crd`, `runtimes`, `rolebindings` | run 1: `W1.manifests`, `W1.addons` | DP-K16 says no cloud controller: render `disable-cloud-controller: true`. Decide `gateway-api-crd` and `runtimes` (plain manifests, no helm) |
| k3s ignores `disable-apiserver-lb` on a server ("Unknown flag … skipping") | run 1: `W1.unknown-flag` | Remove the key from the server config, or check what it was meant to do |
| rke2 ignores `cluster-init` ("Unknown flag … skipping") | runs 2, 3 | Remove the key on rke2 |
| The Gateway API and snapshot CRDs go away with the charts | run 3 | They become day-2 (D39 to D45): whoever installs a Gateway or a CSI snapshotter brings its CRDs |

## W2: the verify step (DP-K11)

A server dry-run create of a forbidden Service (`kubectl create
--dry-run=server`), on every server.

| Case | k3s | rke2 |
|---|---|---|
| LoadBalancer with `0.0.0.0/0` | refused by `clan-service-sources`, 0.5 to 0.7 s, on all three servers | the same |
| NodePort | refused | refused |
| Control: a plain LoadBalancer | admitted, the defaults filled in | the same |
| Objects left behind by the dry-runs | 0 | 0 |
| The binding deleted (the policy object still listed) | the forbidden Service passes after 1.7 s | after 1.5 s |

Verdict: **holds.** A refused dry-run proves the guard by behaviour; a
listed policy does not (the policy was still listed while the guard was
off). The verify unit: the dry-run must be refused and must name the
policy.

## W3: every server restores a guard (DP-K10)

Today only the clusterInit server holds the bundle and the apply unit
(`W3.bundle`: no file and no unit on beta).

| Case | k3s | rke2 |
|---|---|---|
| A non-init server creates what is absent (`kubectl create`, "already exists" ignored) | 0.9 s; the forbidden Service is refused again 0.5 s later | 0.5 s; 1.4 s |
| The pod guard deleted, restored by the third server | restored | restored |
| Cost of one pass with nothing absent | 0.66 s | 0.32 s |
| Cost of a full apply of the guards / of the whole bundle | 1.0 s / 3.0 s | 0.3 s / 1.6 s |
| Two servers apply at once | both exit 0 | both exit 0 |
| The init server's API away; another server restores | open 1.5 s, refused again 1.5 s after the restore | the same (0.3 s, 0.2 s) |
| **Two servers with different bundles** (a rolling deploy): the old server runs a full apply | **the new policy text is overwritten by the old one** | the same |
| The same, the old server only creates what is absent | the new text stays | the same |

Verdict: **holds, with one design rule.** Two different jobs:

- **Apply** (server-side apply and prune of the whole bundle): on a
  deploy, by the server that was deployed. As today, but on every
  server.
- **Restore** (a timer on every server): create the guard objects that
  are absent, never update, never prune. A full apply on a timer would
  let a server that still holds the old bundle undo the new one during
  a rolling deploy.

A pass costs under a second, so a 30 s timer is cheap. Note for rke2:
stopping `rke2-server` does not stop its API (static pods): alpha's own
API still answered.

## W4: Services admitted while a guard was away; defaults by range (DP-K13)

| Case | Result (both distros) |
|---|---|
| A LoadBalancer with `0.0.0.0/0` created while the binding was deleted | admitted, and it stays after the guard is back |
| Re-judge: a dry-run replace of every Service against the live policy | finds exactly that one (`judged=6 refused=1`), 1.3 s (rke2) to 7 s (k3s) |
| Today's defaults | the member /32s and /128s, then the pod CIDRs: a list that goes stale when a member joins |
| A Service whose ranges are the fabric loopback pools, today | refused (the pools are wider than the member list) |
| The same once the allowed set holds the pools | admitted after 0.5 s; `0.0.0.0/0` still refused |

Verdict: **holds.** The restore timer also re-judges (a dry-run replace
per Service) and reports what the policy would refuse. It reports; it
does not delete a Service. Defaults become ranges (pod CIDRs and the
fabric loopback pools), so a join changes nothing.
