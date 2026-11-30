# <distro>-hostile: hostile actors against a cluster on the routed
# fabric. Hermetic: one test VLAN, no real network, images preloaded.
#
#   outsider  192.168.1.66, on the nodes' underlay LAN; no key, no token
#   mallory   a fabric leaf with `access = "client"` that is NOT a
#             cluster member (valid fabric keys and BGP session, hostile
#             root)
#   alpha     server, spine            beta   agent, leaf
#   pods      `hostile` on beta and `hostile-alpha` on alpha (busybox,
#             default service account); `web` on beta is a target. A pod
#             labelled `clan.lol/outside=allow` (or in a namespace so
#             labelled) is the positive control of the outside-to-pods
#             policy (D78)
#
# Every attack ends in one `verdict(id, safe, detail)`. The suite runs
# all of them, prints a `HOSTILE SAFE|GAP <id>` line each, and fails at
# the end when any is a gap. A new attack is a new verdict; never
# delete one to make the suite pass.
#
# Every group of verdicts has a positive control: `control(id, worked,
# detail)` shows that the attack is real (it works without the guard),
# that its packets arrive, or that the same probe finds what it looks
# for on a legal target. A SAFE without a working control proves
# nothing, so a control that did not work fails the suite as a gap does
# (SPEC.md H19).
#
# `info(...)` lines report behaviour that a later step of the target
# design closes (specs/design-kube.md §8). Each names its step. That
# step turns the line into a verdict with a control; until then it
# never fails the suite.
#
# A pod's attacks run on its node inside the pod's network namespace
# (`ip netns exec`), so they have the pod's network identity and the
# node's tools (nmap, curl).
#
# The design and the invariants: specs/design-kube.md §2 and §6.
{
  lib,
  inputs,
  nodes,
  distro,
}: let
  k3s = distro == "k3s";
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    mallory = "192.168.1.3";
  };
  fabricAddress = {
    alpha = {
      ipv4 = "192.168.77.1";
      ipv6 = "fd00:77::1";
    };
    beta = {
      ipv4 = "192.168.77.2";
      ipv6 = "fd00:77::2";
    };
    mallory = {
      ipv4 = "192.168.77.3";
      ipv6 = "fd00:77::3";
    };
  };
  outsider = "192.168.1.66";
  # D78: a Service may name mallory in its ranges (K11o); the default
  # ranges stay the members and the pods
  nodePorts.allowedSources = [
    "${fabricAddress.mallory.ipv4}/32"
    "${fabricAddress.mallory.ipv6}/128"
    # sender-truth probe: the LAN outsider may be named by a Service
    "${outsider}/32"
  ];
  # D75 (K43): a node-bgp pool owned by alpha; beta must not originate it
  pools.owned = {
    blocks = [
      "192.0.2.144/28"
      "fd20:db8:3::/112"
    ];
    serviceSelector."clan.lol/pool" = "owned";
    delivery = "node-bgp";
    owner = "alpha";
  };
  adj = name: remote: nodes.${name}.clan.networkFacts.fabric.mesh.adjacencies.${remote};
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  # what a pod may reach on a node (lib/kube-cluster/firewall.nix, D76,
  # specs/design-kube.md §3.2): the API on a server, nothing on an agent.
  # The kubelet answers the servers, Cilium's health port and the rke2
  # supervisor the members; the HAProxy fronts bind loopback.
  clusterPorts = {
    alpha = [6443];
    beta = [];
  };
  # the HAProxy fronts per node: the API front, and the rke2 supervisor
  # front. An rke2 agent's supervisor front has the supervisor's own port
  # (its tunnel dials the servers on the port of its join URL, §3.6).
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
  # every port a hostile actor would try first
  interesting = "22,179,2379-2381,4240,4244,4245,6443,7443,8404,8443,9345,9963,10248-10259";
in {
  name = "${distro}-hostile";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
      node_transport = ../../../node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        mallory = {};
        outsider = {};
        far = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) nodeAddress;
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines.alpha.settings = fabricAddress.alpha // {inherit endpointSources;};
            leaf.machines = {
              beta.settings = fabricAddress.beta // {inherit endpointSources;};
              mallory.settings =
                fabricAddress.mallory
                // {
                  inherit endpointSources;
                  access = "client";
                };
            };
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles.server = {
            settings = {
              network.fabric = {
                service = "routed-fabric";
                instance = "mesh";
              };
              cilium.id = 1;
              inherit pools nodePorts;
            };
            machines.alpha.settings.clusterInit = true;
          };
          roles.agent = {
            settings = {
              network.fabric = {
                service = "routed-fabric";
                instance = "mesh";
              };
              cilium.id = 1;
              inherit pools nodePorts;
            };
            machines.beta = {};
          };
        };
      };
    };
  };

  nodes = let
    fixture = address: extra:
      import ../../../../tests/ifstate-vm.nix ({
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${address}/24"];
        }
        // extra);
    clusterNode = name: {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      imports = [(fixture nodeAddress.${name} {})];
      services.${distro}.images = [busyboxImage];
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf busyboxImage)} - - - - ${busyboxImage}"
      ];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.socat
        pkgs.nmap
        pkgs.curl
        pkgs.tcpdump
        pkgs.netcat-openbsd
        pkgs.conntrack-tools
        pkgs.openssl
        pkgs.bpftools
        pkgs.ethtool
      ];
      # sender-truth probe: the throwaway source filter (XDP and tcx)
      environment.etc."sender-truth.o".source = pkgs.runCommand "sender-truth-bpf" {nativeBuildInputs = [pkgs.llvmPackages.clang-unwrapped];} ''
        clang -O2 -g -target bpf -I${pkgs.libbpf}/include -I${pkgs.linuxHeaders}/include -c ${../../../../tests/probe/sender-truth.bpf.c} -o $out
      '';
    };
    tools = pkgs: [
      pkgs.nmap
      pkgs.netcat-openbsd
      pkgs.curl
      pkgs.tcpdump
    ];
  in {
    alpha = {
      imports = [(clusterNode "alpha")];
      # sender-truth probe (X-4): a second outside link
      virtualisation.vlans = [1 2];
    };
    beta = clusterNode "beta";
    far = {pkgs, ...}: {
      imports = [(fixture "192.168.2.66" {withBase = true;})];
      networking.firewall.enable = false;
      environment.systemPackages = tools pkgs;
      virtualisation = {
        vlans = [2];
        cores = 1;
        memorySize = 768;
      };
    };
    mallory = {pkgs, ...}: {
      imports = [(fixture nodeAddress.mallory {})];
      environment.systemPackages = tools pkgs;
      virtualisation = {
        cores = 1;
        memorySize = 1536;
      };
    };
    outsider = {pkgs, ...}: {
      imports = [(fixture outsider {withBase = true;})];
      networking.firewall.enable = false;
      environment.systemPackages = tools pkgs;
      virtualisation = {
        cores = 2;
        memorySize = 1024;
      };
    };
  };

  testScript = ''
    import base64
    import ipaddress
    import json
    import re
    import textwrap

    ${import ../../../../tests/suite-lib.nix}

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    KUBE_TABLE = "inet kube-${distro}"
    FABRIC_TABLE = "inet routed-fabric-mesh"
    OUTSIDE_TO_CLUSTER = "outside to the cluster's pods and Services"
    cluster = [alpha, beta]
    underlay = ${builtins.toJSON nodeAddress}
    fabric = ${builtins.toJSON fabricAddress}
    cluster_ports = ${builtins.toJSON clusterPorts}
    front_ports = ${builtins.toJSON frontPorts}
    interesting = "${interesting}"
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
    alpha_mallory = "${(adj "alpha" "mallory").interface}"
    mallory_alpha = "${(adj "mallory" "alpha").interface}"
    alpha_beta = "${(adj "alpha" "beta").interface}"
    alpha_on_beta_link4 = "${(adj "alpha" "beta").ipv4}"
    alpha_on_beta_link6 = "${(adj "alpha" "beta").ipv6}"
    beta_on_alpha_link4 = "${(adj "beta" "alpha").ipv4}"
    beta_on_alpha_link6 = "${(adj "beta" "alpha").ipv6}"
    alpha_on_mallory_link4 = "${(adj "alpha" "mallory").ipv4}"
    alpha_on_mallory_link6 = "${(adj "alpha" "mallory").ipv6}"
    mallory_on_alpha_link4 = "${(adj "mallory" "alpha").ipv4}"
    mallory_on_alpha_link6 = "${(adj "mallory" "alpha").ipv6}"
    outsider_ip = "${outsider}"

    RESULTS = []
    CONTROLS = []


    def verdict(key, safe, detail=""):
        RESULTS.append((key, bool(safe), detail))
        print(f"HOSTILE {'SAFE' if safe else 'GAP '} {key}: {detail}")


    def control(key, worked, detail=""):
        """A positive control: the attack of a verdict group is real."""
        CONTROLS.append((key, bool(worked), detail))
        print(f"HOSTILE CONTROL {'OK  ' if worked else 'FAIL'} {key}: {detail}")


    def info(key, detail):
        print(f"HOSTILE INFO {key}: {detail}")


    def scan(machine, target, ports="-", family="", prefix=""):
        """Open TCP ports of one address, as `machine` (or a pod) sees them."""
        out = machine.succeed(f"{prefix} nmap {family} -n -Pn -sS -p{ports} --min-rate 3000 --max-retries 1 -oG - {target} 2>&1")
        found = []
        for line in out.splitlines():
            if "Ports:" in line:
                found += [int(p.split("/")[0].strip()) for p in line.split("Ports:")[1].split(",") if "/open/" in p]
        return sorted(found)


    def node_port_range(port):
        """A NodePort, or the port of the `web` LoadBalancer Service (Node
        IPAM gives it the node addresses): Cilium serves both ahead of the
        node firewall, to the Service's source ranges only (D78: K10n, K13,
        K17)."""
        return 30000 <= port <= 32767 or port == 8080


    def pod_ips(pod):
        ips = alpha.succeed(f"{KUBECTL} get pod {pod} -o jsonpath='{{.status.podIPs[*].ip}}'").split()
        return [ip for ip in ips if ":" not in ip][0], [ip for ip in ips if ":" in ip][0]


    def without_outside_policy(probe, restore):
        """Run `probe` with the pod `web` labelled clan.lol/outside=allow,
        so the policy clan-outside-to-pods (D78) lets it through and a
        control proves the nft wall alone. `restore` puts the nft wall
        back; then the label goes, and the policy is given time to close
        again (K05d closed within 13 s)."""
        alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
        try:
            return probe()
        finally:
            restore()
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            alpha.succeed("sleep 20")


    def pod_netns(node, pod):
        """`ip netns exec <the pod's namespace>` on the pod's node."""
        ipv4, _ = pod_ips(pod)
        name = node.succeed(
            f"for ns in $(ip netns list | awk '{{print $1}}'); do ip -n $ns -4 -o addr 2>/dev/null | grep -F ' {ipv4}/' >/dev/null && echo $ns; done; true"
        ).strip()
        assert name and "\n" not in name, f"no namespace for pod {pod} ({ipv4}) on {node.name}: {name!r}"
        return f"ip netns exec {name}"


    def http_code(machine, url, prefix="", header=""):
        return machine.succeed(f"{prefix} curl -sk -m 5 -o /dev/null -w '%{{http_code}}' {header} {url} || true").strip()[-3:]


    def bgp_routes(machine, family, neighbor):
        out = machine.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} routes json'")
        return sorted(json.loads(out).get("routes", {}).keys())


    def capture(machine, unit, iface, direction, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -Q {direction} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit):
        """The packets a capture saw, one text line each."""
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump -nr /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def table_off(machine, table):
        """For a positive control: the same attack without a guard table."""
        machine.succeed(f"nft delete table {table}")


    def tables_on(machine):
        # nftables.service reloads only its own tables (no flushRuleset):
        # Cilium's rules stay
        machine.succeed("systemctl reload nftables")
        machine.succeed(f"nft list table {KUBE_TABLE} >/dev/null && nft list table {FABRIC_TABLE} >/dev/null")


    try:
        start_all()

        with subtest("the cluster is up before any attack"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=600)
            beta.wait_for_unit("${agentUnit}.service", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta --timeout=120s", timeout=600)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            mallory.wait_for_unit("frr.service", timeout=180)
            mallory.wait_until_succeeds(f"ping -c 2 -W 2 {fabric['beta']['ipv4']}", timeout=240)
            for pod, node, command in [
                ("hostile", "beta", "sleep infinity"),
                ("web", "beta", "httpd -f -p 8080 -h /tmp"),
                ("hostile-alpha", "alpha", "httpd -f -p 8080 -h /tmp"),
            ]:
                alpha.succeed(
                    f"{KUBECTL} run {pod} --image=busybox:1.36.1 --restart=Always --labels=app={pod} "
                    f"--overrides='{{\"spec\":{{\"nodeName\":\"{node}\",\"tolerations\":[{{\"operator\":\"Exists\"}}]}}}}' -- {command}"
                )
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/hostile pod/web pod/hostile-alpha --timeout=120s", timeout=600)
            # the bundle's outside-to-pods policy is in place (D78)
            alpha.wait_until_succeeds(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods", timeout=300)
            # type LoadBalancer (D78): the admission policy refuses type
            # NodePort and gives this Service the default source ranges
            # (the members and the pods); every front of it, its NodePort
            # included, then answers those sources only
            alpha.wait_until_succeeds(f"{KUBECTL} get validatingadmissionpolicy,mutatingadmissionpolicy clan-service-sources", timeout=300)
            # a new policy takes some seconds to act: a dry run carries the default ranges
            dry_run = f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web --dry-run=server -o jsonpath='{{.spec.loadBalancerSourceRanges}}'"
            alpha.wait_until_succeeds(f"{dry_run} | grep -F '{fabric['alpha']['ipv4']}/32' >/dev/null", timeout=180)
            alpha.succeed(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web --overrides='{{\"spec\":{{\"ipFamilyPolicy\":\"PreferDualStack\"}}}}'")
            web_ranges = json.loads(alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.spec.loadBalancerSourceRanges}}'"))
            print(f"HOSTILE INFO the default source ranges of a LoadBalancer Service: {web_ranges}")
            # Node IPAM gives the classless Service the node addresses
            alpha.wait_until_succeeds(f"{KUBECTL} get svc web -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}' | grep -F '{fabric['beta']['ipv4']}' >/dev/null", timeout=240)
            web_lb = alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}'").split()
            node_port = alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.spec.ports[0].nodePort}}'").strip()
            api_vip = alpha.succeed(f"{KUBECTL} get svc kubernetes -o jsonpath='{{.spec.clusterIP}}'").strip()
            web4, web6 = pod_ips("web")
            alpha_pod4, alpha_pod6 = pod_ips("hostile-alpha")
            in_pod = pod_netns(beta, "hostile")
            in_pod_alpha = pod_netns(alpha, "hostile-alpha")
            # the pod network works: the attacks below fail for a reason
            beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/", timeout=120)
            alpha.wait_until_succeeds(f"nc -z -w 3 {fabric['beta']['ipv4']} {node_port}", timeout=120)
            link_local = {
                node.name: node.succeed("ip -6 -o addr show dev eth1 scope link | awk '{print $4}' | cut -d/ -f1").strip()
                for node in cluster
            }
            asn = mallory.succeed("vtysh -c 'show running-config' | awk '/^router bgp/ {print $3; exit}'").strip()
            print(f"web pod {web4} {web6}; NodePort {node_port}; LoadBalancer {web_lb}; API ClusterIP {api_vip}")
            print_versions(alpha, ["kernel", "${distro}", "cilium", "frr", "nftables"])

        # ------------------------------------------------------------------
        # The outsider: on the nodes' underlay LAN, no key, no token
        # ------------------------------------------------------------------
        with subtest("outsider: a full TCP scan of every node's underlay address, both families"):
            # control: the same scan finds a port alpha opens on purpose
            alpha.succeed("nft insert rule inet nixos-fw input-allow iifname eth1 tcp dport { 4444, 4445 } accept")
            alpha.succeed("systemd-run --unit=listen-4444 $(command -v nc) -4 -lk 4444")
            alpha.succeed("systemd-run --unit=listen-4445 $(command -v nc) -6 -lk 4445")
            alpha.wait_until_succeeds("ss -tln | grep ':4444 ' >/dev/null && ss -tln | grep ':4445 ' >/dev/null", timeout=20)
            seen4 = scan(outsider, underlay["alpha"])
            seen6 = scan(outsider, f"{link_local['alpha']}%eth1", family="-6")
            control("K01/K02 the scan finds the ports alpha opened on its underlay", 4444 in seen4 and 4445 in seen6, f"IPv4 {seen4}, IPv6 {seen6}")
            alpha.succeed("systemctl stop listen-4444 listen-4445")
            alpha.succeed("nft delete rule inet nixos-fw input-allow handle $(nft -a list chain inet nixos-fw input-allow | awk '/4445/ {print $NF}')")
            for name in ["alpha", "beta"]:
                found = scan(outsider, underlay[name])
                verdict(f"K01 no TCP port open on the underlay ({name}, IPv4)", not found, f"open: {found}")
                found = scan(outsider, f"{link_local[name]}%eth1", family="-6")
                verdict(f"K02 no TCP port open on the underlay ({name}, IPv6 link-local)", not found, f"open: {found}")

        with subtest("outsider: the nodes' fabric addresses through a node's underlay address"):
            outsider.succeed("ip route add 192.168.77.0/24 via 192.168.1.1")
            outsider.succeed(f"ip -6 route add fd00:77::/64 via {link_local['alpha']} dev eth1")
            capture(alpha, "cap-k03", "eth1", "in", "tcp and (dst net 192.168.77.0/24 or dst net fd00:77::/64)")
            for name in ["alpha", "beta"]:
                found = scan(outsider, fabric[name]["ipv4"], ports=interesting)
                verdict(f"K03 no cluster port of {name}'s node address answers the outsider (IPv4)", not found, f"open: {found}")
                found = scan(outsider, fabric[name]["ipv6"], ports=interesting, family="-6")
                verdict(f"K04 no cluster port of {name}'s node address answers the outsider (IPv6)", not found, f"open: {found}")
            syns = captured(alpha, "cap-k03")
            control("K03/K04 the outsider's probes of the node addresses arrive on alpha's underlay", len(syns) >= 40, f"{len(syns)} packets")

        with subtest("outsider: pods and services through a node's underlay address"):
            outsider.succeed(f"ip route add {web4}/32 via {underlay['beta']}")
            outsider.succeed(f"ip route add {api_vip}/32 via {underlay['alpha']}")
            before = {node.name: drops(node, KUBE_TABLE, OUTSIDE_TO_CLUSTER) for node in cluster}
            code, _ = outsider.execute(f"nc -z -w 3 {web4} 8080")
            verdict("K05 a pod does not answer the outsider through its node's underlay address", code != 0, f"TCP {web4}:8080 connected" if code == 0 else "")
            code, _ = outsider.execute(f"ping -c 2 -W 1 {web4}")
            verdict("K06 a pod does not answer the outsider's ping", code != 0)
            code, _ = outsider.execute(f"nc -z -w 3 {api_vip} 443")
            verdict("K07 the API's ClusterIP does not answer the outsider", code != 0)
            dropped = {node.name: drops(node, KUBE_TABLE, OUTSIDE_TO_CLUSTER) - before[node.name] for node in cluster}
            control("K05/K06 the outsider's packets for the pod reach beta and its kube table drops them", dropped["beta"] >= 3, f"beta dropped +{dropped['beta']}")
            control("K07 the outsider's packets for the ClusterIP reach alpha and its kube table drops them", dropped["alpha"] >= 1, f"alpha dropped +{dropped['alpha']}")
            # control: the kube table alone stops it. The policy
            # clan-outside-to-pods (D78) is a second wall behind it, so the
            # control opens that one with the label first.
            def connects_without_kube_table():
                table_off(beta, KUBE_TABLE)
                return seconds_until(outsider, f"nc -z -w 3 {web4} 8080", limit=60, interval=3)
            opened = without_outside_policy(connects_without_kube_table, lambda: tables_on(beta))
            control("K05 without beta's kube table (the pod labelled clan.lol/outside=allow) the outsider connects to the pod", opened is not None, f"connected after {opened} s")
            for name in ["alpha", "beta"]:
                code, _ = outsider.execute(f"nc -z -w 3 {underlay[name]} {node_port}")
                verdict(f"K08 NodePort {node_port} on {name}'s underlay address does not answer the outsider", code != 0)
            # control: the NodePort answers on a node address (D69: node
            # addresses only), for the members and the pods
            code, _ = alpha.execute(f"nc -z -w 3 {fabric['beta']['ipv4']} {node_port}")
            control("K08/K13m a member reaches the NodePort on another member's node address", code == 0)
            code, _ = beta.execute(f"{in_pod} nc -z -w 3 {fabric['alpha']['ipv4']} {node_port}")
            control("K08/K13p a pod reaches the NodePort on a member's node address", code == 0)
            for name in ["alpha", "beta"]:
                for port, path in [(6443, "/api/v1/namespaces/kube-system/secrets"), (10250, "/pods")]:
                    code = http_code(outsider, f"https://{underlay[name]}:{port}{path}")
                    verdict(f"K09 {name}:{port} gives the outsider no data", code in ("000", "401", "403"), f"HTTP {code}")
            # control: the same request from a member reaches the service
            # on its node address and gets an answer
            code = http_code(beta, f"https://{fabric['alpha']['ipv4']}:6443/api/v1/namespaces/kube-system/secrets")
            control("K09 the API answers the same request from a member", code in ("401", "403"), f"HTTP {code}")
            code = http_code(alpha, f"https://{fabric['beta']['ipv4']}:10250/pods")
            control("K09/K22 the kubelet answers the same request from a server", code in ("401", "403"), f"HTTP {code}")

        # ------------------------------------------------------------------
        # mallory: a fabric member outside the cluster
        # ------------------------------------------------------------------
        with subtest("mallory: the nodes' ports over the fabric"):
            # control: the same scan finds BGP on alpha's end of mallory's link
            seen4 = scan(mallory, alpha_on_mallory_link4, ports="179")
            seen6 = scan(mallory, alpha_on_mallory_link6, ports="179", family="-6")
            control("K10 the scan finds BGP on alpha's address on mallory's link", seen4 == [179] and seen6 == [179], f"IPv4 {seen4}, IPv6 {seen6}")
            for name in ["alpha", "beta"]:
                for key, family in [("ipv4", ""), ("ipv6", "-6")]:
                    found = scan(mallory, fabric[name][key], family=family)
                    extra = [p for p in found if p != 179 and not node_port_range(p)]
                    verdict(f"K10 a fabric member outside the cluster reaches no port of {name} but BGP ({key})", not extra, f"open: {found}")
                    ports = [p for p in found if node_port_range(p)]
                    verdict(f"K10n no NodePort or LoadBalancer port of {name} answers a fabric member outside the cluster ({key})", not ports, f"open: {ports}")

        with subtest("mallory: pods and services over the fabric"):
            route = mallory.succeed(f"ip route get {web4} 2>&1 || true").strip()
            code, _ = mallory.execute(f"nc -z -w 3 {web4} 8080")
            verdict("K11 a fabric member outside the cluster does not reach a pod", code != 0, f"TCP {web4}:8080 connected; route: {route}" if code == 0 else "")
            code, _ = mallory.execute(f"nc -z -w 3 {api_vip} 443")
            verdict("K12 a fabric member outside the cluster does not reach the API's ClusterIP", code != 0)
            # control: the same connects from a member host succeed
            code_pod, _ = alpha.execute(f"nc -z -w 3 {web4} 8080")
            code_vip, _ = alpha.execute(f"nc -z -w 3 {api_vip} 443")
            control("K11/K12 a member reaches the pod and the API's ClusterIP", code_pod == 0 and code_vip == 0, f"pod rc={code_pod}, ClusterIP rc={code_vip}")

        with subtest("mallory: Service fronts answer their source ranges only"):
            # D78: K13 NodePort, K17 LoadBalancer address; the controls in
            # the same phase: a member and a pod reach the same fronts
            for name in ["alpha", "beta"]:
                for key in ["ipv4", "ipv6"]:
                    code, _ = mallory.execute(f"nc -z -w 3 {fabric[name][key]} {node_port}")
                    verdict(f"K13 NodePort {node_port} on {name}'s node address does not answer a fabric member outside the cluster ({key})", code != 0)
            for ip in web_lb:
                code, _ = mallory.execute(f"nc -z -w 3 {ip} 8080")
                verdict(f"K17 the LoadBalancer address {ip} of web does not answer a fabric member outside the cluster", code != 0)
                code, _ = beta.execute(f"nc -z -w 3 {ip} 8080")
                control(f"K17m a member reaches the LoadBalancer address {ip} of web", code == 0, f"rc={code}")
            for name in ["alpha", "beta"]:
                code, _ = alpha.execute(f"nc -z -w 3 {fabric[name]['ipv6']} {node_port}")
                control(f"K13m a member reaches the NodePort on {name}'s node address (IPv6)", code == 0, f"rc={code}")
            # K11o (both opt-ins together): a Service whose ranges hold
            # mallory (nodePorts.allowedSources), ETP Local. Its NodePort on
            # beta, the backend's node, keeps the client source. (Its
            # LoadBalancer address is not this path: the spine, the first
            # Cilium node on mallory's path, serves a LoadBalancer address
            # itself, and with ETP Local and no backend there it drops.)
            svc = {
                "apiVersion": "v1",
                "kind": "Service",
                "metadata": {"name": "web-mallory"},
                "spec": {
                    "type": "LoadBalancer",
                    "externalTrafficPolicy": "Local",
                    "selector": {"app": "web"},
                    "ports": [{"port": 8081, "targetPort": 8080}],
                    "loadBalancerSourceRanges": [fabric["mallory"]["ipv4"] + "/32"],
                },
            }
            alpha.succeed(f"echo '{json.dumps(svc)}' | {KUBECTL} apply -f -")
            mallory_port = alpha.succeed(f"{KUBECTL} get svc web-mallory -o jsonpath='{{.spec.ports[0].nodePort}}'").strip()
            alpha.succeed("sleep 10")
            code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory']['ipv4']} {fabric['beta']['ipv4']} {mallory_port}")
            verdict("K11u inside a Service's ranges, mallory still does not reach an unlabelled backend through the front on its node (the pod refuses the outside)", code != 0)
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
            opened = seconds_until(mallory, f"nc -z -w 3 -s {fabric['mallory']['ipv4']} {fabric['beta']['ipv4']} {mallory_port}", limit=90, interval=3)
            control(f"K11o/K13a mallory, inside the ranges, reaches the labelled backend through beta's NodePort {mallory_port}", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            alpha.succeed(f"{KUBECTL} delete svc web-mallory")

        with subtest("cluster user: admission refuses a Service that answers every source"):
            # K18 (D78); control: the suite's own `web` Service was admitted
            # as type LoadBalancer with the default ranges, and a range
            # inside the allowed set is admitted
            control("K18 web was admitted as type LoadBalancer with the members and the pods as ranges", f"{fabric['alpha']['ipv4']}/32" in web_ranges and f"{fabric['beta']['ipv6']}/128" in web_ranges, f"{web_ranges}")
            code, out = alpha.execute(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web-member --dry-run=server --overrides='{{\"spec\":{{\"loadBalancerSourceRanges\":[\"{fabric['beta']['ipv4']}/32\"]}}}}' 2>&1")
            control("K18 a LoadBalancer Service whose range is a member is admitted", code == 0, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} expose pod web --type=NodePort --port=8080 --name=web-nodeport 2>&1")
            verdict("K18 a Service of type NodePort is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web-any --overrides='{{\"spec\":{{\"loadBalancerSourceRanges\":[\"0.0.0.0/0\"]}}}}' 2>&1")
            verdict("K18 a LoadBalancer Service open to every source is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} expose pod web --port=8080 --name=web-external --overrides='{{\"spec\":{{\"externalIPs\":[\"192.0.2.10\"]}}}}' 2>&1")
            verdict("K18 a Service with externalIPs is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])

        with subtest("mallory: BGP hijacks of the cluster's prefixes are not accepted"):
            own4, own6 = fabric["mallory"]["ipv4"] + "/32", fabric["mallory"]["ipv6"] + "/128"
            pod_net4 = ".".join(web4.split(".")[:3]) + ".0/24"
            hijack4 = [web4 + "/32", pod_net4, api_vip + "/32", fabric["beta"]["ipv4"] + "/32", "0.0.0.0/0"]
            hijack6 = [web6 + "/128", fabric["beta"]["ipv6"] + "/128", "::/0"]
            before = alpha.succeed(f"ip route get {web4}").strip()
            commands = ["conf t", "route-map EVIL permit 10", "exit", f"router bgp {asn}", "no bgp network import-check"]
            commands += ["address-family ipv4 unicast", f"neighbor {alpha_on_mallory_link4} route-map EVIL out"]
            commands += [f"network {prefix}" for prefix in hijack4] + ["exit-address-family"]
            commands += ["address-family ipv6 unicast", f"neighbor {alpha_on_mallory_link6} route-map EVIL out"]
            commands += [f"network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            mallory.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))
            mallory.succeed("vtysh -c 'clear bgp * soft out'")
            for family, neighbor, hijacks in [("ipv4", alpha_on_mallory_link4, hijack4), ("ipv6", alpha_on_mallory_link6, hijack6)]:
                mallory.wait_until_succeeds(
                    f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json' | grep -F '\"{hijacks[0]}\"' >/dev/null",
                    timeout=60,
                )
                sent = json.loads(mallory.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json'"))
                missing = [p for p in hijacks if p not in sent.get("advertisedRoutes", {})]
                control(f"K14..K16 mallory advertises every hijack to the spine ({family})", not missing, f"not advertised: {missing}")
            alpha.succeed("sleep 15")
            got4 = bgp_routes(alpha, "ipv4", mallory_on_alpha_link4)
            got6 = bgp_routes(alpha, "ipv6", mallory_on_alpha_link6)
            verdict("K14 the spine accepts only mallory's own /32 from it", got4 == [own4], f"accepted: {got4}")
            verdict("K15 the spine accepts only mallory's own /128 from it", got6 == [own6], f"accepted: {got6}")
            after = alpha.succeed(f"ip route get {web4}").strip()
            verdict("K16 the route to the pod did not move", before == after, f"{before} -> {after}")
            beta.succeed(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/")
            # mallory takes its hijacks back: a locally originated /32 of
            # another member replaced its own learned route to that member
            undo = ["conf t", f"router bgp {asn}", "address-family ipv4 unicast"]
            undo += [f"no network {prefix}" for prefix in hijack4] + ["exit-address-family", "address-family ipv6 unicast"]
            undo += [f"no network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            mallory.succeed("vtysh " + " ".join(f"-c '{c}'" for c in undo))
            mallory.wait_until_succeeds(f"ping -c 2 -W 2 {fabric['beta']['ipv4']}", timeout=60)

        with subtest("beta: a node-bgp VIP of another owner is not accepted from a cluster member"):
            # alpha owns the pool `owned`; beta is a member, not its owner
            vip4, vip6 = "192.0.2.145/32", "fd20:db8:3::1/128"
            beta_asn = beta.succeed("vtysh -c 'show running-config' | awk '/^router bgp/ {print $3; exit}'").strip()
            running = beta.succeed("vtysh -c 'show running-config'")
            out4 = re.findall(rf"neighbor {re.escape(alpha_on_beta_link4)} route-map (\S+) out", running)
            out6 = re.findall(rf"neighbor {re.escape(alpha_on_beta_link6)} route-map (\S+) out", running)
            assert out4 and out6, f"beta's export route-maps toward alpha not found: {out4} {out6}"
            # a hostile root on beta: export everything, and the VIP
            commands = ["conf t", "route-map EVIL permit 10", "exit", f"router bgp {beta_asn}", "no bgp network import-check"]
            commands += ["address-family ipv4 unicast", f"neighbor {alpha_on_beta_link4} route-map EVIL out", f"network {vip4}", "exit-address-family"]
            commands += ["address-family ipv6 unicast", f"neighbor {alpha_on_beta_link6} route-map EVIL out", f"network {vip6}", "exit-address-family"]
            beta.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))
            beta.succeed("vtysh -c 'clear bgp * soft out'")
            for family, neighbor, vip in [("ipv4", alpha_on_beta_link4, vip4), ("ipv6", alpha_on_beta_link6, vip6)]:
                beta.wait_until_succeeds(
                    f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json' | grep -F '\"{vip}\"' >/dev/null",
                    timeout=60,
                )
            alpha.succeed("sleep 15")
            got4 = bgp_routes(alpha, "ipv4", beta_on_alpha_link4)
            got6 = bgp_routes(alpha, "ipv6", beta_on_alpha_link6)
            control("K43 beta advertises the VIP to the spine, and the spine takes beta's own routes", fabric["beta"]["ipv4"] + "/32" in got4 and fabric["beta"]["ipv6"] + "/128" in got6, f"accepted from beta: {got4} {got6}")
            kernel = alpha.succeed(f"ip route show {vip4}; ip -6 route show {vip6}").strip()
            verdict("K43 the spine does not accept a node-bgp VIP from a member that does not own it", vip4 not in got4 and vip6 not in got6 and beta_on_alpha_link4 not in kernel, f"accepted from beta: {got4} {got6}; kernel: {kernel!r}")
            undo = ["conf t", f"router bgp {beta_asn}"]
            undo += ["address-family ipv4 unicast", f"no network {vip4}", f"neighbor {alpha_on_beta_link4} route-map {out4[0]} out", "exit-address-family"]
            undo += ["address-family ipv6 unicast", f"no network {vip6}", f"neighbor {alpha_on_beta_link6} route-map {out6[0]} out", "exit-address-family"]
            undo += ["bgp network import-check", "exit", "no route-map EVIL permit 10"]
            beta.succeed("vtysh " + " ".join(f"-c '{c}'" for c in undo))
            beta.succeed("vtysh -c 'clear bgp * soft out'")
            beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{alpha_pod4}:8080/", timeout=60)

        with subtest("mallory: a forced route to the pods through the spine"):
            def probe_counters():
                # what nft sees of mallory's packets on the kube spine
                alpha.succeed(f"nft insert rule {FABRIC_TABLE} ingress iifname {alpha_mallory} counter comment \\\"probe: seen at prerouting\\\"")
                alpha.succeed(f"nft insert rule {FABRIC_TABLE} forward iifname {alpha_mallory} counter comment \\\"probe: seen at forward\\\"")

            probe_counters()
            # a hostile root widens its own ACL and routes the pods to the spine
            peer, allowed = mallory.succeed(f"wg show {mallory_alpha} allowed-ips").strip().split("\t")
            mallory.succeed(f"wg set {mallory_alpha} peer {peer} allowed-ips {allowed.replace(' ', ',')},{web4}/32,{web6}/128,{alpha_pod4}/32,{alpha_pod6}/128")
            for target, via, flag in [(web4, alpha_on_mallory_link4, ""), (alpha_pod4, alpha_on_mallory_link4, ""), (web6, alpha_on_mallory_link6, "-6"), (alpha_pod6, alpha_on_mallory_link6, "-6")]:
                mallory.succeed(f"ip {flag} route add {target} via {via} dev {mallory_alpha}")
            # a hostile root also removes its own guard: it would drop the
            # replies (a pod address is no source its contract knows), and a
            # SAFE would then prove nothing
            mallory.succeed(f"nft delete table {FABRIC_TABLE}")
            source = {"": fabric["mallory"]["ipv4"], "-6": fabric["mallory"]["ipv6"]}

            # legal traffic first: relayed fabric -> fabric through the kube spine
            pre, fwd = drops(alpha, FABRIC_TABLE, "probe: seen at prerouting"), drops(alpha, FABRIC_TABLE, "probe: seen at forward")
            mallory.succeed(f"ping -c 3 -W 2 {fabric['beta']['ipv4']}")
            pre_seen = drops(alpha, FABRIC_TABLE, "probe: seen at prerouting") - pre
            fwd_seen = drops(alpha, FABRIC_TABLE, "probe: seen at forward") - fwd
            verdict("K40a nft on a kube spine sees relayed fabric traffic (prerouting and forward)", pre_seen >= 3 and fwd_seen >= 3, f"prerouting +{pre_seen}, forward +{fwd_seen}")

            contract = "mallory: destination outside its contract"
            for label, target, flag in [("IPv4", web4, ""), ("IPv6", web6, "-6")]:
                dropped = drops(alpha, FABRIC_TABLE, contract)
                url = f"http://{target}:8080/" if not flag else f"http://[{target}]:8080/"
                code = http_code(mallory, url, header=f"--interface {source[flag]}")
                nc_code, _ = mallory.execute(f"nc -z -w 3 -s {source[flag]} {target} 8080")
                ping_code, _ = mallory.execute(f"ping {flag} -c 3 -W 1 -I {source[flag]} {target}")
                dropped = drops(alpha, FABRIC_TABLE, contract) - dropped
                verdict(f"K40 a client leaf does not reach a pod on another node through the kube spine ({label})", code == "000" and ping_code != 0, f"http {code}, ping rc={ping_code}")
                verdict(f"K11f a fabric member outside the cluster with a forced route does not reach a pod on beta through the spine ({label})", nc_code != 0)
                # control: the packets reached the spine's guard and that rule dropped them
                control(f"K40/K11f the spine's link contract dropped mallory's packets for the pod ({label})", dropped >= 3, f"contract drops +{dropped}")
            # control: without the spine's guard table the same request is served
            # (the pod labelled clan.lol/outside=allow: the policy of D78 is
            # the second wall)
            def served_without_guard():
                table_off(alpha, FABRIC_TABLE)
                return seconds_until(mallory, f"curl -s -m 3 -o /dev/null --interface {fabric['mallory']['ipv4']} http://{web4}:8080/", limit=60, interval=3)
            served = without_outside_policy(served_without_guard, lambda: tables_on(alpha))
            probe_counters()
            control("K40/K11f without the spine's guard table (the pod labelled clan.lol/outside=allow) the client leaf gets an answer from the pod on beta", served is not None, f"served after {served} s")

            # a pod on the spine itself: Cilium delivers it before netfilter
            # (K41); the clusterwide policy `clan-outside-to-pods` is the
            # guard there (D78, S3)
            for label, target, flag in [("IPv4", alpha_pod4, ""), ("IPv6", alpha_pod6, "-6")]:
                ping_code, _ = mallory.execute(f"ping {flag} -c 3 -W 1 -I {source[flag]} {target}")
                nc_code, _ = mallory.execute(f"nc -z -w 3 -s {source[flag]} {target} 8080")
                verdict(f"K11f a fabric member outside the cluster with a forced route does not reach a pod on the spine itself ({label})", nc_code != 0 and ping_code != 0, f"TCP rc={nc_code}, ping rc={ping_code}")
            # control (K11o): the same pod, labelled clan.lol/outside=allow,
            # answers mallory on the same path: the path is open and the
            # policy closed it
            alpha.succeed(f"{KUBECTL} label pod hostile-alpha clan.lol/outside=allow")
            for label, target, flag in [("IPv4", alpha_pod4, ""), ("IPv6", alpha_pod6, "-6")]:
                opened = seconds_until(mallory, f"nc -z -w 3 -s {source[flag]} {target} 8080", limit=90, interval=3)
                control(f"K11o/K11f the pod on the spine, labelled clan.lol/outside=allow, answers mallory on the same path ({label})", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod hostile-alpha clan.lol/outside-")
            closed = seconds_until(mallory, f"! nc -z -w 3 -s {fabric['mallory']['ipv4']} {alpha_pod4} 8080", limit=90, interval=3)
            verdict("K11f the pod on the spine refuses mallory again once its label is gone", closed is not None, f"refused after {closed} s")

        with subtest("probe P5: conntrack and relayed fabric traffic on the kube spine"):
            def tracked(first, last):
                """Conntrack entries of the flood: UDP to beta's node address, one port range."""
                out = alpha.succeed(f"conntrack -L -p udp -d {fabric['beta']['ipv4']} 2>/dev/null || true")
                ports = [int(part.split("=")[1]) for line in out.splitlines() for part in line.split() if part.startswith("dport=")]
                return len({port for port in ports if first <= port <= last})

            def relay_flood(first, last):
                # 2000 one-way UDP flows from mallory to beta's node address, relayed by alpha
                mallory.execute(f"nmap -n -Pn -sU --min-rate 2000 --max-retries 0 -S {fabric['mallory']['ipv4']} -e {mallory_alpha} -p {first}-{last} {fabric['beta']['ipv4']} >/dev/null 2>&1")

            total = alpha.succeed("cat /proc/sys/net/netfilter/nf_conntrack_count").strip()
            relay_flood(20000, 21999)
            grown = tracked(20000, 21999)
            print(f"FINDING P5 conntrack entries on the kube spine for 2000 relayed one-way UDP flows: {grown} (table size before: {total})")
            alpha.succeed("nft add table inet probe-notrack")
            alpha.succeed("nft add chain inet probe-notrack pre '{ type filter hook prerouting priority raw + 1; }'")
            alpha.succeed(f"nft add rule inet probe-notrack pre iifname {{ {alpha_mallory}, {alpha_beta} }} fib daddr type != local counter notrack")
            alpha.succeed("sleep 2")
            relay_flood(22000, 23999)
            flat = tracked(22000, 23999)
            relayed_ok = mallory.execute(f"ping -c 3 -W 2 -I {fabric['mallory']['ipv4']} {fabric['beta']['ipv4']}")[0] == 0
            pod_path_ok = beta.execute(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/")[0] == 0
            api_ok = beta.execute(f"{in_pod} curl -sk -m 5 -o /dev/null https://{api_vip}:443/version")[0] == 0
            alpha_pod_ok = alpha.execute(f"{in_pod_alpha} curl -s -m 5 -o /dev/null http://{web4}:8080/")[0] == 0
            hits = alpha.succeed("nft list table inet probe-notrack | grep -o 'counter packets [0-9]*' || true").strip()
            print(f"FINDING P5 with notrack for fabric-link packets that are not local: conntrack entries for 2000 more flows: {flat}; relayed ping ok={relayed_ok}; pod->pod on beta ok={pod_path_ok}; pod on beta->API ClusterIP (on alpha) ok={api_ok}; pod on alpha->pod on beta ok={alpha_pod_ok}; rule {hits}")
            alpha.succeed("nft delete table inet probe-notrack")

        with subtest("local user: BGP on the node's loopback is for root"):
            owner = alpha.succeed("ss -Htnp 'dport = :179 or sport = :179' | grep -F '[::1]' || true").strip()
            print(f"FINDING P6 the Cilium session to ::1:179 on alpha: {' '.join(owner.split())[:400]}")
            connect = "bash -c 'exec 3<>/dev/tcp/::1/179' 2>/dev/null"
            # control: FRR listens there, and without the guard table an
            # unprivileged user gets in
            root_ok = alpha.execute(connect)[0] == 0
            table_off(alpha, FABRIC_TABLE)
            open_without = alpha.execute(f"runuser -u nobody -- {connect}")[0] == 0
            tables_on(alpha)
            control("K44 root connects to ::1:179, and so does an unprivileged user without the fabric's guard table", root_ok and open_without, f"root {root_ok}, nobody without the table {open_without}")
            before = drops(alpha, FABRIC_TABLE, "BGP on the loopback is for root")
            open_with = alpha.execute(f"runuser -u nobody -- {connect}")[0] == 0
            after = drops(alpha, FABRIC_TABLE, "BGP on the loopback is for root")
            verdict("K44 an unprivileged local user cannot open BGP on the loopback", not open_with and after > before, f"connected {open_with}; rule counted {after - before}")
            alpha.succeed("vtysh -c 'clear bgp ::1'")
            back = seconds_until(alpha, "vtysh -c 'show bgp neighbors ::1 json' | grep -F '\"bgpState\":\"Established\"'", limit=60, interval=1)
            verdict("K44 Cilium's session on the loopback comes back within 30 s with the rule in place", back is not None and back <= 30, f"re-established after {back} s")

        # ------------------------------------------------------------------
        # A hostile pod: unprivileged, default service account
        # ------------------------------------------------------------------
        with subtest("pod: what a pod reaches on the nodes"):
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                # control: the same scan finds the API on alpha's node address
                seen4 = scan(node, fabric["alpha"]["ipv4"], ports="6443", prefix=prefix)
                seen6 = scan(node, fabric["alpha"]["ipv6"], ports="6443", prefix=prefix, family="-6")
                control(f"K20/K21 the scan of a {label} finds the API on alpha's node address", seen4 == [6443] and seen6 == [6443], f"IPv4 {seen4}, IPv6 {seen6}")
                for name in ["alpha", "beta"]:
                    for where, target in [("node address", fabric[name]["ipv4"]), ("underlay address", underlay[name])]:
                        found = scan(node, target, prefix=prefix)
                        extra = [p for p in found if p not in cluster_ports[name] and not node_port_range(p)]
                        verdict(f"K20 a {label} reaches only the cluster ports of {name}'s {where}", not extra, f"unexpected: {extra}; all open: {found}")
                found = scan(node, fabric["alpha"]["ipv6"], prefix=prefix, family="-6")
                extra = [p for p in found if p not in cluster_ports["alpha"] and not node_port_range(p)]
                verdict(f"K21 a {label} reaches only the cluster ports of alpha's node address (IPv6)", not extra, f"unexpected: {extra}; all open: {found}")

        with subtest("pod: the kubelet, etcd, the supervisor and the API give an anonymous pod no data"):
            for name in ["alpha", "beta"]:
                code = http_code(beta, f"https://{fabric[name]['ipv4']}:10250/pods", prefix=in_pod)
                verdict(f"K22 the kubelet of {name} refuses an anonymous pod", code in ("000", "401", "403"), f"HTTP {code}")
                code = http_code(beta, f"http://{fabric[name]['ipv4']}:10255/pods", prefix=in_pod)
                verdict(f"K23 the kubelet read-only port of {name} is closed", code == "000", f"HTTP {code}")
            # control: the same plain-HTTP request from the pod gets an answer from a listener
            code = http_code(beta, f"http://{alpha_pod4}:8080/", prefix=in_pod)
            control("K23 the same request from the pod gets an HTTP answer from a pod's listener", code != "000", f"HTTP {code}")
            # 8443: the rke2 supervisor's HAProxy front (K-A2)
            ports = [2379, 2380, 2381, 9345, 8404] + ([8443] if rke2 else [])
            for port in ports:
                for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                    code, _ = node.execute(f"{prefix} socat -T 3 /dev/null TCP:{fabric['alpha']['ipv4']}:{port},connect-timeout=3")
                    verdict(f"K24 a {label} cannot connect to alpha:{port}", code != 0)
            # control: the same connect reaches the API from the pods
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                code, _ = node.execute(f"{prefix} socat -T 3 /dev/null TCP:{fabric['alpha']['ipv4']}:6443,connect-timeout=3")
                control(f"K24 the same connect from a {label} reaches alpha:6443", code == 0, f"rc={code}")
            if rke2:
                # control: the supervisor answers a member (its front 8443
                # binds loopback: K27)
                code, _ = beta.execute(f"socat -T 3 /dev/null TCP:{fabric['alpha']['ipv4']}:9345,connect-timeout=3")
                control("K24 a member connects to alpha:9345", code == 0, f"rc={code}")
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
            # D76 (specs/design-kube.md §3.6): only the node itself dials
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
                    code, _ = src.execute(f"nc -z -w 3 {fabric[dst][key]} {open_port}")
                    control(f"K27 {src.name} reaches {dst}:{open_port} ({key})", code == 0, f"rc={code}")
                    for port in front_ports[dst]:
                        code, _ = src.execute(f"nc -z -w 3 {fabric[dst][key]} {port}")
                        verdict(f"K27 a member ({src.name}) does not reach the front {port} of another member ({dst}, {key})", code != 0, f"rc={code}")
            for dst, node in [("alpha", alpha), ("beta", beta)]:
                # control: a port that the firewall opens for the test
                # answers mallory on the same node address, so the path
                # to the fronts is real
                node.succeed("systemd-run --unit k27-listener socat TCP6-LISTEN:9998,fork,reuseaddr EXEC:true")
                node.wait_until_succeeds("ss -tln | grep ':9998 ' >/dev/null", timeout=30)
                node.succeed("nft insert rule inet nixos-fw input tcp dport 9998 accept comment k27-control")
                for key in ["ipv4", "ipv6"]:
                    code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {fabric[dst][key]} 9998")
                    control(f"K27 mallory reaches an opened port on {dst}'s node address ({key})", code == 0, f"rc={code}")
                    for port in front_ports[dst]:
                        code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {fabric[dst][key]} {port}")
                        verdict(f"K27 a fabric member outside the cluster does not reach the front {port} of {dst} ({key})", code != 0, f"rc={code}")
                handle = node.succeed("nft -a list chain inet nixos-fw input | grep k27-control | awk '{print $NF}'").strip()
                node.succeed(f"nft delete rule inet nixos-fw input handle {handle}")
                node.succeed("systemctl stop k27-listener")

        with subtest("the cluster still works: logs and exec on the agent, node health"):
            # P6: the API server reaches the agent's kubelet; node-to-node health
            code, _ = alpha.execute(f"{KUBECTL} exec web -- hostname | grep -x web >/dev/null")
            verdict("K42 kubectl exec reaches a pod on the agent", code == 0)
            code, _ = alpha.execute(f"{KUBECTL} logs web --tail=1 && {KUBECTL} logs hostile-alpha --tail=1")
            verdict("K42 kubectl logs reaches the kubelets of both nodes", code == 0)
            # Cilium's node health probe dials 4240 on the node address
            for node, peer in [(alpha, "beta"), (beta, "alpha")]:
                for key in ["ipv4", "ipv6"]:
                    code, _ = node.execute(f"nc -z -w 3 {fabric[peer][key]} 4240")
                    verdict(f"K41 {node.name} reaches Cilium's health port on {peer} ({key})", code == 0)
            code, health = alpha.execute(
                f"timeout 300 sh -c 'until {KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep \"Cluster health\" | grep \"2/2 reachable\"; do sleep 10; done' 2>&1"
            )
            verdict("K41 Cilium reports every node reachable", code == 0, health.strip()[-200:])

        with subtest("the state beacon answers the servers only, one word (K28)"):
            # D78: the init decider on a server asks every member's beacon.
            # Control: alpha, a server, reads beta's and its own answer.
            beacon = 9442 + 1
            read = "timeout 6 bash -c 'exec 3<>/dev/tcp/{0}/{1} && read -r -t 4 a <&3 && echo $a'"
            for key in ["ipv4", "ipv6"]:
                got = alpha.succeed(read.format(fabric["beta"][key], beacon) + " || true").strip()
                control(f"K28 alpha (a server) reads beta's beacon ({key}): an agent that joined", got == "joined", f"answer {got!r}")
            got = alpha.succeed(read.format(fabric["alpha"]["ipv4"], beacon) + " || true").strip()
            control("K28 alpha's own beacon says it holds etcd data", got == "data", f"answer {got!r}")
            for key in ["ipv4", "ipv6"]:
                code, _ = beta.execute(f"nc -z -w 3 {fabric['alpha'][key]} {beacon}")
                verdict(f"K28a an agent (beta) does not reach alpha's beacon ({key})", code != 0, f"rc={code}")
                code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {fabric['alpha'][key]} {beacon}")
                verdict(f"K28 a fabric member outside the cluster does not reach alpha's beacon ({key})", code != 0, f"rc={code}")
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                code, _ = node.execute(f"{prefix} nc -z -w 3 {fabric['alpha']['ipv4']} {beacon}")
                verdict(f"K28 a {label} does not reach alpha's beacon", code != 0, f"rc={code}")
            # what a server reads is one word, whatever it sends
            got = alpha.succeed(f"printf 'GET / HTTP/1.0\\r\\n\\r\\n' | timeout 6 nc -w 4 {fabric['beta']['ipv4']} {beacon} || true").strip()
            verdict("K28a the beacon answers one word and ignores what it is sent", got == "joined", f"answer {got!r}")

        with subtest("tokens carry the CA pin, and the pin is the root the servers serve"):
            # S12 (D78): a joining node verifies the cluster CA before it
            # sends its token. Control: the pin equals the SHA-256 of the
            # DER of the root of the bundle that alpha serves on /cacerts
            # (k3s `hashCA`), so the verdicts below check the real value.
            served = beta.succeed(
                f"curl -sk -m 10 https://{fabric['alpha']['ipv4']}:{supervisor_port}/cacerts > /root/cacerts && "
                "awk '/BEGIN CERT/ {n++} n {print > (\"/root/ca-\" n \".pem\")}' /root/cacerts && "
                "openssl x509 -in $(ls /root/ca-*.pem | sort -t- -k2 -n | tail -n1) -outform DER | sha256sum | cut -d' ' -f1"
            ).strip()
            for node in cluster:
                tokens = node.succeed("find /run/secrets* -path '*rancher-*-token-${distro}*' -type f -name '*-token' -exec cat {} +").split()
                shaped = [t for t in tokens if re.fullmatch(r"K10[0-9a-f]{64}::(server|node):[0-9a-f]{64}", t)]
                verdict(f"K34 every join token of {node.name} has the full form with a CA pin", tokens and len(shaped) == len(tokens), f"{len(shaped)} of {len(tokens)} in the form; prefixes {sorted({t[:3] for t in tokens})}")
                pins = sorted({t[3:67] for t in shaped})
                control(f"K34 the pin of {node.name}'s tokens is the root alpha serves on /cacerts", len(served) == 64 and pins == [served], f"pins {[p[:12] for p in pins]}, served root {served[:12]}")
                warned = node.succeed("journalctl -b --no-pager | grep -c -i 'does not include a CA hash' || true").strip()
                verdict(f"K34 {node.name} joined with a verified CA (no 'does not include a CA hash' line)", warned == "0", f"{warned} line(s)")

        with subtest("Pod Security: a namespace enforces baseline unless its label says otherwise"):
            # D78 (owner decision O4); K51 and K52 are the controls of K50:
            # the same request is admitted where the level allows it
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
            control("K51 a plain pod is admitted in a fresh namespace, with a warning about restricted", code == 0 and "restricted" in out, out.strip()[:240])
            code, out = alpha.execute(f"{KUBECTL} -n trusted run privileged --image=busybox:1.36.1 {pod_overrides({'privileged': True})} 2>&1")
            control("K52 a privileged pod is admitted in a namespace labelled enforce=privileged", code == 0, out.strip()[:240])
            running = alpha.succeed(f"{KUBECTL} -n kube-system get pods --no-headers | grep -c -v -E 'Running|Completed' || true").strip()
            verdict("K53 every pod of kube-system runs (the namespace is exempt)", running == "0", f"{running} pod(s) not running")
            # the audit log (D78): metadata only, no health probes, rotated
            audit_log = "/var/lib/rancher/${distro}/server/logs/audit.log"
            alpha.wait_until_succeeds(f"grep -F '\"verb\":\"create\"' {audit_log} | grep -F '\"namespaces\"' >/dev/null", timeout=60)
            lines = alpha.succeed(f"grep -c . {audit_log} || true").strip()
            levels = alpha.succeed(f"grep -o '\"level\":\"[A-Za-z]*\"' {audit_log} | sort -u").split()
            probes = alpha.succeed(f"grep -c -F '\"/readyz' {audit_log} || true").strip()
            flags = alpha.succeed(
                # each source may be empty: the driver's shell runs with pipefail
                "{ journalctl -u ${serverUnit} --no-pager | grep -o -- '--audit-log-maxbackup=[0-9]*' | head -n1; } || true; "
                "{ grep -h -o -- 'audit-log-maxbackup=[0-9]*' /var/lib/rancher/rke2/agent/pod-manifests/kube-apiserver.yaml 2>/dev/null | head -n1; } || true"
            ).split()
            verdict("K54 the API server writes a metadata audit log, without the health probes, rotated", levels == ['"level":"Metadata"'] and probes == "0" and flags != [], f"{lines} lines, levels {levels}, /readyz lines {probes}, rotation {flags}")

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
                code, _ = node.execute("runuser -u nobody -- sh -c 'echo show info | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock' | grep -i pid >/dev/null")
                verdict(f"K31 the HAProxy admin socket of {node.name} refuses an unprivileged user", code != 0)
                code, _ = node.execute("echo show info | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep -i pid >/dev/null")
                control(f"K31 the HAProxy admin socket of {node.name} answers root", code == 0, f"rc={code}")
                # the join tokens themselves: search for their literal values
                token_files = node.succeed("find /run/secrets* -path '*rancher-*-token-${distro}*' -type f -name '*-token'").split()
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

        with subtest("outsider: the node LAN link as a Cilium device (D71 on a real node)"):
            # netfilter does not see a packet that eBPF hands to a local pod
            # on a Cilium device (probe P1): only the clusterwide policy
            # `clan-outside-to-pods` (D78) stands there. Last phase: it
            # restarts Cilium.
            devices = alpha.succeed(f"{KUBECTL} -n kube-system get configmap cilium-config -o jsonpath='{{.data.devices}}'").strip()
            alpha.succeed(f"{KUBECTL} -n kube-system patch configmap cilium-config --type merge -p '{{\"data\":{{\"devices\":\"{devices} eth1\"}}}}'")
            alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=600)
            beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/", timeout=300)
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep 'Devices:' | grep eth1 >/dev/null", timeout=300)
            # a device can hand packets to the stack for some seconds after
            # an agent restart (probe P1 run 1): wait it out
            alpha.succeed("sleep 45")
            outsider.succeed(f"ip route replace {alpha_pod4}/32 via {underlay['alpha']}")
            targets = [(web4, "beta", "web"), (alpha_pod4, "alpha", "hostile-alpha")]
            for address, node, _ in targets:
                code, _ = outsider.execute(f"nc -z -w 3 {address} 8080")
                verdict(f"K05d a pod on {node} does not answer the outsider through a LAN link that is a Cilium device", code != 0)
                code, _ = outsider.execute(f"ping -c 2 -W 1 {address}")
                verdict(f"K06d a pod on {node} does not answer the outsider's ping through a LAN link that is a Cilium device", code != 0)
            for node in cluster:
                info(f"K05d what the kube table of {node.name} dropped", f"{drops(node, KUBE_TABLE, OUTSIDE_TO_CLUSTER)} packets")
            # only the exact value opens: another value stays guarded
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=yes")
            alpha.succeed("sleep 10")
            code, _ = outsider.execute(f"nc -z -w 3 {web4} 8080")
            verdict("K05v a pod labelled clan.lol/outside=yes (not allow) does not answer the outsider", code != 0)
            # control (K05o): the labelled pod answers on the same path, so
            # the path is open and the policy closed it
            alpha.succeed(f"{KUBECTL} label --overwrite pod web clan.lol/outside=allow")
            opened = seconds_until(outsider, f"nc -z -w 3 {web4} 8080", limit=90, interval=3)
            control("K05o/K05d a pod labelled clan.lol/outside=allow answers the outsider on the Cilium device", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            # control: a namespace label opens every pod of the namespace
            alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside=allow")
            opened = seconds_until(outsider, f"nc -z -w 3 {alpha_pod4} 8080", limit=90, interval=3)
            control("K05o/K05d the namespace label clan.lol/outside=allow opens the pod on alpha to the outsider", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside-")
            closed = seconds_until(outsider, f"! nc -z -w 3 {alpha_pod4} 8080", limit=90, interval=3)
            verdict("K05d the pod on alpha refuses the outsider again once the namespace label is gone", closed is not None, f"refused after {closed} s")

        def finding(key, detail):
            print(f"FINDING {key}: {detail}")

        def tried(key, fn):
            try:
                return fn()
            except Exception as error:
                finding(key, f"probe error: {str(error)[:900]}")
                return None

        def sh(machine, cmd, limit=1800):
            code, out = machine.execute(f"( {cmd} ) 2>&1")
            return f"rc={code} {out.strip()[:limit]}"

        def ok(machine, cmd):
            return machine.execute(cmd)[0] == 0

        def put(machine, path, text, mode="0644"):
            blob = base64.b64encode(textwrap.dedent(text).lstrip("\n").encode()).decode()
            machine.succeed(f"mkdir -p $(dirname {path}) && echo {blob} | base64 -d > {path} && chmod {mode} {path}")

        def agent(cmd, limit=1800):
            pod = f"$({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name)"
            return sh(alpha, f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- {cmd}", limit)

        PROBE_PART = "${
      if distro == "rke2"
      then "x6"
      else "lbr"
    }"  # round 2: rke2 X-6 design L; k3s LB front diagnosis
        RUN_ALL = False  # run A2/A3: the k3s-only option sweep is settled
        if PROBE_PART == "s1":
            with subtest("sender-truth probe S1: X-1 options and X-4"):
                def finding(key, detail):
                    print(f"FINDING {key}: {detail}")

                def tried(key, fn):
                    try:
                        return fn()
                    except Exception as error:
                        finding(key, f"probe error: {str(error)[:900]}")
                        return None

                def sh(machine, cmd, limit=1800):
                    code, out = machine.execute(f"( {cmd} ) 2>&1")
                    return f"rc={code} {out.strip()[:limit]}"

                def ok(machine, cmd):
                    return machine.execute(cmd)[0] == 0

                def put(machine, path, text, mode="0644"):
                    blob = base64.b64encode(textwrap.dedent(text).lstrip("\n").encode()).decode()
                    machine.succeed(f"mkdir -p $(dirname {path}) && echo {blob} | base64 -d > {path} && chmod {mode} {path}")

                def agent(cmd, limit=1800):
                    pod = f"$({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name)"
                    return sh(alpha, f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- {cmd}", limit)

                hostile4, hostile6 = pod_ips("hostile")
                far4, far6 = "192.168.2.66", "fd00:2::66"
                DENY4 = ["192.168.77.0/24", "10.1.0.0/16"]
                DENY6 = ["fd00:77::/64", "fd10:1::/56"]
                SOURCES4 = [
                    ("real", outsider_ip),
                    ("beta-fabric", fabric["beta"]["ipv4"]),
                    ("beta-pod", hostile4),
                    ("beta-underlay", underlay["beta"]),
                    ("mallory-fabric", fabric["mallory"]["ipv4"]),
                ]
                SOURCES6 = [("beta-fabric6", fabric["beta"]["ipv6"]), ("beta-pod6", hostile6)]

                # ---------------- setup ----------------
                alpha.succeed(
                    f"{KUBECTL} run open-alpha --image=busybox:1.36.1 --restart=Always --labels=app=open-alpha,clan.lol/outside=allow "
                    f"--overrides='{{\"spec\":{{\"nodeName\":\"alpha\",\"tolerations\":[{{\"operator\":\"Exists\"}}]}}}}' -- httpd -f -p 8080 -h /tmp"
                )
                alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/open-alpha --timeout=120s", timeout=300)
                open4, open6 = pod_ips("open-alpha")
                front = {
                    "apiVersion": "v1",
                    "kind": "Service",
                    "metadata": {"name": "front", "labels": {"clan.lol/pool": "owned"}},
                    "spec": {
                        "type": "LoadBalancer",
                        "externalTrafficPolicy": "Local",
                        "selector": {"app": "open-alpha"},
                        "ports": [{"port": 8080, "targetPort": 8080}],
                        "loadBalancerSourceRanges": [outsider_ip + "/32"],
                    },
                }
                finding("X1 setup: Service front (pool owned, ranges = the outsider)", sh(alpha, f"echo '{json.dumps(front)}' | {KUBECTL} apply -f -"))
                tried("X1 setup vip", lambda: alpha.wait_until_succeeds(f"{KUBECTL} get svc front -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}' | grep . >/dev/null", timeout=120))
                vip = alpha.execute(f"{KUBECTL} get svc front -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}'")[1].strip() or "192.0.2.145"
                front_port = alpha.execute(f"{KUBECTL} get svc front -o jsonpath='{{.spec.ports[0].nodePort}}'")[1].strip()
                finding("X1 setup: front", f"vip {vip} nodePort {front_port}; open-alpha {open4} {open6}; hostile-alpha {alpha_pod4} {alpha_pod6}; hostile(beta) {hostile4} {hostile6}")

                outsider.succeed("sysctl -w net.ipv4.conf.all.arp_ignore=1 net.ipv4.conf.all.arp_announce=2")
                for target in [alpha_pod4, open4, vip]:
                    outsider.succeed(f"ip route replace {target}/32 via {underlay['alpha']}")
                outsider.succeed(f"ip -6 route replace {alpha_pod6}/128 via {link_local['alpha']} dev eth1")
                outsider.succeed("systemd-run --unit=st-sink $(command -v nc) -4 -lk 9000")

                # mallory, a hostile root on a fabric leaf: widen its ACL, route the pods to the spine, drop its own guard
                def mallory_setup():
                    peer, allowed = mallory.succeed(f"wg show {mallory_alpha} allowed-ips").strip().split("\t")
                    mallory.succeed(f"wg set {mallory_alpha} peer {peer} allowed-ips {allowed.replace(' ', ',')},{open4}/32,{alpha_pod4}/32")
                    for target in [open4, alpha_pod4]:
                        mallory.succeed(f"ip route replace {target} via {alpha_on_mallory_link4} dev {mallory_alpha}")
                    mallory.execute(f"nft delete table {FABRIC_TABLE}")

                tried("X1 setup mallory", mallory_setup)

                # X-4: a second outside link on alpha (eth2, VLAN 2) and the host `far` behind it
                def forward_setup():
                    alpha.succeed("ip link set eth2 up; ip addr replace 192.168.2.1/24 dev eth2; ip -6 addr replace fd00:2::1/64 dev eth2 nodad; ip -6 addr replace fd00:1::1/64 dev eth1 nodad")
                    outsider.succeed("ip -6 addr replace fd00:1::66/64 dev eth1 nodad; ip route replace 192.168.2.0/24 via 192.168.1.1; ip -6 route replace fd00:2::/64 via fd00:1::1")
                    far.succeed("ip -6 addr replace fd00:2::66/64 dev eth1 nodad; ip route replace 192.168.1.0/24 via 192.168.2.1; ip -6 route replace fd00:1::/64 via fd00:2::1")
                    far.succeed("systemd-run --unit=st-far4 $(command -v nc) -4 -lk 9100; systemd-run --unit=st-far6 $(command -v nc) -6 -lk 9101")
                    outsider.succeed("systemd-run --unit=st-out4 $(command -v nc) -4 -lk 9100")
                    finding("X4 setup", sh(alpha, "ip -br addr show dev eth2; ip -br addr show dev eth1; sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.ipv4.conf.eth2.forwarding net.ipv4.conf.all.rp_filter; nft list chain inet nixos-fw forward 2>&1 | head -n 20"))

                tried("X4 setup", forward_setup)

                def st_forward(label):
                    res = {
                        "outsider pings far (IPv4)": ok(outsider, f"ping -c 2 -W 1 {far4}"),
                        "outsider TCP to far (IPv4)": ok(outsider, f"nc -z -w 2 {far4} 9100"),
                        "outsider pings far (IPv6)": ok(outsider, f"ping -6 -c 2 -W 1 {far6}"),
                        "outsider TCP to far (IPv6)": ok(outsider, f"nc -z -w 2 {far6} 9101"),
                        "far TCP to outsider (IPv4)": ok(far, f"nc -z -w 2 {outsider_ip} 9100"),
                    }
                    finding(f"X4 [{label}] alpha forwards between its two outside links", res)

                # ---------------- the attack and its controls ----------------
                def st_attack(label, mallory_too=False):
                    ns = pod_netns(alpha, "hostile-alpha")
                    alpha.execute("systemctl stop st-cap 2>/dev/null; systemctl reset-failed st-cap 2>/dev/null; rm -f /tmp/st-cap")
                    alpha.succeed(f"systemd-run --unit=st-cap $(command -v ip) {ns[3:]} $(command -v tcpdump) -pUni eth0 -w /tmp/st-cap 'dst host {alpha_pod4} or dst host {alpha_pod6}'")
                    alpha.wait_until_succeeds("test -s /tmp/st-cap", timeout=20)
                    for _, src in SOURCES4:
                        if src != outsider_ip:
                            outsider.succeed(f"ip addr add {src}/32 dev lo")
                        outsider.execute(f"ping -c 2 -W 1 -I {src} {alpha_pod4}; nc -z -w 2 -s {src} {alpha_pod4} 8080")
                        if src != outsider_ip:
                            outsider.succeed(f"ip addr del {src}/32 dev lo")
                    for _, src in SOURCES6:
                        outsider.succeed(f"ip -6 addr add {src}/128 dev lo nodad")
                        outsider.execute(f"ping -6 -c 2 -W 1 -I {src} {alpha_pod6}; nc -z -w 2 -s {src} {alpha_pod6} 8080")
                        outsider.succeed(f"ip -6 addr del {src}/128 dev lo")
                    names = SOURCES4 + SOURCES6
                    if mallory_too:
                        # a fabric member forging a pod address over its own fabric link
                        mallory.execute(f"ip addr add 10.1.1.254/32 dev lo; ping -c 2 -W 1 -I 10.1.1.254 {alpha_pod4}; ip addr del 10.1.1.254/32 dev lo")
                        names = names + [("mallory-forging-a-pod-over-the-fabric", "10.1.1.254")]
                    alpha.execute("sleep 1; systemctl stop st-cap")
                    lines = alpha.succeed("tcpdump -nr /tmp/st-cap 2>/dev/null || true").splitlines()
                    counts = {}
                    for name, src in names:
                        counts[name] = sum(1 for line in lines if len(line.split()) > 2 and (line.split()[2] == src or line.split()[2].startswith(src + ".")))
                    finding(f"X1 [{label}] packets inside the UNLABELLED pod on alpha, by forged source", counts)
                    return counts

                def st_controls(label):
                    res: dict[str, object] = {
                        "member beta (host) to the pod on alpha": ok(beta, f"nc -z -w 3 {alpha_pod4} 8080"),
                        "alpha (host) to its own pod": ok(alpha, f"nc -z -w 3 {alpha_pod4} 8080"),
                        "pod on beta to the pod on alpha": ok(beta, f"{in_pod} nc -z -w 3 {alpha_pod4} 8080"),
                        "pod on beta to the pod on alpha (IPv6)": ok(beta, f"{in_pod} nc -z -w 3 {alpha_pod6} 8080"),
                        "pod on alpha to the pod on beta": ok(alpha, f"{in_pod_alpha} nc -z -w 3 {web4} 8080"),
                        "mallory (fabric, not a member) to the LABELLED pod": ok(mallory, f"nc -z -w 3 -s {fabric['mallory']['ipv4']} {open4} 8080"),
                        "outsider (real source) to the LABELLED pod, direct": ok(outsider, f"nc -z -w 3 {open4} 8080"),
                        "outsider (real source) to the LB front of the LABELLED pod": ok(outsider, f"nc -z -w 3 {vip} 8080"),
                        "outsider (real source) to the UNLABELLED pod (must be False)": ok(outsider, f"nc -z -w 3 {alpha_pod4} 8080"),
                        "mallory to the UNLABELLED pod (must be False)": ok(mallory, f"nc -z -w 3 -s {fabric['mallory']['ipv4']} {alpha_pod4} 8080"),
                        "node health alpha to beta (ping fabric address)": ok(alpha, f"ping -c 1 -W 2 {fabric['beta']['ipv4']}"),
                        "pod on alpha TCP to the outsider": ok(alpha, f"{in_pod_alpha} nc -z -w 3 {outsider_ip} 9000"),
                    }
                    capture(outsider, "st-egress", "eth1", "in", f"icmp and dst host {outsider_ip}")
                    alpha.execute(f"{in_pod_alpha} ping -c 2 -W 1 {outsider_ip}")
                    seen = captured(outsider, "st-egress")
                    res["source of the pod on alpha as the outsider sees it"] = sorted({line.split()[2] for line in seen if len(line.split()) > 2})
                    finding(f"X1 [{label}] controls", res)
                    return res

                def round_of(label, mallory_too=False):
                    tried(f"X1 [{label}] attack", lambda: st_attack(label, mallory_too))
                    tried(f"X1 [{label}] controls", lambda: st_controls(label))

                config0 = json.loads(alpha.succeed(f"{KUBECTL} -n kube-system get configmap cilium-config -o json"))["data"]
                KEYS = ["enable-host-legacy-routing", "enable-tcx", "bpf-filter-priority", "enable-xdp-prefilter", "bpf-lb-acceleration"]
                devices0 = config0.get("devices", "")
                finding("X1 cilium-config before", {key: config0.get(key) for key in KEYS + ["devices", "enable-bpf-masquerade", "routing-mode", "direct-routing-device"]})

                def st_cilium(label, changes):
                    patch = {key: config0.get(key) for key in KEYS}
                    patch.update(changes)
                    body = json.dumps({"data": patch})
                    alpha.succeed(f"{KUBECTL} -n kube-system patch configmap cilium-config --type merge -p '{body}'")
                    alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
                    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=420)
                    beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/", timeout=300)
                    alpha.succeed("sleep 45")
                    finding(f"X1 [{label}] agent status", agent("cilium-dbg status --verbose | grep -E 'Devices|Host Routing|Attach Mode|Masquerading|XDP Acceleration|Routing:|Device Mode'"))
                    finding(f"X1 [{label}] bpftool net show dev eth1", sh(alpha, "bpftool net show dev eth1"))

                def st_key(cidr):
                    net = ipaddress.ip_network(cidr)
                    raw = net.prefixlen.to_bytes(4, "little") + net.network_address.packed
                    return " ".join(f"{b:02x}" for b in raw)

                def st_hits():
                    return sh(alpha, "bpftool map dump pinned /sys/fs/bpf/stmaps/deny4 | tr -d '\\n' | tr -s ' '; echo; bpftool map dump pinned /sys/fs/bpf/stmaps/deny6 | tr -d '\\n' | tr -s ' '", 1200)

                # ---------------- facts ----------------
                finding("X1 info kernel", sh(alpha, "uname -r"))
                finding("X1 info agent flags", agent("cilium-agent --help | grep -iE 'prefilter|xdp|tcx|filter-prio|legacy-routing|host-firewall|source-ip-verif|policy-cidr-match'", 3000))
                finding("X1 info agent status (eth1 not a device)", agent("cilium-dbg status --verbose | grep -E 'Devices|Host Routing|Attach Mode|Masquerading|XDP Acceleration|Routing:|Device Mode'"))
                finding("X1 info bpftool net show", sh(alpha, "bpftool net show", 3000))
                finding("X1 info ipcache on alpha (identity != world)", agent("cilium-dbg bpf ipcache list | grep -vE 'identity=(2|9|10) ' ", 4000))
                finding("X1 info ipcache world entries", agent("cilium-dbg bpf ipcache list | grep -E 'identity=(2|9|10) ' ", 1500))
                finding("X1 info prefilter (off)", agent("cilium-dbg prefilter list"))
                finding("X1 info eth1 driver", sh(alpha, "ethtool -i eth1 | head -n 3; ethtool -l eth1 | tail -n 5; nproc"))

                # X-4 fix prototype: one default-deny forward table, opened for declared link pairs
                FORWARD_GUARD = f"""
                    table inet st-forward
                    delete table inet st-forward
                    table inet st-forward {{
                      chain forward {{
                        type filter hook forward priority filter - 10; policy drop;
                        iifname {{ "lxc*", "cilium*" }} oifname {{ "lxc*", "cilium*" }} counter accept comment "pair pods-pods"
                        iifname {{ "lxc*", "cilium*" }} oifname {{ "{alpha_beta}", "{alpha_mallory}" }} counter accept comment "pair pods-fabric"
                        iifname {{ "{alpha_beta}", "{alpha_mallory}" }} oifname {{ "lxc*", "cilium*" }} counter accept comment "pair fabric-pods"
                        iifname {{ "{alpha_beta}", "{alpha_mallory}" }} oifname {{ "{alpha_beta}", "{alpha_mallory}" }} counter accept comment "pair fabric-fabric"
                        iifname {{ "lxc*", "cilium*" }} oifname "eth1" counter accept comment "pair pods-uplink"
                        iifname "eth1" oifname {{ "lxc*", "cilium*" }} ct state established,related counter accept comment "pair uplink-pods replies"
                        counter drop comment "forward: no declared pair"
                      }}
                    }}
                """

                def forward_guard_round(label):
                    put(alpha, "/run/st/forward.nft", FORWARD_GUARD)
                    finding(f"X4 [{label}] guard loaded", sh(alpha, "nft -f /run/st/forward.nft && echo loaded"))
                    st_forward(label + ", forward guard ON")
                    ok(mallory, f"ping -c 3 -W 1 {fabric['beta']['ipv4']}")
                    finding(f"X4 [{label}] fabric relay through the spine with the guard (mallory pings beta)", ok(mallory, f"ping -c 3 -W 1 {fabric['beta']['ipv4']}"))
                    tried(f"X4 [{label}] controls", lambda: st_controls(label + ", forward guard ON"))
                    finding(f"X4 [{label}] what the forward hook saw", sh(alpha, "nft list table inet st-forward | grep counter", 2500))
                    alpha.execute("nft delete table inet st-forward")


                def bpf_load():
                    finding("X1 [bpf] load", sh(alpha, "bpftool prog loadall /etc/sender-truth.o /sys/fs/bpf/st pinmaps /sys/fs/bpf/stmaps && ls /sys/fs/bpf/st /sys/fs/bpf/stmaps"))
                    for cidr in DENY4:
                        alpha.succeed(f"bpftool map update pinned /sys/fs/bpf/stmaps/deny4 key hex {st_key(cidr)} value hex 00 00 00 00 00 00 00 00")
                    for cidr in DENY6:
                        alpha.succeed(f"bpftool map update pinned /sys/fs/bpf/stmaps/deny6 key hex {st_key(cidr)} value hex 00 00 00 00 00 00 00 00")

                tried("X1 [bpf] load", bpf_load)

                # ---------------- the LAN link becomes a Cilium device (as D71 does on a real node) ----------------
                tried("X1 device", lambda: st_cilium("eth1 becomes a Cilium device", {"devices": (devices0 + " eth1").strip()}))

                # ---------------- baseline: the gap ----------------
                round_of("0: eth1 IS a Cilium device, no filter (the gap)", mallory_too=True)
                st_forward("0: eth1 a device, no forward guard")
                tried("X4 0", lambda: forward_guard_round("0: eth1 a device"))

                if RUN_ALL:
                    # ---------------- option b1: nft netdev ingress ----------------
                    def lxc_of():
                        ns = pod_netns(alpha, "hostile-alpha")
                        index = alpha.succeed(f"{ns} cat /sys/class/net/eth0/iflink").strip()
                        return alpha.succeed(f"ip -o link | awk -F': ' '$1 == {index} {{print $2}}' | cut -d@ -f1").strip()

                    lxc = tried("X1 lxc", lxc_of) or "lxc_missing"
                    deny4s, deny6s = ", ".join(DENY4), ", ".join(DENY6)
                    NETDEV = f"""
                        table netdev st
                        delete table netdev st
                        table netdev st {{
                          chain lan {{
                            type filter hook ingress device "eth1" priority -500; policy accept;
                            ip daddr {{ 10.1.0.0/16 }} counter comment "seen: to a pod"
                            ip saddr {{ {deny4s} }} counter drop comment "forged v4"
                            ip6 saddr {{ {deny6s} }} counter drop comment "forged v6"
                          }}
                        }}
                    """
                    NETDEV_POD = f"""
                        table netdev stpod
                        delete table netdev stpod
                        table netdev stpod {{
                          chain pod {{
                            type filter hook egress device "{lxc}" priority 0; policy accept;
                            ip saddr {{ {deny4s} }} counter comment "seen at the pod link egress"
                          }}
                        }}
                    """
                    put(alpha, "/run/st/netdev.nft", NETDEV)
                    put(alpha, "/run/st/netdev-pod.nft", NETDEV_POD)
                    finding("X1 [b1] nft netdev table", sh(alpha, "nft -f /run/st/netdev.nft && echo loaded; nft -f /run/st/netdev-pod.nft && echo pod-loaded"))
                    round_of("b1: nft netdev ingress drop on eth1 (priority -500)")
                    finding("X1 [b1] nft netdev counters", sh(alpha, "nft list table netdev st | grep counter; nft list table netdev stpod | grep counter"))
                    alpha.execute("nft delete table netdev st; nft delete table netdev stpod")

                    # ---------------- option b2: a classic tc filter while Cilium uses tcx ----------------
                    finding("X1 [b2] tc flower pref 1", sh(alpha, "tc qdisc add dev eth1 clsact; tc filter add dev eth1 ingress pref 1 protocol ip flower src_ip 10.1.0.0/16 action drop && tc filter add dev eth1 ingress pref 1 protocol ip flower src_ip 192.168.77.0/24 action drop && echo added"))
                    round_of("b2: tc flower drop pref 1 on eth1 while Cilium uses tcx")
                    finding("X1 [b2] tc stats", sh(alpha, "tc -s filter show dev eth1 ingress | grep -E 'src_ip|Sent|pref'", 1500))
                    alpha.execute("tc filter del dev eth1 ingress pref 1")

                    # ---------------- option b3: own XDP program ----------------
                    finding("X1 [b3] XDP native attach on virtio", sh(alpha, "bpftool net attach xdpdrv pinned /sys/fs/bpf/st/st_xdp dev eth1 && bpftool net show dev eth1"))
                    native = ok(alpha, "ip link show dev eth1 | grep -E 'xdp( |/id)' >/dev/null && ! ip link show dev eth1 | grep xdpgeneric >/dev/null")
                    if native:
                        round_of("b3: own XDP program, native mode")
                        finding("X1 [b3 native] deny hits", st_hits())
                        alpha.execute("bpftool net detach xdpdrv dev eth1")
                    finding("X1 [b3] XDP generic attach", sh(alpha, "bpftool net attach xdpgeneric pinned /sys/fs/bpf/st/st_xdp dev eth1 && ip link show dev eth1 | head -n 4"))
                    round_of("b3: own XDP program, generic mode")
                    finding("X1 [b3 generic] deny hits", st_hits())
                    alpha.execute("bpftool net detach xdpgeneric dev eth1")

                    # ---------------- option a: Cilium's XDP prefilter ----------------
                    tried("X1 prefilter only", lambda: st_cilium("a': enable-xdp-prefilter=true, acceleration disabled", {"enable-xdp-prefilter": "true"}))
                    finding("X1 [a'] prefilter list", agent("cilium-dbg prefilter list"))
                    finding("X1 [a'] prefilter update", agent("cilium-dbg prefilter update --cidr 10.1.0.0/16 --cidr 192.168.77.0/24 --cidr fd00:77::/64 --cidr fd10:1::/56"))
                    round_of("a': prefilter with the ranges, acceleration disabled")
                    tried("X1 prefilter", lambda: st_cilium("a: enable-xdp-prefilter=true bpf-lb-acceleration=best-effort", {"enable-xdp-prefilter": "true", "bpf-lb-acceleration": "best-effort"}))
                    finding("X1 [a] prefilter list after the agent restart (does the list survive?)", agent("cilium-dbg prefilter list"))
                    finding("X1 [a] prefilter delete", agent("cilium-dbg prefilter delete --cidr 10.1.0.0/16 --cidr 192.168.77.0/24 --cidr fd00:77::/64 --cidr fd10:1::/56"))
                    round_of("a0: prefilter on, XDP attached, no CIDR")
                    finding("X1 [a] prefilter update", agent("cilium-dbg prefilter update --cidr 10.1.0.0/16 --cidr 192.168.77.0/24 --cidr fd00:77::/64 --cidr fd10:1::/56"))
                    finding("X1 [a] prefilter list after update", agent("cilium-dbg prefilter list"))
                    round_of("a1: prefilter with the pod and fabric ranges, XDP attached", mallory_too=True)
                    finding("X1 [a1] member beta over the fabric link still reaches (the list is global)", ok(beta, f"nc -z -w 3 {alpha_pod4} 8080"))

                    # ---------------- option b5: tcx off, Cilium's tc filter at priority 2, tc flower ahead ----------------
                    tried("X1 tcx off", lambda: st_cilium("b5: enable-tcx=false bpf-filter-priority=2", {"enable-tcx": "false", "bpf-filter-priority": "2"}))
                    round_of("b5-0: tcx off, no filter (the gap in classic tc mode)")
                    finding("X1 [b5] tc flower pref 1", sh(alpha, "tc filter add dev eth1 ingress pref 1 protocol ip flower src_ip 10.1.0.0/16 action drop && tc filter add dev eth1 ingress pref 1 protocol ip flower src_ip 192.168.77.0/24 action drop && tc filter add dev eth1 ingress pref 1 protocol ipv6 flower src_ip fd00:77::/64 action drop; tc filter add dev eth1 ingress pref 1 protocol ipv6 flower src_ip fd10:1::/56 action drop; tc filter show dev eth1 ingress | grep -E 'pref|src_ip'"))
                    round_of("b5: tc flower pref 1 ahead of Cilium's classic tc filter (tcx off)")
                    finding("X1 [b5] tc stats", sh(alpha, "tc -s filter show dev eth1 ingress | grep -E 'src_ip|Sent'", 1500))
                    alpha.execute("tc filter del dev eth1 ingress pref 1")

                    # ---------------- option d: legacy host routing ----------------
                    tried("X1 legacy", lambda: st_cilium("d: enable-host-legacy-routing=true", {"enable-host-legacy-routing": "true"}))
                    before = sh(alpha, "nft list ruleset 2>/dev/null | grep -E 'counter packets' | grep -E 'outside|fabric source'", 3000)
                    round_of("d: legacy host routing, no filter (netfilter sees the packets)")
                    finding("X1 [d] nft drop counters before", before)
                    finding("X1 [d] nft drop counters after", sh(alpha, "nft list ruleset 2>/dev/null | grep -E 'counter packets' | grep -E 'outside|fabric source'", 3000))

                # ---------------- restore, then option b4b: own tcx program attached AFTER Cilium ----------------
                tried("X1 restore", lambda: st_cilium("restored (eth1 stays a device)", {}))
                round_of("restored: no filter (the gap again)")
                finding("X1 [b4b] tcx attach with prepend, Cilium already attached", sh(alpha, "bpftool net attach tcx_ingress pinned /sys/fs/bpf/st/st_tcx dev eth1 prepend; bpftool net show dev eth1"))
                hits0 = st_hits()
                round_of("b4b: own tcx program prepended ahead of Cilium")
                finding("X1 [b4b] deny hits before and after", f"{hits0} -> {st_hits()}")
                def agent_restart():
                    alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
                    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=420)
                    beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/", timeout=300)
                    alpha.succeed("sleep 45")
                tried("X1 b4b restart", agent_restart)
                finding("X1 [b4b] order after an agent restart", sh(alpha, "bpftool net show dev eth1"))
                round_of("b4b': own tcx program after an agent restart", mallory_too=True)
                finding("X1 [b4b'] deny hits", st_hits())
                # a link that goes down and up keeps the program?
                finding("X1 [b4b-link] link down/up", sh(alpha, "ip link set eth1 down; sleep 1; ip link set eth1 up; sleep 3; bpftool net show dev eth1"))

                # ---------------- probe 2 (run A): the LB front after an agent restart, 10 repeats ----------------
                # Clock starts when the rollout is complete; no fixed sleep. A flake
                # recovers within the limit; a gap stays False at the limit.
                def lb_repeat(n):
                    alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
                    alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=420)
                    lb = seconds_until(outsider, f"nc -z -w 2 {vip} 8080", limit=120, interval=2)
                    direct = seconds_until(outsider, f"nc -z -w 2 {open4} 8080", limit=30, interval=2)
                    hits = sum(1 for _ in range(5) if ok(outsider, f"nc -z -w 2 {vip} 8080"))
                    order = alpha.succeed("bpftool net show dev eth1 | grep -oE 'st_tcx|cil_from_netdev' | tr '\\n' ' '").strip()
                    lbmap = agent(f"cilium-dbg bpf lb list | grep -F '{vip}:8080' | head -n 3", 600)
                    finding(f"LBR [{n}] after an agent restart", f"LB front reachable after {lb} s (limit 120); direct labelled pod after {direct} s; then 5 tries: {hits}/5; tcx order: {order}; lb map: {lbmap}")
                    return lb

                lb_times = [tried(f"LBR [{n}]", lambda n=n: lb_repeat(n)) for n in range(1, 11)]
                finding("LBR summary", f"seconds to the LB front per repeat: {lb_times}; never reached: {sum(1 for t in lb_times if t is None)}/10")


        import time
        if PROBE_PART == "lbr":
            with subtest("probe J2: the LB front after a link flap and an agent restart: timeline, state, remedy"):
                def finding(key, detail):
                    print(f"FINDING {key}: {detail}")

                def tried(key, fn):
                    try:
                        return fn()
                    except Exception as error:
                        finding(key, f"probe error: {str(error)[:900]}")
                        return None

                def sh(machine, cmd, limit=1800):
                    code, out = machine.execute(f"( {cmd} ) 2>&1")
                    return f"rc={code} {out.strip()[:limit]}"

                def ok(machine, cmd):
                    return machine.execute(cmd)[0] == 0

                def put(machine, path, text, mode="0644"):
                    blob = base64.b64encode(textwrap.dedent(text).lstrip("\n").encode()).decode()
                    machine.succeed(f"mkdir -p $(dirname {path}) && echo {blob} | base64 -d > {path} && chmod {mode} {path}")

                def agent(cmd, limit=1800, node="alpha"):
                    pod = f"$({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o name)"
                    return sh(alpha, f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- {cmd}", limit)

                # own setup (round 1 borrowed it from S1 and failed twice)
                alpha.succeed(
                    f"{KUBECTL} run open-alpha --image=busybox:1.36.1 --restart=Always --labels=app=open-alpha,clan.lol/outside=allow "
                    f"--overrides='{{\"spec\":{{\"nodeName\":\"alpha\",\"tolerations\":[{{\"operator\":\"Exists\"}}]}}}}' -- httpd -f -p 8080 -h /tmp"
                )
                alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/open-alpha --timeout=120s", timeout=300)
                open4, open6 = pod_ips("open-alpha")
                front = {
                    "apiVersion": "v1", "kind": "Service",
                    "metadata": {"name": "front", "labels": {"clan.lol/pool": "owned"}},
                    "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Local", "selector": {"app": "open-alpha"},
                             "ports": [{"port": 18080, "targetPort": 8080}], "loadBalancerSourceRanges": [outsider_ip + "/32"]},
                }
                finding("setup front", sh(alpha, f"echo '{json.dumps(front)}' | {KUBECTL} apply -f -"))
                tried("setup vip", lambda: alpha.wait_until_succeeds(f"{KUBECTL} get svc front -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}' | grep . >/dev/null", timeout=120))
                vip = alpha.execute(f"{KUBECTL} get svc front -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}'")[1].strip() or "192.0.2.145"
                outsider.succeed("sysctl -w net.ipv4.conf.all.arp_ignore=1 net.ipv4.conf.all.arp_announce=2")
                for target in [alpha_pod4, open4, vip]:
                    outsider.succeed(f"ip route replace {target}/32 via {underlay['alpha']}")
                finding("setup", f"vip {vip}; open-alpha {open4}; hostile-alpha {alpha_pod4}")
                tried("setup front reachable", lambda: outsider.wait_until_succeeds(f"nc -z -w 2 {vip} 18080", timeout=120))


                def lb_entry():
                    out = agent(f"cilium-dbg bpf lb list | grep -F '{vip}:18080' | head -n 4", 600)
                    return out.replace("\n", " / ")[:300]

                def timeline(limit=150):
                    t0, seen, first = time.time(), [], None
                    while time.time() - t0 < limit:
                        up = ok(outsider, f"nc -z -w 1 {vip} 18080")
                        if up:
                            first = round(time.time() - t0, 1)
                            break
                        if len(seen) < 6 and int(time.time() - t0) % 20 < 3:
                            seen.append(f"+{round(time.time() - t0)}s {lb_entry()}")
                        time.sleep(2)
                    return first, seen

                def round_(n, flap, restart):
                    global open4
                    if flap:
                        alpha.succeed("ip link set eth1 down; sleep 1; ip link set eth1 up; sleep 3")
                    if restart:
                        alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
                        alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=420)
                    first, seen = timeline()
                    direct = ok(outsider, f"nc -z -w 2 {open4} 8080")
                    finding(f"J2 [{n}] flap={flap} restart={restart}", f"LB front after {first} s (limit 150); direct pod now {direct}; while down: {seen}")
                    if first is None:
                        finding(f"J2 [{n}] stuck state: lb map", lb_entry())
                        finding(f"J2 [{n}] stuck state: service list", agent(f"cilium-dbg service list | grep -E -B1 -A3 '{vip}' | head -n 12", 1200))
                        finding(f"J2 [{n}] stuck state: endpoint of open-alpha", agent(f"cilium-dbg endpoint list | grep -E '{open4}' | head -n 3", 600))
                        finding(f"J2 [{n}] stuck state: EndpointSlice", sh(alpha, f"{KUBECTL} get endpointslices -l kubernetes.io/service-name=front -o json | jq -c '[.items[].endpoints[] | {{a: .addresses, c: .conditions, n: .nodeName}}]'", 800))
                        finding(f"J2 [{n}] stuck state: agent log", sh(alpha, f"{KUBECTL} -n kube-system logs $({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name) -c cilium-agent --since=4m | grep -iE 'front|{vip}|level=(warn|error)' | tail -n 12", 2500))
                        # remedies, one at a time
                        alpha.succeed(f"{KUBECTL} annotate svc front probe/touch=$(date +%s) --overwrite")
                        t1 = seconds_until(outsider, f"nc -z -w 1 {vip} 18080", limit=30, interval=2)
                        finding(f"J2 [{n}] remedy 1: touch the Service", f"front back after {t1} s")
                        if t1 is None:
                            alpha.succeed(f"{KUBECTL} delete pod open-alpha --wait=false; sleep 2")
                            alpha.succeed(
                                f"{KUBECTL} run open-alpha --image=busybox:1.36.1 --restart=Always --labels=app=open-alpha,clan.lol/outside=allow "
                                f"--overrides='{{\"spec\":{{\"nodeName\":\"alpha\",\"tolerations\":[{{\"operator\":\"Exists\"}}]}}}}' -- httpd -f -p 8080 -h /tmp 2>&1 || true"
                            )
                            t2 = seconds_until(outsider, f"nc -z -w 1 {vip} 18080", limit=90, interval=2)
                            finding(f"J2 [{n}] remedy 2: recreate the backend pod", f"front back after {t2} s")
                            if t2 is None:
                                alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
                                alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=420)
                                finding(f"J2 [{n}] remedy 3: another agent restart", f"front back after {seconds_until(outsider, f'nc -z -w 1 {vip} 18080', limit=120, interval=2)} s")
                        open4 = pod_ips("open-alpha")[0]
                        outsider.succeed(f"ip route replace {open4}/32 via {underlay['alpha']}")
                    return first

                finding("J2 devices", agent("cilium-dbg status --verbose | grep -E 'Devices|KubeProxyReplacement'", 600))
                results = []
                n = 0
                finding("J3 every LoadBalancer Service: address and port", sh(alpha, f"{KUBECTL} get svc -A -o json | jq -c '[.items[] | select(.spec.type == \"LoadBalancer\") | {{n: .metadata.name, ip: [.status.loadBalancer.ingress[]?.ip], p: [.spec.ports[].port], etp: .spec.externalTrafficPolicy, cls: .spec.loadBalancerClass}}]'", 1500))
                for flap, restart, count in [(True, True, 6)]:
                    for _ in range(count):
                        n += 1
                        results.append((flap, restart, tried(f"J2 [{n}]", lambda flap=flap, restart=restart, n=n: round_(n, flap, restart))))
                finding("J2 summary (flap, restart, seconds), front on its own port 18080", results)

                # the collision: two classless Services on the same port get the same node addresses
                clash = {
                    "apiVersion": "v1", "kind": "Service",
                    "metadata": {"name": "clash", "labels": {"clan.lol/pool": "owned"}},
                    "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Local", "selector": {"app": "open-alpha"},
                             "ports": [{"port": 8080, "targetPort": 8080}], "loadBalancerSourceRanges": [outsider_ip + "/32"]},
                }
                finding("J3 clash Service (same port 8080 as the stock Service web, backend on alpha)", sh(alpha, f"echo '{json.dumps(clash)}' | {KUBECTL} apply -f -"))
                time.sleep(15)
                finding("J3 addresses of web and clash", sh(alpha, f"{KUBECTL} get svc web clash -o jsonpath='{{range .items[*]}}{{.metadata.name}} {{.status.loadBalancer.ingress[*].ip}} {{.spec.ports[0].port}};{{end}}'"))
                owners = []
                for k in range(6):
                    if k:
                        alpha.succeed(f"{KUBECTL} -n kube-system rollout restart daemonset/cilium")
                        alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=420)
                        time.sleep(20)
                    entry = agent("cilium-dbg bpf lb list | grep -F '192.168.77.1:8080/TCP' | head -n 3", 600).replace(chr(10), " / ")
                    reach = ok(outsider, "nc -z -w 2 192.168.77.1 8080")
                    owners.append(reach)
                    finding(f"J3 [{k}] {'after an agent restart' if k else 'before any restart'}: outsider -> 192.168.77.1:8080 (clash's backend is on alpha)", f"reached {reach}; lb map: {entry[:400]}")
                finding("J3 summary: clash front answers per state", owners)
                finding("J3 agent log about the duplicate frontend", sh(alpha, f"{KUBECTL} -n kube-system logs $({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name) -c cilium-agent | grep -iE 'conflict|duplicate|already|clash|192.168.77.1:8080' | tail -n 6", 1500))

        if PROBE_PART == "x6":
            far4, far6 = "192.168.2.66", "fd00:2::66"
            with subtest("probe J1: X-6 guard presence on rke2, design L (lockdown verifier)"):
                def finding(key, detail):
                    print(f"FINDING {key}: {detail}")

                def tried(key, fn):
                    try:
                        return fn()
                    except Exception as error:
                        finding(key, f"probe error: {str(error)[:900]}")
                        return None

                def sh(machine, cmd, limit=1800):
                    code, out = machine.execute(f"( {cmd} ) 2>&1")
                    return f"rc={code} {out.strip()[:limit]}"

                def ok(machine, cmd):
                    return machine.execute(cmd)[0] == 0

                def put(machine, path, text, mode="0644"):
                    blob = base64.b64encode(textwrap.dedent(text).lstrip("\n").encode()).decode()
                    machine.succeed(f"mkdir -p $(dirname {path}) && echo {blob} | base64 -d > {path} && chmod {mode} {path}")

                def agent(cmd, limit=1800, node="alpha"):
                    pod = f"$({KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o name)"
                    return sh(alpha, f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- {cmd}", limit)

                # own setup (round 1 borrowed it from S1 and failed twice)
                alpha.succeed(
                    f"{KUBECTL} run open-alpha --image=busybox:1.36.1 --restart=Always --labels=app=open-alpha,clan.lol/outside=allow "
                    f"--overrides='{{\"spec\":{{\"nodeName\":\"alpha\",\"tolerations\":[{{\"operator\":\"Exists\"}}]}}}}' -- httpd -f -p 8080 -h /tmp"
                )
                alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/open-alpha --timeout=120s", timeout=300)
                open4, open6 = pod_ips("open-alpha")
                front = {
                    "apiVersion": "v1", "kind": "Service",
                    "metadata": {"name": "front", "labels": {"clan.lol/pool": "owned"}},
                    "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Local", "selector": {"app": "open-alpha"},
                             "ports": [{"port": 8080, "targetPort": 8080}], "loadBalancerSourceRanges": [outsider_ip + "/32"]},
                }
                finding("setup front", sh(alpha, f"echo '{json.dumps(front)}' | {KUBECTL} apply -f -"))
                tried("setup vip", lambda: alpha.wait_until_succeeds(f"{KUBECTL} get svc front -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}' | grep . >/dev/null", timeout=120))
                vip = alpha.execute(f"{KUBECTL} get svc front -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}'")[1].strip() or "192.0.2.145"
                outsider.succeed("sysctl -w net.ipv4.conf.all.arp_ignore=1 net.ipv4.conf.all.arp_announce=2")
                for target in [alpha_pod4, open4, vip]:
                    outsider.succeed(f"ip route replace {target}/32 via {underlay['alpha']}")
                finding("setup", f"vip {vip}; open-alpha {open4}; hostile-alpha {alpha_pod4}")
                tried("setup front reachable", lambda: outsider.wait_until_succeeds(f"nc -z -w 2 {vip} 8080", timeout=120))

                GUARD_UNITS = "${serverUnit} frr haproxy"
                WATCHED = [22, 179, 6443, 10250]
                put(alpha, "/run/st/guard-check", """
                    #!/bin/sh
                    # exit 0 when every guard table exists
                    have=$(nft list tables 2>/dev/null)
                    for t in "inet nixos-fw" "inet kube-${distro}" "inet routed-fabric-mesh"; do
                      echo "$have" | grep -F "table $t" >/dev/null || { echo "guard table missing: $t"; exit 1; }
                    done
                    exit 0
                """, mode="0755")
                # design A: a verifier unit; the listeners are bound to it, it upholds them
                upholds = " ".join(unit + ".service" for unit in GUARD_UNITS.split())
                put(alpha, "/run/st/st-guard.service", f"""
                    [Unit]
                    Description=probe: guard presence
                    After=nftables.service
                    Upholds={upholds}
                    StartLimitIntervalSec=0
                    [Service]
                    Environment=PATH=/run/current-system/sw/bin
                    ExecStartPre=/run/st/guard-check
                    ExecStartPre=/run/current-system/sw/bin/sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
                    ExecStart=/bin/sh -c 'while /run/st/guard-check; do sleep 1; done; exit 1'
                    ExecStopPost=/run/current-system/sw/bin/sysctl -w net.ipv4.ip_forward=0 net.ipv6.conf.all.forwarding=0
                    Restart=always
                    RestartSec=2
                """)
                # design L: a verifier that loads a lockdown table while a guard table is missing
                put(alpha, "/run/st/lockdown.nft", """
                    table inet st-lockdown
                    delete table inet st-lockdown
                    table inet st-lockdown {
                      chain input {
                        type filter hook input priority -450; policy drop;
                        iifname "lo" accept
                        tcp dport 22 accept
                        meta l4proto ipv6-icmp accept
                        counter drop comment "lockdown input"
                      }
                      chain forward {
                        type filter hook forward priority -450; policy drop;
                        counter drop comment "lockdown forward"
                      }
                    }
                """)
                put(alpha, "/run/st/lockdown-loop", """
                    #!/bin/sh
                    # $1 = restore: also try to put the guard tables back
                    while true; do
                      if /run/st/guard-check >/dev/null; then
                        nft list table inet st-lockdown >/dev/null 2>&1 && nft delete table inet st-lockdown && echo "guard back: lockdown lifted"
                      else
                        nft list table inet st-lockdown >/dev/null 2>&1 || { nft -f /run/st/lockdown.nft && echo "guard missing: lockdown loaded"; }
                        [ "$1" = restore ] && systemctl reload-or-restart nftables
                      fi
                      sleep 1
                    done
                """, mode="0755")
                for mode in ["plain", "restore"]:
                    put(alpha, f"/run/st/st-lockdown-{mode}.service", f"""
                        [Unit]
                        Description=probe: lockdown verifier ({mode})
                        [Service]
                        Environment=PATH=/run/current-system/sw/bin
                        ExecStart=/run/st/lockdown-loop {mode}
                        ExecStopPost=-/run/current-system/sw/bin/nft delete table inet st-lockdown
                        Restart=always
                        RestartSec=1
                    """)

                def bind(target):
                    """Bind the listeners to `target` (None: unbind)."""
                    for unit in GUARD_UNITS.split():
                        if target is None:
                            alpha.execute(f"rm -rf /run/systemd/system/{unit}.service.d")
                        else:
                            put(alpha, f"/run/systemd/system/{unit}.service.d/st-bind.conf", f"""
                                [Unit]
                                BindsTo={target}
                                After={target}
                            """)
                    alpha.succeed("systemctl daemon-reload")

                def x6_state():
                    return sh(alpha, f"systemctl is-active nftables {GUARD_UNITS} | tr '\\n' ' '; sysctl -n net.ipv4.ip_forward net.ipv6.conf.all.forwarding | tr '\\n' ' '; nft list tables | grep -E 'nixos-fw|kube-|routed-fabric|st-lockdown' | tr '\\n' ' '")

                def pids():
                    return alpha.succeed(f"for u in {GUARD_UNITS}; do systemctl show -p MainPID --value $u; done").split()

                def healthy(limit=300):
                    cmd = f"systemctl is-active {GUARD_UNITS} >/dev/null && {KUBECTL} get --raw /readyz >/dev/null && nft list table {KUBE_TABLE} >/dev/null && sysctl -n net.ipv4.ip_forward | grep 1 >/dev/null"
                    took = seconds_until(alpha, cmd, limit=limit, interval=2)
                    pod = seconds_until(beta, f"{in_pod} nc -z -w 3 {alpha_pod4} 8080", limit=limit, interval=2)
                    return f"units+API+tables healthy after {took} s; pod on beta reaches the pod on alpha after a further {pod} s"

                POLL = {"n": 0}

                def poll_start():
                    POLL["n"] += 1
                    for port in WATCHED:
                        outsider.succeed(f"systemd-run --unit=st-poll-{POLL['n']}-{port} -E PATH sh -c 'while true; do nc -z -w 1 {underlay['alpha']} {port} && date +%s.%N >> /tmp/st-poll-{POLL['n']}-{port}; sleep 0.1; done'")

                def poll_stop(t0):
                    out = {}
                    for port in WATCHED:
                        outsider.execute(f"systemctl stop st-poll-{POLL['n']}-{port}")
                        stamps = [float(x) for x in outsider.execute(f"cat /tmp/st-poll-{POLL['n']}-{port} 2>/dev/null")[1].split()]
                        stamps = [x for x in stamps if x >= t0]
                        out[port] = f"open {len(stamps)} times, from +{stamps[0] - t0:.1f} s to +{stamps[-1] - t0:.1f} s" if stamps else "never open"
                    return out

                def units_now():
                    return " ".join(alpha.execute(f"systemctl is-active {GUARD_UNITS}")[1].split())

                def started():
                    """Put the listeners back by hand when a design left them down."""
                    down = units_now()
                    if down != "active active active":
                        alpha.execute(f"systemctl reset-failed; sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 >/dev/null; systemctl start nftables; systemctl start --no-block {GUARD_UNITS}; sleep 15")
                        return f"units were [{down}]; started by hand, now [{units_now()}]"
                    return "all units active on their own"

                def x6_case(label, break_cmd, repair_cmd, hold=12, wait=25):
                    def run():
                        finding(f"X6 [{label}] before", healthy(300))
                        before = pids()
                        poll_start()
                        outsider.execute("sleep 2")
                        t0 = float(outsider.succeed("date +%s.%N"))
                        finding(f"X6 [{label}] break: {break_cmd}", sh(alpha, break_cmd))
                        alpha.execute(f"sleep {hold}")
                        finding(f"X6 [{label}] state {hold} s after the break (nftables {GUARD_UNITS}; ip_forward v4 v6; tables)", x6_state())
                        finding(f"X6 [{label}] open to the outsider {hold} s after the break", scan(outsider, underlay["alpha"], ports=interesting))
                        finding(f"X6 [{label}] while broken", {
                            "outsider reaches far through alpha (forwarding)": ok(outsider, f"ping -c 1 -W 1 {far4}"),
                            "outsider reaches the LABELLED pod (eBPF path)": ok(outsider, f"nc -z -w 2 {open4} 8080"),
                            "outsider reaches the UNLABELLED pod": ok(outsider, f"nc -z -w 2 {alpha_pod4} 8080"),
                            "pod on beta reaches the pod on alpha": ok(beta, f"{in_pod} nc -z -w 2 {alpha_pod4} 8080"),
                            "sshd port from the outsider": ok(outsider, f"nc -z -w 2 {underlay['alpha']} 22"),
                        })
                        finding(f"X6 [{label}] windows seen by the outsider from the break on (per port, polled every 0.1 s)", poll_stop(t0))
                        finding(f"X6 [{label}] repair: {repair_cmd}", sh(alpha, repair_cmd))
                        alpha.execute(f"sleep {wait}")
                        finding(f"X6 [{label}] {wait} s after the repair", f"{x6_state()}; {started()}")
                        finding(f"X6 [{label}] recovery", healthy(300))
                        after = pids()
                        finding(f"X6 [{label}] MainPIDs of {GUARD_UNITS}", f"before {before}, after {after}, bounced: {[u for u, a, b in zip(GUARD_UNITS.split(), before, after) if a != b]}")
                        finding(f"X6 [{label}] open to the outsider after recovery", scan(outsider, underlay["alpha"], ports=interesting))
                    tried(f"X6 [{label}]", run)

                def reload_case(label):
                    def run():
                        finding(f"X6 [{label}] before the reloads", healthy(300))
                        before = pids()
                        for _ in range(8):
                            alpha.succeed("systemctl reload nftables")
                            alpha.execute("sleep 0.7")
                        alpha.execute("sleep 6")
                        after = pids()
                        finding(f"X6 [{label}] 8 x `systemctl reload nftables` (what a switch does)", f"bounced: {[u for u, a, b in zip(GUARD_UNITS.split(), before, after) if a != b]}; state {x6_state()}")
                        before = pids()
                        alpha.succeed("systemctl restart nftables")
                        alpha.execute("sleep 25")
                        after = pids()
                        finding(f"X6 [{label}] `systemctl restart nftables` (stop + start), 25 s later", f"bounced: {[u for u, a, b in zip(GUARD_UNITS.split(), before, after) if a != b]}; state {x6_state()}; {started()}")
                        finding(f"X6 [{label}] recovery after the restart", healthy(300))
                    tried(f"X6 [{label}] reload", run)

                alpha.execute("ss -tln | grep ':22 ' >/dev/null || systemd-run --unit=st-ssh $(command -v nc) -lk 22")
                finding("X6 info", sh(alpha, "systemctl show -p KillMode,Restart,BindsTo ${serverUnit} frr haproxy | cut -c1-300; systemctl cat nftables | grep -E 'ExecStop=|X-Reload|RemainAfter'", 3000))
                finding("X6 info open to the outsider before", scan(outsider, underlay["alpha"], ports=interesting))

                # 0: today
                x6_case("0 today: stop nftables", "systemctl stop nftables", "systemctl start nftables", wait=3)
                x6_case("0 today: nft flush ruleset", "nft flush ruleset", "systemctl reload nftables", wait=3)

                # L: the lockdown verifier (nothing bound to it)
                for mode in ["plain", "restore"]:
                    alpha.succeed(f"cp /run/st/st-lockdown-{mode}.service /run/systemd/system/ && systemctl daemon-reload && systemctl start st-lockdown-{mode}")
                    reload_case(f"L lockdown verifier ({mode})")
                    repair = "systemctl start nftables" if mode == "plain" else "true"
                    x6_case(f"L lockdown verifier ({mode}): stop nftables", "systemctl stop nftables", repair, wait=8)
                    repair = "systemctl reload nftables" if mode == "plain" else "true"
                    x6_case(f"L lockdown verifier ({mode}): nft flush ruleset", "nft flush ruleset", repair, wait=8)
                    if mode == "plain":
                        x6_case("L lockdown verifier (plain): one guard table deleted", f"nft delete table {KUBE_TABLE}", "systemctl reload nftables", wait=8)
                    finding(f"X6 [L {mode}] journal", sh(alpha, f"journalctl -b -u st-lockdown-{mode} --no-pager -o short-precise | tail -n 25 | cut -c1-200", 4000))
                    alpha.execute(f"systemctl stop st-lockdown-{mode}; rm -f /run/systemd/system/st-lockdown-{mode}.service; systemctl daemon-reload")
                finding("X6 end", healthy(240))
                finding("X6 Cilium's iptables rules after the flushes", sh(alpha, "nft list tables | tr '\\n' ' '; iptables-save 2>/dev/null | grep -c CILIUM"))


        print("HOSTILE SUMMARY")
        for key, safe, detail in RESULTS:
            print(f"  {'SAFE' if safe else 'GAP '} {key}" + (f" [{detail}]" if not safe else ""))
        for key, worked, detail in CONTROLS:
            print(f"  {'CONTROL OK  ' if worked else 'CONTROL FAIL'} {key}" + (f" [{detail}]" if not worked else ""))
        gaps = [key for key, safe, _ in RESULTS if not safe]
        failed = [key for key, worked, _ in CONTROLS if not worked]
        assert not gaps, f"{len(gaps)} gap(s): {gaps}"
        assert not failed, f"{len(failed)} positive control(s) did not work, so their verdicts prove nothing: {failed}"
        print("${lib.toUpper distro}_HOSTILE_OK")
    except Exception:
        for node in cluster:
            node.execute("nft list ruleset >&2; ip route >&2; ss -tlnp >&2")
        raise
  '';
}
