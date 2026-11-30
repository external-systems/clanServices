    with subtest("probe3 KUBE-5 KUBE-3: Traefik under distroDefaults, then admission switched off"):
        pass
        def finding3(key, detail):
            print(f"FINDING {key}: {detail}")

        def sh3(machine, cmd, limit=120):
            try:
                code, out = machine.execute(f"( {cmd} ) 2>&1", timeout=limit)
            except Exception as error:
                return 1, f"probe error: {error}"
            return code, out.strip()

        def short3(text, size=500):
            return " | ".join(line.strip() for line in text.strip().splitlines())[:size]

        def kube3(cmd, limit=120):
            return sh3(alpha, f"{KUBECTL} {cmd}", limit)

        def reach(machine, source, target, port):
            code, out = sh3(machine, f"curl -s -m 4 -o /dev/null -w '%{{http_code}}' --interface {source} http://{target}:{port}/", 20)
            return f"rc={code} http={out[-3:]}"

        try:
            m4 = fabric["mallory"]["ipv4"]
            found = seconds_until(alpha, f"{KUBECTL} -n kube-system get svc traefik", limit=420, interval=5)
            finding3("KUBE5 distroDefaults: the Service traefik exists", f"after {found} s (None = never in 420 s)")
            finding3("KUBE5 distroDefaults: kube-system", short3(kube3("-n kube-system get pods,svc,jobs -o wide --no-headers")[1], 3000))
            finding3("KUBE5 distroDefaults: helm objects", short3(kube3("get helmchart,helmchartconfig,addon -A --no-headers")[1], 1200))
            ready = seconds_until(alpha, f"{KUBECTL} -n kube-system wait --for=condition=Ready pod -l app.kubernetes.io/name=traefik --timeout=5s", limit=420, interval=5)
            finding3("KUBE5 distroDefaults: the Traefik pod is ready", f"after {ready} s; on {short3(kube3('-n kube-system get pod -l app.kubernetes.io/name=traefik -o wide --no-headers')[1], 300)}")
            _, spec = kube3("-n kube-system get svc traefik -o json | jq -c '{type: .spec.type, etp: .spec.externalTrafficPolicy, ranges: .spec.loadBalancerSourceRanges, class: .spec.loadBalancerClass, ports: [.spec.ports[] | {port, nodePort}], ingress: .status.loadBalancer.ingress, annotations: .metadata.annotations, labels: .metadata.labels}'")
            finding3("KUBE5 distroDefaults: the Service traefik", spec[:1200])
            alpha.execute("sleep 20")
            _, ports = kube3("-n kube-system get svc traefik -o jsonpath='{range .spec.ports[*]}{.port}{\" \"}{.nodePort}{\"\\n\"}{end}'")
            wanted = [80] + [int(line.split()[1]) for line in ports.splitlines() if len(line.split()) == 2 and line.split()[0] == "80"]
            results = {}
            for port in wanted:
                for name in ["alpha", "beta"]:
                    results[f"mallory -> {name}'s node address :{port}"] = reach(mallory, m4, fabric[name]["ipv4"], port)
                    results[f"outsider -> {name}'s underlay address :{port}"] = reach(outsider, outsider_ip, underlay[name], port)
                results[f"a member (beta) -> alpha's node address :{port}"] = reach(beta, fabric["beta"]["ipv4"], fabric["alpha"]["ipv4"], port)
            finding3("KUBE5 distroDefaults: who gets an HTTP answer from Traefik (404 = Traefik answered)", results)
            finding3("KUBE5 distroDefaults: other fronts of the stock add-ons", short3(kube3("get svc -A -o json | jq -c '[.items[] | select(.spec.type != \"ClusterIP\") | {ns: .metadata.namespace, name: .metadata.name, type: .spec.type, ranges: .spec.loadBalancerSourceRanges}]'")[1], 900))
            finding3("KUBE5 distroDefaults: host ports of the stock add-ons", short3(kube3("get pods -A -o json | jq -c '[.items[] | {name: .metadata.name, hostNetwork: .spec.hostNetwork, hostPorts: [.spec.containers[].ports[]? | select(.hostPort) | .hostPort]} | select(.hostPorts | length > 0)]'")[1], 900))
        except Exception as error:
            finding3("KUBE5 probe error (traefik)", error)

        try:
            code, out = kube3("expose pod web --type=NodePort --port=8080 --name=probe-off-np --dry-run=server")
            finding3("KUBE3 control: admission on, a NodePort Service in default", f"rc={code} {short3(out, 200)}")
            alpha.succeed("mkdir -p /etc/rancher/k3s/config.yaml.d && printf 'kube-apiserver-arg+:\\n  - disable-admission-plugins=ValidatingAdmissionPolicy,MutatingAdmissionPolicy\\n' > /etc/rancher/k3s/config.yaml.d/99-probe.yaml")
            finding3("KUBE3 the drop-in (what configOverrides.kube-apiserver-arg renders into config.yaml)", short3(sh3(alpha, "cat /etc/rancher/k3s/config.yaml.d/99-probe.yaml; grep -n -A8 kube-apiserver-arg /etc/rancher/k3s/config.yaml")[1], 700))
            code, out = sh3(alpha, "systemctl restart k3s", 600)
            back = seconds_until(alpha, f"{KUBECTL} get --raw /readyz", limit=300, interval=3)
            finding3("KUBE3 k3s restarted with the flag", f"rc={code} {short3(out, 120)}; API ready after {back} s; flag in the log: {short3(sh3(alpha, 'journalctl -b -u k3s --no-pager | grep -o -E -e \"--disable-admission-plugins=[^ ]*\" | tail -n 1')[1], 200)}")
            alpha.execute("sleep 20")
            finding3("KUBE3 the guard objects are still in the API", short3(kube3("get validatingadmissionpolicy,validatingadmissionpolicybinding,mutatingadmissionpolicy,mutatingadmissionpolicybinding -o name")[1], 500))
            code, out = kube3("expose pod web --type=NodePort --port=8080 --name=probe-off-np --dry-run=server")
            finding3("KUBE3 admission plugins off: a NodePort Service in default", f"rc={code} {short3(out, 200)}")
            code, out = kube3("expose pod web --type=LoadBalancer --port=8080 --name=probe-off-lb --dry-run=server -o jsonpath='{.spec.loadBalancerSourceRanges}'")
            finding3("KUBE3 admission plugins off: a LoadBalancer Service without ranges", f"rc={code} stored ranges={out!r}")
            code, out = kube3("expose pod web --port=8080 --name=probe-off-ext --dry-run=server --overrides='{\"spec\":{\"externalIPs\":[\"192.0.2.10\"]}}'")
            finding3("KUBE3 admission plugins off: externalIPs", f"rc={code} {short3(out, 160)}")
            privileged = json.dumps({"spec": {"containers": [{"name": "main", "image": "busybox:1.36.1", "command": ["sleep", "infinity"], "securityContext": {"privileged": True}}]}})
            code, out = kube3(f"run probe-priv --image=busybox:1.36.1 --dry-run=server --overrides='{privileged}'")
            finding3("KUBE3 admission plugins off: Pod Security (another plugin) still refuses a privileged pod", f"rc={code} {short3(out, 200)}")
            finding3("KUBE3 what notices: units", short3(sh3(alpha, "systemctl --failed --no-legend; systemctl show -p ActiveState,Result k3s-k3s-bootstrap-apply")[1], 400))
        except Exception as error:
            finding3("KUBE3 probe error", error)

