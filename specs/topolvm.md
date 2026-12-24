# TopoLVM: node-local volumes

The design of TopoLVM in the kube services (D157, D171, D175).

- Status: `planned`. No code here. The artifacts are shipped by
  external-systems/pkgs (§4.1): the manifests, the images, the `lvmd`
  package, the snapshot controller.
- Nothing here is fixed: a rule a suite disproves is replaced.
- A line marked *(to prove)* waits for the suite of §8.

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

Per machine: `storage.topolvm.deviceClasses` names the classes this
node has. A node without one runs no `lvmd` and gets no node plugin
(a node label selects the DaemonSet).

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

- **`lvmd`:** a systemd unit from the pkgs package, `lvmd.yaml` from the
  device classes, the socket at the path the chart's node plugin
  expects. It starts after the volume group is active and before the
  kubelet. It fails, and says which, when a volume group or thin pool
  of its config is missing.
- **The bundle:** the pkgs variant the options select (`scoring =
  "extender"` is `scheduler`, `snapshots` is `snapshots`);
  the namespace at Pod Security level `privileged`; one StorageClass per
  device class.
- **Scoring `capacity`:** the scheduler runs with the feature gate
  `StorageCapacityScoring=true`. It is off by default in the Kubernetes
  minors this repo ships and on by default from 1.37: the service sets
  it where it is not the default. No extender, no webhook.
- **Scoring `extender`:** the scheduler variant: the TopoLVM scheduler
  on every server and the webhook, and a scheduler configuration file
  that names the extender. The
  distro's scheduler takes the file by a server flag.
  *(To prove: on k3s and on rke2, whose scheduler is a static pod and
  must see the file.)*
- **Webhook certificate:** a clan vars generator makes a CA and a
  serving certificate for the webhook's Service name. The Secret is
  written by the oneshot that writes the Hubble certificates (D167),
  never the store; its name is `webhookSecretName`. The CA goes into
  the webhook configuration at evaluation (`webhookCABundle`): it is
  public.
- **Snapshots:** the snapshots variant. On k3s the bundle also takes
  the CRDs and the controller from `lib.snapshot-controller`. RKE2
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

A warning: `spareGb` larger than a volume group a machine's disko
config declares, where that is readable.

## 6. Safety

- The service never creates, extends or removes a volume group, and
  never wipes a disk. A missing volume group stops `lvmd`, not the node.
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

`k3s-topolvm` (rke2 twin after it, D159): two nodes, each with a spare
virtual disk and a volume group made by disko; `lvmd` on the host.

| Phase | Proves |
| --- | --- |
| Host | `lvmd` runs as a unit; no `lvmd` pod exists; the node plugin talks to the host socket |
| Thick | A PVC binds, a pod writes, the logical volume exists on that node |
| Capacity | A pod whose volume fits only one node lands there; one that fits nowhere stays pending with the capacity reason |
| Scoring, `capacity` | The gate is on in the running scheduler; of two nodes the one with more free space is chosen, several times in a row |
| Scoring, `extender` (a second cluster or a second boot: a cluster uses one, D175) | The same with the TopoLVM scheduler; the webhook mutated the pod; its certificate chains to the clan CA; no cert-manager object exists |
| Expand | A PVC grows online; the filesystem sees the new size |
| Thin | A thin class over-provisions up to its ratio and refuses beyond it |
| Snapshot | A snapshot of a thin volume restores into a new PVC with the same bytes; a clone does too |
| Restart | `lvmd` restarts and a node reboots: volumes and data are still there |
| Missing group | A node whose volume group is absent: `lvmd` fails with the reason, the node stays Ready, pods without volumes run |
| Delete | A deleted PVC frees its logical volume |

Not provable in a VM: real disks' failure.

## 9. Order

1. pkgs: the artifacts with every part renderable (done, §4.1).
2. This spec's options and `lvmd` unit; nix-unit for §5.
3. `k3s-topolvm` with thick classes and `capacity` scoring.
4. Thin, expansion, snapshots.
5. The webhook certificate and `extender` scoring.
6. The rke2 twin.
