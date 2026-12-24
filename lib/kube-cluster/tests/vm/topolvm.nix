# <distro>-topolvm and <distro>-topolvm-extender: TopoLVM in the kube
# services (specs/topolvm.md §8; D155, D157, D171, D175, D181). Four
# nodes on a `lan` site (the smallest transport: no fabric, no FRR).
# `alpha`, the server, names no device class. The agents `beta` and
# `gamma` have a spare virtual disk with the volume group `vg0` and the
# thin pool `pool0`: two machines alike, so the scheduler's other
# scores hardly tell them apart. `omega` names a device class but has
# no volume group.
#
# One body, two suites, because a cluster scores nodes by free space in
# one way (D175):
#   - `scoring = "capacity"` (<distro>-topolvm): every phase below.
#   - `scoring = "extender"` (<distro>-topolvm-extender): the host,
#     thick, capacity, delete and scoring phases, and the webhook phase.
#
# What it proves, each with a control that shows the check can fail:
#   - host: `lvmd` is a systemd unit, no lvmd pod exists, the node plugin
#     reads free space through the host's root-only socket (control:
#     `omega`, whose lvmd does not run, reports none; `alpha`, which
#     names no class, has no unit and no node plugin);
#   - missing group: on `omega` lvmd fails and names the volume group,
#     the node is Ready and a pod without a volume runs there (control:
#     no such line on `beta`);
#   - thick: a claim binds, a pod writes, the logical volume is on that
#     node and on no other;
#   - capacity: a pod whose volume fits one node lands there; one that
#     fits nowhere stays pending with the capacity reason;
#   - delete: a deleted claim frees its logical volume, and only its own;
#   - scoring: three pods, one after the other, land on the node with
#     more free space, though each would fit the other node too; then
#     the free space is moved to the other node and three more follow
#     it. Whatever node the scheduler's other scores prefer, one of the
#     two rounds goes against it. The running scheduler has
#     the `StorageCapacityScoring` gate on (`capacity`) or off
#     (`extender`);
#   - webhook (`extender`): the pod webhook mutated a pod with a TopoLVM
#     claim (control: a pod without one is untouched), its certificate
#     chains to the clan vars CA (control: not to another CA of the
#     cluster) and no cert-manager API exists (control: TopoLVM's does);
#   - expand: a claim grows while its pod runs, and the filesystem sees
#     it;
#   - thin: a thin class promises more than its pool holds, up to its
#     ratio, and refuses beyond (control: a claim that still fits runs);
#   - snapshot: a snapshot of a thin volume restores into a new claim
#     with the bytes of that moment (control: the source, changed since,
#     reads differently); a clone holds the source's bytes;
#   - restart: after an lvmd restart the volumes are served and a new
#     one is made; after a node reboot the data is still there;
#   - safety: the volume group and the thin pool are untouched at the
#     end.
#
# The volume group is made by a unit of the test that runs the LVM
# commands disko runs (pvcreate, vgcreate, lvcreate --type thin-pool):
# disko itself would own the VM's boot disk too. Not provable in a VM:
# real disks' failure.
# Shared by the k3s suites (services/k3s/tests/vm/topolvm*.nix); the
# rke2 twin follows (specs/topolvm.md §9).
{
  lib,
  nodes,
  distro,
  scoring,
}: let
  full = scoring == "capacity";
  suite = "${distro}-topolvm${lib.optionalString (!full) "-extender"}";
  marker = lib.toUpper (lib.replaceStrings ["-"] ["_"] suite);
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit = "k3s";
  agentUnit = "k3s";
  lvmdUnit = "lvmd-${distro}";

  number = {
    alpha = 1;
    beta = 2;
    gamma = 3;
    omega = 4;
  };
  address4 = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  address6 = lib.mapAttrs (_: n: "2001:db8:1::${toString n}") number;

  siteSettings = {
    kind = "lan";
    links.node = "lan";
  };
  clusterSettings = {
    network.site = "home";
    # Pinned id (§6.2): keeps the ranges and the HAProxy ports stable.
    cilium.id = 1;
    storage.topolvm = {
      enable = true;
      inherit scoring;
      snapshots = full;
      deviceClasses = {
        ssd = {
          volumeGroup = "vg0";
          default = true;
          spareGb = 1;
        };
        thin = {
          volumeGroup = "vg0";
          type = "thin";
          thinPool = "pool0";
          overprovisionRatio = 3;
          storageClass.fsType = "ext4";
        };
      };
    };
  };
  withGroup = {nodeDeviceClasses = ["ssd" "thin"];};

  varsOf = generator: file: nodes.alpha.clan.core.vars.generators."${generator}-${distro}".files.${file}.path;
in {
  name = suite;

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      meta.domain = "test.clan";

      machines = lib.mapAttrs (_: _: {}) number;

      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines =
            lib.mapAttrs (name: _: {
              settings.links.lan = {
                interface = "eth1";
                static = {
                  ipv4 = ["${address4.${name}}/24"];
                  ipv6 = ["${address6.${name}}/64"];
                };
                ra = false;
              };
            })
            number;
        };

        home = {
          module.name = "site";
          module.input = "self";
          roles.node = {
            settings = siteSettings;
            machines = lib.mapAttrs (_: _: {}) number;
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles = {
            server = {
              settings = clusterSettings;
              # no device class: no lvmd and no node plugin here
              machines.alpha.settings.clusterInit = true;
            };
            agent = {
              settings = clusterSettings;
              machines = {
                beta.settings = withGroup;
                gamma.settings = withGroup;
                # the class is declared; the volume group is not there
                omega.settings.nodeDeviceClasses = ["ssd"];
              };
            };
          };
        };
      };
    };
  };

  nodes = let
    node = {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      # the phases run busybox pods (airgap: preload the image)
      services.${distro}.images = [busyboxImage];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.curl
        pkgs.openssl
        pkgs.jq
      ];
    };
    # What disko does on a real machine, on the spare disk only: a
    # physical volume, the volume group and a thin pool. Once: a boot
    # that finds the group changes nothing.
    withDisk = {config, ...}: {
      imports = [node];
      virtualisation.emptyDiskImages = [16384];
      systemd.services.test-volume-group = {
        description = "The test's stand-in for disko: vg0 and its thin pool on the spare disk";
        wantedBy = ["multi-user.target"];
        requires = ["dev-vdb.device"];
        after = ["dev-vdb.device"];
        before = ["${lvmdUnit}.service"];
        path = [config.services.lvm.package];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if vgs vg0 >/dev/null 2>&1; then
            exit 0
          fi
          pvcreate /dev/vdb
          vgcreate vg0 /dev/vdb
          lvcreate --type thin-pool -L 2G -n pool0 vg0
        '';
      };
    };
  in {
    alpha = node;
    beta = withDisk;
    gamma = withDisk;
    omega = node;
  };

  testScript = ''
    ${lib.optionalString (!full) "import base64"}
    import json
    import time

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    FULL = ${
      if full
      then "True"
      else "False"
    }
    nodes = [alpha, beta, gamma, omega]
    NS = "topolvm-system"
    SSD = "topolvm-ssd"
    THIN = "topolvm-thin"
    UNITS = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40, "k": 10**3, "M": 10**6, "G": 10**9, "T": 10**12}
    MI = 2**20
    GI = 2**30


    def quantity(text):
        """A Kubernetes quantity in bytes."""
        for suffix, factor in UNITS.items():
            if text.endswith(suffix):
                return int(float(text[: -len(suffix)]) * factor)
        return int(float(text))


    def get(what, namespace=None):
        scope = f"-n {namespace} " if namespace else ""
        return json.loads(alpha.succeed(f"{KUBECTL} {scope}get {what} -o json"))


    def apply(obj):
        alpha.succeed(f"cat <<'EOF' | {KUBECTL} apply -f - >/dev/null\n{json.dumps(obj)}\nEOF")


    def claim(name, size, storage_class, source=None):
        spec = {"accessModes": ["ReadWriteOnce"], "storageClassName": storage_class, "resources": {"requests": {"storage": size}}}
        if source:
            spec["dataSource"] = source
        apply({"apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": {"name": name, "namespace": "default"}, "spec": spec})


    def pod(name, claims, node=None):
        """A busybox pod that mounts each claim at /data<i>; `node` pins it by a node selector (the scheduler still binds the volume)."""
        spec = {
            "terminationGracePeriodSeconds": 1,
            "containers": [
                {
                    "name": "main",
                    "image": "busybox:1.36.1",
                    "imagePullPolicy": "IfNotPresent",
                    "command": ["sleep", "infinity"],
                    "volumeMounts": [{"name": f"v{i}", "mountPath": f"/data{i}"} for i in range(len(claims))],
                }
            ],
            "volumes": [{"name": f"v{i}", "persistentVolumeClaim": {"claimName": c}} for i, c in enumerate(claims)],
        }
        if node:
            spec["nodeSelector"] = {"kubernetes.io/hostname": node}
        apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": "default"}, "spec": spec})


    def running(name, timeout=420):
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/{name} --timeout=10s", timeout=timeout)
        return get(f"pod {name}", "default")


    def volume(name, size, storage_class, node=None, source=None):
        """A claim and a pod of the same name; returns the node the pod runs on."""
        claim(name, size, storage_class, source)
        pod(name, [name], node)
        return running(name)["spec"]["nodeName"]


    def remove(*names, claims=True):
        listed = " ".join(names)
        alpha.succeed(f"{KUBECTL} delete pod {listed} --ignore-not-found --wait=true --timeout=180s")
        if claims:
            alpha.succeed(f"{KUBECTL} delete pvc {listed} --ignore-not-found --wait=true --timeout=180s")


    def pending_reason(name):
        """Why a pod is not scheduled, or None when it is."""
        for condition in get(f"pod {name}", "default")["status"].get("conditions", []):
            if condition["type"] == "PodScheduled" and condition["status"] == "False":
                return condition.get("message", "")
        return None


    def logical_volume(claim_name):
        """Where TopoLVM made a claim's volume: (node, LV name)."""
        volume_name = get(f"pvc {claim_name}", "default")["spec"]["volumeName"]
        record = get(f"logicalvolumes.topolvm.io {volume_name}")
        return record["spec"]["nodeName"], record["status"]["volumeID"]


    def lvs(machine):
        """The logical volumes of vg0 on a machine: {name: {"mib", "pool"}}."""
        report = json.loads(machine.succeed("lvs --reportformat json --units m --nosuffix -o lv_name,lv_size,pool_lv vg0"))
        return {lv["lv_name"]: {"mib": float(lv["lv_size"]), "pool": lv["pool_lv"]} for lv in report["report"][0]["lv"]}


    def free(node, storage_class):
        """What the scheduler knows of a node's free space for a class (CSIStorageCapacity), in bytes; None: no object."""
        for item in get("csistoragecapacities", NS)["items"]:
            labels = item.get("nodeTopology", {}).get("matchLabels", {})
            if item["storageClassName"] == storage_class and labels.get("topology.topolvm.io/node") == node:
                return quantity(item.get("capacity", "0"))
        return None


    def annotated(node, device_class):
        """What the node plugin read from lvmd (the Node annotation), in bytes; None: none."""
        value = get(f"node {node}")["metadata"].get("annotations", {}).get(f"capacity.topolvm.io/{device_class}")
        return None if value is None else int(value)


    def wait_free(node, storage_class, device_class, low, high, timeout=300):
        """Both views of a node's free space agree and lie in [low, high] (the provisioner polls once a minute)."""
        started = time.time()
        seen = None
        while time.time() - started < timeout:
            seen = (free(node, storage_class), annotated(node, device_class))
            # the two agree once the provisioner has polled since the last change
            if all(value is not None and low <= value <= high for value in seen) and abs(seen[0] - seen[1]) <= MI:
                return seen[0]
            time.sleep(5)
        raise AssertionError(f"{node}/{storage_class}: free space {seen} never came into [{low}, {high}]")


    def sha(pod_name, path="/data0/blob"):
        return alpha.succeed(f"{KUBECTL} exec {pod_name} -- sha256sum {path}").split()[0]


    def scheduler_gate():
        """The value of the StorageCapacityScoring gate in the running kube-scheduler (its own metrics)."""
        tls = "/var/lib/rancher/${distro}/server/tls"
        out = alpha.succeed(f"curl -sk --cert {tls}/client-admin.crt --key {tls}/client-admin.key https://127.0.0.1:10259/metrics | grep '^kubernetes_feature_enabled{{name=\"StorageCapacityScoring\"'")
        return int(float(out.split()[-1]))


    def scoring_round(tag, crowded, roomy):
        """Fill `crowded`, then three pods one after the other, each free to land on either node: where they land.
        Each volume fits both nodes, so the filter decides nothing; it takes most of what `crowded` has left."""
        volume(f"fill-{tag}", "11Gi", SSD, node=crowded)
        # the volume stays, the pod goes: the nodes differ by free space, not by pods
        remove(f"fill-{tag}", claims=False)
        low = wait_free(crowded, SSD, "ssd", 1700 * MI, 3 * GI)
        high = wait_free(roomy, SSD, "ssd", 10 * GI, 20 * GI)
        landed = []
        for i in range(3):
            landed.append(volume(f"score-{tag}-{i}", "1500Mi", SSD))
            remove(f"score-{tag}-{i}")
            # the crowded node still had room for it, and has for the next one
            assert free(crowded, SSD) >= 1700 * MI, f"{crowded} lost its free space: {free(crowded, SSD)}"
        print(f"SCORING {tag}: {crowded} has {low} free, {roomy} {high}; the pods landed on {landed}")
        remove(f"fill-{tag}")
        return landed


    start_all()

    with state_dump_on_failure(nodes, extra=[f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} get pvc,pv,sc,csistoragecapacities -A", f"{KUBECTL} get events -A --sort-by=.lastTimestamp | tail -n 40", f"{KUBECTL} -n {NS} logs deploy/topolvm-controller --all-containers --tail=40", "systemctl status ${lvmdUnit}.service --no-pager -l | tail -n 30", "lvs -a; vgs", "journalctl -u ${serverUnit} --no-pager -l | tail -n 60"]):
        with subtest("every node is Ready and TopoLVM runs"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=600)
            for node in [beta, gamma, omega]:
                node.wait_for_unit("${agentUnit}.service", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma node/omega --timeout=120s", timeout=600)
            for node in nodes:
                print_versions(node, ["kernel", "${distro}"])
            observe("lvmd version", beta, "$(systemctl show -p ExecStart --value ${lvmdUnit}.service | grep -o '/nix/store/[^ ]*/bin/lvmd' | head -n1) --version")
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} -n {NS} wait --for=condition=Available deployment/topolvm-controller --timeout=60s", timeout=900)
            alpha.wait_until_succeeds(f"test \"$({KUBECTL} -n {NS} get daemonset topolvm-node -o jsonpath='{{.status.numberReady}}')\" -ge 2", timeout=600)
            # the node plugins have asked lvmd once
            for name in ["beta", "gamma"]:
                alpha.wait_until_succeeds(f"{KUBECTL} get node {name} -o jsonpath='{{.metadata.annotations}}' | grep -F capacity.topolvm.io/thin >/dev/null", timeout=300)
            print("TOPOLVM_UP_OK")

        with subtest("host: lvmd is a systemd unit, no lvmd pod exists, the node plugin reads free space through the host socket"):
            with soft_checks("host") as check:
                for node in [beta, gamma]:
                    check(node.execute("systemctl is-active ${lvmdUnit}.service")[0] == 0, f"{node.name}: ${lvmdUnit}.service is active")
                    mode = node.succeed("stat -c '%F %a %U' /run/topolvm/lvmd.sock; stat -c '%a %U' /run/topolvm").split("\n")
                    check(mode[0] in ("socket 600 root", "socket 700 root") and mode[1] == "700 root", f"{node.name}: the socket and its directory are root's alone", f"{mode}")
                    check(node.execute("ss -Htln | grep -E '[:.]8080 ' >/dev/null")[0] != 0, f"{node.name}: lvmd opens no metrics port on the host")
                pods = get("pods -A")["items"]
                images = [c["image"] for p in pods for c in p["spec"]["containers"]]
                check(any("topolvm" in image for image in images), "control: the pod list holds TopoLVM's pods")
                lvmd_pods = [p["metadata"]["name"] for p in pods if "lvmd" in p["metadata"]["name"] or any((c.get("command") or [""])[0].endswith("lvmd") for c in p["spec"]["containers"])]
                check(lvmd_pods == [], "no pod runs lvmd", f"{lvmd_pods}")
                plugin = get("daemonset topolvm-node", NS)
                command = plugin["spec"]["template"]["spec"]["containers"][0]["command"]
                check("--lvmd-socket=/run/topolvm/lvmd.sock" in command, "the node plugin is given the host's socket", f"{command}")
                check(plugin["status"]["desiredNumberScheduled"] == 3, "the node plugin is wanted on the three machines with a device class", str(plugin["status"]))
                # the control of the whole phase: a machine that names no class
                check(alpha.execute("systemctl cat ${lvmdUnit}.service")[0] != 0 and alpha.execute("test -e /run/topolvm")[0] != 0, "control: alpha, which names no device class, has no lvmd unit and no socket directory")
                on_alpha = [p["metadata"]["name"] for p in pods if p["spec"].get("nodeName") == "alpha" and p["metadata"]["name"].startswith("topolvm-node")]
                check(on_alpha == [], "and no node plugin", f"{on_alpha}")
                # what lvmd answered, as the node plugin wrote it on the Node
                for name in ["beta", "gamma"]:
                    value = annotated(name, "ssd")
                    check(value is not None and value > 10 * GI, f"{name}: the node plugin reports the group's free space", f"{value}")
                    value = annotated(name, "thin")
                    check(value is not None and 5 * GI < value <= 6 * GI, f"{name}: the thin class offers three times its 2 GiB pool", f"{value}")
                # the control: no lvmd, no report
                check(annotated("omega", "ssd") is None, "control: omega, whose lvmd does not run, reports nothing")
                classes = {item["metadata"]["name"]: item for item in get("storageclass")["items"]}
                check(sorted(classes) == [SSD, THIN], "one StorageClass per device class, and no other", f"{sorted(classes)}")
                check(all(item["volumeBindingMode"] == "WaitForFirstConsumer" and item["parameters"]["topolvm.io/device-class"] == name.removeprefix("topolvm-") for name, item in classes.items()), "each names its device class and waits for the first consumer")
                check(classes[THIN]["parameters"]["csi.storage.k8s.io/fstype"] == "ext4" and classes[SSD]["parameters"]["csi.storage.k8s.io/fstype"] == "xfs", "each has its filesystem")
                labels = get(f"namespace {NS}")["metadata"]["labels"]
                check(labels.get("pod-security.kubernetes.io/enforce") == "privileged", "TopoLVM's namespace is at Pod Security level privileged")
            print("TOPOLVM_HOST_OK")

        with subtest("missing group: lvmd fails with the reason, the node is Ready, a pod without a volume runs"):
            with soft_checks("missing group") as check:
                omega.wait_until_succeeds("journalctl -u ${lvmdUnit}.service --no-pager -o cat | grep -F 'LVMD NOT STARTED' >/dev/null", timeout=120)
                line = omega.succeed("journalctl -u ${lvmdUnit}.service --no-pager -o cat | grep -F 'LVMD NOT STARTED' | tail -n1")
                check("volume group vg0 (device class ssd)" in line, "omega: the unit names the missing volume group and its class", line.strip()[:200])
                check(omega.execute("systemctl is-active ${lvmdUnit}.service")[0] != 0, "omega: ${lvmdUnit}.service does not run")
                check(omega.execute("pgrep -x lvmd")[0] != 0, "omega: no lvmd process")
                check(beta.execute("journalctl -u ${lvmdUnit}.service --no-pager -o cat | grep -F 'LVMD NOT STARTED' >/dev/null")[0] != 0, "control: beta's unit never said so")
                check(omega.execute("vgs vg0")[0] != 0, "omega: the service made no volume group")
                check(alpha.execute(f"{KUBECTL} wait --for=condition=Ready node/omega --timeout=5s")[0] == 0, "omega is Ready")
                check(omega.execute("systemctl is-active ${agentUnit}.service")[0] == 0, "omega: the distro runs")
                alpha.succeed(f"{KUBECTL} run plain-omega --image=busybox:1.36.1 --restart=Never --overrides='{{\"spec\":{{\"nodeName\":\"omega\",\"terminationGracePeriodSeconds\":1}}}}' -- sleep infinity")
                check(running("plain-omega")["spec"]["nodeName"] == "omega", "a pod without a volume runs on omega")
                check(free("omega", SSD) is None, "the scheduler knows no free space on omega")
            remove("plain-omega", claims=False)
            print("TOPOLVM_MISSING_GROUP_OK")

        with subtest("thick: a claim binds, a pod writes, the logical volume is on that node"):
            assert volume("thick-a", "1Gi", SSD, node="beta") == "beta"
            alpha.succeed(f"{KUBECTL} exec thick-a -- sh -c 'echo kept > /data0/file && sync && grep -x kept /data0/file'")
            with soft_checks("thick") as check:
                where, name = logical_volume("thick-a")
                check(where == "beta", "TopoLVM made the volume on beta", where)
                found = lvs(beta)
                check(name in found and found[name]["mib"] == 1024 and found[name]["pool"] == "", "beta holds a thick logical volume of 1 GiB", f"{found.get(name)}")
                check(name not in lvs(gamma), "control: gamma holds no such volume")
                check(get("pvc thick-a", "default")["status"]["phase"] == "Bound", "the claim is bound")
                check("xfs" in alpha.succeed(f"{KUBECTL} exec thick-a -- sh -c 'grep \" /data0 \" /proc/mounts'"), "the volume is the class's xfs")
            print("TOPOLVM_THICK_OK")

        with subtest("capacity: a pod whose volume fits one node lands there; one that fits nowhere stays pending with the reason"):
            # beta gave 1 GiB away: a size between the two fits gamma only
            free_high = wait_free("gamma", SSD, "ssd", 10 * GI, 20 * GI)
            free_low = wait_free("beta", SSD, "ssd", 10 * GI, free_high - 512 * MI)
            between = f"{(free_low + free_high) // 2 // MI}Mi"
            print(f"CAPACITY beta {free_low} gamma {free_high}: asking for {between}")
            assert volume("fits-one", between, SSD) == "gamma"
            claim("fits-none", "100Gi", SSD)
            pod("fits-none", ["fits-none"])
            alpha.wait_until_succeeds(f"{KUBECTL} get pod fits-none -o jsonpath='{{.status.conditions[?(@.type==\"PodScheduled\")].reason}}' | grep -x Unschedulable >/dev/null", timeout=120)
            time.sleep(20)
            reason = pending_reason("fits-none")
            with soft_checks("capacity") as check:
                check(reason is not None and "did not have enough free storage" in reason, "the pod that fits nowhere is pending for lack of free storage", str(reason)[:300])
                check(get("pvc fits-none", "default")["status"]["phase"] == "Pending", "its claim is not bound")
                where, _ = logical_volume("fits-one")
                check(where == "gamma", "the volume that fits one node is on gamma", where)
            remove("fits-none")
            print("TOPOLVM_CAPACITY_OK")

        with subtest("delete: a deleted claim frees its logical volume, and only its own"):
            _, gone = logical_volume("fits-one")
            _, kept = logical_volume("thick-a")
            assert gone in lvs(gamma)
            remove("fits-one")
            gamma.wait_until_succeeds(f"! lvs vg0/{gone}", timeout=180)
            with soft_checks("delete") as check:
                check(alpha.execute(f"{KUBECTL} get logicalvolumes.topolvm.io -o name | grep -F {gone}")[0] != 0, "TopoLVM's record of the volume is gone")
                check(kept in lvs(beta), "control: the other claim's volume is still there")
                check("kept" in alpha.succeed(f"{KUBECTL} exec thick-a -- cat /data0/file"), "and still holds its data")
                check("pool0" in lvs(gamma), "the thin pool is untouched")
            print("TOPOLVM_DELETE_OK")

        with subtest("scoring: three pods in a row land on the node with more free space, and follow it when it moves"):
            gate = scheduler_gate()
            assert gate == (1 if FULL else 0), f"scoring ${scoring}: the running scheduler has StorageCapacityScoring={gate}"
            if not FULL:
                alpha.wait_until_succeeds(f"test \"$({KUBECTL} -n {NS} get daemonset topolvm-scheduler -o jsonpath='{{.status.numberReady}}')\" = 1", timeout=300)
                assert get("pod -l app.kubernetes.io/component=scheduler", NS)["items"][0]["spec"]["nodeName"] == "alpha", "the TopoLVM scheduler runs on the server"
            else:
                assert alpha.execute(f"{KUBECTL} -n {NS} get daemonset topolvm-scheduler")[0] != 0, "scoring capacity: no TopoLVM scheduler"
                assert alpha.execute(f"{KUBECTL} get mutatingwebhookconfiguration topolvm-hook")[0] != 0, "scoring capacity: no pod webhook"
            remove("thick-a")
            first = scoring_round("one", crowded="beta", roomy="gamma")
            second = scoring_round("two", crowded="gamma", roomy="beta")
            # Whatever node the other scores prefer, one round goes
            # against it: without the storage score both would agree.
            assert first == ["gamma"] * 3 and second == ["beta"] * 3, f"the pods did not follow the free space: beta crowded {first}, gamma crowded {second}"
            print("TOPOLVM_SCORING_${lib.toUpper scoring}_OK")

    ${lib.optionalString (!full) ''
      #
          with subtest("webhook: the pod webhook mutated a pod with a TopoLVM claim; its certificate chains to the clan CA; no cert-manager"):
              volume("hooked", "1Gi", SSD)
              alpha.succeed(f"{KUBECTL} run unhooked --image=busybox:1.36.1 --restart=Never -- sleep infinity")
              running("unhooked")
              with soft_checks("webhook") as check:
                  hooked = get("pod hooked", "default")["spec"]["containers"][0].get("resources", {})
                  check("topolvm.io/capacity" in hooked.get("limits", {}) and "topolvm.io/capacity" in hooked.get("requests", {}), "the webhook gave the pod with a claim the capacity resource", f"{hooked}")
                  plain = get("pod unhooked", "default")["spec"]["containers"][0].get("resources", {})
                  check("topolvm.io/capacity" not in plain.get("limits", {}), "control: a pod without a claim is untouched", f"{plain}")
                  ca = "${varsOf "kube-topolvm-webhook" "ca.crt"}"
                  other = "${varsOf "kube-hubble" "ca.crt"}"
                  address = alpha.succeed(f"{KUBECTL} -n {NS} get service topolvm-controller -o jsonpath='{{.spec.clusterIP}}'").strip()
                  alpha.succeed(f"echo | openssl s_client -connect {address}:443 -servername topolvm-controller.{NS}.svc 2>/dev/null | openssl x509 -out /tmp/served.pem")
                  check(alpha.execute(f"openssl verify -CAfile {ca} -verify_hostname topolvm-controller.{NS}.svc /tmp/served.pem")[0] == 0, "the webhook's certificate chains to the clan vars CA and names the Service")
                  check(alpha.execute(f"openssl verify -CAfile {other} /tmp/served.pem")[0] != 0, "control: it does not chain to another CA of the cluster")
                  bundle = get("mutatingwebhookconfiguration topolvm-hook")["webhooks"][0]["clientConfig"]["caBundle"]
                  check(base64.b64decode(bundle).decode() == alpha.succeed(f"cat {ca}"), "the webhook configuration carries that CA")
                  secret = get("secret topolvm-mutatingwebhook --show-managed-fields", NS)
                  check(secret["type"] == "kubernetes.io/tls" and sorted(secret["data"]) == ["tls.crt", "tls.key"], "the serving certificate is a TLS Secret")
                  managers = [entry["manager"] for entry in secret["metadata"]["managedFields"]]
                  check(managers == ["clan-topolvm"], "written by the secrets unit, not by the bundle", f"{managers}")
                  check(alpha.execute(f"grep -RF -- \"$({KUBECTL} -n {NS} get secret topolvm-mutatingwebhook -o jsonpath='{{.data.tls\\.key}}' | head -c 64)\" /etc/clan-bootstrap/ >/dev/null")[0] != 0, "the bundle holds no key")
                  check(alpha.execute(f"grep -RF -- '{bundle[:64]}' /etc/clan-bootstrap/ >/dev/null")[0] == 0, "control: the same search finds the CA in the bundle")
                  groups = alpha.succeed(f"{KUBECTL} api-resources -o name")
                  check("cert-manager" not in groups and alpha.execute(f"{KUBECTL} get crd -o name | grep -F cert-manager")[0] != 0, "no cert-manager API exists")
                  check("logicalvolumes.topolvm.io" in groups, "control: the same list holds TopoLVM's API")
              remove("unhooked", claims=False)
              remove("hooked")
              print("TOPOLVM_WEBHOOK_OK")
    ''}
    ${lib.optionalString full ''
      #
          with subtest("expand: a claim grows while its pod runs, and the filesystem sees it"):
              volume("grow", "1Gi", SSD, node="beta")
              before = get("pod grow", "default")
              alpha.succeed(f"{KUBECTL} exec grow -- sh -c 'echo kept > /data0/file && sync'")
              alpha.succeed(f"{KUBECTL} patch pvc grow --type=merge -p '{{\"spec\":{{\"resources\":{{\"requests\":{{\"storage\":\"2Gi\"}}}}}}}}'")
              alpha.wait_until_succeeds(f"test \"$({KUBECTL} exec grow -- df -Pm /data0 | tail -n1 | awk '{{print $2}}')\" -gt 1800", timeout=300)
              with soft_checks("expand") as check:
                  _, name = logical_volume("grow")
                  check(lvs(beta)[name]["mib"] == 2048, "the logical volume is 2 GiB", f"{lvs(beta)[name]}")
                  after = get("pod grow", "default")
                  check(after["metadata"]["uid"] == before["metadata"]["uid"] and after["status"]["containerStatuses"][0]["restartCount"] == 0, "the pod ran throughout")
                  check("kept" in alpha.succeed(f"{KUBECTL} exec grow -- cat /data0/file"), "the data is there")
                  check(quantity(get("pvc grow", "default")["status"]["capacity"]["storage"]) == 2 * GI, "the claim reads 2 GiB")
              remove("grow")
              print("TOPOLVM_EXPAND_OK")

          with subtest("thin: a thin class promises more than its pool holds, up to its ratio, and refuses beyond"):
              # the pool holds 2 GiB; the ratio 3 offers 6 GiB
              volume("thin-a", "4Gi", THIN, node="beta")
              wait_free("beta", THIN, "thin", GI, 2 * GI)
              claim("thin-b", "3Gi", THIN)
              pod("thin-b", ["thin-b"], node="beta")
              alpha.wait_until_succeeds(f"{KUBECTL} get pod thin-b -o jsonpath='{{.status.conditions[?(@.type==\"PodScheduled\")].reason}}' | grep -x Unschedulable >/dev/null", timeout=120)
              time.sleep(20)
              with soft_checks("thin") as check:
                  _, name = logical_volume("thin-a")
                  found = lvs(beta)
                  check(found[name]["pool"] == "pool0" and found[name]["mib"] == 4096 and found["pool0"]["mib"] == 2048, "a 4 GiB thin volume lives in the 2 GiB pool", f"{found[name]} in {found['pool0']}")
                  reason = pending_reason("thin-b")
                  check(reason is not None and "did not have enough free storage" in reason, "3 GiB more would pass the ratio: the pod is pending for lack of free storage", str(reason)[:300])
                  # the control: what still fits is made
                  check(volume("thin-c", "2Gi", THIN, node="beta") == "beta", "control: 2 GiB more, up to the ratio, is made")
                  check(pending_reason("thin-b") is not None, "the refused pod is still pending")
              remove("thin-a", "thin-b", "thin-c")
              print("TOPOLVM_THIN_OK")

          with subtest("snapshot: a snapshot of a thin volume restores with the bytes of that moment; a clone holds the source's"):
              node = volume("source", "1Gi", THIN, node="gamma")
              alpha.succeed(f"{KUBECTL} exec source -- sh -c 'dd if=/dev/urandom of=/data0/blob bs=1M count=8 2>/dev/null && sync'")
              original = sha("source")
              apply({"apiVersion": "snapshot.storage.k8s.io/v1", "kind": "VolumeSnapshot", "metadata": {"name": "moment", "namespace": "default"}, "spec": {"volumeSnapshotClassName": "topolvm", "source": {"persistentVolumeClaimName": "source"}}})
              alpha.wait_until_succeeds(f"{KUBECTL} get volumesnapshot moment -o jsonpath='{{.status.readyToUse}}' | grep -x true >/dev/null", timeout=300)
              # the source changes after the snapshot
              alpha.succeed(f"{KUBECTL} exec source -- sh -c 'dd if=/dev/urandom of=/data0/blob bs=1M count=8 2>/dev/null && sync'")
              changed = sha("source")
              restored_on = volume("restored", "1Gi", THIN, source={"apiGroup": "snapshot.storage.k8s.io", "kind": "VolumeSnapshot", "name": "moment"})
              cloned_on = volume("cloned", "1Gi", THIN, source={"kind": "PersistentVolumeClaim", "name": "source"})
              with soft_checks("snapshot") as check:
                  check(changed != original, "control: the source reads differently since the snapshot")
                  check(sha("restored") == original, "the restored claim holds the bytes of the snapshot's moment")
                  check(sha("cloned") == changed, "the clone holds the source's bytes")
                  check(node == "gamma" and restored_on == "gamma" and cloned_on == "gamma", "the restore and the clone are on the source's node", f"{restored_on} {cloned_on}")
                  controllers = get("deployment snapshot-controller", "kube-system")["status"]
                  check(controllers.get("availableReplicas", 0) >= 1, "the snapshot controller of the bundle runs")
              remove("cloned")
              print("TOPOLVM_SNAPSHOT_OK")

          with subtest("restart: after an lvmd restart the volumes are served and a new one is made; after a reboot the data is there"):
              gamma.succeed("systemctl restart ${lvmdUnit}.service")
              gamma.wait_until_succeeds("systemctl is-active ${lvmdUnit}.service && test -S /run/topolvm/lvmd.sock", timeout=60)
              assert sha("restored") == original, "the restored volume changed over the lvmd restart"
              # the node plugin holds the socket's directory from the host: it reaches the new socket
              assert volume("after-restart", "1Gi", SSD, node="gamma") == "gamma"
              alpha.succeed(f"{KUBECTL} exec after-restart -- sh -c 'echo kept > /data0/file && sync'")
              _, thick_name = logical_volume("after-restart")
              _, thin_name = logical_volume("restored")
              print("TOPOLVM_LVMD_RESTART_OK")

              boot_id = alpha.succeed(f"{KUBECTL} get node gamma -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
              # the Cilium operator of the node that goes down gives up its lease: an exit it means
              expect_daemon_abort(r"Leader election lost, shutting down")
              expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
              scan_before_stop(gamma)
              gamma.shutdown()
              gamma.start()
              gamma.wait_for_unit("${agentUnit}.service", timeout=600)
              alpha.wait_until_succeeds(
                  f"test \"$({KUBECTL} get node gamma -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot_id}' && "
                  f"{KUBECTL} wait --for=condition=Ready node/gamma --timeout=10s",
                  timeout=600,
              )
              gamma.wait_until_succeeds("systemctl is-active ${lvmdUnit}.service", timeout=120)
              found = lvs(gamma)
              assert thick_name in found and thin_name in found and "pool0" in found, f"gamma's volumes after the reboot: {sorted(found)}"
              # the kubelet ended the node's pods before the shutdown
              # (DP-F22) and nothing owns a bare pod: new pods read the
              # same claims
              remove("after-restart", "restored", "source", claims=False)
              pod("after-reboot", ["after-restart", "restored"])
              assert running("after-reboot", timeout=600)["spec"]["nodeName"] == "gamma"
              with soft_checks("reboot") as check:
                  check("kept" in alpha.succeed(f"{KUBECTL} exec after-reboot -- cat /data0/file"), "the thick volume holds its data after the reboot")
                  check(sha("after-reboot", "/data1/blob") == original, "the thin volume holds its bytes after the reboot")
              remove("after-reboot", claims=False)
              alpha.succeed(f"{KUBECTL} delete volumesnapshot moment --wait=true --timeout=180s")
              remove("after-restart", "restored", "source")
              print("TOPOLVM_REBOOT_OK")
    ''}
        with subtest("safety: the volume group and the thin pool are untouched, and no volume is left behind"):
            with soft_checks("safety") as check:
                for node in [beta, gamma]:
                    node.wait_until_succeeds("test \"$(lvs --noheadings -o lv_name vg0 | wc -l)\" = 1", timeout=180)
                    found = lvs(node)
                    check(sorted(found) == ["pool0"] and found["pool0"]["mib"] == 2048, f"{node.name}: vg0 holds its thin pool and nothing else", f"{found}")
                    check(node.succeed("vgs --noheadings -o pv_count,vg_size --units m --nosuffix vg0").split()[0] == "1", f"{node.name}: vg0 has its one disk")
                check(omega.execute("vgs vg0")[0] != 0, "omega: still no volume group")
                check(get("logicalvolumes.topolvm.io")["items"] == [], "TopoLVM holds no volume record")
            print("TOPOLVM_SAFETY_OK")

    print("${marker}_OK")
  '';
}
