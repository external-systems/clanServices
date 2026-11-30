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

    with subtest("probe M23b: a scrape allowance for the member leaf: routes, both contracts, the guard"):
        m = xmember
        mlink = m.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
        alink = alpha.succeed("for l in $(ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u); do wg show $l endpoints | grep -F 192.168.1.21: >/dev/null && echo $l; done").strip()
        alpha.succeed("kubectl run m-open --image=busybox:1.36.1 --restart=Always --labels=app=m-open,clan.lol/outside=allow --overrides='{\"spec\":{\"nodeName\":\"beta\"}}' -- httpd -f -p 8080 -h /tmp")
        alpha.wait_until_succeeds("kubectl wait --for=condition=Ready pod/m-open --timeout=120s", timeout=200)
        mopen = pod_ips("m-open")[0]
        def code(machine, ip, port):
            return machine.execute(f"curl -s -o /dev/null --max-time 4 http://{ip}:{port}/")[0]
        def state(tag):
            gfinding(f"M23b [{tag}] member -> labelled pod 8080 / httpbin pod 8080 / httpbin pod 8081 (curl rc: 0 ok, 7 refused = reached, 28 dropped)", (code(m, mopen, 8080), code(m, gpod, 8080), code(m, gpod, 8081)))
        gfinding("M23b links", f"member side {mlink}; alpha side {alink}; labelled pod {mopen}; httpbin pod {gpod}")
        state("today")
        peer = m.succeed(f"wg show {mlink} peers").strip().splitlines()[0]
        cur = m.succeed(f"wg show {mlink} allowed-ips | cut -f2").strip().replace(" ", ",")
        m.succeed(f"wg set {mlink} peer {peer} allowed-ips {cur},10.1.0.0/16; ip route replace 10.1.0.0/16 dev {mlink}")
        gfinding("M23b leaf contract", gsh(m, f"nft add element inet routed-fabric-mesh src4_{mlink} '{{ 10.1.0.0/16 }}'; nft list set inet routed-fabric-mesh src4_{mlink} | grep elements"))
        state("leaf route, allowed-ips, leaf source contract")
        gfinding("M23b spine contract", gsh(alpha, f"nft add element inet routed-fabric-mesh dst4_{alink} '{{ 10.1.0.0/16 }}'; nft list set inet routed-fabric-mesh dst4_{alink} | grep elements"))
        state("+ spine destination contract")
        gfinding("M23b drops on alpha and the member", gsh(alpha, "nft list table inet routed-fabric-mesh | grep -E 'counter packets [1-9]' | head -n 5", 900) + " | " + gsh(m, "nft list table inet routed-fabric-mesh | grep -E 'counter packets [1-9]' | head -n 5", 900))
        gfinding("M23b the guard object and the static file", gsh(alpha, "kubectl get ccnp clan-outside-to-pods -o jsonpath='{.spec.ingressDeny}'; echo; kubectl -n kube-system get cm cilium-config -o jsonpath='{.data.static-cnp-path}'"))
        guard = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "clan-outside-to-pods"}}
        spec = json.loads(alpha.succeed("kubectl get ccnp clan-outside-to-pods -o jsonpath='{.spec}'"))
        spec["ingressDeny"] = [
            {"fromCIDRSet": [{"cidr": "0.0.0.0/0", "except": ["192.168.77.21/32"]}, {"cidr": "::/0", "except": ["fd77::21/128"]}]},
            {"fromCIDR": ["192.168.77.21/32", "fd77::21/128"], "toPorts": [{"ports": [{"port": "1", "endPort": 8079, "protocol": "TCP"}, {"port": "8081", "endPort": 65535, "protocol": "TCP"}, {"port": "1", "endPort": 65535, "protocol": "UDP"}]}]},
        ]
        guard["spec"] = spec
        alpha.succeed(f"cat > /tmp/m-guard.json <<'EOF'\n{json.dumps(guard)}\nEOF")
        gfinding("M23b guard with the scrape row (deny world except the scraper; the scraper's other ports denied)", gsh(alpha, "kubectl apply -f /tmp/m-guard.json"))
        time.sleep(10)
        state("+ guard row (8080 must reach: rc 0; 8081 must be dropped: rc 28)")
        gfinding("M23b controls", {
            "pod (alpha) -> httpbin pod on beta": alpha.execute(from_pod(shell["alpha"], url(gpod, 8080)) + " >/dev/null")[0] == 0,
            "beta host -> httpbin pod": beta.execute(f"curl -s -o /dev/null --max-time 4 http://{gpod}:8080/")[0] == 0,
        })
        xl = xclient.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
        xp = xclient.succeed(f"wg show {xl} peers").strip().splitlines()[0]
        xc = xclient.succeed(f"wg show {xl} allowed-ips | cut -f2").strip().replace(" ", ",")
        xclient.succeed(f"wg set {xl} peer {xp} allowed-ips {xc},10.1.0.0/16; ip route replace 10.1.0.0/16 dev {xl}; nft add element inet routed-fabric-mesh src4_{xl} '{{ 10.1.0.0/16 }}'")
        alink2 = alpha.succeed("for l in $(ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u); do wg show $l endpoints | grep -F 192.168.1.22: >/dev/null && echo $l; done").strip()
        alpha.succeed(f"nft add element inet routed-fabric-mesh dst4_{alink2} '{{ 10.1.0.0/16 }}'")
        gfinding("M23b control: the client leaf with routes and contracts but no guard row -> httpbin 8080 (must be dropped: 28) / labelled pod (0)", (code(xclient, gpod, 8080), code(xclient, mopen, 8080)))
        time.sleep(30)
        gfinding("M23b the guard 30 s later (reconciled back?)", gsh(alpha, "kubectl get ccnp clan-outside-to-pods -o jsonpath='{.spec.ingressDeny}'"))
        state("30 s later")
        gfinding("M23b a pod pushes to the member's loopback 9091", alpha.execute(f"kubectl exec {shell['alpha']} -- sh -c 'echo hi | nc -w 3 192.168.77.21 9091'")[0] == 0)
        gfinding("M23b the source the member saw", gsh(m, "conntrack -L -p tcp --dport 9091 2>/dev/null | tail -n 2; journalctl -u push --no-pager -o cat | tail -n 2"))
