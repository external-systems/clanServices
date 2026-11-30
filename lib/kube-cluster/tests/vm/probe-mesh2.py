    with subtest("probe5 KVStoreMesh without CIS: who the peer's front sees, and the fix"):
        pass
        import time as probe5_time

        def finding5(key, detail):
            print(f"FINDING {key}: {detail}")

        def sh5(machine, cmd, limit=120):
            try:
                code, out = machine.execute(f"( {cmd} ) 2>&1", timeout=limit)
            except Exception as error:
                return 1, f"probe error: {error}"
            return code, " | ".join(line.strip() for line in out.strip().splitlines())

        def kv(machine):
            return sh5(machine, "kubectl -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg status")[1][:330]

        def cilium5(machine, node_name):
            return sh5(machine, f"kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node_name} -o name")[1].split(" | ")[0]

        try:
            probe5_time.sleep(45)
            for machine in [alpha, gamma]:
                finding5(f"MESH kvstoremesh status on {machine.name}, as booted (no CIS profile)", kv(machine))
                finding5(f"MESH cilium clustermesh status on {machine.name}", sh5(machine, "timeout 60 cilium clustermesh status | grep -E 'KVStoreMesh|connected'")[1][:400])
                finding5(f"MESH the ClusterMesh API Service on {machine.name}", sh5(machine, "kubectl -n kube-system get svc clustermesh-apiserver -o json | jq -c '{ranges: .spec.loadBalancerSourceRanges, etp: .spec.externalTrafficPolicy, ip: .status.loadBalancer.ingress}'; kubectl -n kube-system get pod -l k8s-app=clustermesh-apiserver -o custom-columns=IP:.status.podIP,NODE:.spec.nodeName --no-headers")[1][:500])
                finding5(f"MESH masquerade config on {machine.name}", sh5(machine, "kubectl -n kube-system get configmap cilium-config -o json | jq -c '.data | with_entries(select(.key | test(\"masq|native-routing|devices\")))'")[1][:500])
            for name in ["gamma", "delta"]:
                _, out = sh5(gamma, f"timeout 40 kubectl -n kube-system exec {cilium5(gamma, name)} -c cilium-agent -- cilium-dbg monitor --type drop | grep -E ':2379' | sed -E 's/^.*xx drop/drop/; s/:[0-9]+ -> / -> /' | sort | uniq -c | sort -rn | head -n 5", 90)
                finding5(f"MESH 40 s of drops for port 2379 on {name} (cluster b)", out[:900])
            for node in [alpha, beta]:
                finding5(f"MESH addresses of {node.name} (cluster a)", sh5(node, "ip -4 -br addr | grep -v -E '^(lxc|cilium)' | tr -s ' '")[1][:600])
                finding5(f"MESH route of {node.name} to the peer's ClusterMesh address", sh5(node, "ip route get 172.16.2.79")[1][:200])
            # fix A: the peer admits the fabric's link range too
            before = {machine.name: sh5(machine, "kubectl -n kube-system get svc clustermesh-apiserver -o jsonpath='{.spec.loadBalancerSourceRanges}'")[1] for machine in [alpha, gamma]}
            for machine in [alpha, gamma]:
                ranges = json.loads(before[machine.name]) + ["198.19.0.0/16"]
                patch = json.dumps({"spec": {"loadBalancerSourceRanges": ranges}})
                finding5(f"MESH fix A: {machine.name}'s Service also admits 198.19.0.0/16 (the fabric's link addresses)", sh5(machine, f"kubectl -n kube-system patch svc clustermesh-apiserver -p '{patch}'")[1][:160])
            began = probe5_time.time()
            ready = None
            while probe5_time.time() - began < 180:
                if "1/1 remote clusters ready" in kv(alpha) and "1/1 remote clusters ready" in kv(gamma):
                    ready = round(probe5_time.time() - began, 1)
                    break
                probe5_time.sleep(5)
            finding5("MESH fix A: KVStoreMesh connects on both sides", f"after {ready} s (None = not in 180 s)")
            for machine in [alpha, gamma]:
                finding5(f"MESH fix A: kvstoremesh status on {machine.name}", kv(machine))
        except Exception as error:
            finding5("MESH probe error", error)

