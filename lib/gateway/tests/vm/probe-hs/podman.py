# Part "podman" (run V): Podman started at boot on kube nodes. alpha (the
# spine and server) has Podman only; beta (a leaf) has Podman AND Docker.
# beta also runs a declared container (virtualisation.oci-containers,
# host network, port 8090) and a rootless user (alice).
WEB = "sh -c 'mkdir -p /w && echo {} > /w/index.html && exec httpd -f -p 8080 -h /w'"
ALICE = "runuser -u alice -- env HOME=/home/alice XDG_RUNTIME_DIR=/run/user/$(id -u alice) sh -c 'cd /home/alice && {}'"
BGP_UP = "vtysh -c 'show bgp summary json' | jq '[.. | objects | select(has(\"state\")) | .state] | map(select(. == \"Established\")) | length'"


def state(tag):
    for m in [alpha, beta]:
        finding(f"{tag}: {m.name}", sh(m, "echo docker=$(systemctl is-active docker.service); echo podman-restart=$(systemctl is-enabled podman-restart.service 2>&1); echo ip_forward=$(sysctl -n net.ipv4.ip_forward); echo tables=$(nft list tables | tr '\\n' ';'); echo forward-hooks=$(nft list ruleset | grep -E 'hook forward' | tr -s ' ' | tr '\\n' ';'); ip -br addr | grep -E '^(podman|docker|br-)' | tr -s ' ' | tr '\\n' ';'", 1800).replace("\n", " | "))


def health(tag, ip4):
    row = {
        "nodes Ready": sh(alpha, f"{KUBECTL} get nodes --no-headers | grep -c ' Ready '"),
        "BGP sessions Established on alpha": sh(alpha, BGP_UP),
    }
    for src, dst in [("client-alpha", "plain-beta"), ("client-beta", "plain-gamma"), ("client-gamma", "plain-alpha"), ("client-beta", "plain-beta")]:
        row[f"pod {src} -> {dst}:8080"] = pod_wget(src, f"http://{ip4[dst]}:8080/")
    row["mon -> gamma :9100 (through the spine alpha)"] = code(mon, f"http://{fabric['gamma']['ipv4']}:9100/")
    row["mon -> beta :9100"] = code(mon, f"http://{fabric['beta']['ipv4']}:9100/")
    row["outside -> plain-beta:8080 (must stay 28)"] = code(outside, f"http://{ip4['plain-beta']}:8080/")
    finding(f"{tag}: health", row)


def reach(tag, port, node="beta"):
    m = {"alpha": alpha, "beta": beta}[node]
    other = beta if node == "alpha" else alpha
    f4 = fabric[node]["ipv4"]
    finding(f"{tag}: who reaches {node} :{port}", {
        "outside (underlay address)": code(outside, f"http://{underlay[node]}:{port}/"),
        "mon (fabric address)": code(mon, f"http://{f4}:{port}/"),
        f"{other.name} host (fabric address)": code(other, f"http://{f4}:{port}/"),
        "pod client-gamma (fabric address)": pod_wget("client-gamma", f"http://{f4}:{port}/"),
        f"{node} itself, loopback": code(m, f"http://127.0.0.1:{port}/"),
    })


def run(m, name, opts, text):
    return sh(m, f"podman run -d --name {name} {opts} busybox:1.36.1 {WEB.format(text)} | cut -c1-12")


with subtest("V0: boot with Podman on alpha and beta, Docker beside it on beta"):
    boot()
    ip4, ip6 = pods_up()
    POD4, POD6 = pod_cidrs()
    finding("V0 pods", ip4)
    finding("V0 pod CIDRs", POD4)
    state("V0 after boot")
    for m in [alpha, beta]:
        finding(f"V0 podman on {m.name}", sh(m, "podman info --format '{{.Version.Version}} backend={{.Host.NetworkBackend}} cgroup={{.Host.CgroupManager}} storage={{.Store.GraphDriverName}}'; podman info --format json | jq -c '.host.networkBackendInfo | {backend, version: .package}' | cut -c1-200"))
        finding(f"V0 what NixOS rendered on {m.name} (the ranges an evaluation check reads)", sh(m, "(ls /etc/containers /etc/containers/networks; grep -vE '^ *(#|$)' /etc/containers/containers.conf; cat /etc/containers/networks/*.json; podman network inspect podman | jq -c '.[0] | {name, subnets: [.subnets[]?.subnet]}'; cat /etc/docker/daemon.json) 2>&1 | tr -d ' ' | tr '\\n' ';'", 1500))
    finding("V0 start order on beta (monotonic us)", sh(beta, f"for u in docker podman-web-oci {AGENT_UNIT} frr ifstate; do echo $u=$(systemctl show $u.service -p ActiveEnterTimestampMonotonic --value); done | tr '\\n' ' '"))
    finding("V0 the declared container (oci-containers, host network, :8090)", sh(beta, "systemctl is-active podman-web-oci.service; podman ps --format '{{.Names}} {{.Networks}} {{.Status}}' | tr '\\n' ';'"))
    outside.succeed("systemd-run --unit=who9999 python3 /etc/who.py outside-9999 :: 9999")
    # pasta (rootless) copies the address of the link with the default route
    finding("V0 a default route on beta (the fixture has none)", sh(beta, f"ip route show default | tr '\\n' ';'; ip route add default via {underlay['outside']} && echo added"))
    for m in [beta, gamma, mon]:
        m.succeed(f"systemd-run --unit=who9100 python3 /etc/who.py {m.name}-9100 :: 9100")
    for m in [beta, gamma]:
        fw_row(m, "ip saddr 192.168.77.0/24 tcp dport 9100")
    for c in POD4:
        outside.execute(f"ip route add {c} via {underlay['beta']}")
    for m in [alpha, beta]:
        finding(f"V0 load the image on {m.name}", sh(m, "podman load -i /etc/busybox.tar | tail -n 1"))
    time.sleep(3)
    health("V0", ip4)

with subtest("V1: rootful Podman, a published port"):
    # alpha: Podman alone
    finding("V1 alpha: run -p 8085:8080", run(alpha, "web", "-p 8085:8080", "alpha-podman"))
    time.sleep(3)
    finding("V1 alpha: the listener and Podman's rules", sh(alpha, "(ss -ltnpH | grep -E ':8085 ' | awk '{print $4, $6}' | cut -c1-80; nft list ruleset | grep -ciE 'netavark'; nft list ruleset | grep -E 'dport 8085' | tr -s ' ' | head -n 4) | tr '\\n' ';'", 1500))
    reach("V1 alpha, Podman alone: published on every address, no firewall row", 8085, "alpha")
    finding("V1 alpha's nixos-fw has a row for 8085", sh(alpha, "nft list table inet nixos-fw | grep -c 8085"))
    finding("V1 alpha: run -p 127.0.0.1:8086:8080", run(alpha, "web-lo", "-p 127.0.0.1:8086:8080", "alpha-podman-lo"))
    time.sleep(3)
    reach("V1 alpha: published on loopback only (wanted: alpha itself only)", 8086, "alpha")
    finding("V1 a default bind address for published ports in containers.conf?", sh(alpha, "podman run --help | grep -ciE 'default.*host.?ip'; man -w containers.conf >/dev/null 2>&1 && man containers.conf 2>/dev/null | grep -ciE 'host_ip|publish.*address'; echo searched"))
    # our own gate, as in run S: nothing new enters a container network
    put(alpha, "/tmp/clan-containers.nft", "table inet clan-containers {\n chain containers {\n  type filter hook forward priority -10; policy accept;\n  iifname \"podman*\" accept\n  oifname \"podman*\" ct state new counter drop comment \"no new connection into a container network\"\n }\n}")
    finding("V1 alpha: load our own table", sh(alpha, "nft -f /tmp/clan-containers.nft && echo ok"))
    reach("V1 alpha: 8085 with our table (wanted: alpha itself only)", 8085, "alpha")
    finding("V1 alpha: with our table, the container still gets out", sh(alpha, f"(podman exec web wget -q -T 3 -O - http://{underlay['outside']}:9999/; echo rc=$?; nft list table inet clan-containers | grep -oE 'packets [0-9]+') 2>&1 | tr '\\n' ';'"))
    finding("V1 alpha: remove our table", sh(alpha, "nft delete table inet clan-containers && echo ok"))
    # beta: Podman beside Docker
    finding("V1 beta: podman run -p 8085:8080", run(beta, "web", "-p 8085:8080", "beta-podman"))
    finding("V1 beta: docker load, run -p 8095:8080", sh(beta, "docker load -i /etc/busybox.tar | tail -n 1; docker run -d --restart=always --name dweb -p 8095:8080 busybox:1.36.1 " + WEB.format("beta-docker") + " | cut -c1-12"))
    time.sleep(3)
    state("V1 with one container each")
    reach("V1 beta, Podman beside Docker: the Podman port", 8085, "beta")
    reach("V1 beta, Podman beside Docker: the Docker port", 8095, "beta")
    finding("V1 beta: Docker's FORWARD chain", sh(beta, "nft list chain ip filter FORWARD 2>&1 | tr -s ' ' | head -n 12 | tr '\\n' ';'", 1500))
    finding("V1 beta: a Podman container reaches a Docker container and back", {
        "podman web -> docker dweb (bridge address)": sh(beta, "podman exec web wget -q -T 3 -O - http://$(docker inspect dweb -f '{{.NetworkSettings.Networks.bridge.IPAddress}}'):8080/; echo rc=$?"),
        "docker dweb -> podman web (bridge address)": sh(beta, "docker exec dweb wget -q -T 3 -O - http://$(podman inspect web -f '{{.NetworkSettings.IPAddress}}'):8080/; echo rc=$?"),
    })
    # host network: the form the design asks for
    reach("V1 beta: the declared container (host network :8090), no firewall row (wanted: beta itself only)", 8090, "beta")
    fw_row(beta, f"ip saddr {{ {', '.join(POD4)} }} tcp dport 8090")
    reach("V1 beta: host network :8090 with a row for the pod CIDR (wanted: pods and beta)", 8090, "beta")

with subtest("V2: rootless Podman"):
    finding("V2 alice", sh(beta, "(id alice; loginctl show-user alice -p Linger -p State; grep alice /etc/subuid) 2>&1 | tr '\\n' ' '"))
    finding("V2 load", sh(beta, ALICE.format("podman load -i /etc/busybox.tar 2>&1 | tail -n 1")))
    finding("V2 run -p 8091:8080", sh(beta, ALICE.format("podman run -d --name rl -p 8091:8080 busybox:1.36.1 sh -c \"mkdir -p /w && echo beta-rootless > /w/index.html && exec httpd -f -p 8080 -h /w\" 2>&1 | tail -n 1 | cut -c1-80")))
    time.sleep(4)
    finding("V2 the listener (a host process of alice)", sh(beta, "(ss -ltnpH | grep -E ':8091 ' | awk '{print $4, $6}' | cut -c1-90; " + ALICE.format("podman info --format \"{{.Host.RootlessNetworkCmd}} {{.Host.NetworkBackend}}\"; podman ps --format \"{{.Names}} {{.Status}} {{.Ports}}\"; podman exec rl wget -q -T 2 -O - http://127.0.0.1:8080/; podman exec rl ip -4 -o addr | tr -s \" \" | cut -d\" \" -f2,4") + ") 2>&1 | tr '\\n' ';'"))
    finding("V2 beta itself -> its underlay address :8091", code(beta, f"http://{underlay['beta']}:8091/"))
    reach("V2 rootless published port, no firewall row (wanted: beta itself only)", 8091, "beta")
    finding("V2 rootless: a port below 1024", sh(beta, ALICE.format("podman run --rm -p 80:8080 busybox:1.36.1 true 2>&1 | tail -n 1 | cut -c1-160") + " | tr '\\n' ';'"))
    finding("V2 the rootless container ->", {
        "a pod on gamma": sh(beta, ALICE.format(f"podman exec rl wget -q -T 3 -O - http://{ip4['plain-gamma']}:8080/ 2>&1; echo rc=$?")),
        "mon :9100 (the answer names the source)": sh(beta, ALICE.format(f"podman exec rl wget -q -T 3 -O - http://{MON4}:9100/ 2>&1; echo rc=$?")),
        "beta's own host service :9100": sh(beta, ALICE.format(f"podman exec rl wget -q -T 3 -O - http://{fabric['beta']['ipv4']}:9100/ 2>&1; echo rc=$?")),
    })
    fw_row(beta, "ip saddr 192.168.77.0/24 tcp dport 8091")
    fw_row(beta, f"ip saddr {underlay['outside']} tcp dport 8091")
    reach("V2 rootless published port with a fabric row and a row for outside's address (wanted: all but pods)", 8091, "beta")
    finding("V2 the source the rootless container shows the outside", sh(beta, ALICE.format(f"podman exec rl wget -q -T 3 -O - http://{underlay['outside']}:9999/ 2>&1; echo rc=$?") + " | tr '\\n' ';'"))

with subtest("V3: a rootful Podman container (bridge) reaches the cluster"):
    finding("V3 Service metrics", kube_try({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "metrics", "namespace": "default"}, "spec": {"selector": {"app": "metrics"}, "ports": [{"port": 8080, "targetPort": 8080}]}}))
    time.sleep(3)
    cip = alpha.succeed(f"{KUBECTL} get svc metrics -o jsonpath='{{.spec.clusterIP}}'").strip()
    fw_row(mon, "ip saddr 192.168.77.0/24 tcp dport 9100")

    def from_container(m, url):
        rc, out = m.execute(f"podman exec web wget -q -T 3 -O - '{url}' 2>&1")
        return f"rc={rc} {out.strip()[:60]}"

    for m in [alpha, beta]:
        finding(f"V3 container (bridge) on {m.name} ->", {
            "a pod on its own node (unlabelled)": from_container(m, f"http://{ip4['plain-' + m.name]}:8080/"),
            "a pod on gamma (unlabelled)": from_container(m, f"http://{ip4['plain-gamma']}:8080/"),
            "a ClusterIP": from_container(m, f"http://{cip}:8080/"),
            "mon :9100 (the answer names the source)": from_container(m, f"http://{MON4}:9100/"),
            "gamma's host service :9100": from_container(m, f"http://{fabric['gamma']['ipv4']}:9100/"),
        })
        finding(f"V3 drop counters on {m.name}", sh(m, "nft list ruleset | grep -E 'counter packets [1-9].*(drop|reject)' | tr -s ' ' | head -n 8 | tr '\\n' ';'", 2000))
    drops_start("gamma")
    time.sleep(2)
    from_container(beta, f"http://{ip4['plain-gamma']}:8081/")
    time.sleep(12)
    finding("V3 how Cilium on gamma saw the container", sh(alpha, "head -c 500 /tmp/drops-gamma.txt | tr '\\n' ';'"))

with subtest("V4: Podman networks that overlap the cluster's ranges"):
    gblock = ".".join(ip4["plain-gamma"].split(".")[:3]) + ".0/24"
    finding("V4 automatic pools: three new networks get", sh(beta, "for i in 1 2 3; do podman network create auto$i >/dev/null; podman network inspect auto$i -f '{{range .Subnets}}{{.Subnet}} {{end}}'; done | tr '\\n' ' '; for i in 1 2 3; do podman network rm auto$i >/dev/null; done"))
    for name, subnet, what in [("clash-pods", gblock, "gamma's pod block"), ("clash-fabric", "192.168.77.0/24", "the fabric loopback pool"), ("clash-svc", cip.rsplit(".", 1)[0] + ".0/24", "a piece of the Service CIDR"), ("clash-docker", "172.17.0.0/16", "Docker's bridge on the same node")]:
        finding(f"V4 podman network create --subnet {subnet} ({what})", sh(beta, f"podman network create --subnet {subnet} {name} 2>&1 | cut -c1-200"))
        # a Podman network only exists in the kernel once a container uses it
        finding(f"V4 a container on {name}", sh(beta, f"podman run -d --name c-{name} --network {name} busybox:1.36.1 sleep 600 2>&1 | tail -n 1 | cut -c1-200; ip route show {subnet} | head -n 3 | tr '\\n' ';'"))
        time.sleep(8)
        finding(f"V4 with a Podman network on {what}", {
            "pod client-beta -> plain-gamma:8080": pod_wget("client-beta", f"http://{ip4['plain-gamma']}:8080/"),
            "beta host -> plain-gamma:8080": code(beta, f"http://{ip4['plain-gamma']}:8080/"),
            "pod client-alpha -> plain-beta:8080": pod_wget("client-alpha", f"http://{ip4['plain-beta']}:8080/"),
            "beta host -> mon :9100": code(beta, f"http://{MON4}:9100/"),
            "pod client-beta -> the ClusterIP": pod_wget("client-beta", f"http://{cip}:8080/"),
            "docker dweb answers on :8095 from alpha": code(alpha, f"http://{fabric['beta']['ipv4']}:8095/"),
            "beta's BGP sessions Established": sh(beta, BGP_UP),
            "node beta": sh(alpha, f"{KUBECTL} get node beta --no-headers | tr -s ' ' | cut -d' ' -f2"),
        })
        finding(f"V4 remove {name}", sh(beta, f"podman rm -f -t 0 c-{name} >/dev/null 2>&1; podman network rm -f {name} 2>&1 | cut -c1-120"))
        time.sleep(5)
    health("V4 after the overlapping networks are gone", ip4)

with subtest("V5: restarts and a reboot with Podman and Docker on the node"):
    finding("V5 a container that must come back: --restart=always -p 8097:8080", run(beta, "keep", "--restart=always -p 8097:8080", "beta-keep"))
    finding("V5 restart the nixos firewall on beta (nftables.service)", sh(beta, "systemctl restart nftables.service && echo ok; nft list tables | tr '\\n' ';'"))
    time.sleep(5)
    fw_row(beta, "ip saddr 192.168.77.0/24 tcp dport 9100")
    reach("V5 the Podman port after the firewall restart", 8085, "beta")
    reach("V5 the Docker port after the firewall restart", 8095, "beta")
    finding("V5 restart docker on beta", sh(beta, "systemctl restart docker.service && echo ok"))
    time.sleep(10)
    reach("V5 the Podman port after a Docker restart", 8085, "beta")
    reach("V5 the Docker port after a Docker restart (--restart=always)", 8095, "beta")
    finding("V5 podman network reload --all", sh(beta, "podman network reload --all 2>&1 | wc -l"))
    reach("V5 the Podman port after the reload", 8085, "beta")
    health("V5 after the restarts", ip4)
    finding("V5 restart the kube agent on beta", sh(beta, f"systemctl restart {AGENT_UNIT}.service && echo ok"))
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/beta --timeout=30s", timeout=300)
    time.sleep(45)
    finding("V5 containers after the agent restart", sh(beta, "podman ps --format '{{.Names}} {{.Status}}' | tr '\\n' ';'; docker ps --format '{{.Names}} {{.Status}}' | tr '\\n' ';'"))
    health("V5 after the kube agent restart", ip4)
    beta.shutdown()
    beta.start()
    beta.wait_for_unit("multi-user.target", timeout=600)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/beta --timeout=30s", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium --timeout=60s", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod --all -n default --timeout=60s", timeout=600)
    time.sleep(20)
    state("V5 after beta's reboot")
    finding("V5 containers after the reboot: rootful, rootless, docker", sh(beta, "podman ps -a --format '{{.Names}} {{.Status}}' | tr '\\n' ';'; " + ALICE.format("podman ps -a --format \"{{.Names}} {{.Status}}\"") + "; docker ps -a --format '{{.Names}} {{.Status}}' | tr '\\n' ';'", 1500))
    beta.execute("systemd-run --unit=who9100b python3 /etc/who.py beta-9100 :: 9100")
    fw_row(beta, "ip saddr 192.168.77.0/24 tcp dport 9100")
    ip4, ip6 = pod_ips()
    time.sleep(3)
    health("V5 after beta's reboot", ip4)
    reach("V5 the declared container after the reboot (:8090, no row: beta itself only)", 8090, "beta")
    reach("V5 the --restart=always container after the reboot (:8097)", 8097, "beta")
    finding("V5 start order on beta after the reboot (monotonic us)", sh(beta, f"for u in docker podman-web-oci podman-restart {AGENT_UNIT} frr ifstate; do echo $u=$(systemctl show $u.service -p ActiveEnterTimestampMonotonic --value); done | tr '\\n' ' '"))
