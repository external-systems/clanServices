# Shared helpers of the probe-host-services family (round 6, run S).
# The Nix file puts DISTRO, KUBECONFIG, SERVER_UNIT, fabric and underlay
# in front of this text.
import json
import time

KUBECTL = f"KUBECONFIG={KUBECONFIG} kubectl"
MON4 = fabric["mon"]["ipv4"]
MON6 = fabric["mon"]["ipv6"]
SCR = [MON4 + "/32", MON6 + "/128"]
NODENY = {"ingress": False, "egress": False}
cluster = [alpha, beta, gamma]
TWO = "mkdir -p /a /b && hostname > /a/index.html && echo port8081 > /b/index.html && httpd -p 8080 -h /a && exec httpd -f -p 8081 -h /b"


def finding(key, value):
    print(f"FINDING {key}: {value}")


def sh(m, cmd, limit=900):
    _, out = m.execute(cmd + " 2>&1")
    return out.strip()[:limit]


def put(m, path, text):
    m.succeed(f"cat > {path} <<'EOF'\n{text}\nEOF")


def code(m, url, prefix=""):
    """curl's exit code and answer: 0 answered, 7 refused, 28 dropped."""
    rc, out = m.execute(f"{prefix} curl -g -s --max-time 3 '{url}' 2>&1")
    return f"rc={rc} {out.strip()[:60]}"


def rc_of(m, url):
    rc, _ = m.execute(f"curl -g -s --max-time 3 '{url}' >/dev/null 2>&1")
    return rc


def in_pod(pod_name, ns="default"):
    return f"{KUBECTL} -n {ns} exec {pod_name} --"


def pod_wget(pod_name, url, ns="default"):
    rc, out = alpha.execute(f"{in_pod(pod_name, ns)} wget -q -T 3 -O - '{url}' 2>&1")
    return f"rc={rc} {out.strip().splitlines()[0][:60] if out.strip() else ''}"


def kube_try(obj):
    put(alpha, "/tmp/obj.json", json.dumps(obj))
    rc, out = alpha.execute(f"{KUBECTL} apply -f /tmp/obj.json 2>&1")
    return f"rc={rc} {out.strip()[:400]}"


def kube_create(obj):
    """create, not apply: an admission refusal shows as rc=1 with its message"""
    put(alpha, "/tmp/obj.json", json.dumps(obj))
    rc, out = alpha.execute(f"{KUBECTL} create -f /tmp/obj.json 2>&1")
    return f"rc={rc} {out.strip()[:400]}"


def ccnp_obj(name, spec):
    return {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy", "metadata": {"name": name}, "spec": spec}


def ccnp(name, spec):
    return kube_try(ccnp_obj(name, spec))


def pod(name, node, ns="default", labels=None, cmd="sleep infinity", extra=None, image="busybox:1.36.1"):
    spec = {"nodeName": node, "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
            "containers": [{"name": "c", "image": image, "imagePullPolicy": "IfNotPresent", "command": ["sh", "-c", cmd]}]}
    spec.update(extra or {})
    return kube_try({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": ns, "labels": labels or {}}, "spec": spec})


def cil(node):
    return alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o name").strip()


def agent(node, cmd, limit=1500):
    return sh(alpha, f"{KUBECTL} -n kube-system exec {cil(node)} -c cilium-agent -- {cmd}", limit)


def drops_start(node, seconds=14):
    alpha.execute(f"rm -f /tmp/drops-{node}.txt; ({KUBECTL} -n kube-system exec {cil(node)} -c cilium-agent -- timeout {seconds} cilium-dbg monitor --type drop > /tmp/drops-{node}.txt 2>&1 &)")


def drops_read(node, pat):
    return sh(alpha, f"grep -F '{pat}' /tmp/drops-{node}.txt | cut -c1-240 | sort | uniq -c | head -n 6 | tr '\\n' ';'", 2000)


def rollout(tag):
    rc, out = alpha.execute(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=600s 2>&1 | tail -n 1")
    finding(f"{tag}: agents rolled", f"rc={rc} {out.strip()[:200]}")
    time.sleep(25)
    return rc


def cilium_config(tag, data, ds_patch=None):
    """merge keys into cilium-config, optionally patch the DaemonSet, roll the agents"""
    put(alpha, "/tmp/cc.json", json.dumps({"data": data}))
    out = sh(alpha, f"{KUBECTL} -n kube-system patch configmap cilium-config --type merge --patch-file /tmp/cc.json")
    if ds_patch:
        put(alpha, "/tmp/ds.json", json.dumps(ds_patch))
        out += " " + sh(alpha, f"{KUBECTL} -n kube-system patch daemonset cilium --type json --patch-file /tmp/ds.json")
    else:
        out += " " + sh(alpha, f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
    finding(f"{tag}: config", out)
    return rollout(tag)


def masq_agent(tag, cidrs):
    """BPF ip-masq-agent with these non-masquerade ranges (run Q5)"""
    conf = "nonMasqueradeCIDRs:\n" + "".join(f"- {c}\n" for c in cidrs) + "masqLinkLocal: false\n"
    finding(f"{tag}: ip-masq-agent ConfigMap", kube_try({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "ip-masq-agent", "namespace": "kube-system"}, "data": {"config": conf}}))
    return cilium_config(tag, {"enable-ip-masq-agent": "true"}, [
        {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "ip-masq-agent", "configMap": {"name": "ip-masq-agent", "optional": True, "items": [{"key": "config", "path": "ip-masq-agent"}]}}},
        {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"name": "ip-masq-agent", "mountPath": "/etc/config", "readOnly": True}},
    ])


def guard_spec(except4, except6):
    return [{"fromCIDRSet": [{"cidr": "0.0.0.0/0", "except": except4}, {"cidr": "::/0", "except": except6}]}]


def port_gaps(ports):
    """the TCP port ranges outside the given ports, as Cilium deny entries"""
    out, low = [], 1
    for p in sorted(ports):
        if p > low:
            out.append({"port": str(low), "endPort": p - 1, "protocol": "TCP"})
        low = p + 1
    if low <= 65535:
        out.append({"port": str(low), "endPort": 65535, "protocol": "TCP"})
    return out


def scrape_policies(pod_ports):
    """the three objects of specs/host-services.md section 3, as a list"""
    guard = json.loads(alpha.succeed(f"{KUBECTL} get ccnp clan-outside-to-pods -o json"))["spec"]
    guard["ingressDeny"] = guard_spec([SCR[0]], [SCR[1]])
    return [
        ccnp_obj("clan-outside-to-pods", guard),
        ccnp_obj("clan-scrape-pods", {
            "description": "A scraper reaches only pods labelled clan.lol/scrape=true (pod or namespace).",
            "endpointSelector": {"matchExpressions": [
                {"key": "clan.lol/scrape", "operator": "NotIn", "values": ["true"]},
                {"key": "io.cilium.k8s.namespace.labels.clan.lol/scrape", "operator": "NotIn", "values": ["true"]},
            ]},
            "enableDefaultDeny": NODENY,
            "ingressDeny": [{"fromCIDR": SCR}],
        }),
        ccnp_obj("clan-scrape-ports", {
            "description": "A scraper reaches only the declared pod ports.",
            "endpointSelector": {},
            "enableDefaultDeny": NODENY,
            "ingressDeny": [
                {"fromCIDR": SCR, "toPorts": [{"ports": port_gaps(pod_ports) + [{"port": "1", "endPort": 65535, "protocol": "UDP"}]}]},
                {"fromCIDR": SCR, "icmps": [{"fields": [{"type": 8, "family": "IPv4"}, {"type": 128, "family": "IPv6"}]}]},
            ],
        }),
    ]


def host_service_policy(name, port, label):
    """specs/host-services.md section 4: only labelled NAMESPACES reach the host service"""
    ports = [{"ports": [{"port": str(port), "protocol": "TCP"}]}]
    return ccnp_obj(f"clan-host-service-{name}", {
        "description": f"No pod reaches the host service {name} unless its namespace is labelled {label}=allow.",
        "endpointSelector": {"matchExpressions": [{"key": f"io.cilium.k8s.namespace.labels.{label}", "operator": "NotIn", "values": ["allow"]}]},
        "enableDefaultDeny": NODENY,
        "egressDeny": [
            {"toEntities": ["host", "remote-node"], "toPorts": ports},
            {"toCIDR": SCR, "toPorts": ports},
        ],
    })


def boot():
    start_all()
    alpha.wait_for_unit(f"{SERVER_UNIT}.service", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=60s", timeout=1500)
    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium --timeout=60s", timeout=1500)
    for m in cluster:
        print_versions(m, ["kernel", "frr", DISTRO])
    finding("versions: cilium", sh(alpha, f"{KUBECTL} -n kube-system get ds cilium -o jsonpath='{{.spec.template.spec.containers[0].image}}'"))
    finding("mon routes: pod blocks (member + podRoutes)", sh(mon, "ip route | grep -E '^10\\.' | cut -d' ' -f1-3 | tr '\\n' ';'; ip -6 route | grep -E '^fd10' | cut -d' ' -f1-3 | tr '\\n' ';'"))
    finding("mon BGP routes by kind", sh(mon, "vtysh -c 'show ip route bgp' | grep -cE '^B'; vtysh -c 'show ip route bgp' | grep -E '^B' | awk '{print $2}' | tr '\\n' ' '", 1500))


def pods_up(extra_ns=("other",)):
    for ns in extra_ns:
        alpha.execute(f"{KUBECTL} create namespace {ns}")
    for n in ["alpha", "beta", "gamma"]:
        pod(f"client-{n}", n)
        pod(f"metrics-{n}", n, labels={"app": "metrics", "clan.lol/scrape": "true"}, cmd=TWO)
        pod(f"plain-{n}", n, labels={"app": "plain"}, cmd=TWO)
    pod("client-other", "gamma", ns="other")
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod --all -n default --timeout=60s && {KUBECTL} wait --for=condition=Ready pod --all -n other --timeout=60s", timeout=900)
    return pod_ips()


def pod_ips():
    items = json.loads(alpha.succeed(f"{KUBECTL} get pods -A -o json | jq -c '[.items[] | select(.metadata.namespace != \"kube-system\") | {{n: .metadata.name, ips: [.status.podIPs[]?.ip]}}]'"))
    ip4 = {i["n"]: a for i in items for a in i["ips"] if ":" not in a}
    ip6 = {i["n"]: a for i in items for a in i["ips"] if ":" in a}
    return ip4, ip6


def pod_cidrs():
    out = json.loads(alpha.succeed(f"{KUBECTL} get ciliumpodippools -o json | jq -c '[.items[].spec | (.ipv4.cidrs // []), (.ipv6.cidrs // [])] | flatten'"))
    return [c for c in out if ":" not in c], [c for c in out if ":" in c]


def mon_matrix(tag, ip4, ip6, names=("metrics-beta", "plain-beta", "metrics-alpha", "plain-alpha", "metrics-gamma"), ports=(8080, 8081)):
    row = {}
    for name in names:
        for port in ports:
            row[f"{name}:{port}"] = rc_of(mon, f"http://{ip4[name]}:{port}/")
            if name in ip6:
                row[f"{name}:{port} v6"] = rc_of(mon, f"http://[{ip6[name]}]:{port}/")
    rc, _ = mon.execute(f"ping -c 1 -W 1 {ip4['metrics-beta']} >/dev/null 2>&1")
    row["metrics-beta icmp"] = rc
    finding(f"{tag}: mon -> pods (curl rc: 0 answered, 7 refused, 28 dropped)", row)
    return row


def controls(tag, ip4):
    row = {
        "pod client-gamma -> plain-beta:8081": pod_wget("client-gamma", f"http://{ip4['plain-beta']}:8081/"),
        "pod client-alpha -> metrics-beta:8080": pod_wget("client-alpha", f"http://{ip4['metrics-beta']}:8080/"),
        "alpha host -> plain-beta:8081": code(alpha, f"http://{ip4['plain-beta']}:8081/"),
        "outside -> metrics-beta:8080 (must stay 28)": code(outside, f"http://{ip4['metrics-beta']}:8080/"),
        "outside -> plain-beta:8080 (must stay 28)": code(outside, f"http://{ip4['plain-beta']}:8080/"),
    }
    finding(f"{tag}: controls", row)


def fw_row(m, rule):
    return sh(m, f"nft add rule inet nixos-fw input-allow {rule} accept && echo ok")
