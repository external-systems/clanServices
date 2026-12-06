{
  lib,
  inputs,
  distro,
}: let
  clusterA = "${distro}-a";
  clusterB = "${distro}-b";
  clusterC = "${distro}-c";
  k3s = distro == "k3s";
  runtimeUnit =
    if k3s
    then "k3s.service"
    else "rke2-server.service";
  marker = "${lib.toUpper distro}_CLUSTERMESH_SELECTIVE_OK";
  underlayIp = name: "192.168.1.${
    toString
    {
      alpha = 1;
      beta = 2;
      gamma = 3;
      delta = 4;
    }
        .${
      name
    }
  }";
  stableIp = name: "192.168.77.${
    toString
    {
      alpha = 1;
      beta = 2;
      gamma = 3;
      delta = 4;
    }
        .${
      name
    }
  }";
  stableIp6 = name: "fd77::${
    toString
    {
      alpha = 1;
      beta = 2;
      gamma = 3;
      delta = 4;
    }
        .${
      name
    }
  }";
  clusterSettings = id: peers: {
    network.fabric = "mesh";
    cilium.id = id;
    mesh.peers = peers;
  };
  busyboxImage = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
  commonNode = name: {pkgs, ...}: {
    imports = [
      (import ../../../../tests/ifstate-vm.nix {
        ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
        addresses = ["${underlayIp name}/24"];
      })
    ];
    virtualisation = {
      cores = 2;
      # RKE2 needs 4 GiB (AGENTS.md)
      memorySize =
        if k3s
        then 3584
        else 4096;
      diskSize = 8192;
    };
    environment.sessionVariables.KUBECONFIG = "/etc/rancher/${distro}/${distro}.yaml";
    environment.systemPackages = [
      pkgs.kubectl
      pkgs.cilium-cli
      pkgs.jq
      pkgs.socat
      pkgs.tcpdump
    ];
    services.${distro}.images = [(busyboxImage pkgs)];
  };
in {
  name = "${distro}-clustermesh-selective";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      node_transport = ../../../../lib/node-transport-interface.nix;
    };
    inventory = {
      meta.domain = "test.clan";
      machines = {
        alpha = {};
        beta = {};
        gamma = {};
        delta = {};
      };
      instances = {
        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            # one LAN: the fast timers (the default between sites is `wan`)
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd77::/64";
            leaf.settings.site = "lab";
            spine.machines.delta.settings = {
              ipv4 = stableIp "delta";
              ipv6 = stableIp6 "delta";
              endpoint = underlayIp "delta";
            };
            leaf.machines = lib.genAttrs ["alpha" "beta" "gamma"] (name: {
              settings = {
                ipv4 = stableIp name;
                ipv6 = stableIp6 name;
                endpoint = underlayIp name;
              };
            });
          };
        };
        ${clusterA} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 1 [clusterB];
            machines.alpha.settings.clusterInit = true;
          };
        };
        ${clusterB} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 2 [
              clusterA
              clusterC
            ];
            machines.beta.settings.clusterInit = true;
          };
        };
        ${clusterC} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 3 [clusterB];
            machines.gamma.settings.clusterInit = true;
          };
        };
      };
    };
  };

  nodes = {
    alpha = commonNode "alpha";
    beta = commonNode "beta";
    gamma = commonNode "gamma";
    delta = commonNode "delta";
  };

  testScript = ''
    ${import ./mesh-checks.nix}

    def fail_dump(m):
        for cmd in [
            "ip -br addr >&2",
            "ip route >&2; ip -6 route >&2",
            "journalctl -u ${runtimeUnit} --no-pager -l | tail -n 60 >&2 || true",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "kubectl describe pod -n kube-system -l k8s-app=clustermesh-apiserver --request-timeout=10s >&2 || true",
            "timeout 20 cilium status >&2 || true",
            "timeout 20 cilium clustermesh status >&2 || true",
            "kubectl -n kube-system exec ds/cilium -- cilium-dbg service list >&2 || true",
            "kubectl get endpointslice -A -o wide >&2 || true",
            "kubectl -n kube-system exec ds/cilium -- cilium-dbg troubleshoot clustermesh >&2 || true",
            "kubectl -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg troubleshoot ${clusterB} >&2 || true",
            "timeout 20 cilium bgp peers >&2 || true",
            "kubectl get ciliumbgpclusterconfig,ciliumbgppeerconfig,ciliumbgpadvertisement -o yaml >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=cilium --all-containers=true --tail=80 >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=clustermesh-apiserver --all-containers=true --tail=80 >&2 || true",
            "vtysh -c 'show ip route' >&2 || true",
            "vtysh -c 'show bgp ipv4 unicast' >&2 || true",
        ]:
            m.execute(cmd)

    try:
        start_all()
        with subtest("underlay and runtime up"):
            machines = [alpha, beta, gamma]
            for m in machines + [delta]:
                m.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
            for m in machines:
                m.wait_for_unit("haproxy.service", timeout=240)
                m.wait_for_unit("${runtimeUnit}", timeout=600)

        with subtest("three clusters bootstrap"):
            for m, cluster in [(alpha, "${clusterA}"), (beta, "${clusterB}"), (gamma, "${clusterC}")]:
                m.wait_until_succeeds(
                    f"systemctl show -p Result --value ${distro}-{cluster}-bootstrap-apply | grep '^success$' >/dev/null",
                    timeout=900,
                )
                m.wait_until_succeeds(
                    f"systemctl show -p Result --value ${distro}-{cluster}-clustermesh-secrets | grep '^success$' >/dev/null",
                    timeout=300,
                )
                m.wait_until_succeeds("cilium status", timeout=240)
                m.wait_until_succeeds(
                    "kubectl wait --for=condition=Ready pod -n kube-system -l k8s-app=clustermesh-apiserver --timeout=180s",
                    timeout=300,
                )
                m.wait_until_succeeds("test $(kubectl get ciliumbgpclusterconfig --no-headers | wc -l) -eq 1", timeout=180)
                m.wait_until_succeeds("test $(kubectl get ciliumbgppeerconfig --no-headers | wc -l) -eq 1", timeout=180)
                m.wait_until_succeeds("test $(kubectl get ciliumbgpadvertisement --no-headers | wc -l) -eq 2", timeout=180)
                m.wait_until_succeeds("test $(cilium bgp peers | grep -c established) -eq 1", timeout=240)

        with subtest("exposed apiserver serves mTLS health"):
            # Prove the exposed apiserver path independently of peering state.
            for m in machines:
                m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.ca\\.crt}' | base64 -d > /tmp/clustermesh-ca.crt")
                m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.tls\\.crt}' | base64 -d > /tmp/clustermesh-client.crt")
                m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.tls\\.key}' | base64 -d > /tmp/clustermesh-client.key")
            alpha.wait_until_succeeds("curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5 https://172.16.2.79:2379/health -o /dev/null -w '%{http_code}' | grep -x 200 >/dev/null", timeout=240)
            beta.wait_until_succeeds("curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5 https://172.16.1.79:2379/health -o /dev/null -w '%{http_code}' | grep -x 200 >/dev/null", timeout=240)
            beta.wait_until_succeeds("curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5 https://172.16.3.79:2379/health -o /dev/null -w '%{http_code}' | grep -x 200 >/dev/null", timeout=240)
            gamma.wait_until_succeeds("curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5 https://172.16.2.79:2379/health -o /dev/null -w '%{http_code}' | grep -x 200 >/dev/null", timeout=240)

        # Symmetric selective edges A<->B and B<->C only; peering is not transitive.
        with subtest("selective peering is not transitive"):
            alpha.wait_until_succeeds("cilium clustermesh status | grep '${clusterB}' >/dev/null", timeout=300)
            alpha.fail("cilium clustermesh status | grep '${clusterC}' >/dev/null")
            beta.wait_until_succeeds("cilium clustermesh status | grep '${clusterA}' >/dev/null", timeout=300)
            beta.wait_until_succeeds("cilium clustermesh status | grep '${clusterC}' >/dev/null", timeout=300)
            gamma.wait_until_succeeds("cilium clustermesh status | grep '${clusterB}' >/dev/null", timeout=300)
            gamma.fail("cilium clustermesh status | grep '${clusterA}' >/dev/null")

        with subtest("DP-K8: KVStoreMesh connects to exactly the selected peers"):
            assert_kvstoremesh(alpha, ["${clusterB}"], hold=60)
            assert_kvstoremesh(beta, ["${clusterA}", "${clusterC}"], hold=60)
            assert_kvstoremesh(gamma, ["${clusterB}"], hold=60)

        with subtest("datapath bounds remote clusters"):
            # Native peering also bounds remote pod-route policy. Cilium
            # advertises per-node /24 + /64 allocations, not the whole pool.
            for m in machines:
                m.wait_until_succeeds("ip route show 10.3.0.0/24 | grep . >/dev/null", timeout=240)
                m.wait_until_succeeds("ip -6 route show fd10:3::/64 | grep . >/dev/null", timeout=240)
            alpha.fail("ip route show 10.5.0.0/24 | grep . >/dev/null")
            alpha.fail("ip -6 route show fd10:5::/64 | grep . >/dev/null")
            gamma.fail("ip route show 10.1.0.0/24 | grep . >/dev/null")
            gamma.fail("ip -6 route show fd10:1::/64 | grep . >/dev/null")
            beta.wait_until_succeeds("ip route show 10.1.0.0/24 | grep . >/dev/null", timeout=240)
            beta.wait_until_succeeds("ip route show 10.5.0.0/24 | grep . >/dev/null", timeout=240)
            beta.wait_until_succeeds("ip -6 route show fd10:1::/64 | grep . >/dev/null", timeout=240)
            beta.wait_until_succeeds("ip -6 route show fd10:5::/64 | grep . >/dev/null", timeout=240)

        # Global Services synchronize only across the selected edges.
        with subtest("global Services sync only on selected edges"):
            for m, cluster in [(alpha, "CLUSTER_A"), (beta, "CLUSTER_B"), (gamma, "CLUSTER_C")]:
                m.succeed(f"kubectl create deployment global-web --image=busybox:1.36.1 -- /bin/sh -c 'echo {cluster} > /tmp/index.html; httpd -f -p 80 -h /tmp'")
                m.succeed("kubectl expose deployment global-web --port=80")
                m.succeed("kubectl annotate service global-web service.cilium.io/global=true")
                m.wait_until_succeeds("kubectl rollout status deployment/global-web --timeout=180s", timeout=240)
                m.succeed("kubectl run probe --image=busybox:1.36.1 --restart=Never --command -- sleep 3600")
                m.wait_until_succeeds("kubectl get pod probe -o jsonpath='{.status.phase}' | grep Running >/dev/null", timeout=120)

            alpha.wait_until_succeeds("curl -sf --unix-socket /var/run/cilium/cilium.sock http://localhost/v1/service | jq -e --arg ip \"$(kubectl get service global-web -o jsonpath='{.spec.clusterIP}')\" '[.[] | select(.spec[\"frontend-address\"].ip == $ip) | .spec[\"backend-addresses\"] | length] == [2]' >/dev/null", timeout=600)
            seen_a = set()
            for _ in range(20):
                seen_a.add(alpha.succeed("kubectl exec probe -- wget -qO- --timeout=5 http://global-web.default.svc.cluster.local").strip())
                if seen_a == {"CLUSTER_A", "CLUSTER_B"}:
                    break
            assert seen_a == {"CLUSTER_A", "CLUSTER_B"}, f"A selective peers: {seen_a!r}"

            beta.wait_until_succeeds("curl -sf --unix-socket /var/run/cilium/cilium.sock http://localhost/v1/service | jq -e --arg ip \"$(kubectl get service global-web -o jsonpath='{.spec.clusterIP}')\" '[.[] | select(.spec[\"frontend-address\"].ip == $ip) | .spec[\"backend-addresses\"] | length] == [3]' >/dev/null", timeout=600)
            seen_b = set()
            for _ in range(30):
                seen_b.add(beta.succeed("kubectl exec probe -- wget -qO- --timeout=5 http://global-web.default.svc.cluster.local").strip())
                if seen_b == {"CLUSTER_A", "CLUSTER_B", "CLUSTER_C"}:
                    break
            assert seen_b == {"CLUSTER_A", "CLUSTER_B", "CLUSTER_C"}, f"B selective peers: {seen_b!r}"

            gamma.wait_until_succeeds("curl -sf --unix-socket /var/run/cilium/cilium.sock http://localhost/v1/service | jq -e --arg ip \"$(kubectl get service global-web -o jsonpath='{.spec.clusterIP}')\" '[.[] | select(.spec[\"frontend-address\"].ip == $ip) | .spec[\"backend-addresses\"] | length] == [2]' >/dev/null", timeout=600)
            seen_c = set()
            for _ in range(20):
                seen_c.add(gamma.succeed("kubectl exec probe -- wget -qO- --timeout=5 http://global-web.default.svc.cluster.local").strip())
                if seen_c == {"CLUSTER_B", "CLUSTER_C"}:
                    break
            assert seen_c == {"CLUSTER_B", "CLUSTER_C"}, f"C selective peers: {seen_c!r}"

        # Pod to pod, by address, without a Service: a peering pair
        # reaches, a pair that is not peered sends nothing that arrives.
        # TCP alone cannot show it (the reply has no route back), so the
        # far node captures: a packet of the unpeered pair never reaches
        # it, while the same probe from a peer does (the control).
        with subtest("pods reach peered pods only"):
            def pod_ip(m, selector):
                return m.succeed(f"kubectl get pod {selector} -o jsonpath='{{.items[0].status.podIP}}'").strip()

            web = {m.name: pod_ip(m, "-l app=global-web") for m in machines}
            probe = {m.name: pod_ip(m, "--field-selector metadata.name=probe") for m in machines}

            # peered pairs reach each other's pods directly
            for src, dst in [(alpha, beta), (beta, alpha), (beta, gamma), (gamma, beta)]:
                src.wait_until_succeeds(f"kubectl exec probe -- wget -qO- --timeout=5 http://{web[dst.name]}/ | grep CLUSTER >/dev/null", timeout=120)

            def arrives(sender, target):
                # the sender's probe pod sends ICMP and UDP to the target's
                # web pod in the background, after a delay; the capture on
                # the target runs in the foreground and SIGKILL bounds it
                # (exit 0: a packet arrived; 137: nothing in 20 s).
                # --foreground: timeout signals tcpdump only, not its whole
                # process group (that would kill the driver's command too)
                dst = web[target.name]
                sender.succeed(f"(sleep 3; kubectl exec probe -- ping -c 3 -W 1 {dst}; kubectl exec probe -- sh -c 'for i in 1 2 3; do echo x | nc -u -w 1 {dst} 9999; done') >/dev/null 2>&1 &")
                status, _ = target.execute(f"timeout --foreground -s KILL 20 tcpdump -ni any -c 1 'src host {probe[sender.name]} and dst host {dst}' >/dev/null 2>&1", timeout=40)
                assert status in (0, 137), f"capture on {target.name} broke: exit {status}"
                # [p] keeps pgrep from matching this command itself
                sender.wait_until_succeeds("! pgrep -f 'kubectl exec [p]robe'", timeout=30)
                return status == 0

            # the control: a peer's packets arrive (the capture works)
            assert arrives(beta, gamma), "control: B's probe never reached C's pod"
            assert arrives(beta, alpha), "control: B's probe never reached A's pod"
            # A and C are not peered: nothing of theirs arrives
            assert not arrives(alpha, gamma), "A's pod reached C's pod: selective peering leaks"
            assert not arrives(gamma, alpha), "C's pod reached A's pod: selective peering leaks"
            alpha.fail(f"kubectl exec probe -- wget -qO- --timeout=5 http://{web['gamma']}/")
            gamma.fail(f"kubectl exec probe -- wget -qO- --timeout=5 http://{web['alpha']}/")
        print("${marker}")
    except Exception:
        for m in [alpha, beta, gamma] + [delta]:
            try:
                fail_dump(m)
            except Exception:
                pass
        raise
  '';
}
