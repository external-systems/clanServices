# <distro>-native-lan: a cluster on a site of kind `lan` (specs/site.md
# §9, D134, D162, D170): three nodes on one dual-stack LAN, declared
# through netif and the `site` service. Pods are routed natively between
# the nodes: no tunnel, no fabric, no routing daemon. `mon` is a machine
# of the LAN that is no node (the site's role `host`).
#
# What it proves, each with a control that shows the check can fail:
#   - every node is Ready with its LAN addresses; Cilium routes natively
#     and no link of a tunnel kind exists on a node (control: the same
#     detector finds a vxlan link made on `mon`);
#   - Kubernetes' allocator gives each node one IPv4 and one IPv6 block
#     of the cluster's ranges, and each node routes the other nodes'
#     blocks to their LAN addresses by itself (D170);
#   - a pod reaches a pod on every other node, both families, the packet
#     travels on the LAN with the two pod addresses in its outer header,
#     and the peer sees the pod's own address (control: `mon` sees the
#     node's address for the same pod);
#   - a dual-stack ClusterIP Service answers on both families from a pod
#     on every node, through backends on other nodes (control: a Service
#     without endpoints does not answer);
#   - toward a machine that is no node a pod leaves behind its node's
#     address, both families (D134; pod IPv4 egress masquerade, the proof
#     lost with NAT64), and that machine has no route to a pod;
#   - the machine that is no node reaches no pod even with a route to it
#     (control: a pod labelled `clan.lol/outside=allow` answers it) and
#     no Kubernetes port of a node (control: a member does);
#   - an IfState reapply under the live cluster changes nothing and keeps
#     the pod routes (N6);
#   - a node that reboots keeps its pod blocks and comes back into the
#     pod network.
# Shared by the k3s suite (services/k3s/tests/vm/native-lan.nix); the
# rke2 twin follows (D159).
{
  lib,
  distro,
}: let
  upper = lib.toUpper distro;
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit = "k3s";
  agentUnit = "k3s";

  # The LAN. The addresses are the NixOS test driver's own for eth1
  # (192.168.1.<n>, 2001:db8:1::<n>), so netif renders what the link
  # already holds. Both lie outside the cluster's native-routing ranges
  # (10.0.0.0/8, fd10::/16): a pod is hidden behind its node toward them.
  number = {
    alpha = 1;
    beta = 2;
    gamma = 3;
    mon = 4;
  };
  address4 = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  address6 = lib.mapAttrs (_: n: "2001:db8:1::${toString n}") number;
  nodeNames = ["alpha" "beta" "gamma"];
  # cilium.id 1: the derived ranges
  podRange4 = "10.1.0.0/16";
  podRange6 = "fd10:1::/56";

  siteSettings = {
    kind = "lan";
    links.node = "lan";
  };
  clusterSettings = {
    network.site = "home";
    # Pinned id (§6.2): keeps the ranges and the HAProxy ports stable.
    cilium.id = 1;
  };

  # a host service on `mon`: answers with the address the request came from
  whoami = pkgs:
    pkgs.writers.writePython3Bin "whoami" {flakeIgnore = ["E501"];} ''
      import socket
      import sys
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


      class Handler(BaseHTTPRequestHandler):
          def do_GET(self):
              body = self.client_address[0].removeprefix("::ffff:").encode()
              self.send_response(200)
              self.send_header("Content-Length", str(len(body)))
              self.end_headers()
              self.wfile.write(body)

          def log_message(self, *args):
              pass


      class Server(ThreadingHTTPServer):
          address_family = socket.AF_INET6

          def server_bind(self):
              self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
              super().server_bind()


      Server(("::", int(sys.argv[1])), Handler).serve_forever()
    '';

  # busybox httpd with two CGI answers: the address it sees, and its pod
  webCommand = "mkdir -p /tmp/cgi-bin && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\nhostname\\n' > /tmp/cgi-bin/host && chmod +x /tmp/cgi-bin/ip /tmp/cgi-bin/host && exec httpd -f -p 8080 -h /tmp";
  daemonSet = name: labels: {
    apiVersion = "apps/v1";
    kind = "DaemonSet";
    metadata = {
      inherit name;
      namespace = "default";
    };
    spec = {
      selector.matchLabels.app = name;
      template = {
        metadata.labels = {app = name;} // labels;
        spec = {
          tolerations = [{operator = "Exists";}];
          terminationGracePeriodSeconds = 1;
          containers = [
            {
              inherit name;
              image = "busybox:1.36.1";
              imagePullPolicy = "IfNotPresent";
              command = ["sh" "-c" webCommand];
            }
          ];
        };
      };
    };
  };
  service = name: selector: {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      inherit name;
      namespace = "default";
    };
    spec = {
      inherit selector;
      ipFamilyPolicy = "RequireDualStack";
      ports = [{port = 8080;}];
    };
  };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      # one pod per node that the guard keeps to the cluster
      (daemonSet "web" {})
      # the control of the guard: a pod opened for the outside (H21)
      (daemonSet "open" {"clan.lol/outside" = "allow";})
      (service "web" {app = "web";})
      # the control of the Service checks: no pod carries this label
      (service "empty" {app = "nothing";})
    ];
  };
in {
  name = "${distro}-native-lan";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      meta.domain = "test.clan";

      machines = lib.mapAttrs (_: _: {}) number;

      instances = {
        # the LAN: one static dual-stack netif link per machine (D149)
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines =
            lib.mapAttrs (name: _: {
              settings.links.lan = {
                interface = "eth1";
                static = {
                  ipv4 = ["${address4.${name}}/24"];
                  ipv6 = ["${address6.${name}}/64"];
                };
                ra = false;
              };
            })
            number;
        };

        # the site: the three nodes, and the machine that is no node
        home = {
          module.name = "site";
          module.input = "self";
          roles = {
            node = {
              settings = siteSettings;
              machines = lib.genAttrs nodeNames (_: {});
            };
            host = {
              settings = siteSettings;
              machines.mon = {};
            };
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles = {
            server = {
              settings = clusterSettings;
              machines.alpha.settings.clusterInit = true;
            };
            agent = {
              settings = clusterSettings;
              machines = {
                beta = {};
                gamma = {};
              };
            };
          };
        };
      };
    };
  };

  nodes = let
    node = {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      # the phases run busybox pods (airgap: preload the image)
      services.${distro}.images = [busyboxImage];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [
          pkgs.kubectl
          pkgs.cilium-cli
          pkgs.socat
          pkgs.tcpdump
          pkgs.curl
        ];
        etc."native-lan/workload.json".text = workload;
      };
    };
  in {
    alpha = node;
    beta = node;
    gamma = node;
    mon = {pkgs, ...}: {
      virtualisation.memorySize = 1024;
      environment.systemPackages = [pkgs.curl pkgs.tcpdump];
      systemd.services.whoami = {
        description = "Answers with the address a request came from";
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          ExecStart = "${lib.getExe (whoami pkgs)} 8080";
          Restart = "always";
        };
      };
      networking.firewall.allowedTCPPorts = [8080];
    };
  };

  testScript = ''
    import ipaddress
    import json
    import time

    ${import ../../../../tests/ifstate-noop.nix}

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    nodes = [alpha, beta, gamma]
    by_name = {node.name: node for node in nodes}
    lan4 = ${builtins.toJSON address4}
    lan6 = ${builtins.toJSON address6}
    POD4 = "${podRange4}"
    POD6 = "${podRange6}"
    TUNNEL_KINDS = {"vxlan", "geneve", "wireguard", "ipip", "sit", "gre", "gretap", "ip6tnl", "ip6gre", "vti", "vti6"}


    def seen_address(body):
        """The client address an answer names, without brackets or the IPv4 mapping."""
        return body.strip().strip("[]").removeprefix("::ffff:")


    def url(address, path=""):
        host = f"[{address}]" if ":" in address else address
        return f"http://{host}:8080{path}"


    def block_in(block, wider):
        """A block lies inside a range of its family."""
        inner = ipaddress.ip_network(block)
        outer = ipaddress.ip_network(wider)
        return inner.version == outer.version and int(outer.network_address) <= int(inner.network_address) and int(inner.broadcast_address) <= int(outer.broadcast_address)


    def tunnel_links(machine):
        """The links of a tunnel kind on a machine: [(name, kind)]."""
        links = json.loads(machine.succeed("ip -d -j link show"))
        return sorted((link["ifname"], link.get("linkinfo", {}).get("info_kind")) for link in links if link.get("linkinfo", {}).get("info_kind") in TUNNEL_KINDS)


    def pod_blocks():
        """Each node's pod blocks as Kubernetes holds them: {node: (IPv4 block, IPv6 block)}."""
        items = json.loads(alpha.succeed(f"{KUBECTL} get nodes -o json"))["items"]
        blocks = {}
        for item in items:
            cidrs = item["spec"].get("podCIDRs", [])
            v4 = [cidr for cidr in cidrs if ":" not in cidr]
            v6 = [cidr for cidr in cidrs if ":" in cidr]
            assert len(v4) == 1 and len(v6) == 1, f"{item['metadata']['name']}: spec.podCIDRs is {cidrs}, not one block per family"
            blocks[item["metadata"]["name"]] = (v4[0], v6[0])
        return blocks


    def pods(app):
        """The running pods of a DaemonSet: {node: {"name", "v4", "v6"}}."""
        items = json.loads(alpha.succeed(f"{KUBECTL} get pods -l app={app} -o json"))["items"]
        found = {}
        for item in items:
            if item["metadata"].get("deletionTimestamp") or item["status"].get("phase") != "Running":
                continue
            ips = [entry["ip"] for entry in item["status"].get("podIPs", [])]
            v4 = [ip for ip in ips if ":" not in ip]
            v6 = [ip for ip in ips if ":" in ip]
            # a pod counts once it holds one address per family
            if len(v4) != 1 or len(v6) != 1:
                continue
            found[item["spec"]["nodeName"]] = {"name": item["metadata"]["name"], "v4": v4[0], "v6": v6[0]}
        return found


    def wait_for_pods(app, timeout=300):
        """One ready pod of the DaemonSet on every node, none of them ending."""
        started = time.time()
        found = {}
        while time.time() - started < timeout:
            ready = alpha.execute(f"{KUBECTL} get daemonset {app} -o jsonpath='{{.status.numberReady}}'")[1].strip()
            found = pods(app) if ready == "3" else {}
            if sorted(found) == ["alpha", "beta", "gamma"]:
                return found
            time.sleep(3)
        raise AssertionError(f"{app}: after {timeout} s the running pods are on {sorted(found)}")


    def fetch(pod, target, path="/cgi-bin/ip", tries=1):
        """wget from a pod: (exit code, body)."""
        command = f"{KUBECTL} exec {pod} -- wget -q -T 4 -O - {url(target, path)} 2>&1"
        code, out = 1, ""
        for _ in range(tries):
            code, out = alpha.execute(command)
            if code == 0:
                break
        return code, out.strip()


    def routes_to_blocks(node, blocks):
        """What `node` lacks: a route to each other node's two blocks, by that node's LAN address, on the node link."""
        missing = []
        for other, (block4, block6) in blocks.items():
            if other == node.name:
                continue
            for flag, block, via in [("-4", block4, lan4[other]), ("-6", block6, lan6[other])]:
                found = json.loads(node.succeed(f"ip -j {flag} route show {block}") or "[]")
                if not any(route.get("gateway") == via and route.get("dev") == "eth1" for route in found):
                    missing.append(f"{block} via {via}: {found}")
        return missing


    def wait_for_routes(node, blocks, limit=120):
        """The direct node routes come with the agent: wait for them, then assert."""
        started = time.time()
        missing = routes_to_blocks(node, blocks)
        while missing and time.time() - started < limit:
            time.sleep(2)
            missing = routes_to_blocks(node, blocks)
        assert missing == [], f"{node.name}: no direct node route for {missing}"


    def on_the_wire(node, wire, action):
        """What a node's LAN card receives of a filter while an action runs: tcpdump's lines."""
        node.succeed(f"rm -f /tmp/cap; (timeout 12 tcpdump -Q in -nli eth1 -c 1 '{wire}' > /tmp/cap 2>/tmp/cap.err &); sleep 3")
        action()
        node.succeed("for i in $(seq 15); do pgrep -x tcpdump >/dev/null || break; sleep 1; done")
        return node.succeed("cat /tmp/cap").strip()


    def pods_cross_nodes(web, check, tries=1):
        """Every pod asks the pod on every other node, both families: the peer sees the pod's own address."""
        for source in sorted(web):
            for target in sorted(web):
                if source == target:
                    continue
                for family in ["v4", "v6"]:
                    code, out = fetch(web[source]["name"], web[target][family], tries=tries)
                    check(code == 0 and seen_address(out) == web[source][family], f"the pod on {target} sees the pod on {source} at its own {family} address", f"{out[-120:]} expected {web[source][family]}")


    def pods_leave_behind_the_node(web, check, tries=1):
        """Every pod asks mon, both families: mon sees the node."""
        for source in sorted(web):
            for family, lan in [("v4", lan4), ("v6", lan6)]:
                code, out = fetch(web[source]["name"], lan["mon"], path="/", tries=tries)
                check(code == 0 and seen_address(out) == lan[source], f"mon sees the pod on {source} as its node ({family})", f"{out[-120:]} expected {lan[source]}")


    def netif_changes_nothing(node):
        code, preview = node.execute("netif-preview")
        print(preview)
        assert code == 0, f"{node.name}: IfState would change a live cluster node:\n{preview}"
        node.succeed("systemctl start netif-drift.service")
        assert_ifstate_noop(node)


    start_all()

    with state_dump_on_failure(nodes + [mon], extra=["ip -d -br link", f"{KUBECTL} get nodes -o wide", f"{KUBECTL} get pods -A -o wide", f"{KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status", "journalctl -u ${serverUnit} --no-pager -l | tail -n 60"]):
        with subtest("the site: netif renders the node link, every machine holds both families and reaches the others"):
            for machine in nodes + [mon]:
                machine.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
                machine.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {lan4[machine.name]}/24 ' >/dev/null", timeout=120)
                machine.succeed(f"ip -o addr show dev eth1 | grep -F ' {lan6[machine.name]}/64 ' >/dev/null")
            for machine in nodes + [mon]:
                for other in lan4:
                    if other == machine.name:
                        continue
                    machine.wait_until_succeeds(f"ping -4 -c 2 -W 2 {lan4[other]}", timeout=60)
                    machine.wait_until_succeeds(f"ping -6 -c 2 -W 2 {lan6[other]}", timeout=60)
            print("NATIVE_LAN_UNDERLAY_OK")

        with subtest("every node is Ready with its LAN addresses"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=600)
            for node in [beta, gamma]:
                node.wait_for_unit("${agentUnit}.service", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta node/gamma --timeout=120s", timeout=600)
            for node in nodes:
                print_versions(node, ["kernel", "ifstate", "nftables", "${distro}"])
                internal = alpha.succeed(f"{KUBECTL} get node {node.name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'").split()
                assert sorted(internal) == sorted([lan4[node.name], lan6[node.name]]), f"{node.name}: InternalIP {internal}"
            alpha.wait_until_succeeds("KUBECONFIG=${kubeconfig} cilium status", timeout=300)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=300)
            observe("cilium version", alpha, "KUBECONFIG=${kubeconfig} cilium version")
            print("NATIVE_LAN_NODES_OK")

        with subtest("no tunnel, no fabric, no routing daemon: Cilium routes natively on the node link"):
            config = json.loads(alpha.succeed(f"{KUBECTL} get configmap -n kube-system cilium-config -o json"))["data"]
            with soft_checks("native routing") as check:
                for key, wanted in [("routing-mode", "native"), ("ipam", "kubernetes"), ("auto-direct-node-routes", "true"), ("devices", "eth1"), ("direct-routing-device", "eth1"), ("enable-ipv4-masquerade", "true"), ("enable-ipv6-masquerade", "true")]:
                    check(config.get(key) == wanted, f"cilium-config {key} is {wanted}", str(config.get(key)))
                for node in nodes:
                    status = alpha.succeed(f"{KUBECTL} -n kube-system exec $({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node.name} -o name) -c cilium-agent -- cilium-dbg status --verbose")
                    routing = [line.strip() for line in status.splitlines() if line.startswith("Routing:")]
                    check(len(routing) == 1 and "Network: Native" in routing[0] and "Host: BPF" in routing[0], f"{node.name}: the agent routes natively, with BPF host routing", f"{routing}")
                    found = tunnel_links(node)
                    check(found == [], f"{node.name} has no link of a tunnel kind", f"{found}")
                    check(node.execute("ip link show cilium_vxlan")[0] != 0 and node.execute("ip link show cilium_geneve")[0] != 0, f"{node.name} has no Cilium tunnel device")
                    check(node.execute("systemctl is-active frr.service")[0] != 0 and node.execute("pgrep -x bgpd")[0] != 0, f"{node.name} runs no routing daemon")
                # the control: the detector finds a tunnel link where one is
                mon.succeed("ip link add tvx0 type vxlan id 7 dstport 4789 local ${address4.mon}")
                found = tunnel_links(mon)
                mon.succeed("ip link del tvx0")
                check(found == [("tvx0", "vxlan")], "control: the detector finds a vxlan link made on mon", f"{found}")
            print("NATIVE_LAN_NO_TUNNEL_OK")

        with subtest("Kubernetes' allocator gives every node one block per family; every node routes the others' blocks to their LAN addresses (D170)"):
            blocks = pod_blocks()
            print(f"FINDING pod blocks: {blocks}")
            with soft_checks("pod blocks") as check:
                check(sorted(blocks) == ["alpha", "beta", "gamma"], "three nodes hold pod blocks", f"{sorted(blocks)}")
                for name, (block4, block6) in blocks.items():
                    check(block_in(block4, POD4), f"{name}: {block4} lies in ${podRange4}")
                    check(block_in(block6, POD6), f"{name}: {block6} lies in ${podRange6}")
                check(len({pair[0] for pair in blocks.values()}) == 3 and len({pair[1] for pair in blocks.values()}) == 3, "no two nodes hold one block", f"{blocks}")
                # no pod pool object: the blocks are the Nodes' (Kubernetes IPAM)
                pools = alpha.execute(f"{KUBECTL} get ciliumpodippools.cilium.io -o name 2>/dev/null")[1].strip()
                check(pools == "", "no CiliumPodIPPool exists", pools)
            for node in nodes:
                wait_for_routes(node, blocks)
                # the control: its own block is no route by a neighbour
                own = json.loads(node.succeed(f"ip -j -4 route show {blocks[node.name][0]}") or "[]")
                assert not any(route.get("gateway") in lan4.values() for route in own), f"{node.name}: its own block is routed to a neighbour: {own}"
            # mon is no node: nothing gives it a route to a pod
            for block in [blocks["alpha"][0], blocks["alpha"][1]]:
                flag = "-6" if ":" in block else "-4"
                assert json.loads(mon.succeed(f"ip -j {flag} route show {block}") or "[]") == [], f"mon holds a route to {block}"
            print("NATIVE_LAN_POD_BLOCKS_OK")

        with subtest("a pod reaches the pod on every other node, both families, with its own address, on the LAN itself"):
            alpha.succeed(f"{KUBECTL} apply -f /etc/native-lan/workload.json")
            web = wait_for_pods("web")
            wait_for_pods("open")
            print(f"FINDING web pods: {web}")
            for name, pod in web.items():
                assert ipaddress.ip_address(pod["v4"]) in ipaddress.ip_network(blocks[name][0]), f"{name}: the pod's {pod['v4']} is outside the node's block {blocks[name][0]}"
                assert ipaddress.ip_address(pod["v6"]) in ipaddress.ip_network(blocks[name][1]), f"{name}: the pod's {pod['v6']} is outside the node's block {blocks[name][1]}"
            # the first packets wait for the endpoints' policy
            with soft_checks("warm-up") as check:
                pods_cross_nodes(web, check, tries=30)
            with soft_checks("pods across nodes") as check:
                pods_cross_nodes(web, check)
                # On the wire of the LAN: gamma's card receives the packet
                # with the two POD addresses in its outer header. A tunnel
                # would show node addresses there.
                for family, flag in [("v4", "ip"), ("v6", "ip6")]:
                    wire = f"{flag} and src host {web['alpha'][family]} and dst host {web['gamma'][family]} and tcp dst port 8080"
                    seen = on_the_wire(gamma, wire, lambda: fetch(web["alpha"]["name"], web["gamma"][family], tries=3))
                    check(web["alpha"][family] in seen and web["gamma"][family] in seen, f"gamma's LAN card receives alpha's pod packet unencapsulated ({family})", seen[-200:])
                    # the control: the same capture while alpha's pod asks
                    # the pod on beta sees nothing
                    seen = on_the_wire(gamma, wire, lambda: fetch(web["alpha"]["name"], web["beta"][family], tries=3))
                    check(seen == "", f"control: the capture is empty while alpha's pod asks beta's ({family})", seen[-200:])
            print("NATIVE_LAN_PODS_OK")

        with subtest("a dual-stack Service answers a pod on every node on both families, through backends on other nodes"):
            service = json.loads(alpha.succeed(f"{KUBECTL} get service web -o json"))["spec"]
            cluster_ips = service["clusterIPs"]
            empty_ips = json.loads(alpha.succeed(f"{KUBECTL} get service empty -o json"))["spec"]["clusterIPs"]
            names = {pod["name"]: node for node, pod in web.items()}
            with soft_checks("service") as check:
                check(len(cluster_ips) == 2 and len({":" in ip for ip in cluster_ips}) == 2, "the Service holds one address per family", f"{cluster_ips}")
                for source in sorted(web):
                    for ip in cluster_ips:
                        family = "v6" if ":" in ip else "v4"
                        backends = set()
                        seen = set()
                        for _ in range(12):
                            code, out = fetch(web[source]["name"], ip, path="/cgi-bin/host")
                            if code == 0 and out in names:
                                backends.add(names[out])
                            code, out = fetch(web[source]["name"], ip)
                            if code == 0:
                                seen.add(seen_address(out))
                        check(len(backends - {source}) >= 1, f"the pod on {source} reaches the Service's {family} address through a backend on another node", f"{sorted(backends)}")
                        # a pod is not hidden toward a pod, also through a Service
                        check(seen <= {web[source][family]} and seen, f"the backends see the pod on {source} at its own {family} address", f"{sorted(seen)}")
                    # the control: a Service without endpoints does not answer
                    code, out = fetch(web[source]["name"], empty_ips[0])
                    check(code != 0, f"control: the Service without endpoints does not answer the pod on {source}", out[-80:])
                code, out = alpha.execute(f"{KUBECTL} exec {web['beta']['name']} -- nslookup web.default.svc.cluster.local 2>&1")
                check(code == 0 and all(ip in out for ip in cluster_ips), "cluster DNS names both addresses of the Service", out.strip()[-200:])
            print("NATIVE_LAN_SERVICE_OK")

        with subtest("toward a machine that is no node a pod leaves behind its node's address, both families (D134)"):
            mon.wait_for_unit("whoami.service")
            with soft_checks("egress warm-up") as check:
                pods_leave_behind_the_node(web, check, tries=10)
            with soft_checks("egress") as check:
                pods_leave_behind_the_node(web, check)
                # mon has no route to a pod: the answer came back because
                # the packet carried the node's address
                for family, flag in [("v4", "-4"), ("v6", "-6")]:
                    route = json.loads(mon.succeed(f"ip -j {flag} route get {web['alpha'][family]} 2>/dev/null || echo '[]'"))
                    check(route == [], f"mon has no route to a pod ({family})", f"{route}")
                # the control of "the peer sees the pod's own address": the
                # same pod, asked by both, is a pod to a pod and a node to mon
                code, to_pod = fetch(web["alpha"]["name"], web["beta"]["v4"])
                code, to_mon = fetch(web["alpha"]["name"], lan4["mon"], path="/")
                check(seen_address(to_pod) == web["alpha"]["v4"] and seen_address(to_mon) == lan4["alpha"] and seen_address(to_pod) != seen_address(to_mon), "control: one pod is itself to a pod and its node to mon", f"{to_pod} / {to_mon}")
            print("NATIVE_LAN_EGRESS_OK")

        with subtest("a machine that is no node reaches no pod and no Kubernetes port; a pod opened for the outside answers it"):
            opened = pods("open")
            # mon is given what a hostile machine of the LAN would set
            # itself: a route to each pod by the pod's node
            for app in [web, opened]:
                for name, pod in app.items():
                    mon.succeed(f"ip -4 route replace {pod['v4']}/32 via {lan4[name]} dev eth1")
                    mon.succeed(f"ip -6 route replace {pod['v6']}/128 via {lan6[name]} dev eth1")
            with soft_checks("outside") as check:
                for name in sorted(web):
                    for family in ["v4", "v6"]:
                        # the control first: the path works for a pod that is opened
                        code, out = mon.execute(f"curl -sS -m 5 {url(opened[name][family], '/cgi-bin/host')} 2>&1")
                        check(code == 0 and out.strip() == opened[name]["name"], f"control: mon reaches the opened pod on {name} ({family})", out.strip()[-120:])
                        code, out = mon.execute(f"curl -sS -m 5 {url(web[name][family], '/cgi-bin/host')} 2>&1")
                        check(code != 0, f"mon does not reach the pod on {name} ({family})", out.strip()[-120:])
                # the node firewall matrix: the kubelet takes the servers,
                # the API the members and the pods; never a machine that is
                # no member
                for port, target, member in [(10250, "beta", alpha), (6443, "alpha", beta)]:
                    for lan in [lan4, lan6]:
                        probe = f"timeout 4 bash -c 'exec 3<>/dev/tcp/{lan[target]}/{port}'"
                        check(member.execute(probe)[0] == 0, f"control: {member.name} connects to {target}:{port} at {lan[target]}")
                        check(mon.execute(probe)[0] != 0, f"mon does not connect to {target}:{port} at {lan[target]}")
                for node in nodes:
                    check(node.execute("nft list table inet kube-${distro} >/dev/null && nft list table inet clan-forward >/dev/null && systemctl start clan-guard-verifier.service")[0] == 0, f"{node.name}: the guard tables are loaded and the verifier passes")
            for app in [web, opened]:
                for name, pod in app.items():
                    mon.succeed(f"ip -4 route del {pod['v4']}/32; ip -6 route del {pod['v6']}/128")
            print("NATIVE_LAN_OUTSIDE_OK")

        with subtest("under the live cluster an IfState reapply changes nothing and keeps the pod routes (N6)"):
            for node in nodes:
                node.wait_for_unit("multi-user.target")
                node.wait_until_succeeds(
                    "a=$(ip -4 route show table all; ip -6 route show table all | grep -v ' expires '); sleep 5; "
                    "b=$(ip -4 route show table all; ip -6 route show table all | grep -v ' expires '); "
                    'test "$a" = "$b"',
                    timeout=120,
                )
            for node in nodes:
                netif_changes_nothing(node)
                missing = routes_to_blocks(node, blocks)
                assert missing == [], f"{node.name}: the reapply removed the pod routes: {missing}"
            with soft_checks("pods after the reapply") as check:
                pods_cross_nodes(web, check, tries=3)
            print("NATIVE_LAN_NETIF_OK")

        with subtest("a node reboots: it keeps its pod blocks and comes back into the pod network"):
            boot_id = alpha.succeed(f"{KUBECTL} get node gamma -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
            # the Cilium operator of the node that goes down gives up
            # its lease: an exit it means
            expect_daemon_abort(r"Leader election lost, shutting down")
            expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
            scan_before_stop(gamma)
            gamma.shutdown()
            # while gamma is down its pods are gone for the others
            code, out = fetch(web["alpha"]["name"], web["gamma"]["v4"])
            assert code != 0, f"the pod on gamma answers while gamma is down: {out}"
            gamma.start()
            gamma.wait_until_succeeds(f"ip -o addr show dev eth1 | grep -F ' {lan4['gamma']}/24 ' >/dev/null", timeout=300)
            gamma.wait_for_unit("${agentUnit}.service", timeout=600)
            alpha.wait_until_succeeds(
                f"test \"$({KUBECTL} get node gamma -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot_id}' && "
                f"{KUBECTL} wait --for=condition=Ready node/gamma --timeout=10s",
                timeout=600,
            )
            after = pod_blocks()
            assert after == blocks, f"the pod blocks changed over the reboot: {blocks} -> {after}"
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=60s", timeout=300)
            # the kubelet ended the node's pods before the shutdown (the
            # kube drain, DP-F22): the DaemonSets make new ones
            alpha.succeed(f"{KUBECTL} delete pod -l app=web --field-selector spec.nodeName=gamma,status.phase!=Running --ignore-not-found --wait=false")
            alpha.succeed(f"{KUBECTL} delete pod -l app=open --field-selector spec.nodeName=gamma,status.phase!=Running --ignore-not-found --wait=false")
            web = wait_for_pods("web", timeout=600)
            assert ipaddress.ip_address(web["gamma"]["v4"]) in ipaddress.ip_network(blocks["gamma"][0]) and ipaddress.ip_address(web["gamma"]["v6"]) in ipaddress.ip_network(blocks["gamma"][1]), f"gamma's new pod {web['gamma']} is outside its blocks {blocks['gamma']}"
            for node in nodes:
                wait_for_routes(node, blocks)
            with soft_checks("warm-up after the reboot") as check:
                pods_cross_nodes(web, check, tries=30)
                pods_leave_behind_the_node(web, check, tries=10)
            with soft_checks("after the reboot") as check:
                pods_cross_nodes(web, check)
                pods_leave_behind_the_node(web, check)
            netif_changes_nothing(gamma)
            alpha.succeed(f"{KUBECTL} get nodes --no-headers | grep -c ' Ready ' | grep -x 3 >/dev/null")
            print("NATIVE_LAN_REBOOT_OK")

    print("${upper}_NATIVE_LAN_OK")
  '';
}
