# A worker that boots the image file (specs/tailnet-services.md §9). The
# suite `-elastic` runs the worker's configuration in a VM of the test
# driver; here `gamma` is the disk a provider gets, started by its own
# loader. No command runs on it: the suite sees what the cluster, the
# tailnet and a client see. `client` is the provider too.
{
  lib,
  distro,
  # an inventory of these suites -> its machines' configurations
  configurationsOf,
  # org-pkgs' nixosModules.hcloud-image-build
  imageModule,
}: {
  pkgs,
  config,
  ...
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta"];
    elastic = ["gamma"];
  };
  inherit (base) vip4;
  port = 8091;
  # by the order of the names: alpha, beta, client, gamma, gate, head
  addresses = {
    client = "192.168.1.3";
    gamma = "192.168.1.4";
    head = "192.168.1.6";
  };
  mac = "52:54:00:12:01:04";
  # the driver names a card eth1; this machine finds its own by its address
  uplinks = base.clan.inventory.instances.uplink.roles.default.machines;
  inventory =
    lib.updateManyAttrsByPath [
      {
        path = ["instances" "uplink" "roles" "default" "machines" "gamma" "settings" "links"];
        update = _: {public = removeAttrs uplinks.gamma.settings.links.wan ["interface"] // {match.mac = mac;};};
      }
    ]
    base.clan.inventory;
  image =
    ((configurationsOf {
        inherit (base.clan) directory;
        inherit inventory;
      }).gamma.extendModules {
        modules = [
          imageModule
          {
            hcloudImage.metadata.enable = false;
            image.repart.compression.level = lib.mkForce 3;
            clanServices.elastic.metadata = "http://${addresses.client}:${toString port}/hetzner/v1";
            networking.hosts.${addresses.head} = ["head"];
            security.pki.certificateFiles = ["${base.certs pkgs}/cert.pem"];
            services.${distro}.images = [(base.busybox pkgs)];
            systemd.tmpfiles.rules = lib.mkIf (distro == "rke2") [
              "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf (base.busybox pkgs))} - - - - ${base.busybox pkgs}"
            ];
            # its log is all the suite sees of it when it fails
            services.journald.settings.Journal = {
              ForwardToConsole = true;
              TTYPath = "/dev/ttyS0";
              MaxLevelConsole = "info";
            };
          }
        ];
      })
      .config
      .system
      .build
      .hcloudImage;
  disk = pkgs.runCommand "worker.raw" {nativeBuildInputs = [pkgs.zstd];} ''
    zstd --decompress ${image}/*.raw.zst -o $out
  '';
  qemu = config.qemu.package;
  start = toString [
    "${qemu}/bin/qemu-kvm -m ${
      if distro == "k3s"
      then "3584"
      else "4096"
    } -smp 2"
    "-smbios type=1,manufacturer=Hetzner"
    "-device virtio-scsi-pci"
    "-drive file={disk},if=none,id=root,format=qcow2"
    "-device scsi-hd,drive=root"
    "-netdev vde,id=net,sock=$QEMU_VDE_SOCKET_1"
    "-device virtio-net-pci,netdev=net,mac=${mac}"
  ];
in {
  # the cluster is told the same link names as the image: Cilium takes one
  # list of devices for all nodes
  clan = base.clan // {inherit inventory;};
  nodes =
    base.nodes
    // {
      client = {
        imports = [base.nodes.client];
        networking.firewall.allowedTCPPorts = [port];
      };
    };

  testScript =
    base.script
    + ''
      import os
      import shlex
      import subprocess
      import time

      data = alpha.succeed(f"echo {key_of('gamma')} | ${distro}-${distro}-user-data")
      place = "/run/provider/hetzner/v1"
      client.succeed(f"mkdir -p {place}/metadata; echo 4711 > {place}/metadata/instance-id; cat > {place}/userdata <<'EOF'\n{data}\nEOF")
      client.succeed("systemd-run --unit=metadata $(command -v python3) -m http.server --directory /run/provider ${toString port}")
      client.wait_for_open_port(${toString port})
      ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
      alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
      # every node has to have read the change, and one answer is one node's:
      # each connection may go to another
      client.wait_until_succeeds("for i in $(seq 20); do for host in ${vip4} '[${base.vip6}]'; do curl -sf -m 2 -o /dev/null http://$host/cgi-bin/ip || exit 1; done; done", timeout=120)

      overlay = os.environ["TMPDIR"] + "/worker.qcow2"
      subprocess.run(["${qemu}/bin/qemu-img", "create", "-q", "-f", "qcow2", "-F", "raw", "-b", "${disk}", overlay, "20G"], check=True)
      worker = create_machine("${start}".format(disk=overlay), name="worker")

      def serves(node):
          """Until it is Ready and its pod answers the client."""
          started = time.monotonic()
          try:
              alpha.wait_until_succeeds(f"{KUBECTL} get node {node} | grep -w Ready", timeout=420)
              took = time.monotonic() - started
              # after a power cut the cluster shows the pod's old state for a
              # while: its name is all this asks, its answers are the proof
              pod = alpha.wait_until_succeeds(f"{KUBECTL} get pods -l app=web --field-selector spec.nodeName={node} -o name | grep .", timeout=180).strip().removeprefix("pod/")
              client.wait_until_succeeds(f"(for i in $(seq 20); do curl -sN -m 1 http://${vip4}/cgi-bin/stream | head -1; done || true) | grep -x {pod}", timeout=240)
          except Exception:
              print(alpha.execute(f"{KUBECTL} get nodes,pods -A -o wide")[1])
              print(head.execute("headscale nodes list")[1])
              # the worker's own view, from a pod with the host's root
              look = "export PATH=/run/current-system/sw/bin; grep ' / ' /proc/mounts; for f in /var/log/pods/*/*/*.log; do echo == $f; tail -n 4 $f; done; cd /var/lib/rancher/*/agent/containerd; echo empty programs:; ls -la io.containerd.snapshotter.v1.overlayfs/snapshots/*/fs/bin/busybox io.containerd.snapshotter.v1.overlayfs/snapshots/*/fs/bin/sh | head; md5sum io.containerd.snapshotter.v1.overlayfs/snapshots/*/fs/bin/sh; find io.containerd.snapshotter.v1.overlayfs/snapshots -type f -perm -100 -size 0 | head -20; echo log:; grep -iE 'level=(error|warn)' containerd.log | tail -n 25"
              alpha.execute(f"{KUBECTL} -n kube-system debug node/{node} --profile=sysadmin --image=$({KUBECTL} -n kube-system get ds cilium -o jsonpath='{{.spec.template.spec.containers[0].image}}') --image-pull-policy=Never -- chroot /host /run/current-system/sw/bin/bash -c {shlex.quote(look)}; sleep 15")
              print(alpha.execute(f"for pod in $({KUBECTL} -n kube-system get pods -o name | grep node-debugger); do {KUBECTL} -n kube-system logs $pod; {KUBECTL} -n kube-system describe $pod | tail -8; done 2>&1")[1])
              print(gate.execute("ip route show ${vip4}; vtysh -c 'show bgp summary' | tail -12")[1])
              print(client.execute("tail -20 /tmp/answers")[1])
              agent = alpha.execute(f"{KUBECTL} -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName={node} -o name")[1].strip()
              print(alpha.execute(f"for c in 'status --verbose' 'bpf lb list' 'monitor --type drop'; do timeout 8 env {KUBECTL} -n kube-system exec {agent} -c cilium-agent -- cilium-dbg $c 2>&1 | grep -iE 'device|masq|203.0.113|drop' | head -20; done")[1])
              raise
          print(f"{node}: Ready after {took:.0f} s, serves the public address after {time.monotonic() - started:.0f} s")

      try:
          with subtest("the image boots and joins under load"):
              start_asking()
              worker.start(allow_reboot=True)
              serves("${distro}-4711")
              failed = stop_asking("the image joins")
              assert not failed, failed
              grown = alpha.succeed(f"{KUBECTL} get node ${distro}-4711 -o jsonpath='{{.status.capacity.ephemeral-storage}}'").strip()
              print(f"its disk: {grown}")
              assert int(grown.removesuffix("Ki")) > 17 * 1024 * 1024, grown

          with subtest("it boots a second time from what is on its disk"):
              boot = alpha.succeed(f"{KUBECTL} get node ${distro}-4711 -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
              worker.crash()
              client.succeed("sleep 5")
              worker.start(allow_reboot=True)
              alpha.wait_until_succeeds(f"test \"$({KUBECTL} get node ${distro}-4711 -o jsonpath='{{.status.nodeInfo.bootID}}')\" != {boot}", timeout=300)
              serves("${distro}-4711")
              # and by its own name on the tailnet
              names = head.succeed("headscale nodes list")
              assert "${distro}-4711" in names and "nixos" not in names, names
          print("TAILNET_ELASTIC_IMAGE_OK")
      finally:
          worker.crash()
    '';
}
