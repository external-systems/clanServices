    # ---------------- probes of run G (2026-11-30): client leaves ----------------
    def gfinding(key, detail):
        print(f"FINDING {key}: {detail}")

    def gsh(machine, cmd, limit=1500):
        code, out = machine.execute(f"( {cmd} ) 2>&1")
        return f"rc={code} {out.strip()[:limit]}"

    def greach(machine, cmd):
        return machine.execute(cmd)[0] == 0

    LEAVES = {"member": xmember, "client": xclient, "admin": xadmin}

    with subtest("probe G setup: leaves up, a private LoadBalancer on the fabric pool"):
        for m in [xmember, xclient, xadmin, ynomad, znat1, znat2]:
            m.wait_for_unit("multi-user.target", timeout=300)
        for name, m in LEAVES.items():
            m.wait_until_succeeds("vtysh -c 'show bgp summary json' | jq -e '[.. | objects | select(has(\"state\")) | .state] | length > 0 and all(. == \"Established\")' >/dev/null", timeout=300)
        private = {
            "apiVersion": "v1", "kind": "Service",
            "metadata": {"name": "g-private", "namespace": "default", "labels": {"clan.lol/pool": "k3s-fabric"}, "annotations": {"lbipam.cilium.io/ips": "172.16.1.90"}},
            "spec": {"type": "LoadBalancer", "loadBalancerClass": "io.cilium/bgp-control-plane", "externalTrafficPolicy": "Local",
                     "selector": {"app": "httpbin"}, "ports": [{"port": 80, "targetPort": 8080}],
                     "loadBalancerSourceRanges": ["192.168.77.21/32", "192.168.77.22/32", "192.168.77.23/32", "192.168.77.31/32"]},
        }
        gfinding("G setup private Service (ranges = the fabric loopback pool)", gsh(alpha, f"echo '{json.dumps(private)}' | kubectl apply -f -"))
        gvip = None
        for _ in range(30):
            gvip = alpha.execute("kubectl get svc g-private -o jsonpath='{.status.loadBalancer.ingress[0].ip}'")[1].strip() or None
            if gvip:
                break
            time.sleep(3)
        gfinding("G setup private VIP", gvip)
        gpod = pod_ips(pod_on("beta", "app=httpbin"))[0]
        gcip = alpha.succeed("kubectl get svc httpbin-cluster -o jsonpath='{.spec.clusterIP}'").strip()
        gfinding("G setup targets", f"private VIP {gvip}; pod on beta {gpod}; ClusterIP {gcip}")
        time.sleep(15)

    with subtest("probe G21: member, client and admin leaves reach exactly what their level allows"):
        for level, m in LEAVES.items():
            routes = m.succeed("ip -4 route show proto bgp | cut -d' ' -f1 | sort | tr '\\n' ' '").strip()
            res = {
                "routes (bgp)": routes,
                "node loopback alpha": greach(m, "ping -c 2 -W 2 192.168.77.1"),
                "node loopback beta": greach(m, "ping -c 2 -W 2 192.168.77.2"),
                "private LB VIP (http)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gvip}/get") if gvip else None,
                "pod on beta (http)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"),
                "ClusterIP (http)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gcip}/get"),
                "node API 6443 on alpha's loopback": greach(m, "nc -z -w 3 192.168.77.1 6443"),
                "kubelet 10250 on beta's loopback": greach(m, "nc -z -w 3 192.168.77.2 10250"),
            }
            gfinding(f"G21 [{level}]", res)
        # forced routes: a member or client that installs a route by hand still cannot reach what its level excludes
        for level in ["member", "client"]:
            m = LEAVES[level]
            spine_link = m.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
            for dst in [gpod, gcip] + ([gvip] if level == "member" and gvip else []):
                m.execute(f"ip route replace {dst}/32 dev {spine_link}")
            forced = {
                "pod (forced route)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gpod}:8080/get"),
                "ClusterIP (forced route)": greach(m, f"curl -s -o /dev/null --max-time 5 http://{gcip}/get"),
            }
            if level == "member" and gvip:
                forced["private VIP (forced route)"] = greach(m, f"curl -s -o /dev/null --max-time 5 http://{gvip}/get")
            gfinding(f"G21 [{level}] with forced routes to the spine (the spine must refuse)", forced)
        gfinding("G21 spine's access drops", gsh(alpha, "nft list ruleset | grep -E 'counter packets [1-9]' | grep -iE 'access|contract|destination' | head -n 10", 2500))

    with subtest("probe G20: a leaf behind NAT on an unknown network, then roaming to a second"):
        ylink = ynomad.succeed("ip -o link | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
        up = "vtysh -c 'show bgp summary json' | jq -e '[.. | objects | select(has(\"state\")) | .state] | length > 0 and all(. == \"Established\")' >/dev/null"
        t0 = time.time()
        ok = False
        for _ in range(60):
            if ynomad.execute(up)[0] == 0:
                ok = True
                break
            time.sleep(5)
        gfinding("G20 nomad behind NAT A: BGP up", f"{ok} (checked for {round(time.time() - t0)} s after the cluster phases)")
        gfinding("G20 alpha sees nomad's endpoint", gsh(alpha, "wg show all endpoints | grep -F 192.168.1.4"))
        gfinding("G20 nomad -> alpha loopback, beta loopback, private VIP", {
            "alpha": greach(ynomad, "ping -c 2 -W 2 192.168.77.1"),
            "beta": greach(ynomad, "ping -c 2 -W 2 192.168.77.2"),
            "private VIP": greach(ynomad, f"curl -s -o /dev/null --max-time 5 http://{gvip}/get") if gvip else None,
        })

        def uptime():
            data = json.loads(ynomad.succeed("vtysh -c 'show bgp neighbors json'"))
            return {k: v.get("bgpTimerUpEstablishedEpoch", v.get("peerUptimeEstablishedEpoch")) for k, v in data.items()}

        def roam(to_if, from_if, addr, gw):
            ynomad.succeed(f"ip link set {from_if} down; ip link set {to_if} up; ip addr replace {addr}/24 dev {to_if}; ip route replace default via {gw} dev {to_if}")

        for label, to_if, from_if, addr, gw, nat in [("A -> B", "eth2", "eth1", "10.6.0.10", "10.6.0.1", "192.168.1.42"), ("B -> A", "eth1", "eth2", "10.5.0.10", "10.5.0.1", "192.168.1.41")]:
            before = uptime()
            ynomad.execute("rm -f /tmp/gp; systemctl reset-failed gp 2>/dev/null")
            ynomad.succeed("systemd-run --unit=gp -p StandardOutput=file:/tmp/gp $(command -v ping) -n -i 0.1 -c 600 -W 1 192.168.77.1")
            time.sleep(5)
            roam(to_if, from_if, addr, gw)
            t_roam = time.time()
            back = None
            for _ in range(120):
                if ynomad.execute("ping -c 1 -W 1 192.168.77.1")[0] == 0:
                    back = round(time.time() - t_roam, 1)
                    break
            ynomad.wait_until_succeeds("grep 'packets transmitted' /tmp/gp >/dev/null", timeout=120)
            stats = ynomad.succeed("grep -E 'packets transmitted' /tmp/gp").strip()
            time.sleep(3)
            after = uptime()
            gfinding(f"G20 roam {label}", f"fabric reachable again {back} s after the move; ping (100 ms) {stats}; BGP session reset: {before != after} ({before} -> {after}); alpha's endpoint now: {gsh(alpha, 'wg show all endpoints | grep -F ' + nat, 200)}")
            gfinding(f"G20 roam {label} wg on nomad", gsh(ynomad, f"wg show {ylink} | grep -E 'endpoint|handshake|keepalive'"))
