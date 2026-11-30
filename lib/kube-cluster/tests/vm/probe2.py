    with subtest("probe2 KUBE-1: an allowlist of Cilium annotations on Services"):
        pass
        try:
            allowlist = ["lbipam.cilium.io/ips", "lbipam.cilium.io/sharing-key", "service.cilium.io/global", "service.cilium.io/shared", "service.cilium.io/affinity", "service.cilium.io/global-sync-endpoint-slices"]
            is_cilium = "(k.matches('^([A-Za-z0-9-]+[.])*cilium[.]io/') || k.startsWith('io.cilium'))"
            in_allowed = "k in [" + ", ".join(f"'{a}'" for a in allowlist) + "]"
            spec = {
                "failurePolicy": "Fail",
                "matchConstraints": {"resourceRules": SERVICE_RULES},
                "variables": [{"name": "refused", "expression": f"has(object.metadata.annotations) ? object.metadata.annotations.map(k, k).filter(k, {is_cilium} && !({in_allowed})) : []"}],
                "validations": [
                    {
                        "expression": "size(variables.refused) == 0",
                        "message": "a Cilium annotation that is not on the allowlist",
                        "messageExpression": "'Cilium annotations not on the allowlist: ' + variables.refused.join(', ')",
                    }
                ],
            }
            for obj in policy_pair("probe-cilium-annotations", spec, NOT_KUBE_SYSTEM):
                finding("KUBE1 fix: apply " + obj["kind"], kube_apply(obj))
            acted = seconds_until(alpha, f"! {KUBECTL} annotate svc web service.cilium.io/src-ranges-policy=deny --dry-run=server", limit=90, interval=2)
            finding("KUBE1 fix: the policy acts", f"after {acted} s; status: {short(jsonpath('validatingadmissionpolicy probe-cilium-annotations', '{.status}'), 500)}")
            cases = [
                ("no annotation", None),
                ("a foreign annotation example.com/owner", {"example.com/owner": "team"}),
                ("allowlisted lbipam.cilium.io/ips", {"lbipam.cilium.io/ips": "192.0.2.150"}),
                ("allowlisted service.cilium.io/global", {"service.cilium.io/global": "true"}),
                ("service.cilium.io/src-ranges-policy=deny", {"service.cilium.io/src-ranges-policy": "deny"}),
                ("service.cilium.io/type=NodePort", {"service.cilium.io/type": "NodePort"}),
                ("service.cilium.io/forwarding-mode=dsr", {"service.cilium.io/forwarding-mode": "dsr"}),
                ("service.cilium.io/proxy-delegation", {"service.cilium.io/proxy-delegation": "delegate-if-local"}),
                ("service.cilium.io/node=alpha", {"service.cilium.io/node": "alpha"}),
                ("the alias io.cilium/lb-ipam-ips", {"io.cilium/lb-ipam-ips": "192.0.2.150"}),
                ("the alias io.cilium/global-service", {"io.cilium/global-service": "true"}),
                ("an unknown x.cilium.io/new", {"x.cilium.io/new": "1"}),
                ("an unknown cilium.io/new", {"cilium.io/new": "1"}),
                ("a look-alike notcilium.io/x", {"notcilium.io/x": "1"}),
            ]
            for index, (what, annotations) in enumerate(cases):
                code, out = kube_create(svc_obj(f"probe-a{index}", 8300 + index, {"app": "web"}, kind="ClusterIP", annotations=annotations), "--dry-run=server")
                finding(f"KUBE1 fix: create a Service with {what}", f"rc={code} {out[:260]}")
            code, out = kube("annotate svc web service.cilium.io/src-ranges-policy=deny")
            finding("KUBE1 fix: UPDATE adds src-ranges-policy to the existing Service web", f"rc={code} {short(out, 260)}")
            code, out = kube("annotate svc web example.com/owner=team")
            finding("KUBE1 fix: UPDATE adds a foreign annotation to web", f"rc={code} {short(out, 200)}")
            kube("annotate svc web example.com/owner-")
            code, out = kube_create(svc_obj("probe-a-ks", 8399, {"app": "web"}, kind="ClusterIP", namespace="kube-system", annotations={"service.cilium.io/src-ranges-policy": "deny"}), "--dry-run=server")
            finding("KUBE1 fix: kube-system (outside the binding) with src-ranges-policy=deny", f"rc={code} {out[:200]}")
            _, out = kube("get svc -A -o json | jq -c '[.items[] | {ns: .metadata.namespace, name: .metadata.name, keys: [(.metadata.annotations // {}) | keys[] | select(test(\"cilium\"))]} | select(.keys | length > 0)]'")
            finding("KUBE1 the Cilium annotations the cluster's own Services carry", out[:900])
        except Exception as error:
            finding("KUBE1 probe error", error)
        drop_policy("probe-cilium-annotations")

    with subtest("probe2 KUBE-4: externalTrafficPolicy and the source a backend sees"):
        pass
        entries = [("the NodePort on alpha (no backend there)", fabric["alpha"]["ipv4"]), ("the NodePort on beta (the backend's node)", fabric["beta"]["ipv4"])]
        try:
            # p4: backend `web` on beta only, mallory inside the ranges
            finding("KUBE4 create p4 (ETP Cluster, ranges = mallory)", kube_apply(svc_obj("p4", 8091, {"app": "web"}, externalTrafficPolicy="Cluster", loadBalancerSourceRanges=[M4 + "/32"])))
            p4_port = jsonpath("svc p4", "{.spec.ports[0].nodePort}")
            alpha.execute("sleep 12")
            finding("KUBE4 p4 under ETP Cluster", f"NodePort {p4_port}; LoadBalancer addresses {jsonpath('svc p4', '{.status.loadBalancer.ingress[*].ip}')}; healthCheckNodePort {jsonpath('svc p4', '{.spec.healthCheckNodePort}')!r}")
            through_front("ETP Cluster, backend UNLABELLED", entries, p4_port, beta, "web")
            code, why = tcp_to(mallory, M4, fabric["beta"]["ipv4"], 8091)
            finding("KUBE4 ETP Cluster, backend UNLABELLED: mallory to beta's LoadBalancer address, port 8091 (the spine relays it)", f"rc={code} ({why})")
            finding("KUBE4 identity of the sources on beta (ipcache)", short(cilium_on("beta", f"sh -c 'cilium-dbg bpf ipcache get {fabric['alpha']['ipv4']}; cilium-dbg bpf ipcache get {M4}'")[1]))

            kube("patch svc p4 -p '{\"spec\":{\"externalTrafficPolicy\":\"Local\"}}'")
            alpha.execute("sleep 12")
            health_port = jsonpath("svc p4", "{.spec.healthCheckNodePort}")
            finding("KUBE4 p4 under ETP Local", f"NodePort {p4_port}; LoadBalancer addresses {jsonpath('svc p4', '{.status.loadBalancer.ingress[*].ip}')}; healthCheckNodePort {health_port!r}")
            through_front("ETP Local, backend UNLABELLED", entries, p4_port, beta, "web")
            kube("label pod web clan.lol/outside=allow")
            opened = seconds_until(mallory, f"nc -z -w 3 -s {M4} {fabric['beta']['ipv4']} {p4_port}", limit=90, interval=3)
            finding("KUBE4 control: ETP Local, backend LABELLED, mallory to the NodePort on beta", f"connected after {opened} s")
            through_front("ETP Local, backend LABELLED", entries, p4_port, beta, "web")
            code, why = tcp_to(mallory, M4, fabric["beta"]["ipv4"], 8091)
            finding("KUBE4 ETP Local, backend LABELLED: mallory to beta's LoadBalancer address, port 8091 (the spine relays it and has no backend)", f"rc={code} ({why})")
            code, why = tcp_to(mallory, M6, fabric["beta"]["ipv6"], p4_port, "-6")
            finding("KUBE4 ETP Local, backend LABELLED: mallory's IPv6 address (not in the ranges) to the NodePort on beta", f"rc={code} ({why})")
            code, why = tcp_to(beta, fabric["beta"]["ipv4"], fabric["alpha"]["ipv4"], p4_port)
            finding("KUBE4 ETP Local: a member (beta) to the NodePort on alpha, which has no backend", f"rc={code} ({why})")
            code, out = sh(beta, f"{in_pod} nc -zv -w 3 {fabric['alpha']['ipv4']} {p4_port}")
            finding("KUBE4 ETP Local: a pod to the NodePort on alpha, which has no backend", f"rc={code} ({short(out, 120)})")
            # the health-check node port
            for node in cluster:
                _, local = sh(node, f"curl -s -m 3 -w ' HTTP %{{http_code}}' http://127.0.0.1:{health_port}/healthz; echo; ss -tlnpH 'sport = :{health_port}'")
                finding(f"KUBE4 healthCheckNodePort {health_port} on {node.name}, asked on its loopback", short(local, 300))
            for who, machine, target in [("a member (beta) on alpha's node address", beta, fabric["alpha"]["ipv4"]), ("mallory on beta's node address", mallory, fabric["beta"]["ipv4"]), ("the outsider on beta's underlay address", outsider, underlay["beta"])]:
                _, out = sh(machine, f"curl -s -m 3 -w ' HTTP %{{http_code}}' http://{target}:{health_port}/healthz")
                finding(f"KUBE4 healthCheckNodePort {health_port} asked by {who}", short(out, 200))
            kube("label pod web clan.lol/outside-")

            # p4b: a backend on every node (the owner's ingress shape)
            kube("label pod web hostile-alpha probe=both --overwrite")
            finding("KUBE4 create p4b (ETP Local, a backend on every node)", kube_apply(svc_obj("p4b", 8092, {"probe": "both"}, externalTrafficPolicy="Local", loadBalancerSourceRanges=[M4 + "/32"])))
            p4b_port = jsonpath("svc p4b", "{.spec.ports[0].nodePort}")
            alpha.execute("sleep 15")
            finding("KUBE4 p4b LoadBalancer addresses", jsonpath("svc p4b", "{.status.loadBalancer.ingress[*].ip}"))
            for state in ["UNLABELLED", "LABELLED"]:
                if state == "LABELLED":
                    kube("label pod web hostile-alpha clan.lol/outside=allow")
                    seconds_until(mallory, f"nc -z -w 3 -s {M4} {fabric['alpha']['ipv4']} {p4b_port}", limit=90, interval=3)
                    alpha.execute("sleep 5")
                through_front(f"ETP Local, a backend on every node, {state}", [("the NodePort on alpha", fabric["alpha"]["ipv4"])], p4b_port, alpha, "hostile-alpha")
                through_front(f"ETP Local, a backend on every node, {state}", [("the NodePort on beta", fabric["beta"]["ipv4"]), ("beta's LoadBalancer address through the spine", fabric["beta"]["ipv4"])][:1], p4b_port, beta, "web")
                pod_capture(beta, "p4cap", "web", "tcp dst port 8080 and tcp[13] = 2")
                pod_capture(alpha, "p4cap", "hostile-alpha", "tcp dst port 8080 and tcp[13] = 2")
                code, why = tcp_to(mallory, M4, fabric["beta"]["ipv4"], 8092)
                finding(f"KUBE4 ETP Local, a backend on every node, {state}: mallory to beta's LoadBalancer address, port 8092, through the spine", f"rc={code} ({why}); SYN sources in web on beta: {syn_sources(beta, 'p4cap')}; in hostile-alpha on alpha: {syn_sources(alpha, 'p4cap')}")
            kube("label pod web hostile-alpha clan.lol/outside-")
            kube("delete svc p4b")
        except Exception as error:
            finding("KUBE4 probe error (fronts)", error)

        try:
            # internalTrafficPolicy
            finding("KUBE4 create p4i (ClusterIP, internalTrafficPolicy Local, backend on beta)", kube_apply(svc_obj("p4i", 8093, {"app": "web"}, kind="ClusterIP", internalTrafficPolicy="Local")))
            cluster_vip = jsonpath("svc p4i", "{.spec.clusterIP}")
            alpha.execute("sleep 8")
            code_same, _ = sh(beta, f"{in_pod} nc -z -w 3 {cluster_vip} 8093")
            code_other, _ = sh(alpha, f"{in_pod_alpha} nc -z -w 3 {cluster_vip} 8093")
            code_host, _ = sh(alpha, f"nc -z -w 3 {cluster_vip} 8093")
            finding("KUBE4 internalTrafficPolicy Local, ClusterIP", f"a pod on the backend's node rc={code_same}; a pod on the other node rc={code_other}; the other node's host rc={code_host}")
            kube("patch svc p4 -p '{\"spec\":{\"externalTrafficPolicy\":\"Cluster\",\"internalTrafficPolicy\":\"Local\"}}'")
            alpha.execute("sleep 12")
            through_front("ETP Cluster with internalTrafficPolicy Local, backend UNLABELLED", entries[:1], p4_port, beta, "web")
            kube("delete svc p4i")
            kube("patch svc p4 -p '{\"spec\":{\"externalTrafficPolicy\":\"Local\",\"internalTrafficPolicy\":\"Cluster\"}}'")
        except Exception as error:
            finding("KUBE4 probe error (internalTrafficPolicy)", error)

        try:
            # a BGP address of the node-bgp pool `owned` (owner alpha)
            finding("KUBE4 create p4v (pool owned, BGP class, ETP Local, backend on beta)", kube_apply(svc_obj("p4v", 8094, {"app": "web"}, labels={"clan.lol/pool": "owned"}, loadBalancerClass="io.cilium/bgp-control-plane", externalTrafficPolicy="Local", loadBalancerSourceRanges=[M4 + "/32"])))
            seconds_until(alpha, f"{KUBECTL} get svc p4v -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}' | grep . >/dev/null", limit=90, interval=3)
            vip = jsonpath("svc p4v", "{.status.loadBalancer.ingress[*].ip}").split()
            finding("KUBE4 p4v addresses", vip)
            vip4 = [ip for ip in vip if ":" not in ip][0]

            def announced(label):
                alpha.execute("sleep 20")
                _, frr_alpha = sh(alpha, f"vtysh -c 'show bgp ipv4 unicast {vip4}/32' | head -n 6")
                _, cilium_alpha = cilium_on("alpha", "cilium-dbg bgp routes advertised ipv4 unicast")
                _, cilium_beta = cilium_on("beta", "cilium-dbg bgp routes advertised ipv4 unicast")
                _, route = sh(mallory, f"ip route get {vip4}; vtysh -c 'show ip route {vip4}/32' | tail -n 4")
                finding(f"KUBE4 BGP address {vip4}, {label}", f"alpha's FRR: {short(frr_alpha, 300)} ;; Cilium on alpha advertises: {[line for line in cilium_alpha.splitlines() if vip4 in line]} ;; Cilium on beta advertises: {[line for line in cilium_beta.splitlines() if vip4 in line]} ;; mallory's route: {short(route, 300)}")
                code, why = tcp_to(mallory, M4, vip4, 8094)
                finding(f"KUBE4 BGP address {vip4}, {label}: mallory connects, backend UNLABELLED", f"rc={code} ({why})")

            announced("ETP Local, the backend on beta (not the owner)")
            kube("patch svc p4v -p '{\"spec\":{\"externalTrafficPolicy\":\"Cluster\"}}'")
            announced("ETP Cluster, the backend on beta")
            pod_capture(beta, "p4cap", "web", "tcp dst port 8080 and tcp[13] = 2")
            tcp_to(mallory, M4, vip4, 8094)
            finding(f"KUBE4 BGP address {vip4}, ETP Cluster: SYN sources inside web on beta", syn_sources(beta, "p4cap"))
            kube("patch svc p4v -p '{\"spec\":{\"externalTrafficPolicy\":\"Local\",\"selector\":{\"app\":\"hostile-alpha\"}}}'")
            announced("ETP Local, the backend on alpha (the owner)")
            kube("label pod hostile-alpha clan.lol/outside=allow")
            opened = seconds_until(mallory, f"nc -z -w 3 -s {M4} {vip4} 8094", limit=90, interval=3)
            pod_capture(alpha, "p4cap", "hostile-alpha", "tcp dst port 8080 and tcp[13] = 2")
            tcp_to(mallory, M4, vip4, 8094)
            finding(f"KUBE4 control: BGP address {vip4}, ETP Local, backend on alpha LABELLED", f"connected after {opened} s; SYN sources inside the pod: {syn_sources(alpha, 'p4cap')}")
            kube("label pod hostile-alpha clan.lol/outside-")
            kube("delete svc p4v")
        except Exception as error:
            finding("KUBE4 probe error (BGP address)", error)

        try:
            # admission: require, and default, ETP Local
            require = {
                "failurePolicy": "Fail",
                "matchConstraints": {"resourceRules": SERVICE_RULES},
                "validations": [
                    {
                        "expression": "!(object.spec.type in ['LoadBalancer', 'NodePort']) || (has(object.spec.externalTrafficPolicy) && object.spec.externalTrafficPolicy == 'Local')",
                        "message": "a Service with a front outside the cluster must set externalTrafficPolicy: Local",
                    }
                ],
            }
            for obj in policy_pair("probe-etp-local", require, NOT_KUBE_SYSTEM):
                finding("KUBE4 fix: apply " + obj["kind"], kube_apply(obj))
            acted = seconds_until(alpha, f"! {KUBECTL} annotate svc web probe2/x=y --dry-run=server", limit=90, interval=2)
            finding("KUBE4 fix: the validating policy acts (the suite's Service web is ETP Cluster)", f"after {acted} s")
            ranges = [M4 + "/32"]
            for what, extra in [("no externalTrafficPolicy field", {}), ("externalTrafficPolicy Cluster", {"externalTrafficPolicy": "Cluster"}), ("externalTrafficPolicy Local", {"externalTrafficPolicy": "Local"})]:
                code, out = kube_create(svc_obj("probe-e1", 8095, {"app": "web"}, loadBalancerSourceRanges=ranges, **extra), "--dry-run=server")
                finding(f"KUBE4 fix: validating only, a LoadBalancer Service with {what}", f"rc={code} {out[:230]}")
            code, out = kube_create(svc_obj("probe-e2", 8096, {"app": "web"}, kind="ClusterIP"), "--dry-run=server")
            finding("KUBE4 fix: validating only, a ClusterIP Service", f"rc={code} {out[:160]}")
            code, out = kube("annotate svc web probe2/x=y --dry-run=server")
            finding("KUBE4 fix: validating only, any UPDATE of an existing ETP Cluster Service", f"rc={code} {short(out, 230)}")
            default = {
                "failurePolicy": "Fail",
                "reinvocationPolicy": "Never",
                "matchConstraints": {"resourceRules": SERVICE_RULES},
                "matchConditions": [{"name": "front-without-local", "expression": "object.spec.type in ['LoadBalancer', 'NodePort'] && (!has(object.spec.externalTrafficPolicy) || object.spec.externalTrafficPolicy != 'Local')"}],
                "mutations": [{"patchType": "JSONPatch", "jsonPatch": {"expression": "[JSONPatch{op: 'add', path: '/spec/externalTrafficPolicy', value: 'Local'}]"}}],
            }
            for obj in policy_pair("probe-etp-local", default, NOT_KUBE_SYSTEM, mutating=True):
                finding("KUBE4 fix: apply " + obj["kind"], kube_apply(obj))
            acted = seconds_until(alpha, f"{KUBECTL} annotate svc web probe2/x=y --dry-run=server -o jsonpath='{{.spec.externalTrafficPolicy}}' | grep Local >/dev/null", limit=90, interval=2)
            finding("KUBE4 fix: the mutating policy acts", f"after {acted} s")
            for index, (what, extra) in enumerate([("no externalTrafficPolicy field", {}), ("externalTrafficPolicy Cluster", {"externalTrafficPolicy": "Cluster"})]):
                name = f"probe-m{index}"
                code, out = kube_create(svc_obj(name, 8097 + index, {"app": "web"}, loadBalancerSourceRanges=ranges, **extra))
                finding(f"KUBE4 fix: mutating + validating, a LoadBalancer Service with {what}", f"rc={code} {out[:160]}; stored externalTrafficPolicy={jsonpath('svc ' + name, '{.spec.externalTrafficPolicy}')!r} healthCheckNodePort={jsonpath('svc ' + name, '{.spec.healthCheckNodePort}')!r}")
                kube(f"delete svc {name}")
            code, out = kube("annotate svc web probe2/x=y")
            finding("KUBE4 fix: mutating + validating, an UPDATE of the existing ETP Cluster Service web", f"rc={code} {short(out, 160)}; stored externalTrafficPolicy={jsonpath('svc web', '{.spec.externalTrafficPolicy}')!r} healthCheckNodePort={jsonpath('svc web', '{.spec.healthCheckNodePort}')!r}")
        except Exception as error:
            finding("KUBE4 probe error (admission)", error)
        drop_policy("probe-etp-local")
        drop_policy("probe-etp-local", mutating=True)

    with subtest("probe2 KUBE-5: kube-system is outside admission"):
        pass
        try:
            kube("-n kube-system run probe-ks --image=busybox:1.36.1 --restart=Always --labels=app=probe-ks --overrides='{\"spec\":{\"nodeName\":\"beta\",\"tolerations\":[{\"operator\":\"Exists\"}]}}' -- httpd -f -p 8080 -h /tmp")
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system wait --for=condition=Ready pod/probe-ks --timeout=60s", timeout=180)
            finding("KUBE5 the Services of kube-system", short(kube("-n kube-system get svc -o custom-columns=NAME:.metadata.name,TYPE:.spec.type,ETP:.spec.externalTrafficPolicy,RANGES:.spec.loadBalancerSourceRanges,EXTERNAL:.spec.externalIPs --no-headers")[1], 900))
            code, out = kube_create(svc_obj("probe-np", 8080, {"app": "web"}, kind="NodePort"), "--dry-run=server")
            finding("KUBE5 control: type NodePort in the namespace default", f"rc={code} {out[:200]}")
            code, out = kube_create(svc_obj("probe-ks-np", 8080, {"app": "probe-ks"}, kind="NodePort", namespace="kube-system"))
            ks_port = jsonpath("svc probe-ks-np", "{.spec.ports[0].nodePort}", "kube-system")
            finding("KUBE5 type NodePort in kube-system", f"rc={code} {out[:160]}; NodePort {ks_port}")
            code, out = kube_create(svc_obj("probe-ks-lb", 8081, {"app": "probe-ks"}, namespace="kube-system"))
            finding("KUBE5 type LoadBalancer without ranges in kube-system", f"rc={code} {out[:160]}; stored ranges={jsonpath('svc probe-ks-lb', '{.spec.loadBalancerSourceRanges}', 'kube-system')!r}")
            code, out = kube_create(svc_obj("probe-ks-ext", 8082, {"app": "probe-ks"}, kind="ClusterIP", namespace="kube-system", externalIPs=["192.0.2.10"]), "--dry-run=server")
            finding("KUBE5 externalIPs in kube-system", f"rc={code} {out[:160]}")
            alpha.execute("sleep 12")
            pod_capture(beta, "p5cap", "probe-ks", "tcp dst port 8080 and tcp[13] = 2")
            results = {}
            for who, machine, source, target, port in [
                ("mallory to the NodePort on alpha", mallory, M4, fabric["alpha"]["ipv4"], ks_port),
                ("mallory to the NodePort on beta", mallory, M4, fabric["beta"]["ipv4"], ks_port),
                ("mallory to alpha's LoadBalancer address", mallory, M4, fabric["alpha"]["ipv4"], 8081),
                ("the outsider to the NodePort on alpha's underlay address", outsider, outsider_ip, underlay["alpha"], ks_port),
                ("the outsider to the NodePort on beta's underlay address", outsider, outsider_ip, underlay["beta"], ks_port),
            ]:
                code, why = tcp_to(machine, source, target, port)
                results[who] = f"rc={code} ({why})"
            finding("KUBE5 who reaches the kube-system Service (backend unlabelled, on beta)", f"{results}; SYN sources inside the pod: {syn_sources(beta, 'p5cap')}")

            # the fix: judge kube-system too, exempt by identity
            clan_policy = json.loads(alpha.succeed(f"{KUBECTL} get validatingadmissionpolicy clan-service-sources -o json"))
            only_kube_system = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}}
            for obj in policy_pair("probe-kube-system", clan_policy["spec"], only_kube_system):
                finding("KUBE5 fix: apply " + obj["kind"] + " (the clan rules, bound to kube-system)", kube_apply(obj))
            acted = seconds_until(alpha, f"! {KUBECTL} -n kube-system annotate svc probe-ks-np probe2/x=y --dry-run=server", limit=90, interval=2)
            finding("KUBE5 fix: the policy acts in kube-system", f"after {acted} s")
            _, names = kube("-n kube-system get svc -o name")
            verdicts = {}
            for name in names.split():
                code, out = kube(f"-n kube-system annotate {name} probe2/x=y --dry-run=server")
                verdicts[name] = "accepted" if code == 0 else short(out, 160)
            finding("KUBE5 fix: an UPDATE of every Service of kube-system under the clan rules, no exemption", verdicts)
            code, out = kube_create(svc_obj("probe-ks-np2", 8083, {"app": "probe-ks"}, kind="NodePort", namespace="kube-system"), "--dry-run=server")
            finding("KUBE5 fix: a new NodePort Service in kube-system", f"rc={code} {out[:200]}")
            exempt = dict(clan_policy["spec"])
            exempt["matchConditions"] = [{"name": "not-the-bundle", "expression": "request.userInfo.username != 'clan-bootstrap'"}]
            finding("KUBE5 fix: add the exemption of one identity", kube_apply(policy_pair("probe-kube-system", exempt, only_kube_system)[0]))
            alpha.execute("sleep 15")
            code, out = kube_create(svc_obj("probe-ks-np2", 8083, {"app": "probe-ks"}, kind="NodePort", namespace="kube-system"), "--dry-run=server --as=clan-bootstrap --as-group=system:masters")
            finding("KUBE5 fix: the same Service created as the user clan-bootstrap", f"rc={code} {out[:200]}")
            code, out = kube_create(svc_obj("probe-ks-np2", 8083, {"app": "probe-ks"}, kind="NodePort", namespace="kube-system"), "--dry-run=server")
            finding("KUBE5 fix: the same Service created as the admin of the kubeconfig", f"rc={code} {out[:200]}")
        except Exception as error:
            finding("KUBE5 probe error", error)
        drop_policy("probe-kube-system")
        kube("-n kube-system delete svc probe-ks-np probe-ks-lb --ignore-not-found")
        kube("-n kube-system delete pod probe-ks --wait=false")

    with subtest("probe2 KUBE-9 KUBE-10: every protocol against the guards"):
        pass
        V4 = [
            ("tcp-syn", "tcp dst port 8080 and tcp[13] = 2"),
            ("udp", "udp dst port 9001"),
            ("udp-fragmented", "ip[6:2] & 0x3fff != 0"),
            ("udp-ip-options", "udp dst port 9003"),
            ("tcp-ack-only", "tcp dst port 9004"),
            ("tcp-null", "tcp dst port 9005"),
            ("tcp-rst", "tcp dst port 9006"),
            ("sctp-init", "ip proto 132"),
            ("proto-253", "ip proto 253"),
            ("gre", "ip proto 47"),
            ("udplite", "ip proto 136"),
            ("dccp", "ip proto 33"),
            ("esp", "ip proto 50"),
            ("ip-in-ip", "ip proto 4"),
            ("icmp-echo", "icmp[0] = 8"),
            ("icmp-port-unreachable", "icmp[0] = 3 and icmp[1] = 3"),
            ("icmp-fragmentation-needed", "icmp[0] = 3 and icmp[1] = 4"),
            ("icmp-redirect", "icmp[0] = 5"),
            ("icmp-time-exceeded", "icmp[0] = 11"),
        ]
        V6 = [
            ("tcp-syn", "ip6[6] = 6 and ip6[42:2] = 8080"),
            ("tcp-syn-destination-options", "ip6[6] = 60 and ip6[40] = 6"),
            ("udp", "ip6[6] = 17 and ip6[42:2] = 9001"),
            ("udp-fragmented", "ip6[6] = 44"),
            ("hop-by-hop (udp, and udp fragmented)", "ip6[6] = 0"),
            ("udp-destination-options", "ip6[6] = 60 and ip6[40] = 17"),
            ("udp-routing-header-2", "ip6[6] = 43"),
            ("tcp-ack-only", "ip6[6] = 6 and ip6[42:2] = 9004"),
            ("tcp-null", "ip6[6] = 6 and ip6[42:2] = 9005"),
            ("tcp-rst", "ip6[6] = 6 and ip6[42:2] = 9006"),
            ("sctp-init", "ip6[6] = 132"),
            ("proto-253", "ip6[6] = 253"),
            ("gre", "ip6[6] = 47"),
            ("udplite", "ip6[6] = 136"),
            ("dccp", "ip6[6] = 33"),
            ("esp", "ip6[6] = 50"),
            ("ip6-in-ip6", "ip6[6] = 41"),
            ("icmp6-echo", "ip6[6] = 58 and ip6[40] = 128"),
            ("icmp6-unreachable", "ip6[6] = 58 and ip6[40] = 1"),
            ("icmp6-too-big", "ip6[6] = 58 and ip6[40] = 2"),
            ("icmp6-time-exceeded", "ip6[6] = 58 and ip6[40] = 3"),
        ]

        def volley(label, sender, source, node, pod, target):
            try:
                pod_capture(node, "p10cap", pod, f"src host {source}")
                _, sent = sh(sender, f"python3 /etc/probe-send.py {target} {source}", 120)
                node.execute("sleep 2; systemctl stop p10cap")
                counts = {}
                for name, expr in V6 if ":" in target else V4:
                    counts[name] = int(node.succeed(f"tcpdump -nr /tmp/p10cap '{expr}' 2>/dev/null | wc -l").strip())
                total = int(node.succeed("tcpdump -nr /tmp/p10cap 2>/dev/null | wc -l").strip())
                not_sent = [line for line in sent.splitlines() if line.startswith("NOT sent")]
                connected = [line for line in sent.splitlines() if "CONNECTED" in line]
                finding(f"KUBE10 {label}", f"{total} packets inside the pod; by kind: { {k: v for k, v in counts.items() if v} }; none of: {[k for k, v in counts.items() if not v]}; not sent: {not_sent}; {connected}")
            except Exception as error:
                finding(f"KUBE10 {label}: probe error", error)

        try:
            # the clusterwide policy: mallory to a pod on the spine, the first Cilium node
            for family, source, target in [("IPv4", M4, alpha_pod4), ("IPv6", M6, alpha_pod6)]:
                volley(f"policy guard, pod UNLABELLED, mallory to the pod on alpha ({family})", mallory, source, alpha, "hostile-alpha", target)
            kube("label pod hostile-alpha clan.lol/outside=allow")
            opened = seconds_until(mallory, f"nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=90, interval=3)
            finding("KUBE10 control: the pod on alpha, labelled, answers mallory", f"connected after {opened} s")
            for family, source, target in [("IPv4", M4, alpha_pod4), ("IPv6", M6, alpha_pod6)]:
                volley(f"control: pod LABELLED, mallory to the pod on alpha ({family})", mallory, source, alpha, "hostile-alpha", target)

            # KUBE-9: a pod's own flow and the ICMP error that belongs to it
            kube("label pod hostile-alpha clan.lol/outside-")
            closed = seconds_until(mallory, f"! nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=90, interval=3)
            finding("KUBE9 the pod on alpha is unlabelled again", f"refused after {closed} s")
            outsider.execute("systemctl stop p9tcp 2>/dev/null; systemd-run --unit=p9tcp $(command -v nc) -lk 4455")
            code, why = sh(alpha, f"{in_pod_alpha} nc -zv -w 3 {outsider_ip} 4455")
            finding("KUBE9 control: the UNLABELLED pod on alpha opens TCP to the outsider (the reply passes the policy)", f"rc={code} ({short(why, 120)})")
            pod_capture(alpha, "p9cap", "hostile-alpha", "icmp")
            capture(alpha, "p9eth", "eth1", "in", f"icmp and src host {outsider_ip}")
            sh(alpha, f"{in_pod_alpha} sh -c 'for i in 1 2 3; do echo x | nc -u -w 1 {outsider_ip} 9; done'")
            on_wire = captured(alpha, "p9eth")
            in_the_pod = captured(alpha, "p9cap")
            finding("KUBE9 the UNLABELLED pod sends UDP to a closed port of the outsider", f"ICMP errors from the outsider on alpha's LAN link: {len(on_wire)} {on_wire[:1]}; ICMP errors inside the pod: {len(in_the_pod)} {in_the_pod[:1]}")
            code, out = sh(alpha, f"{in_pod_alpha} sh -c 'echo x | nc -u -w 2 {outsider_ip} 9; echo rc=$?'")
            finding("KUBE9 what the pod's UDP socket reports", short(out, 200))
            pod_capture(alpha, "p9cap", "hostile-alpha", "icmp")
            sh(alpha, f"{in_pod_alpha} sh -c 'echo x | nc -u -p 33333 -w 1 {M4} 9'")
            sh(mallory, f"python3 /etc/probe-send.py {alpha_pod4} {M4} | grep icmp")
            in_the_pod = captured(alpha, "p9cap")
            finding("KUBE9 mallory forges ICMP errors that quote a UDP flow the pod did open to mallory (pod UNLABELLED)", f"inside the pod: {len(in_the_pod)} {in_the_pod[:3]}")
            outsider.execute("systemctl stop p9tcp")

            # the nft guard: the outsider on the node LAN
            outsider.succeed(f"ip route replace {alpha_pod4}/32 via {underlay['alpha']}")
            outsider.execute(f"ip -6 addr add fd00:66::66/64 dev eth1 nodad; ip -6 route replace {alpha_pod6}/128 via {link_local['alpha']} dev eth1")
            before = drops(alpha, KUBE_TABLE, OUTSIDE_TO_CLUSTER)
            volley("nft guard, the outsider on the LAN to the pod on alpha (IPv4)", outsider, outsider_ip, alpha, "hostile-alpha", alpha_pod4)
            volley("nft guard, the outsider on the LAN to the pod on alpha (IPv6)", outsider, "fd00:66::66", alpha, "hostile-alpha", alpha_pod6)
            finding("KUBE10 nft guard: what alpha's kube table counted for both volleys", f"+{drops(alpha, KUBE_TABLE, OUTSIDE_TO_CLUSTER) - before} packets")
            kube("label pod hostile-alpha clan.lol/outside=allow")
            table_off(alpha, KUBE_TABLE)
            opened = seconds_until(outsider, f"nc -z -w 3 {alpha_pod4} 8080", limit=90, interval=3)
            finding("KUBE10 control: without alpha's kube table, pod labelled, the outsider connects", f"after {opened} s")
            volley("control: no kube table, pod LABELLED, the outsider to the pod on alpha (IPv4)", outsider, outsider_ip, alpha, "hostile-alpha", alpha_pod4)
            volley("control: no kube table, pod LABELLED, the outsider to the pod on alpha (IPv6)", outsider, "fd00:66::66", alpha, "hostile-alpha", alpha_pod6)
            tables_on(alpha)
            kube("label pod hostile-alpha clan.lol/outside-")
            outsider.execute(f"ip -6 addr del fd00:66::66/64 dev eth1; ip route del {alpha_pod4}/32; ip -6 route del {alpha_pod6}/128")

            # the port matrix: what is not TCP
            for family, flag, target in [("IPv4", "", fabric["alpha"]["ipv4"]), ("IPv6", "-6", fabric["alpha"]["ipv6"])]:
                for what, mode, ports in [("UDP", "-sU", "-p53,123,2379,4240,6443,8472,10250"), ("SCTP INIT", "-sY", "-p2379,6443,10250"), ("IP protocols", "-sO", "-p1,4,6,17,41,47,50,58,132")]:
                    _, out = sh(mallory, f"nmap {flag} -n -Pn {mode} {ports} --max-retries 1 -oG - {target} | grep -E 'Ports:|Protocols:'", 120)
                    finding(f"KUBE10 port matrix: mallory's {what} scan of alpha's node address ({family})", short(out, 500))
            alpha.execute("systemctl stop p10udp 2>/dev/null; rm -f /tmp/p10udp; systemd-run --unit=p10udp $(command -v socat) -u UDP6-RECVFROM:6443,fork,ipv6only=0 OPEN:/tmp/p10udp,creat,append")
            alpha.execute("sleep 2")
            sh(mallory, f"echo mallory4 | nc -u -w 1 -s {M4} {fabric['alpha']['ipv4']} 6443; echo mallory6 | nc -6 -u -w 1 -s {M6} {fabric['alpha']['ipv6']} 6443")
            sh(beta, f"echo member4 | nc -u -w 1 -s {fabric['beta']['ipv4']} {fabric['alpha']['ipv4']} 6443; {in_pod} sh -c 'echo pod4 | nc -u -w 1 {fabric['alpha']['ipv4']} 6443'")
            sh(outsider, f"echo outsider4 | nc -u -w 1 {underlay['alpha']} 6443")
            _, got = sh(alpha, "sleep 1; cat /tmp/p10udp")
            finding("KUBE10 port matrix: UDP datagrams for port 6443 that a listener on alpha received (sent: mallory4, mallory6, member4, pod4, outsider4)", got.split())
            alpha.succeed("nft insert rule inet nixos-fw input-allow udp dport 6443 accept")
            sh(mallory, f"echo control4 | nc -u -w 1 -s {M4} {fabric['alpha']['ipv4']} 6443; echo control6 | nc -6 -u -w 1 -s {M6} {fabric['alpha']['ipv6']} 6443")
            _, got = sh(alpha, "sleep 1; cat /tmp/p10udp")
            finding("KUBE10 control: with an accept rule for UDP 6443 the listener receives (sent: control4, control6)", got.split())
            alpha.execute("systemctl stop p10udp")
            tables_on(alpha)
        except Exception as error:
            finding("KUBE9/KUBE10 probe error", error)

    with subtest("probe2 KUBE-7 and a pod that turns its source check off"):
        pass
        try:
            ranges_before = jsonpath("svc web", "{.spec.loadBalancerSourceRanges}")
            mutating = json.loads(alpha.succeed(f"{KUBECTL} get mutatingadmissionpolicy clan-service-sources -o json"))
            expression = mutating["spec"]["mutations"][0]["jsonPatch"]["expression"]
            finding("KUBE7 the defaults the mutating policy bakes into a Service", expression[:500])
            changed = {"apiVersion": ADMISSION, "kind": "MutatingAdmissionPolicy", "metadata": {"name": "clan-service-sources"}, "spec": dict(mutating["spec"])}
            changed["spec"]["mutations"] = [{"patchType": "JSONPatch", "jsonPatch": {"expression": expression.replace("value: [", "value: ['198.51.100.7/32', ")}}]
            finding("KUBE7 simulate a deploy with one more member: new defaults", kube_apply(changed, "--server-side --force-conflicts --field-manager=clan-bootstrap"))
            acted = seconds_until(alpha, f"{KUBECTL} expose pod web --type=LoadBalancer --port=8085 --name=probe-late --dry-run=server -o jsonpath='{{.spec.loadBalancerSourceRanges}}' | grep -F 198.51.100.7 >/dev/null", limit=90, interval=2)
            finding("KUBE7 a NEW Service gets the new member", f"after {acted} s")
            kube("annotate svc web probe2/touched=1 --overwrite")
            after = jsonpath("svc web", "{.spec.loadBalancerSourceRanges}")
            finding("KUBE7 the EXISTING Service web after the new defaults and one UPDATE", f"has the new member: {'198.51.100.7' in after}; ranges unchanged: {ranges_before == after}; {after[:300]}")
        except Exception as error:
            finding("KUBE7 probe error", error)

        try:
            forged = "198.51.100.99"

            def spoofed(label):
                pod_capture(beta, "p7cap", "web", f"src host {forged}")
                _, out = sh(beta, f"{in_pod} python3 /etc/probe-send.py spoof {web4} {forged}")
                seen = captured(beta, "p7cap")
                finding(f"NEW-SPOOF {label}: the pod hostile sends echo requests with the source {forged} to the pod web", f"{short(out, 80)}; inside web: {len(seen)} {seen[:1]}")

            spoofed("no annotation")
            code, out = kube("annotate namespace default config.cilium.io/delegate-source-ip-verification=true")
            finding("NEW-SPOOF annotate the namespace default (config.cilium.io/delegate-source-ip-verification=true)", f"rc={code} {short(out, 120)}")
            code, out = kube("annotate pod hostile config.cilium.io/disable-source-ip-verification=true")
            finding("NEW-SPOOF annotate the pod hostile (config.cilium.io/disable-source-ip-verification=true)", f"rc={code} {short(out, 120)}")
            alpha.execute("sleep 30")
            spoofed("namespace and pod annotated, 30 s later")
            kube("delete pod hostile --wait=true --timeout=60s")
            override = json.dumps({"metadata": {"annotations": {"config.cilium.io/disable-source-ip-verification": "true"}}, "spec": {"nodeName": "beta", "tolerations": [{"operator": "Exists"}]}})
            kube(f"run hostile --image=busybox:1.36.1 --restart=Always --labels=app=hostile --overrides='{override}' -- sleep infinity")
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/hostile --timeout=60s", timeout=180)
            in_pod = pod_netns(beta, "hostile")
            alpha.execute("sleep 10")
            spoofed("namespace annotated, the pod created with the annotation")
            kube("annotate namespace default config.cilium.io/delegate-source-ip-verification-")
        except Exception as error:
            finding("NEW-SPOOF probe error", error)

    with subtest("probe2 KUBE-2: the guards are deleted; what restores them"):
        pass
        def open_now(label):
            direct, why_direct = tcp_to(mallory, M4, alpha_pod4, 8080)
            front, why_front = tcp_to(mallory, M4, fabric["beta"]["ipv4"], p4_port)
            finding(f"KUBE2 {label}", f"mallory to the unlabelled pod on alpha: rc={direct} ({why_direct}); mallory to the NodePort of p4 on beta (ETP Local, unlabelled backend): rc={front} ({why_front})")

        try:
            open_now("before: both guards in place")
            saved = json.loads(alpha.succeed(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods -o json"))
            finding("KUBE2 delete the CCNP as the cluster admin", short(kube("delete ciliumclusterwidenetworkpolicy clan-outside-to-pods")[1]))
            opened = seconds_until(mallory, f"nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=60, interval=1)
            finding("KUBE2 without the CCNP: mallory connects to the unlabelled pod on alpha", f"after {opened} s")
            open_now("without the CCNP")
            restored = seconds_until(alpha, f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods", limit=150, interval=5)
            finding("KUBE2 the CCNP comes back by itself within 150 s", f"{restored} (None = never); apply unit: {short(sh(alpha, f'systemctl show -p ActiveState,SubState,Result {APPLY_UNIT}')[1])}")

            finding("KUBE2 delete the admission policies as the cluster admin", short(kube("delete validatingadmissionpolicy,validatingadmissionpolicybinding,mutatingadmissionpolicy,mutatingadmissionpolicybinding clan-service-sources")[1]))
            gone = seconds_until(alpha, f"{KUBECTL} expose pod web --type=NodePort --port=8080 --name=probe-gap-np --dry-run=server", limit=60, interval=1)
            finding("KUBE2 without the admission policies: a NodePort Service is admitted", f"after {gone} s")
            code, out = kube_create(svc_obj("probe-gap", 8086, {"app": "web"}))
            gap_port = jsonpath("svc probe-gap", "{.spec.ports[0].nodePort}")
            finding("KUBE2 without the admission policies: a LoadBalancer Service without ranges", f"rc={code} {out[:120]}; stored ranges={jsonpath('svc probe-gap', '{.spec.loadBalancerSourceRanges}')!r}")
            alpha.execute("sleep 10")
            for where in ["alpha", "beta"]:
                code, why = tcp_to(mallory, M4, fabric[where]["ipv4"], gap_port)
                finding(f"KUBE2 both guards gone: mallory to the NodePort of the open Service on {where}", f"rc={code} ({why})")
            restored = seconds_until(alpha, f"{KUBECTL} get validatingadmissionpolicy clan-service-sources", limit=90, interval=5)
            finding("KUBE2 the admission policies come back by themselves within 90 s", f"{restored} (None = never)")

            # the one thing that restores them today: a start of the apply unit
            code, took = reapply()
            finding("KUBE2 a restart of the apply unit", f"rc={code}; took {took} s; CCNP: {kube('get ciliumclusterwidenetworkpolicy clan-outside-to-pods -o name')[1]}; policies: {short(kube('get validatingadmissionpolicy,mutatingadmissionpolicy clan-service-sources -o name')[1])}")
            closed = seconds_until(mallory, f"! nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=90, interval=1)
            refused = seconds_until(alpha, f"! {KUBECTL} expose pod web --type=NodePort --port=8080 --name=probe-gap-np --dry-run=server", limit=90, interval=1)
            finding("KUBE2 after the restore", f"the pod on alpha refuses mallory after {closed} s; a NodePort Service is refused after {refused} s")
            open_now("after the restore")
            for where in ["alpha", "beta"]:
                code, why = tcp_to(mallory, M4, fabric[where]["ipv4"], gap_port)
                finding(f"KUBE2 after the restore: the Service admitted in the gap, mallory to its NodePort on {where}", f"rc={code} ({why}); stored ranges={jsonpath('svc probe-gap', '{.spec.loadBalancerSourceRanges}')!r}")
            kube("delete svc probe-gap")
        except Exception as error:
            finding("KUBE2 probe error (delete and restore)", error)

        try:
            # (a) the distro's manifests directory
            manifests = f"/var/lib/rancher/{DISTRO}/server/manifests"
            copy = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "probe-guard-copy"}, "spec": saved["spec"]}
            marker = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "probe-guard-marker", "namespace": "default"}, "data": {"probe": "1"}}
            blob = base64.b64encode((json.dumps(copy) + "\n---\n" + json.dumps(marker) + "\n").encode()).decode()
            finding("KUBE2 (a) the manifests directory", short(sh(alpha, f"ls -la {manifests}")[1], 500))
            alpha.succeed(f"mkdir -p {manifests} && echo {blob} | base64 -d > {manifests}/probe-guard.yaml")
            both = f"{KUBECTL} get ciliumclusterwidenetworkpolicy probe-guard-copy && {KUBECTL} get configmap probe-guard-marker"
            created = seconds_until(alpha, both, limit=120, interval=2)
            finding("KUBE2 (a) a manifest dropped into the directory is applied", f"after {created} s; addon: {short(kube('-n kube-system get addon probe-guard -o jsonpath={.spec}')[1], 300)}")
            kube("delete ciliumclusterwidenetworkpolicy probe-guard-copy")
            kube("delete configmap probe-guard-marker")
            back = seconds_until(alpha, both, limit=100, interval=5)
            finding("KUBE2 (a) both objects deleted: restored by the deploy controller within 100 s", f"{back} (None = never)")
            alpha.succeed(f"touch {manifests}/probe-guard.yaml")
            back = seconds_until(alpha, both, limit=60, interval=3)
            finding("KUBE2 (a) after `touch` of the manifest (same content): restored within 60 s", f"{back} (None = never)")
            alpha.succeed(f"echo '# bump' >> {manifests}/probe-guard.yaml")
            back = seconds_until(alpha, both, limit=60, interval=1)
            finding("KUBE2 (a) after a content change of the manifest: restored", f"after {back} s (None = never)")
            finding("KUBE2 (a) events of the addon", short(kube("-n kube-system get events --field-selector involvedObject.name=probe-guard -o custom-columns=T:.lastTimestamp,R:.reason --no-headers")[1], 600))
            alpha.succeed(f"rm -f {manifests}/probe-guard.yaml")
            alpha.execute("sleep 25")
            finding("KUBE2 (a) the manifest file removed: the objects 25 s later", short(sh(alpha, both)[1], 200))
            kube("delete ciliumclusterwidenetworkpolicy probe-guard-copy --ignore-not-found")
            kube("delete configmap probe-guard-marker --ignore-not-found")
            kube("-n kube-system delete addon probe-guard --ignore-not-found")
        except Exception as error:
            finding("KUBE2 probe error (manifests directory)", error)

        try:
            # (c) a policy that refuses DELETE and UPDATE of the guards
            lock = {
                "failurePolicy": "Fail",
                "matchConstraints": {
                    "resourceRules": [
                        {"apiGroups": ["cilium.io"], "apiVersions": ["*"], "operations": ["UPDATE", "DELETE"], "resources": ["ciliumclusterwidenetworkpolicies"]},
                        {"apiGroups": ["admissionregistration.k8s.io"], "apiVersions": ["*"], "operations": ["UPDATE", "DELETE"], "resources": ["validatingadmissionpolicies", "validatingadmissionpolicybindings", "mutatingadmissionpolicies", "mutatingadmissionpolicybindings"]},
                        {"apiGroups": [""], "apiVersions": ["v1"], "operations": ["UPDATE", "DELETE"], "resources": ["configmaps"]},
                    ]
                },
                "matchConditions": [{"name": "a-guard-object", "expression": "oldObject.metadata.name.startsWith('clan-') || oldObject.metadata.name.startsWith('probe-locked')"}],
                "validations": [{"expression": "request.userInfo.username == 'clan-bootstrap'", "message": "the cluster's guard objects change through the bootstrap identity only"}],
            }
            kube("create configmap probe-locked --from-literal=probe=1")
            for obj in policy_pair("probe-guard-lock", lock, {}):
                finding("KUBE2 (c) apply " + obj["kind"], kube_apply(obj))
            acted = seconds_until(alpha, f"! {KUBECTL} delete configmap probe-locked --dry-run=server", limit=90, interval=2)
            finding("KUBE2 (c) the lock acts (a ConfigMap as the control)", f"after {acted} s; {short(kube('delete configmap probe-locked --dry-run=server')[1], 200)}")
            for what, target in [
                ("the CCNP", "ciliumclusterwidenetworkpolicy clan-outside-to-pods"),
                ("the validating policy", "validatingadmissionpolicy clan-service-sources"),
                ("the validating binding", "validatingadmissionpolicybinding clan-service-sources"),
                ("the mutating policy", "mutatingadmissionpolicy clan-service-sources"),
                ("the lock's own binding", "validatingadmissionpolicybinding probe-guard-lock"),
            ]:
                code, out = kube(f"delete {target} --dry-run=server")
                finding(f"KUBE2 (c) the admin deletes {what} (server dry run)", f"rc={code} {short(out, 200)}")
                code, out = kube(f"delete {target} --dry-run=server --as=clan-bootstrap --as-group=system:masters")
                finding(f"KUBE2 (c) the user clan-bootstrap deletes {what} (server dry run)", f"rc={code} {short(out, 120)}")
            code, out = kube("label ciliumclusterwidenetworkpolicy clan-outside-to-pods probe2=x --dry-run=server")
            finding("KUBE2 (c) the admin updates the CCNP (server dry run)", f"rc={code} {short(out, 200)}")
            code, took = reapply()
            finding("KUBE2 (c) the apply unit (the admin kubeconfig) under the lock", f"rc={code} after {took} s; {short(sh(alpha, f'journalctl -u {APPLY_UNIT} --no-pager -n 4 -o cat')[1], 500)}")
            alpha.execute(f"systemctl stop {APPLY_UNIT}")
        except Exception as error:
            finding("KUBE2 probe error (lock)", error)
        drop_policy("probe-guard-lock")
        kube("delete configmap probe-locked --ignore-not-found")
        alpha.execute("sleep 15")
        finding("KUBE2 (c) the apply unit once the lock is gone", reapply())

        try:
            # (d) a policy that is node state: flags of the pinned Cilium
            _, flags = cilium_on("alpha", "cilium-agent --help")
            wanted_flags = [line.strip()[:160] for line in flags.splitlines() if re.search(r"static|cnp|policy", line, re.I)]
            finding("KUBE2 (d) cilium-agent flags that name static, cnp or policy", wanted_flags)
            _, flags_operator = kube("-n kube-system exec deploy/cilium-operator -- cilium-operator-generic --help")
            finding("KUBE2 (d) cilium-operator flags that name static, cnp or policy", [line.strip()[:160] for line in flags_operator.splitlines() if re.search(r"static|cnp|policy", line, re.I)][:20])
            _, hive = cilium_on("alpha", "cilium-agent hive")
            finding("KUBE2 (d) hive cells that name static or directory policy", [line.strip()[:160] for line in hive.splitlines() if re.search(r"static|directory.*polic|polic.*directory", line, re.I)][:12])
            finding("KUBE2 (d) cilium-config keys that name policy", short(kube("-n kube-system get configmap cilium-config -o json | jq -c '.data | with_entries(select(.key | test(\"policy|static\")))'")[1], 600))
            if any("static-cnp-path" in line for line in wanted_flags):
                static = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "clan-outside-to-pods-static"}, "spec": saved["spec"]}
                blob = base64.b64encode(json.dumps(static).encode()).decode()
                for node in cluster:
                    node.succeed(f"mkdir -p /var/run/cilium/static-cnp && echo {blob} | base64 -d > /var/run/cilium/static-cnp/guard.yaml")
                kube("-n kube-system patch configmap cilium-config --type merge -p '{\"data\":{\"static-cnp-path\":\"/var/run/cilium/static-cnp\"}}'")
                kube("-n kube-system rollout restart daemonset/cilium")
                alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=600)
                alpha.execute("sleep 45")
                finding("KUBE2 (d) the agent with static-cnp-path", short(cilium_on("alpha", "sh -c 'cilium-dbg policy get | grep -c clan-outside; cilium-dbg policy get | grep -i -B2 -A6 static | head -n 30; ls -la /var/run/cilium/static-cnp'")[1], 900))
                finding("KUBE2 (d) agent log lines about the static policy", short(kube("-n kube-system logs ds/cilium -c cilium-agent --tail=2000 | grep -i -E 'static|directory' | tail -n 8")[1], 1200))
                open_now("(d) static policy loaded, the API object still there")
                kube("delete ciliumclusterwidenetworkpolicy clan-outside-to-pods")
                alpha.execute("sleep 30")
                open_now("(d) static policy loaded, the API object DELETED")
                kube("label pod hostile-alpha clan.lol/outside=allow")
                opened = seconds_until(mallory, f"nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=90, interval=3)
                finding("KUBE2 (d) control: the labelled pod answers mallory under the static policy alone", f"connected after {opened} s")
                kube("label pod hostile-alpha clan.lol/outside-")
                for node in cluster:
                    node.succeed("rm -f /var/run/cilium/static-cnp/guard.yaml")
                alpha.execute("sleep 30")
                open_now("(d) the static file removed, no API object")
                finding("KUBE2 (d) the API object restored by the apply unit", reapply())
            else:
                finding("KUBE2 (d) static-cnp-path", "the pinned agent has no such flag: not probed")
        except Exception as error:
            finding("KUBE2 probe error (static policy)", error)
        kube("delete svc p4 --ignore-not-found")

