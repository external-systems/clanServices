    with subtest("probe4 KUBE-5: a Service of kube-system, who reaches it, and the fix"):
        pass

        def ns_exec(node, namespace, pod):
            _, ip = kube(f"-n {namespace} get pod {pod} -o jsonpath='{{.status.podIP}}'")
            _, name = sh(node, f"for ns in $(ip netns list | awk '{{print $1}}'); do ip -n $ns -4 -o addr 2>/dev/null | grep -F ' {ip}/' >/dev/null && echo $ns; done; true")
            return name.strip()

        def ns_capture(node, unit, netns, expr):
            node.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
            node.succeed(f"systemd-run --unit={unit} $(command -v ip) netns exec {netns} $(command -v tcpdump) -pUni eth0 -Q in -w /tmp/{unit} '{expr}'")
            node.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)

        try:
            kube("-n kube-system run probe-ks --image=busybox:1.36.1 --restart=Always --labels=app=probe-ks --overrides='{\"spec\":{\"nodeName\":\"beta\",\"tolerations\":[{\"operator\":\"Exists\"}]}}' -- httpd -f -p 8080 -h /tmp")
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system wait --for=condition=Ready pod/probe-ks --timeout=60s", timeout=180)
            code, out = kube_create(svc_obj("probe-ks-np", 8080, {"app": "probe-ks"}, kind="NodePort", namespace="kube-system"))
            ks_port = jsonpath("svc probe-ks-np", "{.spec.ports[0].nodePort}", "kube-system")
            finding("KUBE5 type NodePort in kube-system", f"rc={code} {out[:160]}; NodePort {ks_port}")
            code, out = kube_create(svc_obj("probe-ks-lb", 8081, {"app": "probe-ks"}, namespace="kube-system"))
            finding("KUBE5 type LoadBalancer without ranges in kube-system", f"rc={code} {out[:160]}; stored ranges={jsonpath('svc probe-ks-lb', '{.spec.loadBalancerSourceRanges}', 'kube-system')!r}; addresses {jsonpath('svc probe-ks-lb', '{.status.loadBalancer.ingress[*].ip}', 'kube-system')}")
            alpha.execute("sleep 15")
            ks_ns = ns_exec(beta, "kube-system", "probe-ks")
            ns_capture(beta, "p5cap", ks_ns, "tcp dst port 8080 and tcp[13] = 2")
            results = {}
            for who, machine, source, target, port in [
                ("mallory to the NodePort on alpha", mallory, M4, fabric["alpha"]["ipv4"], ks_port),
                ("mallory to the NodePort on beta", mallory, M4, fabric["beta"]["ipv4"], ks_port),
                ("mallory to alpha's LoadBalancer address :8081", mallory, M4, fabric["alpha"]["ipv4"], 8081),
                ("mallory to beta's LoadBalancer address :8081", mallory, M4, fabric["beta"]["ipv4"], 8081),
                ("the outsider to the NodePort on alpha's underlay address", outsider, outsider_ip, underlay["alpha"], ks_port),
                ("the outsider to the NodePort on beta's underlay address", outsider, outsider_ip, underlay["beta"], ks_port),
            ]:
                code, why = tcp_to(machine, source, target, port)
                results[who] = f"rc={code}"
            finding("KUBE5 who reaches the kube-system Service (backend unlabelled, on beta; kube-system unlabelled)", f"{results}; SYN sources inside the pod: {syn_sources(beta, 'p5cap')}")
            code, why = tcp_to(mallory, M4, fabric["alpha"]["ipv4"], node_port)
            finding("KUBE5 control: mallory to the NodePort of the judged Service web (default ranges) on alpha", f"rc={code} ({why})")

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
            finding("KUBE5 who the admin kubeconfig and a service account are", short(kube("auth whoami -o jsonpath='{.status.userInfo}'")[1] + " ;; " + kube("auth whoami --as=system:serviceaccount:kube-system:cilium-operator -o jsonpath='{.status.userInfo.username}'")[1], 400))
        except Exception as error:
            finding("KUBE5 probe error", error)
        drop_policy("probe-kube-system")
        kube("-n kube-system delete svc probe-ks-np probe-ks-lb --ignore-not-found")
        kube("-n kube-system delete pod probe-ks --wait=false")

    with subtest("probe4 KUBE-9 KUBE-10: every protocol, with the pod really closed"):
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
            ("hop-by-hop", "ip6[6] = 0"),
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
                for kind, expr in V6 if ":" in target else V4:
                    counts[kind] = int(node.succeed(f"tcpdump -nr /tmp/p10cap '{expr}' 2>/dev/null | wc -l").strip())
                everything = int(node.succeed("tcpdump -nr /tmp/p10cap 2>/dev/null | wc -l").strip())
                not_sent = [line for line in sent.splitlines() if line.startswith("NOT sent")]
                connected = [line for line in sent.splitlines() if "CONNECTED" in line]
                finding(f"KUBE10 {label}", f"{everything} packets inside the pod; by kind: { {k: v for k, v in counts.items() if v} }; none of: {[k for k, v in counts.items() if not v]}; not sent: {not_sent}; {connected}")
            except Exception as error:
                finding(f"KUBE10 {label}: probe error", error)

        def really_closed(label):
            quiet = seconds_until(mallory, f"! nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=120, interval=3)
            alpha.execute("sleep 10")
            code4, _ = tcp_to(mallory, M4, alpha_pod4, 8080)
            code6, _ = tcp_to(mallory, M6, alpha_pod6, 8080, "-6")
            finding(f"KUBE10 {label}: the pod on alpha refuses mallory before the volley", f"refused after {quiet} s; 10 s later TCP rc={code4} (IPv4) rc={code6} (IPv6)")

        try:
            kube("label pod hostile-alpha clan.lol/outside-")
            really_closed("pod UNLABELLED")
            for family, source, target in [("IPv4", M4, alpha_pod4), ("IPv6", M6, alpha_pod6)]:
                volley(f"policy guard, pod UNLABELLED and closed, mallory to the pod on alpha ({family}); no flow of the pod exists, so every ICMP error is unrelated", mallory, source, alpha, "hostile-alpha", target)
            # KUBE-9: now the pod opens the UDP flow that the forged errors quote
            pod_capture(alpha, "p9cap", "hostile-alpha", "icmp")
            sh(alpha, f"{in_pod_alpha} sh -c 'echo x | nc -u -p 33333 -w 1 {M4} 9'")
            sh(mallory, f"python3 /etc/probe-send.py {alpha_pod4} {M4} | grep icmp")
            in_the_pod = captured(alpha, "p9cap")
            finding("KUBE9 mallory forges ICMP errors that quote a UDP flow the UNLABELLED pod did open to mallory", f"inside the pod: {len(in_the_pod)} {[line.split('ICMP ')[-1][:50] for line in in_the_pod]}")
            # the pod's own connection to an outside host, and the true ICMP error of one
            outsider.succeed(f"ip route replace {alpha_pod4}/32 via {underlay['alpha']}")
            outsider.execute("systemctl stop p9tcp 2>/dev/null; systemctl reset-failed p9tcp 2>/dev/null; systemd-run --unit=p9tcp $(command -v nc) -lk 4455")
            capture(outsider, "p9out", "eth1", "in", "tcp dst port 4455 or udp dst port 9")
            before = drops(alpha, KUBE_TABLE, OUTSIDE_TO_CLUSTER)
            code, why = sh(alpha, f"{in_pod_alpha} nc -zv -w 3 {outsider_ip} 4455")
            pod_capture(alpha, "p9cap", "hostile-alpha", "icmp")
            capture(alpha, "p9eth", "eth1", "in", f"icmp and src host {outsider_ip}")
            sh(alpha, f"{in_pod_alpha} sh -c 'for i in 1 2 3; do echo x | nc -u -w 1 {outsider_ip} 9; done'")
            on_wire = captured(alpha, "p9eth")
            in_the_pod = captured(alpha, "p9cap")
            seen_by_outsider = captured(outsider, "p9out")
            finding("KUBE9 the UNLABELLED pod on alpha opens TCP to the outsider on the LAN", f"rc={code} ({short(why, 100)}); the sources the outsider saw: {sorted({line.split(' > ')[0].split()[-1].rsplit('.', 1)[0] for line in seen_by_outsider if ' > ' in line})}")
            finding("KUBE9 the UNLABELLED pod sends UDP to a closed port of the outsider", f"true ICMP errors from the outsider on alpha's LAN link: {len(on_wire)} {on_wire[:1]}; inside the pod: {len(in_the_pod)} {in_the_pod[:1]}; alpha's kube table dropped +{drops(alpha, KUBE_TABLE, OUTSIDE_TO_CLUSTER) - before}")
            outsider.execute("systemctl stop p9tcp")

            kube("label pod hostile-alpha clan.lol/outside=allow")
            opened = seconds_until(mallory, f"nc -z -w 3 -s {M4} {alpha_pod4} 8080", limit=120, interval=3)
            alpha.execute("sleep 10")
            finding("KUBE10 control: the pod on alpha, labelled, answers mallory", f"connected after {opened} s")
            for family, source, target in [("IPv4", M4, alpha_pod4), ("IPv6", M6, alpha_pod6)]:
                volley(f"control: pod LABELLED, mallory to the pod on alpha ({family})", mallory, source, alpha, "hostile-alpha", target)

            # the nft guard, IPv6: the outsider on the node LAN (alpha knows the way back)
            outsider.execute(f"ip -6 addr add fd00:66::66/64 dev eth1 nodad; ip -6 route replace {alpha_pod6}/128 via {link_local['alpha']} dev eth1")
            alpha.execute("ip -6 route replace fd00:66::/64 dev eth1")
            before = drops(alpha, KUBE_TABLE, OUTSIDE_TO_CLUSTER)
            volley("nft guard, pod LABELLED, the outsider on the LAN to the pod on alpha (IPv6)", outsider, "fd00:66::66", alpha, "hostile-alpha", alpha_pod6)
            finding("KUBE10 nft guard: what alpha's kube table counted for the IPv6 volley", f"+{drops(alpha, KUBE_TABLE, OUTSIDE_TO_CLUSTER) - before} packets")
            table_off(alpha, KUBE_TABLE)
            opened = seconds_until(outsider, f"nc -6 -z -w 3 -s fd00:66::66 {alpha_pod6} 8080", limit=60, interval=3)
            finding("KUBE10 control: without alpha's kube table, pod labelled, the outsider connects over IPv6", f"after {opened} s")
            volley("control: no kube table, pod LABELLED, the outsider to the pod on alpha (IPv6)", outsider, "fd00:66::66", alpha, "hostile-alpha", alpha_pod6)
            tables_on(alpha)
            kube("label pod hostile-alpha clan.lol/outside-")
            outsider.execute(f"ip -6 addr del fd00:66::66/64 dev eth1; ip route del {alpha_pod4}/32; ip -6 route del {alpha_pod6}/128")
            alpha.execute("ip -6 route del fd00:66::/64 dev eth1")

            # the port matrix and UDP: a listener on a port that is open to members for TCP only
            for unit, kind in [("p10udp4", "UDP4-RECV:6443"), ("p10udp6", "UDP6-RECV:6443,ipv6only=1")]:
                alpha.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}; systemd-run --unit={unit} $(command -v socat) -u {kind} OPEN:/tmp/{unit},creat,append")
            alpha.execute("sleep 2")
            finding("KUBE10 port matrix: the UDP listeners on alpha", short(sh(alpha, "ss -ulnH 'sport = :6443'; systemctl is-active p10udp4 p10udp6")[1], 300))
            sh(mallory, f"echo mallory4 | nc -u -w 1 -s {M4} {fabric['alpha']['ipv4']} 6443; echo mallory6 | nc -6 -u -w 1 -s {M6} {fabric['alpha']['ipv6']} 6443")
            sh(beta, f"echo member4 | nc -u -w 1 -s {fabric['beta']['ipv4']} {fabric['alpha']['ipv4']} 6443; echo member6 | nc -6 -u -w 1 -s {fabric['beta']['ipv6']} {fabric['alpha']['ipv6']} 6443; {in_pod} sh -c 'echo pod4 | nc -u -w 1 {fabric['alpha']['ipv4']} 6443'")
            sh(outsider, f"echo outsider4 | nc -u -w 1 {underlay['alpha']} 6443")
            _, got = sh(alpha, "sleep 1; cat /tmp/p10udp4 /tmp/p10udp6")
            finding("KUBE10 port matrix: UDP datagrams for port 6443 that a listener on alpha received (sent: mallory4, mallory6, member4, member6, pod4, outsider4)", got.split())
            alpha.succeed("nft insert rule inet nixos-fw input-allow udp dport 6443 accept")
            sh(mallory, f"echo control4 | nc -u -w 1 -s {M4} {fabric['alpha']['ipv4']} 6443; echo control6 | nc -6 -u -w 1 -s {M6} {fabric['alpha']['ipv6']} 6443")
            _, got = sh(alpha, "sleep 1; cat /tmp/p10udp4 /tmp/p10udp6")
            finding("KUBE10 control: with an accept rule for UDP 6443 the listener receives (sent: control4, control6)", got.split())
            alpha.execute("systemctl stop p10udp4 p10udp6")
            tables_on(alpha)
        except Exception as error:
            finding("KUBE9/KUBE10 probe error", error)

    with subtest("probe4 KUBE-7: a late member and the Services that exist"):
        pass
        try:
            ranges_before = jsonpath("svc web", "{.spec.loadBalancerSourceRanges}")
            late = "198.51.100.7/32"
            for kind in ["mutatingadmissionpolicy", "validatingadmissionpolicy"]:
                text = alpha.succeed(f"{KUBECTL} get {kind} clan-service-sources -o json")
                obj = json.loads(text.replace("['192.168.77.1/32'", f"['{late}', '192.168.77.1/32'"))
                changed = {"apiVersion": ADMISSION, "kind": obj["kind"], "metadata": {"name": "clan-service-sources"}, "spec": obj["spec"]}
                finding(f"KUBE7 simulate a deploy with one more member: {kind}", kube_apply(changed, "--server-side --force-conflicts --field-manager=clan-bootstrap"))
            acted = seconds_until(alpha, f"{KUBECTL} expose pod web --type=LoadBalancer --port=8085 --name=probe-late --dry-run=server -o jsonpath='{{.spec.loadBalancerSourceRanges}}' | grep -F 198.51.100.7 >/dev/null", limit=90, interval=2)
            finding("KUBE7 a NEW Service gets the new member", f"after {acted} s")
            kube("annotate svc web probe2/touched=1 --overwrite")
            after = jsonpath("svc web", "{.spec.loadBalancerSourceRanges}")
            finding("KUBE7 the EXISTING Service web after the new policies and one UPDATE", f"has the new member: {'198.51.100.7' in after}; ranges unchanged: {ranges_before == after}; {after[:300]}")
            finding("KUBE7 other places that hold member addresses", short(kube("get cnp,ccnp -A -o json | jq -c '[.items[] | {name: .metadata.name, cidrs: [.spec.ingress[]?.fromCIDR[]?]}]'")[1] + " ;; " + kube("-n kube-system get svc clustermesh-apiserver -o jsonpath='{.spec.loadBalancerSourceRanges}'")[1], 700))
        except Exception as error:
            finding("KUBE7 probe error", error)

    with subtest("probe4 KUBE-2: the manifests directory restores a deleted guard, measured again"):
        pass
        try:
            manifests = f"/var/lib/rancher/{DISTRO}/server/manifests"
            ccnp = json.loads(alpha.succeed(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods -o json"))
            rule = {"failurePolicy": "Fail", "matchConstraints": {"resourceRules": SERVICE_RULES}, "validations": [{"expression": "!has(object.metadata.labels) || !('probe-refuse' in object.metadata.labels)", "message": "probe"}]}
            docs = [{"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "probe-guard-copy"}, "spec": ccnp["spec"]}] + policy_pair("probe-guard-vap", rule, NOT_KUBE_SYSTEM)
            blob = base64.b64encode("\n---\n".join(json.dumps(doc) for doc in docs).encode()).decode()
            alpha.succeed(f"mkdir -p {manifests} && echo {blob} | base64 -d > {manifests}/probe-guard.yaml")
            targets = {
                "the CCNP": "ciliumclusterwidenetworkpolicy probe-guard-copy",
                "the admission policy": "validatingadmissionpolicy probe-guard-vap",
                "the admission binding": "validatingadmissionpolicybinding probe-guard-vap",
            }
            every = " && ".join(f"{KUBECTL} get {target}" for target in targets.values())
            finding("KUBE2 (a) the manifest is applied", f"after {seconds_until(alpha, every, limit=120, interval=2)} s")
            for attempt in [1, 2]:
                for what, target in targets.items():
                    alpha.execute("sleep 20")
                    kube(f"delete {target}")
                    back = seconds_until(alpha, f"{KUBECTL} get {target}", limit=120, interval=1)
                    finding(f"KUBE2 (a) round {attempt}: {what} deleted by the admin", f"restored after {back} s (None = not in 120 s)")
            kube("label ciliumclusterwidenetworkpolicy probe-guard-copy probe2=changed")
            kube("patch ciliumclusterwidenetworkpolicy probe-guard-copy --type merge -p '{\"spec\":{\"description\":\"changed by the admin\"}}'")
            reverted = seconds_until(alpha, f"{KUBECTL} get ciliumclusterwidenetworkpolicy probe-guard-copy -o jsonpath='{{.spec.description}}' | grep -v 'changed by the admin' >/dev/null", limit=90, interval=3)
            finding("KUBE2 (a) the CCNP's spec CHANGED by the admin (not deleted)", f"reverted after {reverted} s (None = not in 90 s)")
            finding("KUBE2 (a) the deploy controller's events", short(kube("-n kube-system get events --field-selector involvedObject.name=probe-guard -o custom-columns=T:.lastTimestamp,C:.count,R:.reason --no-headers")[1], 600))
            finding("KUBE2 (a) who runs it", short(kube("-n kube-system get lease -o custom-columns=N:.metadata.name,H:.spec.holderIdentity --no-headers")[1] + " ;; owner refs of the CCNP: " + kube("get ciliumclusterwidenetworkpolicy probe-guard-copy -o jsonpath='{.metadata.ownerReferences}{.metadata.annotations}{.metadata.labels}'")[1], 900))
            alpha.succeed(f"rm -f {manifests}/probe-guard.yaml")
            kube("delete ciliumclusterwidenetworkpolicy probe-guard-copy --ignore-not-found")
            drop_policy("probe-guard-vap")
            kube("-n kube-system delete addon probe-guard --ignore-not-found")
        except Exception as error:
            finding("KUBE2 probe error (manifests directory, again)", error)

