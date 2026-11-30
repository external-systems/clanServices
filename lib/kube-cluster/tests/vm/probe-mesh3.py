    with subtest("probe B4: ClusterMesh under CIS, the mesh fix (BPF ip-masq-agent)"):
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

        def until(machine, cmd, limit=120, interval=5):
            began = probe_time.time()
            while probe_time.time() - began < limit:
                if sh(machine, cmd, 60)[0] == 0:
                    return round(probe_time.time() - began, 1)
                probe_time.sleep(interval)
            return None

        KV = "kubectl -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg status"
        READY = KV + " | grep '1/1 remote clusters ready' >/dev/null"

        def kvstore(label):
            for machine in [alpha, gamma]:
                finding(f"B4 [{label}] kvstoremesh on {machine.name}", short(sh(machine, KV)[1], 420))
                finding(f"B4 [{label}] cilium clustermesh status on {machine.name}", short(sh(machine, "timeout 60 cilium clustermesh status | grep -E 'KVStoreMesh|connected|Errors'", 90)[1], 400))

        def drops(label):
            for machine in [alpha, gamma]:
                pod = sh(machine, f"kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={machine.name} -o name")[1].splitlines()[0]
                _, out = sh(machine, f"timeout 30 kubectl -n kube-system exec {pod} -c cilium-agent -- cilium-dbg monitor --type drop | grep -E ':2379' | sed -E 's/^.*xx drop/drop/' | cut -c1-200 | sort | uniq -c | sort -rn | head -n 4", 60)
                finding(f"B4 [{label}] 30 s of drops for :2379 on {machine.name}", short(out, 900))

        try:
            finding("B4 profile", short(sh(alpha, "grep -h -E '^profile' /etc/rancher/rke2/config.yaml* 2>/dev/null; ls /etc/rancher/rke2/")[1], 200))
            kvstore("as booted under CIS")
            drops("as booted")
            for machine in [alpha, gamma]:
                finding(f"B4 route to the peer VIP from {machine.name}", sh(machine, "ip route get 172.16.2.79; ip route get 172.16.1.79")[1].replace("\n", " | "))

            # fix 3: Cilium's BPF ip-masq-agent; pods keep their pod address to pod and fabric ranges
            masq = "nonMasqueradeCIDRs:\\n- 10.0.0.0/8\\n- 172.16.0.0/12\\nmasqLinkLocal: false\\n"
            for machine in [alpha, gamma]:
                code, out = sh(machine, "kubectl -n kube-system create configmap ip-masq-agent --from-literal=config=\"$(printf '" + masq + "')\" --dry-run=client -o yaml | kubectl apply -f - && kubectl -n kube-system patch configmap cilium-config --type merge -p '{\"data\":{\"enable-ip-masq-agent\":\"true\"}}' && kubectl -n kube-system patch daemonset cilium --type json -p '[{\"op\":\"add\",\"path\":\"/spec/template/spec/volumes/-\",\"value\":{\"name\":\"ip-masq-agent\",\"configMap\":{\"name\":\"ip-masq-agent\",\"optional\":true,\"items\":[{\"key\":\"config\",\"path\":\"ip-masq-agent\"}]}}},{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/volumeMounts/-\",\"value\":{\"name\":\"ip-masq-agent\",\"mountPath\":\"/etc/config\",\"readOnly\":true}}]' && kubectl -n kube-system get daemonset cilium -o jsonpath='{.spec.template.spec.containers[0].name}' && kubectl -n kube-system rollout status daemonset/cilium --timeout=300s && kubectl -n kube-system rollout restart deploy/clustermesh-apiserver", 400)
                finding(f"B4 fix 3 applied on {machine.name}", f"rc={code} {short(out, 400)}")
            for machine in [alpha, gamma]:
                finding(f"B4 fix 3: agents on {machine.name}", short(sh(machine, "kubectl -n kube-system get pods -l k8s-app=cilium -o wide --no-headers | awk '{print $1, $2, $3, $4}'")[1], 300))
                finding(f"B4 fix 3: KVStoreMesh on {machine.name} connects", f"after {until(machine, READY, limit=300)} s (None = not in 300 s)")
            kvstore("fix 3")
            # the identity rule: admit the peer cluster's clustermesh-apiserver pods by identity
            PEER = {"alpha": "rke2-b", "gamma": "rke2-a"}
            for machine in [alpha, gamma]:
                rule = {"fromEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "clustermesh-apiserver", "io.cilium.k8s.policy.cluster": PEER[machine.name]}}], "toPorts": [{"ports": [{"port": "2379", "protocol": "TCP"}]}]}
                patch = json.dumps([{"op": "add", "path": "/spec/ingress/-", "value": rule}])
                finding(f"B4 fix 3 + identity rule on {machine.name}", short(sh(machine, f"kubectl -n kube-system get cnp -o name; kubectl -n kube-system patch cnp clan-clustermesh-apiserver --type json -p '{patch}'")[1], 300))
            for machine in [alpha, gamma]:
                finding(f"B4 fix 3 + identity: KVStoreMesh on {machine.name} ready", f"after {until(machine, READY, limit=300)} s")
            held = {}
            for machine in [alpha, gamma]:
                held[machine.name] = 0
            for _ in range(18):
                for machine in [alpha, gamma]:
                    held[machine.name] += 1 if sh(machine, READY)[0] == 0 else 0
                probe_time.sleep(10)
            finding("B4 fix 3 + identity: ready in N of 18 checks over 3 min", held)
            kvstore("fix 3 + identity, after 3 min")
            drops("fix 3 + identity")
            finding("B4 fix 3: ip-masq-agent state on alpha", short(sh(alpha, "kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf ipmasq list")[1], 400))
            # pod egress to a non-fabric host keeps being masqueraded (the router's underlay address)
            finding("B4 fix 3: pod egress to the upstream router (must still masquerade)", short(sh(alpha, "kubectl run b4egress --image=busybox:1.36.1 --image-pull-policy=Never --restart=Never --rm -i --command -- sh -c 'ping -c 2 -W 2 192.168.1.5' 2>&1 | tail -n 2", 120)[1], 300))

            if sh(alpha, READY)[0] != 0 or sh(gamma, READY)[0] != 0:
                # fix A: admit the fabric link range on both mesh Services
                for machine in [alpha, gamma]:
                    patch = json.dumps([{"op": "add", "path": "/spec/loadBalancerSourceRanges/-", "value": "198.19.0.0/16"}])
                    finding(f"B4 fix A applied on {machine.name}", short(sh(machine, f"kubectl -n kube-system patch svc clustermesh-apiserver --type json -p '{patch}'")[1], 200))
                for machine in [alpha, gamma]:
                    finding(f"B4 fix A: KVStoreMesh on {machine.name} connects", f"after {until(machine, READY, limit=240)} s")
                kvstore("fix A")
        except Exception as error:
            finding("B4 probe error", str(error)[:900])
