    # ---------------- probes of run G (2026-11-30): client leaves ----------------
    def gfinding(key, detail):
        print(f"FINDING {key}: {detail}")

    def gsh(machine, cmd, limit=1500):
        code, out = machine.execute(f"( {cmd} ) 2>&1")
        return f"rc={code} {out.strip()[:limit]}"

    def greach(machine, cmd):
        return machine.execute(cmd)[0] == 0

    LEAVES = {"member": xmember, "client": xclient, "admin": xadmin}

    with subtest("probe M setup: leaves up; admission of the client source class"):
        for m in [xmember, xclient, xadmin]:
            m.wait_for_unit("multi-user.target", timeout=300)
        for name, m in LEAVES.items():
            m.wait_until_succeeds("vtysh -c 'show bgp summary json' | jq -e '[.. | objects | select(has(\"state\")) | .state] | length > 0 and all(. == \"Established\")' >/dev/null", timeout=300)

        def svc(name, ranges, vip):
            return {
                "apiVersion": "v1", "kind": "Service",
                "metadata": {"name": name, "namespace": "default", "labels": {"clan.lol/pool": "k3s-fabric"}, "annotations": {"lbipam.cilium.io/ips": vip}},
                "spec": {"type": "LoadBalancer", "loadBalancerClass": "io.cilium/bgp-control-plane", "externalTrafficPolicy": "Local",
                         "selector": {"app": "httpbin"}, "ports": [{"port": 80, "targetPort": 8080}],
                         "loadBalancerSourceRanges": ranges},
            }

        def apply(obj):
            alpha.succeed(f"cat > /tmp/{obj['metadata']['name']}.json <<'EOF'\n{json.dumps(obj)}\nEOF")
            return gsh(alpha, f"kubectl apply -f /tmp/{obj['metadata']['name']}.json")

        gfinding("M admission: client + admin leaf /32s (must be accepted)", apply(svc("m-private", ["192.168.77.22/32", "192.168.77.23/32"], "172.16.1.90")))
        gfinding("M admission: the member leaf /32 (must be refused: member is no source class)", apply(svc("m-member", ["192.168.77.21/32"], "172.16.1.91")))
        gfinding("M admission: the whole leaf range /24 (must be refused)", apply(svc("m-wide", ["192.168.77.0/24"], "172.16.1.92")))
        gfinding("M admission: the rendered allowed set", gsh(alpha, "kubectl get validatingadmissionpolicy clan-service-sources -o json | jq -c '.spec.variables // .spec' | head -c 1200"))
        gvip = None
        for _ in range(30):
            gvip = alpha.execute("kubectl get svc m-private -o jsonpath='{.status.loadBalancer.ingress[0].ip}'")[1].strip() or None
            if gvip:
                break
            time.sleep(3)
        gpod_name = pod_on("beta", "app=httpbin")
        gpod = pod_ips(gpod_name)[0]
        gcip = alpha.succeed("kubectl get svc httpbin-cluster -o jsonpath='{.spec.clusterIP}'").strip()
        xmember.succeed("nft insert rule inet nixos-fw input-allow tcp dport 9091 accept 2>/dev/null || true; systemd-run --unit=push $(command -v nc) -lk 9091")
        gfinding("M setup targets", f"private VIP {gvip}; pod on beta {gpod}; ClusterIP {gcip}")
        time.sleep(20)

    with subtest("probe M21: routes and reach per access level with the prototype"):
        for level, m in LEAVES.items():
            routes = m.succeed("ip -4 route show proto bgp | cut -d' ' -f1 | sort | tr '\\n' ' '").strip()
            routes6 = m.succeed("ip -6 route show proto bgp | cut -d' ' -f1 | sort | tr '\\n' ' '").strip()
            res = {
                "routes v4 (bgp)": routes,
                "routes v6 (bgp)": routes6,
                "node loopback alpha": greach(m, "ping -c 2 -W 2 192.168.77.1"),
                "private LB VIP (http)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gvip}/get") if gvip else None,
                "pod on beta (http)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"),
                "ClusterIP (http)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gcip}/get"),
                "node API 6443 on alpha's loopback": greach(m, "nc -z -w 3 192.168.77.1 6443"),
            }
            gfinding(f"M21 [{level}]", res)
        m = LEAVES["member"]
        spine_link = m.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
        if gvip:
            m.execute(f"ip route replace {gvip}/32 dev {spine_link}")
            gfinding("M21 [member] private VIP with a forced route (must fail)", greach(m, f"curl -s -o /dev/null --max-time 5 http://{gvip}/get"))
            gfinding("M21 [member] its WireGuard allowed-ips", gsh(m, f"wg show {spine_link} allowed-ips"))
            m.execute(f"ip route del {gvip}/32 dev {spine_link}")
        gfinding("M21 VIP route on client v6 (fabric pool v6 block)", gsh(xclient, "ip -6 route show proto bgp"))

    def leaf_open(leaf, src):
        out = []
        for l in leaf.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u").split():
            if leaf.execute(f"wg show {l} peers")[0] != 0:
                continue
            for peer in leaf.succeed(f"wg show {l} peers").split():
                cur = leaf.succeed(f"wg show {l} allowed-ips | grep -F {peer} | cut -f2").strip().replace(" ", ",")
                leaf.succeed(f"wg set {l} peer {peer} allowed-ips {cur},10.1.0.0/16")
            leaf.execute(f"nft add element inet routed-fabric-mesh src4_{l} '{{ 10.1.0.0/16 }}'")
            out.append(l)
        leaf.succeed(f"ip route replace 10.1.0.0/16 dev {out[0]} src {src}")
        return out

    def spine_open(endpoint):
        out = []
        for node in [alpha, beta]:
            for l in node.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u").split():
                if node.execute(f"wg show {l} endpoints | grep -F '{endpoint}:' >/dev/null")[0] == 0:
                    node.execute(f"nft add element inet routed-fabric-mesh dst4_{l} '{{ 10.1.0.0/16 }}'")
                    out.append(f"{node.name}:{l}")
        return out

    def code(machine, ip, port):
        return machine.execute(f"curl -s -o /dev/null --connect-timeout 4 --max-time 6 http://{ip}:{port}/")[0]

    with subtest("probe M23c: a scrape allowance for the member leaf: routes, both contracts, the guard"):
        m = xmember
        alpha.succeed("kubectl run m-open --image=busybox:1.36.1 --restart=Always --labels=app=m-open,clan.lol/outside=allow --overrides='{\"spec\":{\"nodeName\":\"beta\"}}' -- httpd -f -p 8080 -h /tmp")
        alpha.wait_until_succeeds("kubectl wait --for=condition=Ready pod/m-open --timeout=120s", timeout=200)
        mopen = pod_ips("m-open")[0]

        def state(tag):
            gfinding(f"M23c [{tag}] member -> labelled pod 8080 / httpbin 8080 / httpbin 8081 (curl rc: 0 ok, 7 refused or no route, 28 dropped)", (code(m, mopen, 8080), code(m, gpod, 8080), code(m, gpod, 8081)))

        gfinding("M23c targets", f"labelled pod {mopen}; httpbin pod {gpod}; member links {gsh(m, 'ip -o link | grep -oE rf[0-9a-f]+ | sort -u | tr -s \"\\n\" \" \"', 200)}")
        state("today")
        gfinding("M23c leaf: allowed-ips, source contract, route on", leaf_open(m, "192.168.77.21"))
        state("leaf opened")
        gfinding("M23c spines: destination contract toward the member on", spine_open("192.168.1.21"))
        state("+ spine contracts (the labelled pod must answer now)")
        agent_b = alpha.succeed("kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=beta -o name").strip()
        for ip in ["192.168.77.21", "192.168.77.22", "192.168.77.1", "192.168.1.21"]:
            gfinding(f"M23c beta's Cilium identity for {ip}", gsh(alpha, f"kubectl -n kube-system exec {agent_b} -c cilium-agent -- cilium-dbg ip get {ip} 2>&1 | tail -n +2 | head -n 3"))
        gfinding("M23c beta's ipcache prefixes covering the fabric pool", gsh(alpha, f"kubectl -n kube-system exec {agent_b} -c cilium-agent -- cilium-dbg bpf ipcache list | grep -E '^192[.]168[.]77' | head -n 8"))
        gfinding("M23c the guard spec", gsh(alpha, "kubectl get ccnp clan-outside-to-pods -o jsonpath='{.spec}'"))
        # the port rule in the spine's link contract: toward pods only the named port
        alink = [x.split(":")[1] for x in spine_open("192.168.1.21") if x.startswith("alpha:")][0]
        gfinding("M23c spine port rule (pods: tcp 8080 only)", gsh(alpha, f"nft insert rule inet routed-fabric-mesh link_{alink} ip daddr 10.1.0.0/16 tcp dport != 8080 counter drop comment probe-scrape-port; nft insert rule inet routed-fabric-mesh link_{alink} ip daddr 10.1.0.0/16 meta l4proto != tcp counter drop comment probe-scrape-proto; nft list chain inet routed-fabric-mesh link_{alink} | head -n 6"))
        state("+ spine port rule (8080 must answer: 0; 8081 must be dropped: 28)")
        gfinding("M23c port rule counters", gsh(alpha, f"nft list chain inet routed-fabric-mesh link_{alink} | grep probe-scrape"))
        gfinding("M23c member ping to the pod (other protocol, must fail)", greach(m, f"ping -c 2 -W 2 {gpod}"))
        gfinding("M23c controls", {
            "pod (alpha) -> httpbin pod on beta": alpha.execute(from_pod(shell["alpha"], url(gpod, 8080)) + " >/dev/null")[0] == 0,
            "beta host -> httpbin pod": beta.execute(f"curl -s -o /dev/null --max-time 4 http://{gpod}:8080/")[0] == 0,
        })
        gfinding("M23c control leaf: client opened the same way, no guard row", f"{leaf_open(xclient, "192.168.77.22")} {spine_open('192.168.1.22')}")
        gfinding("M23c control: client -> labelled pod (0) / httpbin 8080 (must be 28)", (code(xclient, mopen, 8080), code(xclient, gpod, 8080)))
        time.sleep(30)
        gfinding("M23c the guard 30 s later (reconciled back?)", gsh(alpha, "kubectl get ccnp clan-outside-to-pods -o jsonpath='{.spec.ingressDeny}'"))
        state("30 s later")
        gfinding("M23c a pod pushes to the member's loopback 9091", alpha.execute(f"kubectl exec {shell['alpha']} -- sh -c 'echo hi | nc -w 3 192.168.77.21 9091'")[0] == 0)
