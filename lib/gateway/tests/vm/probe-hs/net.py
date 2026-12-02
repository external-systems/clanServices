# Part "net" (run S): the host-services design end to end, with a scraper
# at `member` level, both address families, the policies as files.


def seen_by_outside(tag, src_pod):
    outside.execute("rm -f /tmp/o.txt; (timeout 8 tcpdump -ni any -c 2 'tcp port 9999' > /tmp/o.txt 2>&1 &)")
    time.sleep(1)
    pod_wget(src_pod, f"http://{underlay['outside']}:9999/")
    time.sleep(2)
    finding(f"{tag}: {src_pod} -> outside :9999, the source outside saw", sh(outside, "grep -E ' IP ' /tmp/o.txt | head -n 1 | awk '{print $5}'"))


def to_mon(tag, ip4, ip6):
    row = {}
    for src in ["client-beta", "client-alpha", "client-gamma"]:
        row[f"{src} ({ip4[src]}) v4"] = pod_wget(src, f"http://{MON4}:9100/")
        row[f"{src} ({ip6.get(src)}) v6"] = pod_wget(src, f"http://[{MON6}]:9100/")
    finding(f"{tag}: pods -> mon :9100 (the answer names the source mon saw)", row)


with subtest("S0: setup"):
    boot()
    ip4, ip6 = pods_up()
    POD4, POD6 = pod_cidrs()
    finding("S0 pods", {"v4": ip4, "v6": ip6})
    finding("S0 pod CIDRs", {"v4": POD4, "v6": POD6})
    for m in [beta, mon]:
        for port in [9100, 9101]:
            m.succeed(f"systemd-run --unit=who{port} python3 /etc/who.py {m.name}-{port} :: {port}")
    for m in [beta, mon]:
        m.wait_until_succeeds("curl -s --max-time 2 http://127.0.0.1:9100/ | grep . >/dev/null", timeout=60)
    for c in POD4:
        outside.execute(f"ip route add {c} via {underlay['beta']}")
    UDEV = beta.succeed(f"ip -o -4 addr show | grep -F '{underlay['beta']}/' | cut -d' ' -f2").strip()
    finding("S0 underlay link of a node", UDEV)

with subtest("S1: today, a member with pod routes"):
    drops_start("beta")
    time.sleep(2)
    mon_matrix("S1 today", ip4, ip6)
    time.sleep(12)
    finding("S1 cilium drops on beta that name mon", drops_read("beta", MON4))
    finding("S1 mon -> a ClusterIP route", sh(mon, "ip route get 10.2.0.10 | head -n 1"))

with subtest("S2: the three scrape objects, the scraper at member level"):
    objs = scrape_policies([8080])
    for o in objs:
        finding(f"S2 apply {o['metadata']['name']}", kube_try(o))
    time.sleep(10)
    mon_matrix("S2 three objects (wanted: metrics-*:8080 = 0, all else 28)", ip4, ip6)
    controls("S2", ip4)

with subtest("S3: the underlay link as a Cilium device (so a masquerade toward the outside exists)"):
    devs = alpha.succeed(f"{KUBECTL} -n kube-system get cm cilium-config -o jsonpath='{{.data.devices}}'").strip()
    cilium_config("S3", {"devices": devs + " " + UDEV})
    finding("S3 devices", sh(alpha, f"{KUBECTL} -n kube-system get cm cilium-config -o jsonpath='{{.data.devices}}'"))
    seen_by_outside("S3 before ip-masq-agent", "client-beta")
    fw_row(mon, f"ip saddr {{ {', '.join(POD4)} }} tcp dport 9100")
    fw_row(mon, f"ip6 saddr {{ {', '.join(POD6)} }} tcp dport 9100")
    mon.execute("rm -f /tmp/s3.pcap; (timeout 30 tcpdump -U -ni any -c 40 -w /tmp/s3.pcap 'tcp port 9100' >/dev/null 2>&1 &)")
    time.sleep(1)
    to_mon("S3 before ip-masq-agent", ip4, ip6)
    time.sleep(3)
    finding("S3 SYN sources mon saw", sh(mon, "tcpdump -nn -r /tmp/s3.pcap 2>/dev/null | grep -F 'Flags [S]' | awk '{print $5}' | sed -E 's/\\.[0-9]+$//' | sort | uniq -c | tr '\\n' ';'", 1500))

with subtest("S4: pods keep their address toward members (ip-masq-agent, both families)"):
    masq_agent("S4", ["10.0.0.0/8", "192.168.77.0/24", "fd10::/16", "fd00:77::/64"])
    finding("S4 ipmasq map on beta", agent("beta", "cilium-dbg bpf ipmasq list").replace("\n", " "))
    to_mon("S4 with ip-masq-agent", ip4, ip6)
    finding("S4 control: a pod -> mon :9101 (no row)", pod_wget("client-beta", f"http://{MON4}:9101/"))
    seen_by_outside("S4 with ip-masq-agent (must stay the node's address)", "client-beta")
    mon_matrix("S4 after the agents restarted twice (wanted as S2)", ip4, ip6)
    controls("S4", ip4)

with subtest("S5: pods -> a host service, two gates, both families"):
    B4, B6 = fabric["beta"]["ipv4"], fabric["beta"]["ipv6"]
    finding("S5 default: client-gamma -> beta :9100", pod_wget("client-gamma", f"http://{B4}:9100/"))
    fw_row(beta, f"ip saddr {{ {', '.join(POD4)} }} tcp dport 9100")
    fw_row(beta, f"ip6 saddr {{ {', '.join(POD6)} }} tcp dport 9100")
    finding("S5 the row only: client-gamma -> beta :9100", pod_wget("client-gamma", f"http://{B4}:9100/"))
    hs = host_service_policy("who", 9100, "clan.lol/to-who")
    finding("S5 apply the egress deny", kube_try(hs))
    alpha.succeed(f"{KUBECTL} label namespace other clan.lol/to-who=allow --overwrite")
    alpha.succeed(f"{KUBECTL} label pod client-gamma clan.lol/to-who=allow --overwrite")
    t0 = time.time()
    first = None
    while time.time() - t0 < 60:
        if pod_wget("client-other", f"http://{B4}:9100/", ns="other").startswith("rc=0"):
            first = round(time.time() - t0, 1)
            break
        time.sleep(1)
    finding("S5 seconds from the namespace label to the first answer", first)
    time.sleep(5)
    row = {}
    for fam, b, mm in [("v4", B4, MON4), ("v6", f"[{B6}]", f"[{MON6}]")]:
        row[f"default/client-alpha -> beta {fam} (wanted: refused)"] = pod_wget("client-alpha", f"http://{b}:9100/")
        row[f"default/client-beta -> beta, its own node {fam} (wanted: refused)"] = pod_wget("client-beta", f"http://{b}:9100/")
        row[f"default/client-beta -> mon {fam} (wanted: refused)"] = pod_wget("client-beta", f"http://{mm}:9100/")
        row[f"default/client-gamma, POD label only -> beta {fam} (wanted: refused)"] = pod_wget("client-gamma", f"http://{b}:9100/")
        row[f"other/client-other -> beta {fam} (wanted: answered)"] = pod_wget("client-other", f"http://{b}:9100/", ns="other")
        row[f"other/client-other -> mon {fam} (wanted: answered)"] = pod_wget("client-other", f"http://{mm}:9100/", ns="other")
    row["control: other/client-other -> beta :9101 (no row)"] = pod_wget("client-other", f"http://{B4}:9101/", ns="other")
    row["control: default/client-gamma -> metrics-beta:8080"] = pod_wget("client-gamma", f"http://{ip4['metrics-beta']}:8080/")
    row["control: default/client-gamma -> the API Service"] = sh(alpha, f"{in_pod('client-gamma')} sh -c 'nc -w 3 -z kubernetes.default.svc 443; echo rc=$?'")
    row["control: outside -> beta :9100 (underlay)"] = code(outside, f"http://{underlay['beta']}:9100/")
    finding("S5 two gates", row)

with subtest("S6: mon scrapes node targets, both families"):
    fw_row(beta, f"ip saddr {MON4} tcp dport {{ 9101, 10250 }}")
    fw_row(beta, f"ip6 saddr {MON6} tcp dport {{ 9101, 10250 }}")
    row = {
        "mon -> beta :9101 v4": code(mon, f"http://{B4}:9101/"),
        "mon -> beta :9101 v6": code(mon, f"http://[{B6}]:9101/"),
        "mon -> beta kubelet v4 (HTTP code)": sh(mon, f"curl -sk --max-time 3 -o /dev/null -w '%{{http_code}}' https://{B4}:10250/metrics"),
        "mon -> beta kubelet v6 (HTTP code)": sh(mon, f"curl -gsk --max-time 3 -o /dev/null -w '%{{http_code}}' 'https://[{B6}]:10250/metrics'"),
        "control: mon -> beta :9100 (pods' row only)": code(mon, f"http://{B4}:9100/"),
        "control: mon -> alpha API :6443": sh(mon, f"curl -sk --max-time 3 -o /dev/null -w '%{{http_code}}' https://{fabric['alpha']['ipv4']}:6443/version; echo \" rc=$?\""),
        "control: mon -> gamma :9101 (no row)": code(mon, f"http://{fabric['gamma']['ipv4']}:9101/"),
    }
    finding("S6 node targets", row)

with subtest("S7: the policies as files on every node (static-cnp-path), no API objects"):
    files = objs + [hs]
    for m in cluster:
        m.succeed("mkdir -p /var/lib/clan-cnp")
        for o in files:
            put(m, f"/var/lib/clan-cnp/{o['metadata']['name']}.yaml", json.dumps(o))
    cilium_config("S7", {"static-cnp-path": "/var/lib/clan-cnp"}, [
        {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "clan-cnp", "hostPath": {"path": "/var/lib/clan-cnp", "type": "Directory"}}},
        {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"name": "clan-cnp", "mountPath": "/var/lib/clan-cnp", "readOnly": True}},
    ])
    for o in files:
        finding(f"S7 delete the API object {o['metadata']['name']}", sh(alpha, f"{KUBECTL} delete ccnp {o['metadata']['name']}"))
    time.sleep(15)
    finding("S7 API objects left", sh(alpha, f"{KUBECTL} get ccnp -o name | tr '\\n' ' '"))
    finding("S7 beta's policy sources", agent("beta", "cilium-dbg policy get").replace("\n", " ")[:600])
    mon_matrix("S7 files only (wanted as S2)", ip4, ip6)
    controls("S7", ip4)
    finding("S7 files only: egress deny", {
        "default/client-alpha -> beta :9100 (wanted: refused)": pod_wget("client-alpha", f"http://{B4}:9100/"),
        "other/client-other -> beta :9100 (wanted: answered)": pod_wget("client-other", f"http://{B4}:9100/", ns="other"),
    })
    # an agent restart: is the guard there from the first moment?
    alpha.execute(f"{KUBECTL} -n kube-system delete {cil('beta')} --wait=false")
    hits = {"plain-beta:8080 from mon": 0, "plain-beta:8080 from outside": 0, "metrics-beta:8080 from mon": 0}
    tries = 0
    end = time.time() + 60
    while time.time() < end:
        tries += 1
        hits["plain-beta:8080 from mon"] += rc_of(mon, f"http://{ip4['plain-beta']}:8080/") == 0
        hits["plain-beta:8080 from outside"] += rc_of(outside, f"http://{ip4['plain-beta']}:8080/") == 0
        hits["metrics-beta:8080 from mon"] += rc_of(mon, f"http://{ip4['metrics-beta']}:8080/") == 0
    finding(f"S7 beta's agent restarts, {tries} rounds in 60 s: answers (the first two must be 0)", hits)
    time.sleep(30)
    finding("S7 API objects 2 min later (did anything put the guard back?)", sh(alpha, f"{KUBECTL} get ccnp -o name | tr '\\n' ' '"))

with subtest("S8: narrow other nodes (remote-node) only"):
    for name, port in [("probe-ok", 8080), ("probe-other", 8081)]:
        spec = {"nodeName": "gamma", "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
                "containers": [{"name": "c", "image": "busybox:1.36.1", "command": ["sh", "-c", TWO],
                                "readinessProbe": {"httpGet": {"path": "/", "port": port}, "periodSeconds": 2, "failureThreshold": 2}}]}
        kube_try({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": "default", "labels": {"app": "k26"}}, "spec": spec})
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/probe-ok pod/probe-other --timeout=30s", timeout=180)
    k4, _ = pod_ips()
    finding("S8 apply", ccnp("clan-k26", {
        "description": "probe: other nodes reach these pods on 8080 only",
        "endpointSelector": {"matchLabels": {"app": "k26"}},
        "enableDefaultDeny": NODENY,
        "ingressDeny": [{"fromEntities": ["remote-node"], "toPorts": [{"ports": port_gaps([8080])}]}],
    }))
    time.sleep(20)
    finding("S8 other nodes narrowed to 8080", {
        "alpha host (remote-node) -> probe-ok:8080": code(alpha, f"http://{k4['probe-ok']}:8080/"),
        "alpha host (remote-node) -> probe-ok:8081 (wanted: 28)": code(alpha, f"http://{k4['probe-ok']}:8081/"),
        "gamma host (host) -> probe-ok:8081": code(gamma, f"http://{k4['probe-ok']}:8081/"),
        "pod client-beta -> probe-ok:8081": pod_wget("client-beta", f"http://{k4['probe-ok']}:8081/"),
        "the API server's proxy -> probe-ok:8080": sh(alpha, f"{KUBECTL} get --raw /api/v1/namespaces/default/pods/probe-ok:8080/proxy/ --request-timeout=5s | head -c 60"),
        "the API server's proxy -> probe-ok:8081 (a webhook's path)": sh(alpha, f"{KUBECTL} get --raw /api/v1/namespaces/default/pods/probe-ok:8081/proxy/ --request-timeout=5s | head -c 120"),
        "Ready after 20 s": sh(alpha, f"{KUBECTL} get pods -l app=k26 -o json | jq -c '[.items[] | {{n: .metadata.name, ready: (.status.conditions[] | select(.type == \"Ready\") | .status)}}]'"),
        "the API server's identity on gamma": agent("gamma", f"cilium-dbg ip list | grep -F '{fabric['alpha']['ipv4']}/' | head -n 2").replace("\n", " "),
    })
