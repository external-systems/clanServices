    with subtest("probe B4: ClusterMesh under CIS, the mesh fix (masquerade to the route's source)"):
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

            # fix 2: masquerade with the route's source (the loopback, already in the ranges)
            for machine in [alpha, gamma]:
                code, out = sh(machine, "kubectl -n kube-system patch configmap cilium-config --type merge -p '{\"data\":{\"enable-masquerade-to-route-source\":\"true\"}}' && kubectl -n kube-system rollout restart daemonset/cilium && kubectl -n kube-system rollout status daemonset/cilium --timeout=300s && kubectl -n kube-system rollout restart deploy/clustermesh-apiserver", 400)
                finding(f"B4 fix 2 applied on {machine.name}", f"rc={code} {short(out, 300)}")
            for machine in [alpha, gamma]:
                finding(f"B4 fix 2: KVStoreMesh on {machine.name} connects", f"after {until(machine, READY, limit=300)} s (None = not in 300 s)")
            kvstore("fix 2")
            drops("fix 2")
            # what a pod's flow to the peer looks like now: the peer's node sees which source?
            for machine, peer, target in [(alpha, gamma, "172.16.2.79")]:
                sh(peer, "rm -f /tmp/b4cap; systemd-run --unit=b4cap $(command -v tcpdump) -pni any -c 20 -w /tmp/b4cap 'tcp port 2379 and tcp[tcpflags] & tcp-syn != 0'")
                sh(machine, f"kubectl -n kube-system rollout restart deploy/clustermesh-apiserver; sleep 40")
                sh(peer, "systemctl stop b4cap")
                finding("B4 fix 2: SYN sources to :2379 on gamma", short(sh(peer, "tcpdump -nr /tmp/b4cap 2>/dev/null | awk '{print $3}' | sort | uniq -c")[1], 400))
            # masquerade of ordinary pod egress to a non-cluster host: the source after fix 2
            finding("B4 fix 2: masquerade source of a pod to the peer's node", short(sh(alpha, "kubectl run b4egress --image=busybox:1.36.1 --image-pull-policy=Never --restart=Never --rm -i --command -- sh -c 'nc -zv -w 3 172.16.2.79 2379' 2>&1 | tail -n 2", 120)[1], 300))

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
