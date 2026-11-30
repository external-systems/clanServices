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

    with subtest("probe F16: a mixed cluster, two machine classes, one IPv6-only node"):
        for name in NODES:
            finding(f"F16 labels of {name}", sh(alpha, f"{K} kubectl get node {name} -o json | jq -c '.metadata.labels | with_entries(select(.key | test(\"topology|clan.lol|node.kubernetes.io/instance-type\")))'"))
            finding(f"F16 addresses and taints of {name}", sh(alpha, f"{K} kubectl get node {name} -o json | jq -c '[.status.addresses, .spec.taints, (.status.conditions[] | select(.type==\"Ready\") | .status)]'"))
        finding("F16 beta has no IPv4 on its NIC", sh(beta, "ip -4 -br addr show dev eth1; ip -4 route show default"))
        finding("F16 pod to pod across the two classes", {
            "alpha pod -> beta pod (v6)": pod_exec("alpha", f"ping -6 -c 2 -W 2 {ips['beta'][-1]}")[0] == 0,
            "beta pod -> alpha pod (v6)": pod_exec("beta", f"ping -6 -c 2 -W 2 {ips['alpha'][-1]}")[0] == 0,
            "beta pod -> alpha pod (v4)": pod_exec("beta", f"ping -c 2 -W 2 {ips['alpha'][0]}")[0] == 0,
        })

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

    with subtest("probe F17: a public IPv6 Service on a node's own subnet, ETP Local, source kept"):
        finding("F17 beta's routes and devices", sh(beta, f"ip -6 route get {PUBLIC6_VIP}; ip -6 route show table all | grep -F 2001:db8:b: | head -n 5"))
        finding("F17 the provider's route (client6)", sh(client6, f"ip -6 route get {PUBLIC6_VIP}"))
        for n in range(3):
            code, out = client6.execute(f"curl -6 -sg --max-time 5 http://[{PUBLIC6_VIP}]/cgi-bin/ip")
            finding(f"F17 client6 -> public VIP #{n + 1}", f"rc={code}; REMOTE_ADDR seen by the pod: {out.strip()[:60]}; source kept: {CLIENT6 in out}")
        finding("F17 the VIP inside the fabric (alpha's route)", sh(alpha, f"ip -6 route get {PUBLIC6_VIP}; vtysh -c 'show bgp ipv6 unicast {PUBLIC6_VIP}/128' | head -n 12"))
        finding("F17 alpha's pod -> the public VIP (inside path)", pod_exec("alpha", f"wget -T 5 -qO- http://[{PUBLIC6_VIP}]/")[1][-40:])
        # control: a port the Service does not have, and an unlabelled pod
        finding("F17 control: client6 -> VIP on port 81 (must fail)", from_client(PUBLIC6_VIP, 81))
        finding("F17 control: client6 -> beta's unlabelled anchor pod (must fail)", sh(client6, f"ip -6 route replace {ips['beta'][-1]}/128 via 2001:db8:1::2; nc -6 -z -w 3 {ips['beta'][-1]} 8080"))
        # the ETP Local backend dies on beta: the VIP stops, no detour through alpha
        finding("F17 pin the backend away from beta", sh(alpha, f"{K} kubectl patch daemonset pub --type merge -p '{{\"spec\":{{\"template\":{{\"spec\":{{\"nodeSelector\":{{\"kubernetes.io/hostname\":\"alpha\"}}}}}}}}}}' && {K} kubectl rollout status daemonset/pub --timeout=90s"))
        alpha.execute("sleep 5")
        finding("F17 client6 -> VIP with no local backend on beta (ETP Local: must fail, no detour)", from_client(PUBLIC6_VIP))
        finding("F17 restore the DaemonSet", sh(alpha, f"{K} kubectl patch daemonset pub --type json -p '[{{\"op\":\"remove\",\"path\":\"/spec/template/spec/nodeSelector\"}}]' && {K} kubectl rollout status daemonset/pub --timeout=90s"))

    with subtest("probe F18: a floating address moved by hand: only the holder answers"):
        finding("F18 DaemonSet ready before the first move", sh(alpha, f"{K} kubectl rollout status daemonset/pub --timeout=120s && {K} kubectl get pods -l app=pub -o wide --no-headers | tr -s ' ' | cut -d' ' -f1-3,7 | tr '\\n' ';'"))
        for holder, gw in [("alpha", "2001:db8:1::1"), ("alpha", "2001:db8:1::1"), ("beta", "2001:db8:1::2"), ("alpha", "2001:db8:1::1")]:
            client6.succeed(f"ip -6 route replace {FLOAT6_VIP}/128 via {gw}")
            got = [from_client(FLOAT6_VIP) for _ in range(4)]
            code, src = client6.execute(f"curl -6 -sg --max-time 5 http://[{FLOAT6_VIP}]/cgi-bin/ip")
            finding(f"F18 provider routes the floating VIP to {holder}", f"replies {got}; REMOTE_ADDR at the pod: rc={code} {src.strip()[:60]}")
            client6.execute("sleep 5")
        finding("F18 how the VIP is held inside the cluster", sh(alpha, f"{K} kubectl get svc float6 -o jsonpath='{{.status.loadBalancer.ingress}}'; ip -6 route get {FLOAT6_VIP}; vtysh -c 'show bgp ipv6 unicast' | grep -F fd20:db8:1 || echo 'not in BGP'"))
        finding("F18 non-holder: beta's host -> the VIP (inside path) while alpha holds", sh(beta, f"curl -6 -sg --max-time 5 http://[{FLOAT6_VIP}]/"))

    with subtest("probe F19: metadata reach: host-network pod yes, ordinary pod no"):
        beta.succeed("ip addr replace 169.254.0.2/16 dev eth1")
        finding("F19 beta host -> metadata", sh(beta, "curl -s --max-time 5 http://169.254.169.254/"))
        finding("F19 a privileged namespace for the host-network pod", sh(alpha, f"{K} kubectl create namespace hostnet && {K} kubectl label namespace hostnet pod-security.kubernetes.io/enforce=privileged"))
        hostpod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "hostnet", "namespace": "hostnet"},
                   "spec": {"hostNetwork": True, "nodeName": "beta", "tolerations": [{"operator": "Exists"}],
                            "containers": [{"name": "c", "image": "busybox:1.36.1", "imagePullPolicy": "Never", "command": ["sleep", "3600"]}]}}
        finding("F19 host-network pod", apply(hostpod))
        finding("F19 privileged namespace label (host network under Pod Security)", sh(alpha, f"{K} kubectl -n hostnet get pod hostnet -o jsonpath='{{.status.phase}}'"))
        tried("F19 hostnet ready", lambda: alpha.wait_until_succeeds(f"{K} kubectl -n hostnet wait --for=condition=Ready pod/hostnet --timeout=60s", timeout=150))

        def meta_round(label):
            res = {
                "host-network pod on beta": sh(alpha, f"{K} kubectl -n hostnet exec hostnet -- wget -T 5 -qO- http://169.254.169.254/", 80),
                "ordinary pod on beta": pod_exec("beta", "wget -T 5 -qO- http://169.254.169.254/")[1][-80:],
                "ordinary pod on alpha": pod_exec("alpha", "wget -T 5 -qO- http://169.254.169.254/")[1][-80:],
            }
            finding(f"F19 [{label}]", res)

        meta_round("as rendered today")
        deny = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": "probe-no-metadata"},
                "spec": {"endpointSelector": {}, "enableDefaultDeny": {"egress": False, "ingress": False},
                         "egressDeny": [{"toCIDR": ["169.254.169.254/32"]}]}}
        finding("F19 fix: CCNP egressDeny to the metadata address, default deny off", apply(deny))
        alpha.execute("sleep 8")
        meta_round("with the fix")
        finding("F19 fix controls", {
            "beta pod -> internet (IPv4 via CLAT)": pod_exec("beta", f"wget -T 8 -qO- http://{SERVER4}/")[1][-40:],
            "alpha pod -> beta pod": pod_exec("alpha", f"ping -6 -c 2 -W 2 {ips['beta'][-1]}")[0] == 0,
            "client6 -> public VIP": from_client(PUBLIC6_VIP),
        })
        alpha.execute(f"{K} kubectl delete ccnp probe-no-metadata")
