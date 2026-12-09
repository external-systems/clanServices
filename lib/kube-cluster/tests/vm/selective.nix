# <distro>-clustermesh-selective: the ClusterMesh contract (D54, D60, D83,
# DP-K8) on three clusters of one routed-fabric instance, over the NATIVE
# transport (D72). The former <distro>-clustermesh was folded in (review
# 2026-12-08, owner's answer 7): its phases run on the A-B edge, where
# cluster B has two nodes.
#
#   - <distro>-a: alpha (server). Selective peers: [b].
#   - <distro>-b: beta (server) and epsilon (agent), placement `all`
#     (two clustermesh-apiserver replicas, one per node). Selective
#     peers: [a c]. The full-peering default cannot sit beside selective
#     peers in one mesh group (the fleet check refuses it as asymmetric),
#     so it is not booted here; nix-unit covers it.
#   - <distro>-c: gamma (server). Selective peers: [b].
#   - delta: the fabric spine, no cluster; alpha, beta, gamma and epsilon
#     are leaves. delta sees B's VIP with one next hop per node that holds
#     a ready apiserver (ETP Local).
#
# Proves: selective peering follows the edges and is not transitive
# (KVStoreMesh, global Services, pod routes, pod packets by capture); the
# apiserver placement (2 replicas, one per
# node); the internal VIP at offset 79, IPv4, ETP Local, reachable over
# mTLS from every node; ETP Local withdraws a node's next hop when its
# last backend goes and restores it; the KVStoreMesh check sees a peer
# that is gone (the control of "ready"); each Relay lists the nodes of
# its cluster and its peers (D96).
#
# Shared by the thin services/{k3s,rke2}/tests/vm/clustermesh-selective.nix
# wrappers; every distro difference is a `k3s` branch.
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
  agentUnit =
    if k3s
    then "k3s.service"
    else "rke2-agent.service";
  upper = lib.toUpper distro;
  marker = "${upper}_CLUSTERMESH_SELECTIVE_OK";
  hostOf = {
    alpha = 1;
    beta = 2;
    gamma = 3;
    delta = 4;
    epsilon = 5;
  };
  underlayIp = name: "192.168.1.${toString hostOf.${name}}";
  stableIp = name: "192.168.77.${toString hostOf.${name}}";
  stableIp6 = name: "fd77::${toString hostOf.${name}}";
  clusterSettings = id: {
    network.fabric = "mesh";
    cilium.id = id;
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
      machines = lib.mapAttrs (_: _: {}) hostOf;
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
            leaf.machines = lib.genAttrs ["alpha" "beta" "gamma" "epsilon"] (name: {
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
            settings = clusterSettings 1 // {mesh.peers = [clusterB];};
            machines.alpha.settings.clusterInit = true;
          };
        };
        ${clusterB} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings =
              clusterSettings 2
              // {
                mesh = {
                  placement = "all";
                  peers = [clusterA clusterC];
                };
              };
            machines.beta.settings.clusterInit = true;
          };
          # SPEC.md §6.12: two servers are refused; the second node is an agent
          roles.agent = {
            settings =
              clusterSettings 2
              // {
                mesh = {
                  placement = "all";
                  peers = [clusterA clusterC];
                };
              };
            machines.epsilon = {};
          };
        };
        ${clusterC} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 3 // {mesh.peers = [clusterB];};
            machines.gamma.settings.clusterInit = true;
          };
        };
      };
    };
  };

  nodes = lib.mapAttrs (name: _: commonNode name) hostOf;

  testScript = ''
    ${import ./mesh-checks.nix}

    MTLS = "curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5"

    def fail_dump(m):
        for cmd in [
            "ip -br addr >&2",
            "ip route >&2; ip -6 route >&2",
            "journalctl -u ${runtimeUnit} -u ${agentUnit} --no-pager -l | tail -n 60 >&2 || true",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "kubectl get service -n kube-system clustermesh-apiserver -o yaml >&2 || true",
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
        # the servers, one per cluster; epsilon is B's agent, delta the spine
        machines = [alpha, beta, gamma]
        cluster_nodes = {"${clusterA}": [alpha], "${clusterB}": [beta, epsilon], "${clusterC}": [gamma]}
        server_of = {"${clusterA}": alpha, "${clusterB}": beta, "${clusterC}": gamma}
        vip_of = {"${clusterA}": "172.16.1.79", "${clusterB}": "172.16.2.79", "${clusterC}": "172.16.3.79"}
        # A and C name B; B names both
        peers_of = {"${clusterA}": ["${clusterB}"], "${clusterB}": ["${clusterA}", "${clusterC}"], "${clusterC}": ["${clusterB}"]}

        with subtest("underlay and runtime up"):
            for m in machines + [delta, epsilon]:
                m.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
            for m in machines + [epsilon]:
                m.wait_for_unit("haproxy.service", timeout=240)
                m.wait_for_unit("${agentUnit}" if m.name == "epsilon" else "${runtimeUnit}", timeout=600)

        with subtest("three clusters bootstrap"):
            for cluster, m in server_of.items():
                m.wait_until_succeeds(
                    f"systemctl show -p Result --value ${distro}-{cluster}-bootstrap-apply | grep '^success$' >/dev/null",
                    timeout=900,
                )
                m.wait_until_succeeds(
                    f"systemctl show -p Result --value ${distro}-{cluster}-clustermesh-secrets | grep '^success$' >/dev/null",
                    timeout=300,
                )
            beta.wait_until_succeeds("kubectl wait --for=condition=Ready node/beta node/epsilon --timeout=120s", timeout=300)

        # The agent has no kubeconfig of its own: the test gives it its
        # cluster's admin kubeconfig (it dials the local HAProxy), so
        # kubectl and the cilium CLI run on every cluster node.
        with subtest("the agent gets its cluster's admin kubeconfig"):
            import base64
            cfg = base64.b64encode(beta.succeed("cat /etc/rancher/${distro}/admin-kubeconfig").encode()).decode()
            epsilon.succeed(f"mkdir -p /etc/rancher/${distro} && echo {cfg} | base64 -d > /etc/rancher/${distro}/${distro}.yaml")
            epsilon.succeed("kubectl get --raw /readyz | grep ok >/dev/null")

        with subtest("Cilium healthy with BGP config, advertisements and peers"):
            # one config, one peer config and two advertisements per node;
            # every node's session to its local FRR is up
            for cluster, m in server_of.items():
                count = len(cluster_nodes[cluster])
                m.wait_until_succeeds("cilium status", timeout=240)
                m.wait_until_succeeds(
                    "kubectl wait --for=condition=Ready pod -n kube-system -l k8s-app=clustermesh-apiserver --timeout=180s",
                    timeout=300,
                )
                m.wait_until_succeeds(f"test $(kubectl get ciliumbgpclusterconfig --no-headers | wc -l) -eq {count}", timeout=180)
                m.wait_until_succeeds(f"test $(kubectl get ciliumbgppeerconfig --no-headers | wc -l) -eq {count}", timeout=180)
                m.wait_until_succeeds(f"test $(kubectl get ciliumbgpadvertisement --no-headers | wc -l) -eq {2 * count}", timeout=180)
                m.wait_until_succeeds(f"test $(cilium bgp peers | grep -c established) -eq {count}", timeout=240)

        with subtest("apiserver placement: B (placement all) runs 2 replicas, one per node; A and C one"):
            replicas = beta.succeed("kubectl get deployment -n kube-system clustermesh-apiserver -o jsonpath='{.spec.replicas}'").strip()
            assert replicas == "2", f"${clusterB} apiserver replicas: {replicas!r}"
            # a pod of an earlier rollout may still be going: judge the
            # placement once the rollout is done
            beta.wait_until_succeeds("kubectl rollout status -n kube-system deployment/clustermesh-apiserver --timeout=120s", timeout=300)
            where = "kubectl get pod -n kube-system -l k8s-app=clustermesh-apiserver -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | .spec.nodeName] | sort | join(\" \")'"
            settled = seconds_until(beta, f"test \"$({where})\" = 'beta epsilon'", limit=120)
            placed = beta.succeed(where).split()
            assert settled is not None, f"${clusterB} apiserver pods on {placed}, expected one per node"
            for m in [alpha, gamma]:
                one = m.succeed("kubectl get deployment -n kube-system clustermesh-apiserver -o jsonpath='{.spec.replicas}'").strip()
                assert one == "1", f"{m.name}: apiserver replicas {one!r} (placement voters, one server)"

        with subtest("internal-load-balancer VIPs at offset 79, IPv4, ETP Local"):
            for cluster, m in server_of.items():
                m.wait_until_succeeds(
                    f"kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}' | grep -x '{vip_of[cluster]}' >/dev/null",
                    timeout=240,
                )
                m.succeed("kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.ipFamilies[0]}' | grep -x 'IPv4' >/dev/null")
                m.succeed("kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.externalTrafficPolicy}' | grep -x 'Local' >/dev/null")

        with subtest("every node reaches its own and its peers' VIPs over mTLS"):
            # peers dial the VIPs directly (no DNS, D60); etcd health needs mTLS
            for cluster, nodes in cluster_nodes.items():
                for m in nodes:
                    m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.ca\\.crt}' | base64 -d > /tmp/clustermesh-ca.crt")
                    m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.tls\\.crt}' | base64 -d > /tmp/clustermesh-client.crt")
                    m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.tls\\.key}' | base64 -d > /tmp/clustermesh-client.key")
                    for target in [cluster] + peers_of[cluster]:
                        m.wait_until_succeeds(f"{MTLS} https://{vip_of[target]}:2379/health -o /dev/null -w '%{{http_code}}' | grep -x 200 >/dev/null", timeout=240)

        # Symmetric selective edges A<->B and B<->C only; peering is not transitive.
        with subtest("selective peering is not transitive"):
            alpha.wait_until_succeeds("cilium clustermesh status | grep '${clusterB}' >/dev/null", timeout=300)
            alpha.fail("cilium clustermesh status | grep '${clusterC}' >/dev/null")
            beta.wait_until_succeeds("cilium clustermesh status | grep '${clusterA}' >/dev/null", timeout=300)
            beta.wait_until_succeeds("cilium clustermesh status | grep '${clusterC}' >/dev/null", timeout=300)
            gamma.wait_until_succeeds("cilium clustermesh status | grep '${clusterB}' >/dev/null", timeout=300)
            gamma.fail("cilium clustermesh status | grep '${clusterA}' >/dev/null")

        with subtest("DP-K8: KVStoreMesh connects every replica to exactly the selected peers and stays connected"):
            for cluster, m in server_of.items():
                try:
                    assert_kvstoremesh(m, peers_of[cluster], hold=60)
                    ready = True
                except AssertionError as error:
                    print(f"KVSTOREMESH {m.name}: {error}")
                    ready = False
                fact(f"CM01 {cluster}: KVStoreMesh in every replica reports exactly {peers_of[cluster]} ready, held 60 s", ready)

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

        # Global Services synchronize only across the selected edges. The
        # pods stay on the servers: the captures below run there.
        with subtest("global Services sync only on selected edges"):
            for m, cluster in [(alpha, "CLUSTER_A"), (beta, "CLUSTER_B"), (gamma, "CLUSTER_C")]:
                m.succeed(f"kubectl create deployment global-web --image=busybox:1.36.1 -- /bin/sh -c 'echo {cluster} > /tmp/index.html; httpd -f -p 80 -h /tmp'")
                m.succeed(f"kubectl patch deployment global-web -p '{{\"spec\":{{\"template\":{{\"spec\":{{\"nodeName\":\"{m.name}\"}}}}}}}}'")
                m.succeed("kubectl expose deployment global-web --port=80")
                m.succeed("kubectl annotate service global-web service.cilium.io/global=true")
                m.wait_until_succeeds("kubectl rollout status deployment/global-web --timeout=180s", timeout=240)
                m.succeed(f"kubectl run probe --image=busybox:1.36.1 --restart=Never --overrides='{{\"spec\":{{\"nodeName\":\"{m.name}\"}}}}' --command -- sleep 3600")
                m.wait_until_succeeds("kubectl get pod probe -o jsonpath='{.status.phase}' | grep Running >/dev/null", timeout=120)

            def backends(m, count):
                m.wait_until_succeeds(
                    "curl -sf --unix-socket /var/run/cilium/cilium.sock http://localhost/v1/service | jq -e --arg ip \"$(kubectl get service global-web -o jsonpath='{.spec.clusterIP}')\" "
                    f"'[.[] | select(.spec[\"frontend-address\"].ip == $ip) | .spec[\"backend-addresses\"] | length] == [{count}]' >/dev/null",
                    timeout=600,
                )

            for m, wanted, tries in [
                (alpha, {"CLUSTER_A", "CLUSTER_B"}, 20),
                (beta, {"CLUSTER_A", "CLUSTER_B", "CLUSTER_C"}, 30),
                (gamma, {"CLUSTER_B", "CLUSTER_C"}, 20),
            ]:
                backends(m, len(wanted))
                seen = set()
                for _ in range(tries):
                    seen.add(m.succeed("kubectl exec probe -- wget -qO- --timeout=5 http://global-web.default.svc.cluster.local").strip())
                    if seen == wanted:
                        break
                assert seen == wanted, f"{m.name} selective peers: {seen!r}"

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

            # the controls: a peer's packets arrive (the capture works)
            control("CM03 B's pod reaches C's pod: the capture on gamma sees it", arrives(beta, gamma))
            control("CM04 B's pod reaches A's pod: the capture on alpha sees it", arrives(beta, alpha))
            # A and C are not peered: nothing of theirs arrives
            verdict("CM03 A's pod sends nothing that reaches C's pod (not peered)", not arrives(alpha, gamma))
            verdict("CM04 C's pod sends nothing that reaches A's pod (not peered)", not arrives(gamma, alpha))
            alpha.fail(f"kubectl exec probe -- wget -qO- --timeout=5 http://{web['gamma']}/")
            gamma.fail(f"kubectl exec probe -- wget -qO- --timeout=5 http://{web['alpha']}/")

        with subtest("DP-K8: the KVStoreMesh check sees a peer that is gone, and its return"):
            # without B's clustermesh-apiserver the same check must fail, or
            # "ready" above proved nothing
            # the writer's repair timer would put the replicas back within
            # minutes (R23): it waits for this phase
            repair_timer = beta.succeed("systemctl list-unit-files '*-bootstrap-repair.timer' --no-legend | awk '{print $1}'").split()
            assert repair_timer, "beta has no bootstrap-repair timer"
            beta.succeed(f"systemctl stop {' '.join(repair_timer)}")
            # a repair already running would still apply the bundle after
            # the scale-down: wait until it is done
            repair_units = " ".join(t.removesuffix(".timer") + ".service" for t in repair_timer)
            beta.wait_until_succeeds(f"! systemctl is-active -q {repair_units}", timeout=300)
            beta.succeed("kubectl -n kube-system scale deployment/clustermesh-apiserver --replicas=0")
            import time as _control_time
            begin = _control_time.time()
            while kvstoremesh_ready(alpha, ["${clusterB}"]) and _control_time.time() - begin < 180:
                _control_time.sleep(5)
            gone = round(_control_time.time() - begin, 1)
            if kvstoremesh_ready(alpha, ["${clusterB}"]):
                print("FINDING CM02 alpha's KVStoreMesh still says ready:\n" + "\n".join(f"{pod}: {text[-600:]}" for pod, text in kvstoremesh_status(alpha).items()))
                print("FINDING CM02 B's apiserver pods and endpoints:\n" + beta.execute("kubectl -n kube-system get pods -l k8s-app=clustermesh-apiserver -o wide 2>&1; kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=clustermesh-apiserver -o wide 2>&1")[1])
            verdict("CM02 alpha's KVStoreMesh does not report ${clusterB} ready once its apiserver is gone", not kvstoremesh_ready(alpha, ["${clusterB}"]), f"{gone} s")
            beta.succeed("kubectl -n kube-system scale deployment/clustermesh-apiserver --replicas=2")
            beta.succeed(f"systemctl start {' '.join(repair_timer)}")
            beta.wait_until_succeeds("kubectl -n kube-system rollout status deployment/clustermesh-apiserver --timeout=60s", timeout=300)
            try:
                assert_kvstoremesh(alpha, ["${clusterB}"], hold=60)
                back = True
            except AssertionError as error:
                print(f"KVSTOREMESH alpha: {error}")
                back = False
            control("CM02 the same check reports ${clusterB} ready again after its return, held 60 s", back)
            assert_kvstoremesh(beta, peers_of["${clusterB}"], hold=30)
            assert_kvstoremesh(gamma, ["${clusterB}"], hold=30)

        with subtest("ETP Local withdraws a node's next hop for B's VIP when its last backend goes, and restores it"):
            # delta, the spine, holds one next hop per B node with a ready
            # apiserver; scaled to one, a node keeps none and leaves
            def next_hops():
                return int(delta.succeed("ip -j route show 172.16.2.79 | jq '(.[0].nexthops // [{gateway: .[0].gateway}]) | length'").strip())

            delta.wait_until_succeeds("ip -j route show 172.16.2.79 | jq -e '.[0].nexthops | length == 2' >/dev/null", timeout=240)
            beta.succeed("kubectl scale deployment/clustermesh-apiserver -n kube-system --replicas=1")
            withdrawn = seconds_until(delta, "ip -j route show 172.16.2.79 | jq -e '(.[0].nexthops // [{gateway: .[0].gateway}]) | length == 1'", limit=300)
            # the VIP still serves from the node that keeps its backend
            alpha.wait_until_succeeds(f"{MTLS} https://172.16.2.79:2379/health -o /dev/null -w '%{{http_code}}' | grep -x 200 >/dev/null", timeout=120)
            fact("CM05 the spine drops the next hop of the B node that lost its last apiserver backend; the VIP still serves", withdrawn is not None, f"{withdrawn} s, now {next_hops()} next hop(s)")
            beta.succeed("kubectl scale deployment/clustermesh-apiserver -n kube-system --replicas=2")
            restored = seconds_until(delta, "ip -j route show 172.16.2.79 | jq -e '.[0].nexthops | length == 2'", limit=300)
            fact("CM05 both B nodes are next hops again once both backends are back", restored is not None, f"{restored} s")
            assert_kvstoremesh(alpha, ["${clusterB}"], hold=30)

        # D96: one Hubble CA per mesh group: each cluster's Relay reads the
        # nodes of its cluster and of its peers (the peer service announces
        # them through ClusterMesh; 4244 is open to the group's pod ranges).
        # Relay starts before the mesh is up and is never told of a peer's
        # nodes (VM runs 2026-12-08/09); the servers' hubble-peers unit
        # restarts it when it lacks a node the agent holds (D96).
        hubble_list = (
            "timeout 30 kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble list nodes --server {relay}:443 --tls --tls-server-name ui.hubble-relay.cilium.io"
            " --tls-ca-cert-files /var/lib/cilium/tls/hubble/client-ca.crt --tls-client-cert-file /var/lib/cilium/tls/hubble/server.crt --tls-client-key-file /var/lib/cilium/tls/hubble/server.key > /tmp/hubble-nodes"
            " && for n in {names}; do grep -E \"^$n +Connected\" /tmp/hubble-nodes >/dev/null || exit 1; done"
        )
        with subtest("Hubble: each cluster's Relay lists every node of its cluster and its peers"):
            for cluster, m in server_of.items():
                m.wait_until_succeeds("kubectl -n kube-system rollout status deploy/hubble-relay --timeout=30s", timeout=600)
                relay = m.succeed("kubectl -n kube-system get svc hubble-relay -o jsonpath='{.spec.clusterIP}'").strip()
                # the table names each node `<cluster>/<node>` with its status
                own_names = " ".join(f"{cluster}/{n.name}" for n in cluster_nodes[cluster])
                peer_names = " ".join(f"{c}/{n.name}" for c in peers_of[cluster] for n in cluster_nodes[c])
                listed = seconds_until(m, hubble_list.format(relay=relay, names=own_names), limit=300)
                fact(f"CM06 {cluster}'s Relay lists {own_names} as Connected", listed is not None, m.execute("cat /tmp/hubble-nodes")[1].strip())
                # one reconcile tick (5 min) and a Relay restart at most
                peers_listed = seconds_until(m, hubble_list.format(relay=relay, names=peer_names), limit=480)
                print(f"FINDING CM06 {cluster}: the hubble-peers units said: " + " | ".join(line for node in cluster_nodes[cluster] for line in node.execute("journalctl -u '*-hubble-peers.service' --no-pager -o cat | grep -F 'HUBBLE RELAY RESTARTED' || true")[1].splitlines()))
                if peers_listed is None:
                    print(f"FINDING CM06 {cluster}: the agent's ClusterMesh and nodes:\n" + m.execute("kubectl -n kube-system exec ds/cilium -c cilium-agent -- sh -c 'cilium-dbg status --verbose | sed -n \"/^ClusterMesh/,/^[A-Z]/p\"; cilium-dbg node list' 2>&1")[1])
                fact(f"CM06 {cluster}'s Relay lists its peers' nodes {peer_names} as Connected", peers_listed is not None, m.execute("cat /tmp/hubble-nodes")[1].strip())
                # a Relay that knows every node is left alone: one more run
                # on every server restarts nothing
                count = "journalctl -u '*-hubble-peers.service' --no-pager -o cat | grep -c 'HUBBLE RELAY RESTARTED' || true"
                before = {node.name: node.succeed(count).strip() for node in cluster_nodes[cluster]}
                for node in cluster_nodes[cluster]:
                    node.execute("systemctl start $(systemctl list-unit-files '*-hubble-peers.service' --no-legend | awk '{print $1}') 2>/dev/null")
                after = {node.name: node.succeed(count).strip() for node in cluster_nodes[cluster]}
                fact(f"CM06 {cluster}: with every node listed the hubble-peers unit restarts nothing", before == after, f"restarts before {before}, after {after}")

        hostile_finish()
        print("${upper}_CLUSTERMESH_HUBBLE_OK")
        print("${upper}_CLUSTERMESH_NATIVE_OK")
        print("${upper}_CLUSTERMESH_OK")
        print("${marker}")
    except Exception:
        for m in [alpha, beta, gamma, delta, epsilon]:
            try:
                fail_dump(m)
            except Exception:
                pass
        raise
  '';
}
