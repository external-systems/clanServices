# Part "coexist" (run S): Docker started at boot on kube nodes (alpha the
# spine and server, beta a leaf), host sockets, Services and admission.
RUN_WEB = "sh -c 'mkdir -p /w && echo beta-docker > /w/index.html && exec httpd -f -p 8080 -h /w'"


def docker_state(tag):
    for m in cluster:
        finding(f"{tag}: {m.name}", sh(m, "echo docker=$(systemctl is-active docker.service); echo ip_forward=$(sysctl -n net.ipv4.ip_forward); nft list chain ip filter FORWARD 2>/dev/null | grep -E 'policy' | tr -s ' '; echo docker-rules=$(nft list table ip filter 2>/dev/null | grep -c DOCKER); ip -br addr show docker0 2>/dev/null | tr -s ' '; echo forward-hooks=$(nft list ruleset | grep -E 'hook forward' | tr -s ' ' | tr '\n' ';')", 1500).replace("\n", " | "))


def health(tag, ip4):
    row = {
        "nodes Ready": sh(alpha, f"{KUBECTL} get nodes --no-headers | grep -c ' Ready '"),
        "BGP sessions Established on alpha": sh(alpha, "vtysh -c 'show bgp summary json' | jq '[.. | objects | select(has(\"state\")) | .state] | map(select(. == \"Established\")) | length'"),
    }
    for src, dst in [("client-alpha", "plain-beta"), ("client-beta", "plain-gamma"), ("client-gamma", "plain-alpha"), ("client-beta", "plain-beta")]:
        row[f"pod {src} -> {dst}:8080"] = pod_wget(src, f"http://{ip4[dst]}:8080/")
    row["mon -> gamma :9100 (through the spine alpha)"] = code(mon, f"http://{fabric['gamma']['ipv4']}:9100/")
    row["mon -> beta :9100"] = code(mon, f"http://{fabric['beta']['ipv4']}:9100/")
    row["outside -> plain-beta:8080 (must stay 28)"] = code(outside, f"http://{ip4['plain-beta']}:8080/")
    finding(f"{tag}: health", row)


def reach(tag, port, ip4, host4=None):
    b4 = host4 or fabric["beta"]["ipv4"]
    finding(f"{tag}: who reaches beta :{port}", {
        "outside (underlay address)": code(outside, f"http://{underlay['beta']}:{port}/"),
        "mon (fabric address)": code(mon, f"http://{b4}:{port}/"),
        "alpha host (fabric address)": code(alpha, f"http://{b4}:{port}/"),
        "pod client-gamma (fabric address)": pod_wget("client-gamma", f"http://{b4}:{port}/"),
        "pod client-beta, its own node": pod_wget("client-beta", f"http://{b4}:{port}/"),
    })


with subtest("C0: boot with Docker enabled on alpha and beta"):
    boot()
    ip4, ip6 = pods_up()
    POD4, POD6 = pod_cidrs()
    finding("C0 pods", ip4)
    docker_state("C0 after boot")
    for m in [alpha, beta]:
        finding(f"C0 start order on {m.name} (monotonic us)", sh(m, f"for u in docker {SERVER_UNIT if m is alpha else AGENT_UNIT} frr ifstate; do echo $u=$(systemctl show $u.service -p ActiveEnterTimestampMonotonic --value); done | tr '\\n' ' '"))
        finding(f"C0 docker on {m.name}", sh(m, "docker info 2>/dev/null | grep -E 'Server Version|Storage Driver|Cgroup Driver|Firewall' | tr -s ' ' | tr '\\n' ';'; docker network inspect bridge -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'"))
    for m in [beta, gamma, mon]:
        m.succeed(f"systemd-run --unit=who9100 python3 /etc/who.py {m.name}-9100 :: 9100")
    beta.succeed("systemd-run --unit=who9101 python3 /etc/who.py beta-9101 :: 9101")
    for m in [beta, gamma]:
        fw_row(m, "ip saddr 192.168.77.0/24 tcp dport { 9100, 9101, 31000 }")
    for c in POD4:
        outside.execute(f"ip route add {c} via {underlay['beta']}")
    time.sleep(3)
    health("C0", ip4)

with subtest("C1: a container with a published port on a kube node"):
    finding("C1 load", sh(beta, "docker load -i /etc/busybox.tar | tail -n 1"))
    finding("C1 run -p 8085:8080", sh(beta, f"docker run -d --name web -p 8085:8080 busybox:1.36.1 {RUN_WEB} | cut -c1-12"))
    time.sleep(3)
    reach("C1 published on every address, no firewall row", 8085, ip4)
    finding("C1 beta's nixos-fw has a row for 8085", sh(beta, "nft list table inet nixos-fw | grep -c 8085"))
    finding("C1 run -p <fabric address>:8086:8080", sh(beta, f"docker run -d --name web2 -p {fabric['beta']['ipv4']}:8086:8080 busybox:1.36.1 {RUN_WEB} | cut -c1-12"))
    time.sleep(3)
    reach("C1 published on the fabric address only, no firewall row", 8086, ip4)
    # the gate docker leaves to the admin: DOCKER-USER
    finding("C1 where the fabric senders die: drop counters on beta", sh(beta, "nft list ruleset | grep -E 'counter packets [1-9].*(drop|reject)' | tr -s ' ' | head -n 12 | tr '\\n' ';'", 2500))
    finding("C1 DOCKER-USER before", sh(beta, "nft list chain ip filter DOCKER-USER | tr -s ' ' | tr '\\n' ';'"))
    finding("C1 DOCKER-USER: only pods reach the published ports", sh(beta, " && ".join(f"nft insert rule ip filter DOCKER-USER ct original proto-dst {p} ip saddr != {POD4[0]} counter drop" for p in [8085, 8086]) + " && echo ok"))
    reach("C1 8085 with the DOCKER-USER rule (wanted: pods only)", 8085, ip4)
    reach("C1 8086 with the DOCKER-USER rule (wanted: pods only)", 8086, ip4)
    # a gate that does not depend on Docker's own chains: an nft table of ours
    finding("C1 run -p 8088:8080 (no DOCKER-USER rule for it)", sh(beta, f"docker run -d --name web4 -p 8088:8080 busybox:1.36.1 {RUN_WEB} | cut -c1-12"))
    time.sleep(3)
    finding("C1 8088 open again: outside -> beta :8088", code(outside, f"http://{underlay['beta']}:8088/"))
    put(beta, "/tmp/clan-docker.nft", "table inet clan-docker {\n chain containers {\n  type filter hook forward priority -10; policy accept;\n  iifname \"docker0\" accept\n  iifname \"br-*\" accept\n  oifname \"docker0\" ct state new counter drop comment \"no new connection into a container network\"\n  oifname \"br-*\" ct state new counter drop comment \"no new connection into a container network\"\n }\n}")
    finding("C1 load our own table: nothing new enters a container network", sh(beta, "nft -f /tmp/clan-docker.nft && echo ok; nft list table inet clan-docker | grep -c drop"))
    finding("C1 with our table", {
        "outside -> beta :8088 (wanted: 28)": code(outside, f"http://{underlay['beta']}:8088/"),
        "beta itself -> 127.0.0.1:8088": code(beta, "http://127.0.0.1:8088/"),
        "the container -> outside :9999 (7 = reached, the port is closed there)": sh(beta, f"docker exec web4 sh -c 'nc -w 3 {underlay['outside']} 9999 </dev/null; echo rc=$?'"),
        "counter": sh(beta, "nft list table inet clan-docker | grep -oE 'packets [0-9]+'"),
    })
    # the daemon's default bind address (alpha: daemon.settings.ip = 127.0.0.1)
    finding("C1 alpha: load", sh(alpha, "docker load -i /etc/busybox.tar | tail -n 1"))
    finding("C1 alpha: run -p 8089:8080 under ip = 127.0.0.1", sh(alpha, f"docker run -d --name web5 -p 8089:8080 busybox:1.36.1 {RUN_WEB} | cut -c1-12; sleep 2; ss -ltnH | tr -s ' ' | cut -d' ' -f4 | grep -E ':8089$' | tr '\\n' ' '; docker port web5"))
    finding("C1 alpha: who reaches :8089", {
        "outside (underlay address)": code(outside, f"http://{underlay['alpha']}:8089/"),
        "alpha itself, loopback": code(alpha, "http://127.0.0.1:8089/"),
        "beta host (fabric address)": code(beta, f"http://{fabric['alpha']['ipv4']}:8089/"),
    })
    finding("C1 run --network host (port 8087)", sh(beta, "docker run -d --name web3 --network host busybox:1.36.1 sh -c 'mkdir -p /w && echo beta-docker-hostnet > /w/index.html && exec httpd -f -p 8087 -h /w' | cut -c1-12"))
    time.sleep(3)
    reach("C1 host network, no firewall row (wanted: nobody)", 8087, ip4)
    fw_row(beta, f"ip saddr {{ {', '.join(POD4)} }} tcp dport 8087")
    reach("C1 host network, a row for the pod CIDR (wanted: pods only)", 8087, ip4)

with subtest("C2: a container reaches the cluster"):
    finding("C2 Service metrics", kube_try({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "metrics", "namespace": "default"}, "spec": {"selector": {"app": "metrics"}, "ports": [{"port": 8080, "targetPort": 8080}]}}))
    time.sleep(3)
    cip = alpha.succeed(f"{KUBECTL} get svc metrics -o jsonpath='{{.spec.clusterIP}}'").strip()
    fw_row(mon, "ip saddr 192.168.77.0/24 tcp dport 9100")

    def from_container(url):
        rc, out = beta.execute(f"docker exec web wget -q -T 3 -O - '{url}' 2>&1")
        return f"rc={rc} {out.strip()[:60]}"

    def c2(tag):
        finding(f"C2 container (bridge network) on beta, {tag} ->", {
            "a pod on beta (unlabelled)": from_container(f"http://{ip4['plain-beta']}:8080/"),
            "a pod on gamma (unlabelled)": from_container(f"http://{ip4['plain-gamma']}:8080/"),
            "a ClusterIP": from_container(f"http://{cip}:8080/"),
            "mon :9100 (the answer names the source)": from_container(f"http://{MON4}:9100/"),
            "beta's own host service :9100": from_container(f"http://{fabric['beta']['ipv4']}:9100/"),
        })
        finding(f"C2 {tag}: drop counters on beta", sh(beta, "nft list ruleset | grep -E 'counter packets [1-9].*(drop|reject)' | tr -s ' ' | head -n 12 | tr '\\n' ';'", 2500))

    finding("C2 beta's rpfilter chain", sh(beta, "nft list chain inet nixos-fw rpfilter 2>&1 | tr -s ' ' | tr '\\n' ';'", 1500))
    c2("as built")
    finding("C2 allow docker0 past the reverse-path filter", sh(beta, "nft add rule inet nixos-fw rpfilter-allow iifname docker0 accept && echo ok"))
    c2("with the rpfilter exemption")
    finding("C2 a row for the bridge on beta's own host service", fw_row(beta, "iifname docker0 tcp dport 9100"))
    c2("with the rpfilter exemption and an input row")
    reach("C2 8085 again, with the rpfilter exemption", 8085, ip4)
    finding("C2 (first form, kept for the record) container ->", {
        "a pod on beta (unlabelled)": from_container(f"http://{ip4['plain-beta']}:8080/"),
        "a pod on gamma (unlabelled)": from_container(f"http://{ip4['plain-gamma']}:8080/"),
        "a ClusterIP": from_container(f"http://{cip}:8080/"),
        "mon :9100 (the answer names the source)": from_container(f"http://{MON4}:9100/"),
        "beta's own host service :9100": from_container(f"http://{fabric['beta']['ipv4']}:9100/"),
    })
    drops_start("gamma")
    time.sleep(2)
    from_container(f"http://{ip4['plain-gamma']}:8081/")
    time.sleep(12)
    finding("C2 how Cilium on gamma saw the container (trace or drop lines)", sh(alpha, "head -c 600 /tmp/drops-gamma.txt | tr '\\n' ';'"))

with subtest("C3: Docker networks that overlap the cluster's ranges"):
    gblock = ".".join(ip4["plain-gamma"].split(".")[:3]) + ".0/24"
    finding("C3 automatic pools: three new networks get", sh(beta, "for i in 1 2 3; do docker network create auto$i >/dev/null; docker network inspect auto$i -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'; done | tr '\\n' ' '; for i in 1 2 3; do docker network rm auto$i >/dev/null; done"))
    for name, subnet, what in [("clash-pods", gblock, "gamma's pod block"), ("clash-fabric", "192.168.77.0/24", "the fabric loopback pool"), ("clash-svc", cip.rsplit(".", 1)[0] + ".0/24", "a piece of the Service CIDR")]:
        finding(f"C3 docker network create --subnet {subnet} ({what})", sh(beta, f"docker network create --subnet {subnet} {name} | cut -c1-12; ip route show {subnet} | head -n 3 | tr '\\n' ';'"))
        time.sleep(8)
        finding(f"C3 with a Docker network on {what}", {
            "pod client-beta -> plain-gamma:8080": pod_wget("client-beta", f"http://{ip4['plain-gamma']}:8080/"),
            "beta host -> plain-gamma:8080": code(beta, f"http://{ip4['plain-gamma']}:8080/"),
            "pod client-alpha -> plain-beta:8080": pod_wget("client-alpha", f"http://{ip4['plain-beta']}:8080/"),
            "beta host -> mon :9100": code(beta, f"http://{MON4}:9100/"),
            "pod client-beta -> the ClusterIP": pod_wget("client-beta", f"http://{cip}:8080/"),
            "beta host -> the ClusterIP": code(beta, f"http://{cip}:8080/"),
            "beta's BGP sessions Established": sh(beta, "vtysh -c 'show bgp summary json' | jq '[.. | objects | select(has(\"state\")) | .state] | map(select(. == \"Established\")) | length'"),
            "node beta": sh(alpha, f"{KUBECTL} get node beta --no-headers | tr -s ' ' | cut -d' ' -f2"),
        })
        finding(f"C3 remove {name}", sh(beta, f"docker network rm {name}"))
        time.sleep(5)
    health("C3 after the overlapping networks are gone", ip4)

with subtest("C4: one address and port, a host socket and a Service"):
    lb = {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "clash", "namespace": "default"},
          "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Local", "selector": {"app": "metrics"},
                   "ports": [{"name": "a", "port": 9101, "targetPort": 8080, "nodePort": 31000}]}}
    beta.succeed("systemd-run --unit=who31000 python3 /etc/who.py beta-31000 :: 31000")
    time.sleep(2)
    finding("C4 before: alpha host -> beta", {"9101": code(alpha, f"http://{fabric['beta']['ipv4']}:9101/"), "31000": code(alpha, f"http://{fabric['beta']['ipv4']}:31000/"), "pod -> 31000": pod_wget("client-gamma", f"http://{fabric['beta']['ipv4']}:31000/")})
    finding("C4 a LoadBalancer Service: port 9101 (a host port), nodePort 31000 (a host port)", kube_create(lb))
    time.sleep(8)
    finding("C4 the Service", sh(alpha, f"{KUBECTL} get svc clash -o json | jq -c '{{ips: [.status.loadBalancer.ingress[]?.ip], ranges: .spec.loadBalancerSourceRanges}}'"))
    finding("C4 with the Service: who answers on beta", {
        "alpha host -> beta fabric :9101": code(alpha, f"http://{fabric['beta']['ipv4']}:9101/"),
        "alpha host -> beta underlay :9101": code(alpha, f"http://{underlay['beta']}:9101/"),
        "alpha host -> beta fabric :31000": code(alpha, f"http://{fabric['beta']['ipv4']}:31000/"),
        "alpha host -> beta underlay :31000": code(alpha, f"http://{underlay['beta']}:31000/"),
        "pod client-gamma -> beta fabric :31000": pod_wget("client-gamma", f"http://{fabric['beta']['ipv4']}:31000/"),
        "pod client-gamma -> beta fabric :9101": pod_wget("client-gamma", f"http://{fabric['beta']['ipv4']}:9101/"),
        "beta itself -> 127.0.0.1:31000": code(beta, "http://127.0.0.1:31000/"),
    })
    alpha.succeed(f"{KUBECTL} delete svc clash")

with subtest("C5: admission rules for host ports and host addresses"):
    finding("C5 policies before", sh(alpha, f"{KUBECTL} get validatingadmissionpolicy -o name | tr '\\n' ' '"))
    HOST_PORTS = "[9100, 9101, 8085, 8086, 8087, 31000]"
    HOST_ADDRS = "['172.16.9.10', 'fd00:9::10']"

    def vap(name, kinds, validations):
        a = kube_try({"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy", "metadata": {"name": name},
                      "spec": {"failurePolicy": "Fail", "matchConstraints": {"resourceRules": [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["CREATE", "UPDATE"], "resources": kinds}]},
                               "validations": validations}})
        b = kube_try({"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding", "metadata": {"name": name},
                      "spec": {"policyName": name, "validationActions": ["Deny"]}})
        return a + " | " + b

    finding("C5 apply clan-host-ports-services", vap("clan-host-ports-services", ["services"], [
        {"expression": f"!has(object.spec.ports) || !object.spec.ports.exists(p, has(p.nodePort) && p.nodePort in {HOST_PORTS})",
         "message": "clan-host-ports: this nodePort belongs to a host service"},
        {"expression": f"object.spec.type != 'LoadBalancer' || !has(object.spec.ports) || !object.spec.ports.exists(p, p.port in {HOST_PORTS})",
         "message": "clan-host-ports: this port belongs to a host service on the nodes; a LoadBalancer Service may get a node address"},
        {"expression": f"!has(object.spec.loadBalancerIP) || !(object.spec.loadBalancerIP in {HOST_ADDRS})",
         "message": "clan-host-ports: this address belongs to a host service"},
        {"expression": f"!has(object.metadata.annotations) || !('lbipam.cilium.io/ips' in object.metadata.annotations) || !object.metadata.annotations['lbipam.cilium.io/ips'].split(',').exists(a, a.trim() in {HOST_ADDRS})",
         "message": "clan-host-ports: this address belongs to a host service"},
    ]))
    finding("C5 apply clan-host-ports-pods", vap("clan-host-ports-pods", ["pods"], [
        {"expression": f"!object.spec.containers.exists(c, has(c.ports) && c.ports.exists(p, has(p.hostPort) && p.hostPort in {HOST_PORTS}))",
         "message": "clan-host-ports: this hostPort belongs to a host service"},
    ]))
    time.sleep(20)

    def svc(name, port, node_port=None, ann=None, lbip=None):
        p = {"name": "a", "port": port, "targetPort": 8080}
        if node_port:
            p["nodePort"] = node_port
        spec = {"type": "LoadBalancer", "externalTrafficPolicy": "Local", "selector": {"app": "metrics"}, "ports": [p]}
        if lbip:
            spec["loadBalancerIP"] = lbip
        return {"apiVersion": "v1", "kind": "Service", "metadata": {"name": name, "namespace": "default", "annotations": ann or {}}, "spec": spec}

    def hp(name, host_port):
        return {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": "kube-system"},
                "spec": {"nodeName": "gamma", "terminationGracePeriodSeconds": 1, "tolerations": [{"operator": "Exists"}],
                         "containers": [{"name": "c", "image": "busybox:1.36.1", "command": ["sh", "-c", "sleep infinity"], "ports": [{"containerPort": 8080, "hostPort": host_port}]}]}}

    finding("C5 Services", {
        "nodePort 31000 (wanted: refused)": kube_create(svc("r1", 8080, node_port=31000)),
        "LoadBalancer port 9101 (wanted: refused)": kube_create(svc("r2", 9101)),
        "lbipam address of a host service (wanted: refused)": kube_create(svc("r3", 8080, ann={"lbipam.cilium.io/ips": "172.16.1.7, 172.16.9.10"})),
        "loadBalancerIP of a host service (wanted: refused)": kube_create(svc("r4", 8080, lbip="fd00:9::10")),
        "control: port 8080, nodePort 31001 (wanted: created)": kube_create(svc("ok1", 8080, node_port=31001)),
        "control: lbipam another address (wanted: created)": kube_create(svc("ok2", 8081, ann={"lbipam.cilium.io/ips": "172.16.1.7"})),
        "control: ClusterIP port 9100 (wanted: created; a ClusterIP is no node address)": kube_create({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "ok3", "namespace": "default"}, "spec": {"selector": {"app": "metrics"}, "ports": [{"port": 9100, "targetPort": 8080}]}}),
    })
    finding("C5 pods in kube-system (Pod Security does not judge there)", {
        "hostPort 9100 (wanted: refused)": kube_create(hp("hp-bad", 9100)),
        "control: hostPort 9200 (wanted: created)": kube_create(hp("hp-ok", 9200)),
    })
    finding("C5 a pod in default with a hostPort (Pod Security)", kube_create({**hp("hp-default", 9200), "metadata": {"name": "hp-default", "namespace": "default"}}))
    alpha.execute(f"{KUBECTL} delete svc ok1 ok2 ok3 --ignore-not-found; {KUBECTL} -n kube-system delete pod hp-ok --ignore-not-found --wait=false")

with subtest("C6: restarts and a reboot with Docker on the node"):
    finding("C6 restart docker on beta", sh(beta, "systemctl restart docker.service && echo ok"))
    time.sleep(10)
    docker_state("C6 after a docker restart")
    health("C6 after a docker restart", ip4)
    finding("C6 restart the kube agent on beta", sh(beta, f"systemctl restart {AGENT_UNIT}.service && echo ok"))
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/beta --timeout=30s", timeout=300)
    time.sleep(15)
    finding("C6 containers after the agent restart", sh(beta, "docker ps --format '{{.Names}} {{.Status}}' | tr '\\n' ';'"))
    health("C6 after the kube agent restart", ip4)
    beta.shutdown()
    beta.start()
    beta.wait_for_unit("multi-user.target", timeout=600)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/beta --timeout=30s", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium --timeout=60s", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod --all -n default --timeout=60s", timeout=600)
    time.sleep(20)
    docker_state("C6 after beta's reboot")
    for m in [beta]:
        m.execute("systemd-run --unit=who9100b python3 /etc/who.py beta-9100 :: 9100")
        fw_row(m, "ip saddr 192.168.77.0/24 tcp dport { 9100, 9101, 31000 }")
    ip4, ip6 = pod_ips()
    time.sleep(3)
    health("C6 after beta's reboot", ip4)
    finding("C6 start order on beta after the reboot (monotonic us)", sh(beta, f"for u in docker {AGENT_UNIT} frr ifstate; do echo $u=$(systemctl show $u.service -p ActiveEnterTimestampMonotonic --value); done | tr '\\n' ' '"))
