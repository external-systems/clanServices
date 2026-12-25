# TopoLVM in the kube services (specs/topolvm.md; D155, D157, D171,
# D175, D181). Pure functions: what the options mean, the host's
# lvmd.yaml, the evaluation checks and the objects the bootstrap bundle
# takes. The artifacts are org-pkgs' (`lib.topolvm`,
# `lib.snapshot-controller`, `pkgs.lvmd`): no chart is rendered here.
#
# Who owns what:
#   - the volume group and the thin pool: disko, in the machine's own
#     config. Nothing here creates, extends, removes or wipes one.
#   - `lvmd`: a host unit (service.nix), with the config of `lvmdConfig`.
#   - everything in the cluster: the bundle's one writer (`objects`).
{lib}: let
  yaml = import ./yaml.nix {inherit lib;};

  classesOf = settings: settings.storage.topolvm.deviceClasses;

  # The StorageClass of a device class.
  storageClassName = class: "topolvm-${class}";
  snapshotClassName = "topolvm";

  # machine name -> the device classes it declares (`nodeDeviceClasses`),
  # for the machines that declare one
  nodesOf = roleMembers:
    lib.listToAttrs (lib.concatMap (member:
        lib.optional (member.settings.nodeDeviceClasses != []) (lib.nameValuePair member.machineName member.settings.nodeDeviceClasses))
      roleMembers);

  # `metadata.labels` with ours on top
  labelled = labels: obj: obj // {metadata = obj.metadata // {labels = (obj.metadata.labels or {}) // labels;};};
in {
  inherit storageClassName snapshotClassName nodesOf;

  # The host's lvmd.yaml (as an attrset; JSON is YAML). `names`: the
  # classes of this node. lvmd takes at most one default class: a node
  # that lacks the cluster's default has none, which lvmd accepts, and
  # every StorageClass of the bundle names its class anyway.
  lvmdConfig = {
    settings,
    names,
    socket,
    # the host's lvm binary alone: lvmd's default enters PID 1's
    # namespaces with /usr/bin/nsenter and runs /sbin/lvm, which is
    # right in a pod and wrong on a NixOS host
    lvm,
  }: {
    socket-name = socket;
    lvm-command-prefix = [lvm];
    device-classes =
      map (
        name: let
          class = (classesOf settings).${name};
        in
          {
            inherit name;
            volume-group = class.volumeGroup;
          }
          // lib.optionalAttrs class.default {default = true;}
          // (
            if class.type == "thin"
            then {
              type = "thin";
              thin-pool = {
                name = class.thinPool;
                overprovision-ratio = class.overprovisionRatio;
              };
            }
            else {spare-gb = class.spareGb;}
          )
      )
      names;
  };

  # specs/topolvm.md §5. `support`: the distro record's `topolvm`
  # (null: the distro has no proven TopoLVM yet); `minorSupported`:
  # org-pkgs `lib.versions.supports "topolvm" <minor>`.
  assertions = {
    prefix,
    settings,
    roleMembers,
    support,
    minor,
    minorSupported,
  }: let
    cfg = settings.storage.topolvm;
    classes = classesOf settings;
    nodes = nodesOf roleMembers;
    unknown = lib.filter (entry: entry.classes != []) (lib.mapAttrsToList (machine: names: {
        inherit machine;
        classes = lib.filter (name: !(classes ? ${name})) names;
      })
      nodes);
    defaults = builtins.attrNames (lib.filterAttrs (_: class: class.default) classes);
    classDefaults = builtins.attrNames (lib.filterAttrs (_: class: class.storageClass.default) classes);
    thin = lib.filterAttrs (_: class: class.type == "thin") classes;
    thick = lib.filterAttrs (_: class: class.type == "thick") classes;
    noPool = builtins.attrNames (lib.filterAttrs (_: class: class.thinPool == null) thin);
    badRatio = builtins.attrNames (lib.filterAttrs (_: class: class.overprovisionRatio == null || class.overprovisionRatio < 1) thin);
    thickWithPool = builtins.attrNames (lib.filterAttrs (_: class: class.thinPool != null || class.overprovisionRatio != null) thick);
    # lvmd: a volume group with its thin pool is one class's
    backing = class: "${class.volumeGroup}/${toString class.thinPool}";
    shared = lib.filterAttrs (_: names: builtins.length names > 1) (lib.groupBy (name: backing classes.${name}) (builtins.attrNames classes));
    badNames = builtins.filter (name: builtins.match "[a-z0-9]([-a-z0-9]*[a-z0-9])?" name == null || builtins.stringLength name > 50) (builtins.attrNames classes);
    list = lib.concatStringsSep ", ";
  in
    lib.optionals (!cfg.enable) [
      {
        assertion = nodes == {};
        message = "${prefix}: ${list (builtins.attrNames nodes)} set nodeDeviceClasses, but storage.topolvm.enable is false: a node's device classes mean nothing without TopoLVM";
      }
    ]
    ++ lib.optionals cfg.enable [
      {
        assertion = support != null;
        message = "${prefix}: storage.topolvm is built and proven on k3s only (specs/topolvm.md §9): on this distro the scheduler's flags and the snapshot controller have no suite yet";
      }
      {
        assertion = minorSupported;
        message = "${prefix}: Kubernetes ${minor} is not a minor org-pkgs lists for TopoLVM (`lib.versions.supports \"topolvm\" \"${minor}\"`): an untested pair";
      }
      {
        assertion = classes != {};
        message = "${prefix}: storage.topolvm.enable needs at least one device class (storage.topolvm.deviceClasses)";
      }
      {
        assertion = badNames == [];
        message = "${prefix}: a device class name is lower-case letters, digits and '-', at most 50 characters (it names a StorageClass): ${list badNames}";
      }
      {
        assertion = nodes != {};
        message = "${prefix}: storage.topolvm.enable and no machine has a device class (nodeDeviceClasses): nothing could ever be provisioned";
      }
      {
        assertion = unknown == [];
        message = "${prefix}: nodeDeviceClasses names a device class the cluster does not declare (storage.topolvm.deviceClasses): ${list (map (entry: "${entry.machine}: ${list entry.classes}") unknown)}";
      }
      {
        assertion = classes == {} || builtins.length defaults == 1;
        message = "${prefix}: exactly one device class is the default (storage.topolvm.deviceClasses.<name>.default); found ${toString (builtins.length defaults)}${lib.optionalString (defaults != []) ": ${list defaults}"}";
      }
      {
        assertion = builtins.length classDefaults <= 1;
        message = "${prefix}: at most one StorageClass is the cluster's default (storage.topolvm.deviceClasses.<name>.storageClass.default); found ${list classDefaults}";
      }
      {
        assertion = noPool == [];
        message = "${prefix}: a thin device class names its thin pool (thinPool): ${list noPool}";
      }
      {
        assertion = badRatio == [];
        message = "${prefix}: a thin device class has an overprovisionRatio of 1 or more (lvmd refuses less): ${list badRatio}";
      }
      {
        assertion = thickWithPool == [];
        message = "${prefix}: thinPool and overprovisionRatio belong to a class of type `thin`: ${list thickWithPool}";
      }
      {
        assertion = shared == {};
        message = "${prefix}: two device classes cannot share one volume group and thin pool (lvmd refuses it): ${list (lib.mapAttrsToList (key: names: "${list names} on ${lib.removeSuffix "/" key}") shared)}";
      }
      {
        assertion = !cfg.snapshots || thin != {};
        message = "${prefix}: storage.topolvm.snapshots needs a thin device class: TopoLVM snapshots and clones thin volumes only";
      }
      {
        assertion = cfg.scoring != "extender" || support == null || (support.schedulerKubeconfig or null) != null;
        message = "${prefix}: storage.topolvm.scoring = \"extender\" needs a scheduler configuration file, and this distro's scheduler cannot be given one by the service yet";
      }
    ];

  # kube-scheduler's flags for the chosen scoring (D175), as
  # `kube-scheduler-arg` entries.
  schedulerArgs = {
    settings,
    minor,
    gate,
    configFile,
  }:
    if settings.storage.topolvm.scoring == "extender"
    then ["config=${configFile}"]
    # on by default from 1.37: the service sets it where it is not
    else lib.optional (lib.versionOlder minor "1.37") "feature-gates=${gate}=true";

  # The scheduler configuration that names the TopoLVM extender. A config
  # file replaces kube-scheduler's `--kubeconfig`, so it carries the
  # distro's; the leader election flags still apply beside a file.
  schedulerConfig = {
    extender,
    kubeconfig,
  }: {
    apiVersion = "kubescheduler.config.k8s.io/v1";
    kind = "KubeSchedulerConfiguration";
    clientConnection = {inherit kubeconfig;};
    extenders = [extender];
  };

  # What the bundle takes (plain objects, applied as they are):
  #   - the namespace, at Pod Security level `privileged`
  #   - the org-pkgs manifest of the chosen variant. Its one StorageClass
  #     is left out; its node plugin runs on the machines with a device
  #     class only
  #   - one StorageClass per device class, each naming its class
  #   - with snapshots: a VolumeSnapshotClass, and where the distro ships
  #     no snapshot controller, org-pkgs' (CRDs and controller)
  # No CustomResourceDefinition carries the cluster's label: the writer
  # prunes its labelled objects only, and a pruned CRD would take every
  # LogicalVolume or VolumeSnapshot with it.
  objects = {
    # inputs.org-pkgs.lib
    orgLib,
    settings,
    # the node names with a device class
    nodeNames,
    # base64 of the webhook CA's PEM, one line (scoring `extender`)
    caBundle ? null,
    webhookSecretName ? null,
    labels,
    # render org-pkgs' snapshot controller (the distro ships none)
    snapshotController,
    normalizeDoc,
  }: let
    cfg = settings.storage.topolvm;
    inherit (orgLib) topolvm;
    extender = cfg.scoring == "extender";
    # helm writes the PriorityClass's value as `1e+06`, which the YAML
    # subset parser of this repo reads as a string and the API refuses:
    # it is an integer
    wholeNumber = obj:
      if obj.kind == "PriorityClass" && builtins.isString obj.value
      then obj // {value = builtins.floor (builtins.fromJSON obj.value);}
      else obj;
    parse = text: map (obj: wholeNumber (normalizeDoc obj)) (yaml.fromYAMLMulti text);
    mark = obj:
      if obj.kind == "CustomResourceDefinition"
      then obj
      else labelled labels obj;
    onNodes = obj:
      if obj.kind == "DaemonSet" && obj.metadata.name == "topolvm-node"
      then
        lib.recursiveUpdate obj {
          spec.template.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
            {
              matchExpressions = [
                {
                  key = "kubernetes.io/hostname";
                  operator = "In";
                  values = nodeNames;
                }
              ];
            }
          ];
        }
      else obj;
    manifest = topolvm.render (
      {
        scheduler = extender;
        inherit (cfg) snapshots;
      }
      // lib.optionalAttrs extender {
        webhookCABundle =
          if caBundle == null || caBundle == ""
          then throw "kube-cluster: storage.topolvm.scoring = \"extender\" needs the webhook's CA (the clan var `ca-bundle`): run `clan vars generate` first"
          else caBundle;
        inherit webhookSecretName;
      }
    );
    namespace = {
      apiVersion = "v1";
      kind = "Namespace";
      metadata = {
        name = topolvm.namespace;
        # the node plugin is privileged and mounts the host's /dev
        labels = lib.genAttrs ["pod-security.kubernetes.io/enforce" "pod-security.kubernetes.io/audit" "pod-security.kubernetes.io/warn"] (_: "privileged");
      };
    };
    storageClass = name: class: {
      apiVersion = "storage.k8s.io/v1";
      kind = "StorageClass";
      metadata =
        {name = storageClassName name;}
        // lib.optionalAttrs class.storageClass.default {
          annotations."storageclass.kubernetes.io/is-default-class" = "true";
        };
      inherit (topolvm) provisioner;
      parameters = {
        "csi.storage.k8s.io/fstype" = class.storageClass.fsType;
        ${topolvm.deviceClassParameter} = name;
      };
      # the scheduler picks the node first: an `Immediate` volume would
      # be made on a node before any pod is placed
      volumeBindingMode = "WaitForFirstConsumer";
      inherit (class.storageClass) reclaimPolicy allowVolumeExpansion;
    };
    snapshotClass = {
      apiVersion = "snapshot.storage.k8s.io/v1";
      kind = "VolumeSnapshotClass";
      metadata.name = snapshotClassName;
      driver = topolvm.provisioner;
      deletionPolicy = "Delete";
    };
  in
    map mark (
      [namespace]
      ++ map onNodes (builtins.filter (obj: obj.kind != "StorageClass") (parse manifest))
      ++ lib.mapAttrsToList storageClass (classesOf settings)
      ++ lib.optionals cfg.snapshots (
        lib.optionals snapshotController (parse (builtins.readFile orgLib.snapshot-controller.manifest))
        ++ [snapshotClass]
      )
    );

  # The kinds of the bundle that are custom resources although their
  # group ends in `k8s.io`, with the CRD the writer waits for.
  crdOfKind = settings:
    lib.optionalAttrs (settings.storage.topolvm.enable && settings.storage.topolvm.snapshots) {
      VolumeSnapshotClass = "volumesnapshotclasses.snapshot.storage.k8s.io";
    };
}
