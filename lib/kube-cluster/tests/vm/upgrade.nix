# <distro>-cilium-upgrade: a Cilium patch upgrade under load, one node at
# a time, the way an owner deploys (`cilium.version`).
#
#   alpha    server (clusterInit)
#   beta     agent
#   gamma    agent
#
# The suite follows org-pkgs, it names no release. The cluster starts on
# the release just below the org-pkgs default (`from`), the step an owner
# takes when a new release lands: with 1.20.5 the default that is 1.20.4
# to 1.20.5; when org-pkgs ships 1.20.6 as its default the same suite
# tests 1.20.5 to 1.20.6 with no edit here. `from` names another shipped
# release for a longer step. Every node carries the next system as the
# specialisation `upgraded`, which sets the per-machine seam
# clan.kubeClusters.<instance>.ciliumVersion to the default release: a
# deploy of that machine. The suite switches one node after the other
# (`switch-to-configuration test`).
#
# Workload, started before the first switch:
#   - DaemonSet `web`: busybox httpd on 8080 on every node;
#   - DaemonSet `inloop`: every pod requests every `web` pod and the
#     ClusterIP Service `web-in`, five times a second.
#
# Asserts (behaviour):
#   1. in the end every Cilium pod (agent, Envoy, operator, ClusterMesh
#      API) runs the new release's image, and `cilium-dbg status` is OK
#      on every node;
#   2. after every step, pod to pod and pod to Service requests work again
#      within RECOVER seconds of the node's agent being Ready;
#   3. failed requests during a step are FINDING lines (counts, longest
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
  from ? null,
}: let
  suiteName = "${distro}-cilium-upgrade";
  marker = lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName) + "_OK";
  ciliumVersions = import (inputs.org-pkgs + "/pkgs/cilium/versions.nix");
  newVersion = ciliumVersions.default;
  # by version, not by name: "1.20.10" sorts after "1.20.9"
  olderReleases =
    lib.sort (a: b: builtins.compareVersions a b < 0)
    (lib.filter (v: builtins.compareVersions v newVersion < 0) (builtins.attrNames ciliumVersions.releases));
  oldVersion =
    if from != null
    then
      if lib.elem from olderReleases
      then from
      else throw "${distro}-cilium-upgrade: `from` (${from}) is no release below the default ${newVersion}; org-pkgs ships ${toString olderReleases} below it"
    else if olderReleases == []
    then throw "${distro}-cilium-upgrade: org-pkgs ships no Cilium release below its default ${newVersion}, so there is no upgrade to test"
    else lib.last olderReleases;
  imageRefs = version:
    builtins.listToAttrs (map (img: {
        inherit (img) name;
        value = "${img.repo}:${img.tag}@${img.digest}";
      })
      ciliumVersions.releases.${version}.images);
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  bootstrapUnit = "${distro}-${distro}-bootstrap-apply.service";
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha"];
    workers = ["beta" "gamma"];
    settings.cilium.version = oldVersion;
  };
in {
  name = suiteName;

  inherit (base) clan;
  nodes =
    base.nodes
    // lib.genAttrs ["alpha" "beta" "gamma"] (name: {pkgs, ...}: {
      imports = [base.nodes.${name}];
      # The deploy of this machine with the new release: the per-machine
      # seam of cilium.version (lib/kube-cluster/service.nix).
      specialisation.upgraded.configuration = {
        clan.kubeClusters.${distro}.ciliumVersion = newVersion;
      };
      virtualisation.diskSize = lib.mkForce 10240;
      environment.systemPackages = [pkgs.containerd];
    });

  testScript = ''
    ${base.script}
    import time

    cluster = [alpha, beta, gamma]
    OLD = "${oldVersion}"
    NEW = "${newVersion}"
    old_images = ${builtins.toJSON (imageRefs oldVersion)}
    new_images = ${builtins.toJSON (imageRefs newVersion)}
    init_last = ${
      if initLast
      then "True"
      else "False"
    }
    # seconds a target may stay down after its node's agent is Ready
    RECOVER = 120


    def finding(key, value):
        print(f"FINDING {key}: {value}")


    def now():
        """The nodes' clock (the loop's timestamps)."""
        return float(alpha.succeed("date +%s.%N").strip())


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
            rows = inloop_rows(now() - 30)
            last = {}
            for word, _, target in rows:
                last.setdefault(target, []).append(word)
            down = [t for t, words in last.items() if targets_ok(t) and (len(words) < 5 or any(w != "ok" for w in words[-5:]))]
            if not down:
                return round(time.time() - start, 1), []
            time.sleep(3)
        return None, down


    try:
        with state_dump_on_failure(cluster, extra=["KUBECONFIG=${kubeconfig} kubectl -n kube-system get pods -o wide"]):
            with subtest("versions; the cluster comes up on the old release"):
                join(alpha, key_of("alpha"))
                ready(alpha, ["alpha"])
                for node in [beta, gamma]:
                    join(node, key_of(node.name))
                ready(alpha, ["alpha", "beta", "gamma"], timeout=900)
                for node in cluster:
                    print_versions(node, ["kernel", "${distro}"])
                alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium --timeout=60s", timeout=900)
                for node in cluster:
                    assert wait_agent(node.name, old_images["agent"], 600) is not None, f"{node.name}: no Ready agent on {OLD}"
                finding("cilium pods before", cilium_pods())
                for name, pod_node, image, _ready, _waiting in cilium_pods():
                    assert image in old_images.values(), f"{name} on {pod_node} runs {image}, not a {OLD} image"
                print(f"UPGRADE_START_ON_{OLD.replace('.', '_')}_OK")

            with subtest("the workload: web and the loop"):
                kube_apply(daemonset("web", {}, "mkdir -p /www && hostname > /www/index.html && dd if=/dev/zero of=/www/big bs=1024 count=3072 2>/dev/null && exec httpd -f -p 8080 -h /www"))
                kube_apply({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "web-in"}, "spec": {"selector": {"app": "web"}, "ports": [{"port": 80, "targetPort": 8080}]}})
                alpha.wait_until_succeeds(f"{KUBECTL} rollout status ds/web --timeout=60s", timeout=600)
                pods = json.loads(alpha.succeed(f"{KUBECTL} get pods -o json"))["items"]
                web_pods = {p["spec"]["nodeName"]: p["status"]["podIP"] for p in pods if p["metadata"]["labels"].get("app") == "web"}
                assert len(web_pods) == 3, web_pods
                web_in = alpha.succeed(f"{KUBECTL} get svc web-in -o jsonpath='{{.spec.clusterIP}}'").strip()
                finding("workload", {"web": web_pods, "web_in": web_in})
                targets = " ".join([f"http://{ip}:8080/" for ip in web_pods.values()] + [f"http://{web_in}/"])
                kube_apply(daemonset("inloop", {}, f"while true; do for u in {targets}; do t=$(date +%s); if wget -q -T 1 -O /dev/null $u; then echo ok $t $u; else echo bad $t $u; fi; done; sleep 0.2; done"))
                alpha.wait_until_succeeds(f"{KUBECTL} rollout status ds/inloop --timeout=60s", timeout=300)
                inloop_node = {p["metadata"]["name"]: p["spec"]["nodeName"] for p in json.loads(alpha.succeed(f"{KUBECTL} get pods -l app=inloop -o json"))["items"]}
                time.sleep(15)
                base_in = spans_of(inloop_rows(now() - 10), "bad")
                finding("baseline pod loop", base_in)
                assert base_in and all(s["failed"] == 0 for s in base_in.values()), f"the pod loop fails before the upgrade: {base_in}"
                print("UPGRADE_WORKLOAD_OK")

            order = [beta, gamma, alpha] if init_last else [alpha, beta, gamma]
            upgraded = set()
            for node in order:
                with subtest(f"deploy {node.name} with Cilium {NEW}: its agent comes back, requests recover"):
                    tag = f"step-{node.name}"
                    step_start = now()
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
                            if f"//{web_pods[n]}:" in dest:
                                return live(n)
                        return True

                    took, down = recovered(ok_target, RECOVER)
                    finding(f"{tag} requests recovered after the agent was Ready", took if took is not None else f"NOT within {RECOVER} s: {down}")
                    assert took is not None, f"{tag}: requests did not recover within {RECOVER} s: {down}"
                    finding(f"{tag} pod loop", spans_of(inloop_rows(step_start), "bad"))
                    finding(f"{tag} seconds from the switch to recovery", round(ready_at - step_start + took, 1))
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
                print("UPGRADE_END_ON_NEW_OK")

            print("${marker}")
    finally:
        for node in cluster:
            print(sh(node, "journalctl -b --no-pager | grep -E 'assertion|terminated abnormally|core dumped' | tail -n 20 || true", 4000))
  '';
}
