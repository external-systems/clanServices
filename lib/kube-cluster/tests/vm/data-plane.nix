# <distro>-data-plane: the Data-plane contract (§3.2, D41/D8/D9/D10, D44) over the
# phase-3 bootstrap bundle (D40):
#   - cluster comes up via the bundle path (bootstrap-apply oneshot),
#   - pool allocation: a Service with the explicit LB-IPAM class + the
#     pool's selector draws from the declared CiliumLoadBalancerIPPool,
#   - a Service that names no pool gets no address (DP-K21),
#   - ETP-Local candidate restriction: with the backend pinned to one node,
#     only that node's IPs are advertised,
#   - shared-bgp ECMP and node-bgp owner-only delivery through the local
#     Cilium/FRR sessions, seen by a fabric spine outside the cluster,
#   - ETP-Local withdrawal: when beta dies, shared VIPs stay reachable via
#     alpha and beta's node-owned VIPs withdraw,
#   - firewall positive (LB port and BGP on the fabric link) AND
#     negative (unexposed ports and the LB port on the untrusted underlay),
#   - hermetic: all images preloaded (distro airgap + artifact-flake Cilium
#     airgap set via the service defaults + go-httpbin fixture here).
#
# Underlay addressing is the test driver's deterministic assignment
# (alphabetical node order): alpha=192.168.1.1/2001:db8:1::1,
# beta=192.168.1.2/2001:db8:1::2, router=192.168.1.3/2001:db8:1::3.
#
# Shared by k3s and RKE2: services/{k3s,rke2}/tests/vm/data-plane.nix are thin
# wrappers that pass `distro`. Every distro difference is a `k3s` branch.
{
  inputs,
  # The nodes' underlay is declared through the netif service
  # (specs/netif.md N14: netif proven under Cilium Kubernetes and FRR);
  # the wrapper adds the netif instance.
  distro,
  # The machine `router` is a second fabric spine that is no cluster
  # member: the fabric's view of the cluster's VIPs (shared-bgp ECMP,
  # node-bgp owner-only, ETP Local withdrawal). Public addresses enter
  # by the `edge` service, never by an upstream session of the fabric
  # (the fabric border is gone). The gateway suites that build on this
  # body keep it a plain host on their IPv6-only underlay.
  routerOnFabric ? true,
}: {
  lib,
  nodes,
  ...
}: let
  k3s = distro == "k3s";
  # the former <distro>-data-plane-netif folded in (D78)
  suiteName = "${distro}-data-plane";
  # the netif helpers and phase of the test script
  indent = prefix: text: lib.concatMapStringsSep "\n" (line: lib.optionalString (line != "") (prefix + line)) (lib.splitString "\n" text);
  netifHelpers = import ../../../../tests/ifstate-noop.nix;
  # one more phase inside the script's `try:` block
  netifPhase = indent "    " ''
    with subtest("netif under a live cluster: status, drift watch, a reapply that changes nothing (N14)"):
        for node in [alpha, beta]:
            status = json.loads(node.succeed("netif-status --json"))
            uplink = [l for l in status["links"] if l["interface"] == "eth1"]
            assert len(uplink) == 1 and uplink[0]["state"] == "UP" and "trusted" not in uplink[0], status
            node.succeed("grep '\"outcome\": \"committed\"' /run/netif/guard/status.json >/dev/null")
            # Cilium, FRR and the fabric own their links, routes and rules:
            # IfState proposes no change, and a real reapply changes nothing
            status, preview = node.execute("netif-preview")
            print(preview)
            if status != 0:
                print(node.succeed("ifstatecli --config /etc/ifstate/ifstate.yaml check 2>&1; ip -6 -d addr show | grep -B3 -A3 '/127' || true"))
            assert status == 0, f"{node.name}: IfState would change a live cluster node:\n{preview}"
            node.succeed("systemctl start netif-drift.service")
            assert_ifstate_noop(node)
        # the cluster and the fabric did not notice
        alpha.wait_until_succeeds("kubectl get nodes --no-headers | grep -c ' Ready ' | grep -x 2 >/dev/null", timeout=120)
        alpha.succeed("vtysh -c 'show bgp summary json' | jq -e '[.. | objects | select(has(\"state\")) | .state] | length > 0 and all(. == \"Established\")' >/dev/null")
        router.wait_until_succeeds("curl -sf --max-time 5 http://172.16.1.80/get | grep '\"url\"' >/dev/null", timeout=120)
        print("NETIF_UNDER_KUBERNETES_OK")
  '';
  # RKE2 runs distinct server and agent units; k3s runs one unit on both.
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  bootstrapUnit = "${distro}-${distro}-bootstrap-apply";
  kube = import ../../../../lib/kube-cluster {inherit lib;};
  fabric = import ../../../../lib/kube-cluster/fabric.nix {inherit lib;};
  fabricLink = fabric.adjacencyName (fabric.adjacencyKey "mesh" "alpha" "beta");
  # each node's link to the router (the same name on both ends)
  routerLink = name: fabric.adjacencyName (fabric.adjacencyKey "mesh" name "router");
  fabricLoopback = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" "mesh")}";
  betaTransfer = nodes.beta.clan.networkFacts.fabric.mesh.adjacencies.alpha.ipv4;
  fabricPort = nodes.alpha.clan.networkFacts.fabric.mesh.adjacencies.beta.port;
  # the LB port of the kube API (7442 + cilium.id; the id is pinned to 1)
  apiLbPort = "7443";

  # The workload and pools that do not depend on BGP.
  fixtures = import ./data-plane-fixtures.nix {inherit lib inputs distro;};
  inherit
    (fixtures)
    httpbinImage
    manifestLabels
    poolService
    httpbinPinned
    classlessService
    ;
  rke2ImageLinks = lib.optionals (!k3s) [(fixtures.rke2ImageLink httpbinImage)];
  # the shell image of the client pods (preloaded: the suite is offline)
  busyboxImage = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
  dualStack = {
    ipFamilies = [
      "IPv4"
      "IPv6"
    ];
    ipFamilyPolicy = "RequireDualStack";
  };

  # /hostname answers with the pod name, so a caller sees which backend
  # (which node) served it.
  # D78: the foreign router is outside the cluster. It reaches the
  # BGP-delivered VIPs because each such Service names it in its source
  # ranges (inside nodePorts.allowedSources) AND the backends are
  # labelled clan.lol/outside=allow: the exposure recipe of the READMEs.
  routerFabric = {
    ipv4 = "192.168.77.3";
    ipv6 = "fd77::3";
  };
  # alpha's address on its link to the router (none when the router is
  # off the fabric: the gateway suites replace this script)
  alphaOnRouterLink = lib.optionalString routerOnFabric nodes.alpha.clan.networkFacts.fabric.mesh.adjacencies.router.ipv4;
  routerSources =
    [
      "192.168.1.3/32"
      "2001:db8:1::3/128"
    ]
    # its fabric addresses: what it sends from into the fabric
    ++ lib.optionals routerOnFabric [
      "${routerFabric.ipv4}/32"
      "${routerFabric.ipv6}/128"
    ];
  httpbinDaemonSet = lib.recursiveUpdate fixtures.httpbinDaemonSet {
    spec.template.metadata.labels."clan.lol/outside" = "allow";
    spec.template.spec.containers =
      map (
        container:
          container
          // {
            env = [
              {
                name = "USE_REAL_HOSTNAME";
                value = "true";
              }
            ];
          }
      )
      fixtures.httpbinDaemonSet.spec.template.spec.containers;
  };

  # A pod with a shell on every node: the source of pod traffic
  # (ported from the tunnel suite, D72).
  clientDaemonSet = {
    apiVersion = "apps/v1";
    kind = "DaemonSet";
    metadata.name = "client";
    spec = {
      selector.matchLabels.app = "client";
      template = {
        metadata.labels.app = "client";
        spec = {
          terminationGracePeriodSeconds = 1;
          containers = [
            {
              name = "client";
              image = "busybox:1.36.1";
              command = [
                "sleep"
                "86400"
              ];
            }
          ];
        };
      };
    };
  };

  clusterIPService = {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "httpbin-cluster";
      labels = manifestLabels;
    };
    spec =
      {
        type = "ClusterIP";
        selector.app = "httpbin";
        ports = [
          {
            port = 80;
            targetPort = 8080;
          }
        ];
      }
      // dualStack;
  };

  # Classless with a backend on every node: Node IPAM publishes every
  # node, and withdraws the one that dies.
  classlessAllService = lib.recursiveUpdate classlessService {
    metadata.name = "httpbin-nodeipam-all";
    spec = {
      selector.app = "httpbin";
      ports = [
        {
          port = 83;
          targetPort = 8080;
        }
      ];
    };
  };

  # The shared-bgp probe (D9/D10): draws from the DEFAULT fabric pool with
  # the BGP-advertised class and a pinned VIP; with a DaemonSet backend and
  # ETP Local, EVERY healthy node advertises it (router ECMPs).
  fabricService = kube.render.mkLBService {
    name = "httpbin-fabric";
    inherit manifestLabels;
    labels."clan.lol/pool" = "${distro}-fabric";
    annotations."lbipam.cilium.io/ips" = "172.16.1.80,fd11:1:0:0:0:0:0:80";
    loadBalancerClass = "io.cilium/bgp-control-plane";
    ports = [
      {
        port = 80;
        targetPort = 8080;
      }
    ];
    selector.app = "httpbin";
    extraSpec = {
      ipFamilies = [
        "IPv4"
        "IPv6"
      ];
      ipFamilyPolicy = "RequireDualStack";
      loadBalancerSourceRanges = routerSources;
    };
  };

  nodeService = kube.render.mkLBService {
    name = "httpbin-node";
    inherit manifestLabels;
    labels."clan.lol/pool" = "nodepool";
    annotations."lbipam.cilium.io/ips" = "192.0.2.130,fd20:db8:2::130";
    loadBalancerClass = "io.cilium/bgp-control-plane";
    ports = [
      {
        port = 80;
        targetPort = 8080;
      }
    ];
    selector.app = "httpbin";
    extraSpec = {
      ipFamilies = [
        "IPv4"
        "IPv6"
      ];
      ipFamilyPolicy = "RequireDualStack";
      loadBalancerSourceRanges = routerSources;
    };
  };

  # Cluster-level settings, identical on every role (cross-role parity is
  # eval-asserted).
  clusterSettings = {
    network.fabric = "mesh";
    # Pinned id (§6.2): keeps CIDRs/clusterDNS/HAProxy ports and the fabric
    # pool blocks (172.16.1.0/24 + fd11:1::/64) stable.
    cilium.id = 1;
    # The fabric links (to each other and to the router) and the
    # underlay: Cilium serves VIPs on every link they arrive by.
    cilium.helmValues.devices = "${fabricLoopback} ${fabricLink} ${routerLink "alpha"} ${routerLink "beta"} eth1";
    # D78: the foreign router may be named in a Service's source ranges
    nodePorts.allowedSources = routerSources;
    pools = {
      inherit (fixtures.pools) dataplane;
      nodepool = {
        blocks = [
          "192.0.2.128/28"
          "fd20:db8:2::/112"
        ];
        delivery = "node-bgp";
        owner = "beta";
      };
    };
  };

  probesJson = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      httpbinDaemonSet
      poolService
      fabricService
      nodeService
      httpbinPinned
      classlessService
      clientDaemonSet
      clusterIPService
      classlessAllService
    ];
  };
in {
  name = suiteName;

  clan = {
    directory = ./.;
    test.useContainers = false;

    modules.host-tuning = ../../../../services/host-tuning/default.nix;
    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      node_transport = ../../../../lib/node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        # a fabric spine that is no cluster member (routerOnFabric)
        router = {};
      };

      instances = {
        # DP-H4: host tuning beside the data plane: the suite's verdicts
        # hold with it on (services/host-tuning)
        tuning = {
          module.name = "host-tuning";
          module.input = "self";
          roles.default.settings.preempt = "full";
          roles.default.machines = {
            # eth1 is a Cilium device on the members
            alpha.settings.links.eth1.rps = true;
            beta.settings.links.eth1.rps = true;
            router.settings.links.eth1 = {
              rps = true;
              udpGroForwarding = true;
            };
          };
        };
        underlay = {
          module.name = "internet";
          roles.default.machines = {
            alpha.settings.host = "alpha";
            beta.settings.host = "beta";
          };
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          # alpha is a spine and a server, beta a leaf and an agent;
          # the router (routerOnFabric) a second spine outside the cluster.
          roles = {
            # one LAN: the fast timers (the default between sites is `wan`)
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd77::/64";
            leaf.settings.site = "lab";
            spine.machines = {
              router = lib.mkIf routerOnFabric {
                settings =
                  routerFabric
                  // {
                    endpoint = "192.168.1.3";
                  };
              };
              alpha.settings = {
                ipv4 = "192.168.77.1";
                ipv6 = "fd77::1";
                endpoint = "192.168.1.1";
                endpointSources = [
                  {
                    service = "clan-core/internet";
                    instance = "underlay";
                  }
                ];
              };
            };
            leaf.machines = {
              beta.settings = {
                ipv4 = "192.168.77.2";
                ipv6 = "fd77::2";
                endpoint = "192.168.1.2";
                endpointSources = [
                  {
                    service = "clan-core/internet";
                    instance = "underlay";
                  }
                ];
              };
            };
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";

          # Cluster-level settings are role-uniform (eval-asserted): one
          # shared attrset for server and agent.
          roles.server = {
            settings = clusterSettings;
            machines.alpha.settings.clusterInit = true;
          };

          roles.agent = {
            settings = clusterSettings;
            machines.beta = {};
          };
        };
      };
    };
  };

  nodes = let
    commonNode = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 8192;
      };

      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.cri-tools
        pkgs.iptables
        pkgs.socat
        pkgs.tcpdump
        pkgs.curl
        pkgs.jq
      ];
      services.${distro}.images = [(busyboxImage pkgs)];
      systemd.tmpfiles.rules = lib.optionals (!k3s) [(fixtures.rke2ImageLink (busyboxImage pkgs))];
    };
  in {
    alpha = {...}: {
      imports = [commonNode];
      environment.sessionVariables.KUBECONFIG = "/etc/rancher/${distro}/${distro}.yaml";
      environment.etc."data-plane/probes.json".text = probesJson;
      # Airgap: the workload fixture image (distro + Cilium airgap
      # images come from the service's defaults).
      services.${distro}.images = [httpbinImage];
      systemd.tmpfiles.rules = rke2ImageLinks;
    };
    beta = {...}: {
      imports = [commonNode];
      # The httpbin DaemonSet schedules on every node — preload the
      # fixture image here too (hermetic).
      services.${distro}.images = [httpbinImage];
      systemd.tmpfiles.rules = rke2ImageLinks;
    };

    # The router: a fabric spine that is no cluster member
    # (routerOnFabric), or a plain host on the LAN.
    router = {pkgs, ...}: {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = [
            "192.168.1.3/24"
            "2001:db8:1::3/64"
          ];
          # routed-fabric brings the IfState base
          withBase = !routerOnFabric;
        })
      ];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
      environment.systemPackages = [
        pkgs.jq
        pkgs.curl
        pkgs.dnsutils
        # the fake metadata server (DP-K17)
        pkgs.python3
      ];
      # as a plain host it curls only; as a spine routed-fabric runs its
      # firewall and guards
      networking.firewall.enable = lib.mkIf (!routerOnFabric) false;
      # the fake metadata server answers on the LAN (DP-K17)
      networking.firewall.interfaces.eth1.allowedTCPPorts = [80];
    };
  };

  testScript = ''
    import json
    import re
    import time

    ${netifHelpers}FABRIC = {"alpha": ("192.168.77.1", "fd77::1"), "beta": ("192.168.77.2", "fd77::2")}
    UNDERLAY = {"alpha": ("192.168.1.1", "2001:db8:1::1"), "beta": ("192.168.1.2", "2001:db8:1::2")}
    HOST_HTTP = "curl -sf --max-time 5 -o /dev/null "


    def url(ip, port=80, path="/get"):
        host = f"[{ip}]" if ":" in ip else ip
        return f"http://{host}:{port}{path}"


    def pod_on(node, app, namespace="default"):
        return alpha.succeed(
            f"kubectl -n {namespace} get pod -l {app} --field-selector spec.nodeName={node},status.phase=Running"
            " -o jsonpath='{.items[0].metadata.name}'"
        ).strip()


    def pod_ips(pod):
        ips = alpha.succeed("kubectl get pod " + pod + " -o jsonpath='{.status.podIPs[*].ip}'").split()
        return next(ip for ip in ips if ":" not in ip), next(ip for ip in ips if ":" in ip)


    def from_pod(pod, target):
        """A shell command: fetch `target` from inside `pod`."""
        return f"kubectl exec {pod} -- wget -q -T 5 -O - '{target}'"


    def backends(pod, target, wanted, tries=80):
        """The httpbin pods that answer `target`, asked from `pod`."""
        seen = set()
        for _ in range(tries):
            seen.add(json.loads(alpha.succeed(from_pod(pod, target)))["hostname"])
            if seen == wanted:
                break
        return seen


    def alpha_until(cmd, limit=120):
        """Seconds until `cmd` succeeds on alpha, or None."""
        started = time.time()
        while time.time() - started < limit:
            if alpha.execute(cmd + " 2>/dev/null")[0] == 0:
                return round(time.time() - started, 1)
            time.sleep(0.5)
        return None


    def seconds_until_only(pod, target, wanted, limit=180, streak=20):
        """Seconds until `target`, asked from `pod`, is answered `streak`
        times in a row and only by the httpbin pod `wanted`; or None."""
        started = time.time()
        run = 0
        while time.time() - started < limit:
            status, out = alpha.execute(from_pod(pod, target))
            run = run + 1 if status == 0 and json.loads(out)["hostname"] == wanted else 0
            if run == streak:
                return round(time.time() - started, 1)
        return None


    def lb_ingress(service):
        return sorted(
            alpha.succeed(
                "kubectl get service " + service + " -o jsonpath='{.status.loadBalancer.ingress[*].ip}'"
            ).split()
        )


    # Captures (DP-F15, DP-F19, DP-K9): one tcpdump per link, as a
    # transient unit, line-buffered text; stopped before it is read.
    def capture_start(node, links, flt, name):
        for index, link in enumerate(links):
            unit = f"cap-{name}-{index}"
            node.succeed(f"rm -f /tmp/{unit}.txt /tmp/{unit}.log")
            node.succeed(
                f"systemd-run --unit={unit} --property=RuntimeMaxSec=300 $(command -v sh) -c "
                f"\"exec $(command -v tcpdump) -i {link} -nn -l -c 20000 '{flt}' >/tmp/{unit}.txt 2>/tmp/{unit}.log\""
            )
            node.wait_until_succeeds(f"grep 'listening on' /tmp/{unit}.log >/dev/null", timeout=30)


    def capture_lines(node, links, name):
        lines = []
        for index, _ in enumerate(links):
            unit = f"cap-{name}-{index}"
            node.execute(f"systemctl stop {unit}; systemctl reset-failed {unit}")
            lines += [line for line in node.succeed(f"cat /tmp/{unit}.txt").splitlines() if line.strip()]
        return lines


    _TCPDUMP_FLOW = re.compile(r"\bIP6? (\S+) > (\S+?):? ")


    def _tcpdump_address(token):
        if ":" in token:
            return token.rsplit(".", 1)[0] if "." in token else token
        return ".".join(token.split(".")[:4])


    def endpoints(line):
        """The outer source and destination address of a tcpdump line."""
        match = _TCPDUMP_FLOW.search(line)
        return {_tcpdump_address(match.group(1)), _tcpdump_address(match.group(2))} if match else set()


    # a tunnel header: VXLAN, Geneve, GRE, ESP, IP in IP (a second IP
    # header right after the first), or the tunnel ports undecoded
    ENCAPSULATED = re.compile(r"VXLAN|Geneve|GREv[0-9]|ESP\(|ip-proto-(4|41|47|50)\b|\.(8472|4789|6081): |: IP6? \S+ > ")


    def fail_dump(m):
        for cmd in [
            "journalctl -u ${serverUnit} --no-pager -l | tail -n 80",
            "journalctl -u ${bootstrapUnit} --no-pager -l | tail -n 60 >&2 || true",
            "journalctl -u frr --no-pager -l | tail -n 100 >&2 || true",
            "vtysh -c 'show bgp summary' >&2 || true",
            "vtysh -c 'show ip route' >&2 || true; vtysh -c 'show ipv6 route' >&2 || true",
            "journalctl -u haproxy --no-pager -l | tail -n 40 >&2",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "kubectl describe pods -n kube-system -l k8s-app=cilium >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=cilium -c cilium-agent --previous --tail=300 >&2 || true",
            "crictl images >&2 || true",
            "kubectl get service,endpoints,endpointslices -A -o wide >&2 || true",
            "kubectl get ciliumloadbalancerippools,ciliumbgpclusterconfigs,ciliumbgppeerconfigs,ciliumbgpadvertisements -A >&2 || true",
            "kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data.enable-node-ipam}{\"\\n\"}{.data.default-lb-service-ipam}' >&2 || true",
            "kubectl -n kube-system exec ds/cilium -- cilium-dbg shell -- bgp/peers >&2 || true",
            "kubectl -n kube-system exec ds/cilium -- cilium-dbg service list >&2 || true",
            "nft list chain inet nixos-fw input >&2 || true",
            "wg show >&2 || true",
            "pkill -INT tcpdump >&2 || true; sleep 1; tcpdump -nn -r /tmp/fabric.pcap >&2 || true; cat /tmp/tcpdump.log >&2 || true",
            "ip route get ${betaTransfer} >&2; ping -c2 -W2 ${betaTransfer} >&2 || true",
            "ip -br addr >&2; ip rule >&2; ss -ulnp >&2",
            "iptables-save >&2 || true; ip6tables-save >&2 || true",
            "ip route >&2; ip -6 route >&2",
            "kubectl logs -n kube-system -l k8s-app=cilium --tail=200 >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=cilium-operator --tail=200 >&2 || true",
            "kubectl get events -A --sort-by=.lastTimestamp | tail -n 120 >&2 || true",
            "cilium status >&2 || true",
        ]:
            m.execute(cmd)

    def safe_dump(m):
        try:
            fail_dump(m)
        except Exception:
            pass

    try:
        start_all()

        with subtest("underlay, FRR and WireGuard come up"):
            for m in [alpha, beta]:
                m.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
                m.wait_for_unit("haproxy.service", timeout=240)
                m.wait_for_unit("frr.service", timeout=240)
                m.wait_until_succeeds("wg show interfaces | grep '^rf' >/dev/null", timeout=120)
                m.wait_until_succeeds(
                    "wg show all latest-handshakes | awk '$3 > 0 { ok = 1 } END { exit !ok }'",
                    timeout=120,
                )
                m.fail("journalctl -u frr --no-pager | grep -E 'Unknown command|processing failure'")

            router.wait_for_unit("frr.service", timeout=240)

        with subtest("DP-H4: host tuning ran beside the data plane"):
            tuned = {alpha: ["eth1"], beta: ["eth1"], router: ["eth1"]}
            wrong = {}
            for machine, names in tuned.items():
                if machine.execute("systemctl is-active host-tuning-tuning-preempt.service")[0] != 0:
                    wrong[f"{machine.name}/preempt"] = "not active"
                for name in names:
                    unit = f"host-tuning-tuning-link-{name}.service"
                    # a oneshot that ran to the end and exited 0
                    code, state = machine.execute(f"systemctl show -P Result {unit}; systemctl show -P ExecMainStatus {unit}; systemctl show -P ExecMainExitTimestampMonotonic {unit}")
                    result, status, ended = (state.split() + ["", "", ""])[:3]
                    if (result, status) != ("success", "0") or ended == "0":
                        wrong[f"{machine.name}/{name}"] = f"result {result}, status {status}, ended {ended}"
            fact("HT30 every tuning unit ran on the members and the router", wrong == {}, f"did not run: {wrong}" if wrong else "all ran")

        with subtest("dual-stack addresses and fabric transport"):
            # Stable dual-stack node addresses and point-to-point transport.
            for m, ipv4, ipv6 in [(alpha, "192.168.77.1", "fd77::1"), (beta, "192.168.77.2", "fd77::2")]:
                m.succeed(f"ip -br addr | grep '{ipv4}/32' >/dev/null")
                m.succeed(f"ip -br addr | grep '{ipv6}/128' >/dev/null")
            for m in [alpha, beta]:
                m.succeed("command -v tcpdump")
                m.execute("rm -f /tmp/fabric.pcap; tcpdump -i any -nn -c 40 -w /tmp/fabric.pcap 'icmp or tcp port 179 or udp port ${toString fabricPort}' >/tmp/tcpdump.log 2>&1 &")
            alpha.succeed("ip route get ${betaTransfer} | grep 'dev rf' >/dev/null")
            alpha.wait_until_succeeds("ping -c2 -W2 ${betaTransfer}", timeout=120)
            alpha.wait_until_succeeds("ping -c2 -W2 192.168.77.2", timeout=120)
            alpha.wait_until_succeeds("ping -6 -c2 -W2 fd77::2", timeout=120)
            beta.wait_until_succeeds("ping -c2 -W2 192.168.77.1", timeout=120)
            beta.wait_until_succeeds("ping -6 -c2 -W2 fd77::1", timeout=120)

        with subtest("cluster starts and the bootstrap bundle applies"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=600)
            beta.wait_for_unit("${agentUnit}.service", timeout=600)

            # --- Bootstrap contract: the bundle was applied by the oneshot ---
            alpha.wait_until_succeeds(
                "systemctl show -p Result --value ${bootstrapUnit} | grep '^success$' >/dev/null",
                timeout=900,
            )
            alpha.succeed("test -f /etc/clan-bootstrap/${distro}/bundle.yaml")
            alpha.wait_until_succeeds("kubectl get ciliumloadbalancerippools | grep dataplane >/dev/null", timeout=300)
            # DP-K21: no pool of a node's own addresses
            assert alpha.execute("kubectl get ciliumloadbalancerippools --no-headers | grep -E '^(alpha|beta) ' >/dev/null")[0] != 0
            alpha.wait_until_succeeds("kubectl get ciliumloadbalancerippools | grep ${distro}-fabric >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgpclusterconfigs | grep ${distro}-alpha >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgppeerconfigs | grep ${distro}-alpha-frr >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgpadvertisements | grep ${distro}-alpha-service-vips >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgpadvertisements | grep ${distro}-beta-node-vips >/dev/null", timeout=300)
            alpha.fail("kubectl get ciliumbgpadvertisements | grep ${distro}-alpha-node-vips >/dev/null")

        with subtest("nodes Ready, native-routed Cilium and BGP sessions up"):
            # --- Both nodes Ready, Cilium healthy --------------------------
            alpha.wait_until_succeeds(
                "kubectl wait --for=condition=Ready node/alpha node/beta --timeout=120s",
                timeout=300,
            )
            alpha.wait_until_succeeds("cilium status", timeout=180)
            alpha.wait_until_succeeds(
                "kubectl -n kube-system rollout status daemonset/cilium --timeout=120s",
                timeout=180,
            )
            alpha.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data.routing-mode}' | grep '^native$' >/dev/null")
            alpha.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data.auto-direct-node-routes}' | grep '^false$' >/dev/null")
            alpha.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data.direct-routing-device}' | grep '^${fabricLoopback}$' >/dev/null")
            alpha.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data.install-iptables-rules}' | grep '^true$' >/dev/null")

            for m in [alpha, beta]:
                m.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^5$' >/dev/null", timeout=300)
                m.wait_until_succeeds("vtysh -c 'show bfd peers brief' | grep -c ' up ' | grep '^4$' >/dev/null", timeout=300)
                m.fail("ip link show cilium_vxlan")
                m.succeed("command -v iptables && command -v crictl")
                m.succeed("iptables --version | grep 'nf_tables' >/dev/null")
                m.succeed("iptables-save | grep 'CILIUM' >/dev/null")
                m.fail("iptables-save | grep -E 'KUBE-(SERVICES|PROXY|NODEPORTS|FORWARD|MARK-MASQ)'")
            router.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null", timeout=300)

        with subtest("probe workload and pod routes over the fabric"):
            # --- Probe workload --------------------------------------------
            alpha.succeed("kubectl apply -f /etc/data-plane/probes.json")
            alpha.wait_until_succeeds(
                "kubectl wait --for=condition=Ready pod -l app=httpbin --timeout=180s",
                timeout=240,
            )
            alpha.wait_until_succeeds(
                "kubectl wait --for=condition=Ready pod -l app=httpbin-pinned --timeout=180s",
                timeout=240,
            )
            pinned_node = alpha.succeed(
                "kubectl get pod -l app=httpbin-pinned -o jsonpath='{.items[0].spec.nodeName}'"
            ).strip()
            assert pinned_node == "beta", f"pinned pod landed on {pinned_node!r}"

            for m in [alpha, beta]:
                m.wait_until_succeeds("ip route | grep -E '10[.]1[.][0-9]+[.]0/24.*dev rf'", timeout=180)
                m.wait_until_succeeds("ip -6 route | grep -E 'fd10:1:.*dev rf'", timeout=180)
                m.wait_until_succeeds("vtysh -c 'show ip route' | grep -E 'B>.*10[.]1[.][0-9]+[.]0/24'", timeout=180)
                m.wait_until_succeeds("vtysh -c 'show ipv6 route' | grep -E 'B>.*fd10:1:'", timeout=180)

            pinned_ips = alpha.succeed(
                "kubectl get pod -l app=httpbin-pinned -o jsonpath='{.items[0].status.podIPs[*].ip}'"
            ).strip().split()
            pinned4 = next(ip for ip in pinned_ips if ":" not in ip)
            pinned6 = next(ip for ip in pinned_ips if ":" in ip)
            alpha.wait_until_succeeds(f"curl -sf --max-time 5 http://{pinned4}:8080/get | grep '\"url\"' >/dev/null", timeout=120)
            alpha.wait_until_succeeds(f"curl -sf --max-time 5 http://[{pinned6}]:8080/get | grep '\"url\"' >/dev/null", timeout=120)

        with subtest("pod to pod across nodes: pod pools, pod MTU, a 200 KB body in both families"):
            # Ported from the tunnel suite (D72). The body is larger than
            # one packet: a pod MTU above the fabric path drops it.
            for ds in ["httpbin", "client"]:
                alpha.wait_until_succeeds(f"kubectl rollout status daemonset/{ds} --timeout=180s", timeout=240)
            # multi-pool IPAM: a slice of the pod pool for every node
            for name in ["alpha", "beta"]:
                alpha.succeed(
                    "kubectl get ciliumnode " + name + " -o json | jq -e '[.spec.ipam.pools.allocated[].cidrs[]]"
                    " | (any(test(\"^10[.]1[.]\")) and any(test(\"^fd10:1:\")))' >/dev/null"
                )
            web = {name: pod_on(name, "app=httpbin") for name in ["alpha", "beta"]}
            shell = {name: pod_on(name, "app=client") for name in ["alpha", "beta"]}
            ips = {name: pod_ips(web[name]) for name in ["alpha", "beta"]}
            for name, (ipv4, ipv6) in ips.items():
                assert ipv4.startswith("10.1."), f"{name} pod IPv4 {ipv4} is not from the pod pool"
                assert ipv6.startswith("fd10:1:"), f"{name} pod IPv6 {ipv6} is not from the pod pool"
            assert ips["alpha"][0].rsplit(".", 1)[0] != ips["beta"][0].rsplit(".", 1)[0], f"both nodes share one IPv4 slice: {ips!r}"
            # the pod MTU is Cilium's (the minimum transport MTU, D58) and
            # fits the fabric link
            mtu = alpha.succeed("kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.mtu}'").strip()
            assert mtu.isdigit(), f"cilium-config has no mtu: {mtu!r}"
            for node in [alpha, beta]:
                link_mtu = int(node.succeed("ip -j link show ${fabricLink} | jq '.[0].mtu'").strip())
                assert int(mtu) <= link_mtu, f"{node.name}: Cilium MTU {mtu} exceeds the fabric link MTU {link_mtu}"
            for name in ["alpha", "beta"]:
                pod_mtu = alpha.succeed(f"kubectl exec {shell[name]} -- cat /sys/class/net/eth0/mtu").strip()
                assert pod_mtu == mtu, f"pod MTU on {name} is {pod_mtu}, Cilium's is {mtu}"
            print(f"FINDING pod MTU {mtu}")
            for source, target in [("alpha", "beta"), ("beta", "alpha")]:
                for ip in ips[target]:
                    alpha.wait_until_succeeds(from_pod(shell[source], url(ip, 8080)) + " | grep '\"url\"' >/dev/null", timeout=120)
                    alpha.succeed(from_pod(shell[source], url(ip, 8080, "/bytes/200000")) + " | wc -c | grep -x 200000 >/dev/null")

        with subtest("inside the fabric link a pod packet travels with the pod addresses, never encapsulated (DP-F15)"):
            # Inside a WireGuard link a capture sees what WireGuard
            # encrypts: the outer header there must be the pods' own, and
            # no tunnel header (VXLAN, Geneve, IP in IP, GRE, ESP) may
            # carry it. Every fabric link of alpha is captured whole.
            alpha_links = alpha.succeed("wg show interfaces").split()
            assert "${fabricLink}" in alpha_links, f"alpha's fabric links: {alpha_links}"
            # the httpbin pods and the client pods that ask them
            pod_set = {ip for name in ["alpha", "beta"] for ip in ips[name] + pod_ips(shell[name])}
            capture_start(alpha, alpha_links, "", "f15")
            for source, target in [("beta", "alpha"), ("alpha", "beta")]:
                for ip in ips[target]:
                    alpha.succeed(from_pod(shell[source], url(ip, 8080, "/bytes/20000")) + " | wc -c | grep -x 20000 >/dev/null")
            lines = capture_lines(alpha, alpha_links, "f15")
            pod_pairs = [line for line in lines if endpoints(line) and endpoints(line) <= pod_set]
            encapsulated = [line for line in lines if ENCAPSULATED.search(line)]
            control("K97 the capture inside alpha's fabric links sees the pod flows with the pod addresses as outer addresses", len(pod_pairs) >= 8, f"{len(pod_pairs)} of {len(lines)} lines: {lines[:5]}")
            verdict("K97 no packet inside a fabric link is encapsulated", encapsulated == [], f"{encapsulated[:5]}")

        with subtest("a flow between two pods of one node never leaves it (DP-F19)"):
            # BPF host routing hands the packet from pod to pod on the
            # node: no fabric link and no underlay link sees it.
            target = " or ".join(f"host {ip}" for ip in ips["alpha"])
            capture_start(alpha, alpha_links + ["eth1"], target, "f19same")
            for ip in ips["alpha"]:
                alpha.succeed(from_pod(shell["alpha"], url(ip, 8080, "/bytes/200000")) + " | wc -c | grep -x 200000 >/dev/null")
            same_node = capture_lines(alpha, alpha_links + ["eth1"], "f19same")
            capture_start(alpha, alpha_links + ["eth1"], target, "f19cross")
            for ip in ips["alpha"]:
                alpha.succeed(from_pod(shell["beta"], url(ip, 8080, "/bytes/200000")) + " | wc -c | grep -x 200000 >/dev/null")
            cross_node = capture_lines(alpha, alpha_links + ["eth1"], "f19cross")
            control("K98 the same capture sees the flow from the pod on beta to the pod on alpha", len(cross_node) >= 4, f"{len(cross_node)} lines")
            verdict("K98 a flow between two pods on alpha shows 0 packets on any fabric or underlay link", same_node == [], f"{same_node[:5]}")

        with subtest("ClusterIP Service from pods: both families, backends on both nodes, DNS"):
            cluster_ips = alpha.succeed("kubectl get service httpbin-cluster -o jsonpath='{.spec.clusterIPs[*]}'").split()
            assert len(cluster_ips) == 2 and ":" not in cluster_ips[0] and ":" in cluster_ips[1], f"ClusterIPs: {cluster_ips!r}"
            everyone = set(web.values())
            for name in ["alpha", "beta"]:
                for ip in cluster_ips:
                    alpha.wait_until_succeeds(from_pod(shell[name], url(ip)) + " >/dev/null", timeout=120)
                    seen = backends(shell[name], url(ip, 80, "/hostname"), everyone)
                    assert seen == everyone, f"{ip} from the pod on {name} reached {seen!r}, wanted {everyone!r}"
                alpha.wait_until_succeeds(
                    from_pod(shell[name], "http://httpbin-cluster.default.svc.cluster.local/get") + " | grep '\"url\"' >/dev/null",
                    timeout=120,
                )

        with subtest("LB-IPAM pool allocation"):
            # --- Pool allocation (io.cilium/bgp-control-plane + selector) -------------
            alpha.wait_until_succeeds(
                "kubectl get service httpbin-pool -o jsonpath='{.status.loadBalancer.ingress}' | grep 192.0.2.24 >/dev/null",
                timeout=240,
            )
            ingress = alpha.succeed(
                "kubectl get service httpbin-pool -o jsonpath='{.status.loadBalancer.ingress[*].ip}'"
            ).strip().split()
            vip4 = next((i for i in ingress if ":" not in i), None)
            vip6 = next((i for i in ingress if ":" in i), None)
            assert vip4 and (vip4.startswith("192.0.2.24") or vip4.startswith("192.0.2.25")), \
                f"pool service v4 ingress not from dataplane pool: {ingress!r}"
            assert vip6 and vip6.startswith("fd20:db8::"), \
                f"pool service v6 ingress not from dataplane pool: {ingress!r}"
            # Reachable from both nodes (ETP Local + a pod on every node).
            for m in [alpha, beta]:
                m.wait_until_succeeds(
                    f"curl -sf --max-time 5 http://{vip4}/get | grep '\"url\"' >/dev/null",
                    timeout=120,
                )
            alpha.succeed(f"curl -sf --max-time 5 http://[{vip6}]/get | grep '\"url\"' >/dev/null")

        with subtest("a Service that names no pool gets no address: there is no Node IPAM (DP-K21)"):
            # the chart writes enable-node-ipam only when it is on
            data = json.loads(alpha.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data}'"))
            config = [data.get("enable-node-ipam", "false"), data.get("default-lb-service-ipam")]
            assert config == ["false", "lbipam"], config
            # the pool Services above have their addresses by now; these
            # two name no pool and stay without one
            alpha.succeed("sleep 20")
            for name in ["httpbin-nodeipam", "httpbin-nodeipam-all"]:
                assert lb_ingress(name) == [], f"{name} got an address without naming a pool: {lb_ingress(name)}"
            # no node address answers for them: a node's own address is no
            # Service front
            for ip in FABRIC["alpha"] + FABRIC["beta"]:
                alpha.fail(HOST_HTTP + url(ip, 81))
                alpha.fail(HOST_HTTP + url(ip, 83))
            print("DATA_PLANE_NO_NODE_IPAM_OK")

        with subtest("a node forwards nothing from an outside link to an outside link (DP-K9)"):
            # The router sends its ICMP for beta's underlay address to
            # alpha (a policy rule: only ICMP, so its WireGuard to beta
            # keeps the direct path). alpha would have to send it back out
            # of eth1, the link it came in by: no declared pair allows it.
            echo = "icmp[icmptype] == icmp-echo and src host 192.168.1.3 and dst host 192.168.1.2"
            # a redirect from alpha must not move the router to the direct path
            router.succeed("sysctl -w net.ipv4.conf.all.accept_redirects=0 net.ipv4.conf.eth1.accept_redirects=0")
            router.succeed("ip route replace 192.168.1.2/32 via 192.168.1.1 dev eth1 table 175")
            router.succeed("ip rule add ipproto icmp to 192.168.1.2/32 table 175 priority 175")
            # the test VLAN is a hub and tcpdump listens promiscuously: beta
            # sees the router's frames to alpha too. A packet alpha
            # forwards carries alpha's MAC as its source.
            alpha_mac = alpha.succeed("cat /sys/class/net/eth1/address").strip()
            capture_start(alpha, ["eth1"], echo, "k9in")
            capture_start(beta, ["eth1"], f"ether src {alpha_mac} and {echo}", "k9out")
            router.execute("ping -c 5 -i 0.3 -W 1 192.168.1.2")
            reached_alpha = capture_lines(alpha, ["eth1"], "k9in")
            forwarded = capture_lines(beta, ["eth1"], "k9out")
            router.succeed("ip rule del ipproto icmp to 192.168.1.2/32 table 175 priority 175")
            router.succeed("ip route del 192.168.1.2/32 table 175")
            control("K99 the router's packets for beta reach alpha's outside link", len(reached_alpha) >= 3, f"{len(reached_alpha)} lines")
            verdict("K99 alpha forwards none of them out of an outside link", forwarded == [], f"{forwarded[:3]}")
            # the same packets on the direct path arrive: beta's capture works
            capture_start(beta, ["eth1"], echo, "k9direct")
            # five sent, three needed: the last may still sit in the
            # capture's buffer when it stops
            router.execute("ping -c 5 -i 0.3 -W 1 192.168.1.2")
            direct = capture_lines(beta, ["eth1"], "k9direct")
            control("K99 the same packets on the direct path arrive at beta", len(direct) >= 3, f"{len(direct)} lines")

        with subtest("DP-K17: a cloud's metadata address answers the host, not a pod"):
            # A fake metadata server on the LAN (the foreign router), as a
            # cloud has one. This suite's underlay is a Cilium device, so
            # a pod has a way out to the LAN: "no answer" is the guard.
            router.succeed("ip addr add 169.254.169.254/32 dev eth1 && systemd-run --unit metadata python3 -m http.server 80 --bind 0.0.0.0 --directory /var/empty")
            router.wait_until_succeeds("ss -tln | grep ':80 ' >/dev/null", timeout=30)
            alpha.succeed("ip route replace 169.254.169.254/32 dev eth1")
            pod4, _ = pod_ips(shell["alpha"])
            # a pod leaves toward a private address with its own address:
            # the answer needs a way back
            router.succeed(f"ip route replace {pod4}/32 via 192.168.1.1")
            control("K70 the node itself reaches the metadata address", alpha.execute("curl -s -m 5 -o /dev/null http://169.254.169.254/")[0] == 0)
            control("K70 a pod reaches another address of that machine: the way out is open", alpha.execute(f"kubectl exec {shell['alpha']} -- wget -T 5 -qO /dev/null http://192.168.1.3/")[0] == 0)
            code = alpha.execute(f"kubectl exec {shell['alpha']} -- wget -T 5 -qO /dev/null http://169.254.169.254/")[0]
            verdict("K70 a pod does not reach the metadata address", code != 0, f"rc={code}")
            alpha.succeed("ip route del 169.254.169.254/32 dev eth1")
            router.succeed(f"ip route del {pod4}/32; ip addr del 169.254.169.254/32 dev eth1; systemctl stop metadata")
            hostile_finish()
            print("DATA_PLANE_METADATA_OK")

        with subtest("shared-bgp ECMP to a fabric member outside the cluster"):
            # --- shared-bgp ECMP (D9/D10) -----------------------------------
            # The fabric probe drew its pinned VIP from the fabric pool.
            alpha.wait_until_succeeds(
                "kubectl get service httpbin-fabric -o jsonpath='{.status.loadBalancer.ingress}' | grep 172.16.1.80 >/dev/null",
                timeout=240,
            )
            # Every healthy node advertises the VIP (DaemonSet backend + ETP
            # Local); the router, a spine outside the cluster, ECMPs across
            # BOTH nodes' links (v4 and v6).
            router.wait_until_succeeds(
                "ip -j route show 172.16.1.80 | jq -e '.[0].nexthops | length == 2' >/dev/null",
                timeout=300,
            )
            router.wait_until_succeeds(
                "ip -j -6 route show fd11:1::80 | jq -e '.[0].nexthops | length == 2' >/dev/null",
                timeout=300,
            )
            # The internal ClusterMesh apiserver VIP (D60: offset 79 of the
            # fabric pool, internal-load-balancer exposure — auto on this
            # native transport) is advertised only by the voter running its
            # sole replica. Beta is an agent, not a second voter.
            alpha.wait_until_succeeds(
                "kubectl wait --for=condition=Ready pod -n kube-system -l k8s-app=clustermesh-apiserver --timeout=180s",
                timeout=300,
            )
            alpha.succeed(
                "kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.externalTrafficPolicy}' | grep '^Local$' >/dev/null"
            )
            alpha.succeed(
                "kubectl -n kube-system get deployment clustermesh-apiserver -o jsonpath='{.spec.replicas}' | grep '^1$' >/dev/null"
            )
            alpha.succeed(
                "kubectl -n kube-system get pod -l k8s-app=clustermesh-apiserver -o jsonpath='{.items[0].spec.nodeName}' | grep '^alpha$' >/dev/null"
            )
            router.wait_until_succeeds(
                "ip -j route show 172.16.1.79 | jq -e '(.[0].nexthops // [.[0]]) | map(.dev) == [\"${routerLink "alpha"}\"]' >/dev/null",
                timeout=300,
            )
            alpha.succeed(
                "kubectl -n kube-system get service clustermesh-apiserver -o jsonpath='{.spec.ipFamilies[0]}' | grep '^IPv4$' >/dev/null"
            )
            # Round-trip from the router through the fabric.
            router.wait_until_succeeds(
                "curl -sf --max-time 5 http://172.16.1.80/get | grep '\"url\"' >/dev/null",
                timeout=120,
            )
            router.wait_until_succeeds(
                "curl -sf --max-time 5 http://[fd11:1::80]/get | grep '\"url\"' >/dev/null",
                timeout=120,
            )

        with subtest("node-bgp owner-only delivery"):
            # node-bgp: exactly beta advertises the owner-pinned VIPs.
            alpha.wait_until_succeeds(
                "kubectl get service httpbin-node -o jsonpath='{.status.loadBalancer.ingress}' | grep 192.0.2.130 >/dev/null",
                timeout=240,
            )
            router.wait_until_succeeds(
                "ip -j route show 192.0.2.130 | jq -e '(.[0].nexthops // [.[0]]) | map(.dev) == [\"${routerLink "beta"}\"]' >/dev/null",
                timeout=300,
            )
            router.wait_until_succeeds(
                "ip -j -6 route show fd20:db8:2::130 | jq -e '(.[0].nexthops // [.[0]]) | map(.dev) == [\"${routerLink "beta"}\"]' >/dev/null",
                timeout=300,
            )
            router.wait_until_succeeds(
                "curl -sf --max-time 5 http://192.0.2.130/get | grep '\"url\"' >/dev/null",
                timeout=120,
            )

        with subtest("node firewall: the underlay is refused, the fabric opens the cluster's ports only"):
            # --- Firewall: positive + negative ------------------------------
            # Ported from the tunnel suite (D72): eth1 is a Cilium device
            # here too, so the same refusals must hold on the underlay.
            def nc(address, port):
                return f"nc -z -w3 {address} {port}"
            # A listener on a port nobody opens: the probe of a refusal is
            # only meaningful when something answers on the trusted path.
            beta.succeed("systemd-run --unit=probe-listener $(command -v socat) TCP6-LISTEN:9999,fork,reuseaddr EXEC:true")
            beta.wait_until_succeeds("ss -tln | grep ':9999 ' >/dev/null", timeout=30)
            for address in FABRIC["beta"]:
                # over the fabric: the kubelet, and no port the cluster
                # does not open (routed-fabric R5: the fabric links are
                # no trusted interfaces)
                alpha.succeed(nc(address, "10250"))
                alpha.fail(nc(address, "9999"))
            beta.succeed(nc("::1", "9999"))
            for address in UNDERLAY["beta"]:
                # on the underlay: nothing, from the other node or from outside
                for port in ["10250", "9999", "${apiLbPort}", "81", "83", "80"]:
                    alpha.fail(nc(address, port))
                    router.fail(nc(address, port))
            for address in UNDERLAY["alpha"]:
                for port in ["6443", "${apiLbPort}", "10250", "2379", "2380", "83"]:
                    beta.fail(nc(address, port))
                    router.fail(nc(address, port))
            # over the fabric the API answers a member; the API's
            # HAProxy front listens on loopback only and the kubelet
            # answers the servers only (D76), so an agent reaches neither
            for address in FABRIC["alpha"]:
                beta.succeed(nc(address, "6443"))
                for port in ["${apiLbPort}", "10250"]:
                    beta.fail(nc(address, port))
            beta.succeed("systemctl stop probe-listener")
            # D69: a NodePort answers on the node addresses (the fabric)
            # and on no other address. eth1 is a Cilium device, and Cilium
            # serves a NodePort in BPF before the NixOS firewall sees the
            # packet: `nodeport-addresses` keeps it off the underlay.
            node_port = alpha.succeed("kubectl get service httpbin-pool -o jsonpath='{.spec.ports[0].nodePort}'").strip()
            assert node_port.isdigit(), f"httpbin-pool has no NodePort: {node_port!r}"
            def http(address, port):
                host = f"[{address}]" if ":" in address else address
                return f"curl -sf --max-time 5 -o /dev/null http://{host}:{port}/get"
            for name in ["alpha", "beta"]:
                for address in FABRIC[name]:
                    alpha.wait_until_succeeds(http(address, node_port), timeout=60)
                    beta.wait_until_succeeds(http(address, node_port), timeout=60)
                for address in UNDERLAY[name]:
                    router.fail(http(address, node_port))
            for address in UNDERLAY["beta"]:
                alpha.fail(http(address, node_port))
            # A Service without a pool has no front on a node's address
            alpha.fail(http(UNDERLAY["beta"][0], 81))
            for m in [alpha, beta]:
                m.succeed("ss -tln | grep ':179 ' >/dev/null")
            # BGP answers a fabric peer on its link, never on the underlay
            # (there is no upstream session); no legacy BIRD listener.
            router.wait_until_succeeds("nc -z -w3 ${alphaOnRouterLink} 179", timeout=60)
            router.fail("nc -z -w3 192.168.1.1 179")
            router.fail("nc -z -w3 192.168.1.1 4179")

    ${netifPhase}    with subtest("beta dies: ETP-Local withdrawal"):
            # --- ETP-Local withdrawal (beta dies) ---------------------------
            # the Cilium operator of the node that goes down gives up its
            # lease: an exit it means
            expect_daemon_abort(r"Leader election lost, shutting down")
            beta.shutdown()
            # beta's sessions drop (BFD); the router withdraws its link and
            # converges to alpha only — the VIP stays reachable.
            router.wait_until_succeeds(
                "ip -j route show 172.16.1.80 | jq -e '(.[0].nexthops // [.[0]]) | map(.dev) == [\"${routerLink "alpha"}\"]' >/dev/null",
                timeout=300,
            )
            router.wait_until_succeeds(
                "curl -sf --max-time 5 http://172.16.1.80/get | grep '\"url\"' >/dev/null",
                timeout=180,
            )
            router.wait_until_succeeds(
                "ip -j -6 route show fd11:1::80 | jq -e '(.[0].nexthops // [.[0]]) | map(.dev) == [\"${routerLink "alpha"}\"]' >/dev/null",
                timeout=300,
            )
            # The owner-only VIP withdraws rather than re-homing to alpha.
            router.wait_until_fails("ip route show 192.0.2.130 | grep . >/dev/null", timeout=300)
            router.wait_until_fails("ip -6 route show fd20:db8:2::130 | grep . >/dev/null", timeout=300)
            router.fail("curl -sf --max-time 5 http://192.0.2.130/get")

        with subtest("beta is gone: the cluster notices, ClusterIP drops it, alpha keeps working"):
            # Ported from the tunnel suite (D72).
            for ip in ips["alpha"]:
                alpha.succeed(from_pod(shell["alpha"], url(ip, 8080)) + " >/dev/null")
            noticed = alpha_until(
                "kubectl get node beta -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -x -E 'Unknown|False'",
                limit=180,
            )
            print(f"FINDING node beta NotReady after {noticed} s")
            assert noticed is not None, "the cluster did not notice the dead node"
            withdrawn = alpha_until(
                "kubectl get endpointslices -l kubernetes.io/service-name=httpbin-cluster -o json"
                " | jq -e '[.items[].endpoints[] | select(.conditions.ready) | .nodeName] | unique == [\"alpha\"]'",
                limit=300,
            )
            print(f"FINDING httpbin-cluster endpoints on beta not ready {withdrawn} s after NotReady")
            assert withdrawn is not None, "the dead node's endpoints stayed ready"
            # ClusterIP from a pod and from the node: only alpha's backend
            # answers now, 20 times in a row
            for target in cluster_ips:
                clean = seconds_until_only(shell["alpha"], url(target, 80, "/hostname"), web["alpha"])
                print(f"FINDING {target} served only by alpha's backend {clean} s after the endpoints")
                assert clean is not None, f"{target} still reaches the dead node's backend"
                alpha.succeed(HOST_HTTP + url(target))
            dns = alpha_until(from_pod(shell["alpha"], "http://httpbin-cluster.default.svc.cluster.local/get"), limit=120)
            print(f"FINDING cluster DNS and the Service by name answer {dns} s later")
            assert dns is not None, "no cluster DNS after the death"
            # a new pod starts on alpha and uses the Service
            alpha.succeed("kubectl run after --image=busybox:1.36.1 --restart=Never --command -- sleep 3600")
            alpha.wait_until_succeeds("kubectl wait --for=condition=Ready pod/after --timeout=120s", timeout=180)
            alpha.succeed("kubectl get pod after -o jsonpath='{.spec.nodeName}' | grep -x alpha >/dev/null")
            for ip in cluster_ips:
                alpha.succeed(from_pod("after", url(ip)) + " >/dev/null")
        for machine in [alpha, beta]:
            print(f"FINDING guard drops on {machine.name} at the end of the suite: " + " | ".join(l.strip() for l in machine.succeed("nft list ruleset | awk '/^table inet (routed-fabric|kube)-/,/^}/' | grep 'counter packets [1-9]' || true").splitlines()))
        print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName)}_OK")
    except Exception:
        safe_dump(alpha)
        safe_dump(beta)
        safe_dump(router)
        raise
  '';
}
