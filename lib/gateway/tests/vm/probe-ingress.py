    # ---------------- probes of run F (2026-11-30): public ingress, UC1 ----------------
    def finding(key, detail):
        print(f"FINDING {key}: {detail}")

    def sh(machine, cmd, limit=1500):
        code, out = machine.execute(f"( {cmd} ) 2>&1")
        return f"rc={code} {out.strip()[:limit]}"

    def tried(key, fn):
        try:
            return fn()
        except Exception as error:
            finding(key, f"probe error: {str(error)[:900]}")
            return None

    def apply(obj):
        return sh(alpha, f"echo '{json.dumps(obj)}' | {K} kubectl apply -f -")

    CLIENT6 = "2001:db8:1::66"
    PUBLIC6_VIP = "2001:db8:b::50"
    FLOAT6_VIP = "fd20:db8:1::150"

    # the public workload: one pod per node, labelled for outside traffic (H21), serving its node name
    ds = {
        "apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "pub", "namespace": "default"},
        "spec": {"selector": {"matchLabels": {"app": "pub"}}, "template": {
            "metadata": {"labels": {"app": "pub", "clan.lol/outside": "allow"}},
            "spec": {"tolerations": [{"operator": "Exists"}], "containers": [{
                "name": "web", "image": "busybox:1.36.1", "imagePullPolicy": "Never",
                "env": [{"name": "NODE", "valueFrom": {"fieldRef": {"fieldPath": "spec.nodeName"}}}, {"name": "CGI", "value": "#!/bin/sh\necho Content-Type: text/plain\necho\necho $REMOTE_ADDR"}],
                "command": ["sh", "-c", "mkdir -p /w/cgi-bin && echo $NODE > /w/index.html && echo \"$CGI\" > /w/cgi-bin/ip && chmod +x /w/cgi-bin/ip && exec httpd -f -p 8080 -h /w"]}]}}},
    }

    def svc(name, pool, vip):
        return {
            "apiVersion": "v1", "kind": "Service",
            "metadata": {"name": name, "namespace": "default", "labels": {"clan.lol/pool": pool}, "annotations": {"lbipam.cilium.io/ips": vip}},
            "spec": {"type": "LoadBalancer", "loadBalancerClass": "io.cilium/bgp-control-plane", "externalTrafficPolicy": "Local",
                     "ipFamilies": ["IPv6"], "ipFamilyPolicy": "SingleStack", "selector": {"app": "pub"},
                     "ports": [{"port": 80, "targetPort": 8080}]},
        }

    finding("F setup namespace any-source", sh(alpha, f"{K} kubectl label --overwrite namespace default clan.lol/service-sources=any"))
    finding("F setup DaemonSet", apply(ds))
    tried("F setup ds ready", lambda: alpha.wait_until_succeeds(f"{K} kubectl rollout status daemonset/pub --timeout=60s", timeout=300))
    finding("F setup Service public6 (node-bgp, beta's routed /64)", apply(svc("public6", "public6", PUBLIC6_VIP)))
    finding("F setup Service float6 (floating pool)", apply(svc("float6", "floaty", FLOAT6_VIP)))
    alpha.execute("sleep 10")
    finding("F setup Services", sh(alpha, f"{K} kubectl get svc public6 float6 -o wide | tr -s ' ' | tr '\\n' ';'"))

    def from_client(vip, port=80):
        code, out = client6.execute(f"curl -6 -sg --max-time 5 http://[{vip}]:{port}/")
        return f"rc={code} {out.strip()[:60]}"

    def source_seen(node, vip):
        node.execute("systemctl stop fsrc 2>/dev/null; systemctl reset-failed fsrc 2>/dev/null; rm -f /tmp/fsrc")
        node.succeed("systemd-run --unit=fsrc $(command -v tcpdump) -pUni any -w /tmp/fsrc 'ip6 and tcp dst port 8080'")
        node.execute("sleep 2")
        reply = from_client(vip)
        node.execute("sleep 1; systemctl stop fsrc")
        srcs = sorted({line.split()[2].rsplit(".", 1)[0] for line in node.succeed("tcpdump -nr /tmp/fsrc 2>/dev/null || true").splitlines() if len(line.split()) > 2})
        return reply, srcs

    import time

    def cap(machine, unit, iface, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)

    def capread(machine, unit, n=12):
        machine.execute(f"sleep 1; systemctl stop {unit}")
        return sh(machine, f"tcpdump -enr /tmp/{unit} 2>/dev/null | head -n {n} | cut -c1-200", 2500)

    def agent_on(node, cmd, limit=1500):
        pod = alpha.succeed(f"{K} kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o name").strip()
        return sh(alpha, f"{K} kubectl -n kube-system exec {pod} -c cilium-agent -- {cmd}", limit)

    def first_move(tag, vip):
        finding(f"P18 [{tag}] Service", apply(svc(f"fl-{vip.split(':')[-1]}", "floaty", vip)))
        alpha.execute("sleep 12")
        finding(f"P18 [{tag}] alpha lb map before the move", agent_on("alpha", f"cilium-dbg bpf lb list | grep -F '[{vip}]:80' | head -n 4"))
        finding(f"P18 [{tag}] alpha route and neighbour state for the VIP", sh(alpha, f"ip -6 route get {vip}; ip -6 addr show | grep -F {vip} || echo 'VIP not a local address'"))
        cap(alpha, "p18e", "eth1", f"ip6 and host {vip}")
        cap(alpha, "p18r", "any", "(ip6 and ip6[6] == 6 and ip6[53] & 4 != 0) or (icmp6 and ip6[40] == 1)")
        client6.succeed(f"ip -6 route replace {vip}/128 via 2001:db8:1::1")
        t0 = time.time()
        tries = []
        first_ok = None
        for _ in range(15):
            code = client6.execute(f"curl -6 -sg -o /dev/null --max-time 3 http://[{vip}]/")[0]
            tries.append(code)
            if code == 0 and first_ok is None:
                first_ok = round(time.time() - t0, 1)
                break
            time.sleep(1)
        finding(f"P18 [{tag}] first move to alpha: curl rc per try (0 ok, 7 refused, 28 timeout)", f"{tries}; first answer after {first_ok} s")
        finding(f"P18 [{tag}] on alpha's eth1", capread(alpha, "p18e"))
        finding(f"P18 [{tag}] RSTs seen on alpha", capread(alpha, "p18r"))
        finding(f"P18 [{tag}] alpha lb map after", agent_on("alpha", f"cilium-dbg bpf lb list | grep -F '[{vip}]:80' | head -n 4"))
        finding(f"P18 [{tag}] alpha conntrack for the VIP", agent_on("alpha", f"cilium-dbg bpf ct list global | grep -F '{vip}' | head -n 4"))
        finding(f"P18 [{tag}] move to beta and back", f"beta {from_client(vip) if not client6.succeed(f'ip -6 route replace {vip}/128 via 2001:db8:1::2') else from_client(vip)}; alpha {(client6.succeed(f'ip -6 route replace {vip}/128 via 2001:db8:1::1'), from_client(vip))[1]}")

    with subtest("probe P18: a floating VIP's first move to alpha: what refuses it, and the fix"):
        finding("P18 alpha devices", agent_on("alpha", "cilium-dbg status --verbose | grep -E 'Devices|KubeProxyReplacement' | head -n 3"))
        finding("P18 DaemonSet ready", sh(alpha, f"{K} kubectl rollout status daemonset/pub --timeout=120s"))
        first_move("fresh VIP, today (eth1 is no Cilium device on alpha)", "fd20:db8:1::151")
        first_move("second fresh VIP, today (repeat)", "fd20:db8:1::152")
        devices = alpha.succeed(f"{K} kubectl -n kube-system get configmap cilium-config -o jsonpath='{{.data.devices}}'").strip()
        finding("P18 fix: devices + eth1", sh(alpha, f"{K} kubectl -n kube-system patch configmap cilium-config --type merge -p '{{\"data\":{{\"devices\":\"{devices} eth1\"}}}}' && {K} kubectl -n kube-system rollout restart daemonset/cilium && {K} kubectl -n kube-system rollout status daemonset/cilium --timeout=300s", 800))
        alpha.execute("sleep 30")
        finding("P18 alpha devices after", agent_on("alpha", "cilium-dbg status --verbose | grep -E 'Devices' | head -n 2"))
        first_move("fresh VIP, eth1 a Cilium device on alpha", "fd20:db8:1::153")
        first_move("second fresh VIP, eth1 a device (repeat)", "fd20:db8:1::154")
        finding("P18 control: the public VIP on beta still answers", from_client(PUBLIC6_VIP))
