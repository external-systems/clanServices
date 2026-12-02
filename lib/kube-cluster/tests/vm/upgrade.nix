# <distro>-cilium-upgrade: a Cilium patch upgrade under load, one node at
# a time, the way an owner deploys (round 6, proposed `cilium.version`).
#
#   alpha    server (clusterInit), fabric spine
#   beta     agent, fabric leaf
#   gamma    agent, fabric leaf
#   outside  a fabric leaf with `access = "client"`, no cluster member
#            (Cilium sees it as `world`); named in nodePorts.allowedSources
#
# The cluster starts on the oldest Cilium release org-pkgs ships. Every
# node carries the next system as the specialisation `upgraded`, which
# sets the per-machine seam clan.kubeClusters.<instance>.ciliumVersion to
# the default release: a deploy of that machine. The suite switches one
# node after the other (`switch-to-configuration test`).
#
# Workload, started before the first switch:
#   - DaemonSet `web` (labelled clan.lol/outside=allow) and DaemonSet
#     `quiet` (unlabelled): busybox httpd on 8080 on every node;
#   - Services of type LoadBalancer with ETP Local, whose source ranges
#     name `outside`: `web` (8080) and `quiet` (8081);
#   - DaemonSet `inloop`: every pod requests every `web` pod and the
#     ClusterIP Service `web-in`, five times a second;
#   - `outside`: requests to `web` through each node's NodePort, five
#     times a second; a few slow downloads (long TCP flows) per step;
#   - `outside`: the guard loop: `quiet` through each node's NodePort and
#     each `quiet` pod directly, three times a second. Nothing may answer.
#
# Asserts (behaviour):
#   1. in the end every Cilium pod (agent, Envoy, operator, ClusterMesh
#      API) runs the new release's image, and `cilium-dbg status` is OK
#      on every node;
#   2. after every step, pod to pod, pod to Service and outside to Service
#      requests work again within RECOVER seconds of the node's agent
#      being Ready;
#   3. the outsider guard (DP-K1) holds during every agent restart: the
#      guard loop never connects (the `web` loop is its positive control);
#   4. every BGP session is Established after each step; no FRR daemon
#      aborts or dumps core;
#   5. failed requests during a step are FINDING lines (counts, longest
#      failed span), never asserted beyond 2.
#
# `initLast`: the order of the deploys. true (the default): the agents
# first, the clusterInit server last. An agent's deploy only stages the
# new images (the manifest is still the old one, nothing restarts); the
# clusterInit server's deploy applies the new manifest when every node
# already holds the new images. false: the clusterInit server first. Run
# 1 of round 6 showed that order breaks an airgapped cluster: the new
# manifest rolls out to nodes without the new images (ErrImagePull for
# the operator and Envoy; an agent node's new agent cannot start, so its
# pods lose their network until that node is deployed). See
# specs/evidence/2026-12-02/run-up.md.
{
  lib,
  inputs,
  distro,
  initLast ? true,
  # PROBE (round 6, run U): three servers instead of one server and two
  # agents; roll back to the old release after the upgrade.
  servers ? 1,
  rollback ? false,
}: let
  ha = servers == 3;
  k3s = distro == "k3s";
  suiteName = "${distro}-cilium-upgrade" + lib.optionalString ha "-ha" + lib.optionalString rollback "-rollback";
  marker = lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName) + "_OK";
  ciliumVersions = import (inputs.org-pkgs + "/pkgs/cilium/versions.nix");
  oldVersion = builtins.head (builtins.attrNames ciliumVersions.releases);
  newVersion = ciliumVersions.default;
  imageRefs = version:
    builtins.listToAttrs (map (img: {
        inherit (img) name;
        value = "${img.repo}:${img.tag}@${img.digest}";
      })
      ciliumVersions.releases.${version}.images);
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    gamma = "192.168.1.3";
    outside = "192.168.1.9";
  };
  fabricAddress = {
    alpha = {
      ipv4 = "192.168.77.1";
      ipv6 = "fd00:77::1";
    };
    beta = {
      ipv4 = "192.168.77.2";
      ipv6 = "fd00:77::2";
    };
    gamma = {
      ipv4 = "192.168.77.3";
      ipv6 = "fd00:77::3";
    };
    outside = {
      ipv4 = "192.168.77.9";
      ipv6 = "fd00:77::9";
    };
  };
  # D78: a Service may name `outside` in its ranges
  nodePorts.allowedSources = [
    "${fabricAddress.outside.ipv4}/32"
    "${fabricAddress.outside.ipv6}/128"
  ];
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  bootstrapUnit = "${distro}-${distro}-bootstrap-apply.service";
  clusterSettings = {
    network.fabric = {
      service = "routed-fabric";
      instance = "mesh";
    };
    cilium = {
      id = 1;
      version = oldVersion;
    };
    inherit nodePorts;
  };
in {
  name = suiteName;

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
      node_transport = ../../../node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = lib.mapAttrs (_: _: {}) nodeAddress;

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) nodeAddress;
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines.alpha.settings = fabricAddress.alpha // {inherit endpointSources;};
            leaf.machines = {
              beta.settings = fabricAddress.beta // {inherit endpointSources;};
              gamma.settings = fabricAddress.gamma // {inherit endpointSources;};
              outside.settings =
                fabricAddress.outside
                // {
                  inherit endpointSources;
                  access = "client";
                };
            };
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = clusterSettings;
            machines =
              {
                alpha.settings.clusterInit = true;
              }
              // lib.optionalAttrs ha {
                beta = {};
                gamma = {};
              };
          };
          roles.agent = lib.mkIf (!ha) {
            settings = clusterSettings;
            machines = {
              beta = {};
              gamma = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    fixture = address: extra:
      import ../../../../tests/ifstate-vm.nix ({
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${address}/24"];
        }
        // extra);
    clusterNode = name: {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      imports = [(fixture nodeAddress.${name} {})];
      services.${distro}.images = [busyboxImage];
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf busyboxImage)} - - - - ${busyboxImage}"
      ];
      # The deploy of this machine with the new release: the per-machine
      # seam of cilium.version (lib/kube-cluster/service.nix).
      specialisation.upgraded.configuration = {
        clan.kubeClusters.${distro}.ciliumVersion = newVersion;
      };
      virtualisation = {
        cores = 2;
        memorySize =
          if ha
          then 4608
          else 3584;
        diskSize = 10240;
      };
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.jq
        pkgs.curl
        pkgs.containerd
      ];
    };
  in {
    alpha = clusterNode "alpha";
    beta = clusterNode "beta";
    gamma = clusterNode "gamma";
    outside = {pkgs, ...}: {
      imports = [(fixture nodeAddress.outside {})];
      environment.systemPackages = [
        pkgs.curl
        pkgs.netcat-openbsd
        pkgs.jq
      ];
      virtualisation = {
        cores = 2;
        memorySize = 1024;
      };
    };
  };

  testScript = ''
    import json
    import time

    ${import ../../../../tests/suite-lib.nix}

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    cluster = [alpha, beta, gamma]
    fabric = ${builtins.toJSON fabricAddress}
    OLD = "${oldVersion}"
    NEW = "${newVersion}"
    old_images = ${builtins.toJSON (imageRefs oldVersion)}
    new_images = ${builtins.toJSON (imageRefs newVersion)}
    init_last = ${
      if initLast
      then "True"
      else "False"
    }
    ROLLBACK = ${
      if rollback
      then "True"
      else "False"
    }
    # seconds a target may stay down after its node's agent is Ready
    RECOVER = 120
    PEERS = "vtysh -c 'show bgp summary json' | jq -c '[.[] | (.peers // {}) | to_entries[] | [.key, .value.state]] | unique'"


    def finding(key, value):
        print(f"FINDING {key}: {value}")


    def now():
        """The outside's clock (the loops' timestamps)."""
        return float(outside.succeed("date +%s.%N").strip())


    def sh(machine, cmd, limit=600):
        _, out = machine.execute(cmd + " 2>&1")
        return out.strip()[:limit]


    def kube_apply(obj):
        alpha.succeed(f"cat <<'EOF' | {KUBECTL} apply -f -\n{json.dumps(obj)}\nEOF")


    def daemonset(name, labels, command):
        return {
            "apiVersion": "apps/v1",
            "kind": "DaemonSet",
            "metadata": {"name": name},
            "spec": {
                "selector": {"matchLabels": {"app": name}},
                "template": {
                    "metadata": {"labels": dict(labels, app=name)},
                    "spec": {
                        "tolerations": [{"operator": "Exists"}],
                        "terminationGracePeriodSeconds": 1,
                        "containers": [{"name": name, "image": "busybox:1.36.1", "command": ["sh", "-c", command]}],
                    },
                },
            },
        }


    def lb_service(name, port, app):
        return {
            "apiVersion": "v1",
            "kind": "Service",
            "metadata": {"name": name},
            "spec": {
                "type": "LoadBalancer",
                "externalTrafficPolicy": "Local",
                "selector": {"app": app},
                "ports": [{"port": port, "targetPort": 8080}],
                "loadBalancerSourceRanges": [fabric["outside"]["ipv4"] + "/32"],
            },
        }


    def cilium_pods():
        """Every Cilium pod of kube-system: (name, node, image, ready, waiting reason)."""
        # filtered on the VM: a full `get pods -o json` of rke2's kube-system
        # (about 340 KB) came back garbled through the driver once
        jq = (
            "[.items[] | . as $p | .spec.containers[] | select(.image | startswith(\"quay.io/cilium/\")) | . as $c"
            " | ([$p.status.containerStatuses[]? | select(.name == $c.name)][0] // {}) as $s"
            " | [$p.metadata.name, ($p.spec.nodeName // \"\"), $c.image, ($s.ready // false), ($s.state.waiting.reason // \"\")]]"
        )
        out = alpha.succeed(f"{KUBECTL} -n kube-system get pods -o json | jq -c '{jq}'")
        return [tuple(r) for r in json.loads(out)]


    def agent_on(node):
        return [r for r in cilium_pods() if r[0].startswith("cilium-") and r[2] in (old_images["agent"], new_images["agent"]) and r[1] == node]


    def agent_ready_on(node, image):
        rows = agent_on(node)
        return len(rows) == 1 and rows[0][2] == image and rows[0][3]


    def wait_agent(node, image, timeout):
        start = time.time()
        while time.time() - start < timeout:
            if agent_ready_on(node, image):
                return round(time.time() - start, 1)
            time.sleep(3)
        return None


    def bgp_established(node):
        node.wait_until_succeeds(PEERS + " | jq -e 'length > 0 and all(.[]; .[1] == \"Established\")' >/dev/null", timeout=300)


    def no_frr_abort(node):
        hits = sh(node, "journalctl -b --no-pager -u frr | grep -E 'assertion|terminated abnormally|core dumped' || true", 2000)
        dumps = sh(node, "coredumpctl list --no-legend 2>/dev/null | grep -E 'bgpd|zebra|bfdd|staticd|watchfrr' || true", 2000)
        assert not hits and not dumps, f"{node.name}: an FRR daemon aborted: {hits} {dumps}"


    # --- the loops ------------------------------------------------------
    LOOP = (
        "PATH=/run/current-system/sw/bin:$PATH\n"
        "tag=$1; shift\n"
        "while [ ! -e /tmp/$tag.stop ]; do\n"
        "  for u in \"$@\"; do\n"
        "    t=$(date +%s.%N)\n"
        "    if h=$(curl -s --max-time 1 \"$u\"); then echo \"ok $t $u $h\"; else echo \"bad $t $u -\"; fi\n"
        "  done\n"
        "  sleep 0.2\n"
        "done\n"
    )
    GUARD = (
        "PATH=/run/current-system/sw/bin:$PATH\n"
        "tag=$1; shift\n"
        "while [ ! -e /tmp/$tag.stop ]; do\n"
        "  for hp in \"$@\"; do\n"
        "    t=$(date +%s.%N)\n"
        "    if nc -z -w 1 ''${hp%:*} ''${hp##*:} 2>/dev/null; then echo \"open $t $hp\"; else echo \"closed $t $hp\"; fi\n"
        "  done\n"
        "  sleep 0.3\n"
        "done\n"
    )
    FLOWS = (
        "PATH=/run/current-system/sw/bin:$PATH\n"
        "tag=$1; shift\n"
        "for u in \"$@\"; do\n"
        "  curl -s --max-time 400 --limit-rate 25k -o /dev/null -w \"%{http_code}:%{size_download} $u\\n\" \"$u\" >> /tmp/$tag.out &\n"
        "done\n"
        "wait\n"
    )
    outside.succeed(f"cat > /tmp/loop.sh <<'EOF'\n{LOOP}EOF")
    outside.succeed(f"cat > /tmp/guard.sh <<'EOF'\n{GUARD}EOF")
    outside.succeed(f"cat > /tmp/flows.sh <<'EOF'\n{FLOWS}EOF")


    def start_unit(tag, script, args):
        outside.execute(f"systemctl stop {tag} 2>/dev/null; systemctl reset-failed {tag} 2>/dev/null; rm -f /tmp/{tag}.log /tmp/{tag}.stop /tmp/{tag}.out")
        outside.succeed(f"systemd-run --unit={tag} -p StandardOutput=file:/tmp/{tag}.log $(command -v bash) /tmp/{script} {tag} {' '.join(args)}")


    def stop_unit(tag):
        outside.succeed(f"touch /tmp/{tag}.stop")
        time.sleep(2)
        outside.execute(f"systemctl stop {tag}")


    def spans_of(rows, bad_word):
        """Per target: requests, failed, longest failed span (s)."""
        stats = {}
        cur = {}
        for word, t, target in rows:
            s = stats.setdefault(target, {"requests": 0, "failed": 0, "longest_s": 0.0})
            s["requests"] += 1
            if word == bad_word:
                s["failed"] += 1
                cur[target] = (cur.get(target, (t, t))[0], t)
                s["longest_s"] = max(s["longest_s"], round(cur[target][1] - cur[target][0] + 0.2, 1))
            else:
                cur.pop(target, None)
        return stats


    def loop_rows(tag):
        rows = []
        for line in outside.succeed(f"cat /tmp/{tag}.log").splitlines():
            parts = line.split(" ")
            if len(parts) >= 3:
                rows.append((parts[0], float(parts[1]), parts[2]))
        return rows


    def inloop_rows(since):
        window = max(5, int(now() - since) + 5)
        out = alpha.succeed(f"{KUBECTL} logs -l app=inloop --prefix --tail=-1 --since={window}s --max-log-requests=10")
        rows = []
        for line in out.splitlines():
            parts = line.split(" ")
            # [pod/inloop-x/inloop] ok <epoch> <url>
            if len(parts) >= 4 and parts[1] in ("ok", "bad") and float(parts[2]) >= since:
                rows.append((parts[1], float(parts[2]), parts[0].split("/")[1] + "->" + parts[3]))
        return rows


    def recovered(targets_ok, timeout):
        """Every loop target answers again: the last 5 requests of each are ok."""
        start = time.time()
        while time.time() - start < timeout:
            rows = loop_rows("oloop") + inloop_rows(now() - 30)
            last = {}
            for word, _, target in rows:
                last.setdefault(target, []).append(word)
            down = [t for t, words in last.items() if targets_ok(t) and (len(words) < 5 or any(w != "ok" for w in words[-5:]))]
            if not down:
                return round(time.time() - start, 1), []
            time.sleep(3)
        return None, down


    try:
        with state_dump_on_failure(cluster, extra=["vtysh -c 'show bgp summary'", "KUBECONFIG=${kubeconfig} kubectl -n kube-system get pods -o wide"]):
            with subtest("versions; the cluster comes up on the old release"):
                start_all()
                for node in cluster:
                    print_versions(node, ["kernel", "frr", "${distro}"])
                alpha.wait_for_unit("${serverUnit}.service", timeout=600)
                for node in [beta, gamma]:
                    node.wait_for_unit("${
      if ha
      then serverUnit
      else agentUnit
    }.service", timeout=900)
                alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=60s", timeout=900)
                alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium --timeout=60s", timeout=900)
                for node in cluster:
                    assert wait_agent(node.name, old_images["agent"], 600) is not None, f"{node.name}: no Ready agent on {OLD}"
                finding("cilium pods before", cilium_pods())
                for name, pod_node, image, _ready, _waiting in cilium_pods():
                    assert image in old_images.values(), f"{name} on {pod_node} runs {image}, not a {OLD} image"
                for node in cluster:
                    bgp_established(node)
                print(f"UPGRADE_START_ON_{OLD.replace('.', '_')}_OK")

            with subtest("the workload: web, quiet, the loops and the guard loop"):
                kube_apply(daemonset("web", {"clan.lol/outside": "allow"}, "mkdir -p /www && hostname > /www/index.html && dd if=/dev/zero of=/www/big bs=1024 count=3072 2>/dev/null && exec httpd -f -p 8080 -h /www"))
                kube_apply(daemonset("quiet", {}, "mkdir -p /www && hostname > /www/index.html && exec httpd -f -p 8080 -h /www"))
                kube_apply(lb_service("web", 8080, "web"))
                kube_apply(lb_service("quiet", 8081, "quiet"))
                kube_apply({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "web-in"}, "spec": {"selector": {"app": "web"}, "ports": [{"port": 80, "targetPort": 8080}]}})
                alpha.wait_until_succeeds(f"{KUBECTL} rollout status ds/web --timeout=60s && {KUBECTL} rollout status ds/quiet --timeout=60s", timeout=600)
                pods = json.loads(alpha.succeed(f"{KUBECTL} get pods -o json"))["items"]
                web_pods = {p["spec"]["nodeName"]: p["status"]["podIP"] for p in pods if p["metadata"]["labels"].get("app") == "web"}
                quiet_pods = {p["spec"]["nodeName"]: p["status"]["podIP"] for p in pods if p["metadata"]["labels"].get("app") == "quiet"}
                assert len(web_pods) == 3 and len(quiet_pods) == 3, (web_pods, quiet_pods)
                web_port = alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.spec.ports[0].nodePort}}'").strip()
                quiet_port = alpha.succeed(f"{KUBECTL} get svc quiet -o jsonpath='{{.spec.ports[0].nodePort}}'").strip()
                web_in = alpha.succeed(f"{KUBECTL} get svc web-in -o jsonpath='{{.spec.clusterIP}}'").strip()
                finding("workload", {"web": web_pods, "quiet": quiet_pods, "web_nodeport": web_port, "quiet_nodeport": quiet_port, "web_in": web_in})
                targets = " ".join([f"http://{ip}:8080/" for ip in web_pods.values()] + [f"http://{web_in}/"])
                kube_apply(daemonset("inloop", {}, f"while true; do for u in {targets}; do t=$(date +%s); if wget -q -T 1 -O /dev/null $u; then echo ok $t $u; else echo bad $t $u; fi; done; sleep 0.2; done"))
                alpha.wait_until_succeeds(f"{KUBECTL} rollout status ds/inloop --timeout=60s", timeout=300)
                inloop_node = {p["metadata"]["name"]: p["spec"]["nodeName"] for p in json.loads(alpha.succeed(f"{KUBECTL} get pods -l app=inloop -o json"))["items"]}
                web_urls = [f"http://{fabric[n]['ipv4']}:{web_port}/" for n in ["alpha", "beta", "gamma"]]
                guard_targets = [f"{fabric[n]['ipv4']}:{quiet_port}" for n in ["alpha", "beta", "gamma"]] + [f"{ip}:8080" for ip in quiet_pods.values()]
                flow_urls = [f"http://{fabric[n]['ipv4']}:{web_port}/big" for n in ["alpha", "beta", "gamma"] for _ in range(2)]
                # positive control: the outside reaches web on every node, with its address kept
                for url in web_urls:
                    outside.wait_until_succeeds(f"curl -s --max-time 2 {url} | grep . >/dev/null", timeout=120)
                start_unit("oloop", "loop.sh", web_urls)
                start_unit("gloop", "guard.sh", guard_targets)
                time.sleep(15)
                stats = spans_of(loop_rows("oloop"), "bad")
                finding("baseline outside loop", stats)
                assert all(s["failed"] == 0 for s in stats.values()) and len(stats) == 3, f"the outside loop fails before the upgrade: {stats}"
                guard = spans_of(loop_rows("gloop"), "open")
                assert len(guard) == 6 and all(s["failed"] == 0 for s in guard.values()), f"the guard is open before the upgrade: {guard}"
                base_in = spans_of(inloop_rows(now() - 10), "bad")
                finding("baseline pod loop", base_in)
                assert base_in and all(s["failed"] == 0 for s in base_in.values()), f"the pod loop fails before the upgrade: {base_in}"
                print("UPGRADE_WORKLOAD_OK")

            order = [beta, gamma, alpha] if init_last else [alpha, beta, gamma]
            upgraded = set()
            for node in order:
                with subtest(f"deploy {node.name} with Cilium {NEW}: the guard holds, its agent comes back, requests recover"):
                    tag = f"step-{node.name}"
                    step_start = now()
                    start_unit(f"flows-{node.name}", "flows.sh", flow_urls)
                    time.sleep(2)
                    code, out = node.execute("/run/current-system/specialisation/upgraded/bin/switch-to-configuration test 2>&1")
                    finding(f"{tag} switch rc={code}", out.strip()[-1500:])
                    assert code == 0, f"{node.name}: the switch failed"
                    upgraded.add(node.name)
                    # the node holds the new release's images: the alias unit
                    # (restarted by the switch) ends only when every pinned
                    # image of the node's release is there
                    node.wait_until_succeeds("systemctl is-active kube-cluster-${distro}-image-digest-aliases.service >/dev/null", timeout=600)
                    held = sh(node, "ctr --address /run/k3s/containerd/containerd.sock -n k8s.io images list -q | grep quay.io/cilium/ || true", 4000)
                    finding(f"{tag} cilium images on {node.name}", held.replace("\n", " "))
                    for ref in new_images.values():
                        alias = ref.split(":")[0] + "@" + ref.split("@")[1]
                        assert alias in held, f"{node.name}: {alias} is not on the node after the deploy"
                    # the clusterInit server's deploy applies the manifest: the
                    # rollout of the whole cluster
                    rollout = node.name == "alpha"
                    if rollout:
                        alpha.wait_until_succeeds("systemctl is-active ${bootstrapUnit} >/dev/null", timeout=600)
                        finding(f"{tag} bootstrap apply", sh(alpha, "journalctl -u ${bootstrapUnit} --no-pager --since @" + str(int(step_start)) + " | tail -n 5"))
                    # what the nodes do in the window (the airgap risk): the
                    # Cilium pods' image and state, every 10 s for 60 s
                    for i in range(6):
                        time.sleep(10)
                        finding(f"{tag} +{(i + 1) * 10}s cilium pods", [(r[0], r[1], r[2].split("@")[0].split("/")[-1], r[3], r[4]) for r in cilium_pods()])
                    if rollout:
                        expect = [n for n in ["alpha", "beta", "gamma"] if n in upgraded]
                    elif "alpha" in upgraded:
                        expect = [node.name]
                    else:
                        # staged: the manifest is still the old one; nothing restarts
                        expect = []
                        assert agent_ready_on(node.name, old_images["agent"]), f"{node.name}: the agent did not stay on {OLD} while staging"
                    took = 0.0
                    for n in expect:
                        t = wait_agent(n, new_images["agent"], 900)
                        finding(f"{tag} agent of {n} on {NEW} Ready after", t)
                        assert t is not None, f"{n}: no Ready agent on {NEW} after the deploy of {node.name}"
                        took = max(took, t)
                    ready_at = now()

                    def ok_target(target, done=frozenset(upgraded)):
                        # both ends on a node that runs a Ready agent (in the
                        # init-first order, the others wait for their own deploy)
                        def live(n):
                            return n in done or agent_ready_on(n, old_images["agent"]) or agent_ready_on(n, new_images["agent"])

                        source, _, dest = target.rpartition("->")
                        if source and not live(inloop_node.get(source, "")):
                            return False
                        for n in ["alpha", "beta", "gamma"]:
                            if f"//{fabric[n]['ipv4']}:" in dest or f"//{web_pods[n]}:" in dest:
                                return live(n)
                        return True

                    took, down = recovered(ok_target, RECOVER)
                    finding(f"{tag} requests recovered after the agent was Ready", took if took is not None else f"NOT within {RECOVER} s: {down}")
                    assert took is not None, f"{tag}: requests did not recover within {RECOVER} s: {down}"
                    for n in cluster:
                        bgp_established(n)
                        no_frr_abort(n)
                    guard = spans_of([r for r in loop_rows("gloop") if r[1] >= step_start], "open")
                    finding(f"{tag} guard loop", guard)
                    assert all(s["failed"] == 0 for s in guard.values()), f"{tag}: the outside reached an unlabelled pod: {guard}"
                    finding(f"{tag} outside loop", spans_of([r for r in loop_rows("oloop") if r[1] >= step_start], "bad"))
                    finding(f"{tag} pod loop", spans_of(inloop_rows(step_start), "bad"))
                    finding(f"{tag} seconds from the switch to recovery", round(ready_at - step_start + took, 1))
                    outside.wait_until_succeeds(f"test $(wc -l < /tmp/flows-{node.name}.out) -ge {len(flow_urls)}", timeout=600)
                    finding(f"{tag} long flows", sh(outside, f"sort /tmp/flows-{node.name}.out | cut -d' ' -f1 | uniq -c | tr -s ' ' | tr '\\n' ';'"))
                    print(f"UPGRADE_STEP_{node.name.upper()}_OK")

            with subtest(f"in the end every Cilium pod runs {NEW}; cilium-dbg status is OK on every node"):
                for unit in ["ds/cilium", "ds/cilium-envoy", "deploy/cilium-operator"]:
                    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status {unit} --timeout=60s", timeout=600)
                alpha.wait_until_succeeds(
                    f"{KUBECTL} -n kube-system get pods -o json | jq -e '[.items[] | select(.metadata.deletionTimestamp == null) | .spec.containers[].image | select(startswith(\"quay.io/cilium/\"))] | all(. as $i | {json.dumps(list(new_images.values()))} | index($i))' >/dev/null",
                    timeout=600,
                )
                rows = cilium_pods()
                finding("cilium pods after", rows)
                for name, n, image, ready, waiting in rows:
                    assert image in new_images.values(), f"{name} on {n} runs {image}, not a {NEW} image"
                    assert ready, f"{name} on {n} is not Ready ({waiting})"
                for kind in ["agent", "envoy", "operator"]:
                    assert any(r[2] == new_images[kind] for r in rows), f"no {kind} pod runs {new_images[kind]}"
                for node in cluster:
                    pod = [r[0] for r in agent_on(node.name)][0]
                    status = alpha.succeed(f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- cilium-dbg status --brief 2>&1; {KUBECTL} -n kube-system exec {pod} -c cilium-agent -- cilium-dbg status 2>&1 | sed -n '1,12p'")
                    finding(f"cilium-dbg status on {node.name}", status)
                    assert status.splitlines()[0].strip() == "OK", f"{node.name}: cilium-dbg status is not OK: {status}"
                    alpha.succeed(f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- cilium-dbg version | grep -F '{NEW}' >/dev/null")
                stop_unit("oloop")
                stop_unit("gloop")
                guard = spans_of(loop_rows("gloop"), "open")
                finding("guard loop, whole run", guard)
                assert all(s["failed"] == 0 for s in guard.values()), f"the outside reached an unlabelled pod: {guard}"
                finding("outside loop, whole run", spans_of(loop_rows("oloop"), "bad"))
                print("UPGRADE_END_ON_NEW_OK")

            if ROLLBACK:
                with subtest(f"probe: roll back to {OLD} in the same order (prints only)"):
                    start_unit("oloop2", "loop.sh", web_urls)
                    start_unit("gloop2", "guard.sh", guard_targets)
                    time.sleep(10)
                    for node in order:
                        tag = f"rollback-{node.name}"
                        step_start = now()
                        code, out = node.execute("/run/booted-system/bin/switch-to-configuration test 2>&1")
                        finding(f"{tag} switch rc={code}", out.strip()[-700:])
                        node.execute("for i in $(seq 1 60); do systemctl is-active kube-cluster-${distro}-image-digest-aliases.service >/dev/null && break; sleep 5; done")
                        finding(f"{tag} alias unit", sh(node, "systemctl is-active kube-cluster-${distro}-image-digest-aliases.service"))
                        for i in range(6):
                            time.sleep(10)
                            finding(f"{tag} +{(i + 1) * 10}s cilium pods", [(r[0], r[1], r[2].split("@")[0].split("/")[-1], r[3], r[4]) for r in cilium_pods()])
                        if node.name == "alpha":
                            for n in ["alpha", "beta", "gamma"]:
                                finding(f"{tag} agent of {n} back on {OLD} Ready after", wait_agent(n, old_images["agent"], 900))
                            time.sleep(30)
                        else:
                            finding(f"{tag} agent of {node.name} stayed on {NEW}", agent_ready_on(node.name, new_images["agent"]))
                        finding(f"{tag} guard loop", spans_of([r for r in loop_rows("gloop2") if r[1] >= step_start], "open"))
                        finding(f"{tag} outside loop", spans_of([r for r in loop_rows("oloop2") if r[1] >= step_start], "bad"))
                        finding(f"{tag} pod loop", spans_of(inloop_rows(step_start), "bad"))
                    finding("rollback: cilium pods after", cilium_pods())
                    finding("rollback: every Cilium image is an old one", all(r[2] in old_images.values() for r in cilium_pods()))
                    for node in cluster:
                        finding(f"rollback: BGP on {node.name}", sh(node, PEERS))
                    stop_unit("oloop2")
                    stop_unit("gloop2")
                    finding("rollback: guard loop, whole rollback", spans_of(loop_rows("gloop2"), "open"))
                    finding("rollback: outside loop, whole rollback", spans_of(loop_rows("oloop2"), "bad"))

            print("${marker}")
    finally:
        for node in cluster:
            print(sh(node, "journalctl -b --no-pager | grep -E 'assertion|terminated abnormally|core dumped' | tail -n 20 || true", 4000))
  '';
}
