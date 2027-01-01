# k3s-modes (specs/netif.md N4, use case U2): one machine with a
# NetworkManager `default` mode and an IfState `kubernetes` mode. It is on
# the tailnet in both; the single-node cluster exists in the `kubernetes`
# mode only. The machine is booted default → kubernetes → default →
# kubernetes: the default mode has nothing of the cluster, and the cluster
# comes back with its state after a round trip.
{lib}: let
  marker = "K3S_MODES";
  kubeconfig = "/etc/rancher/k3s/k3s.yaml";
  base = import ../../../../lib/kube-cluster/tests/vm/tailnet-base.nix {
    inherit lib;
    distro = "k3s";
    servers = ["alpha"];
    workers = [];
    machineSettings.alpha.modes = ["kubernetes"];
  };
in {
  name = "k3s-modes";

  clan = lib.recursiveUpdate base.clan {
    inventory.instances.modes = {
      module.name = "modes";
      module.input = "self";
      roles.default.machines.alpha.settings.modes = {
        default.manager = "networkmanager";
        kubernetes.manager = "ifstate";
      };
    };
  };

  nodes =
    base.nodes
    // {
      alpha = {
        config,
        pkgs,
        ...
      }: {
        imports = [base.nodes.alpha];
        environment = {
          systemPackages = [pkgs.cilium-cli];
          sessionVariables.KUBECONFIG = kubeconfig;
          etc."netif-mode".text = config.clanServices.networking.mode.name;
        };
        # the test's own management NIC is nobody's link
        networking.networkmanager.unmanaged = ["interface-name:eth0"];
      };
    };

  testScript = {nodes, ...}: let
    kubernetes = "${nodes.alpha.system.build.toplevel}/specialisation/kubernetes";
  in ''
    import os

    ${base.script}
    ${import ../../../../tests/ifstate-noop.nix}

    def boot(mode_init):
        """Boot the machine into one mode, as the boot menu does."""
        # the only node goes down on purpose: the Cilium operator gives
        # up its lease, and an agent that starts before the API finds none
        expect_daemon_abort(r"Leader election lost, shutting down")
        expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
        scan_before_stop(alpha)
        alpha.shutdown()
        if mode_init:
            os.environ["QEMU_KERNEL_PARAMS"] = f"init={mode_init}"
        else:
            os.environ.pop("QEMU_KERNEL_PARAMS", None)
        alpha.start()
        alpha.wait_for_unit("multi-user.target", timeout=300)

    def default_mode():
        assert alpha.succeed("cat /etc/netif-mode").strip() == "default"
        alpha.succeed("systemctl is-active NetworkManager.service")
        alpha.wait_until_succeeds("ip -4 -o addr show dev eth1 | grep -F '192.168.1.1/24' >/dev/null", timeout=120)
        # nothing of the cluster or its transport: no unit, no link, no forwarding, no firewall rule
        for unit in ["k3s", "haproxy", "ifstate", "k3s-k3s-bootstrap-apply", "k3s-k3s-pki-seed"]:
            alpha.fail(f"systemctl cat {unit}.service")
        links = alpha.succeed("ip -o link show").strip()
        for name in ["cilium_host", "cilium_net", "lxc"]:
            assert name not in links, f"{name} exists in the default mode:\n{links}"
        alpha.fail("test -e /etc/rancher/k3s/config.yaml")
        alpha.fail("mountpoint -q /sys/fs/bpf && grep -q cilium /proc/mounts")
        alpha.fail("nft list ruleset | grep -F 'cilium' >/dev/null")
        assert alpha.succeed("sysctl -n net.ipv4.ip_forward").strip() == "0"

    def kubernetes_mode():
        assert alpha.succeed("cat /etc/netif-mode").strip() == "kubernetes"
        alpha.fail("systemctl cat NetworkManager.service")
        alpha.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
        alpha.wait_for_unit("haproxy.service", timeout=240)
        alpha.wait_for_unit("k3s.service", timeout=600)
        alpha.wait_until_succeeds(
            "systemctl show -p Result --value k3s-k3s-bootstrap-apply | grep '^success$' >/dev/null",
            timeout=900,
        )
        alpha.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha --timeout=120s", timeout=300)
        # The kubelet ended every pod before the planned shutdown (the
        # kube drain). Such a pod stays as `Failed` until the cluster's
        # pod garbage collection takes it, and `cilium status` counts
        # the old operator pod as an error: remove them, as the
        # collector would.
        alpha.succeed("kubectl delete pods -A --field-selector status.phase=Failed --ignore-not-found --wait=false")
        alpha.wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status --wait --wait-duration 10s", timeout=300)

    try:
        alpha.wait_for_unit("multi-user.target", timeout=300)

        with subtest("the default mode has nothing of the cluster (N4)"):
            default_mode()
            at = join(alpha, key_of("alpha"))
            print("${marker}_DEFAULT_OK")

        with subtest("rebooted into the kubernetes mode: the cluster bootstraps"):
            boot("${kubernetes}/init")
            kubernetes_mode()
            alpha.succeed("kubectl create namespace modes")
            alpha.succeed("kubectl create configmap -n modes survives --from-literal=boot=first")
            alpha.succeed("kubectl run -n modes probe --image=busybox:1.36.1 --restart=Always -- sleep infinity")
            alpha.wait_until_succeeds("kubectl wait -n modes --for=condition=Ready pod/probe --timeout=120s", timeout=240)
            assert alpha.succeed("tailscale ip").split() == at, "the machine has another tailnet address in this mode"
            uid = alpha.succeed("kubectl get node alpha -o jsonpath='{.metadata.uid}'").strip()
            # a network reapply under the running node changes nothing
            alpha.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            assert_ifstate_noop(alpha)
            alpha.succeed("kubectl exec -n modes probe -- nc -z -w 3 10.2.0.1 443")
            print("${marker}_CLUSTER_OK")

        with subtest("back in the default mode: the cluster is gone from the system, its state stays on disk"):
            boot(None)
            default_mode()
            alpha.succeed("test -d /var/lib/rancher/k3s/server/db")
            print("${marker}_BACK_OK")

        with subtest("the kubernetes mode again: the same cluster, with its objects"):
            boot("${kubernetes}/init")
            kubernetes_mode()
            assert alpha.succeed("kubectl get node alpha -o jsonpath='{.metadata.uid}'").strip() == uid
            assert alpha.succeed("kubectl get configmap -n modes survives -o jsonpath='{.data.boot}'").strip() == "first"
            # a bare pod ended at the planned shutdown and nothing owns
            # it: made again (the ConfigMap above is what survived)
            alpha.succeed("kubectl delete pod -n modes probe --ignore-not-found --wait=true --timeout=120s")
            alpha.succeed("kubectl run -n modes probe --image=busybox:1.36.1 --restart=Always -- sleep infinity")
            alpha.wait_until_succeeds("kubectl wait -n modes --for=condition=Ready pod/probe --timeout=120s", timeout=300)
            alpha.wait_until_succeeds("kubectl exec -n modes probe -- nc -z -w 3 10.2.0.1 443", timeout=120)
            print("${marker}_RETURN_OK")

        print("${marker}_OK")
    except Exception:
        for command in [
            "cat /etc/netif-mode >&2; ip -br link >&2; ip -br addr >&2; ip route >&2",
            "systemctl --failed --no-pager >&2",
            "journalctl -u k3s --no-pager -l | tail -n 80 >&2",
            "journalctl -u k3s-k3s-bootstrap-apply --no-pager -l | tail -n 60 >&2 || true",
            "journalctl -u haproxy --no-pager -l | tail -n 40 >&2",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "kubectl get events -A --sort-by=.lastTimestamp | tail -n 80 >&2 || true",
            "cilium status >&2 || true",
            "ifstatecli --config /etc/ifstate/ifstate.yaml check >&2 || true",
        ]:
            alpha.execute(command)
        raise
  '';
}
