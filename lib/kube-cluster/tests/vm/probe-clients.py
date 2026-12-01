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

    # ---------------- probe L (round 3, 2026-11-30): admin reaches ClusterIPs ----------------
    def leaf_open_cidr(leaf, cidr, src):
        out = []
        for l in leaf.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u").split():
            if leaf.execute(f"wg show {l} peers")[0] != 0:
                continue
            for peer in leaf.succeed(f"wg show {l} peers").split():
                cur = leaf.succeed(f"wg show {l} allowed-ips | grep -F {peer} | cut -f2").strip().replace(" ", ",")
                leaf.succeed(f"wg set {l} peer {peer} allowed-ips {cur},{cidr}")
            leaf.execute(f"nft add element inet routed-fabric-mesh src4_{l} '{{ {cidr} }}'")
            out.append(l)
        leaf.succeed(f"ip route replace {cidr} dev {out[0]} src {src}")
        return out

    def spine_open_cidr(endpoint, cidr):
        out = []
        for node in [alpha, beta]:
            for l in node.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | sort -u").split():
                if node.execute(f"wg show {l} endpoints | grep -F '{endpoint}:' >/dev/null")[0] == 0:
                    node.execute(f"nft add element inet routed-fabric-mesh dst4_{l} '{{ {cidr} }}'")
                    out.append(f"{node.name}:{l}")
        return out

    def rc(machine, ip, port=80, path="/get"):
        return machine.execute(f"curl -s -o /dev/null --connect-timeout 4 --max-time 6 http://{ip}:{port}{path}")[0]

    def agents_restart():
        alpha.succeed("kubectl -n kube-system rollout restart daemonset/cilium")
        return gsh(alpha, "kubectl -n kube-system rollout status daemonset/cilium --timeout=300s", 300)

    with subtest("probe L: admin reaches ClusterIPs, client and outsiders do not"):
        cfg = json.loads(alpha.succeed("kubectl -n kube-system get configmap cilium-config -o json"))["data"]
        gfinding("L0 cilium config", {k: cfg.get(k) for k in ["bpf-lb-external-clusterip", "kube-proxy-replacement", "service-cidr", "enable-bgp-control-plane", "bpf-lb-sock", "bpf-lb-sock-hostns-only"]})
        gfinding("L0 BGP advertisements (ClusterIP advertised?)", gsh(alpha, "kubectl get ciliumbgpadvertisements -o json | jq -c '[.items[] | {name: .metadata.name, ads: .spec.advertisements}]' | head -c 1500"))
        svc_cidr = alpha.succeed("kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}'").strip()
        gfinding("L0 targets", f"ClusterIP httpbin-cluster {gcip}; kubernetes {svc_cidr}")
        for level, m in LEAVES.items():
            gfinding(f"L1 [{level}] bgp routes v4 and ClusterIP reach today", {
                "routes": m.succeed("ip -4 route show proto bgp | cut -d' ' -f1 | sort | tr '\\n' ' '").strip(),
                "ClusterIP": rc(m, gcip),
            })
        cidr = f"{gcip}/32"
        gfinding("L2 admin: route, allowed-ips and source contract for the ClusterIP", leaf_open_cidr(xadmin, cidr, "192.168.77.23"))
        gfinding("L2 spines: destination contract toward admin", spine_open_cidr("192.168.1.23", cidr))
        gfinding("L2 admin -> ClusterIP (rc: 0 ok, 7 refused, 28 dropped) with routes, setting off", rc(xadmin, gcip))
        alpha.succeed(f"systemd-run --unit=capl $(command -v tcpdump) -pUni any -w /tmp/capl 'host {gcip}'")
        time.sleep(2)
        rc(xadmin, gcip)
        alpha.execute("sleep 1; systemctl stop capl")
        gfinding("L2 alpha capture of admin -> ClusterIP (setting off)", gsh(alpha, "tcpdump -nr /tmp/capl 2>/dev/null | head -n 8"))
        gfinding("L2 alpha drops (setting off)", gsh(alpha, f"timeout 8 kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name) -c cilium-agent -- cilium-dbg monitor -t drop 2>&1 & sleep 2; curl -s -o /dev/null --max-time 3 http://{gcip}/get --interface 192.168.77.1 || true; wait", 900))
        # the router (an outsider on a Cilium device) with a forced route, setting off
        router.execute(f"ip route replace {cidr} via 192.168.1.1")
        gfinding("L3 outsider router -> ClusterIP via alpha's underlay, setting off", rc(router, gcip))
        # turn the Cilium setting on
        alpha.succeed("kubectl -n kube-system patch configmap cilium-config --type merge -p '{\"data\":{\"bpf-lb-external-clusterip\":\"true\"}}'")
        gfinding("L4 restart agents with bpf-lb-external-clusterip=true", agents_restart())
        time.sleep(15)
        gfinding("L4 admin -> ClusterIP with the setting on", rc(xadmin, gcip))
        gfinding("L4 admin -> ClusterIP, kubernetes API 443 (TLS port check)", xadmin.execute(f"nc -z -w 4 {svc_cidr} 443")[0] == 0)
        gfinding("L4 admin -> ClusterIP origin (source kept?)", gsh(xadmin, f"curl -s --max-time 5 http://{gcip}/get | jq -c .origin"))
        gfinding("L4 OUTSIDER router -> ClusterIP via alpha's underlay with the setting on (must fail)", rc(router, gcip))
        router.execute(f"ip route replace {cidr} via 192.168.1.2")
        gfinding("L4 OUTSIDER router -> ClusterIP via beta's underlay with the setting on (must fail)", rc(router, gcip))
        gfinding("L4 kube guard table counters on alpha", gsh(alpha, "nft list ruleset 2>/dev/null | grep -B2 -A2 -iE 'service|10[.]43|svc' | grep -iE 'counter|chain' | head -n 20"))
        for level in ["member", "client"]:
            m = LEAVES[level]
            gfinding(f"L5 [{level}] -> ClusterIP with the setting on, no route (must fail)", rc(m, gcip))
            link = m.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
            m.execute(f"ip route replace {cidr} dev {link}")
            gfinding(f"L5 [{level}] -> ClusterIP with a FORCED route (must fail: spine contract)", rc(m, gcip))
            m.execute(f"ip route del {cidr} dev {link}")
        gfinding("L6 controls with the setting on", {
            "pod (alpha) -> ClusterIP": alpha.execute(from_pod(shell["alpha"], f"http://{gcip}/get") + " >/dev/null")[0] == 0,
            "beta host -> ClusterIP": rc(beta, gcip) == 0,
            "admin -> private VIP": rc(xadmin, gvip) == 0 if gvip else None,
            "client -> private VIP": rc(xclient, gvip) == 0 if gvip else None,
            "router -> fabric VIP 172.16.1.80": rc(router, "172.16.1.80") == 0,
        })
        router.execute(f"ip route del {cidr}")
