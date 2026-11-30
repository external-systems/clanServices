    # ------------------------------------------------------------------
    # Review probes, part 2 (kube-guards). FINDING lines only, no asserts.
    # ------------------------------------------------------------------
    with subtest("probe2 setup: helpers, mallory's forced routes, versions"):
        DISTRO = "rke2" if rke2 else "k3s"
        APPLY_UNIT = f"{DISTRO}-{DISTRO}-bootstrap-apply"
        M4 = fabric["mallory"]["ipv4"]
        M6 = fabric["mallory"]["ipv6"]
        ADMISSION = "admissionregistration.k8s.io/v1"
        SERVICE_RULES = [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["CREATE", "UPDATE"], "resources": ["services"]}]
        NOT_KUBE_SYSTEM = {"namespaceSelector": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "NotIn", "values": ["kube-system"]}]}}

        p4_port = "0"
        saved = {"spec": {}}

        def reapply():
            """Start the apply unit again; (rc, seconds)."""
            began = _suite_time.time()
            code, _ = sh(alpha, f"systemctl reset-failed {APPLY_UNIT}; systemctl restart {APPLY_UNIT}", 900)
            return code, round(_suite_time.time() - began, 1)

        def finding(key, detail):
            print(f"FINDING {key}: {detail}")

        def sh(machine, cmd, limit=120):
            """rc and output of one command; never fails."""
            try:
                code, out = machine.execute(f"( {cmd} ) 2>&1", timeout=limit)
            except Exception as error:
                return 1, f"probe error: {error}"
            return code, out.strip()

        def short(text, size=400):
            return " | ".join(line.strip() for line in text.strip().splitlines())[:size]

        def kube(cmd, limit=120):
            return sh(alpha, f"{KUBECTL} {cmd}", limit)

        def kube_apply(obj, extra=""):
            blob = base64.b64encode(json.dumps(obj).encode()).decode()
            code, out = sh(alpha, f"echo {blob} | base64 -d | {KUBECTL} apply {extra} -f -")
            return code, short(out)

        def kube_create(obj, extra=""):
            blob = base64.b64encode(json.dumps(obj).encode()).decode()
            code, out = sh(alpha, f"echo {blob} | base64 -d | {KUBECTL} create {extra} -f -")
            return code, short(out)

        def svc_obj(name, port, selector, kind="LoadBalancer", namespace="default", annotations=None, labels=None, **spec):
            body = {"type": kind, "selector": selector, "ports": [{"port": port, "targetPort": 8080}]}
            body.update(spec)
            meta = {"name": name, "namespace": namespace}
            if annotations:
                meta["annotations"] = annotations
            if labels:
                meta["labels"] = labels
            return {"apiVersion": "v1", "kind": "Service", "metadata": meta, "spec": body}

        def policy_pair(name, spec, match, mutating=False):
            """A validating (or mutating) admission policy and its binding."""
            kind = "MutatingAdmissionPolicy" if mutating else "ValidatingAdmissionPolicy"
            binding = {"policyName": name, "matchResources": match}
            if not mutating:
                binding["validationActions"] = ["Deny"]
            return [
                {"apiVersion": ADMISSION, "kind": kind, "metadata": {"name": name}, "spec": spec},
                {"apiVersion": ADMISSION, "kind": kind + "Binding", "metadata": {"name": name}, "spec": binding},
            ]

        def drop_policy(name, mutating=False):
            kinds = "mutatingadmissionpolicy,mutatingadmissionpolicybinding" if mutating else "validatingadmissionpolicy,validatingadmissionpolicybinding"
            kube(f"delete {kinds} {name} --ignore-not-found")

        def jsonpath(what, path, namespace="default"):
            _, out = kube(f"-n {namespace} get {what} -o jsonpath='{path}'")
            return out

        def pod_capture(node, unit, pod, expr):
            prefix = pod_netns(node, pod)
            node.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
            node.succeed(f"systemd-run --unit={unit} $(command -v ip) {prefix[3:]} $(command -v tcpdump) -pUni eth0 -Q in -w /tmp/{unit} '{expr}'")
            node.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)

        def syn_sources(node, unit):
            """The source addresses of the SYNs a pod capture saw."""
            lines = captured(node, unit)
            return sorted({line.split(" > ")[0].split()[-1].rsplit(".", 1)[0] for line in lines if " > " in line})

        def tcp_to(machine, source, target, port, flag=""):
            """A TCP connect; (rc, the reason nc gives)."""
            code, out = sh(machine, f"nc {flag} -zv -w 3 -s {source} {target} {port}", 20)
            return code, short(out, 120)

        def through_front(label, entries, port, node, pod):
            """mallory to a Service front on each entry address; the SYN
            sources the backend pod saw."""
            for where, address in entries:
                pod_capture(node, "p4cap", pod, "tcp dst port 8080 and tcp[13] = 2")
                code, why = tcp_to(mallory, M4, address, port)
                finding(f"KUBE4 {label}: mallory to {where} ({address}:{port})", f"rc={code} ({why}); SYN sources inside pod {pod} on {node.name}: {syn_sources(node, 'p4cap')}")

        def cilium_on(node_name, cmd, limit=60):
            _, pod = kube(f"-n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node_name} -o name")
            return kube(f"-n kube-system exec {pod.splitlines()[0] if pod else 'ds/cilium'} -c cilium-agent -- {cmd}", limit)

        # a hostile root on mallory: its own ACL widened, the pods routed
        # to the spine, its own fabric guard removed (as the suite's
        # forced-route phase does)
        peer, allowed = mallory.succeed(f"wg show {mallory_alpha} allowed-ips").strip().split("\t")
        wanted = allowed.split() + [f"{web4}/32", f"{web6}/128", f"{alpha_pod4}/32", f"{alpha_pod6}/128"]
        mallory.succeed(f"wg set {mallory_alpha} peer {peer} allowed-ips {','.join(sorted(set(wanted)))}")
        for target, via, flag in [(web4, alpha_on_mallory_link4, ""), (alpha_pod4, alpha_on_mallory_link4, ""), (web6, alpha_on_mallory_link6, "-6"), (alpha_pod6, alpha_on_mallory_link6, "-6")]:
            mallory.succeed(f"ip {flag} route replace {target} via {via} dev {mallory_alpha}")
        mallory.execute(f"nft delete table {FABRIC_TABLE}")

        finding("VERSIONS kubectl version", short(kube("version")[1]))
        finding("KUBE4 api-resources of admissionregistration.k8s.io", short(kube("api-resources --api-group=admissionregistration.k8s.io -o wide")[1], 1500))
        finding("KUBE4 api-versions admission", short(kube("api-versions | grep admissionregistration")[1]))
        finding("KUBE4 feature gate metrics", short(kube("get --raw /metrics | grep -E 'kubernetes_feature_enabled.*(MutatingAdmissionPolicy|ValidatingAdmissionPolicy)'")[1], 600))
        finding("KUBE4 admission plugins flag of the API server", short(sh(alpha, "journalctl -b -u k3s -u rke2-server --no-pager | grep -o -E 'Running kube-apiserver.*' | grep -o -E -e '--(enable|disable)-admission-plugins=[^ ]*' | sort -u; grep -o -E -e '--(enable|disable)-admission-plugins=[^ ]*' /var/lib/rancher/rke2/agent/pod-manifests/kube-apiserver.yaml")[1]))
        # the first-boot window: when the guards appeared, against the first pods
        stamps = {
            "node alpha created": jsonpath("node alpha", "{.metadata.creationTimestamp}"),
            "cilium DaemonSet created": jsonpath("ds cilium", "{.metadata.creationTimestamp}", "kube-system"),
            "admission policy clan-service-sources created": jsonpath("validatingadmissionpolicy clan-service-sources", "{.metadata.creationTimestamp}"),
            "admission binding created": jsonpath("validatingadmissionpolicybinding clan-service-sources", "{.metadata.creationTimestamp}"),
            "CCNP clan-outside-to-pods created": jsonpath("ciliumclusterwidenetworkpolicy clan-outside-to-pods", "{.metadata.creationTimestamp}"),
            "CCNP CRD created": jsonpath("crd ciliumclusterwidenetworkpolicies.cilium.io", "{.metadata.creationTimestamp}"),
        }
        finding("KUBE2 first boot timeline", stamps)
        finding("KUBE2 first boot: pods by start time", short(kube("get pods -A --sort-by=.status.startTime -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,HOSTNET:.spec.hostNetwork,START:.status.startTime --no-headers")[1], 1800))
        finding("KUBE2 first boot: the apply unit", short(sh(alpha, f"systemctl show -p ActiveState,Result,ExecMainStartTimestamp,ExecMainExitTimestamp,NRestarts {APPLY_UNIT}; journalctl -b -u {APPLY_UNIT} --no-pager -o short-iso | sed -n '1p;$p'")[1], 900))
        finding("KUBE2 first boot: cilium agent ready on alpha", short(kube("-n kube-system get pod -l k8s-app=cilium -o jsonpath='{range .items[*]}{.spec.nodeName}{\" started \"}{.status.startTime}{\" ready \"}{.status.conditions[?(@.type==\"Ready\")].lastTransitionTime}{\"\\n\"}{end}'")[1]))
        finding("KUBE9 helm controller on this distro", short(sh(alpha, f"{KUBECTL} get crd -o name | grep -i -E 'helm|addon'; grep -i helm /etc/rancher/{DISTRO}/config.yaml; {KUBECTL} -n kube-system get lease -o name")[1], 900))

