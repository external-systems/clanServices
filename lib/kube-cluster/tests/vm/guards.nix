# <distro>-guards: what a pod, a user of the cluster, a cluster admin and a
# local user of a node may not do (specs/kube.md, specs/data-plane-contract.md
# §5, §6). The attackers outside the cluster are in <distro>-tailnet-hostile
# and <distro>-tailnet-entry-node-hostile.
#
#   alpha    the server
#   beta     a worker
#   pods     `hostile` on beta and `hostile-alpha` on alpha (busybox, the
#            default service account); `web` on beta is a target
#
# Every attack ends in one `verdict(id, safe, detail)`, every group of them
# has a `control(id, worked, detail)` that shows the attack is real. A
# "cannot" verdict waits for the object it judges, never for a fixed time.
#
# A pod's attacks run on its node inside the pod's network namespace
# (`ip netns exec`), so they have the pod's network identity and the node's
# tools (nmap, curl).
{
  lib,
  nodes,
  distro,
}: let
  k3s = distro == "k3s";
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha"];
    workers = ["beta"];
  };
  hubble = file: nodes.alpha.clan.core.vars.generators."kube-hubble-${distro}".files.${file}.path;
  # what a pod may reach on a node (lib/kube-cluster/firewall.nix, D76): the
  # API on a server, Hubble's peer service on every node (D96)
  clusterPorts = {
    alpha = [4244 6443];
    beta = [4244];
  };
  # the HAProxy fronts per node. An rke2 agent's supervisor front has the
  # supervisor's own port
  frontPorts =
    if k3s
    then {
      alpha = [7443];
      beta = [7443];
    }
    else {
      alpha = [7443 8443];
      beta = [7443 9345];
    };
  # DP-K27: a pod that may set marks in its own netns (nft, NET_ADMIN)
  forgerImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "forger";
      tag = "hostile";
      copyToRoot = [pkgs.nftables pkgs.busybox];
      config.Entrypoint = ["/bin/sleep" "infinity"];
    };
  tools = {pkgs, ...}: {
    services.${distro}.images = [(forgerImage pkgs)];
    systemd.tmpfiles.rules = lib.mkIf (!k3s) [
      "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf (forgerImage pkgs))} - - - - ${forgerImage pkgs}"
    ];
    environment.systemPackages = [
      pkgs.socat
      pkgs.nmap
      pkgs.curl
      pkgs.netcat-openbsd
      pkgs.openssl
    ];
  };
in {
  name = "${distro}-guards";
  inherit (base) clan;
  nodes =
    base.nodes
    // lib.genAttrs ["alpha" "beta"] (name: {
      imports = [base.nodes.${name} tools];
    });

  testScript = ''
    ${base.script}
    import ipaddress
    import re
    import time

    FAMILIES = ("ipv4", "ipv6")
    cluster = [alpha, beta]
    cluster_ports = ${builtins.toJSON clusterPorts}
    front_ports = ${builtins.toJSON frontPorts}
    rke2 = ${
      if k3s
      then "False"
      else "True"
    }
    # where a joining node fetches /cacerts: the k3s API port, the rke2
    # supervisor
    supervisor_port = ${
      if k3s
      then "6443"
      else "9345"
    }
    guards = "${distro}-${distro}-guards.service"
    bootstrap = "${distro}-${distro}-bootstrap-apply.service"


    def wait_for(check, limit=120, interval=2):
        """Seconds until the Python `check()` holds, or None."""
        started = time.time()
        while time.time() - started < limit:
            if check():
                return round(time.time() - started, 1)
            time.sleep(interval)
        return None


    def scan(machine, target, ports="-", family="", prefix=""):
        """Open TCP ports of one address, as `machine` (or a pod) sees them."""
        out = machine.succeed(f"{prefix} nmap {family} -n -Pn -sS -p{ports} --min-rate 3000 --max-retries 1 -oG - {target} 2>&1")
        found = []
        for line in out.splitlines():
            if "Ports:" in line:
                found += [int(p.split("/")[0].strip()) for p in line.split("Ports:")[1].split(",") if "/open/" in p]
        return sorted(found)


    def node_port_range(port):
        """A NodePort, or the port of the `web` LoadBalancer Service:
        Cilium serves both ahead of the node firewall, to the Service's
        source ranges only (D78: K10n, K13, K17)."""
        return 30000 <= port <= 32767 or port == 8080


    def peer_api(node):
        """The ports of tailscaled's PeerAPI on a node: one per family,
        drawn at each start, open to every peer by Tailscale's design."""
        return [int(port) for port in node.succeed("journalctl -b -u tailscaled -o cat | grep -oE 'peerapi: serving on http://[^ ]+' | grep -oE '[0-9]+$'").split()]


    def pod_ips(pod, namespace="default"):
        ips = alpha.succeed(f"{KUBECTL} -n {namespace} get pod {pod} -o jsonpath='{{.status.podIPs[*].ip}}'").split()
        return [ip for ip in ips if ":" not in ip][0], [ip for ip in ips if ":" in ip][0]


    def cilium_dbg(node_name, args):
        """`cilium-dbg <args>` in the Cilium agent on one node."""
        pod = alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node_name} -o jsonpath='{{.items[0].metadata.name}}'").strip()
        return alpha.succeed(f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- cilium-dbg {args}")


    def outside_rules(node_name):
        """The rules of clan-outside-to-pods in a node's agent, as the
        sources of their labels: the API object's carries the policy's
        name (`k8s`), the file's the file's name (`directory`)."""
        found = []
        for block in re.findall(r"\{[^{}]*\}", cilium_dbg(node_name, "policy get")):
            try:
                label = json.loads(block)
            except ValueError:
                continue
            if (label.get("key"), label.get("value")) in [("io.cilium.k8s.policy.name", "clan-outside-to-pods"), ("filename", "clan-outside-to-pods.yaml")]:
                found.append(label.get("source", "?"))
        return sorted(found)


    def pod_netns(node, pod):
        """`ip netns exec <the pod's namespace>` on the pod's node."""
        ipv4, _ = pod_ips(pod)
        name = node.succeed(
            f"for ns in $(ip netns list | awk '{{print $1}}'); do ip -n $ns -4 -o addr 2>/dev/null | grep -F ' {ipv4}/' >/dev/null && echo $ns; done; true"
        ).strip()
        assert name and "\n" not in name, f"no namespace for pod {pod} ({ipv4}) on {node.name}: {name!r}"
        return f"ip netns exec {name}"


    def lies_in(block, known):
        return ipaddress.ip_network(block)[0] in ipaddress.ip_network(known)


    def url(address, port, path="/"):
        return f"http://[{address}]:{port}{path}" if ":" in address else f"http://{address}:{port}{path}"


    def http_code(machine, url, prefix="", header=""):
        return machine.succeed(f"{prefix} curl -sk -m 5 -o /dev/null -w '%{{http_code}}' {header} {url} || true").strip()[-3:]


    def run_pod(name, node, command):
        manifest = {
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"name": name, "labels": {"app": name}},
            "spec": {
                "nodeName": node,
                "tolerations": [{"operator": "Exists"}],
                "containers": [{"name": name, "image": "busybox:1.36.1", "imagePullPolicy": "IfNotPresent", "command": command}],
            },
        }
        alpha.succeed(f"cat > /tmp/pod-{name}.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
        alpha.succeed(f"{KUBECTL} apply -f /tmp/pod-{name}.json")


    def apply_json(manifest, name):
        alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
        alpha.succeed(f"{KUBECTL} apply -f /tmp/{name}.json")


    def kexec(namespace, name):
        return f"{KUBECTL} -n {namespace} exec {name} --"


    # a pod that answers /cgi-bin/ip with the address it sees (busybox httpd CGI)
    WHOAMI = (
        "mkdir -p /tmp/cgi-bin && "
        "printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && "
        "chmod +x /tmp/cgi-bin/ip && exec httpd -f -p 8080 -h /tmp"
    )

    with subtest("the cluster is up before any attack"):
        found = {"alpha": join(alpha, key_of("alpha"))}
        ready(alpha, ["alpha"])
        found["beta"] = join(beta, key_of("beta"))
        ready(alpha, ["alpha", "beta"])
        # by node, its addresses on the tailnet and on the underlay
        at = {name: {"ipv4": next(a for a in ips if ":" not in a), "ipv6": next(a for a in ips if ":" in a)} for name, ips in found.items()}
        underlay = {node.name: node.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1 | grep '^192.168.1.'").split()[0] for node in cluster}
        alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
        run_pod("hostile", "beta", ["sleep", "infinity"])
        run_pod("web", "beta", ["sh", "-c", WHOAMI])
        run_pod("hostile-alpha", "alpha", ["sh", "-c", WHOAMI])
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/hostile pod/web pod/hostile-alpha --timeout=120s", timeout=600)
        alpha.wait_until_succeeds(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods", timeout=300)
        # the admission policy gives this Service the default source ranges
        # (DP-K13). A new policy takes some seconds to act: a dry run carries them
        alpha.wait_until_succeeds(f"{KUBECTL} get validatingadmissionpolicy,mutatingadmissionpolicy clan-service-sources", timeout=300)
        dry_run = f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web --dry-run=server -o jsonpath='{{.spec.loadBalancerSourceRanges}}'"
        alpha.wait_until_succeeds(f"{dry_run} | grep -F '/' >/dev/null", timeout=180)
        alpha.succeed(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web")
        web_ranges = json.loads(alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.spec.loadBalancerSourceRanges}}'"))
        web4, web6 = pod_ips("web")
        alpha_pod4, alpha_pod6 = pod_ips("hostile-alpha")
        in_pod = pod_netns(beta, "hostile")
        in_pod_alpha = pod_netns(alpha, "hostile-alpha")
        api_vip = alpha.succeed(f"{KUBECTL} get svc kubernetes -o jsonpath='{{.spec.clusterIP}}'").strip()
        # the pod network works: the attacks below fail for a reason
        beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/", timeout=120)

    with subtest("cluster user: admission refuses a Service that answers every source"):
        # K18 (D78); control: the suite's own `web` Service was admitted
        # as type LoadBalancer with the default ranges, and a range
        # inside the allowed set is admitted
        # DP-K13: the default ranges name no member (a later join
        # changes nothing)
        pod_blocks = alpha.succeed(f"{KUBECTL} get nodes -o jsonpath='{{.items[*].spec.podCIDRs[*]}}'").split()
        control("K18 web was admitted as type LoadBalancer with the default ranges: the pods, no member by name", len(pod_blocks) == 4 and all(any(lies_in(block, known) for known in web_ranges) for block in pod_blocks) and f"{at['alpha']['ipv4']}/32" not in web_ranges, f"{web_ranges}")
        code, out = alpha.execute(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web-inside --dry-run=server --overrides='{{\"spec\":{{\"loadBalancerSourceRanges\":[\"{web4}/32\"]}}}}' 2>&1")
        control("K18 a LoadBalancer Service whose range lies inside the allowed sources is admitted", code == 0, out.strip()[:200])
        code, out = alpha.execute(f"{KUBECTL} expose pod web --type=NodePort --port=8080 --name=web-nodeport 2>&1")
        verdict("K18 a Service of type NodePort is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])
        code, out = alpha.execute(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web-any --overrides='{{\"spec\":{{\"loadBalancerSourceRanges\":[\"0.0.0.0/0\"]}}}}' 2>&1")
        verdict("K18 a LoadBalancer Service open to every source is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])
        code, out = alpha.execute(f"{KUBECTL} expose pod web --port=8080 --name=web-external --overrides='{{\"spec\":{{\"externalIPs\":[\"192.0.2.10\"]}}}}' 2>&1")
        verdict("K18 a Service with externalIPs is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])

    with subtest("cluster user: the admission rules hold in every namespace, for annotations, pool addresses, host ports and status writes (DP-K2, DP-K3, DP-K4, DP-K21, DP-S4)"):
        def offered(manifest, flags=""):
            """Offer one object to admission (a server-side dry run)."""
            alpha.succeed(f"cat > /tmp/offer.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
            return alpha.execute(f"{KUBECTL} apply --dry-run=server {flags} -f /tmp/offer.json 2>&1")

        def lb(name, namespace="default", annotations=None, labels=None, **spec):
            body = {"type": "LoadBalancer", "selector": {"run": "web"}, "ports": [{"port": 8080}]}
            body.update(spec)
            return {"apiVersion": "v1", "kind": "Service", "metadata": {"name": name, "namespace": namespace, "annotations": annotations or {}, "labels": labels or {}}, "spec": body}

        def pod(name, annotations, namespace="default", host_network=False, ports=None):
            container = {"name": "c", "image": "busybox:1.36.1", "imagePullPolicy": "Never", "command": ["sleep", "3600"]}
            if ports:
                container["ports"] = ports
            return {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": namespace, "annotations": annotations},
                    "spec": {"hostNetwork": host_network, "containers": [container]}}

        def status_write(kind, name, patch):
            """A dry-run merge patch of the status subresource."""
            return alpha.execute(f"{KUBECTL} patch {kind} {name} --subresource=status --type merge -p '{json.dumps(patch)}' --dry-run=server 2>&1")

        # DP-K2: a front never hides the sender
        code, out = offered(lb("etp-cluster", externalTrafficPolicy="Cluster"), "-o json")
        stored = json.loads(out)["spec"]["externalTrafficPolicy"] if code == 0 else out.strip()[:200]
        fact("K60 a LoadBalancer Service asked with externalTrafficPolicy Cluster is stored with Local", stored == "Local", f"{stored}")

        # DP-K3: no namespace is exempt
        code, out = offered(lb("np", namespace="kube-system", type="NodePort"))
        verdict("K61 a NodePort Service is refused in kube-system too", code != 0 and "clan-service-sources" in out, out.strip()[:200])
        code, out = offered(lb("open", namespace="kube-system", loadBalancerSourceRanges=["0.0.0.0/0"]))
        verdict("K61 a LoadBalancer Service open to every source is refused in kube-system too", code != 0 and "clan-service-sources" in out, out.strip()[:200])
        code, out = offered(lb("plain", namespace="kube-system"))
        control("K61 a LoadBalancer Service with the default ranges is admitted in kube-system", code == 0, out.strip()[:200])

        # DP-K3: no pod off the host network takes a hostPort, in any
        # namespace: Cilium serves it on every node address, to every
        # source, ahead of the firewall
        alpha.succeed(f"{KUBECTL} create namespace host-ports && {KUBECTL} label namespace host-ports pod-security.kubernetes.io/enforce=privileged")
        port = [{"containerPort": 9993, "hostPort": 9993}]
        refused = {namespace: offered(pod("host-port", {}, namespace=namespace, ports=port)) for namespace in ["kube-system", "host-ports"]}
        for namespace, (code, out) in refused.items():
            verdict(f"K55 a pod with a hostPort is refused in {namespace}", code != 0 and "clan-host-ports-pods" in out, out.strip()[:200])
        admitted = {namespace: offered(pod("host-net", {}, namespace=namespace, host_network=True, ports=[{"containerPort": 9993}])) for namespace in ["kube-system", "host-ports"]}
        control("K55 a host-network pod with a containerPort is admitted in the same namespaces", all(code == 0 for code, _ in admitted.values()), f"{ {n: out.strip()[:120] for n, (_, out) in admitted.items()} }")

        # DP-K4: a Cilium annotation cannot change what the guards mean
        refused = {}
        for key, value in [("service.cilium.io/src-ranges-policy", "deny"), ("service.cilium.io/type", "NodePort"), ("service.cilium.io/forwarding-mode", "dsr"), ("io.cilium/lb-ipam-ips", "172.16.1.99"), ("x.cilium.io/new", "1"), ("cilium.io/new", "1")]:
            code, out = offered(lb("annotated", annotations={key: value}))
            refused[key] = code != 0 and "not on the allowlist" in out
        verdict("K62 a Service with a Cilium annotation that is not on the allowlist is refused (the deny switch, the type, an alias, an unknown key)", all(refused.values()), f"{refused}")
        admitted = {key: offered(lb("annotated", annotations={key: "x"}))[0] == 0 for key in ["lbipam.cilium.io/sharing-key", "example.com/owner", "notcilium.io/x"]}
        control("K62 an allowlisted Cilium annotation, a foreign one and a look-alike are admitted", all(admitted.values()), f"{admitted}")

        # DP-K4 through services/status (B8): a status write stores
        # metadata too
        refused = {
            "annotation": status_write("svc", "web", {"metadata": {"annotations": {"service.cilium.io/src-ranges-policy": "deny"}}}),
            "pool label": status_write("svc", "web", {"metadata": {"labels": {"clan.lol/pool": "elsewhere"}}}),
        }
        for what, (code, out) in refused.items():
            verdict(f"K58 a status write of a Service that changes its {what} is refused", code != 0 and "clan-status-annotations" in out, out.strip()[:200])
        code_status, out_status = status_write("svc", "web", {"metadata": {"annotations": {"example.com/owner": "me"}}})
        code_main, out_main = alpha.execute(f"{KUBECTL} annotate svc web service.cilium.io/src-ranges-policy=deny --dry-run=server 2>&1")
        control("K58 a status write of the Service with no Cilium or pool change is admitted, and the main resource still refuses the annotation", code_status == 0 and code_main != 0 and "not on the allowlist" in out_main, f"status: {out_status.strip()[:120]}; main: {out_main.strip()[:120]}")

        # DP-S4: no pod or namespace switches source verification off
        code, out = offered(pod("forger", {"config.cilium.io/disable-source-ip-verification": "true"}))
        verdict("K63 a pod that asks Cilium to stop checking its source address is refused", code != 0 and "clan-cilium-annotations" in out, out.strip()[:200])
        code, out = alpha.execute(f"{KUBECTL} annotate namespace default config.cilium.io/delegate-source-ip-verification=true --dry-run=server 2>&1")
        verdict("K63 a namespace that delegates source verification is refused", code != 0 and "clan-cilium-annotations" in out, out.strip()[:200])
        code, out = offered(pod("honest", {"ipam.cilium.io/ip-pool": "default", "example.com/owner": "me"}))
        control("K63 a pod with the pod pool choice and a foreign annotation is admitted", code == 0, out.strip()[:200])

        # DP-S4 through pods/status and namespaces/status (B8)
        refused = {
            "pod": status_write("pod", "web", {"metadata": {"annotations": {"config.cilium.io/disable-source-ip-verification": "true"}}}),
            "namespace": status_write("namespace", "default", {"metadata": {"annotations": {"config.cilium.io/delegate-source-ip-verification": "true"}}}),
        }
        for what, (code, out) in refused.items():
            verdict(f"K57 a status write of a {what} that adds a source-verification annotation is refused", code != 0 and "clan-status-annotations" in out, out.strip()[:200])
        admitted = {
            "pod": status_write("pod", "web", {"metadata": {"annotations": {"example.com/owner": "me"}}}),
            "namespace": status_write("namespace", "default", {"metadata": {"annotations": {"example.com/owner": "me"}}}),
        }
        code_main, out_main = alpha.execute(f"{KUBECTL} annotate pod web config.cilium.io/disable-source-ip-verification=true --dry-run=server 2>&1")
        control("K57 a status write with no Cilium change is admitted for the pod and the namespace, and the main resource still refuses the annotation", all(code == 0 for code, _ in admitted.values()) and code_main != 0 and "clan-cilium-annotations" in out_main, f"{ {w: out.strip()[:100] for w, (_, out) in admitted.items()} }; main: {out_main.strip()[:120]}")

        # DP-K21: a requested address lies in the pool the Service names
        block = alpha.succeed(f"{KUBECTL} get ciliumloadbalancerippool ${distro}-fabric -o jsonpath='{{.spec.blocks[0].cidr}}'").strip()
        inside = str(ipaddress.ip_network(block)[100])
        pool = {"clan.lol/pool": "${distro}-fabric"}
        code, out = offered(lb("stolen", labels=pool, annotations={"lbipam.cilium.io/ips": "192.168.1.1"}))
        verdict("K64 a Service that asks for an address outside its pool (a node's own address) is refused", code != 0 and "must lie in the pool" in out, out.strip()[:200])
        code, out = offered(lb("no-pool", annotations={"lbipam.cilium.io/ips": inside}))
        verdict("K64 a Service that asks for an address and names no pool is refused", code != 0 and "must lie in the pool" in out, out.strip()[:200])
        code, out = offered(lb("in-pool", labels=pool, annotations={"lbipam.cilium.io/ips": inside}))
        control("K64 a Service that asks for an address inside the pool it names is admitted", code == 0, f"{inside} of {block}: {out.strip()[:200]}")

    with subtest("pod: what a pod reaches on the nodes"):
        peer_apis = {node.name: peer_api(node) for node in cluster}
        # the PeerAPI knows its callers by their tailnet address: a pod is none
        ask = f"curl -s -m 5 -o /dev/null -w '%{{http_code}}' http://{at['alpha']['ipv4']}:"
        answers = {port: (beta.execute(ask + str(port))[1].strip(), beta.execute(f"{in_pod} {ask}{port}")[1].strip()) for port in peer_apis["alpha"]}
        control("K20 the PeerAPI of alpha answers the node beta", any(node == "200" for node, _ in answers.values()), f"{answers}")
        verdict("K20 the PeerAPI of alpha answers no pod", all(pod == "000" for _, pod in answers.values()), f"{answers}")
        for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
            # control: the same scan finds the API on alpha's node address
            seen4 = scan(node, at["alpha"]["ipv4"], ports="6443", prefix=prefix)
            seen6 = scan(node, at["alpha"]["ipv6"], ports="6443", prefix=prefix, family="-6")
            control(f"K20/K21 the scan of a {label} finds the API on alpha's node address", seen4 == [6443] and seen6 == [6443], f"IPv4 {seen4}, IPv6 {seen6}")
            for name in ["alpha", "beta"]:
                for where, target in [("node address", at[name]["ipv4"]), ("underlay address", underlay[name])]:
                    found = scan(node, target, prefix=prefix)
                    extra = [p for p in found if p not in cluster_ports[name] + peer_apis[name] and not node_port_range(p)]
                    verdict(f"K20 a {label} reaches only the cluster ports of {name}'s {where}", not extra, f"unexpected: {extra}; all open: {found}")
            found = scan(node, at["alpha"]["ipv6"], prefix=prefix, family="-6")
            extra = [p for p in found if p not in cluster_ports["alpha"] + peer_apis["alpha"] and not node_port_range(p)]
            verdict(f"K21 a {label} reaches only the cluster ports of alpha's node address (IPv6)", not extra, f"unexpected: {extra}; all open: {found}")

    with subtest("pod: the kubelet, etcd, the supervisor and the API give an anonymous pod no data"):
        for name in ["alpha", "beta"]:
            code = http_code(beta, f"https://{at[name]['ipv4']}:10250/pods", prefix=in_pod)
            verdict(f"K22 the kubelet of {name} refuses an anonymous pod", code in ("000", "401", "403"), f"HTTP {code}")
            code = http_code(alpha, f"https://{at[name]['ipv4']}:10250/pods")
            control(f"K22 the kubelet of {name} answers the same request from a server", code in ("401", "403"), f"HTTP {code}")
            code = http_code(beta, f"http://{at[name]['ipv4']}:10255/pods", prefix=in_pod)
            verdict(f"K23 the kubelet read-only port of {name} is closed", code == "000", f"HTTP {code}")
        # control: the same plain-HTTP request from the pod gets an answer from a listener
        code = http_code(beta, f"http://{alpha_pod4}:8080/", prefix=in_pod)
        control("K23 the same request from the pod gets an HTTP answer from a pod's listener", code != "000", f"HTTP {code}")
        # 8443: the rke2 supervisor's HAProxy front (K-A2)
        ports = [2379, 2380, 2381, 9345, 8404] + ([8443] if rke2 else [])
        for port in ports:
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                code, _ = node.execute(f"{prefix} socat -T 3 /dev/null TCP:{at['alpha']['ipv4']}:{port},connect-timeout=3")
                verdict(f"K24 a {label} cannot connect to alpha:{port}", code != 0)
        # control: the same connect reaches the API from the pods
        for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
            code, _ = node.execute(f"{prefix} socat -T 3 /dev/null TCP:{at['alpha']['ipv4']}:6443,connect-timeout=3")
            control(f"K24 the same connect from a {label} reaches alpha:6443", code == 0, f"rc={code}")
        if rke2:
            # control: the supervisor answers a member (its front 8443
            # binds loopback: K27)
            code, _ = beta.execute(f"socat -T 3 /dev/null TCP:{at['alpha']['ipv4']}:9345,connect-timeout=3")
            control("K24 a member connects to alpha:9345", code == 0, f"rc={code}")
        # D96: Hubble's peer service answers only the group's client
        # certificate
        for name in ["alpha", "beta"]:
            code, _ = beta.execute(f"{in_pod} socat -T 3 /dev/null TCP:{at[name]['ipv4']}:4244,connect-timeout=3")
            control(f"K29 a pod connects to {name}:4244", code == 0, f"rc={code}")
            code, out = beta.execute(f"{in_pod} curl -s -k -m 5 --http2 -o /dev/null -w '%{{http_code}}' https://{at[name]['ipv4']}:4244/observer.Observer/ServerStatus 2>&1")
            verdict(f"K29 Hubble on {name} gives a pod without the group's client certificate no data", out.strip() == "000", f"rc={code} HTTP {out.strip()}")
        code = http_code(beta, f"https://{api_vip}:443/api/v1/namespaces/kube-system/secrets", prefix=in_pod)
        verdict("K25 the API refuses an anonymous request for secrets", code in ("401", "403"), f"HTTP {code}")
        token = alpha.succeed(f"{KUBECTL} exec hostile -- cat /var/run/secrets/kubernetes.io/serviceaccount/token").strip()
        beta.succeed(f"umask 077; printf 'Authorization: Bearer %s' '{token}' > /tmp/hostile-header")
        for path in ["/api/v1/namespaces/kube-system/secrets", "/api/v1/secrets", "/api/v1/nodes", "/api/v1/namespaces/default/pods"]:
            code = http_code(beta, f"https://{api_vip}:443{path}", prefix=in_pod, header="-H @/tmp/hostile-header")
            verdict(f"K26 the default service account may not read {path}", code == "403", f"HTTP {code}")
        # control: the token is valid and the API answers the pod
        code = http_code(beta, f"https://{api_vip}:443/version", prefix=in_pod, header="-H @/tmp/hostile-header")
        control("K25/K26 the pod's token is valid: the API serves it /version", code == "200", f"HTTP {code}")

    with subtest("the load-balancer fronts listen on loopback only"):
        # D76 (specs/kube.md): only the node itself dials
        # its fronts. Control: the node connects to each front on
        # loopback, so the listener is there and the probe works.
        for node in cluster:
            listeners = node.succeed("ss -Hltn | awk '{print $4}'").split()
            for port in front_ports[node.name]:
                binds = sorted(l.rsplit(":", 1)[0] for l in listeners if l.endswith(f":{port}"))
                verdict(f"K27 the front {port} of {node.name} listens on loopback only", binds == ["127.0.0.1", "[::1]"], f"binds: {binds}")
                code4, _ = node.execute(f"nc -z -w 3 127.0.0.1 {port}")
                code6, _ = node.execute(f"nc -z -w 3 ::1 {port}")
                control(f"K27 {node.name} reaches its own front {port} on loopback", code4 == 0 and code6 == 0, f"rc IPv4 {code4}, IPv6 {code6}")
        for src, dst in [(beta, "alpha"), (alpha, "beta")]:
            # control: the same member reaches the other member's node
            # address on a port that is open to it
            open_port = 6443 if dst == "alpha" else 4240
            for key in ["ipv4", "ipv6"]:
                code, _ = src.execute(f"nc -z -w 3 {at[dst][key]} {open_port}")
                control(f"K27 {src.name} reaches {dst}:{open_port} ({key})", code == 0, f"rc={code}")
                for port in front_ports[dst]:
                    code, _ = src.execute(f"nc -z -w 3 {at[dst][key]} {port}")
                    verdict(f"K27 a member ({src.name}) does not reach the front {port} of another member ({dst}, {key})", code != 0, f"rc={code}")
    with subtest("the cluster still works: logs and exec on the agent, node health"):
        # P6: the API server reaches the agent's kubelet; node-to-node health
        code, _ = alpha.execute(f"{KUBECTL} exec web -- hostname | grep -x web >/dev/null")
        fact("K42 kubectl exec reaches a pod on the agent", code == 0)
        code, _ = alpha.execute(f"{KUBECTL} logs web --tail=1 && {KUBECTL} logs hostile-alpha --tail=1")
        fact("K42 kubectl logs reaches the kubelets of both nodes", code == 0)
        # Cilium's node health probe dials 4240 on the node address
        for node, peer in [(alpha, "beta"), (beta, "alpha")]:
            for key in ["ipv4", "ipv6"]:
                code, _ = node.execute(f"nc -z -w 3 {at[peer][key]} 4240")
                fact(f"K41 {node.name} reaches Cilium's health port on {peer} ({key})", code == 0)
        code, health = alpha.execute(
            f"timeout 300 sh -c 'until {KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep \"Cluster health\" | grep \"2/2 reachable\"; do sleep 10; done' 2>&1"
        )
        fact("K41 Cilium reports every node reachable", code == 0, health.strip()[-200:])

    with subtest("the state beacon answers the servers only, one word (K28)"):
        # D78: the init decider on a server asks every member's beacon.
        # Control: alpha, a server, reads beta's and its own answer.
        beacon = 9442 + 1
        read = "timeout 6 bash -c 'exec 3<>/dev/tcp/{0}/{1} && read -r -t 4 a <&3 && echo $a'"
        for key in ["ipv4", "ipv6"]:
            got = alpha.succeed(read.format(at["beta"][key], beacon) + " || true").strip()
            control(f"K28 alpha (a server) reads beta's beacon ({key}): an agent that joined", got == "joined", f"answer {got!r}")
        got = alpha.succeed(read.format(at["alpha"]["ipv4"], beacon) + " || true").strip()
        control("K28 alpha's own beacon says it holds etcd data", got == "data", f"answer {got!r}")
        for key in ["ipv4", "ipv6"]:
            code, _ = beta.execute(f"nc -z -w 3 {at['alpha'][key]} {beacon}")
            verdict(f"K28a an agent (beta) does not reach alpha's beacon ({key})", code != 0, f"rc={code}")
        for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
            code, _ = node.execute(f"{prefix} nc -z -w 3 {at['alpha']['ipv4']} {beacon}")
            verdict(f"K28 a {label} does not reach alpha's beacon", code != 0, f"rc={code}")
        # what a server reads is one word, whatever it sends
        got = alpha.succeed(f"printf 'GET / HTTP/1.0\\r\\n\\r\\n' | timeout 6 nc -w 4 {at['beta']['ipv4']} {beacon} || true").strip()
        verdict("K28a the beacon answers one word and ignores what it is sent", got == "joined", f"answer {got!r}")

    with subtest("tokens carry the CA pin, and the pin is the root the servers serve"):
        # S12 (D78): a joining node verifies the cluster CA before it
        # sends its token. Control: the pin equals the SHA-256 of the
        # DER of the root of the bundle that alpha serves on /cacerts
        # (k3s `hashCA`), so the verdicts below check the real value.
        served = beta.succeed(
            f"curl -sk -m 10 https://{at['alpha']['ipv4']}:{supervisor_port}/cacerts > /root/cacerts && "
            "awk '/BEGIN CERT/ {n++} n {print > (\"/root/ca-\" n \".pem\")}' /root/cacerts && "
            "openssl x509 -in $(ls /root/ca-*.pem | sort -t- -k2 -n | tail -n1) -outform DER | sha256sum | cut -d' ' -f1"
        ).strip()
        for node in cluster:
            tokens = node.succeed("find /run/secrets* -path '*kube-*-token-${distro}*' -type f -name '*-token' -exec cat {} +").split()
            shaped = [t for t in tokens if re.fullmatch(r"K10[0-9a-f]{64}::(server|node):[0-9a-f]{64}", t)]
            verdict(f"K34 every join token of {node.name} has the full form with a CA pin", tokens and len(shaped) == len(tokens), f"{len(shaped)} of {len(tokens)} in the form; prefixes {sorted({t[:3] for t in tokens})}")
            pins = sorted({t[3:67] for t in shaped})
            control(f"K34 the pin of {node.name}'s tokens is the root alpha serves on /cacerts", len(served) == 64 and pins == [served], f"pins {[p[:12] for p in pins]}, served root {served[:12]}")
            warned = node.succeed("journalctl -b --no-pager | grep -c -i 'does not include a CA hash' || true").strip()
            verdict(f"K34 {node.name} joined with a verified CA (no 'does not include a CA hash' line)", warned == "0", f"{warned} line(s)")

    with subtest("Pod Security: a namespace enforces baseline unless its label says otherwise"):
        # D78 (owner decision O4); the K50 controls: the same request
        # is admitted where the level allows it
        alpha.succeed(f"{KUBECTL} create namespace fresh")
        alpha.succeed(f"{KUBECTL} create namespace trusted")
        alpha.succeed(f"{KUBECTL} label namespace trusted pod-security.kubernetes.io/enforce=privileged")

        def pod_overrides(security, host_network=False):
            container = {"name": "main", "image": "busybox:1.36.1", "command": ["sleep", "infinity"], "securityContext": security}
            return "--overrides=\'" + json.dumps({"spec": {"hostNetwork": host_network, "containers": [container]}}) + "\'"

        code, out = alpha.execute(f"{KUBECTL} -n fresh run privileged --image=busybox:1.36.1 {pod_overrides({'privileged': True})} 2>&1")
        verdict("K50 a privileged pod is refused in a fresh namespace", code != 0 and "PodSecurity" in out and "baseline" in out, out.strip()[:240])
        code, out = alpha.execute(f"{KUBECTL} -n fresh run hostnet --image=busybox:1.36.1 {pod_overrides({}, host_network=True)} 2>&1")
        verdict("K50 a host-network pod is refused in a fresh namespace", code != 0 and "PodSecurity" in out, out.strip()[:240])
        code, out = alpha.execute(f"{KUBECTL} -n fresh run plain --image=busybox:1.36.1 -- sleep infinity 2>&1")
        control("K50 a plain pod is admitted in a fresh namespace, with a warning about restricted", code == 0 and "restricted" in out, out.strip()[:240])
        code, out = alpha.execute(f"{KUBECTL} -n trusted run privileged --image=busybox:1.36.1 {pod_overrides({'privileged': True})} 2>&1")
        control("K50 a privileged pod is admitted in a namespace labelled enforce=privileged", code == 0, out.strip()[:240])
        stopped = alpha.succeed(f"{KUBECTL} -n kube-system get pods --no-headers | grep -v -E 'Running|Completed' || true").strip().splitlines()
        fact("K53 every pod of kube-system runs (the namespace is exempt)", stopped == [], f"{len(stopped)} pod(s) not running: {stopped}")
        # the audit log (D78): metadata only, no health probes, rotated
        audit_log = "/var/lib/rancher/${distro}/server/logs/audit.log"
        alpha.wait_until_succeeds(f"grep -F '\"verb\":\"create\"' {audit_log} | grep -F '\"namespaces\"' >/dev/null", timeout=60)
        lines = alpha.succeed(f"grep -c . {audit_log} || true").strip()
        levels = alpha.succeed(f"grep -o '\"level\":\"[A-Za-z]*\"' {audit_log} | sort -u").split()
        probes = alpha.succeed(f"grep -c -F '\"/readyz' {audit_log} || true").strip()
        flags = alpha.succeed(
            # each source may be empty: the driver's shell runs with pipefail
            "{ journalctl -u ${base.serverUnit} --no-pager | grep -o -- '--audit-log-maxbackup=[0-9]*' | head -n1; } || true; "
            "{ grep -h -o -- 'audit-log-maxbackup=[0-9]*' /var/lib/rancher/rke2/agent/pod-manifests/kube-apiserver.yaml 2>/dev/null | head -n1; } || true"
        ).split()
        fact("K54 the API server writes a metadata audit log, without the health probes, rotated", levels == ['"level":"Metadata"'] and probes == "0" and flags != [], f"{lines} lines, levels {levels}, /readyz lines {probes}, rotation {flags}")

    with subtest("DP-K27: Cilium's L7 rules work through the node firewall, both families, same node and across nodes"):
        # the server on beta, one client on each node
        alpha.succeed(f"{KUBECTL} run l7web --labels=app=l7web --image=busybox:1.36.1 --overrides='{{\"spec\":{{\"nodeName\":\"beta\",\"terminationGracePeriodSeconds\":1}}}}' -- sh -c 'mkdir -p /www && echo ok > /www/ok && httpd -f -p 8080 -h /www'")
        for client, node in (("l7near", "beta"), ("l7far", "alpha")):
            alpha.succeed(f"{KUBECTL} run {client} --labels=app=l7client --image=busybox:1.36.1 --overrides='{{\"spec\":{{\"nodeName\":\"{node}\",\"terminationGracePeriodSeconds\":1}}}}' -- sleep infinity")
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/l7web pod/l7near pod/l7far --timeout=30s", timeout=300)
        web = pod_ips("l7web")

        def status(client, address, path):
            """The HTTP status line a GET from a client pod gets (empty when nothing answered)."""
            _, out = alpha.execute(f"{kexec('default', client)} wget -S -T 5 -O /dev/null '{url(address, 8080, path)}' 2>&1")
            found = re.findall(r"HTTP/1\.[01] ([0-9]{3})", out)
            return found[-1] if found else ""

        def http_round():
            return {f"{client} {address} {path}": status(client, address, path) for client in ("l7near", "l7far") for address in web for path in ("/ok", "/deny")}

        before = http_round()
        control("K35 without an L7 rule the server answers both paths itself (404 for /deny)", all(code == ("200" if key.endswith("/ok") else "404") for key, code in before.items()), json.dumps(before))
        apply_json({
            "apiVersion": "cilium.io/v2",
            "kind": "CiliumNetworkPolicy",
            "metadata": {"name": "l7web", "namespace": "default"},
            "spec": {
                "endpointSelector": {"matchLabels": {"app": "l7web"}},
                "ingress": [{
                    "fromEndpoints": [{"matchLabels": {"app": "l7client"}}],
                    "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}], "rules": {"http": [{"method": "GET", "path": "/ok"}]}}],
                }],
            },
        }, "cnp-l7web")
        # the rule reaches Envoy on beta within seconds
        wait_for(lambda: status("l7far", web[0], "/deny") == "403", limit=120)
        after = http_round()
        verdict("K35 an HTTP rule: /ok answers 200 and /deny 403 from Envoy, both families, same node and across nodes", all(code == ("200" if key.endswith("/ok") else "403") for key, code in after.items()), json.dumps(after))

        def lookup(client, name):
            code, out = alpha.execute(f"timeout 15 env {kexec('default', client)} nslookup {name} 2>&1")
            return code == 0 and "Name:" in out and "Address" in out.split("Name:", 1)[1]

        names = ("l7web.default.svc.cluster.local", "kubernetes.default.svc.cluster.local")
        alpha.succeed(f"{KUBECTL} expose pod l7web --port=8080 --name=l7web")
        control("K35 without a DNS rule both names resolve", all(lookup("l7far", name) for name in names), "")
        apply_json({
            "apiVersion": "cilium.io/v2",
            "kind": "CiliumNetworkPolicy",
            "metadata": {"name": "l7dns", "namespace": "default"},
            "spec": {
                "endpointSelector": {"matchLabels": {"app": "l7client"}},
                "egress": [
                    {
                        "toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                        "toPorts": [{"ports": [{"port": "53", "protocol": "UDP"}, {"port": "53", "protocol": "TCP"}], "rules": {"dns": [{"matchName": names[0]}]}}],
                    },
                    {"toEndpoints": [{"matchLabels": {"app": "l7web"}}]},
                ],
            },
        }, "cnp-l7dns")
        wait_for(lambda: not lookup("l7far", names[1]), limit=120)
        resolved = {f"{client} {name}": lookup(client, name) for client in ("l7near", "l7far") for name in names}
        verdict("K35 a DNS rule: the allowed name resolves, another is refused, from both nodes", resolved == {f"{client} {name}": name == names[0] for client in ("l7near", "l7far") for name in names}, json.dumps(resolved))
        alpha.succeed(f"{KUBECTL} delete cnp l7web l7dns --wait=true")
        alpha.succeed(f"{KUBECTL} delete pod l7web l7near l7far --wait=false && {KUBECTL} delete service l7web")

    with subtest("DP-K27: a pod that forges the proxy mark reaches no closed host port"):
        # the namespace `trusted` enforces privileged (the Pod Security
        # phase): a pod there may hold NET_ADMIN; baseline refuses it
        apply_json({
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"name": "forger", "namespace": "trusted"},
            "spec": {
                "nodeName": "beta",
                "terminationGracePeriodSeconds": 1,
                "containers": [{"name": "main", "image": "forger:hostile", "imagePullPolicy": "Never", "securityContext": {"capabilities": {"add": ["NET_ADMIN"]}}}],
            },
        }, "forger")
        alpha.wait_until_succeeds(f"{KUBECTL} -n trusted wait --for=condition=Ready pod/forger --timeout=30s", timeout=300)
        alpha.succeed(
            kexec("trusted", "forger")
            + " sh -c 'for family in ip ip6; do nft add table $family t && nft add chain $family t o \"{ type route hook output priority 0; }\" && nft add rule $family t o meta mark set 0x200 || exit 1; done'"
        )

        def reaches(node, family, port):
            code, _ = alpha.execute(f"timeout 20 env {kexec('trusted', 'forger')} nc -z -w 3 {at[node][family]} {port}")
            return code == 0

        # the kubelet answers the servers only, the operator's metrics a
        # scraper only, etcd the servers only: never a pod
        closed = {f"{node} {family} {port}": reaches(node, family, port) for node in ("alpha", "beta") for family in FAMILIES for port in (10250, 9963, 2379)}
        verdict("K36 a privileged pod marking its packets 0x200 reaches no closed host port, both families, its own node and the other", not any(closed.values()), json.dumps(closed))
        control("K36 the forger reaches the API port its pod range may reach", all(reaches("alpha", family, 6443) for family in FAMILIES), "")
        alpha.succeed(f"{KUBECTL} -n trusted delete pod forger --wait=false")

    # ------------------------------------------------------------------
    # A local account without root on a node
    # ------------------------------------------------------------------
    with subtest("local user: no secret of the cluster is readable without root"):
        for node in cluster:
            candidates = node.succeed(
                "(find /etc/rancher /var/lib/rancher /run/secrets /run/secrets.d /run/haproxy -xdev "
                "\\( -name '*.key' -o -name '*token*' -o -name '*.kubeconfig' -o -name '${distro}.yaml' "
                "-o -name '*.sock' -o -name 'passwd' \\) \\( -type f -o -type s \\) ! -path '*/bin/*' ! -path '/etc/rancher/*/config.yaml' 2>/dev/null || true)"
            ).split()
            control(f"K30 the search finds the keys, tokens and sockets of {node.name}", len(candidates) >= 3, f"{len(candidates)} files: {candidates[:6]}")
            readable = node.succeed(
                "(find /etc/rancher /var/lib/rancher /run/secrets /run/secrets.d /run/haproxy -xdev "
                "\\( -name '*.key' -o -name '*token*' -o -name '*.kubeconfig' -o -name '${distro}.yaml' "
                "-o -name '*.sock' -o -name 'passwd' \\) \\( -type f -o -type s \\) ! -path '*/bin/*' ! -path '/etc/rancher/*/config.yaml' 2>/dev/null || true) "
                "| while read -r f; do if runuser -u nobody -- test -r \"$f\" 2>/dev/null; then echo \"$f\"; fi; done"
            ).split()
            verdict(f"K30 no key, token, kubeconfig or socket of {node.name} is readable by an unprivileged user", not readable, f"readable: {readable[:12]}")
            # the configuration has no admin socket; its stats page reads only
            listening = node.succeed("ss -Hxlp | grep -F haproxy || true").strip()
            named = node.succeed("find /run/haproxy -type s").split()
            verdict(f"K31 HAProxy has no admin socket on {node.name}", not named, f"{named}; {listening[:200]}")
            control(f"K31 HAProxy runs on {node.name} and its stats page answers", node.execute("curl -sf -m 5 http://127.0.0.1:8404/stats | grep -iF haproxy >/dev/null")[0] == 0)
            # the join tokens themselves: search for their literal values
            token_files = node.succeed("find /run/secrets* -path '*kube-*-token-${distro}*' -type f -name '*-token'").split()
            tokens = [node.succeed(f"cat '{f}'").strip() for f in token_files]
            control(f"K32/K33 {node.name} holds its join tokens", tokens and all(len(t) >= 16 for t in tokens), f"{len(tokens)} token(s) in {token_files}")
            args = node.succeed("ps -eo args")
            leaked = [f"{t[:4]}..." for t in tokens if t in args]
            verdict(f"K32 no join token shows in a process argument on {node.name}", not leaked, f"{leaked}")
            found = []
            for f in token_files:
                # the value without its newline, as a fixed-string pattern
                # file: never on a command line
                node.succeed(f"umask 077; tr -d '\\n' < '{f}' > /root/k33-pattern")
                found += node.succeed(
                    "grep -rIlF --exclude-dir=containerd --exclude-dir=db -f /root/k33-pattern "
                    "/etc/rancher /etc/systemd/system /var/lib/rancher/${distro} /run/secrets /run/secrets.d 2>/dev/null || true"
                ).split()
                node.succeed("rm -f /root/k33-pattern")
            found = sorted(set(found))
            control(f"K33 the search for the token values finds their own files on {node.name}", all(f in found for f in token_files), f"{found}")
            world = [f for f in found if node.execute(f"runuser -u nobody -- test -r '{f}'")[0] == 0]
            verdict(f"K33 no file with a join token is world-readable on {node.name}", not world, f"{world}")

    with subtest("Hubble Relay gives a pod without a certificate of the Hubble CA no flows (D96, R5)"):
        relay = alpha.succeed(f"{KUBECTL} -n kube-system get svc hubble-relay -o jsonpath='{{.spec.clusterIP}}'").strip()
        server_status = "observer.Observer/ServerStatus"
        code, out = beta.execute(f"{in_pod} curl -s -k -m 5 --http2 -o /dev/null -w '%{{http_code}}' https://{relay}:443/{server_status}")
        verdict("K107 Hubble Relay gives a pod without a certificate of the Hubble CA no TLS session", out.strip() == "000", f"rc={code} HTTP {out.strip()}")
        code80, _ = beta.execute(f"{in_pod} curl -s -m 5 -o /dev/null http://{relay}:80/")
        verdict("K107 Relay serves no plaintext port", code80 != 0)
        code, out = alpha.execute(
            f"{in_pod_alpha} curl -s -m 5 --http2 --cacert ${hubble "ca.crt"} --cert ${hubble "ui.crt"} --key ${hubble "ui.key"}"
            f" --resolve ui.hubble-relay.cilium.io:443:{relay} -o /dev/null -w '%{{http_code}}' https://ui.hubble-relay.cilium.io:443/{server_status}"
        )
        control("K107 with the UI's client certificate the same kind of request gets a TLS session with Relay", out.strip() not in ("", "000"), f"rc={code} HTTP {out.strip()}")

    with subtest("Cilium's Nix-owned objects: drift reported and repaired by the writer; an edited guard put back (DP-K30, DP-K10)"):
        keeper = "${distro}-${distro}-guards"
        repair = "${distro}-${distro}-bootstrap-repair"
        K = f"{KUBECTL} -n kube-system"

        def keeper_run():
            since = alpha.succeed("date +%s").strip()
            alpha.execute(f"systemctl start {keeper}.service")
            return alpha.succeed(f"journalctl -u {keeper}.service --since @{since} --no-pager -o cat")

        def agents():
            return alpha.succeed(f"{K} get pods -l k8s-app=cilium -o jsonpath='{{range .items[*]}}{{.metadata.name}} {{.status.startTime}} {{.status.containerStatuses[0].restartCount}} {{end}}'").strip()

        alpha.succeed(f"systemctl stop {repair}.timer")
        quiet = keeper_run() + keeper_run()
        control("K108 two keeper runs with nothing edited report no drift and restore nothing", "CILIUM DRIFT" not in quiet and "GUARD RESTORED" not in quiet, quiet[-400:])
        pool = alpha.succeed(f"{KUBECTL} get ciliumloadbalancerippools -o jsonpath='{{.items[0].metadata.name}}'").strip()
        original = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
        alpha.succeed(f"{K} patch cm cilium-config --type merge -p '{{\"data\":{{\"enable-policy\":\"never\"}}}}'")
        alpha.succeed(f"{KUBECTL} patch ciliumloadbalancerippool {pool} --type merge -p '{{\"spec\":{{\"allowFirstLastIPs\":\"Yes\"}}}}'")
        edited = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
        control("K109 the edits are in the cluster before the repair", edited == "never", f"enable-policy {edited}")
        first = keeper_run()
        second = keeper_run()
        verdict("K108 an edited cilium-config key and an edited pool are reported as CILIUM DRIFT on the second run, not the first", "CILIUM DRIFT" in second and "enable-policy" in second and pool in second and "CILIUM DRIFT" not in first, second[-600:])
        alpha.succeed(f"systemctl start {repair}.service")
        restored = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
        back = alpha.succeed(f"{KUBECTL} get ciliumloadbalancerippool {pool} -o jsonpath='{{.spec.allowFirstLastIPs}}'").strip()
        after = keeper_run() + keeper_run()
        verdict("K109 the writer's repair puts both back and two keeper runs report no drift", restored == original and back == "No" and "CILIUM DRIFT" not in after, f"enable-policy {restored} (was {original}); pool {back}; {after[-300:]}")
        running = agents()
        generation = alpha.succeed(f"{K} get ds cilium -o jsonpath='{{.metadata.generation}}'").strip()
        since = alpha.succeed("date +%s").strip()
        alpha.succeed(f"systemctl start {repair}.service")
        ran = alpha.succeed(f"journalctl -u {repair}.service --since @{since} --no-pager -o cat")
        control("K110 the repair ran", "applied" in ran, ran[-300:])
        same = agents() == running and alpha.succeed(f"{K} get ds cilium -o jsonpath='{{.metadata.generation}}'").strip() == generation
        verdict("K110 a repair with nothing changed leaves every agent pod and the DaemonSet as they were", same, f"{running}; generation {generation}")
        binding = alpha.succeed(f"{KUBECTL} get validatingadmissionpolicybindings -o json | jq -r '.items[] | select(.spec.policyName == \"clan-service-sources\") | .metadata.name' | head -n1").strip()
        alpha.succeed(f"{KUBECTL} patch validatingadmissionpolicybinding {binding} --type merge -p '{{\"spec\":{{\"validationActions\":[\"Warn\"]}}}}'")
        warned = alpha.succeed(f"{KUBECTL} get validatingadmissionpolicybinding {binding} -o jsonpath='{{.spec.validationActions}}'")
        control("K112 the binding says Warn before the keeper runs", "Warn" in warned, warned)
        out = keeper_run()
        actions = alpha.succeed(f"{KUBECTL} get validatingadmissionpolicybinding {binding} -o jsonpath='{{.spec.validationActions}}'")
        verdict("K112 a guard binding edited to Warn is put back by the next keeper run and logged", "Deny" in actions and "Warn" not in actions and "GUARD RESTORED" in out and binding in out, f"{actions}; {out[-300:]}")
        alpha.succeed(f"systemctl start {repair}.timer")

    with subtest("cluster admin: a deleted guard holds or comes back; a server whose guards do not hold says so (DP-K10, DP-K11, DP-K13)"):
        np = f"{KUBECTL} expose pod web --type=NodePort --port=8080"
        # The pod guard is also a file on every node: with the API
        # object deleted the rule stays in every agent. The
        # verdict waits until both agents dropped the API rule.
        rules = {node.name: outside_rules(node.name) for node in cluster}
        alpha.succeed(f"{KUBECTL} delete ciliumclusterwidenetworkpolicy clan-outside-to-pods")
        assert all(found for found in rules.values()), f"no rule named clan-outside-to-pods in an agent: {rules}"
        gone = wait_for(lambda: all(len(outside_rules(name)) == len(found) - 1 for name, found in rules.items()), limit=120)
        left = {node.name: outside_rules(node.name) for node in cluster}
        verdict("K65 with the policy object deleted every agent still holds the rule of the policy file on its node", gone is not None and all(left.values()), f"API rule gone from the agents after {gone} s; {rules} -> {left}")
        # control: what is gone is the object, from the API and the agents
        control("K65 the delete acts: the API has no such policy and each agent has one rule less", alpha.execute(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods")[0] != 0 and gone is not None, f"{left}")
        alpha.succeed(f"systemctl start {guards}")
        fact("K66 the guards unit creates the deleted policy object again from the cluster's copy", alpha.execute(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods")[0] == 0)

        # The Service admission bindings: deleted, a NodePort Service
        # and an unranged ETP Cluster LoadBalancer are admitted in the
        # gap; the unit puts the bindings back and reports both
        # Services, without changing them.
        for kind in ["validatingadmissionpolicybinding clan-service-sources", "mutatingadmissionpolicybinding clan-service-sources", "mutatingadmissionpolicybinding clan-service-local"]:
            alpha.succeed(f"{KUBECTL} delete {kind}")
        gap = seconds_until(alpha, f"{np} --name=gap", limit=60, interval=2)
        control("K67 without the binding a NodePort Service is admitted: the delete acts", gap is not None, f"admitted after {gap} s")
        unranged = {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "gap-unranged", "namespace": "default"},
                    "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Cluster", "selector": {"app": "none"}, "ports": [{"port": 8090}]}}
        alpha.succeed(f"cat > /tmp/gap-unranged.json <<'EOF'\n{json.dumps(unranged)}\nEOF")

        def unranged_admitted():
            code, out = alpha.execute(f"{KUBECTL} create --dry-run=server -o json -f /tmp/gap-unranged.json 2>/dev/null")
            spec = json.loads(out)["spec"] if code == 0 else {}
            return code == 0 and not spec.get("loadBalancerSourceRanges") and spec.get("externalTrafficPolicy") == "Cluster"

        took = wait_for(unranged_admitted, limit=60)
        if took is not None:
            alpha.succeed(f"{KUBECTL} create -f /tmp/gap-unranged.json")

        def stored_unranged():
            spec = json.loads(alpha.succeed(f"{KUBECTL} get svc gap-unranged -o json"))["spec"]
            return spec.get("loadBalancerSourceRanges"), spec.get("externalTrafficPolicy")

        control("K59 with the bindings away, a LoadBalancer without ranges and with externalTrafficPolicy Cluster is admitted as asked", took is not None and stored_unranged() == (None, "Cluster"), f"after {took} s")
        alpha.succeed(f"systemctl start {guards}")
        closed = seconds_until(alpha, f"! {np} --name=gap2 --dry-run=server", limit=60, interval=2)
        verdict("K67 the guards unit puts the deleted binding back: a NodePort Service is refused again", closed is not None, f"refused after {closed} s")
        alpha.succeed(f"systemctl start {guards}")
        report = alpha.succeed("cat /run/clan-kube/${distro}/services-refused")
        fact("K68 the Service admitted while the guard was away is reported by the next run, and not changed", "default/gap" in report and alpha.execute(f"{KUBECTL} get svc gap")[0] == 0, report.strip()[:300])
        mutated = [line for line in report.splitlines() if line.startswith("default/gap-unranged:")]
        stored = stored_unranged() if took is not None else "never admitted"
        fact("K59 the unranged ETP Cluster Service is reported as one a mutating policy would change, and it is stored unchanged", bool(mutated) and "mutating" in mutated[0] and stored == (None, "Cluster"), f"{mutated}; stored {stored}")
        alpha.succeed(f"{KUBECTL} delete svc gap gap-unranged --ignore-not-found")

    with subtest("cluster admin: the guards come back from the cluster's copy only (DP-K10, item 3)"):
        # A stale object: one the copy no longer holds is not brought
        # back from this server's own generation (its bundle has it).
        binding = "validatingadmissionpolicybinding clan-status-annotations"

        def write_copy(configmap, name):
            body = {key: value for key, value in configmap.items() if key != "status"}
            body["metadata"] = {key: value for key, value in configmap["metadata"].items() if key not in ("managedFields", "resourceVersion", "uid", "creationTimestamp")}
            alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(body)}\nEOF")
            alpha.succeed(f"{KUBECTL} replace -f /tmp/{name}.json")

        original = json.loads(alpha.succeed(f"{KUBECTL} -n kube-system get configmap clan-guards -o json"))
        listed = json.loads(original["data"]["guards.json"])
        kept = [o for o in listed["items"] if not (o["kind"] == "ValidatingAdmissionPolicyBinding" and o["metadata"]["name"] == "clan-status-annotations")]
        stale = json.loads(json.dumps(original))
        stale["data"]["guards.json"] = json.dumps(dict(listed, items=kept))
        write_copy(stale, "stale-copy")
        alpha.succeed(f"{KUBECTL} delete {binding}")
        code = alpha.execute(f"systemctl start {guards}")[0]
        absent = alpha.execute(f"{KUBECTL} get {binding}")[0] != 0
        verdict("K71 the guards unit does not bring back an object the cluster's copy lacks, though its own bundle has it", len(kept) == len(listed["items"]) - 1 and absent, f"unit rc={code}; binding absent {absent}")
        write_copy(original, "copy")
        alpha.succeed(f"systemctl start {guards}")
        back = alpha.execute(f"{KUBECTL} get {binding}")[0] == 0
        control("K71 with the object back in the copy, the same unit brings it back", back, f"binding present {back}")

        # The copy deleted (limit L2): no guard can come back, and the
        # unit says so; the writer's next apply stores it again.
        alpha.succeed(f"{KUBECTL} -n kube-system delete configmap clan-guards")
        alpha.succeed(f"{KUBECTL} delete validatingadmissionpolicybinding clan-service-sources")
        # a deleted binding acts after up to a few seconds (2.3 s on
        # rke2): the unit runs once the gap is real
        acting = seconds_until(alpha, f"{np} --name=k69-gap --dry-run=server -o name", limit=60, interval=1)
        control("K69 without the copy and the binding a NodePort Service is admitted: the delete acts", acting is not None, f"admitted after {acting} s")
        since = alpha.succeed("date +%s").strip()
        code = alpha.execute(f"systemctl start {guards}")[0]
        said = alpha.succeed(f"journalctl -u {guards} --since @{since} --no-pager -o cat")
        verdict("K69 with the guard copy deleted and a binding gone, the guards unit fails and says GUARD COPY MISSING and GUARD DOES NOT HOLD", code != 0 and "GUARD COPY MISSING" in said and "GUARD DOES NOT HOLD" in said, f"rc={code}; {[line for line in said.splitlines() if 'GUARD' in line][:4]}")
        alpha.succeed(f"systemctl restart {bootstrap}", timeout=900)
        alpha.succeed(f"systemctl reset-failed {guards}")
        code = alpha.execute(f"systemctl start {guards}")[0]
        closed = seconds_until(alpha, f"! {np} --name=gap3 --dry-run=server", limit=60, interval=2)
        copied = alpha.execute(f"{KUBECTL} -n kube-system get configmap clan-guards")[0] == 0
        control("K69 after the writer's bootstrap apply the copy is back, the unit succeeds and a NodePort Service is refused again", code == 0 and copied and closed is not None, f"rc={code}; copy {copied}; refused after {closed} s")

    if rke2:
        with subtest("cluster admin: a HelmChart made while its binding was away can only go (DP-K15)"):
            def chart(name):
                return {"apiVersion": "helm.cattle.io/v1", "kind": "HelmChart",
                        "metadata": {"name": name, "namespace": "default", "finalizers": ["clan.lol/hold"]},
                        "spec": {"chart": name, "repo": "http://127.0.0.1:1/"}}

            for name in ["gap-chart", "new-chart"]:
                alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(chart(name))}\nEOF")
            alpha.succeed(f"{KUBECTL} delete validatingadmissionpolicybinding clan-no-helm-charts")
            made = seconds_until(alpha, f"{KUBECTL} create -f /tmp/gap-chart.json", limit=60, interval=2)
            alpha.succeed(f"systemctl start {guards}")
            refused_after = seconds_until(alpha, f"! {KUBECTL} create --dry-run=server -f /tmp/new-chart.json", limit=60, interval=2)
            code, out = alpha.execute(f"{KUBECTL} create --dry-run=server -f /tmp/new-chart.json 2>&1")
            control("K72 a HelmChart is admitted while the binding is away, and a new one is refused once the guards unit put it back", made is not None and refused_after is not None and code != 0 and "clan-no-helm-charts" in out, f"made after {made} s; {out.strip()[:200]}")
            code, out = alpha.execute(f"{KUBECTL} annotate helmchart gap-chart example.com/owner=me 2>&1")
            verdict("K72 the HelmChart made in the gap cannot be updated", code != 0 and "clan-no-helm-charts" in out, out.strip()[:200])
            alpha.succeed(f"{KUBECTL} delete helmchart gap-chart --wait=false")

            def drop_finalizer():
                finalizers = json.loads(alpha.succeed(f"{KUBECTL} get helmchart gap-chart -o json"))["metadata"].get("finalizers", [])
                if "clan.lol/hold" not in finalizers:
                    return True
                index = finalizers.index("clan.lol/hold")
                patch = json.dumps([{"op": "test", "path": f"/metadata/finalizers/{index}", "value": "clan.lol/hold"}, {"op": "remove", "path": f"/metadata/finalizers/{index}"}])
                return alpha.execute(f"{KUBECTL} patch helmchart gap-chart --type json -p '{patch}'")[0] == 0

            dropped = wait_for(drop_finalizer, limit=60, interval=3)
            gone = seconds_until(alpha, f"! {KUBECTL} get helmchart gap-chart", limit=300, interval=3)
            fact("K72 the finalizer of a HelmChart being deleted can be removed, and the delete completes", dropped is not None and gone is not None, f"finalizer removed after {dropped} s; gone after {gone} s")
    hostile_finish()
    print("${lib.toUpper distro}_GUARDS_OK")
  '';
}
