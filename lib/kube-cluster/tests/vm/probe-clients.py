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
        m.execute("systemctl stop mcap 2>/dev/null; rm -f /tmp/mcap")
        m.succeed("systemd-run --unit=mcap $(command -v tcpdump) -pUni any -w /tmp/mcap 'tcp port 8080'")
        m.wait_until_succeeds("test -s /tmp/mcap", timeout=20)
        code(m, mopen, 8080)
        gfinding("M23c on the member: the SYN and what comes back", gsh(m, "sleep 1; systemctl stop mcap; tcpdump -nr /tmp/mcap 2>/dev/null | head -n 6"))
        masq = "nonMasqueradeCIDRs:\\n- 10.1.0.0/16\\n- 192.168.77.0/24\\n- fd10:1::/48\\n- fd77::/64\\nmasqLinkLocal: false\\n"
        gfinding("M23c ip-masq-agent on (pods keep their address toward the fabric pool)", gsh(alpha, "kubectl -n kube-system create configmap ip-masq-agent --from-literal=config=\"$(printf '" + masq + "')\" --dry-run=client -o yaml | kubectl apply -f - && kubectl -n kube-system patch configmap cilium-config --type merge -p '{\"data\":{\"enable-ip-masq-agent\":\"true\"}}' && kubectl -n kube-system patch daemonset cilium --type json -p '[{\"op\":\"add\",\"path\":\"/spec/template/spec/volumes/-\",\"value\":{\"name\":\"ip-masq-agent\",\"configMap\":{\"name\":\"ip-masq-agent\",\"optional\":true,\"items\":[{\"key\":\"config\",\"path\":\"ip-masq-agent\"}]}}},{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/volumeMounts/-\",\"value\":{\"name\":\"ip-masq-agent\",\"mountPath\":\"/etc/config\",\"readOnly\":true}}]' && kubectl -n kube-system rollout status daemonset/cilium --timeout=300s", 400))
        time.sleep(20)
        state("+ ip-masq-agent (the labelled pod must answer now)")
        gfinding("M23c drop counters (alpha, beta, member)", " | ".join(gsh(x, "nft list table inet routed-fabric-mesh | grep -E 'counter packets [1-9]' | grep -oE 'packets [0-9]+ .*comment \"[^\"]+\"' | head -n 6", 900) for x in [alpha, beta, m]))
        gfinding("M23c traceroute member -> labelled pod", gsh(m, f"traceroute -n -w 1 -q 1 -m 5 {mopen} 2>&1 | tail -n +2 | tr '\\n' ';'", 400))
        spec = json.loads(alpha.succeed("kubectl get ccnp clan-outside-to-pods -o jsonpath='{.spec}'"))
        spec["ingressDeny"] = [
            {"fromCIDRSet": [{"cidr": "0.0.0.0/0", "except": ["192.168.77.21/32"]}, {"cidr": "::/0", "except": ["fd77::21/128"]}]},
            {"fromCIDR": ["192.168.77.21/32", "fd77::21/128"], "toPorts": [{"ports": [{"port": "1", "endPort": 8079, "protocol": "TCP"}, {"port": "8081", "endPort": 65535, "protocol": "TCP"}, {"port": "1", "endPort": 65535, "protocol": "UDP"}]}]},
        ]
        guard = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "clan-outside-to-pods"}, "spec": spec}
        alpha.succeed(f"cat > /tmp/m-guard.json <<'EOF'\n{json.dumps(guard)}\nEOF")
        gfinding("M23c guard with the scrape row", gsh(alpha, "kubectl replace -f /tmp/m-guard.json"))
        time.sleep(10)
        state("+ guard row (httpbin 8080 must answer: 0; 8081 must be dropped: 28)")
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
