# Probe 2: kube-guards

- Date: 2026-11-29. Base: main at 07b4427. Nothing merged. Worktree removed at the end.
- Versions booted: k3s `v1.37.1+k3s1`, Cilium 1.20.3, rke2 of the pin (CIS run).
- Probe code: `probe2-kube-guards.patch` (applies to 07b4427).
- Raw FINDING lines (complete, one file per VM run):
  - `probe2-kube-guards-k3s-hostile.txt` (run 1, 176 lines)
  - `probe2-kube-guards-rke2-mesh-cis.txt` (run 1, 51 lines)
  - `probe2-kube-guards-k3s-hostile-run2.txt`, `probe2-kube-guards-k3s-probe-open.txt`,
    `probe2-kube-guards-rke2-mesh-cis-run2.txt` (run 2: see "Status of runs")
- Actors: `mallory` = fabric leaf outside the cluster, with a forced route and its own guard removed.
  `outsider` = host on the node LAN. `alpha` = server + spine. `beta` = agent + leaf.

## Status of runs

| Run | Suite | State |
|---|---|---|
| 1 | `k3s-hostile` (probe2 phases) | done, results below |
| 1 | `rke2-probe-mesh-cis` | done (probe ran; a later stock phase failed, see KUBE-6) |
| 2 | `k3s-hostile` (probe4 phases: KUBE-5 reach, KUBE-9/10 clean, KUBE-7, manifests again) | done, see "Run 2 results" at the end |
| 2 | `k3s-probe-open` (Traefik, admission plugins off) | done, see the end |
| 2 | `rke2-probe-mesh-cis` (KVStoreMesh attribution + fix) | done, see the end |
| 3 | `k3s-clustermesh` (KVStoreMesh without CIS: baseline + fix) | done, see the end |

Sections marked **(run 2 pending)** get their lines when run 2 ends.

## Summary table (final)

| Id | Verdict | Fact | Fix probed | Held? |
|---|---|---|---|---|
| KUBE-1 | VERIFIED-VM | gap proven in part 1 | VAP allowlist of Cilium annotation keys | yes (14 cases, CREATE and UPDATE) |
| KUBE-4 | VERIFIED-VM | ETP Cluster: a front on another node hides the source; unlabelled backend reached | ETP Local; VAP requires it; MAP defaults it | yes, all three |
| KUBE-2 | VERIFIED-VM | deleted guards never return; pod open after 1.1 s; no warning | `static-cnp-path` (pod guard); manifests dir (restores in 9 to 11 s); lock VAP | first two yes; lock holds for the CCNP only |
| KUBE-3 | VERIFIED-VM + eval | 28 of 30 dangerous keys pass; one flag removes the Service guard, objects still listed | none (inventory delivered) | – |
| KUBE-5 | VERIFIED-VM | open Services accepted in kube-system; mallory reaches the pod; k3s Traefik is open | clan rules bound to kube-system; exemption by user | yes; the bundle's own Services need no exemption |
| KUBE-6 | REFUTED as stated; new fault VERIFIED-VM | CIS boots, pod traffic crosses; KVStoreMesh is 0/2 connected with AND without CIS | identity rule: no. Admit the fabric link range: yes (6.2 s) | see MESH-1 |
| KUBE-9 | VERIFIED-VM | related ICMP errors reach an unlabelled pod over a fabric link; over the node LAN every reply is dropped by the nft guard | – | spec line needed |
| KUBE-10 | VERIFIED-VM | nft guard: 0 of 19 (v4) and 0 of 21 (v6) kinds pass. Policy guard: only IPv4 "fragmentation needed" passes | – | one stated limit |
| KUBE-7 | VERIFIED-VM + eval | only the init server applies; defaulted Services keep the old member list | – | – |
| item 9 | VERIFIED-VM | rke2 ignores `disable-helm-controller`; a HelmChart got its Job in 3.3 s | – | – |
| MESH-1 (new) | VERIFIED-VM | KVStoreMesh never connects in any ClusterMesh: its source is a fabric link address, refused by the Service's ranges | add the link range to the ranges | yes |
| NEW-1 | VERIFIED-VM | two annotations turn Cilium's source check off: a pod forges any source | refuse `config.cilium.io/*` | not probed |
| NEW-2 | VERIFIED-VM | a Service admitted while admission was gone stays open after the restore | re-judge existing Services | not probed |
| NEW-3 | VERIFIED-VM | a pod label change acts after 12 to 36 s; a policy change after 1 to 3 s | – | – |
| NEW-4 | VERIFIED-VM | admission policies are not judged by admission policies | – | – |
| TOOL-9 | VERIFIED-VM | `VM_PHASES` crashes on a skipped subtest whose body starts with `try:` | first statement `pass` | yes |

NOT-RUN: the UDP listener check of the port matrix (helper unit died; scans show no answer);
manifests dir on rke2 and with three servers; a reconcile timer under a Lease (not built);
`static-cnp-path` with a read-only NixOS directory; MAP/VAP on rke2.

Sections 1 to 9 were written after run 1. Lines marked "(run 2 pending)" are answered in the
"Run 2 results" and "Run 3" sections at the end; where they differ, the later section wins.

## 1. KUBE-1: Cilium annotations on Services. VERIFIED-VM, fix HELD

Cilium 1.20.3 annotation keys (`pkg/annotation/k8s.go` at tag v1.20.3). On a **Service**:

- `service.cilium.io/`: `global`, `global-sync-endpoint-slices`, `shared`, `affinity`,
  `lb-algorithm`, `node` (label), `node-selector` (label), `type`, `src-ranges-policy`,
  `proxy-delegation`, `forwarding-mode`.
- `lbipam.cilium.io/`: `ips`, `sharing-key`, `sharing-cross-namespace`.
- Aliases with the prefix `io.cilium/`: `global-service`, `shared-service`, `service-affinity`,
  `lb-ipam-ips`, `lb-ipam-sharing-key`, `lb-ipam-sharing-cross-namespace`.
- Upstream's own match for "a Cilium annotation": `^([A-Za-z0-9]+\.)*cilium.io/`.

Not on Services but the same class of risk (see NEW-1): `config.cilium.io/delegate-source-ip-verification`
(namespace), `config.cilium.io/disable-source-ip-verification` (pod), `policy.cilium.io/no-track-port`,
`network.cilium.io/no-track-host-ports`, `ipam.cilium.io/*` (pod, namespace), `cec.cilium.io/*`.

Fix probed: one ValidatingAdmissionPolicy. Keys that match
`^([A-Za-z0-9-]+[.])*cilium[.]io/` or start with `io.cilium` must be in the allowlist
(`lbipam.cilium.io/ips`, `lbipam.cilium.io/sharing-key`, `service.cilium.io/global`, `shared`,
`affinity`, `global-sync-endpoint-slices`). The message names the refused keys.

Evidence:
```
KUBE1 fix: the policy acts: after 2.4 s
KUBE1 fix: create a Service with no annotation: rc=0
KUBE1 fix: create a Service with a foreign annotation example.com/owner: rc=0
KUBE1 fix: create a Service with allowlisted lbipam.cilium.io/ips: rc=0
KUBE1 fix: create a Service with allowlisted service.cilium.io/global: rc=0
KUBE1 fix: create a Service with service.cilium.io/src-ranges-policy=deny: rc=1 ... denied request: Cilium annotations not on the allowlist: service.cilium.io/src-ranges-policy
KUBE1 fix: ... service.cilium.io/type=NodePort: rc=1 | forwarding-mode=dsr: rc=1 | proxy-delegation: rc=1 | node=alpha: rc=1
KUBE1 fix: ... the alias io.cilium/lb-ipam-ips: rc=1 | io.cilium/global-service: rc=1
KUBE1 fix: ... an unknown x.cilium.io/new: rc=1 | cilium.io/new: rc=1
KUBE1 fix: ... a look-alike notcilium.io/x: rc=0
KUBE1 fix: UPDATE adds src-ranges-policy to the existing Service web: rc=1
KUBE1 fix: UPDATE adds a foreign annotation to web: rc=0
KUBE1 fix: kube-system (outside the binding) with src-ranges-policy=deny: rc=0
KUBE1 the Cilium annotations the cluster's own Services carry: [{"ns":"kube-system","name":"clustermesh-apiserver","keys":["lbipam.cilium.io/ips"]}]
```

Meaning and side effects:
- The allowlist holds for CREATE and UPDATE, for aliases and for unknown future keys.
- `kube-system` stays outside when the binding copies today's selector: the deny annotation is
  accepted there (same gap as KUBE-5).
- The only Cilium annotation the bundle itself sets is `lbipam.cilium.io/ips` (ClusterMesh API).
- `service.cilium.io/node` and `node-selector` are **labels**, not annotations: a real rule must
  judge `metadata.labels` too. Not probed.
- Open: is `lbipam.cilium.io/ips` safe for a tenant (it picks an address of a pool)? It is on the
  allowlist only because the bundle uses it. A stricter list would allow it in kube-system only.

## 2. KUBE-4: externalTrafficPolicy. VERIFIED-VM, fixes HELD

Setup: Service `p4`, type LoadBalancer, ranges = mallory, backend `web` on beta only, UNLABELLED.

Gap reproduced (ETP Cluster):
```
KUBE4 ETP Cluster, backend UNLABELLED: mallory to the NodePort on alpha (no backend there) (192.168.77.1:32144): rc=0 (succeeded); SYN sources inside pod web on beta: ['192.168.77.1']
KUBE4 ETP Cluster, backend UNLABELLED: mallory to the NodePort on beta (the backend's node): rc=1 (timed out); SYN sources: []
KUBE4 ETP Cluster, backend UNLABELLED: mallory to beta's LoadBalancer address, port 8091 (the spine relays it): rc=0
KUBE4 identity of the sources on beta (ipcache): 192.168.77.1 identity=7 | 192.168.77.3 identity=9
```
- The front on alpha forwards with alpha's address. The pod sees a cluster node, not `world`. The label gate does not hold.
- A LoadBalancer address of beta is served by the spine (first Cilium node on the path): same result.
- `internalTrafficPolicy: Local` does not help: `ETP Cluster with internalTrafficPolicy Local ... rc=0 ... SYN sources ['192.168.77.1']`.

ETP Local holds:
```
KUBE4 p4 under ETP Local: LoadBalancer addresses 192.168.77.2; healthCheckNodePort '30733'
KUBE4 ETP Local, backend UNLABELLED: mallory to the NodePort on alpha: rc=1; on beta: rc=1; SYN sources: []
KUBE4 control: ETP Local, backend LABELLED, mallory to the NodePort on beta: connected after 31.3 s
KUBE4 ETP Local, backend LABELLED: NodePort on alpha (no backend): rc=1 (timed out); NodePort on beta: rc=0; SYN sources inside pod web: ['192.168.77.3']
KUBE4 ETP Local, backend LABELLED: mallory to beta's LoadBalancer address through the spine (no backend there): rc=1
KUBE4 ETP Local, backend LABELLED: mallory's IPv6 address (not in the ranges): rc=1
KUBE4 ETP Local: a member (beta) to the NodePort on alpha, which has no backend: rc=0
KUBE4 ETP Local: a pod to the NodePort on alpha, which has no backend: rc=0
```
- Source preserved. The gate holds on every node. A node without a backend drops (timeout, no reset).
- Node IPAM lists only the nodes with a backend (address list went from both nodes to beta).
- Members and pods still reach every front (translated at `connect()`): ETP Local judges outside sources only.
- **Limit:** a LoadBalancer address of a leaf, reached through a Cilium spine without a backend, is dropped
  on the spine even for an allowed, labelled case. With a backend on every node (the owner's ingress shape)
  it works, and the **spine's own backend** answers, with the true source:
```
KUBE4 ETP Local, a backend on every node, UNLABELLED: NodePort on alpha rc=1; on beta rc=1; LB address through the spine rc=1
KUBE4 ETP Local, a backend on every node, LABELLED: NodePort on alpha rc=0 sources ['192.168.77.3']; on beta rc=0 sources ['192.168.77.3']
KUBE4 ... LABELLED: mallory to beta's LoadBalancer address, port 8092, through the spine: rc=0; SYN sources in web on beta: []; in hostile-alpha on alpha: ['192.168.77.3']
```

Health-check node port:
```
KUBE4 healthCheckNodePort 30733 on alpha, asked on its loopback: {"localEndpoints":0} | HTTP 503 | LISTEN *:30733 users:(("cilium-agent"...
KUBE4 healthCheckNodePort 30733 on beta, asked on its loopback: {"localEndpoints":1} | HTTP 200
KUBE4 healthCheckNodePort asked by a member on alpha's node address: HTTP 000; by mallory: HTTP 000; by the outsider: HTTP 000
```
- The Cilium agent listens on `*:<port>` on every node (a host socket). The node firewall has no row for it: nobody but the node reaches it. Safe; an outside load balancer could not use it without a firewall row.

`internalTrafficPolicy: Local` (ClusterIP): `a pod on the backend's node rc=0; a pod on the other node rc=1; the other node's host rc=1`. It is about in-cluster clients only.

`loadBalancerSourceRanges`: judged on the node that serves the front, both modes. With ETP Local the ranges and the pod label both see the true source.

BGP address (pool `owned`, `node-bgp`, owner alpha, class `io.cilium/bgp-control-plane`):
```
KUBE4 BGP address 192.0.2.144, ETP Local, the backend on beta (not the owner): alpha's FRR: % Network not in table ;; Cilium on alpha advertises: [] ;; Cilium on beta advertises: [] ;; mallory: Network is unreachable
KUBE4 BGP address 192.0.2.144, ETP Cluster, the backend on beta: Cilium on alpha advertises 192.0.2.144/32 ... mallory connects, backend UNLABELLED: rc=0; SYN sources inside web on beta: ['192.168.77.1']
KUBE4 BGP address 192.0.2.144, ETP Local, the backend on alpha (the owner): advertised by alpha; mallory connects, backend UNLABELLED: rc=1
KUBE4 control: ... ETP Local, backend on alpha LABELLED: connected after 12.1 s; SYN sources inside the pod: ['192.168.77.3']
```
- Cilium announces a VIP with ETP Local **only from a node that has a backend**. With an owner-only pool the VIP exists only while the owner has a backend. No backend on the owner: no route at all (fail closed).
- With ETP Cluster the owner announces always and hides the source (same gap).

Admission mechanism:
```
KUBE4 api-resources: mutatingadmissionpolicies admissionregistration.k8s.io/v1 ... validatingadmissionpolicies v1
KUBE4 feature gate metrics: kubernetes_feature_enabled{name="MutatingAdmissionPolicy",stage=""} 1
KUBE4 fix: the validating policy acts: after 2.4 s
KUBE4 fix: validating only, LoadBalancer with no externalTrafficPolicy field: rc=1 ... must set externalTrafficPolicy: Local
KUBE4 fix: validating only, externalTrafficPolicy Cluster: rc=1 | Local: rc=0 | a ClusterIP Service: rc=0
KUBE4 fix: validating only, any UPDATE of an existing ETP Cluster Service: rc=1
KUBE4 fix: the mutating policy acts: after 2.5 s
KUBE4 fix: mutating + validating, no field: rc=0; stored externalTrafficPolicy='Local' healthCheckNodePort='31895'
KUBE4 fix: mutating + validating, externalTrafficPolicy Cluster: rc=0; stored 'Local' healthCheckNodePort='32507'
KUBE4 fix: mutating + validating, an UPDATE of the existing ETP Cluster Service web: rc=0; stored 'Local' healthCheckNodePort='30970'
```
- MutatingAdmissionPolicy is served as `v1` and on by default in the pinned Kubernetes (1.37). The repo already uses it.
- REQUIRE works (VAP). DEFAULT works (MAP, JSONPatch `add /spec/externalTrafficPolicy`). The MAP also
  **rewrites an explicit `Cluster` to `Local`** and converts an existing Service on its next update.
- Side effects: validating alone blocks every later update of an existing ETP Cluster Service (labels, annotations)
  until it is fixed; with the MAP it is converted silently on the next write. Each converted Service gets a
  `healthCheckNodePort`. Open decision: silent rewrite of an explicit `Cluster`, or refuse it.
- Not probed on rke2 (same Kubernetes minor is expected; check `kubectl api-resources` there).

## 3. KUBE-2: the guards are API objects applied once. VERIFIED-VM

Eval (nix-unit probe `test_probe2`): only the init server has the apply unit and the bundle file.
```
whoApplies: alphaInit: units [k3s-k3s-bootstrap-apply, k3s-k3s-clustermesh-secrets], etc [clan-bootstrap/k3s/bundle.yaml]
            betaServer (role server): units [], etc []     gamma (agent): units [], etc []
applyOff (bootstrap.apply = false): units [k3s-k3s-clustermesh-secrets], etc [], no failed assertion, warnings []
```
- `bootstrap.apply = false`: no bundle, no guard, **no assertion and no warning**. The ClusterMesh secrets unit still exists.

Delete as cluster admin:
```
KUBE2 before: both guards in place: mallory to the unlabelled pod on alpha: rc=1; to the NodePort of p4 on beta: rc=1
KUBE2 delete the CCNP as the cluster admin: deleted
KUBE2 without the CCNP: mallory connects to the unlabelled pod on alpha: after 1.1 s
KUBE2 without the CCNP: pod on alpha rc=0; NodePort of p4 on beta (ETP Local, unlabelled backend) rc=0
KUBE2 the CCNP comes back by itself within 150 s: None (never); apply unit: active, exited, success
KUBE2 delete the admission policies as the cluster admin: 4 objects deleted
KUBE2 without the admission policies: a NodePort Service is admitted: after 0.2 s
KUBE2 without the admission policies: a LoadBalancer Service without ranges: rc=0; stored ranges=''
KUBE2 both guards gone: mallory to the NodePort of the open Service on alpha: rc=0; on beta: rc=0
KUBE2 the admission policies come back by themselves within 90 s: None (never)
KUBE2 a restart of the apply unit: rc=0; took 11.7 s; CCNP and policies present
KUBE2 after the restore: the pod on alpha refuses mallory after 3.0 s; a NodePort Service is refused after 0.2 s
KUBE2 after the restore: the Service admitted in the gap, NodePort on alpha: rc=0; on beta: rc=1; stored ranges=''
```
- Nothing restores a deleted guard. The apply unit stays "active (exited), success". Open in about 1 s.
- **NEW-2:** a Service created while admission was gone keeps no ranges after the restore, and its front on a
  node without a backend still hands mallory to the unlabelled pod (ETP Cluster). A reconcile must also
  re-judge the Services that exist (list + dry-run, or a controller), not only put the policy back.

First-boot window (run 1 timeline, UTC):
```
admission policy + binding created 23:04:31 (apply unit started 23:04:29)
cilium DaemonSet created 23:04:31; node alpha registered 23:04:52
CCNP CRD created 23:05:03; CCNP clan-outside-to-pods created 23:05:12
first pod with its own network (coredns) started 23:05:10; agents ready 23:05:13 (beta), 23:05:17 (alpha)
suite pods started 23:05:17 to 23:05:20; apply unit finished 23:05:31
```
- Admission is in place before the node registers: no Service can slip in ahead of it, as long as the unit's first apply succeeds.
- The CCNP needs Cilium's CRD, which the operator creates at run time. Here it landed 2 s after the first pod
  was started and before the agents were ready. That order is luck, not a contract: the unit waits up to
  15 min for the CRD, and pods run meanwhile. An outsider reaches such a pod only through a Cilium device
  (the fabric links; the nft table still guards the LAN).
- A failed first apply (API slow, 12 starts an hour) leaves the cluster running with no guard.

Mechanisms probed:

**(d) `static-cnp-path`: HELD. Best candidate for the pod guard.**
- Part 1's "no such flag" was a wrong grep. The flag exists in 1.20.3 (`pkg/policy/directory/cell.go`,
  doc `security/policy/disk-based.rst`), supports CNP and CCNP, watches the directory with fsnotify.
```
KUBE2 (d) hive: policy-directory-watcher ... StaticCNPPath: (string) ""
KUBE2 (d) agent log: --static-cnp-path='/var/run/cilium/static-cnp' ... "Directory policy watcher started"
KUBE2 (d) static policy loaded, the API object still there: pod rc=1; NodePort rc=1
KUBE2 (d) static policy loaded, the API object DELETED: pod on alpha rc=1; NodePort of p4 on beta rc=1
KUBE2 (d) control: the labelled pod answers mallory under the static policy alone: connected after 25.2 s
KUBE2 (d) the static file removed, no API object: pod rc=0; NodePort rc=0
```
- A file on the node (`/var/run/cilium/static-cnp/guard.yaml`, set through `cilium-config` key
  `static-cnp-path`) guards with no API object. A cluster admin cannot delete it through the API.
  The label opt-in still works. Removing the file opens again (control).
- `/var/run/cilium` is already a hostPath of the agent, so no extra mount was needed. It is tmpfs:
  a real design needs a NixOS-owned directory (`/etc/...`) mounted read-only, on **every** node.
- From source (not run): a missing directory or an unparsable file at agent start is `logging.Fatal`
  (the agent does not start: fail closed, loudly). A bad file written later is only logged. File names
  must be DNS-1123 and end in `.yaml`. Policies show `source: directory` in `cilium policy get`.
- Limits: `cilium-config` is itself an API object (an admin can drop the key and restart agents).
  It does not cover the admission policies.

**(a) the distro's manifests directory: restores a deleted object.**
```
KUBE2 (a) a manifest dropped into the directory is applied: after 9.2 s; addon checksum ...
KUBE2 (a) both objects deleted: restored by the deploy controller within 100 s: 16.0
KUBE2 (a) the manifest file removed: the objects 25 s later: still present
```
- A deleted CCNP copy and ConfigMap were back after 16 s. One sample; timings for a VAP, a second
  round, and a changed (not deleted) spec are **(run 2 pending)**.
- Removing the file does not delete the objects (no prune): the service needs its own prune.
- From source (`pkg/deploy/controller.go`): the loop runs every 15 s on the server that holds the
  controller lease; files with mtime after 1970 are re-read only on change, store files (mtime 1) every pass.
- k3s creates `server/manifests` with its own files (`ccm.yaml`, `rolebindings.yaml`, ...), mode 0700.
- Not probed: rke2 (same controller, directory `/var/lib/rancher/rke2/server/manifests`), several servers.
- Concern: the file is applied with wrangler apply, not server-side apply; the CRD race (CCNP before
  Cilium's CRD exists) was not probed in this mechanism.

**(c) a VAP that refuses UPDATE/DELETE of the guards: HOLDS for the CCNP only.**
```
KUBE2 (c) the lock acts (a ConfigMap as the control): after 2.3 s
KUBE2 (c) the admin deletes the CCNP (server dry run): rc=1 denied | the user clan-bootstrap: rc=0
KUBE2 (c) the admin updates the CCNP (server dry run): rc=1 denied
KUBE2 (c) the admin deletes the validating policy: rc=0 | the binding: rc=0 | the mutating policy: rc=0 | the lock's own binding: rc=0
KUBE2 (c) the apply unit (the admin kubeconfig) under the lock: rc=1 after 2.6 s (unit failed)
```
- **NEW-4:** admission policies are never judged by admission policies (Kubernetes exempts them to avoid
  lockout). A VAP cannot protect a VAP, a MAP or a binding. Only RBAC could, and a cluster admin has it all.
- The lock needs its own identity for the bundle: today the unit uses the admin kubeconfig
  (`system:admin`), so the lock stopped the unit itself.

**(b) reconcile on every server:** not built. Facts for it: one full apply takes 11.3 to 12.3 s (three
samples), is idempotent (server-side apply), and closes the pod guard 3.0 s after it lands. Only the
init server has the unit and the bundle today. No Lease is needed for correctness (SSA with one field
manager), only to avoid N servers pruning at once.

`bootstrap.apply = false`: confirmed by eval, no guard and no warning.

Recommendation from the facts: pod guard as node state (`static-cnp-path`, every node, asserted by a
unit); admission policies reconciled by every server on a timer plus a verify step that fails loudly;
re-judge existing Services after any gap.

## 4. KUBE-3: `configOverrides` is a denylist. VERIFIED by eval. VM proof (run 2 pending)

nix-unit probe `tests.systems.x86_64-linux.k3s.test_probe2` (server role). Of 30 keys tried, only two
are refused (`disable-network-policy`, `secrets-encryption`: the service renders them). These pass into
`config.yaml`:

`data-dir`, `write-kubeconfig-mode = "0644"`, `node-name`, `node-external-ip`, `bind-address = 0.0.0.0`,
`advertise-address`, `datastore-endpoint`, `egress-selector-mode`, `embedded-registry`, `enable-pprof`,
`etcd-expose-metrics`, `supervisor-metrics`, `protect-kernel-defaults = false`, `tls-san-security = false`,
`kubelet-certificate-authority`, `disable-cloud-controller`, `node-taint`, `flannel-iface`,
`kube-proxy-arg`, `kube-controller-manager-arg = [bind-address=0.0.0.0]`,
`kubelet-arg = [anonymous-auth=true, authorization-mode=AlwaysAllow, read-only-port=10255]`,
`kube-apiserver-arg = [disable-admission-plugins=ValidatingAdmissionPolicy,MutatingAdmissionPolicy, anonymous-auth=true, authorization-mode=AlwaysAllow]`
(appended after the service's six flags).

Keys the service renders today (k3s server): `agent-token-file`, `cluster-cidr`, `cluster-init`, `disable`,
`disable-apiserver-lb`, `disable-helm-controller`, `disable-kube-proxy`, `disable-network-policy`,
`flannel-backend`, `https-listen-port`, `kube-apiserver-arg`, `node-label`, `resolv-conf`,
`secrets-encryption`, `service-cidr`, `tls-san`, `token-file`.

Inventory of every `configOverrides` use (for the typed-option design):

| Where | Key | Purpose |
|---|---|---|
| `services/{k3s,rke2}/tests/eval-tests.nix` `test_configOverridesDenied` | `token`, `tls-san` (refused), `kubelet-arg = ["max-pods=200"]` (allowed) | the denylist test |
| same files, `test_podSecurityAndAudit` | `kube-apiserver-arg = ["request-timeout=2m"]` (merged), `["audit-log-maxage=1"]` (refused) | merge order test |
| `lib/kube-cluster/tests/eval-tests.nix` `test_configOverrideDenyList` | `token`, `server`, `cluster-cidr`, `tls-san`, `disable = ["traefik"]` (merged), `kubelet-arg` | denylist test |
| same file, `test_noDeadKubeletOption` | comment: `kubelet-arg` is "the way" since `kubelet.extraArgs` was removed | – |
| `services/{k3s,rke2}/README.md`, `documentation/docs/services/{k3s,rke2}.md` | example `kubelet-arg`; `kube-apiserver-arg` appended | docs |
| `SPEC.md` 168, 3184, 3873; `specs/design-kube.md` 531, 540 | the rule text | spec |
| VM suites | **none** | no suite sets `configOverrides` |

Real needs seen: `kubelet-arg` (max-pods and the like), extra `disable` entries, extra
`kube-apiserver-arg` (request-timeout). Nothing else is used anywhere.

## 5. KUBE-5: `kube-system` is outside admission. VERIFIED-VM (admission). Reach + fix (run 2 pending)

```
KUBE5 the Services of kube-system: cilium-envoy ClusterIP | clustermesh-apiserver LoadBalancer Local [192.168.77.1/32 192.168.77.2/32 10.1.0.0/16] | clustermesh-apiserver-metrics ClusterIP | kube-dns ClusterIP
KUBE5 control: type NodePort in the namespace default: rc=1 ... denied request: type NodePort cannot carry source ranges
KUBE5 type NodePort in kube-system: rc=0 service/probe-ks-np created; NodePort 31635
KUBE5 type LoadBalancer without ranges in kube-system: rc=0; stored ranges=''
KUBE5 externalIPs in kube-system: rc=0 (server dry run)
```
- Run 1 stopped here on a probe bug (pod lookup in the wrong namespace). Reachability, the fix
  (the clan rules bound to kube-system with an exemption by user name) and Traefik under
  `distroDefaults.enable = true` are in run 2.
- The bundle's only Service with a front in kube-system is `clustermesh-apiserver`, and it already
  carries ranges and ETP Local: the clan rules could judge kube-system without an exemption for it
  (to be confirmed by run 2's "UPDATE of every Service of kube-system" line).

## 6. KUBE-6: ClusterMesh under the CIS profile. VERIFIED-VM (part). Attribution + fix (run 2 pending)

Suite `rke2-probe-mesh-cis` (throwaway): `rke2-clustermesh` with `profile = "cis"` on both clusters. First boot of this combination.

```
KUBE6 the profile and the policies: profile=cis | default-network-policy in default, kube-public, kube-system (+ dns, ingress, metrics-server policies)
KUBE6 the clan policy: fromCIDR [members of both clusters, 10.1.0.0/16, 10.3.0.0/16] port 2379; fromEntities [host, remote-node] port 2379
KUBE6 first: the agent's view on alpha: ClusterMesh: 1/1 remote clusters ready | rke2-b: ready, 2 nodes, 8 endpoints, 6 identities ... etcd: 1/1 connected
KUBE6 first: cilium clustermesh status on gamma: All 2 nodes are connected to all clusters | 2/2 KVStoreMesh replicas are not connected to all clusters | KVStoreMesh: 2/2 configured, 0/2 connected | "Waiting for initial connection to be established"
KUBE6 kvstoremesh status on alpha: 0/1 remote clusters ready | rke2-b: not-ready, 0 nodes ... Waiting for initial connection
KUBE6 cross-cluster ping, namespace without the profile's policy, a to b: works after 1.3 s
KUBE6 identities synced: a/mesh-open -> b/mesh-open rc=0; a/default -> b/mesh-open rc=0; * -> */default rc=1 (both directions)
KUBE6 identities alpha holds: peer pod 10.3.1.217 identity=185440 (a cluster identity); peer spine 192.168.77.3 identity=6 flags=remotecluster
KUBE6 pods made after the restart: late-a pings late-b: works after 1.2 s; ... (both directions)
KUBE6 after every restart: same ping matrix
```
- The cluster boots under CIS. The **agents** (host network, seen as `remote-node`) connect to the peer's
  ClusterMesh API and sync: cross-cluster pod traffic passes, also for pods created after every
  ClusterMesh API server and every agent was restarted.
- **KVStoreMesh never connects** (0/2 on both sides, from the first check on). It dials from a pod; the
  peer knows that pod by a cluster identity, so `fromCIDR` cannot match it. This is the suspected
  KUBE-6 effect. Run 1 did not prove the cause (the capture helpers failed) and has no non-CIS baseline:
  run 2 shows the peer's drop verdicts and applies an identity rule
  (`fromEndpoints` with `io.cilium.k8s.policy.cluster=<peer>`, `k8s-app=clustermesh-apiserver`).
- A pod in a namespace that has the profile's `default-network-policy` (`default`) takes no cross-cluster
  traffic. The stock phase "cross-cluster pod ping" of the suite uses `default`, so it failed
  (timeout 180 s). That is the profile working, not a mesh fault; the same-cluster control is in run 2.
- Open: with KVStoreMesh enabled, agents are meant to read the local cache. Here they report a direct
  etcd connection per remote cluster. Which path the pinned config uses is printed by run 2
  (`cilium-dbg troubleshoot clustermesh`).

## 7. KUBE-9 and KUBE-10: protocols against the guards

Sender: `probe-send.py` (in the patch). IPv4: 19 kinds, IPv6: 21 kinds (TCP SYN/ACK/NULL/RST, UDP,
fragments, IP options, hop-by-hop, destination options, routing header 2, SCTP INIT, protocol 253, GRE,
UDP-Lite, DCCP, ESP, IP-in-IP, ICMP echo and four ICMP errors). A capture inside the pod's namespace counts arrivals.

nft guard (`inet kube-<instance>`, prerouting raw), outsider on the node LAN, IPv4. **VERIFIED-VM, safe:**
```
KUBE10 nft guard, the outsider on the LAN to the pod on alpha (IPv4): 0 packets inside the pod; none of: [all 19 kinds]; not sent: []
KUBE10 nft guard: what alpha's kube table counted for both volleys: +20 packets
KUBE10 control: without alpha's kube table, pod labelled, the outsider connects: after 6.1 s
KUBE10 control: no kube table, pod LABELLED, the outsider to the pod (IPv4): 17 packets; tcp-syn 1, udp 1, udp-fragmented 3, udp-ip-options 1, tcp-ack-only 1, tcp-null 1, tcp-rst 1, icmp-echo 1, 4 ICMP errors; none of: sctp-init, proto-253, gre, udplite, dccp, esp, ip-in-ip
```
- The rule matches on destination only, so the protocol does not matter: nothing passes.
- IPv6 from the outsider: the run-1 control saw 0 packets too (alpha had no route back to the test
  source, reverse-path filter). Not a result. Fixed in run 2.

What Cilium delivers at all (control, pod labelled, both senders): TCP, UDP, fragments, IP options, IPv6
extension headers and ICMP arrive. **SCTP, protocol 253, GRE, UDP-Lite, DCCP, ESP and IP-in-IP never
arrive, even at an open pod** (Cilium drops protocols it does not know; SCTP support is off).

Policy guard (`clan-outside-to-pods`), mallory to a pod on the spine:
- Run 1's "UNLABELLED" volley is **not valid**: the label had been removed about 20 s earlier and the
  removal had not acted yet (NEW-3). Run 2 waits until the pod refuses, then sends.

KUBE-9 (ICMP errors):
```
KUBE9 mallory forges ICMP errors that quote a UDP flow the pod did open to mallory (pod UNLABELLED): inside the pod: 3 [udp port 9 unreachable; need to frag (mtu 1200); time exceeded in-transit]
```
- An unlabelled pod takes ICMP errors that quote one of its own flows (related traffic). mallory here is
  the flow's peer, so this is the positive control of "ICMP errors are handled". An ICMP redirect was not
  delivered in that set (3 of 4 kinds).
- Still missing: the negative half (errors that quote no flow are dropped at an unlabelled pod), and a
  true error from an outside host. Run 2. In run 1 the pod's TCP to the outsider timed out because the
  outsider had no route back to the pod (probe fault).

Port matrix, not TCP:
```
KUBE10 port matrix: mallory's UDP scan of alpha's node address (IPv4 and IPv6): 53,123,2379,4240,6443,8472,10250 open|filtered (no answer)
KUBE10 port matrix: SCTP INIT scan (IPv4 and IPv6): 2379, 6443, 10250 filtered
KUBE10 port matrix: IP protocols scan (IPv4): 1 open (ICMP answers); 4, 6, 17, 41, 47, 50, 58, 132 open|filtered
```
- No answer to anything but ICMP. The matrix rules name `tcp dport`, so UDP and SCTP fall to the default drop.
  The delivery check with a UDP listener failed in run 1 (socat option); run 2 repeats it with a control.

## 8. KUBE-7: late member, init server. READ + eval; VM lines (run 2 pending)

- Eval: only the `clusterInit` server has `<distro>-<instance>-bootstrap-apply` and the bundle file
  (section 3). If that machine is down or gone, no other server delivers a changed bundle. Forever, until
  it returns or `clusterInit` moves.
- Baked membership (read): the mutating policy's default ranges and the validating policy's `allowed`
  list hold every member's `/32` and `/128` (`service.nix:668-683`); the ClusterMesh API Service's
  `loadBalancerSourceRanges` and the CNP `clan-clustermesh-apiserver` hold members of this cluster and
  of every peer (`mesh.nix:273`).
```
KUBE7 the defaults the mutating policy bakes into a Service: value: ['192.168.77.1/32', 'fd00:77::1/128', '192.168.77.2/32', 'fd00:77::2/128', '10.1.0.0/16', 'fd10:1::/56']
KUBE7 the EXISTING Service web after the new defaults and one UPDATE: has the new member: False; ranges unchanged: True
```
- A Service that took the defaults keeps the member list of its creation day: the mutation only fires
  on a Service without ranges. A late member is outside the ranges of every existing defaulted Service
  until someone rewrites them. (Source ranges do not judge members and pods at `connect()`, so the
  practical loss is for traffic that arrives from outside through the new member, and for
  `nodePorts.allowedSources`-style entries. The ClusterMesh API ranges do judge the peer's nodes.)
- Run 1's "a NEW Service gets the new member: None" was a probe fault (the validating policy refused my
  changed default, since I had not changed `allowed`). Corrected in run 2.
- Fix direction (not probed): defaults without members (pod CIDRs + one fabric pool CIDR), every server applies.

## 9. rke2 ignores `disable-helm-controller`. VERIFIED-VM

```
HELM rke2: config.yaml holds "disable-helm-controller":true
HELM rke2 log: level=warning msg="Unknown flag --disable-helm-controller found in config.yaml, skipping"
HELM rke2: rke2 server --help lists --helm-job-image and --helm-controller-arg only
HELM rke2: "Creating embedded CRD helmchartconfigs.helm.cattle.io"
HELM rke2: create a HelmChart object: rc=0
HELM rke2: the controller made the Job helm-install-probe-chart: after 3.3 s
```
- The helm controller runs on rke2. Any identity that may create a `HelmChart` gets a Job that installs
  a chart with cluster-admin rights. Invariant 11 does not hold on rke2.
- k3s for comparison: `disable-helm-controller: true` in config; no `helm.cattle.io` CRD (only `addons.k3s.cattle.io`).
- Fix candidates (not probed): refuse `helm.cattle.io` objects by admission on rke2, or state the limit.

## New gaps met

- **NEW-1: a pod can forge any source address.** Cilium 1.20 has two annotations:
  namespace `config.cilium.io/delegate-source-ip-verification=true`, then pod
  `config.cilium.io/disable-source-ip-verification=true`.
```
NEW-SPOOF no annotation: the pod hostile sends echo requests with the source 198.51.100.99 to the pod web: inside web: 0
NEW-SPOOF annotate the namespace default: rc=0 | annotate the pod hostile: rc=0
NEW-SPOOF namespace and pod annotated, 30 s later: inside web: 3 ['IP 198.51.100.99 > 10.1.0.166: ICMP echo request']
NEW-SPOOF namespace annotated, the pod created with the annotation: inside web: 3
```
  Works on a running pod, no restart. Whoever may annotate a namespace and a pod owns sender identity
  inside the cluster (every guard that trusts a source: member addresses, pod CIDRs, fabric origins).
  Nothing in the bundle refuses these keys. Fix: admission refuses `config.cilium.io/*` (and the other
  Cilium keys) on namespaces and pods, same allowlist idea as KUBE-1. Belongs with the Cilium
  source-validation work (X-1) too.
- **NEW-2:** see section 3 (a Service admitted in a gap stays open).
- **NEW-3: label changes are slow.** Adding or removing `clan.lol/outside=allow` on a pod took 24.2,
  24.3, 25.2 and 31.3 s to act (12.1 s once); a CCNP create or delete acts in 1.1 to 3.0 s. A pod stays
  reachable for up to half a minute after its label is removed. The suite's own waits (20 s sleep in
  `without_outside_policy`) are shorter than that.
- **NEW-4:** see section 3 (c).
- **TOOL-9:** `VM_PHASES` crashes the driver (`_PhaseSkipped` escapes) when a skipped subtest's first
  statement is `try:`. A first statement `pass` avoids it. Belongs with TOOL-1.
- A driver type-check trap: a helper named like any local of the suite (`connect`, `service`) fails
  the build as "(preparation)". `nix build .#legacyPackages.x86_64-linux.vmTests.<suite>.driver`
  finds these in a minute, without booting. `vm-test --check` does not.

## Run 2 results: `k3s-hostile` (file `probe2-kube-guards-k3s-hostile-run2.txt`)

These lines complete the sections above. Where they differ, they win.

### KUBE-5: reach and fix. VERIFIED-VM, fix HELD
```
KUBE5 type NodePort in kube-system: rc=0; NodePort 31679
KUBE5 type LoadBalancer without ranges in kube-system: rc=0; stored ranges=''; addresses 192.168.77.1 192.168.77.2
KUBE5 who reaches the kube-system Service (backend unlabelled, on beta; kube-system unlabelled): mallory to the NodePort on alpha rc=0; on beta rc=1; mallory to alpha's LoadBalancer address :8081 rc=0; to beta's rc=0; the outsider to the NodePort on alpha's and beta's underlay address rc=1; SYN sources inside the pod: ['192.168.77.1']
KUBE5 control: mallory to the NodePort of the judged Service web (default ranges) on alpha: rc=1
KUBE5 fix: the policy acts in kube-system: after 2.4 s
KUBE5 fix: an UPDATE of every Service of kube-system under the clan rules, no exemption: cilium-envoy accepted; clustermesh-apiserver accepted; clustermesh-apiserver-metrics accepted; kube-dns accepted; probe-ks-lb denied; probe-ks-np denied
KUBE5 fix: a new NodePort Service in kube-system: rc=1 denied
KUBE5 fix: the same Service created as the user clan-bootstrap: rc=0 | as the admin of the kubeconfig: rc=1
KUBE5 who the admin kubeconfig is: username system:admin, groups system:masters
```
- A fabric member outside the cluster reaches an unlabelled pod of kube-system through an open Service
  there (front on a node without the backend: the pod sees a node address). The LAN outsider does not
  (D69: fronts answer on node addresses only).
- Fix held: the same rules bound to kube-system refuse the open Services, and **every Service the bundle
  puts in kube-system passes without any exemption** (minimal base). An exemption by user name works
  (`request.userInfo.username`), so the bundle could have its own identity. Today it is `system:admin`,
  the same as any holder of the kubeconfig: an identity exemption needs a dedicated credential first.
- For `distroDefaults.enable = true` see the Traefik run.

### KUBE-10: the policy guard, measured with the pod really closed. VERIFIED-VM, one leak
```
KUBE10 pod UNLABELLED: the pod on alpha refuses mallory before the volley: refused after 3.0 s; 10 s later TCP rc=1 (IPv4) rc=1 (IPv6)
KUBE10 policy guard, pod UNLABELLED and closed, mallory to the pod on alpha (IPv4): 1 packets inside the pod; by kind: {'icmp-fragmentation-needed': 1}; none of the other 18 kinds
KUBE10 policy guard, ... (IPv6): 0 packets inside the pod; none of the 21 kinds
KUBE10 control: the pod on alpha, labelled, answers mallory: connected after 36.3 s
KUBE10 control: pod LABELLED (IPv4): 17 packets: tcp-syn, udp, 3 fragments, ip-options, tcp-ack-only, tcp-null, tcp-rst, icmp-echo, port-unreachable, fragmentation-needed, redirect, time-exceeded
KUBE10 control: pod LABELLED (IPv6): 25 packets: every kind but sctp, 253, gre, udplite, dccp, esp, ip6-in-ip6
```
- The deny holds for TCP (SYN, bare ACK, NULL, RST), UDP, fragments, IP options, every IPv6 extension
  header tried, echo, and ICMP errors that quote no flow.
- **One kind passes: an IPv4 ICMP "fragmentation needed" (type 3 code 4) that quotes no flow of the pod
  reaches an unlabelled pod.** Cilium lets it through policy (path MTU). IPv6 "packet too big" did not
  pass. Effect: an outsider on a Cilium device can try to lower a pod's path MTU towards a peer
  (the kernel checks the quoted flow against its sockets, so the practical effect is small). It is a
  stated limit of the policy guard, not of the label gate. One sample; rerun before a spec line.
- Never delivered by Cilium at all, even to an open pod: SCTP, protocol 253, GRE, UDP-Lite, DCCP, ESP, IP-in-IP.

### KUBE-10: nft guard, IPv6. VERIFIED-VM, safe
```
KUBE10 nft guard, pod LABELLED, the outsider on the LAN to the pod on alpha (IPv6): 0 packets inside the pod; none of 21 kinds
KUBE10 nft guard: what alpha's kube table counted for the IPv6 volley: +24 packets
KUBE10 control: without alpha's kube table, pod labelled, the outsider connects over IPv6: after 0.0 s
KUBE10 control: no kube table, pod LABELLED (IPv6): 19 packets (no fragment arrived, the other deliverable kinds did)
```

### KUBE-9: ICMP errors and replies. VERIFIED-VM. The D78 claim holds on one path and fails on another
```
KUBE9 mallory forges ICMP errors that quote a UDP flow the UNLABELLED pod did open to mallory: inside the pod: 3 [udp port 9 unreachable; need to frag (mtu 1200); time exceeded in-transit]
KUBE9 the UNLABELLED pod on alpha opens TCP to the outsider on the LAN: rc=1 (timed out); the sources the outsider saw: ['10.1.1.9']
KUBE9 the UNLABELLED pod sends UDP to a closed port of the outsider: true ICMP errors from the outsider on alpha's LAN link: 3; inside the pod: 0; alpha's kube table dropped +6
```
- Positive control over a Cilium device (fabric link): an unlabelled pod gets the ICMP errors of its own
  flow. The policy is stateful, as D78 says. (A redirect is not delivered.)
- **Over the node LAN (not a Cilium device, not "inside") the claim fails.** The pod's packets leave with
  the pod address (no masquerade). The answers (TCP SYN-ACK, ICMP errors) arrive with a pod address as
  destination on a link that is not inside, and the nft table `kube-<instance>` drops them: it hooks
  prerouting at priority raw, before connection tracking, and matches the destination only.
  Counted: +6 (3 SYN-ACK, 3 ICMP).
- So "a pod's connection to an outside host and its replies pass" is true only when the host is reached
  over a fabric link or a declared inside link, or when something masquerades. On the plain LAN a pod
  cannot talk to a LAN host at all (in this suite the outsider needed a hand-made route back, which a
  real LAN host with a default gateway would not have: there the reply is lost even earlier).
- Not a safety gap (it fails closed). It is a contradiction between the spec text and the nft guard, and a
  usability fact: pods reach the world only through the fabric/gateway. Options: masquerade pod egress on
  non-inside links, or make the guard stateful (`ct state established,related accept` needs a hook after
  conntrack), or state it. Spec line needed either way.
- The UDP listener check of the port matrix did not run (the socat unit died twice). NOT-RUN. The scans
  stand: no UDP or SCTP port answers mallory; only ICMP answers. Cheapest probe: `nc -ul` in a
  systemd-run unit plus `nft` counter on the input drop.

### KUBE-7: a late member. VERIFIED-VM
```
KUBE7 simulate a deploy with one more member: both policies serverside-applied
KUBE7 a NEW Service gets the new member: after 2.6 s
KUBE7 the EXISTING Service web after the new policies and one UPDATE: has the new member: False; ranges unchanged: True
KUBE7 other places that hold member addresses: CCNP clan-outside-to-pods: none ;; clustermesh-apiserver ranges ["192.168.77.1/32","192.168.77.2/32","10.1.0.0/16"]
```
- New defaults reach new Services in 2.6 s. A Service that took the old defaults keeps them for ever.
- The pod guard holds no member address (entity `world`). The ClusterMesh API Service does, and the
  bundle rewrites it on each apply (by the init server only).

### KUBE-2 (a): the manifests directory, second measurement. HELD
```
KUBE2 (a) the manifest is applied: after 2.9 s
KUBE2 (a) round 1: the CCNP deleted by the admin: restored after 8.9 s | the admission policy: 11.4 s | the binding: 9.8 s
KUBE2 (a) round 2: the CCNP: 10.1 s | the admission policy: 11.1 s | the binding: 9.8 s
KUBE2 (a) the CCNP's spec CHANGED by the admin (not deleted): reverted after 16.3 s
KUBE2 (a) the deploy controller's events: ApplyingManifest count 13, AppliedManifest count 12
```
- k3s's deploy controller restores a deleted CCNP, ValidatingAdmissionPolicy and binding in 9 to 11 s,
  six of six, and reverts a changed spec in 16 s. It watches its objects (wrangler apply with an owner
  annotation `objectset.rio.cattle.io/applied`), it does not only poll the file.
- This is the cheapest mechanism that covers the **admission policies** too. Open: the same on rke2 and
  with three servers (which server acts; the lease is `kube-system/k3s`); whether an admin can stop it by
  deleting the `Addon` object or by removing the owner annotation; the CRD race at first boot; and the
  bundle's ordering (CRs after CRDs) which the directory does not give.

## Run 2 results: `k3s-probe-open` (file `probe2-kube-guards-k3s-probe-open.txt`)

Throwaway suite: `k3s-hostile` with `distroDefaults.enable = true`.

### KUBE-5: k3s Traefik under `distroDefaults.enable = true`. VERIFIED-VM, open
```
KUBE5 distroDefaults: the Service traefik exists: after 10.6 s; helm-install-traefik Completed; the Traefik pod runs on alpha (10.1.1.36)
KUBE5 distroDefaults: the Service traefik: type LoadBalancer, etp Cluster, ranges null, ports 80 -> nodePort 30116, 443 -> 30442, ingress 192.168.77.1, 192.168.77.2, fd00:77::1, fd00:77::2
KUBE5 who gets an HTTP answer from Traefik (404 = Traefik answered):
  mallory -> beta's node address :30116: rc=0 http=404
  mallory -> alpha's node address :30116: http=000 | mallory -> alpha's and beta's node address :80: http=000
  outsider -> alpha's / beta's underlay address :80 and :30116: http=000
  a member (beta) -> alpha's node address :80 and :30116: http=404 (control)
KUBE5 other fronts: default/web (ranges set), kube-system/clustermesh-apiserver (ranges set), kube-system/traefik (ranges null)
```
- The stock Traefik Service is admitted with no ranges and ETP Cluster. A fabric member outside the
  cluster gets Traefik's answer through the NodePort of the node that has **no** Traefik pod (the front
  forwards as a node). On the pod's own node the label gate refuses it (source is `world`).
- The LAN outsider gets nothing (fronts answer on node addresses only, D69).
- With the two fixes probed above (clan rules bound to kube-system; ETP Local required) this Service
  would be **refused**, and the k3s helm job would fail to install it. So `distroDefaults.enable = true`
  needs a decision: the service ships a `HelmChartConfig` for Traefik (ranges + ETP Local), or the
  option is documented as "outside the guard", or it goes.
- Also seen: with `distroDefaults` the helm controller runs on k3s and `helm-install-gateway-api-crd`
  was in `Error` after two restarts (not looked into; the airgapped suite may lack an image or the CRDs clash with the bundle's).

### KUBE-3: admission plugins switched off through a config key. VERIFIED-VM
The key was put in a `config.yaml.d` drop-in on the booted server (the same text `configOverrides.kube-apiserver-arg` renders; eval shows it passes).
```
KUBE3 control: admission on, a NodePort Service in default: rc=1 denied by clan-service-sources
KUBE3 k3s restarted with the flag: API ready after 0.3 s; flag in the log: --disable-admission-plugins=ValidatingAdmissionPolicy,MutatingAdmissionPolicy
KUBE3 the guard objects are still in the API: all four clan-service-sources objects
KUBE3 admission plugins off: a NodePort Service in default: rc=0 | a LoadBalancer Service without ranges: rc=0 stored ranges='' | externalIPs: rc=0
KUBE3 admission plugins off: Pod Security (another plugin) still refuses a privileged pod: rc=1
KUBE3 what notices: units: nothing failed
```
- One `kube-apiserver-arg` entry removes the Service guard. The policy objects stay in the API and look
  healthy: a check that only lists the objects would pass. Nothing fails, nothing warns.
- A verify step must therefore test **behaviour** (a server dry-run create of a NodePort Service must be
  refused), not presence.

## Run 2 results: `rke2-probe-mesh-cis` (file `probe2-kube-guards-rke2-mesh-cis-run2.txt`)

### KUBE-6: the suspected cause is REFUTED; a different fault is VERIFIED-VM
```
KUBE6 as booted under CIS: kvstoremesh status on alpha: 0/1 remote clusters ready | rke2-b: not-ready ... Waiting for initial connection (same on gamma)
KUBE6 kvstoremesh log: "Remote cluster did not connect within timeout, removing from readiness checks"
KUBE6 what the agent on alpha dials: TCP + TLS + etcd connection established to 172.16.2.79:2379 (same on gamma to 172.16.1.79)
KUBE6 45 s of drops for port 2379 on gamma (cluster b): 18 x drop (Denied by LB src range check) ... identity world-ipv4->unknown: 198.19.164.76 -> 172.16.2.79:2379 tcp SYN
KUBE6 45 s ... on delta: 17 x drop (Denied by LB src range check) ... 198.19.250.152 -> 172.16.2.79:2379 tcp SYN
KUBE6 policy verdict on gamma: remote ID remote-node ... action allow ... 192.168.77.2 -> 10.3.0.108:2379
KUBE6 the identity gamma holds for cluster a's ClusterMesh API pods: identity=94293, labels k8s-app=clustermesh-apiserver, io.cilium.k8s.policy.cluster=rke2-a, clan.lol/outside=allow
KUBE6 control: the node alpha dials 172.16.2.79:2379: rc=0 (same from gamma)
KUBE6 fix: admit the peer's ClusterMesh API pods by identity (fromEndpoints): KVStoreMesh connects: None (not in 240 s) on both sides
KUBE6 cross-cluster pings: every ping into a `mesh-open` namespace rc=0; every ping into `default` rc=1 (both directions)
KUBE6 control: the same pings inside cluster a: a/mesh-open -> a/default rc=1; a/default -> a/mesh-open rc=0; a/default -> a/default rc=0
KUBE6 the profile's default-network-policy of default: ingress from podSelector {} only
```
- **The CIS policy is not what stops KVStoreMesh.** The peer never gets as far as the pod's policy: the
  drop is `Denied by LB src range check` at the Service front. The KVStoreMesh pod's connection arrives
  with a **fabric link address** (`198.19.x.x`, the adjacency address of the dialling node) as source,
  identity `world`. Cilium masquerades the pod towards the peer's VIP (the VIP is outside the native
  routing range), and the masquerade picks the address of the outgoing fabric link, not the node's
  loopback address. The Service's `loadBalancerSourceRanges` (D78/H22) hold the members' loopback `/32`
  and the pod CIDRs, so the source matches nothing.
- The identity rule changed nothing, as expected from that cause. Fix "peer admission by identity": NOT the fix.
- The comment in `mesh.nix:268-272` ("Cilium does not masquerade a pod towards a node it knows") is
  wrong for a VIP destination.
- Agents are fine: they dial from the host with the loopback address (in the ranges), reach the peer's
  etcd directly, and pod traffic crosses. So the mesh "works" while every KVStoreMesh replica is
  disconnected. The stock suites only grep `cilium clustermesh status` for the peer's name and never see it.
- Whether this is CIS-only or true for every ClusterMesh of the repo: run 3 (`k3s-clustermesh`, no profile).
- Under CIS, a namespace with the profile's `default-network-policy` takes no cross-cluster pods, and
  none from another namespace of its own cluster either (control). That is the profile's rule, and why
  the stock phase "cross-cluster pod ping" (namespace `default`) cannot pass under CIS. A CIS mesh suite
  needs its pods in a namespace of its own, or a policy that admits the peer.

## Run 3: `k3s-clustermesh`, no profile (file `probe2-kube-guards-k3s-clustermesh.txt`)

### MESH-1 (new): KVStoreMesh never connects, in every ClusterMesh. VERIFIED-VM, fix HELD
```
MESH kvstoremesh status on alpha, as booted (no CIS profile): 0/1 remote clusters ready | k3s-b: not-ready ... Waiting for initial connection (same on gamma)
MESH cilium clustermesh status: All 2 nodes are connected | 2/2 KVStoreMesh replicas are not connected | KVStoreMesh: 2/2 configured, 0/2 connected
MESH the ClusterMesh API Service on gamma: ranges [192.168.77.3/32, .4/32, .1/32, .2/32, 10.3.0.0/16, 10.1.0.0/16], etp Local, 172.16.2.79
MESH masquerade config: enable-ipv4-masquerade true, enable-bpf-masquerade true, enable-masquerade-to-route-source false, ipv4-native-routing-cidr 10.0.0.0/8
MESH 40 s of drops for port 2379 on gamma: 10 x drop (Denied by LB src range check) identity world-ipv4: 198.19.246.196 -> 172.16.2.79:2379 | 3 x ... 198.19.14.54 -> 172.16.2.79:2379
MESH addresses of alpha: rf92850ddd09860 198.19.246.196/31 (the link to gamma) | loopback 192.168.77.1/32
MESH route of alpha to the peer's ClusterMesh address: 172.16.2.79 via 198.19.246.197 dev rf92850ddd09860 src 192.168.77.1
MESH fix A: both Services also admit 198.19.0.0/16: KVStoreMesh connects on both sides: after 6.2 s
MESH fix A: kvstoremesh status: 1/1 remote clusters ready | k3s-b: ready, 2 nodes, 8 endpoints, 2 identities
```
- Not a CIS effect. It is on main today in the stock suite, which passes.
- Cause, proven: a pod that dials the peer's VIP (`172.16.x.79`, outside `ipv4-native-routing-cidr`) is
  masqueraded with the **address of the outgoing fabric link** (`198.19.x.x/31`), not the node address
  the host itself would use (`src 192.168.77.1`). D78's ranges list node addresses and pod CIDRs only.
- Effect: agents fall back to (or are configured for) direct etcd connections, so traffic works;
  KVStoreMesh, the cache the design enables, is dead weight and the status shows errors for ever.
- Fix candidates:
  1. add the fabric's link range to the ClusterMesh API ranges (probed: held, 6.2 s). Wider than needed
     (every fabric member's link address, mallory's too; mTLS still guards etcd).
  2. `enable-masquerade-to-route-source = true`, so the masquerade uses the route's source (the loopback
     address, already in the ranges). Not probed; it changes every masqueraded flow.
  3. put the mesh VIP ranges into the native routing range, so the pod keeps its pod address (already in
     the ranges). Not probed; needs the peer to route the pod CIDR back (it does, the fabric carries it).
  4. turn KVStoreMesh off, as the agents do not use it here. Not probed.
- The same masquerade fact matters for every `loadBalancerSourceRanges` rule and for X-1 style source
  rules: "a member's address" has two forms on the wire (loopback for host traffic, link address for
  masqueraded pod traffic).
- Suite honesty: add `KVStoreMesh: N/N connected` to the ClusterMesh suites.
