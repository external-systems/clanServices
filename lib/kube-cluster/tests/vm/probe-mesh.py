    with subtest("probe2 KUBE-6: ClusterMesh under the CIS profile, KVStoreMesh and the peers' policy"):
        pass
        import time as probe_time

        def finding(key, detail):
            print(f"FINDING {key}: {detail}")

        def sh(machine, cmd, limit=120):
            try:
                code, out = machine.execute(f"( {cmd} ) 2>&1", timeout=limit)
            except Exception as error:
                return 1, f"probe error: {error}"
            return code, out.strip()

        def short(text, size=500):
            return " | ".join(line.strip() for line in text.strip().splitlines())[:size]

        def until(machine, cmd, limit=120, interval=3):
            began = probe_time.time()
            while probe_time.time() - began < limit:
                code, _ = sh(machine, cmd, 60)
                if code == 0:
                    return round(probe_time.time() - began, 1)
                probe_time.sleep(interval)
            return None

        def cilium_pod(machine, node_name):
            return sh(machine, f"kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node_name} -o name")[1].splitlines()[0]

        def kvstore(label):
            for machine in [alpha, gamma]:
                _, out = sh(machine, "kubectl -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg status")
                finding(f"KUBE6 {label}: kvstoremesh status on {machine.name}", short(out, 420))

        PEER = {"alpha": ("rke2-b", gamma), "gamma": ("rke2-a", alpha)}
        try:
            kvstore("as booted under CIS")
            for machine in [alpha, gamma]:
                _, out = sh(machine, "kubectl -n kube-system logs deploy/clustermesh-apiserver -c kvstoremesh --tail=400 | grep -i -E 'error|timeout|deadline|refused|unreachable' | tail -n 3 | cut -c1-330")
                finding(f"KUBE6 kvstoremesh log on {machine.name}", short(out, 900))
                _, out = sh(machine, "kubectl -n kube-system get pod -l k8s-app=clustermesh-apiserver -o custom-columns=N:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName --no-headers; kubectl -n kube-system get configmap cilium-config -o json | jq -c '.data | with_entries(select(.key | test(\"kvstoremesh|clustermesh|policy-default-local\")))'")
                finding(f"KUBE6 the ClusterMesh API pods and config on {machine.name}", short(out, 700))
                _, out = sh(machine, f"kubectl -n kube-system exec {cilium_pod(machine, machine.name)} -c cilium-agent -- cilium-dbg troubleshoot clustermesh | grep -i -E 'endpoint|dial|✅|❌|error' | head -n 12")
                finding(f"KUBE6 what the agent on {machine.name} dials", short(out, 900))
            # the peer's side: what its agents drop while this side's KVStoreMesh retries
            a_pods = sh(alpha, "kubectl -n kube-system get pod -l k8s-app=clustermesh-apiserver -o jsonpath='{.items[*].status.podIP}'")[1].split()
            for node, name in [(gamma, "gamma"), (delta, "delta")]:
                _, out = sh(gamma, f"timeout 45 kubectl -n kube-system exec {cilium_pod(gamma, name)} -c cilium-agent -- cilium-dbg monitor --type drop --type policy-verdict | grep -E ':2379' | sed -E 's/^.*(Policy verdict|xx drop)/\\1/' | cut -c1-230 | sort | uniq -c | sort -rn | head -n 6", 90)
                finding(f"KUBE6 45 s of drops and verdicts for port 2379 on {name} (cluster b); cluster a's ClusterMesh API pods are {a_pods}", short(out, 1400))
            for ip in a_pods:
                _, out = sh(gamma, f"kubectl -n kube-system exec {cilium_pod(gamma, 'gamma')} -c cilium-agent -- cilium-dbg bpf ipcache get {ip}")
                finding(f"KUBE6 the identity gamma holds for cluster a's ClusterMesh API pod {ip}", short(out, 200))
                ident = out.split("identity=")[1].split()[0] if "identity=" in out else ""
                if ident:
                    _, out = sh(gamma, f"kubectl -n kube-system exec {cilium_pod(gamma, 'gamma')} -c cilium-agent -- cilium-dbg identity get {ident} | tr -s ' \\n' ' '")
                    finding(f"KUBE6 the labels of identity {ident}", out[:600])
            # control and attribution: the same dial from a node (host network) and from a pod outside kube-system
            for machine, target in [(alpha, "172.16.2.79"), (gamma, "172.16.1.79")]:
                code, out = sh(machine, f"nc -zv -w 4 {target} 2379")
                finding(f"KUBE6 control: the node {machine.name} dials the peer's ClusterMesh address {target}:2379", f"rc={code} {short(out, 100)}")
                code, out = sh(machine, f"kubectl -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- /usr/bin/clustermesh-apiserver version; kubectl -n kube-system debug -q --image=busybox:1.36.1 --image-pull-policy=Never $(kubectl -n kube-system get pod -l k8s-app=clustermesh-apiserver -o name | head -n 1) --target=kvstoremesh --attach -- nc -zv -w 4 {target} 2379", 90)
                finding(f"KUBE6 a container in {machine.name}'s ClusterMesh API pod dials {target}:2379", f"rc={code} {short(out, 300)}")

            # the fix: admit the peers' ClusterMesh API pods by identity, not by CIDR
            for machine in [alpha, gamma]:
                peer = PEER[machine.name][0]
                rule = {"fromEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "clustermesh-apiserver", "io.cilium.k8s.policy.cluster": peer}}], "toPorts": [{"ports": [{"port": "2379", "protocol": "TCP"}]}]}
                patch = json.dumps([{"op": "add", "path": "/spec/ingress/-", "value": rule}])
                code, out = sh(machine, f"kubectl -n kube-system patch cnp clan-clustermesh-apiserver --type json -p '{patch}'")
                finding(f"KUBE6 fix: {machine.name} admits the pods k8s-app=clustermesh-apiserver of cluster {peer} by identity", f"rc={code} {short(out, 160)}")
            for machine in [alpha, gamma]:
                ready = until(machine, "kubectl -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg status | grep '1/1 remote clusters ready' >/dev/null", limit=240, interval=5)
                finding(f"KUBE6 fix: KVStoreMesh on {machine.name} connects", f"after {ready} s (None = not in 240 s)")
            kvstore("with the identity rule")
            for machine in [alpha, gamma]:
                _, out = sh(machine, "timeout 60 cilium clustermesh status | grep -E 'KVStoreMesh|connected|Errors'")
                finding(f"KUBE6 fix: cilium clustermesh status on {machine.name}", short(out, 500))

            # pods across the clusters: a namespace without the profile's policy, and default
            for machine, side in [(alpha, "a"), (gamma, "b")]:
                sh(machine, "kubectl create namespace mesh-open")
                for namespace in ["mesh-open", "default"]:
                    sh(machine, f"kubectl -n {namespace} run probe-{side} --image=busybox:1.36.1 --restart=Never --command -- sleep 3600")
            ips = {}
            for machine, side in [(alpha, "a"), (gamma, "b")]:
                for namespace in ["mesh-open", "default"]:
                    until(machine, f"kubectl -n {namespace} get pod probe-{side} -o jsonpath='{{.status.phase}}' | grep Running >/dev/null", limit=180)
                    ips[(side, namespace)] = sh(machine, f"kubectl -n {namespace} get pod probe-{side} -o jsonpath='{{.status.podIP}}'")[1]
            probe_time.sleep(20)
            results = {}
            for src_machine, src, dst in [(alpha, "a", "b"), (gamma, "b", "a")]:
                for src_ns in ["mesh-open", "default"]:
                    for dst_ns in ["mesh-open", "default"]:
                        code, _ = sh(src_machine, f"kubectl -n {src_ns} exec probe-{src} -- ping -c 2 -W 2 {ips[(dst, dst_ns)]}", 60)
                        results[f"{src}/{src_ns} -> {dst}/{dst_ns}"] = f"rc={code}"
            finding("KUBE6 cross-cluster pings (the profile puts default-network-policy into default, not into mesh-open)", results)
            same = {}
            for src_ns, dst_ns in [("mesh-open", "default"), ("default", "mesh-open"), ("default", "default")]:
                code, _ = sh(alpha, f"kubectl -n {src_ns} exec probe-a -- ping -c 2 -W 2 {ips[('a', dst_ns)]}", 60)
                same[f"a/{src_ns} -> a/{dst_ns}"] = f"rc={code}"
            finding("KUBE6 control: the same pings inside cluster a", same)
            finding("KUBE6 the profile's default-network-policy of default", short(sh(alpha, "kubectl -n default get networkpolicy default-network-policy -o json | jq -c .spec")[1], 400))
        except Exception as error:
            finding("KUBE6 probe error", error)

