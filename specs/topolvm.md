# TopoLVM: node-local volumes

The design of TopoLVM in the kube services (D155, D157, D171, D175,
D181).

- Status: `proven` on k3s by the suites of §8 (`k3s-topolvm`,
  `k3s-topolvm-extender`) and the nix-unit tests of §5. On rke2:
  `planned`, and the option is refused at evaluation (§9).
- Code: `lib/kube-cluster/topolvm.nix` (options' meaning, `lvmd.yaml`,
  the checks, the objects), the `lvmd` unit and the wiring in
  `lib/kube-cluster/service.nix`. The artifacts are shipped by
  external-systems/pkgs (§4.1): the manifests, the images, the `lvmd`
  package, the snapshot controller.
- Nothing here is fixed: a rule a suite disproves is replaced. What
  building it replaced is D181.
- A line marked *(to prove)* waits for the rke2 twin.

## 1. What the owner wants (2026-12-23)

- TopoLVM is a first-class CSI driver of this repo: rendered, deployed
  and tested here (D155).
- Every feature of TopoLVM is usable: thick and thin device classes,
  expansion, snapshots and clones, the pod webhook, the TopoLVM
  scheduler.
- `lvmd` runs on the host as a systemd service: one pod fewer on every
  node.
- A node is scored by free space, per cluster, by Kubernetes'
  `StorageCapacityScoring` gate (the default) or by the TopoLVM
  scheduler. A cluster uses one; the suite tests both (D175).
- No cert-manager: the webhook's certificate is a clan var.
- A VM suite proves the features.

## 2. Model

| Part | Where it runs | Who owns it |
| --- | --- | --- |
| Volume group, thin pool | the host's disks | disko, in the machine's own config. This repo never makes or wipes one |
| `lvmd` | host, systemd | this service: the unit, `lvmd.yaml`, the socket |
| `topolvm-node` | DaemonSet | the bootstrap bundle |
| `topolvm-controller` | Deployment | the bootstrap bundle |
| `topolvm-scheduler` and the pod webhook | DaemonSet on the servers; the webhook in the controller | the bundle, only with `scoring = "extender"` |
| The `csi-snapshotter` sidecar, a VolumeSnapshotClass | cluster | the bundle, only with `snapshots = true` |
| Snapshot CRDs and the snapshot controller | cluster | k3s: the bundle, from pkgs' `snapshot-controller`, only with `snapshots = true`. RKE2 ships its own |
| StorageClasses | cluster | the bundle: one per device class |

- Off by default (D155). A cluster turns it on; a node takes part when
  it declares a device class.
- For Robot and on-prem clusters first (D157). On a cloud server it
  needs an attached volume as the volume group's disk; nothing forbids
  it.
- The objects are Nix-owned like Cilium's (D43): the one writer applies
  and repairs them.

## 3. Options

Cluster level (`storage.topolvm`):

| Option | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Render TopoLVM for this cluster |
| `scoring` | `"capacity"` | How a node is chosen by free space (D175): `capacity` (Kubernetes' storage capacity tracking with the `StorageCapacityScoring` gate) or `extender` (the TopoLVM scheduler). One per cluster. `extender` brings the pod webhook: the extender reads what the webhook writes. There is no webhook option of its own, because pkgs renders the webhook only with the scheduler |
| `snapshots` | `false` | The snapshot sidecar and a VolumeSnapshotClass; on k3s also the snapshot CRDs and controller |
| `deviceClasses.<name>` | `{}` | `volumeGroup`, `default`, `spareGb`, `type` (`thick`, `thin`), for thin: `thinPool`, `overprovisionRatio`; `storageClass.{fsType, reclaimPolicy, allowVolumeExpansion, default}` |

Per machine: `nodeDeviceClasses` names the classes this node has, by
their names in `storage.topolvm.deviceClasses`. A node without one runs
no `lvmd` and gets no node plugin.

- The name is not `storage.topolvm.deviceClasses` (D181): a role's
  settings and a machine's are one interface, so one path cannot be an
  attribute set of classes for the cluster and a list of names for a
  machine.
- The node plugin's DaemonSet is held to those machines by a node
  affinity on `kubernetes.io/hostname`, written at evaluation (D181).
  No node label: a label set by the distro's flag reaches a node only
  when it registers.
- `storage` is cluster-level: every machine of every role must agree
  (the parity check of the other cluster-level groups).

## 4. What the service renders

### 4.1 What pkgs ships

| Part | In pkgs |
| --- | --- |
| The manifest | `lib.topolvm.render { scheduler; snapshots; webhookCABundle; webhookSecretName; }`: four committed variants, scheduler on or off times snapshots on or off. `lvmd` is never in it: it runs on the host |
| The scheduler variant | `topolvm-scheduler` and the pod webhook together. It needs `webhookCABundle` (the CA, base64) and `webhookSecretName` (a TLS Secret in TopoLVM's namespace) from this service |
| The snapshots variant | the `csi-snapshotter` sidecar. The CRDs and the controller are not in it |
| `lib.snapshot-controller` | a pinned component of its own: the VolumeSnapshot CRDs and the snapshot controller. Used on k3s. RKE2 ships its own |
| `lib.versions.supports "topolvm" "<minor>"` | whether pkgs lists a Kubernetes minor for TopoLVM. It backs the minor check of §5 |
| `lvmd` | a package; the socket path the node plugin mounts is a value of the component |

### 4.2 What the service adds

- **`lvmd`:** a systemd unit (`lvmd-<instance>`) from the pkgs
  package, `lvmd.yaml` from the
  device classes, the socket at the path the chart's node plugin
  expects, in a directory only root reads. It starts before the
  kubelet. udev activates a volume group when its disk appears and no
  unit stands for that, so the unit's own check waits up to 30 seconds
  for each volume group and thin pool of its config. It fails, and
  says which (`LVMD NOT STARTED`), when one is missing, and tries again
  every 15 seconds. Nothing requires the unit: the node starts without
  it. `lvmd` runs the host's `lvm` (no `nsenter`), and listens on no
  port. A machine with a thin class gets
  `services.lvm.boot.thin.enable`.
- **The bundle:** the pkgs variant the options select (`scoring =
  "extender"` is `scheduler`, `snapshots` is `snapshots`);
  the namespace at Pod Security level `privileged`; one StorageClass per
  device class, `topolvm-<class>`, each naming its class and binding
  at the first consumer. The one StorageClass of the pkgs manifest
  (`topolvm-provisioner`, no class name) is left out.
- **Not Cilium's manifest:** TopoLVM's objects are plain objects beside
  the typed tree (`extraObjects` of `mkBundle`): hashed, labelled,
  applied and pruned with the rest, and outside Cilium's validation.
  No CustomResourceDefinition carries the cluster's label, so the
  writer never prunes one: turning TopoLVM off removes its pods and
  classes, never the records of the volumes (D181).
- **Images:** TopoLVM's image, and the snapshot controller's with
  `snapshots` on k3s, join the default preload set of every node and
  get their digest aliases, like Cilium's.
- **Scoring `capacity`:** the scheduler runs with the feature gate
  `StorageCapacityScoring=true`. It is off by default in the Kubernetes
  minors this repo ships and on by default from 1.37: the service sets
  it where it is not the default. No extender, no webhook.
- **Scoring `extender`:** the scheduler variant: the TopoLVM scheduler
  on every server and the webhook, and a scheduler configuration file
  that names the extender. The
  distro's scheduler takes the file by a server flag
  (`kube-scheduler-arg: config=<file>`). The file carries the distro's
  scheduler kubeconfig: a configuration file replaces that flag.
  Proven on k3s, whose scheduler runs in the server process and reads
  the store path. *(To prove: on rke2, whose scheduler is a static pod
  and must see the file.)*
- **Webhook certificate:** a clan vars generator
  (`kube-topolvm-webhook-<instance>`, on the `clusterInit` server, only
  with `extender`) makes a CA and a serving certificate for the
  webhook's Service names. The Secret is written by a oneshot of the
  shape of the one that writes the Hubble certificates (D167:
  `<distro>-<instance>-topolvm-secrets`, before the bundle's writer),
  never the store; its name is `webhookSecretName`. The CA goes into
  the webhook configuration at evaluation (`webhookCABundle`, the
  public var `ca-bundle`). The CA's key is never deployed. Without a
  generated CA the bundle does not evaluate: no webhook is ever
  rendered with a made-up CA.
- **Snapshots:** the snapshots variant and the VolumeSnapshotClass
  `topolvm`. On k3s the bundle also takes
  the CRDs and the controller from `lib.snapshot-controller`. The
  writer applies the class after its CRD is Established (it is a custom
  resource although its group ends in `k8s.io`). RKE2
  ships both as its packaged chart `rke2-snapshot-controller`, which
  these services turn off today (D42). *(To prove, with the rke2 twin:
  turn that one chart on, or render the pkgs component on RKE2 too.)*

## 5. Evaluation checks

| Error when | Why |
| --- | --- |
| A node names a device class the cluster does not declare | `lvmd` would start with a class nobody can ask for |
| No device class is the default, or two are | A StorageClass without a class name needs exactly one |
| A thin class has no thin pool, or a ratio below 1 | `lvmd` refuses it at start |
| `scoring = "extender"` on a Kubernetes minor where the service cannot pass the scheduler its config | Fail at evaluation, not at boot |
| `enable` and no node has a device class | Nothing could ever be provisioned |
| The cluster's Kubernetes minor is not one pkgs lists for TopoLVM (`lib.versions.supports "topolvm" "<minor>"` is false) | An untested pair |

Each row is a case of nix-unit `kube-cluster`
(`test_topolvmChecks`); `test_topolvmHost` and `test_topolvmObjects`
hold `lvmd.yaml`, the scheduler's flags and the bundle's objects per
choice; nix-unit `k3s` (`test_topolvmService`) holds the whole service:
the unit, the images, the generator, and nothing of TopoLVM on a
cluster that does not name it.

More than the rows above, also errors: TopoLVM on a distro without a
suite (rke2 today); `snapshots` without a thin class; two StorageClasses
as the cluster's default; two classes on one volume group and thin
pool; a thick class with a thin pool; `nodeDeviceClasses` without
`enable`.

Not built: the warning for a `spareGb` larger than a volume group a
machine's disko config declares.

## 6. Safety

- The service never creates, extends or removes a volume group, and
  never wipes a disk. A missing volume group stops `lvmd`, not the node.
  The node plugin of such a node has nobody to ask: its pod restarts
  until `lvmd` runs (seen as `CrashLoopBackOff` in a run of the suite;
  not asserted, it takes minutes to show), the scheduler sees no free
  space there, and every other pod of the node runs.
- A node's volumes die with the node's disk: TopoLVM does not
  replicate. A PersistentVolume is bound to its node; the pod follows
  it. Stated limit.
- `lvmd`'s socket is root-only. A pod reaches it only through the node
  plugin.
- Removing a node from the cluster leaves its logical volumes on disk.
  The controller removes the PVCs of a deleted Node; the bytes stay
  until the disk is reused.

## 7. What a cloud changes

Nothing in the service. A cloud cluster uses its provider's CSI driver
for volumes that move with a pod (D157). TopoLVM beside it is allowed:
two StorageClasses, at most one default.

## 8. Suite

Two suites of one body (`lib/kube-cluster/tests/vm/topolvm.nix`),
because a cluster scores in one way (D175): `k3s-topolvm`
(`scoring = "capacity"`, snapshots on, every phase but the webhook's;
`K3S_TOPOLVM_OK`) and `k3s-topolvm-extender` (`scoring = "extender"`:
the host, missing group, thick, capacity, delete, scoring and webhook
phases; `K3S_TOPOLVM_EXTENDER_OK`). The rke2 twins come after (D159).

Four nodes on a `lan` site. The server names no device class. Two
agents have a spare virtual disk with the volume group `vg0` and the
thin pool `pool0`: two machines alike, so the scheduler's other scores
hardly tell them apart. The fourth names a device class and has no
volume group. The group is made by a unit of the test that runs the LVM
commands disko runs: disko itself would own the VM's boot disk too
(D181).

| Phase | Proves |
| --- | --- |
| Host | `lvmd` runs as a unit; no `lvmd` pod exists; the node plugin talks to the host socket |
| Thick | A PVC binds, a pod writes, the logical volume exists on that node |
| Capacity | A pod whose volume fits only one node lands there; one that fits nowhere stays pending with the capacity reason |
| Scoring, `capacity` (`TOPOLVM_SCORING_CAPACITY_OK`) | The gate is on in the running scheduler (its own metric); of two nodes the one with more free space is chosen three times in a row, by pods whose volume fits the other node too (the filter decides nothing); then the free space is moved to the other node and three more pods follow it. One of the two rounds goes against whatever the scheduler's other scores prefer. Evidence for the shape: with the loaded server as one of the two nodes, the scheduler's other scores outweighed the storage score for one pod (first runs of the suite): the storage score has weight 1 |
| Scoring, `extender` (`TOPOLVM_SCORING_EXTENDER_OK`, `TOPOLVM_WEBHOOK_OK`; the second suite) | The same two rounds with the TopoLVM scheduler, the gate off; the webhook mutated the pod (control: a pod without a claim is untouched); its certificate chains to the clan CA (control: not to another CA of the cluster); no cert-manager API exists |
| Expand | A PVC grows online; the filesystem sees the new size |
| Thin | A thin class over-provisions up to its ratio and refuses beyond it |
| Snapshot | A snapshot of a thin volume restores into a new PVC with the same bytes; a clone does too |
| Restart | `lvmd` restarts and a node reboots: volumes and data are still there |
| Missing group | A node whose volume group is absent: `lvmd` fails with the reason, the node stays Ready, pods without volumes run |
| Delete | A deleted PVC frees its logical volume |
| Safety (`TOPOLVM_SAFETY_OK`) | At the end the volume group holds its thin pool and nothing else, on its one disk; the node without a group still has none |

The other markers: `TOPOLVM_HOST_OK`, `TOPOLVM_MISSING_GROUP_OK`,
`TOPOLVM_THICK_OK`, `TOPOLVM_CAPACITY_OK`, `TOPOLVM_DELETE_OK`,
`TOPOLVM_EXPAND_OK`, `TOPOLVM_THIN_OK`, `TOPOLVM_SNAPSHOT_OK`,
`TOPOLVM_LVMD_RESTART_OK`, `TOPOLVM_REBOOT_OK`.

Not provable in a VM: real disks' failure; a volume group made by
disko at install time; a thin pool that fills with data (the suite
proves what is promised, not what is written); scoring among more than
two nodes with volumes.

Not in a suite: `reclaimPolicy = "Retain"`, a second filesystem beyond
`xfs` and `ext4`, a StorageClass as the cluster's default (nix-unit
holds what is rendered); the webhook's behaviour while the controller
is down (it fails closed, by the chart's `failurePolicy`); a changed
webhook certificate reaching a running controller.

## 9. Order

1. pkgs: the artifacts with every part renderable (done, §4.1).
2. This spec's options and `lvmd` unit; nix-unit for §5 (done).
3. `k3s-topolvm` with thick classes and `capacity` scoring (done).
4. Thin, expansion, snapshots (done).
5. The webhook certificate and `extender` scoring (done,
   `k3s-topolvm-extender`).
6. The rke2 twin. Left. Until then `storage.topolvm.enable` on rke2 is
   an evaluation error. Open there:
    - the scheduler is a static pod: the configuration file must be
      visible in it (`kube-scheduler-extra-mount`), and its kubeconfig
      path is rke2's;
    - snapshots: RKE2 ships the CRDs and the controller as packaged
      charts (`rke2-snapshot-controller`, `-crd`), which these services
      turn off (D42, DP-K15). Either that one chart is turned on, which
      conflicts with D42 as written, or the pkgs component is rendered
      on RKE2 too, as on k3s. The second keeps D42 and one code path;
      a suite decides.

## 10. Left

Everything TopoLVM still owes, in one place (2026-12-24). Nothing here
is built or proven.

| Item | What it is | Where it waits |
| --- | --- | --- |
| rke2 | TopoLVM on an rke2 cluster. Enabling it is an evaluation error today | §9 item 6: the scheduler's configuration in the static pod, and the snapshot controller against D42 |
| The `spareGb` warning | `spareGb` is the space of a volume group that a thick class never hands out (lvmd's `spare-gb`, 10 GiB when unset): lvmd subtracts it from the free space it reports, so room stays for the host's own volumes. A value at or above the volume group's size leaves nothing to provision, and no error says so: every claim stays pending. The warning would compare it at evaluation with the size of the volume group the machine's disko config declares, where that can be read | §5; it needs a reader of a machine's disko config |
| `reclaimPolicy = "Retain"` | A deleted claim keeps its logical volume | No phase in a suite |
| Filesystems other than the default | `fsType` of a StorageClass (xfs, btrfs) | No phase in a suite |
| A default StorageClass | A claim without a class name gets the class marked default | nix-unit only; no phase in a suite |
| The webhook while the controller is down | Whether a pod with a TopoLVM claim can still be created, or waits (`extender` scoring only) | No phase in a suite |
| A volume group made by disko at install | The suites make theirs with LVM commands in a unit | A field check on a real machine |
| A thin pool filling with data | The suites prove the ratio refuses a claim, not what happens when written data fills the pool | A suite phase or a field check |
| Scoring among more than two nodes with volumes | The suites choose between two | A larger suite |
| A real disk failure | TopoLVM does not replicate: the node's volumes are lost | Not provable in a VM (§6) |
