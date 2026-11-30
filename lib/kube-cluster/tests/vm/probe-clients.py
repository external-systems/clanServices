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

    with subtest("probe M23: a scrape allowance for the member leaf: pod routes, the spine's contract, the pod guard"):
        m = xmember
        mlink = m.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
        alink = alpha.succeed("for l in $(ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u); do wg show $l endpoints | grep -F 192.168.1.21: >/dev/null && echo $l; done").strip()
        gfinding("M23 links", f"member side {mlink}; alpha side {alink}")
        sets = json.loads(alpha.succeed("nft -j list sets"))["nftables"]
        dst = [x["set"] for x in sets if "set" in x and x["set"]["name"] == f"dst4_{alink}"]
        gfinding("M23 the spine's destination set for the member", [(x["family"], x["table"], x["name"], x.get("elem", [])[:12]) for x in dst])
        m.succeed("nft insert rule inet nixos-fw input-allow tcp dport 9091 accept 2>/dev/null || true")
        m.succeed("systemd-run --unit=push $(command -v nc) -lk 9091")
        gfinding("M23 today: member -> pod 8080 (no route)", greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"))
        # layer 1: routes and WireGuard allowed-ips on the leaf
        peer = m.succeed(f"wg show {mlink} peers").strip().splitlines()[0]
        cur = m.succeed(f"wg show {mlink} allowed-ips | cut -f2").strip().replace(" ", ",")
        m.succeed(f"wg set {mlink} peer {peer} allowed-ips {cur},10.1.0.0/16; ip route replace 10.1.0.0/16 dev {mlink}")
        gfinding("M23 + leaf route and allowed-ips: member -> pod", greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"))
        # layer 2: the spine's contract for that link
        for x in dst:
            gfinding("M23 add pod CIDR to the spine's contract", gsh(alpha, f"nft add element {x['family']} {x['table']} {x['name']} '{{ 10.1.0.0/16 }}'"))
        gfinding("M23 + spine contract: member -> pod (pod guard decides now)", greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"))
        gfinding("M23 drops on alpha", gsh(alpha, "nft list ruleset | grep -E 'counter packets [1-9]' | grep -iE 'contract|outside' | head -n 6", 1200))
        # layer 3: the pod guard row (T10), only the named port and only that source
        cnp = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "m-scrape"},
               "spec": {"endpointSelector": {"matchLabels": {"app": "httpbin"}},
                        "ingress": [{"fromCIDR": ["192.168.77.21/32"], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]}]}}
        alpha.succeed(f"cat > /tmp/m-scrape.json <<'EOF'\n{json.dumps(cnp)}\nEOF")
        gfinding("M23 pod guard row", gsh(alpha, "kubectl apply -f /tmp/m-scrape.json"))
        time.sleep(8)
        gfinding("M23 + pod guard row: member -> pod 8080 (must work)", greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"))
        gfinding("M23 + pod guard row: member -> pod 9999 other port (must fail)", greach(m, f"nc -z -w 3 {gpod} 9999"))
        gfinding("M23 control: a pod still reaches other pods", alpha.execute(from_pod(shell["alpha"], url(gpod, 8080)) + " >/dev/null")[0] == 0)
        gfinding("M23 control: the client leaf with the same forced route (no allowance) -> pod", (xclient.execute(f"ip route replace {gpod}/32 dev $(ip -o link | grep -oE 'rf[0-9a-f]{{13}}' | head -n1)")[0], greach(xclient, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get")))
        # pods push to the member
        gfinding("M23 a pod pushes to the member's loopback 9091", alpha.execute(f"kubectl exec {shell['alpha']} -- sh -c 'echo hi | nc -w 3 192.168.77.21 9091'")[0] == 0)
        gfinding("M23 what the member saw", gsh(m, "journalctl -u push --no-pager -o cat | tail -n 3; ss -tn state established '( sport = :9091 )' | tail -n 2"))
