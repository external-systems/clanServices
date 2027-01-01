# TopoLVM: node-local volumes

[TopoLVM](https://github.com/topolvm/topolvm) carves Kubernetes volumes
out of an LVM volume group on each node. The kube services render it
(D155, D171): it is off until a cluster turns it on. The design is
`specs/topolvm.md`.

- Built and proven on **k3s** (`k3s-topolvm`, `k3s-topolvm-extender`).
  On rke2 the option is refused at evaluation until its suite exists.
- A volume lives on one node. It is not replicated: it dies with the
  node's disk, and its pod follows it to that node.
- For Robot and on-prem machines (D157). A cloud cluster uses its
  provider's CSI driver.

## Who owns what

| Part | Owner |
| --- | --- |
| The volume group and the thin pool | The machine's own disko config. The service never creates, extends, removes or wipes one |
| `lvmd` | A systemd unit on the host (`lvmd-<instance>`), from the `lvmd` package of external-systems/pkgs |
| Controller, node plugin, StorageClasses, snapshot parts | The bootstrap bundle: Nix-owned, applied and repaired by the `clusterInit` server |
| The pod webhook's CA and certificate | clan vars. There is no cert-manager |

## Turn it on

The disk, in the machine's `disko.nix`:

```nix
disko.devices = {
  disk.data = {
    device = "/dev/disk/by-id/example-disk";
    content = {
      type = "lvm_pv";
      vg = "k8s";
    };
  };
  lvm_vg.k8s = {
    type = "lvm_vg";
    lvs.pool0 = {
      size = "50%";
      lvm_type = "thin-pool";
    };
  };
};
```

The cluster, in the inventory. Set `storage.topolvm` on every role (it
is cluster-level), and name the classes each machine has:

```nix
let
  settings = {
    network.tailnet = "tailnet";
    storage.topolvm = {
      enable = true;
      snapshots = true;
      deviceClasses = {
        ssd = {
          volumeGroup = "k8s";
          default = true;
        };
        thin = {
          volumeGroup = "k8s";
          type = "thin";
          thinPool = "pool0";
          overprovisionRatio = 2;
        };
      };
    };
  };
in {
  roles.server = {
    inherit settings;
    machines.alpha.settings = {
      clusterInit = true;
      nodeDeviceClasses = ["ssd" "thin"];
    };
  };
  roles.agent = {
    inherit settings;
    machines.beta.settings.nodeDeviceClasses = ["ssd" "thin"];
    # no device class: no lvmd, no node plugin
    machines.gamma = {};
  };
}
```

Every option: [k3s options](../reference/options/k3s.md).

## What the cluster gets

| Object | Name |
| --- | --- |
| A StorageClass per device class | `topolvm-<class>`: `WaitForFirstConsumer`, the class's filesystem (`xfs` by default) |
| With `snapshots`: a VolumeSnapshotClass | `topolvm`; on k3s also the VolumeSnapshot CRDs and the snapshot controller |
| The namespace | `topolvm-system`, at Pod Security level `privileged` (the node plugin mounts the host's `/dev`) |

- **Thick and thin.** A thick class hands out logical volumes of the
  group, less `spareGb`. A thin class hands out thin volumes of its
  pool: up to `overprovisionRatio` times the pool's size.
- **Expansion.** Edit the claim's size; the volume and its filesystem
  grow while the pod runs.
- **Snapshots and clones.** Thin classes only. A restored or cloned
  volume lands on the node of its source.
- A StorageClass's filesystem and reclaim policy cannot change once
  applied: Kubernetes refuses the update, and the bundle's writer fails
  until the StorageClass is deleted by hand.
- Turning TopoLVM off removes its objects but never its CRDs: the
  records of the volumes stay, and so do the logical volumes on disk.

## Choosing a node by free space

One way per cluster (D175), `storage.topolvm.scoring`:

| Value | How | Extra parts |
| --- | --- | --- |
| `capacity` (default) | Kubernetes' storage capacity tracking filters nodes; the scheduler's `StorageCapacityScoring` feature gate prefers the node with more free space (one score among the scheduler's others, with weight 1: a much busier node can still lose). The service turns the gate on before Kubernetes 1.37, where it becomes the default | none |
| `extender` | The TopoLVM scheduler on every server, named in a scheduler configuration file | the pod webhook, with a CA and a serving certificate from clan vars (`kube-topolvm-webhook-<instance>`) |

With `extender`, while the TopoLVM controller is down no pod is created
outside `kube-system` and `topolvm-system`: the webhook fails closed.
Run `clan vars generate` before the first deploy: the bundle carries
the CA, and the evaluation fails without it.

## `lvmd` on a machine

- Unit `lvmd-<instance>.service`, socket `/run/topolvm/lvmd.sock`
  (root only). It starts before the distro and is required by nothing.
- A missing volume group or thin pool: the unit fails and says which
  (`LVMD NOT STARTED: missing on this machine: volume group ...`), and
  tries again every 15 seconds. The node stays Ready and runs pods
  without volumes; the scheduler sees no free space there.
- A machine with a thin class gets `services.lvm.boot.thin.enable`
  (LVM activates no thin pool without `thin_check`).

```sh
systemctl status lvmd-k3s
journalctl -u lvmd-k3s -b
kubectl get csistoragecapacities -n topolvm-system
kubectl get logicalvolumes.topolvm.io
```

## What the suites prove

`k3s-topolvm` (scoring `capacity`) and `k3s-topolvm-extender` (scoring
`extender`): four nodes, two with a volume group and a thin pool, one
whose volume group is missing, one that names no device class. See
[Testing](../reference/testing.md#current-suites). Not provable in a
VM: a real disk's failure.
