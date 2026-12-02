# Part "monitoring" (run S): a real stack on `mon` (Prometheus,
# Alertmanager, Grafana, node exporter), node exporters on the nodes, and
# an agent in the cluster that pushes. Step 1 (push, no cluster
# credential on mon) and step 2 (mon scrapes pods directly).
PROM = "http://127.0.0.1:9090"


def q(expr):
    """an instant query on mon's Prometheus: a list of (labels, value)"""
    rc, out = mon.execute(f"curl -s --max-time 5 -G {PROM}/api/v1/query --data-urlencode 'query={expr}'")
    try:
        res = json.loads(out)["data"]["result"]
    except (ValueError, KeyError):
        return f"rc={rc} {out[:200]}"
    return [({k: v for k, v in r["metric"].items() if k in ("job", "instance", "pod", "namespace", "alertname")}, r["value"][1]) for r in res][:12]


with subtest("M0: setup"):
    boot()
    ip4, ip6 = pods_up(extra_ns=("other", "monitoring"))
    POD4, POD6 = pod_cidrs()
    for c in POD4:
        outside.execute(f"ip route add {c} via {underlay['beta']}")
    for u in ["prometheus", "alertmanager", "grafana", "prometheus-node-exporter"]:
        mon.wait_for_unit(f"{u}.service", timeout=300)
    for m in cluster:
        m.wait_for_unit("prometheus-node-exporter.service", timeout=300)
    finding("M0 listeners on mon", sh(mon, "ss -ltnH | awk '{print $4}' | grep -E ':(9090|9093|3000|9100)$' | sort | tr '\\n' ' '"))
    finding("M0 mon's memory (MiB): prometheus, alertmanager, grafana", sh(mon, "for u in prometheus alertmanager grafana; do echo $(( $(systemctl show $u -p MemoryCurrent --value) / 1048576 )); done | tr '\\n' ' '"))

with subtest("M1: node targets (direction A): static targets, one row per node"):
    time.sleep(15)
    finding("M1 before the rows: up{job=node}", q('up{job="node"}'))
    for m in cluster:
        fw_row(m, f"ip saddr {MON4} tcp dport 9100")
    time.sleep(15)
    finding("M1 with the rows: up{job=node}", q('up{job="node"}'))
    finding("M1 a node metric through the stack", q('count by (instance) (node_cpu_seconds_total{mode="idle"})'))
    finding("M1 control: outside -> beta :9100", code(outside, f"http://{underlay['beta']}:9100/metrics"))
    finding("M1 control: a pod -> beta :9100 (no row for pods)", pod_wget("client-gamma", f"http://{fabric['beta']['ipv4']}:9100/metrics"))

with subtest("M2: Alertmanager and Grafana on the host"):
    finding("M2 the always-firing rule", q('ALERTS{alertname="ProbeAlways"}'))
    mon.wait_until_succeeds("curl -s http://127.0.0.1:9093/api/v2/alerts | jq -e 'map(select(.labels.alertname == \"ProbeAlways\")) | length > 0'", timeout=120)
    finding("M2 Alertmanager holds the alert", sh(mon, "curl -s http://127.0.0.1:9093/api/v2/alerts | jq -c '[.[] | {a: .labels.alertname, s: .status.state}]'"))
    rc, out = mon.execute("for i in $(seq 1 60); do curl -sf --max-time 3 http://127.0.0.1:3000/api/health && break; sleep 2; done 2>&1")
    finding("M2 Grafana health", f"rc={rc} " + " ".join(out.split())[:200])
    finding("M2 Grafana unit", sh(mon, "systemctl is-active grafana; journalctl -u grafana --no-pager -o cat | tail -n 3 | cut -c1-200"))
    finding("M2 Grafana's datasource answers a query", sh(mon, "curl -s -u admin:admin 'http://127.0.0.1:3000/api/datasources/proxy/uid/prom/api/v1/query?query=count(up)' | cut -c1-200"))
    finding("M2 control: Grafana, Prometheus and Alertmanager from another member (no row)", {
        "beta -> mon :3000": code(beta, f"http://{MON4}:3000/api/health"),
        "beta -> mon :9090": code(beta, f"http://{MON4}:9090/-/ready"),
        "beta -> mon :9093": code(beta, f"http://{MON4}:9093/-/ready"),
        "outside -> mon :9090 (underlay)": code(outside, f"http://{underlay['mon']}:9090/-/ready"),
    })

with subtest("M3: push (step 1): an agent in the cluster writes to mon"):
    masq_agent("M3", ["10.0.0.0/8", "192.168.77.0/24", "fd10::/16", "fd00:77::/64"])
    fw_row(mon, f"ip saddr {{ {', '.join(POD4)} }} tcp dport 9090")
    hs = host_service_policy("remote-write", 9090, "clan.lol/to-remote-write")
    finding("M3 the egress deny", kube_try(hs))
    alpha.succeed(f"{KUBECTL} label namespace monitoring clan.lol/to-remote-write=allow --overwrite")
    conf = {
        "global": {"scrape_interval": "5s", "external_labels": {"cluster": DISTRO}},
        "scrape_configs": [
            {"job_name": "agent", "static_configs": [{"targets": ["127.0.0.1:9090"]}]},
            {"job_name": "kubernetes-pods", "kubernetes_sd_configs": [{"role": "pod"}],
             "relabel_configs": [
                 {"source_labels": ["__meta_kubernetes_pod_label_clan_lol_scrape"], "action": "keep", "regex": "true"},
                 {"source_labels": ["__meta_kubernetes_pod_container_port_number"], "action": "keep", "regex": "9090|"},
                 {"source_labels": ["__meta_kubernetes_namespace"], "target_label": "namespace"},
                 {"source_labels": ["__meta_kubernetes_pod_name"], "target_label": "pod"},
             ]},
            {"job_name": "kubelet", "scheme": "https", "kubernetes_sd_configs": [{"role": "node"}],
             "tls_config": {"insecure_skip_verify": True}, "authorization": {"credentials_file": "/var/run/secrets/kubernetes.io/serviceaccount/token"}},
        ],
        "remote_write": [{"url": f"http://{MON4}:9090/api/v1/write"}],
    }
    for o in [
        {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "agent", "namespace": "monitoring"}},
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "probe-agent"},
         "rules": [{"apiGroups": [""], "resources": ["pods", "nodes", "nodes/metrics"], "verbs": ["get", "list", "watch"]}, {"nonResourceURLs": ["/metrics"], "verbs": ["get"]}]},
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "probe-agent"},
         "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "probe-agent"}, "subjects": [{"kind": "ServiceAccount", "name": "agent", "namespace": "monitoring"}]},
        {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "agent", "namespace": "monitoring"}, "data": {"prometheus.yml": json.dumps(conf)}},
        {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "agent", "namespace": "monitoring", "labels": {"app": "agent", "clan.lol/scrape": "true"}},
         "spec": {"nodeName": "gamma", "serviceAccountName": "agent", "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
                  "volumes": [{"name": "conf", "configMap": {"name": "agent"}}],
                  "containers": [{"name": "c", "image": "prom-agent:probe", "imagePullPolicy": "Never",
                                  "command": ["prometheus", "--agent", "--config.file=/etc/prom/prometheus.yml", "--storage.agent.path=/tmp/agent", "--web.listen-address=:9090"],
                                  "ports": [{"containerPort": 9090}], "volumeMounts": [{"name": "conf", "mountPath": "/etc/prom"}]}]}},
    ]:
        finding(f"M3 apply {o['kind']}", kube_try(o))
    rc, out = alpha.execute(f"{KUBECTL} -n monitoring wait --for=condition=Ready pod/agent --timeout=180s 2>&1")
    finding("M3 the agent pod", f"rc={rc} {out.strip()[:200]} " + sh(alpha, f"{KUBECTL} -n monitoring get pod agent -o wide --no-headers | tr -s ' '"))
    time.sleep(40)
    finding("M3 the agent's log (tail)", sh(alpha, f"{KUBECTL} -n monitoring logs agent --tail=6 | cut -c1-260", 1800))
    finding("M3 on mon: the agent's own series (pushed)", q('up{job="agent"}'))
    finding("M3 on mon: pods found in the cluster and pushed", q('up{job="kubernetes-pods"}'))
    finding("M3 on mon: kubelets scraped inside the cluster with the agent's own token, pushed", q('up{job="kubelet"}'))
    finding("M3 on mon: container metrics by node", q('count by (instance) (kubelet_running_pods)'))
    finding("M3 who mon's Prometheus saw writing (peers of established connections to :9090)", sh(mon, "ss -tnH state established '( sport = :9090 )' | tr -s ' ' | cut -d' ' -f4 | sed -E 's/:[0-9]+$//' | sort -u | tr '\\n' ' '"))
    finding("M3 control: an unlabelled namespace cannot write", pod_wget("client-gamma", f"http://{MON4}:9090/-/ready"))
    finding("M3 control: mon holds no cluster credential", sh(mon, "ls /etc/rancher 2>&1 | head -n 1; ls /var/lib/prometheus2 | tr '\\n' ' '"))
    finding("M3 cost: the agent in the cluster", q('process_resident_memory_bytes{job="agent"} / 1048576'))
    finding("M3 cost: the agent's CPU (cores)", q('rate(process_cpu_seconds_total{job="agent"}[1m])'))
    finding("M3 cost: the agent's active series", q('prometheus_agent_active_series{job="agent"}'))

with subtest("M4: push survives an outage of mon"):
    mon.succeed("systemctl stop prometheus.service")
    time.sleep(45)
    mon.succeed("systemctl start prometheus.service")
    mon.wait_until_succeeds(f"curl -s {PROM}/-/ready | grep -i ready >/dev/null", timeout=120)
    time.sleep(40)
    finding("M4 samples of the agent's series in the last 2 min (5 s interval: 24 if nothing was lost)", q('count_over_time(up{job="agent"}[2m])'))
    finding("M4 samples of a node series in the last 2 min (pulled by mon itself: the gap stays)", q('count_over_time(up{job="node",instance=~".*77.2:9100"}[2m])'))

with subtest("M5: direct scrape (step 2): mon pulls a pod"):
    a4, a6 = pod_ips()
    put(mon, "/run/prom-targets/pods.json", json.dumps([{"targets": [f"{a4['agent']}:9090", f"{a4['plain-beta']}:8080"], "labels": {"via": "direct"}}]))
    time.sleep(20)
    finding("M5 before the scrape objects: up{job=pods-direct}", q('up{job="pods-direct"}'))
    for o in scrape_policies([9090]):
        finding(f"M5 apply {o['metadata']['name']}", kube_try(o))
    time.sleep(25)
    finding("M5 with the scrape objects: up{job=pods-direct} (wanted: the agent 1, the unlabelled pod 0)", q('up{job="pods-direct"}'))
    finding("M5 what direct scrape still lacks: discovery needs the API", sh(mon, f"curl -sk --max-time 3 -o /dev/null -w '%{{http_code}}' https://{fabric['alpha']['ipv4']}:6443/version; echo \" rc=$?\""))
    finding("M5 cost: mon's Prometheus", q('process_resident_memory_bytes{job="prometheus"} / 1048576'))
    finding("M5 mon's memory at the end (MiB): prometheus, alertmanager, grafana", sh(mon, "for u in prometheus alertmanager grafana; do echo $(( $(systemctl show $u -p MemoryCurrent --value) / 1048576 )); done | tr '\\n' ' '"))
    controls("M5", ip4)
