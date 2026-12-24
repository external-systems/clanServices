# <distro>-join: the join cluster, one server + one agent on the routed
# fabric (routed-fabric, FRR, per-pair WireGuard, Cilium native routing):
# the server is a spine, the agent a leaf.
# The agent joins through its LOCAL haproxy: the kubeapi FQDN resolves to
# loopback (/etc/hosts), where its haproxy frontend (loopback only, D76)
# balances to the server:
# - k3s: kubeapi frontend (7443 = 7442 + cilium.id 1) to the server's
#   kube-apiserver (6443) with TLS /readyz healthchecks;
# - rke2: the agent's supervisor frontend on 9345 (the supervisor's own
#   port: the agent's tunnel dials the servers on the port of its join
#   URL) to the server's real supervisor (9345) with TLS /readyz
#   healthchecks. A server's supervisor front is 8443 (7442 + cilium.id
#   1 + 1000): its own supervisor owns 9345.
# Shared by the k3s and rke2 suites (services/<distro>/tests/vm/join.nix);
# every distro difference is a `k3s` branch below.
#
# The nodes' underlay is declared through the netif service, as on a
# real machine (specs/netif.md N14: netif proven under Cilium Kubernetes,
# here with native routing over the routed fabric), and the NIC is
# dual-stack, as every machine is (D149); the node addresses are the
# dual-stack fabric addresses. The two machines are of two classes (DP-K19). The netif
# phases pin: the fabric derives its adjacency MTU from the netif link
# (N17); pods reach each other across nodes in both families over the
# adjacency; `ifstatecli check` proposes nothing and a reapply changes
# nothing; the ownership registry keeps Cilium's links and the CNI's
# namespaces, and IfState keeps the fabric links, through an apply (N6);
# the agent comes back after a reboot; the underlay carries both
# families.
#
# Folded in (one boot each; review 2026-12-05 item 18, review 2026-12-08
# owner's answer 7): the former <distro>-join-netif;
# on rke2 the former rke2-cis: the cluster runs `profile = "cis"` (D78)
# and the CIS phases run after the netif ones; on k3s the former
# k3s-frr-failure: its FRR failure phases run last (frr-failure.nix; the
# last one crashes the spine).
{
  lib,
  inputs,
  distro,
}: let
  k3s = distro == "k3s";
  # rke2: the CIS profile (D78; the former rke2-cis)
  cis = !k3s;
  profile = "cis";
  # k3s: the FRR failure phases, last (D72; the former k3s-frr-failure)
  frrFailure = k3s;
  frr = import ./frr-failure.nix {inherit lib kubeconfig;};
  upper = lib.toUpper distro;
  # The CIS phases: the profile is in force, and the cluster works under
  # it (Pod Security, pods across nodes, cluster DNS, kube-system, the
  # audit log).
  cisPhase = lib.optionalString cis (
    indent "    " ''
      KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"

      with subtest("the CIS profile is in force: the runtime, etcd's user, the API server's files"):
          with soft_checks("cis profile") as check:
              for m, unit in [(alpha, "rke2-server"), (beta, "rke2-agent")]:
                  args = m.succeed(f"systemctl show -p ExecStart --value {unit}.service")
                  check("profile=cis" in args or "profile cis" in args, f"{m.name} runs {unit} with the cis profile", args[:300])
              # rke2's etcd only: the clustermesh-apiserver pod runs an etcd of its own (uid 65532)
              procs = alpha.succeed("ps -o user=,args= -C etcd || true").splitlines()
              users = [line.split()[0] for line in procs if "/var/lib/rancher/rke2/server/db/etcd" in line]
              check(len(users) == 1 and users == ["etcd"], "rke2's etcd runs as the user etcd", f"{procs}")
              manifest = alpha.succeed("cat /var/lib/rancher/rke2/agent/pod-manifests/kube-apiserver.yaml")
              check("admission-control-config-file=" in manifest, "the API server reads a Pod Security configuration")
              check("audit-policy-file=/etc/rancher/rke2/audit-policy.yaml" in manifest, "the API server reads the clan audit policy")
              for namespace in ["default", "kube-system"]:
                  code, _ = alpha.execute(f"{KUBECTL} -n {namespace} get networkpolicy default-network-policy")
                  check(code == 0, f"the profile's default-network-policy is in {namespace}")

      with subtest("under CIS: Pod Security, pods across nodes, cluster DNS, kube-system, the audit log"):
          alpha.succeed(f"{KUBECTL} create namespace cis-check")
          for node in ["alpha", "beta"]:
              alpha.succeed(
                  f"{KUBECTL} -n cis-check run probe-{node} --image=busybox:1.36.1 --restart=Always "
                  f"--overrides='{{\"spec\":{{\"nodeName\":\"{node}\"}}}}' -- sleep infinity"
              )
          alpha.wait_until_succeeds(f"{KUBECTL} -n cis-check wait --for=condition=Ready pod/probe-alpha pod/probe-beta --timeout=120s", timeout=300)
          with soft_checks("cis workload") as check:
              privileged = json.dumps({"spec": {"containers": [{"name": "main", "image": "busybox:1.36.1", "command": ["sleep", "infinity"], "securityContext": {"privileged": True}}]}})
              code, out = alpha.execute(f"{KUBECTL} -n cis-check run privileged --image=busybox:1.36.1 --overrides='{privileged}' 2>&1")
              check(code != 0 and "PodSecurity" in out and "baseline" in out, "a privileged pod is refused (baseline)", out.strip()[:200])
              ips = alpha.succeed(f"{KUBECTL} -n cis-check get pod probe-alpha -o jsonpath='{{.status.podIPs[*].ip}}'").split()
              for ip in ips:
                  flag = "-6" if ":" in ip else ""
                  code, out = alpha.execute(f"{KUBECTL} -n cis-check exec probe-beta -- ping {flag} -c 2 -W 2 {ip} 2>&1")
                  check(code == 0, f"the pod on beta reaches the pod on alpha at {ip}", out.strip()[-120:])
              code, out = alpha.execute(f"{KUBECTL} -n cis-check exec probe-beta -- nslookup kubernetes.default.svc.cluster.local 2>&1")
              check(code == 0, "cluster DNS answers a pod of a fresh namespace", out.strip()[-160:])
              # every pod runs: the planned reboot above left none behind
              # (DP-F22: the agent cordons itself, a server deletes what a
              # shutdown left)
              pods = json.loads(alpha.succeed(f"{KUBECTL} -n kube-system get pods -o json"))["items"]
              waiting = "\n".join(
                  " ".join([pod["metadata"]["name"], str(pod["status"].get("phase")), str(pod["status"].get("reason", "-"))])
                  for pod in pods
                  if pod["status"].get("phase") not in ("Running", "Succeeded")
              )
              code, _ = alpha.execute(f"{KUBECTL} -n kube-system wait --for=condition=Available deployment/cilium-operator --timeout=60s")
              check(code == 0, "the Cilium operator is available")
              if waiting:
                  first = waiting.split()[0]
                  print("FINDING kube-system: the first pod that does not run: " + alpha.execute(f"{KUBECTL} -n kube-system get pod {first} -o jsonpath='{{.status.phase}} {{.status.reason}}: {{.status.message}}' 2>&1")[1])
                  print("FINDING kube-system: node conditions:\n" + alpha.execute(f"{KUBECTL} get nodes -o jsonpath='{{range .items[*]}}{{.metadata.name}}:{{range .status.conditions[*]}} {{.type}}={{.status}}{{end}}{{\"\\n\"}}{{end}}' 2>&1")[1])
                  print("FINDING kube-system: last events:\n" + alpha.execute(f"{KUBECTL} -n kube-system get events --sort-by=.lastTimestamp 2>&1 | tail -n 25")[1])
                  print("FINDING memory: " + " | ".join(f"{m.name}: " + m.succeed("free -m | sed -n 2p") for m in [alpha, beta]))
              check(waiting == "", "every pod of kube-system runs", waiting[:600])
              audit_log = "/var/lib/rancher/rke2/server/logs/audit.log"
              code, _ = alpha.execute(f"grep -F 'cis-check' {audit_log} | grep -F '\"level\":\"Metadata\"' >/dev/null")
              check(code == 0, "the audit log holds the namespace's events at the Metadata level")
      print("RKE2_CIS_OK")
    ''
    + "\n"
  );
  # D149: every machine is dual-stack
  underlayPhase =
    indent "    " ''
      with subtest("the NIC holds both families and the nodes reach each other on the underlay in both (D149)"):
          underlay = ${builtins.toJSON underlayAddresses}
          for node in [alpha, beta]:
              for address in underlay[node.name]:
                  node.succeed(f"ip -o addr show dev eth1 | grep -F ' {address} ' >/dev/null")
          for source, target in [(alpha, "beta"), (beta, "alpha")]:
              for address in underlay[target]:
                  host = address.split("/")[0]
                  flag = "-6" if ":" in host else "-4"
                  source.succeed(f"ping {flag} -c 2 -W 2 {host}")
          for node in [alpha, beta]:
              endpoints = [line.split()[-1] for line in node.succeed("wg show all endpoints").strip().splitlines()]
              assert endpoints and all(endpoint.startswith("[2001:db8:1::") for endpoint in endpoints), f"{node.name}: {endpoints}"
    ''
    + "\n";
  frrPhase = lib.optionalString frrFailure (indent "    " frr.phases + "\n");
  # DP-K19: a cluster of two machine classes. Each node carries its class
  # label and its topology labels, set by the service at registration
  # (no cloud controller sets or removes them), and both are Ready.
  classPhase =
    indent "    " ''
      with subtest("two machine classes: each node carries its class and topology labels, both Ready (DP-K19)"):
          alpha.succeed("KUBECONFIG=${kubeconfig} kubectl wait --for=condition=Ready node/alpha node/beta --timeout=60s")
          classes = ${builtins.toJSON classLabels}
          topology = ${builtins.toJSON expectedLabels}
          with soft_checks("node classes") as check:
              for name in ["alpha", "beta"]:
                  labels = json.loads(alpha.succeed(f"KUBECONFIG=${kubeconfig} kubectl get node {name} -o jsonpath='{{.metadata.labels}}'"))
                  for key, value in {**classes[name], **topology[name]}.items():
                      check(labels.get(key) == value, f"{name} carries {key}={value}", labels.get(key, "absent"))
              check(classes["alpha"] != classes["beta"], "the two nodes are of two classes", f"{classes}")
              check(topology["alpha"] != topology["beta"], "the two nodes are in two topology domains", f"{topology}")
          print("NODE_CLASSES_OK")
    ''
    + "\n";
  nodeAddress = {
    alpha = "2001:db8:1::1/64";
    beta = "2001:db8:1::2/64";
  };
  nodeAddress4 = {
    alpha = "192.168.1.1/24";
    beta = "192.168.1.2/24";
  };
  underlayAddresses = lib.mapAttrs (name: address: [nodeAddress4.${name} address]) nodeAddress;
  # the underlay endpoints: IP literals (a hostname endpoint is an eval
  # error, routed-fabric R4)
  underlayHost = lib.mapAttrs (_: address: lib.head (lib.splitString "/" address)) nodeAddress;
  # DP-K19: every node's class labels and its topology labels. alpha
  # keeps the default topology (the instance name, invariant 7); beta,
  # the bare-metal machine, sets its own.
  classSettings = {
    alpha.nodeLabels."example.com/class" = "cloud";
    beta = {
      nodeLabels."example.com/class" = "metal";
      topology = {
        region = "home";
        zone = "home-rack1";
      };
    };
  };
  expectedLabels =
    lib.mapAttrs (name: _: {
      "topology.kubernetes.io/region" = classSettings.${name}.topology.region or distro;
      "topology.kubernetes.io/zone" = classSettings.${name}.topology.zone or distro;
    })
    nodeAddress;
  classLabels = lib.mapAttrs (name: _: classSettings.${name}.nodeLabels or {}) nodeAddress;
  # The netif link's declared path MTU, and what the fabric derives from
  # it (routed-fabric adjacency MTU: path MTU minus 80, DP-F16; 1420 without netif).
  pathMtu = 1500;
  adjacencyMtu = pathMtu - 80;
  # The fabric loopback that holds the node addresses.
  loopback = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" "mesh")}";
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  # Python for the netif phases.
  indent = prefix: text: lib.concatMapStringsSep "\n" (line: lib.optionalString (line != "") (prefix + line)) (lib.splitString "\n" text);
  netifHelpers = "import json\n\n" + import ../../../../tests/ifstate-noop.nix + "\n";
  # more phases inside the script's `try:` block
  netifPhase = indent "    " ''
    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    nodes = [alpha, beta]
    mesh4 = {"alpha": "192.168.77.1", "beta": "192.168.77.2"}
    mesh6 = {"alpha": "fd00:77::1", "beta": "fd00:77::2"}
    # each node's one fabric adjacency (alpha is the spine, beta the leaf)
    adjacency = {node.name: node.succeed("wg show interfaces").strip() for node in nodes}
    for name, link in adjacency.items():
        assert link and " " not in link, f"{name}: expected one fabric adjacency, got {link!r}"

    def pod_ips(node_name):
        """The probe pod's addresses on one node: (IPv4, IPv6)."""
        ips = alpha.succeed(
            f"{KUBECTL} get pod netif-{node_name} -o jsonpath='{{.status.podIPs[*].ip}}'"
        ).split()
        v4 = [ip for ip in ips if ":" not in ip]
        v6 = [ip for ip in ips if ":" in ip]
        assert len(v4) == 1 and len(v6) == 1, f"netif-{node_name} is not dual-stack: {ips}"
        return v4[0], v6[0]

    def pods_reach_each_other(timeout):
        """Each probe pod pings the one on the other node, both families."""
        for source, target in [("alpha", "beta"), ("beta", "alpha")]:
            ipv4, ipv6 = pod_ips(target)
            alpha.wait_until_succeeds(f"{KUBECTL} exec netif-{source} -- ping -c 2 -W 2 {ipv4}", timeout=timeout)
            alpha.wait_until_succeeds(f"{KUBECTL} exec netif-{source} -- ping -6 -c 2 -W 2 {ipv6}", timeout=timeout)

    def foreign_objects(node):
        """What IfState must leave alone: the fabric links it declares, and
        Cilium's links and the CNI's namespaces, which the registry owns."""
        links = {
            link["ifname"]: link["ifindex"]
            for link in json.loads(node.succeed("ip -j link show"))
            if link["ifname"] in (adjacency[node.name], "${loopback}") or link["ifname"].startswith(("cilium_", "lxc"))
        }
        netns = sorted(
            line.split()[0] for line in node.succeed("ip netns list").splitlines() if line.startswith("cni-")
        )
        return links, netns

    def netif_changes_nothing(node):
        code, preview = node.execute("netif-preview")
        print(preview)
        if code != 0:
            print(node.succeed("ifstatecli --config /etc/ifstate/ifstate.yaml check 2>&1"))
        assert code == 0, f"{node.name}: IfState would change a live cluster node:\n{preview}"
        node.succeed("systemctl start netif-drift.service")
        assert_ifstate_noop(node)

    with state_dump_on_failure(nodes, extra=["wg show all", "vtysh -c 'show bgp summary'", "ifstatecli --config /etc/ifstate/ifstate.yaml check"]):
        with subtest("versions"):
            for node in nodes:
                print_versions(node, ["kernel", "ifstate", "wireguard", "frr", "nftables", "${distro}"])
            observe("cilium version", alpha, "KUBECONFIG=${kubeconfig} cilium version")

        with subtest("netif renders the underlay; the fabric derives its adjacency MTU from the netif link (N14, N17)"):
            for node in nodes:
                status = json.loads(node.succeed("netif-status --json"))
                uplink = [l for l in status["links"] if l["interface"] == "eth1"]
                assert len(uplink) == 1 and uplink[0]["state"] == "UP" and "trusted" not in uplink[0], status
                address = ${builtins.toJSON nodeAddress}[node.name]
                node.succeed(f"ip -o addr show dev eth1 | grep -F ' {address} ' >/dev/null")
                node.succeed("grep '\"outcome\": \"committed\"' /run/netif/guard/status.json >/dev/null")
                mtu = int(node.succeed(f"cat /sys/class/net/{adjacency[node.name]}/mtu"))
                assert mtu == ${toString adjacencyMtu}, f"{node.name}: {adjacency[node.name]} MTU {mtu}, expected ${toString pathMtu} - 80"
            print("NETIF_UNDERLAY_OK")

        with subtest("pods reach each other across nodes in both families, natively routed over the fabric adjacency"):
            mode = alpha.succeed(f"{KUBECTL} get configmap -n kube-system cilium-config -o jsonpath='{{.data.routing-mode}}'").strip()
            assert mode == "native", f"Cilium routing-mode is {mode!r}"
            for node in nodes:
                node.fail("ip link show cilium_vxlan")
                alpha.succeed(
                    f"{KUBECTL} run netif-{node.name} --image=busybox:1.36.1 --restart=Always "
                    f"--overrides='{{\"spec\":{{\"nodeName\":\"{node.name}\"}}}}' -- sleep infinity"
                )
            alpha.wait_until_succeeds(
                f"{KUBECTL} wait --for=condition=Ready pod/netif-alpha pod/netif-beta --timeout=120s", timeout=300
            )
            # pod packets leave on the fabric adjacency, not on the underlay
            tx = "cat /sys/class/net/{}/statistics/tx_packets"
            before = {node.name: int(node.succeed(tx.format(adjacency[node.name]))) for node in nodes}
            pods_reach_each_other(120)
            for node in nodes:
                sent = int(node.succeed(tx.format(adjacency[node.name]))) - before[node.name]
                assert sent >= 4, f"{node.name}: only {sent} packets left on {adjacency[node.name]} during the pod pings"
            print("NETIF_POD_NETWORK_OK")

        with subtest("under a live cluster a reapply changes nothing and keeps Cilium's and the fabric's objects (N6, N14)"):
            # The cluster must be done starting first: the ClusterMesh
            # apiserver's VIP is announced when its rollout ends, at the
            # end of alpha's boot, and a route that arrives during the
            # comparison is not the apply's doing.
            for node in nodes:
                node.wait_for_unit("multi-user.target")
            for node in nodes:
                node.wait_until_succeeds(
                    "a=$(ip -4 route show table all; ip -6 route show table all | grep -v ' expires '); sleep 5; "
                    "b=$(ip -4 route show table all; ip -6 route show table all | grep -v ' expires '); "
                    'test "$a" = "$b"',
                    timeout=120,
                )
            for node in nodes:
                links, netns = foreign_objects(node)
                for name in [adjacency[node.name], "${loopback}", "cilium_host", "cilium_net", "lxc_health"]:
                    assert name in links, f"{node.name}: no {name} before the apply: {links}"
                assert [name for name in links if name.startswith("lxc") and name != "lxc_health"], f"{node.name}: no pod link: {links}"
                assert netns, f"{node.name}: no cni- namespace before the apply"
                handshakes = node.succeed(f"wg show {adjacency[node.name]} latest-handshakes").split()
                netif_changes_nothing(node)
                after_links, after_netns = foreign_objects(node)
                # the same ifindex: no link was deleted and created again
                assert after_links == links, f"{node.name}: the apply changed links: {links} -> {after_links}"
                assert after_netns == netns, f"{node.name}: the apply changed namespaces: {netns} -> {after_netns}"
                # the WireGuard session was not reset
                after_handshakes = node.succeed(f"wg show {adjacency[node.name]} latest-handshakes").split()
                assert int(after_handshakes[1]) >= int(handshakes[1]) > 0, (node.name, handshakes, after_handshakes)
            # the cluster did not notice
            alpha.succeed(f"{KUBECTL} get nodes --no-headers | grep -c ' Ready ' | grep -x 2 >/dev/null")
            alpha.succeed(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=60s")
            pods_reach_each_other(60)
            print("NETIF_UNDER_KUBERNETES_OK")

        with subtest("the agent reboots: netif, the fabric and the pod network come back"):
            boot_id = alpha.succeed(f"{KUBECTL} get node beta -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
            # the Cilium operator of the node that goes down gives up
            # its lease: an exit it means
            expect_daemon_abort(r"Leader election lost, shutting down")
            expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
            scan_before_stop(beta)
            beta.shutdown()
            beta.start()
            # `Result` reads "success" before the unit ran: wait for what it renders
            beta.wait_until_succeeds("ip -o addr show dev eth1 | grep -F ' ${nodeAddress.beta} ' >/dev/null", timeout=300)
            beta.wait_until_succeeds(f"ip link show {adjacency['beta']} >/dev/null && test \"$(systemctl show -p ActiveState --value ifstate.service)\" != activating", timeout=120)
            beta.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            beta.succeed("ip -br addr show ${loopback} | grep '192.168.77.2/32' >/dev/null")
            beta.succeed("ip -br addr show ${loopback} | grep 'fd00:77::2/128' >/dev/null")
            alpha.wait_until_succeeds("ping -c 2 -W 2 192.168.77.2", timeout=120)
            alpha.wait_until_succeeds("ping -6 -c 2 -W 2 fd00:77::2", timeout=120)
            beta.wait_for_unit("${agentUnit}.service", timeout=600)
            # the node object is the new boot's, and Ready
            alpha.wait_until_succeeds(
                f"test \"$({KUBECTL} get node beta -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot_id}' && "
                f"{KUBECTL} wait --for=condition=Ready node/beta --timeout=10s",
                timeout=600,
            )
            # The kubelet ends every pod before a planned shutdown (the
            # kube drain, DP-F22), and nothing owns a bare pod: it stays
            # ended. A workload's controller would start a new one; the
            # probe pod is made again.
            phase = alpha.succeed(f"{KUBECTL} get pod netif-beta -o jsonpath='{{.status.phase}}'").strip()
            print(f"netif-beta after the planned reboot: {phase}")
            alpha.succeed(f"{KUBECTL} delete pod netif-beta --wait=true --timeout=120s")
            alpha.succeed(
                f"{KUBECTL} run netif-beta --image=busybox:1.36.1 --restart=Always "
                "--overrides='{\"spec\":{\"nodeName\":\"beta\"}}' -- sleep infinity"
            )
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/netif-beta --timeout=60s", timeout=600)
            alpha.wait_until_succeeds(
                f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=60s", timeout=300
            )
            pods_reach_each_other(300)
            netif_changes_nothing(beta)
            pods_reach_each_other(60)
            print("NETIF_REBOOT_OK")

        with subtest("the agent's reboot leaves the cluster as it was: cordoned while it went, uncordoned after, no Failed pods (DP-F22)"):
            # beta cordoned itself with its kubelet's credential before it
            # went down, and its boot uncordons it
            alpha.wait_until_succeeds(f"test -z \"$({KUBECTL} get node beta -o jsonpath='{{.spec.unschedulable}}')\"", timeout=300)
            failed = json.loads(alpha.succeed(f"{KUBECTL} get pods -A --field-selector=status.phase=Failed -o json"))["items"]
            refused = [pod["metadata"]["name"] for pod in failed if pod["status"].get("reason") == "NodeShutdown"]
            stopped = [pod["metadata"]["name"] for pod in failed if pod["status"].get("reason") == "Terminated"]
            print(f"FINDING the reboot left {len(refused)} refused and {len(stopped)} stopped pods: {refused[:5]} {stopped[:5]}")
            # the cordon comes within a second of the shutdown's start: a
            # pod placed in that second may still be refused; without it
            # the operator was refused about 78 times
            assert len(refused) <= 2, f"the shutting-down agent kept taking pods: {len(refused)} refused"
            # a server deletes what the shutdown left (every 5 minutes; here at once)
            leftovers = alpha.succeed("systemctl list-unit-files '*-shutdown-leftovers.service' --no-legend | awk '{print $1}'").split()
            assert leftovers, "the server has no shutdown-leftovers unit"
            alpha.succeed(f"systemctl start {' '.join(leftovers)}")
            print("FINDING " + alpha.succeed(f"journalctl -u {leftovers[0]} --no-pager -o cat | tail -n 2"))
            left = json.loads(alpha.succeed(f"{KUBECTL} get pods -A --field-selector=status.phase=Failed -o json"))["items"]
            owned = [pod["metadata"]["name"] for pod in left if pod["status"].get("reason") in ("NodeShutdown", "Terminated") and any(ref.get("controller") for ref in pod["metadata"].get("ownerReferences", []))]
            assert owned == [], f"Failed pods the shutdown left are still there: {owned}"
            alpha.succeed(f"{KUBECTL} -n kube-system wait --for=condition=Available deployment/cilium-operator --timeout=120s")
            print("REBOOT_CLEAN_OK")
  '';
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  # The LB port the agent joins on: k3s joins on the kubeapi frontend,
  # rke2 on the supervisor frontend, which has the supervisor's own port
  # on an agent (specs/kube.md).
  joinPort =
    if k3s
    then "7443"
    else "9345";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
in {
  name = "${distro}-join";

  clan = {
    directory = ./.;
    test.useContainers = false;

    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      node_transport = ../../../node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) underlayHost;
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
            spine.machines.alpha.settings = {
              ipv4 = "192.168.77.1";
              ipv6 = "fd00:77::1";
              inherit endpointSources;
            };
            leaf.machines.beta.settings = {
              ipv4 = "192.168.77.2";
              ipv6 = "fd00:77::2";
              inherit endpointSources;
            };
          };
        };

        # the underlay: one netif link per node, dual-stack (D149)
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines =
            lib.mapAttrs (name: address: {
              settings.links.uplink = {
                interface = "eth1";
                static = {
                  ipv4 = [nodeAddress4.${name}];
                  ipv6 = [address];
                };
                ra = false;
                inherit pathMtu;
              };
            })
            nodeAddress;
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";

          roles.server = {
            settings =
              lib.optionalAttrs cis {inherit profile;}
              // {
                network.fabric = "mesh";
                # Pinned id (§6.2): keeps CIDRs/clusterDNS/HAProxy ports stable.
                cilium.id = 1;
              };
            machines.alpha.settings = {clusterInit = true;} // classSettings.alpha or {};
          };

          roles.agent = {
            settings =
              lib.optionalAttrs cis {inherit profile;}
              // {
                network.fabric = "mesh";
                cilium.id = 1;
              };
            machines.beta.settings = classSettings.beta or {};
          };
        };
      };
    };
  };

  nodes = let
    commonNode = name: {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      imports = lib.optional frrFailure frr.${name};

      # The phases run probe pods (airgap: preload their image).
      # RKE2: a top-level symlink plus the service's .cache.json marker
      # makes the airgap importer see the image.
      services.${distro}.images = [busyboxImage];
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf busyboxImage)} - - - - ${busyboxImage}"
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

      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.socat
      ];
    };
  in {
    alpha = commonNode "alpha";
    beta = commonNode "beta";
  };

  testScript = ''
    ${netifHelpers}def fail_dump(m):
        for cmd in [
            "ip -br addr >&2",
            "journalctl -u ${serverUnit} --no-pager -l | tail -n 80 >&2",
            "journalctl -u ${agentUnit} --no-pager -l | tail -n 80 >&2",
            "journalctl -u haproxy --no-pager -l | tail -n 40 >&2",
            "ss -tlnp | grep -E '${
      if k3s
      then "6443|7443|8404"
      else "7443|8443|8404|6443|9345"
    }' >&2 || true",
            "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock >&2 || true",
        ]:
            m.execute(cmd)

    try:
        start_all()

        with subtest("ifstate and haproxy up on both nodes"):
            for m in [alpha, beta]:
                m.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
                m.wait_for_unit("haproxy.service", timeout=240)

        # --- Transport (§6.3): the routed fabric, dual-stack -------------
        # Every node holds both families on its fabric loopback, and every
        # remote node InternalIP is reachable over the fabric in both families.
        with subtest("dual-stack node addresses over the routed fabric"):
            mesh_addrs = {
                "alpha": ("192.168.77.1", "fd00:77::1"),
                "beta": ("192.168.77.2", "fd00:77::2"),
            }
            for m in [alpha, beta]:
                ipv4, ipv6 = mesh_addrs[m.name]
                m.succeed(f"ip -br addr show ${loopback} | grep '{ipv4}/32' >/dev/null")
                m.succeed(f"ip -br addr show ${loopback} | grep '{ipv6}/128' >/dev/null")
            for source in [alpha, beta]:
                for target in [alpha, beta]:
                    if source.name == target.name:
                        continue
                    ipv4, ipv6 = mesh_addrs[target.name]
                    source.wait_until_succeeds(f"ping -c2 -W2 {ipv4}", timeout=120)
                    source.wait_until_succeeds(f"ping -6 -c2 -W2 {ipv6}", timeout=120)

        with subtest("server and agent runtimes up"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=600)
            beta.wait_for_unit("${agentUnit}.service", timeout=600)

        # --- The agent joined through its OWN haproxy --------------------
        # kubeapi FQDN -> loopback (/etc/hosts), join URL on the LB port;
        # the fronts listen on loopback only (D76).
        with subtest("agent joined through its own haproxy"):
            fronts = {"alpha": [${
      if k3s
      then "7443"
      else "7443, 8443"
    }], "beta": [${
      if k3s
      then "7443"
      else "7443, 9345"
    }]}
            for m in [alpha, beta]:
                m.succeed("grep -q '^127.0.0.1 kubeapi-${distro}.test.clan$' /etc/hosts")
                m.succeed("grep -q '^::1 kubeapi-${distro}.test.clan$' /etc/hosts")
                m.succeed("systemctl is-active haproxy")
                listeners = m.succeed("ss -Hltn | awk '{print $4}'").split()
                for port in fronts[m.name] + [8404]:
                    binds = sorted(l.rsplit(":", 1)[0] for l in listeners if l.endswith(f":{port}"))
                    assert binds == ["127.0.0.1", "[::1]"], f"{m.name}: port {port} binds {binds}, not loopback only"
            alpha.succeed("ss -tln | grep ':6443' >/dev/null")
            beta.succeed(
                "grep -q '\"server\":\"https://kubeapi-${distro}.test.clan:${joinPort}\"' /etc/rancher/${distro}/config.yaml"
            )
            alpha.succeed("! grep -q '\"server\"' /etc/rancher/${distro}/config.yaml")

            # The agent's haproxy kubeapi backend (alpha) is UP — the join and
            # the agent's Cilium API traffic ride the local LB.
            beta.wait_until_succeeds(
                "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep '^${distro}_api,alpha-4,' | grep ',UP,' >/dev/null",
                timeout=300,
            )

        # --- K1: the agent holds the agent token only -------------------
        # The server token joins the control plane; it and the ClusterMesh
        # keys stay off the agent (SPEC.md §6.9).
        with subtest("the agent holds no server token and no mesh keys"):
            alpha.succeed("find /run/secrets* -path '*kube-server-token-${distro}*' -name server-token | grep . >/dev/null")
            beta.succeed("find /run/secrets* -path '*kube-agent-token-${distro}*' -name agent-token | grep . >/dev/null")
            beta.fail("find /run/secrets* -path '*kube-server-token*' | grep . >/dev/null")
            beta.fail("find /run/secrets* -path '*kube-clustermesh*' | grep . >/dev/null")

        # --- Both nodes Ready with fabric InternalIPs (dual-stack) -------
        with subtest("both nodes Ready with dual-stack fabric InternalIPs"):
            alpha.wait_until_succeeds(
                "KUBECONFIG=${kubeconfig} kubectl wait --for=condition=Ready node/alpha node/beta --timeout=120s",
                timeout=240,
            )
            for name, ips in [("alpha", ("192.168.77.1", "fd00:77::1")), ("beta", ("192.168.77.2", "fd00:77::2"))]:
                out = alpha.succeed(
                    f"KUBECONFIG=${kubeconfig} kubectl get node {name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'"
                )
                for ip in ips:
                    assert ip in out, f"{name} InternalIP {out.strip()!r} is missing the node address {ip}"
                # Topology labels default to the instance name (invariant 7);
                # a machine's own `topology` overrides them (DP-K19).
                for key, value in ${builtins.toJSON expectedLabels}[name].items():
                    alpha.succeed(
                        f"KUBECONFIG=${kubeconfig} kubectl get node {name} --show-labels | grep '{key}={value}' >/dev/null"
                    )


    ${classPhase}    # --- Cilium healthy (cluster-wide check covers the agent) --------
        with subtest("Cilium healthy cluster-wide"):
            alpha.wait_until_succeeds(
                "KUBECONFIG=${kubeconfig} cilium status", timeout=180
            )
            alpha.wait_until_succeeds(
                "KUBECONFIG=${kubeconfig} kubectl wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s",
                timeout=180,
            )
    ${netifPhase}    print("${upper}_JOIN_NETIF_OK")
    ${underlayPhase}${cisPhase}${frrPhase}    print("${upper}_JOIN_OK")
    except Exception:
        fail_dump(alpha)
        fail_dump(beta)
        raise
  '';
}
