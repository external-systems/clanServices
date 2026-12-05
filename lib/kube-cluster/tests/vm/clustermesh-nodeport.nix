# <distro>-clustermesh-nodeport: the D60 ClusterMesh contract with
# node-port exposure, on the routed fabric (routed-fabric, Cilium native
# routing). It took over the node-port proof of the removed
# <distro>-clustermesh-tunnel suite (SPEC.md D72):
#   - two clusters (<distro>-a: alpha+beta, <distro>-b: gamma+delta) share one
#     transport instance → ONE mesh group (D54), full peering default,
#   - mesh.exposure = node-port, set explicitly (auto picks the internal
#     load balancer on the fabric): the Service is type LoadBalancer with
#     the class `clan.lol/node-port`, which no controller serves (D78,
#     H22): no address, its fixed NodePort 32379 answers the source
#     ranges only (the members of both clusters and their pod CIDRs),
#     ETP Local, replicas = the selected node count (one
#     pod per node), every selected node's stable address published (D60),
#   - the apiserver Deployment: replicas = min(3, eligible nodes) = 2 (placement all),
#     REQUIRED hostname anti-affinity + nodeSelector, rolling update
#     maxSurge=0 / maxUnavailable=1,
#   - the clustermesh-apiserver TLS secrets come from the clan vars mesh
#     material (shared group CA + per-cluster leaf set) via the
#     clusterInit nodes' clustermesh-secrets oneshots,
#   - peers dial every selected node's stable address on the NodePort (no
#     DNS, D60); the agents' `cilium-dbg status` shows the remote cluster
#     ready on BOTH sides (`cilium clustermesh status` cannot read a
#     Service without an address), and a pod on <distro>-a pings a pod on <distro>-b over
#     native routing.
#
# Transport: one routed-fabric instance; alpha and gamma are spines, beta
# and delta leaves attached to both.
#
# Shared by the thin services/{k3s,rke2}/tests/vm/clustermesh-nodeport.nix
# wrappers; every distro difference is a `k3s` branch.
{
  lib,
  inputs,
  distro,
}: let
  k3s = distro == "k3s";
  clusterA = "${distro}-a";
  clusterB = "${distro}-b";
  runtimeUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  # beta and delta are agents (SPEC.md §6.12: two servers are refused)
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  marker = lib.toUpper distro;
  member = n: {
    settings = {
      ipv4 = "192.168.77.${toString n}";
      ipv6 = "fd00:77::${toString n}";
      endpointSources = [
        {
          service = "clan-core/internet";
          instance = "underlay";
        }
      ];
    };
  };
  clusterSettings = id: {
    network.fabric = {
      service = "routed-fabric";
      instance = "mesh";
    };
    cilium.id = id;
    # one server and one agent per cluster (two servers are refused,
    # SPEC.md §6.12): the apiserver runs on both nodes
    mesh = {
      exposure = "node-port";
      placement = "all";
    };
  };
in {
  name = "${distro}-clustermesh-nodeport";

  clan = {
    directory = ./.;
    test.useContainers = false;

    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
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
        underlay = {
          module.name = "internet";
          roles.default.machines = {
            alpha.settings.host = "192.168.1.1";
            beta.settings.host = "192.168.1.2";
            gamma.settings.host = "192.168.1.3";
            delta.settings.host = "192.168.1.4";
          };
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            # one LAN: the fast timers (the default between sites is `wan`)
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines = {
              alpha = member 1;
              gamma = member 3;
            };
            leaf.machines = {
              beta = member 2;
              delta = member 4;
            };
          };
        };

        ${clusterA} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 1;
            machines.alpha.settings.clusterInit = true;
          };
          roles.agent = {
            settings = clusterSettings 1;
            machines.beta = {};
          };
        };

        ${clusterB} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings 2;
            machines.gamma.settings.clusterInit = true;
          };
          roles.agent = {
            settings = clusterSettings 2;
            machines.delta = {};
          };
        };
      };
    };
  };

  nodes = let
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
          addresses = [
            "192.168.1.${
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
            }/24"
          ];
        })
      ];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment.sessionVariables.KUBECONFIG = "/etc/rancher/${distro}/${distro}.yaml";
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.socat
      ];
      services.${distro}.images = [(busyboxImage pkgs)];
    };
  in {
    alpha = commonNode "alpha";
    beta = commonNode "beta";
    gamma = commonNode "gamma";
    delta = commonNode "delta";
  };

  testScript = ''
    import json

    ${import ./mesh-checks.nix}


    def fail_dump(m):
        for cmd in [
            "ip -br addr >&2",
            "ip route >&2; ip -6 route >&2",
            "journalctl -u ${runtimeUnit} --no-pager -l | tail -n 60 >&2 || true",
            "journalctl -u ${distro}-${clusterA}-bootstrap-apply --no-pager -l | tail -n 40 >&2 || true",
            "journalctl -u ${distro}-${clusterA}-clustermesh-secrets --no-pager -l | tail -n 40 >&2 || true",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "kubectl get service -n kube-system clustermesh-apiserver -o yaml >&2 || true",
            "kubectl describe pod -n kube-system -l k8s-app=clustermesh-apiserver --request-timeout=10s >&2 || true",
            "timeout 20 cilium status >&2 || true",
            "kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=cilium --all-containers=true --tail=80 >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=clustermesh-apiserver --all-containers=true --tail=80 >&2 || true",
        ]:
            m.execute(cmd)

    try:
        start_all()

        with subtest("nodes boot: ifstate, haproxy and ${runtimeUnit} up"):
            for m in [alpha, beta, gamma, delta]:
                m.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
                m.wait_for_unit("haproxy.service", timeout=240)
                m.wait_for_unit(("${agentUnit}" if m.name in ("beta", "delta") else "${runtimeUnit}") + ".service", timeout=600)

        with subtest("bootstrap bundles and mesh secrets applied"):
            # Both bootstrap bundles applied (each cluster's clusterInit node).
            alpha.wait_until_succeeds(
                "systemctl show -p Result --value ${distro}-${clusterA}-bootstrap-apply | grep '^success$' >/dev/null",
                timeout=900,
            )
            gamma.wait_until_succeeds(
                "systemctl show -p Result --value ${distro}-${clusterB}-bootstrap-apply | grep '^success$' >/dev/null",
                timeout=900,
            )

            # The mesh CA/cert vars material landed via the secrets oneshots.
            alpha.wait_until_succeeds(
                "systemctl show -p Result --value ${distro}-${clusterA}-clustermesh-secrets | grep '^success$' >/dev/null",
                timeout=300,
            )
            gamma.wait_until_succeeds(
                "systemctl show -p Result --value ${distro}-${clusterB}-clustermesh-secrets | grep '^success$' >/dev/null",
                timeout=300,
            )

        with subtest("nodes Ready on both clusters"):
            # Nodes up on both clusters.
            alpha.wait_until_succeeds(
                "kubectl wait --for=condition=Ready node/alpha node/beta --timeout=120s",
                timeout=300,
            )
            gamma.wait_until_succeeds(
                "kubectl wait --for=condition=Ready node/gamma node/delta --timeout=120s",
                timeout=300,
            )

        with subtest("Cilium healthy in native routing"):
            # Cilium healthy on both clusters.
            alpha.wait_until_succeeds("cilium status", timeout=180)
            gamma.wait_until_succeeds("cilium status", timeout=180)
            for m in [alpha, gamma]:
                m.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data.routing-mode}' | grep -x native >/dev/null")

        with subtest("apiserver placement: 2 replicas, one per node"):
            # --- apiserver placement (D60) ------------------------------------
            for m in [alpha, gamma]:
                m.wait_until_succeeds(
                    "kubectl wait --for=condition=Ready pod -n kube-system -l k8s-app=clustermesh-apiserver --timeout=180s",
                    timeout=300,
                )
            replicas_a = alpha.succeed(
                "kubectl get deployment -n kube-system clustermesh-apiserver -o jsonpath='{.spec.replicas}'"
            ).strip()
            assert replicas_a == "2", f"${clusterA} apiserver replicas: {replicas_a!r}"
            # One pod per node (required anti-affinity + nodeSelector).
            alpha.succeed(
                "kubectl get pod -n kube-system -l k8s-app=clustermesh-apiserver -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\\n' | sort | uniq -c | grep '^ *1 alpha$' >/dev/null"
            )
            alpha.succeed(
                "kubectl get pod -n kube-system -l k8s-app=clustermesh-apiserver -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\\n' | grep '^beta$' >/dev/null"
            )

        with subtest("node-port exposure on 32379, ETP Local, source ranges"):
            # --- node-port exposure (D60, D78) ---------------------------------
            # type LoadBalancer with a class no controller serves: the only
            # type that takes source ranges (H22)
            alpha.succeed(
                "kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.type}/{.spec.loadBalancerClass}' | grep '^LoadBalancer/clan.lol/node-port$' >/dev/null"
            )
            # the NodePort answers the members of both clusters only
            ranges = json.loads(alpha.succeed("kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.loadBalancerSourceRanges}'"))
            print(f"FINDING the ClusterMesh API Service's source ranges: {ranges}")
            missing = [a for a in ["192.168.77.1", "192.168.77.2", "192.168.77.3", "192.168.77.4"] if f"{a}/32" not in ranges]
            assert not missing, f"members missing from the ranges {ranges}: {missing}"
            alpha.succeed(
                "kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.ports[0].nodePort}' | grep '^32379$' >/dev/null"
            )
            for m in [alpha, gamma]:
                m.succeed(
                    "kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.externalTrafficPolicy}' | grep '^Local$' >/dev/null"
                )

        with subtest("every node's NodePort reachable over mTLS"):
            # Every selected node's stable address is published (D60): the
            # apiserver is reachable on the NodePort from every peer node.
            for m in [alpha, gamma]:
                m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.ca\\.crt}' | base64 -d > /tmp/clustermesh-ca.crt")
                m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.tls\\.crt}' | base64 -d > /tmp/clustermesh-client.crt")
                m.succeed("kubectl -n kube-system get secret clustermesh-apiserver-admin-cert -o jsonpath='{.data.tls\\.key}' | base64 -d > /tmp/clustermesh-client.key")
            for target in ["192.168.77.1", "192.168.77.2"]:
                gamma.wait_until_succeeds(f"curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5 https://{target}:32379/health -o /dev/null -w '%{{http_code}}' | grep -x 200 >/dev/null", timeout=240)
            for target in ["192.168.77.3", "192.168.77.4"]:
                alpha.wait_until_succeeds(f"curl -s --cacert /tmp/clustermesh-ca.crt --cert /tmp/clustermesh-client.crt --key /tmp/clustermesh-client.key --max-time 5 https://{target}:32379/health -o /dev/null -w '%{{http_code}}' | grep -x 200 >/dev/null", timeout=240)

        with subtest("peering established on both sides"):
            # --- peering established on BOTH sides -----------------------------
            # the agents' own view: `cilium clustermesh status` (cilium-cli)
            # cannot read a LoadBalancer Service without an address
            # ("unable to derive service IPs automatically"), and on
            # node-port exposure the Service has none by design (H22)
            for m, peer in [(alpha, "${clusterB}"), (gamma, "${clusterA}")]:
                m.wait_until_succeeds("kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E 'ClusterMesh: +1/1 remote clusters ready' >/dev/null", timeout=300)
                m.succeed(f"kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg troubleshoot clustermesh 2>&1 | grep -F '{peer}' >/dev/null")

        with subtest("DP-K8: KVStoreMesh connects every replica to the peer and stays connected"):
            assert_kvstoremesh(alpha, ["${clusterB}"], summary=False)
            assert_kvstoremesh(gamma, ["${clusterA}"], summary=False)

        with subtest("cross-cluster pod ping over native routing"):
            # --- cross-cluster pod connectivity (native routed pod paths) ------
            alpha.succeed("kubectl run pinger-a --image=busybox:1.36.1 --restart=Never --command -- sleep 3600")
            gamma.succeed("kubectl run pinger-b --image=busybox:1.36.1 --restart=Never --command -- sleep 3600")
            alpha.wait_until_succeeds("kubectl get pod pinger-a -o jsonpath='{.status.phase}' | grep Running >/dev/null", timeout=120)
            gamma.wait_until_succeeds("kubectl get pod pinger-b -o jsonpath='{.status.phase}' | grep Running >/dev/null", timeout=120)
            pod_b_ip = gamma.succeed("kubectl get pod pinger-b -o jsonpath='{.status.podIP}'").strip()
            pod_a_ip = alpha.succeed("kubectl get pod pinger-a -o jsonpath='{.status.podIP}'").strip()
            alpha.wait_until_succeeds(f"kubectl exec pinger-a -- ping -c2 -W3 {pod_b_ip}", timeout=180)
            gamma.wait_until_succeeds(f"kubectl exec pinger-b -- ping -c2 -W3 {pod_a_ip}", timeout=180)

        with subtest("global Service merges backends from both clusters"):
            # Global Service traffic uses the same datapath as pod pings.
            for m, cluster in [(alpha, "CLUSTER_A"), (gamma, "CLUSTER_B")]:
                m.succeed(f"kubectl create deployment global-web --image=busybox:1.36.1 -- /bin/sh -c 'echo {cluster} > /tmp/index.html; httpd -f -p 80 -h /tmp'")
                m.succeed("kubectl expose deployment global-web --port=80")
                m.succeed("kubectl annotate service global-web service.cilium.io/global=true")
                m.wait_until_succeeds("kubectl rollout status deployment/global-web --timeout=180s", timeout=240)
            seen = set()
            for _ in range(60):
                seen.add(alpha.succeed("kubectl exec pinger-a -- wget -qO- --timeout=5 http://global-web.default.svc.cluster.local").strip())
                if seen == {"CLUSTER_A", "CLUSTER_B"}:
                    break
                alpha.execute("sleep 1")
            assert seen == {"CLUSTER_A", "CLUSTER_B"}, f"global Service backends: {seen!r}"
        print("${marker}_CLUSTERMESH_NODEPORT_OK")
    except Exception:
        for m in [alpha, beta, gamma, delta]:
            try:
                fail_dump(m)
            except Exception:
                pass
        raise
  '';
}
