# <distro>-data-plane: the Data-plane contract (§3.2, D41/D8/D9/D10, D44) over the
# phase-3 bootstrap bundle (D40):
#   - cluster comes up via the bundle path (bootstrap-apply oneshot),
#   - pool allocation: a Service with the explicit LB-IPAM class + the
#     pool's selector draws from the declared CiliumLoadBalancerIPPool,
#   - classless Service (no class) gets node IPs via Node IPAM,
#   - ETP-Local candidate restriction: with the backend pinned to one node,
#     only that node's IPs are advertised,
#   - shared-bgp ECMP and node-bgp owner-only delivery through the local
#     Cilium/FRR sessions and a foreign FRR router,
#   - ETP-Local withdrawal: when beta dies, shared VIPs stay reachable via
#     alpha and beta's node-owned VIPs withdraw,
#   - floating-pool documented blackhole window (D8): no controller in the
#     VM, so the floating VIP dies with its holding node,
#   - firewall positive (LB port and expected upstream BGP reachable) AND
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
  distro,
  # "fixture": the bare IfState node fixture. "netif": the nodes'
  # underlay is declared through the netif service (specs/netif.md N14:
  # netif proven under Cilium Kubernetes and FRR); the wrapper adds the
  # netif instance.
  underlay ? "fixture",
}: {
  lib,
  nodes,
  ...
}: let
  k3s = distro == "k3s";
  netifUnderlay = underlay == "netif";
  # <distro>-data-plane runs with `underlay = "netif"` (the former
  # <distro>-data-plane-netif folded in, D78); the gateway suites that
  # build on this body pick their own underlay
  suiteName = "${distro}-data-plane";
  fixture = addresses:
    lib.optional (!netifUnderlay) (
      import ../../../../tests/ifstate-vm.nix {
        ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
        inherit addresses;
      }
    );
  # Python for the netif variant only. Both are empty for the fixture
  # variant, whose test script must stay exactly as it was.
  netifHelpers = lib.optionalString netifUnderlay (import ../../../../tests/ifstate-noop.nix);
  # one more phase inside the script's `try:` block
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
  fabricLinkZ = fabric.adjacencyName (fabric.adjacencyKey "mesh" "alpha" "zeta");
  fabricLoopback = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" "mesh")}";
  nodeAsns = lib.genAttrs ["alpha" "beta"] (name: nodes.${name}.clan.networkFacts.fabric.mesh.asn);
  betaTransfer = nodes.beta.clan.networkFacts.fabric.mesh.adjacencies.alpha.ipv4;
  fabricPort = nodes.alpha.clan.networkFacts.fabric.mesh.adjacencies.beta.port;
  # the LB port of the kube API (7442 + cilium.id; the id is pinned to 1)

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
  routerSources = [
    "192.168.1.3/32"
    "2001:db8:1::3/128"
  ];
  floatService = lib.recursiveUpdate fixtures.floatService {
    spec.loadBalancerSourceRanges = routerSources;
  };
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

  routerNeighbor = {
    address,
    node,
    family,
  }: ''
    router bgp 65001
     neighbor ${address} remote-as ${toString nodeAsns.${node}}
     neighbor ${address} description ${node}-ipv${toString family}
     neighbor ${address} bfd
     neighbor ${address} timers 3 9
     neighbor ${address} timers connect 5
     address-family ipv${toString family} unicast
      neighbor ${address} activate
      neighbor ${address} route-map cluster_in${toString family} in
      neighbor ${address} route-map cluster_out${toString family} out
      neighbor ${address} maximum-prefix 100
      maximum-paths 8
     exit-address-family
  '';

  routerFrrConf = ''
    frr defaults datacenter
    ip prefix-list cluster_vips4 seq 5 permit 172.16.1.0/24 ge 32 le 32
    ip prefix-list cluster_vips4 seq 10 permit 192.0.2.128/28 ge 32 le 32
    ip prefix-list cluster_none4 seq 5 deny any
    ipv6 prefix-list cluster_vips6 seq 5 permit fd11:1::/64 ge 128 le 128
    ipv6 prefix-list cluster_vips6 seq 10 permit fd20:db8:2::/112 ge 128 le 128
    ipv6 prefix-list cluster_none6 seq 5 deny any
    route-map cluster_in4 permit 10
     match ip address prefix-list cluster_vips4
    exit
    route-map cluster_out4 permit 10
     match ip address prefix-list cluster_none4
    exit
    route-map cluster_in6 permit 10
     match ipv6 address prefix-list cluster_vips6
    exit
    route-map cluster_out6 permit 10
     match ipv6 address prefix-list cluster_none6
    exit
    router bgp 65001
     bgp router-id 192.168.1.3
     no bgp default ipv4-unicast
     bgp ebgp-requires-policy
     bgp bestpath as-path multipath-relax
    ${lib.concatMapStringsSep "\n" routerNeighbor [
      {
        address = "192.168.1.1";
        node = "alpha";
        family = 4;
      }
      {
        address = "192.168.1.2";
        node = "beta";
        family = 4;
      }
      {
        address = "2001:db8:1::1";
        node = "alpha";
        family = 6;
      }
      {
        address = "2001:db8:1::2";
        node = "beta";
        family = 6;
      }
    ]}
  '';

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
    network.fabric = {
      service = "routed-fabric";
      instance = "mesh";
    };
    # Pinned id (§6.2): keeps CIDRs/clusterDNS/HAProxy ports and the fabric
    # pool blocks (172.16.1.0/24 + fd11:1::/64) stable.
    cilium.id = 1;
    # The upstream-facing underlay joins the complete fabric device set for
    # VIP ingress from the foreign router.
    # round 4 (edge ECMP): the uplink is not a Cilium device; the edge
    # tunnels (ei-*) and the border's self link are
    cilium.helmValues.devices = "${fabricLoopback} ${fabricLink} ${fabricLinkZ} ei+";
    # D78: the foreign router may be named in a Service's source ranges
    nodePorts.allowedSources = routerSources ++ ["198.51.100.7/32" "2001:db8:ff::7/128" "198.51.100.64/26" "2001:db8:ff::100/120"];
    pools = {
      inherit (fixtures.pools) dataplane floaty;
      nodepool = {
        blocks = [
          "192.0.2.128/28"
          "fd20:db8:2::/112"
        ];
        serviceSelector."clan.lol/pool" = "nodepool";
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
      floatService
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

    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
      node_transport = ../../../../lib/node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        # round 4: a third kube node (named after the router so the
        # router keeps 192.168.1.3)
        zeta = {};
        # The foreign router joins NO service instance; inventory
        # membership only gives the test node the clan machine base.
        router = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = {
            alpha.settings.host = "alpha";
            beta.settings.host = "beta";
            zeta.settings.host = "zeta";
          };
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          # Default Round-17 shape: one spine and one Kubernetes leaf;
          # border configuration remains orthogonal on both nodes (D59).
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
                border = {
                  ownedPrefixes = [
                    "172.16.0.0/12"
                    "fd11::/16"
                    "192.0.2.128/28"
                    "fd20:db8:2::/112"
                  ];
                  upstreamPeers = [
                    {
                      address = "192.168.1.3";
                      asn = 65001;
                    }
                    {
                      address = "2001:db8:1::3";
                      asn = 65001;
                    }
                  ];
                };
              };
            };
            leaf.machines = {
              zeta.settings = {
                ipv4 = "192.168.77.3";
                ipv6 = "fd77::3";
                endpoint = "192.168.1.4";
                endpointSources = [
                  {
                    service = "clan-core/internet";
                    instance = "underlay";
                  }
                ];
              };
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
                border = {
                  ownedPrefixes = [
                    "172.16.0.0/12"
                    "fd11::/16"
                    "192.0.2.128/28"
                    "fd20:db8:2::/112"
                  ];
                  upstreamPeers = [
                    {
                      address = "192.168.1.3";
                      asn = 65001;
                    }
                    {
                      address = "2001:db8:1::3";
                      asn = 65001;
                    }
                  ];
                };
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
            machines.zeta = {};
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
        pkgs.bpftools
      ];
      # round 5 (probe G9): the sender-truth source filter (specs DP-S1)
      environment.etc."sender-truth.o".source = pkgs.runCommand "sender-truth-bpf" {nativeBuildInputs = [pkgs.llvmPackages.clang-unwrapped];} ''
        clang -O2 -g -target bpf -I${pkgs.libbpf}/include -I${pkgs.linuxHeaders}/include -c ${../../../../tests/probe/sender-truth.bpf.c} -o $out
      '';
      services.${distro}.images = [(busyboxImage pkgs)];
      systemd.tmpfiles.rules = lib.optionals (!k3s) [(fixtures.rke2ImageLink (busyboxImage pkgs))];
    };
  in {
    alpha = {...}: {
      imports =
        [commonNode]
        ++ fixture [
          "192.168.1.1/24"
          "2001:db8:1::1/64"
        ];
      environment.sessionVariables.KUBECONFIG = "/etc/rancher/${distro}/${distro}.yaml";
      environment.etc."data-plane/probes.json".text = probesJson;
      # Airgap: the workload fixture image (distro + Cilium airgap
      # images come from the service's defaults).
      services.${distro}.images = [httpbinImage];
      systemd.tmpfiles.rules = rke2ImageLinks;
    };
    beta = {...}: {
      imports =
        [commonNode]
        ++ fixture [
          "192.168.1.2/24"
          "2001:db8:1::2/64"
        ];
      # The httpbin DaemonSet schedules on every node — preload the
      # fixture image here too (hermetic).
      services.${distro}.images = [httpbinImage];
      systemd.tmpfiles.rules = rke2ImageLinks;
    };

    zeta = {pkgs, ...}: {
      imports =
        [commonNode]
        ++ fixture [
          "192.168.1.4/24"
          "2001:db8:1::4/64"
        ];
      services.${distro}.images = [httpbinImage];
      systemd.tmpfiles.rules = rke2ImageLinks;
      # round 6 (probe K3 to K5): a host service and a container on a
      # kube node behind an entry address. Docker is installed but not
      # started at boot: K5 starts it late and removes it again.
      environment.etc."edge-server.py".source = ../../../../tests/probe/edge-server.py;
      environment.etc."busybox.tar".source = busyboxImage pkgs;
      environment.systemPackages = [pkgs.python3];
      virtualisation.docker.enable = true;
      systemd.services.docker.wantedBy = lib.mkForce [];
      systemd.sockets.docker.wantedBy = lib.mkForce [];
    };

    # The foreign router (D9 contract fixture): FRR with strict exact-VIP
    # import policy, not part of the fabric or cluster inventory.
    router = {pkgs, ...}: {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = [
            "192.168.1.3/24"
            "2001:db8:1::3/64"
          ];
          withBase = true;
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
        pkgs.tcpdump
        pkgs.nftables
        pkgs.netcat-openbsd
        pkgs.python3
      ];
      services.frr = {
        bgpd.enable = true;
        bfdd.enable = true;
        config = routerFrrConf;
      };
      # The router is a host here (it curls the VIPs itself); forwarding
      # is not part of the fixture.
      networking.firewall.enable = false;
    };
  };

  testScript = ''
    import json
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


    def seconds_until(cmd, limit=120):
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
            for m in [alpha, beta, zeta]:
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
            zeta.wait_for_unit("${agentUnit}.service", timeout=600)

            # --- Bootstrap contract: the bundle was applied by the oneshot ---
            alpha.wait_until_succeeds(
                "systemctl show -p Result --value ${bootstrapUnit} | grep '^success$' >/dev/null",
                timeout=900,
            )
            alpha.succeed("test -f /etc/clan-bootstrap/${distro}/bundle.yaml")
            alpha.wait_until_succeeds("kubectl get ciliumloadbalancerippools | grep dataplane >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumloadbalancerippools | grep '^alpha' >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumloadbalancerippools | grep '^beta' >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumloadbalancerippools | grep ${distro}-fabric >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgpclusterconfigs | grep ${distro}-alpha >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgppeerconfigs | grep ${distro}-alpha-frr >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgpadvertisements | grep ${distro}-alpha-service-vips >/dev/null", timeout=300)
            alpha.wait_until_succeeds("kubectl get ciliumbgpadvertisements | grep ${distro}-beta-node-vips >/dev/null", timeout=300)
            alpha.fail("kubectl get ciliumbgpadvertisements | grep ${distro}-alpha-node-vips >/dev/null")

        with subtest("probe E (round 4): edge ECMP"):
            M = {"alpha": alpha, "beta": beta, "zeta": zeta}
            BORDERS = ["alpha", "beta"]
            NODES = ["alpha", "beta", "zeta"]
            UL = {"alpha": "192.168.1.1", "beta": "192.168.1.2", "zeta": "192.168.1.4"}
            UL6 = {"alpha": "2001:db8:1::1", "beta": "2001:db8:1::2", "zeta": "2001:db8:1::4"}
            FAB4 = {"alpha": "192.168.77.1", "beta": "192.168.77.2", "zeta": "192.168.77.3"}
            VRF_ASN = {"alpha": "4200001001", "beta": "4200001002"}
            C4, C6 = "198.51.100.7", "2001:db8:ff::7"
            CL = f"--interface {C4}"
            CL6 = f"-6 --interface {C6}"
            # entries: what the provider routes to a holder; return table; anchor
            from typing import Any
            ENTRY: dict[str, dict[str, Any]] = {
                "fip": {"v4": ["172.16.1.100/32"], "v6": [], "t": 4401, "a4": "192.168.78.1", "a6": None, "ret6": []},
                "fsub": {"v4": ["172.16.1.112/28"], "v6": ["fd11:1::200/120"], "t": 4402, "a4": "192.168.78.2", "a6": "fd78::2", "ret6": ["fd11:1::200/120"]},
                "home": {"v4": [], "v6": ["2001:db8:5::100/120"], "t": 4403, "a4": None, "a6": "fd78::3", "ret6": ["fd11:1::100/120"]},
            }
            SPOOF = {"fip": (["172.16.1.100/32"], []), "fsub": (["172.16.1.112/28"], ["fd11:1::200/120"]), "home": ([], ["2001:db8:5::/64"])}
            HOLDER = {"fip": "alpha", "fsub": "alpha", "home": "alpha"}
            SPOOF_OFF = set()
            THROW4 = ["192.168.77.0/24", "10.0.0.0/8", "192.168.1.0/24", "172.16.0.0/12", "198.19.0.0/16", "192.0.2.128/28"]
            RET4, RET6, RET_T = "192.168.78.254", "fd78::254", 4400
            THROW6 = ["fd00::/8", "2001:db8:1::/64"]

            def finding(key, detail):
                print(f"FINDING {key}: {detail}")

            def sh(machine, cmd, limit=1500):
                code, out = machine.execute(f"( {cmd} ) 2>&1")
                return f"rc={code} {out.strip()[:limit]}"

            def tried(key, fn):
                try:
                    return fn()
                except Exception as e:
                    finding(f"{key} EXCEPTION", repr(e)[:600])
                    return None

            def put(name, obj):
                alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(obj)}\nEOF")
                return sh(alpha, f"kubectl apply -f /tmp/{name}.json", 600)

            def vty(m, conf):
                m.succeed(f"cat > /tmp/vty.conf <<'EOF'\n{conf}\nEOF")
                return sh(m, "vtysh -f /tmp/vty.conf", 800)

            # --- the cluster and the workload --------------------------------
            alpha.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha node/beta node/zeta --timeout=60s", timeout=600)
            alpha.wait_until_succeeds("kubectl -n kube-system rollout status daemonset/cilium --timeout=60s", timeout=600)
            alpha.succeed("kubectl apply -f /etc/data-plane/probes.json")
            alpha.wait_until_succeeds("kubectl wait --for=condition=Ready pod -l app=httpbin --timeout=60s", timeout=600)

            # --- S0: what is there -------------------------------------------
            asn, cil = {}, {}
            for n, m in M.items():
                asn[n] = m.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()
                nb = json.loads(m.succeed("vtysh -c 'show bgp neighbors ::1 json'") or "{}")
                cil[n] = str(nb.get("::1", {}).get("remoteAs", ""))
                finding(f"S0 {n} links, rules, default, nft tables", sh(m, "ip -br link | awk '{print $1}' | tr '\\n' ' '; echo; ip rule | tr '\\n' ';'; echo; ip route show default; ip -6 route show default; nft list tables | tr '\\n' ' '", 2500))
            finding("S0 asn (node, cilium)", {"node": asn, "cilium": cil})
            finding("S0 cilium config", sh(alpha, "kubectl -n kube-system get cm cilium-config -o json | jq -c '.data | {devices, \"kube-proxy-replacement\", \"enable-host-legacy-routing\", \"bpf-lb-external-clusterip\", \"routing-mode\", \"enable-bpf-masquerade\"}'"))
            finding("S0 forward hooks", sh(alpha, "nft list ruleset | grep -E 'hook (forward|prerouting)|policy drop' | sort | uniq -c | head -n 20", 2000))
            local_re = {n: ("^$" if cil[n] in ("", asn[n]) else f"^{cil[n]}$") for n in NODES}

            # --- backend workload: DaemonSets on labelled nodes --------------
            dss = json.loads(alpha.succeed("kubectl get ds -n default -o json"))["items"]
            tmpl = next(d for d in dss if d["spec"]["template"]["metadata"]["labels"].get("app") == "httpbin")["spec"]["template"]
            tmpl["metadata"]["labels"]["app"] = "edgeweb"
            tmpl["spec"]["nodeSelector"] = {"edge-backend": "yes"}
            tmpl["spec"]["terminationGracePeriodSeconds"] = 5
            finding("W edgeweb", put("edgeweb", {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "edgeweb", "namespace": "default"},
                    "spec": {"selector": {"matchLabels": {"app": "edgeweb"}}, "template": tmpl}}))
            finding("W edgeudp", put("edgeudp", {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "edgeudp", "namespace": "default"},
                    "spec": {"selector": {"matchLabels": {"app": "edgeudp"}}, "template": {
                        "metadata": {"labels": {"app": "edgeudp", "clan.lol/outside": "allow"}},
                        "spec": {"nodeSelector": {"edge-backend": "yes"}, "terminationGracePeriodSeconds": 1,
                                 "containers": [{"name": "u", "image": "busybox:1.36.1", "command": ["udpsvd", "-E", "0.0.0.0", "9000", "cat"]}]}}}}))
            ranges = [C4 + "/32", C6 + "/128", "192.168.1.3/32", "2001:db8:1::3/128", "198.51.100.64/26", "2001:db8:ff::100/120"]

            def svc(name, ips, port, target, app, proto="TCP", dual=True):
                spec = {"type": "LoadBalancer", "loadBalancerClass": "io.cilium/bgp-control-plane", "externalTrafficPolicy": "Local",
                        "selector": {"app": app}, "ports": [{"name": "p", "port": port, "targetPort": target, "protocol": proto}],
                        "loadBalancerSourceRanges": ranges}
                if dual:
                    spec["ipFamilyPolicy"] = "RequireDualStack"
                    spec["ipFamilies"] = ["IPv4", "IPv6"]
                return {"apiVersion": "v1", "kind": "Service", "metadata": {"name": name, "namespace": "default", "labels": {"clan.lol/pool": "${distro}-fabric"},
                        "annotations": {"lbipam.cilium.io/ips": ips}}, "spec": spec}
            finding("W edge-a", put("edge-a", svc("edge-a", "172.16.1.100,fd11:1::101", 80, 8080, "edgeweb")))
            finding("W edge-b", put("edge-b", svc("edge-b", "172.16.1.113,fd11:1::201", 80, 8080, "edgeweb")))
            finding("W edge-u", put("edge-u", svc("edge-u", "172.16.1.115", 9000, 9000, "edgeudp", "UDP", False)))

            def label(node, on=True):
                return sh(alpha, f"kubectl label node {node} edge-backend{'=yes --overwrite' if on else '-'}")

            label("beta")
            label("zeta")
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --field-selector status.phase=Running --no-headers | wc -l) -eq 2", timeout=300)
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeudp --field-selector status.phase=Running --no-headers | wc -l) -eq 2", timeout=300)
            finding("W services", sh(alpha, "kubectl get svc edge-a edge-b edge-u -o wide --no-headers"))

            def pod_nodes():
                out = alpha.succeed("kubectl get pods -l app=edgeweb -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{\"\\n\"}{end}'")
                return dict(ln.split() for ln in out.strip().splitlines() if ln.strip())

            # --- the provider (router) ---------------------------------------
            router.succeed("systemctl stop frr")
            router.succeed(f"ip addr add {C4}/32 dev lo; ip -6 addr add {C6}/128 dev lo")
            MAC = {b: M[b].succeed("cat /sys/class/net/eth1/address").strip() for b in BORDERS}

            def spoof_apply():
                rules = []
                for e, h in HOLDER.items():
                    if e in SPOOF_OFF:
                        continue
                    for p4 in SPOOF[e][0]:
                        rules.append(f"ip saddr {p4} ether saddr != {MAC[h]} counter drop")
                    for p6 in SPOOF[e][1]:
                        rules.append(f"ip6 saddr {p6} ether saddr != {MAC[h]} counter drop")
                conf = ("table inet spoof\ndelete table inet spoof\ntable inet spoof {\n chain in {\n  type filter hook input priority -10; policy accept;\n"
                        + "".join(f"  {r}\n" for r in rules)
                        + "  ip saddr 192.168.77.0/24 counter\n }\n chain pre {\n  type filter hook prerouting priority -10; policy accept;\n  ip daddr 172.16.1.120 counter\n }\n}\n")
                router.succeed(f"cat > /tmp/spoof.nft <<'EOF'\n{conf}EOF")
                router.succeed("nft -f /tmp/spoof.nft")

            def spoof_drops():
                return router.succeed("nft list chain inet spoof in | grep -E 'counter' | sed -E 's/ether saddr != ([0-9a-f:]+)/not-\\1/; s/counter packets ([0-9]+) bytes [0-9]+/=\\1/' | tr -s ' ' | tr '\\n' ';'").strip()

            def spoof_drops_old():
                return router.succeed("nft list table inet spoof | grep -E 'drop|counter' | sed -E 's/.*saddr ([^ ]+).*packets ([0-9]+).*/\\1=\\2/; s/.*daddr ([^ ]+).*packets ([0-9]+).*/to-\\1=\\2/' | tr '\\n' ' '").strip()

            def provider(entry, holder):
                HOLDER[entry] = holder
                for p4 in ENTRY[entry]["v4"]:
                    router.succeed(f"ip route replace {p4} via {UL[holder]} dev eth1")
                for p6 in ENTRY[entry]["v6"]:
                    router.succeed(f"ip -6 route replace {p6} via {UL6[holder]} dev eth1")
                spoof_apply()

            # --- edge setup ---------------------------------------------------
            for b in BORDERS:
                m = M[b]
                steps = [
                    "ip link add edge type vrf table 4300",
                    "ip link set edge up",
                    "ip route add default via 192.168.1.3 dev eth1 onlink vrf edge",
                    "ip -6 route add default via 2001:db8:1::3 dev eth1 onlink vrf edge",
                    "ip rule add pref 1 l3mdev",
                    "ip -6 rule add pref 1 l3mdev",
                    "sysctl -qw net.ipv4.fib_multipath_hash_policy=1 net.ipv6.fib_multipath_hash_policy=1",
                    f"ip route replace {C4}/32 via 192.168.1.3 dev eth1",
                    f"ip -6 route replace {C6}/128 via 2001:db8:1::3 dev eth1",
                    "ip rule add pref 900 iif eth1 to 172.16.1.96/27 lookup 4300",
                    "ip -6 rule add pref 900 iif eth1 to fd11:1::100/120 lookup 4300",
                    "ip -6 rule add pref 900 iif eth1 to fd11:1::200/120 lookup 4300",
                    "ip rule add pref 50 iif eth1 to 10.250.0.0/16 lookup 4300",
                    "ip -6 rule add pref 50 iif eth1 to fd00:250::/32 lookup 4300",
                ]
                done = [(c, sh(m, c)) for c in steps]
                bad = [f"{c} -> {r}" for c, r in done if not r.startswith("rc=0")]
                finding(f"S1 {b} vrf steps failed", bad)
                finding(f"S1 {b} rules", sh(m, "ip rule | tr -s ' \t' ' ' | tr '\n' ';'; ip -6 rule | tr -s ' \t' ' ' | tr '\n' ';'", 2500))
            for m in M.values():
                finding(f"S1 {m.name} open the edge ports", sh(m, "nft add rule inet nixos-fw input-allow udp dport 52000-52199 accept"
                        " && for i in 'ei-*' 'eo-*' edge; do nft add rule inet nixos-fw input-allow iifname \"$i\" tcp dport 179 accept; done; nft list chain inet nixos-fw input-allow | grep -E '179|52000'"))

            RPF = [
                'iifname "eth1" ip daddr 172.16.1.96/27 accept',
                'iifname "eth1" ip6 daddr { 2001:db8:5::100/120, fd11:1::100/120, fd11:1::200/120 } accept',
                'iifname "eo-*" ip saddr 172.16.1.96/27 accept',
                'iifname "eo-*" ip6 saddr { fd11:1::100/120, fd11:1::200/120 } accept',
                'iifname "ei-*" ip daddr 172.16.1.96/27 accept',
                'iifname "ei-*" ip6 daddr { fd11:1::100/120, fd11:1::200/120 } accept',
            ]
            for m in M.values():
                finding(f"S1 {m.name} rpfilter exemptions", sh(m, "nft list chain inet nixos-fw rpfilter-allow >/dev/null && " + " && ".join(f"nft add rule inet nixos-fw rpfilter-allow {r}" for r in RPF) + "; nft list chain inet nixos-fw rpfilter | grep -E 'jump|policy|fib' | tr -s ' ' | tr '\\n' ';'"))

            pairs, i = [], 0
            for b in BORDERS:
                for n in NODES:
                    i += 1
                    pairs.append((b, n, i))

            def tun(i):
                return (f"10.250.{i}.0", f"10.250.{i}.1", f"fd00:250:{i}::1", f"fd00:250:{i}::2")

            def setup_pair(b, n, i):
                v4b, v4n, v6b, v6n = tun(i)
                B, N = M[b], M[n]
                if b == n:
                    eo, ei = "eo-self", "ei-self"
                    B.succeed("ip link add eo-self type veth peer name ei-self && ip link set eo-self master edge")
                else:
                    eo, ei = f"eo-{n}", f"ei-{b}"
                    for m, dev in [(B, eo), (N, ei)]:
                        m.succeed(f"umask 077; wg genkey > /run/{dev}.key; wg pubkey < /run/{dev}.key > /run/{dev}.pub")
                    pb, pn = B.succeed(f"cat /run/{eo}.pub").strip(), N.succeed(f"cat /run/{ei}.pub").strip()
                    allowed_b = ",".join([f"{v4n}/32", f"{v6n}/128", "172.16.1.96/27", "fd11:1::100/120", "fd11:1::200/120"])
                    B.succeed(f"ip link add {eo} type wireguard && wg set {eo} private-key /run/{eo}.key listen-port {52000 + i} peer {pn} endpoint {UL[n]}:{52100 + i} allowed-ips {allowed_b} persistent-keepalive 15 && ip link set {eo} master edge && ip link set {eo} mtu 1420")
                    N.succeed(f"ip link add {ei} type wireguard && wg set {ei} private-key /run/{ei}.key listen-port {52100 + i} peer {pb} endpoint {UL[b]}:{52000 + i} allowed-ips 0.0.0.0/0,::/0 persistent-keepalive 15 && ip link set {ei} mtu 1420")
                B.succeed(f"ip addr add {v4b}/31 dev {eo} && ip addr add {v6b}/126 dev {eo} nodad && ip link set {eo} up")
                N.succeed(f"ip addr add {v4n}/31 dev {ei} && ip addr add {v6n}/126 dev {ei} nodad && ip link set {ei} up")
                if b != n:
                    B.succeed(f"ip addr add fe80::{i}:1/64 dev {eo} nodad")
                    N.succeed(f"ip addr add fe80::{i}:2/64 dev {ei} nodad")
                return eo, ei

            for b, n, i in pairs:
                finding(f"S2 tunnel {b}->{n}", tried(f"S2 {b}->{n}", lambda: setup_pair(b, n, i)))
            for b, n, i in pairs:
                v4b, v4n, v6b, v6n = tun(i)
                finding(f"S2 ping {n}->{b} over the tunnel", sh(M[n], f"ping -c1 -W2 {v4b} >/dev/null && echo v4-ok; ping -6 -c1 -W2 {v6b} >/dev/null && echo v6-ok"))

            v4b, v4n, v6b, v6n = tun(6)
            zeta.execute("rm -f /tmp/d6.pcap; timeout 8 tcpdump -ni ei-beta -c 10 -w /tmp/d6.pcap ip6 >/dev/null 2>&1 &")
            beta.execute("rm -f /tmp/d6.pcap; timeout 8 tcpdump -ni eo-zeta -c 10 -w /tmp/d6.pcap ip6 >/dev/null 2>&1 &")
            time.sleep(1)
            finding("S2 v6 diag zeta->beta ping", sh(zeta, f"ping -6 -c 3 -W 1 {v6b} | tail -n 2; ip -6 addr show dev ei-beta | grep inet6; ip -6 route get {v6b}"))
            time.sleep(8)
            finding("S2 v6 diag zeta pcap", sh(zeta, "tcpdump -nn -r /tmp/d6.pcap 2>/dev/null | head -n 6"))
            finding("S2 v6 diag beta pcap", sh(beta, f"tcpdump -nn -r /tmp/d6.pcap 2>/dev/null | head -n 6; ip -6 addr show dev eo-zeta | grep inet6; ip -6 route show vrf edge | head; ip -6 route get {v6n} vrf edge"))
            finding("S2 v6 diag beta fw drops", sh(beta, "nft list ruleset | grep -E 'counter packets [1-9].*(drop|reject)' | tr -s ' ' | head -n 10", 2000))

            # --- FRR: the border's VRF instance and the backends' sessions ---
            lists = (
                "ip prefix-list EDGE-VIP4 seq 5 permit 172.16.1.96/27 ge 32\n"
                "ipv6 prefix-list EDGE-VIP6 seq 5 permit fd11:1::100/120 ge 128\n"
                "ipv6 prefix-list EDGE-VIP6 seq 10 permit fd11:1::200/120 ge 128\n"
                "ip prefix-list EDGE-ANC4 seq 5 permit 192.168.78.0/24 ge 32\n"
                "ipv6 prefix-list EDGE-ANC6 seq 5 permit fd78::/64 ge 128\n"
                "route-map EDGE-IN4 permit 10\n match ip address prefix-list EDGE-VIP4\nexit\n"
                "route-map EDGE-IN6 permit 10\n match ipv6 address prefix-list EDGE-VIP6\nexit\n"
                "route-map EDGE-OUT4 permit 10\n match ip address prefix-list EDGE-ANC4\nexit\n"
                "route-map EDGE-OUT6 permit 10\n match ipv6 address prefix-list EDGE-ANC6\nexit\n"
                "route-map EDGEB-IN4 permit 10\n match ip address prefix-list EDGE-ANC4\nexit\n"
                "route-map EDGEB-IN6 permit 10\n match ipv6 address prefix-list EDGE-ANC6\nexit\n"
            )

            def border_conf(b):
                c = [f"router bgp {VRF_ASN[b]} vrf edge", f" bgp router-id {FAB4[b]}", " no bgp default ipv4-unicast", " bgp ebgp-requires-policy",
                     " bgp bestpath as-path multipath-relax", " no bgp network import-check"]
                nbr = [tun(i) for bb, n, i in pairs if bb == b]
                for v4b, v4n, v6b, v6n in nbr:
                    c += [f" neighbor {v4n} remote-as external", f" neighbor {v4n} timers 3 9", f" neighbor {v6n} remote-as external", f" neighbor {v6n} timers 3 9"]
                c += [" address-family ipv4 unicast", "  maximum-paths 8"]
                for v4b, v4n, v6b, v6n in nbr:
                    c += [f"  neighbor {v4n} activate", f"  neighbor {v4n} route-map EDGE-IN4 in", f"  neighbor {v4n} route-map EDGE-OUT4 out"]
                c += [" exit-address-family", " address-family ipv6 unicast", "  maximum-paths 8"]
                for v4b, v4n, v6b, v6n in nbr:
                    c += [f"  neighbor {v6n} activate", f"  neighbor {v6n} route-map EDGE-IN6 in", f"  neighbor {v6n} route-map EDGE-OUT6 out"]
                c += [" exit-address-family", "exit"]
                return lists + "\n".join(c)

            def backend_conf(n):
                c = [f"bgp as-path access-list EDGE-LOCAL seq 5 permit {local_re[n]}",
                     "route-map EDGEB-OUT4 permit 10\n match ip address prefix-list EDGE-VIP4\n match as-path EDGE-LOCAL\nexit",
                     "route-map EDGEB-OUT6 permit 10\n match ipv6 address prefix-list EDGE-VIP6\n match as-path EDGE-LOCAL\nexit",
                     f"router bgp {asn[n]}"]
                nbr = [tun(i) for b, nn, i in pairs if nn == n]
                for v4b, v4n, v6b, v6n in nbr:
                    c += [f" neighbor {v4b} remote-as external", f" neighbor {v4b} timers 3 9", f" neighbor {v6b} remote-as external", f" neighbor {v6b} timers 3 9"]
                c += [" address-family ipv4 unicast"]
                for v4b, v4n, v6b, v6n in nbr:
                    c += [f"  neighbor {v4b} activate", f"  neighbor {v4b} route-map EDGEB-IN4 in", f"  neighbor {v4b} route-map EDGEB-OUT4 out"]
                c += [" exit-address-family", " address-family ipv6 unicast"]
                for v4b, v4n, v6b, v6n in nbr:
                    c += [f"  neighbor {v6b} activate", f"  neighbor {v6b} route-map EDGEB-IN6 in", f"  neighbor {v6b} route-map EDGEB-OUT6 out"]
                c += [" exit-address-family", "exit"]
                # every node: replies (and pod egress) to outside go to any border (the shared return anchor)
                # every node: a table per entry, default through the entry's anchor (only the holder announces it)
                for e, d in ENTRY.items():
                    c.append(f"ip route 0.0.0.0/0 blackhole 250 table {d['t']}")
                    c.append(f"ipv6 route ::/0 blackhole 250 table {d['t']}")
                    if d["a4"]:
                        c.append(f"ip route 0.0.0.0/0 {d['a4']} table {d['t']}")
                    if d["a6"]:
                        c.append(f"ipv6 route ::/0 {d['a6']} table {d['t']}")
                return lists + "\n".join(c)

            def anchors(b, entry, on=True):
                d = ENTRY[entry]
                neg = "" if on else "no "
                c = [f"router bgp {VRF_ASN[b]} vrf edge"]
                if d["a4"]:
                    c += [" address-family ipv4 unicast", f"  {neg}network {d['a4']}/32", " exit-address-family"]
                if d["a6"]:
                    c += [" address-family ipv6 unicast", f"  {neg}network {d['a6']}/128", " exit-address-family"]
                return vty(M[b], "\n".join(c) + "\nexit")

            def backend_kernel(n):
                m = M[n]
                cmds = []
                for e, d in ENTRY.items():
                    t = d["t"]
                    cmds += [f"ip route add throw {p} table {t}" for p in THROW4] + [f"ip -6 route add throw {p} table {t}" for p in THROW6]
                    cmds += [f"ip rule add pref 950 from {p} lookup {t}" for p in d["v4"] if e != "home"]
                    cmds += [f"ip -6 rule add pref 950 from {p} lookup {t}" for p in d["ret6"]]
                if n in BORDERS:
                    # the uplink is no Cilium device: the pods' first hop to outside is the self link (a Cilium device)
                    cmds += [f"ip route add throw {p} table {RET_T}" for p in THROW4] + [f"ip -6 route add throw {p} table {RET_T}" for p in THROW6]
                    sv4b, sv4n, sv6b, sv6n = [tun(i) for b, nn, i in pairs if b == n and nn == n][0]
                    # a gateway on the self link: it is a veth (L2), a route without one needs a neighbour for every client
                    cmds += [f"ip route add default via {sv4b} dev ei-self table {RET_T}", f"ip -6 route add default via {sv6b} dev ei-self table {RET_T}"]
                    cmds += [f"ip rule add pref 951 from 10.1.0.0/16 lookup {RET_T}", f"ip -6 rule add pref 951 from fd10:1::/56 lookup {RET_T}"]
                    cmds += ["nft -f /tmp/edgemasq.nft"]
                    m.succeed("cat > /tmp/edgemasq.nft <<'EOF'\ntable inet edgemasq {\n chain post {\n  type nat hook postrouting priority srcnat; policy accept;\n  oifname \"eth1\" ip saddr 10.250.0.0/16 masquerade\n  oifname \"eth1\" ip6 saddr fd00:250::/32 masquerade\n }\n}\nEOF")
                else:
                    # a normal node: its default route is its uplink, and the uplink is a Cilium device
                    cmds += ["ip route replace default via 192.168.1.3 dev eth1", "ip -6 route replace default via 2001:db8:1::3 dev eth1"]
                return sh(m, "; ".join(cmds), 600)

            def holder_route(b, entry, on=True):
                # D2: the holder needs no route of its own (replies arrive in its VRF)
                return f"{b} {entry} {on}: unused"

            devs = alpha.succeed("kubectl -n kube-system get cm cilium-config -o jsonpath='{.data.devices}'").strip()
            finding("S3 zeta: uplink as a Cilium device", put("cnc-zeta", {"apiVersion": "cilium.io/v2", "kind": "CiliumNodeConfig", "metadata": {"name": "zeta-uplink", "namespace": "kube-system"},
                    "spec": {"nodeSelector": {"matchLabels": {"kubernetes.io/hostname": "zeta"}}, "defaults": {"devices": devs + " eth1"}}}))
            alpha.succeed("kubectl -n kube-system delete pod -l k8s-app=cilium --field-selector spec.nodeName=zeta --wait=false")
            alpha.wait_until_succeeds("kubectl -n kube-system rollout status ds/cilium --timeout=20s", timeout=300)
            time.sleep(10)
            finding("S3 zeta cilium devices", sh(alpha, "kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=zeta -o name) -c cilium-agent -- cilium-dbg status --verbose | grep -iE 'Devices' | head -n 1 | cut -c1-300"))
            for n in NODES:
                finding(f"S3 {n} return tables and rules", backend_kernel(n))
            for b in BORDERS:
                finding(f"S3 {b} border FRR", vty(M[b], border_conf(b)))
            for n in NODES:
                finding(f"S3 {n} backend FRR", vty(M[n], backend_conf(n)))
            for e in ENTRY:
                anchors("alpha", e, True)
                holder_route("alpha", e, True)
                provider(e, "alpha")
            # the home router's prefix rewrite (G20 translated): public /120 <-> ULA /120
            alpha.succeed("cat > /tmp/edgenat.nft <<'EOF'\ntable ip6 edgenat {\n chain pre {\n  type nat hook prerouting priority dstnat; policy accept;\n  iifname \"eth1\" ip6 daddr 2001:db8:5::100/120 dnat ip6 prefix to ip6 daddr map { 2001:db8:5::100/120 : fd11:1::100/120 }\n }\n}\nEOF")
            finding("S3 alpha home rewrite", sh(alpha, "nft -f /tmp/edgenat.nft && nft list table ip6 edgenat | grep dnat"))
            time.sleep(15)
            for b in BORDERS:
                finding(f"S4 {b} VRF sessions", sh(M[b], "vtysh -c 'show bgp vrf edge summary' | grep -E '^(10\\.250|fd00)' | tr -s ' ' | cut -d' ' -f1,3,9,10 | tr '\\n' ';'"))
                finding(f"S4 {b} VRF routes", sh(M[b], "ip route show vrf edge; ip -6 route show vrf edge | grep -v fe80", 2000))
            for n in NODES:
                finding(f"S4 {n} anchors and return tables", sh(M[n], "ip route | grep 192.168.78; ip -6 route | grep fd78; for t in 4401 4402 4403; do echo T$t; ip route show table $t | grep -v throw; ip -6 route show table $t | grep -v throw; done", 2000))
                finding(f"S4 {n} cilium devices", sh(alpha, f"kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={n} -o name) -c cilium-agent -- cilium-dbg status --verbose | grep -iE '^ *Devices|Host Routing' | head -n 3"))

            # --- D: where does one request go? --------------------------------
            for n in NODES:
                m = M[n]
                finding(f"D1 {n} table 4401", sh(m, "ip route show table 4401"))
                finding(f"D1 {n} table 4402 v6", sh(m, "ip -6 route show table 4402"))
                finding(f"D1 {n} FRR static", sh(m, "vtysh -c 'show running-config' | grep -E 'table|ip route|ipv6 route'; vtysh -c 'show ip route table 4401' | tail -n 4"))
                finding(f"D1 {n} rules", sh(m, "ip rule | grep -E '950|4401|4402' | tr -s ' \t' ' ' | tr '\n' ';'"))
                finding(f"D1 {n} v6 edge sessions", sh(m, "vtysh -c 'show bgp all summary' | grep -E '^(fd00|10.250)' | tr -s ' ' | tr '\n' ';'"))
                peer6 = next(tun(i)[2] for b, nn, i in pairs if nn == n and b != n)
                finding(f"D1 {n} v6 peer {peer6} detail", sh(m, f"vtysh -c 'show bgp neighbors {peer6}' | grep -iE 'state|reset|connect|reason|nexthop|update-source|Address Family' | head -n 14", 2000))
                finding(f"D1 {n} v6 FRR log", sh(m, "journalctl -u frr --no-pager -o cat | grep -iE 'fd00:250' | tail -n 6", 1500))
                m.succeed("cat > /tmp/trace.nft <<'EOF'\ntable inet ptrace {\n chain pre {\n  type filter hook prerouting priority -350; policy accept;\n  ip saddr 198.51.100.7 meta nftrace set 1\n  ip daddr 198.51.100.7 meta nftrace set 1\n }\n chain out {\n  type filter hook output priority -350; policy accept;\n  ip daddr 198.51.100.7 meta nftrace set 1\n }\n}\nEOF")
                m.succeed("nft -f /tmp/trace.nft")
                m.execute("rm -f /tmp/trace.txt; (timeout 12 nft monitor trace > /tmp/trace.txt 2>&1 &)")
                alpha.execute(f"(timeout 14 kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={n} -o name) -c cilium-agent -- cilium-dbg monitor --type drop > /tmp/cmon-{n}.txt 2>&1 &)")
            cri = "crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock"
            for n in ["beta", "zeta"]:
                pod = alpha.succeed(f"kubectl get pods -l app=edgeweb --field-selector spec.nodeName={n} -o jsonpath='{{.items[0].metadata.name}}'").strip()
                pid = M[n].execute(f"{cri} inspect $({cri} ps -q --label io.kubernetes.pod.name={pod} | head -n 1) | jq -r .info.pid")[1].strip()
                finding(f"D3 {n} pod pid", pid)
                M[n].execute(f"rm -f /tmp/pod.txt; (timeout 14 nsenter -t {pid} -n tcpdump -nn -i any -c 30 'tcp port 8080 or tcp port 80' > /tmp/pod.txt 2>&1 &)")
                alpha.execute(f"(timeout 14 kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={n} -o name) -c cilium-agent -- cilium-dbg monitor -v > /tmp/cev-{n}.txt 2>&1 &)")
            wg0 = {n: M[n].succeed("wg show all transfer | grep -E '^(eo|ei)-' | tr '\t' ' '").strip() for n in NODES}
            time.sleep(3)
            finding("D2 four requests from four ports", sh(router, f"for p in 41001 41002 41003 41004; do curl -s -m 3 {CL} --local-port $p http://172.16.1.100/hostname; echo rc=$?; done"))
            time.sleep(10)
            for n in NODES:
                m = M[n]
                finding(f"D2 {n} wg before", wg0[n])
                finding(f"D2 {n} wg after", sh(m, "wg show all transfer | grep -E '^(eo|ei)-' | tr '\t' ' '"))
                finding(f"D2 {n} trace lines", sh(m, "grep -E 'rule|verdict|policy' /tmp/trace.txt | sed -E 's/trace id [0-9a-f]+ //' | cut -c1-200 | head -n 30", 6000))
                finding(f"D2 {n} trace verdicts", sh(m, "grep -cE 'rule|verdict' /tmp/trace.txt; grep -E 'verdict (drop|reject)|policy drop' /tmp/trace.txt | head -n 6; grep -oE 'iif \"[a-z0-9-]+\" oif \"[a-z0-9-]+\"' /tmp/trace.txt | sort | uniq -c | head -n 8", 2500))
                m.execute("nft delete table inet ptrace")
            for n in ["beta", "zeta"]:
                finding(f"D3 {n} backend pod capture", sh(M[n], "grep -v '^tcpdump\\|^listening\\|^(Promisc' /tmp/pod.txt | head -n 12", 3000))
                finding(f"D3 {n} cilium events for the client", sh(alpha, f"grep -B2 -A2 '198.51.100.7' /tmp/cev-{n}.txt | head -n 40", 5000))
            finding("D3 alpha trace: where the SYN left", sh(alpha, "grep -oE '(iif|oif) \\\"[a-z0-9-]+\\\"' /tmp/trace.txt | sort | uniq -c"))
            finding("D3 zeta route for the reply", sh(zeta, f"ip route get {C4} from 172.16.1.100 iif lo; ip route get {C4} from 172.16.1.100"))
            for n in NODES:
                finding(f"D2 {n} cilium drops", sh(alpha, f"grep -vE '^(Listening|Press)' /tmp/cmon-{n}.txt | head -n 8", 2000))
                finding(f"D2 {n} cilium service .100", sh(alpha, f"kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={n} -o name) -c cilium-agent -- cilium-dbg service list | grep -A3 '172.16.1.100:80'", 1500))

            # --- R: the return design (D2): per-entry tables on every node; Cilium's second lookup by the VIP picks them
            for n in NODES:
                finding(f"R {n} entry tables", sh(M[n], "for t in 4400 4401 4402 4403; do echo T$t; ip route show table $t | grep -v throw; ip -6 route show table $t | grep -v throw; done; ip rule | grep -E '95[01]' | tr -s ' \\t' ' ' | tr '\\n' ';'", 2500))

            # --- H: each backend alone, captures at every hop -----------------
            def count(url="http://172.16.1.100/hostname", n=8, extra=CL):
                out = router.execute(f"for p in $(seq 43001 {43000 + n}); do curl -sf -m 2 {extra} --local-port $p {url} -o /tmp/c.h && tr -d ' \\n{{}}\"' < /tmp/c.h | sed s/hostname:// || echo FAIL; echo; done")[1]
                res = {}
                for ln in out.splitlines():
                    if ln.strip():
                        res[ln.strip()] = res.get(ln.strip(), 0) + 1
                return res
            CAPS = {"beta": ["ei-self", "ei-alpha", "eo-self"], "alpha": ["eo-beta", "eo-zeta", "eth1"], "zeta": ["eth1", "ei-alpha"]}
            for only, off in [("beta", "zeta"), ("zeta", "beta")]:
                label(off, False)
                alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --no-headers | wc -l) -eq 1", timeout=120)
                time.sleep(6)
                for n, devs in CAPS.items():
                    for dev in devs:
                        M[n].execute(f"rm -f /tmp/h-{dev}.txt; (timeout 14 tcpdump -nn -i {dev} -c 20 'host 198.51.100.7 and tcp' > /tmp/h-{dev}.txt 2>&1 &)")
                alpha.execute(f"(timeout 16 kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={only} -o name) -c cilium-agent -- cilium-dbg monitor -v > /tmp/hev.txt 2>&1 &)")
                time.sleep(2)
                finding(f"H {only} alone: 8 requests", count())
                time.sleep(4)
                for n, devs in CAPS.items():
                    for dev in devs:
                        finding(f"H {only} alone: {n} {dev}", sh(M[n], f"grep -E 'IP ' /tmp/h-{dev}.txt | cut -c17-120 | head -n 4", 1500))
                finding(f"H {only} alone: cilium events on {only}", sh(alpha, "grep -B1 -A1 '198.51.100.7' /tmp/hev.txt | grep -vE 'health|4240' | cut -c1-220 | head -n 16", 4000))
                finding(f"H {only} alone: {only} route by the VIP", sh(M[only], f"ip route get {C4} from 172.16.1.100 iif ei-self 2>&1 | head -n 2; ip route get {C4} from 172.16.1.100 iif eth1 2>&1 | head -n 2"))
                label(off)
                alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --field-selector status.phase=Running --no-headers | wc -l) -eq 2", timeout=180)
                time.sleep(6)

            # --- E1: spread, the client's address, one flow one node ---------
            def spread(url, n=40, extra=CL):
                out = router.succeed(f"for i in $(seq 1 {n}); do curl -s --max-time 2 {extra} {url} | tr -d ' \\n{{}}\"' | sed s/hostname://; echo; done")
                pn = pod_nodes()
                count = {}
                for h in out.splitlines():
                    k = pn.get(h, h or "FAIL")
                    count[k] = count.get(k, 0) + 1
                return count

            finding("E1 v4 fip 172.16.1.100 (holder alpha, backends beta zeta)", tried("E1a", lambda: spread("http://172.16.1.100/hostname")))
            finding("E1 v4 fsub 172.16.1.113", tried("E1b", lambda: spread("http://172.16.1.113/hostname")))
            finding("E1 v6 home 2001:db8:5::101 (rewritten to fd11:1::101)", tried("E1c", lambda: spread("http://[2001:db8:5::101]/hostname", extra=CL6)))
            finding("E1 v6 fsub literal fd11:1::201", tried("E1d", lambda: spread("http://[fd11:1::201]/hostname", extra=CL6)))
            finding("E1 origin seen by the backend (v4, v6 home)", sh(router, f"curl -s --max-time 3 {CL} http://172.16.1.100/get | jq -c .origin; curl -s --max-time 3 {CL6} http://[2001:db8:5::101]/get | jq -c .origin"))
            finding("E1 one connection, 10 requests (keep-alive)", sh(router, f"curl -s --max-time 5 {CL} " + " ".join(["http://172.16.1.100/hostname"] * 10) + " | tr -d ' \\n{}\"' | sed 's/hostname:/ /g'"))
            finding("E1 provider anti-spoofing drops", spoof_drops())

            # --- E2: only nodes with a backend --------------------------------
            def nexthops(b, vip):
                return sh(M[b], f"ip route show vrf edge {vip} | grep -c nexthop; ip route show vrf edge {vip} | grep -oE 'dev [a-z-]+' | tr '\\n' ' '")
            finding("E2 alpha paths to .100 (2 backends)", nexthops("alpha", "172.16.1.100"))
            label("zeta", False)
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --no-headers | wc -l) -eq 1", timeout=120)
            time.sleep(6)
            finding("E2 alpha paths to .100 (zeta's backend gone)", nexthops("alpha", "172.16.1.100"))
            finding("E2 spread (beta only)", tried("E2b", lambda: spread("http://172.16.1.100/hostname", 20)))
            label("zeta")
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --field-selector status.phase=Running --no-headers | wc -l) -eq 2", timeout=180)
            time.sleep(8)
            finding("E2 alpha paths to .100 (zeta back)", nexthops("alpha", "172.16.1.100"))

            # --- E3: replies leave by the border (control: zeta loses its entry rule, replies leave by its own uplink)
            finding("E3 drops before the control", spoof_drops())
            zeta.succeed("ip rule del pref 950 from 172.16.1.100/32 lookup 4401")
            finding("E3 control: zeta replies by its own uplink", tried("E3", lambda: spread("http://172.16.1.100/hostname", 20)))
            finding("E3 drops after the control", spoof_drops())
            zeta.succeed("ip rule add pref 950 from 172.16.1.100/32 lookup 4401")
            finding("E3 restored", tried("E3r", lambda: spread("http://172.16.1.100/hostname", 20)))

            # --- E7: MTU, large TCP, UDP --------------------------------------
            finding("E7 1 MB TCP v4 / v6 home", sh(router, f"curl -s --max-time 20 {CL} http://172.16.1.100/bytes/1000000 | wc -c; curl -s --max-time 20 {CL6} http://[2001:db8:5::101]/bytes/1000000 | wc -c"))
            finding("E7 1 MB TCP upload v4", sh(router, f"head -c 1000000 /dev/zero | curl -s --max-time 20 {CL} -X POST --data-binary @- -o /dev/null -w '%{{http_code}}' http://172.16.1.100/post"))
            for size in [64, 1200, 1472, 1472, 3000]:
                finding(f"E7 UDP {size} bytes echoed", sh(router, f"head -c {size} /dev/zero | tr '\\0' a | timeout 5 nc -u -w 2 -s {C4} 172.16.1.115 9000 | wc -c"))
            finding("E7 router's path MTU cache", sh(router, "ip route get 172.16.1.115 from 198.51.100.7 | head -n 3"))

            # --- E8: the border's own backend joins its ECMP set (self link) --
            label("alpha")
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --field-selector status.phase=Running --no-headers | wc -l) -eq 3", timeout=180)
            time.sleep(8)
            finding("E8 alpha paths to .100 (alpha, beta, zeta backends)", nexthops("alpha", "172.16.1.100"))
            finding("E8 spread with the border's own pod", tried("E8", lambda: spread("http://172.16.1.100/hostname", 60)))
            finding("E8 v6 home spread", tried("E8b", lambda: spread("http://[2001:db8:5::101]/hostname", 30, CL6)))

            loop = (
                "PATH=/run/current-system/sw/bin:$PATH\n"
                "for i in $(seq 1 $3); do\n"
                "  [ -e /tmp/$1.stop ] && break\n"
                "  t=$(date +%s.%N | cut -c1-14)\n"
                "  if curl -sf --max-time 1 --interface 198.51.100.7 -o /tmp/$1.h $2; then echo \"ok $t $(tr -d ' \\n{}\"' < /tmp/$1.h | sed s/hostname://)\"; else echo \"bad $t -\"; fi\n"
                "  sleep 0.1\n"
                "done\n"
            )
            router.succeed(f"cat > /tmp/eloop.sh <<'EOF'\n{loop}EOF")

            def loop_run(tag, url, action, n=400, settle=10):
                router.execute(f"systemctl stop {tag} 2>/dev/null; systemctl reset-failed {tag} 2>/dev/null; rm -f /tmp/{tag}.log /tmp/{tag}.stop")
                router.succeed(f"systemd-run --unit={tag} -p StandardOutput=file:/tmp/{tag}.log $(command -v bash) /tmp/eloop.sh {tag} {url} {n}")
                time.sleep(4)
                detail = tried(f"{tag} action", action)
                time.sleep(settle)
                router.succeed(f"touch /tmp/{tag}.stop")
                time.sleep(2)
                router.execute(f"systemctl stop {tag}")
                rows = [ln.split(" ") for ln in router.succeed(f"cat /tmp/{tag}.log").splitlines() if ln.count(" ") == 2]
                spans, cur, nodes = [], None, {}
                pn = pod_nodes()
                for r, t, h in rows:
                    if r == "bad":
                        cur = [float(t), float(t)] if cur is None else [cur[0], float(t)]
                    else:
                        nodes[pn.get(h, h)] = nodes.get(pn.get(h, h), 0) + 1
                        if cur is not None:
                            spans.append(round(cur[1] - cur[0] + 0.1, 1))
                            cur = None
                if cur is not None:
                    spans.append(round(cur[1] - cur[0] + 0.1, 1))
                return {"action": str(detail)[:60], "requests": len(rows), "failed": sum(1 for r in rows if r[0] == "bad"), "fail_spans_s": spans, "served_by": nodes}

            flows = (
                "PATH=/run/current-system/sw/bin:$PATH\n"
                "for i in $(seq 1 $2); do\n"
                "  curl -s --max-time 60 --interface 198.51.100.7 -o /dev/null -w '%{http_code}:%{size_download}\\n' \"$1\" >> /tmp/flows-$3.out &\n"
                "done\n"
                "wait\n"
            )
            router.succeed(f"cat > /tmp/flows.sh <<'EOF'\n{flows}EOF")

            def flow_run(tag, url, count, action, wait_s):
                router.execute(f"systemctl stop {tag} 2>/dev/null; systemctl reset-failed {tag} 2>/dev/null; rm -f /tmp/flows-{tag}.out")
                router.succeed(f"systemd-run --unit={tag} $(command -v bash) /tmp/flows.sh '{url}' {count} {tag}")
                time.sleep(3)
                detail = tried(f"{tag} action", action)
                router.wait_until_succeeds(f"test $(wc -l < /tmp/flows-{tag}.out) -ge {count}", timeout=wait_s)
                res = router.succeed(f"sort /tmp/flows-{tag}.out | uniq -c | tr -s ' ' | tr '\\n' ';'").strip()
                return {"action": detail, "results": res}
            drip = "http://172.16.1.100/drip?duration=9s&numbytes=20&code=200&delay=0s"

            # === round 5 (probe G): what round 4 did not ask ====================
            # state here: every entry on alpha; backends on alpha (self link), beta, zeta
            def cpodname(n):
                return alpha.succeed(f"kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={n} -o name").strip()

            for b in BORDERS:
                M[b].succeed("ip route replace 198.51.100.64/26 via 192.168.1.3 dev eth1; ip -6 route replace 2001:db8:ff::100/120 via 2001:db8:1::3 dev eth1")

            def ctl(m, pat):
                return sh(m, f"(conntrack -L 2>/dev/null || cat /proc/net/nf_conntrack) | grep -c '{pat}'")

            def nft_load(m, name, conf):
                m.succeed(f"cat > /tmp/{name}.nft <<'EOF'\n{conf}EOF")
                return sh(m, f"nft -f /tmp/{name}.nft")

            def counters(m, table):
                return sh(m, f"nft list table {table} | grep counter | sed -E 's/counter packets ([0-9]+) bytes [0-9]+/=\\1/' | tr -s ' ' | tr '\\n' ';'", 1200)

            SELF = {b: [tun(i) for bb, n, i in pairs if bb == b and n == b][0] for b in BORDERS}
            TUN = {(b, n): tun(i) for b, n, i in pairs}

            # --- G2: does the border track entry flows? ------------------------
            finding("G2 alpha conntrack max, count", sh(alpha, "sysctl -n net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_count | tr '\\n' ' '"))
            finding("G2 alpha conntrack entries dst .100 before", ctl(alpha, "dst=172.16.1.100 "))
            finding("G2 40 requests to .100 (tracked)", tried("G2a", lambda: spread("http://172.16.1.100/hostname", 40)))
            finding("G2 alpha conntrack entries dst .100 after 40 requests", ctl(alpha, "dst=172.16.1.100 "))
            finding("G2 alpha conntrack sample", sh(alpha, "(conntrack -L 2>/dev/null || cat /proc/net/nf_conntrack) | grep 'dst=172.16.1.100 ' | head -n 3", 900))
            finding("G2 alpha forward hooks", sh(alpha, "nft list ruleset | grep -E 'hook forward' | tr -s ' ' | tr '\\n' ';'", 900))
            notrack = (
                "table inet edgenotrack\ndelete table inet edgenotrack\ntable inet edgenotrack {\n chain pre {\n  type filter hook prerouting priority raw; policy accept;\n"
                "  iifname \"eth1\" ip daddr 172.16.1.96/27 counter notrack\n"
                "  iifname { \"eo-beta\", \"eo-zeta\", \"eo-alpha\", \"eo-self\", \"edge\" } ip saddr 172.16.1.96/27 counter notrack\n"
                "  iifname \"eth1\" ip6 daddr fd11:1::200/120 counter notrack\n"
                "  iifname { \"eo-beta\", \"eo-zeta\", \"eo-alpha\", \"eo-self\", \"edge\" } ip6 saddr fd11:1::200/120 counter notrack\n }\n}\n"
            )
            finding("G2 alpha notrack table", nft_load(alpha, "edgenotrack", notrack))
            finding("G2 alpha conntrack entries dst .113 before (left over from the round-4 probes)", ctl(alpha, "dst=172.16.1.113 "))
            finding("G2 alpha conntrack entries dst .113 from source port 44xxx before", ctl(alpha, "dst=172.16.1.113 sport=44"))
            finding("G2 40 requests to .113 from source ports 44001 to 44040 (notrack)", sh(router, f"for p in $(seq 44001 44040); do curl -s --max-time 2 {CL} --local-port $p -o /dev/null -w '%{{http_code}} ' http://172.16.1.113/hostname; done | tr ' ' '\\n' | sort | uniq -c | tr '\\n' ';'"))
            finding("G2 alpha conntrack entries dst .113 from source port 44xxx after (notrack)", ctl(alpha, "dst=172.16.1.113 sport=44"))
            finding("G2 alpha prerouting hooks in order", sh(alpha, "nft list hooks ip 2>&1 | sed -n '/prerouting/,/hook input/p' | tr -s ' \\t' ' ' | tr '\\n' ';'", 1500))
            g2b = tried("G2b", lambda: spread("http://172.16.1.113/hostname", 40))
            finding("G2 40 requests to .113 (notrack)", g2b)
            finding("G2 alpha conntrack entries dst .113 after 40 requests (notrack)", ctl(alpha, "dst=172.16.1.113 "))
            finding("G2 alpha conntrack sample for .113 (notrack)", sh(alpha, "(conntrack -L 2>/dev/null || cat /proc/net/nf_conntrack) | grep '172.16.1.113' | head -n 4", 1400))
            finding("G2 alpha: hooks that could track", sh(alpha, "nft list ruleset | grep -E 'hook (prerouting|output) priority' | sort | uniq -c | tr -s ' ' | tr '\\n' ';'; iptables-save -t raw 2>/dev/null | grep -E 'CILIUM|NOTRACK|CT' | head -n 8 | tr '\\n' ';'", 2400))
            finding("G2 v6 fsub with notrack", tried("G2c", lambda: spread("http://[fd11:1::201]/hostname", 20, CL6)))
            finding("G2 v6 home (rewritten, still tracked) with notrack", tried("G2d", lambda: spread("http://[2001:db8:5::101]/hostname", 20, CL6)))
            finding("G2 1 MB TCP and UDP with notrack", sh(router, f"curl -s --max-time 20 {CL} http://172.16.1.113/bytes/1000000 | wc -c; head -c 1200 /dev/zero | tr '\\0' a | timeout 5 nc -u -w 2 -s {C4} 172.16.1.115 9000 | wc -c"))
            finding("G2 notrack counters", counters(alpha, "inet edgenotrack"))
            if not g2b or "FAIL" in g2b:
                finding("G2 notrack removed (it broke the path)", sh(alpha, "nft delete table inet edgenotrack"))

            # --- G1: a forged inside source through an entry address -----------
            finding("G1 logger", put("edgelog", {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "edgelog", "namespace": "default"},
                    "spec": {"selector": {"matchLabels": {"app": "edgelog"}}, "template": {
                        "metadata": {"labels": {"app": "edgelog", "clan.lol/outside": "allow"}},
                        "spec": {"nodeSelector": {"edge-backend": "yes"}, "terminationGracePeriodSeconds": 1,
                                 "containers": [{"name": "u", "image": "busybox:1.36.1", "command": ["udpsvd", "-c", "200", "0.0.0.0", "9001", "sh", "-c", "echo got $(env | grep ADDR | tr '\\n' ' ') >&2"]}]}}}}))
            lsvc: Any = svc("edge-l", "172.16.1.116", 9001, 9001, "edgelog", "UDP", False)
            lpod0 = alpha.succeed("kubectl get pods -l app=edgeweb --field-selector spec.nodeName=beta -o jsonpath='{.items[0].status.podIP}'").strip()
            lsvc["spec"]["loadBalancerSourceRanges"] = ranges + ["192.168.77.3/32", lpod0 + "/32"]
            finding("G1 Service that admits the client, one member and one pod", put("edge-l", lsvc))
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgelog --field-selector status.phase=Running --no-headers | wc -l) -eq 3", timeout=300)
            time.sleep(8)
            router.succeed("cat > /tmp/udpsend.py <<'EOF'\nimport socket\nimport sys\nimport time\nfor p in range(46001, 46013):\n    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)\n    s.bind((sys.argv[1], p))\n    s.sendto(b'x', (sys.argv[2], 9001))\n    s.close()\n    time.sleep(0.2)\nEOF")
            lpod = lpod0
            finding("G1 the Service", sh(alpha, "kubectl get svc edge-l -o wide --no-headers; kubectl get pods -l app=edgelog -o wide --no-headers | tr -s ' ' | cut -d' ' -f1,3,6,7"))
            FORGED = {"client (control)": C4, "member fabric address": "192.168.77.3", "pod address": lpod, "outsider not in the ranges (control)": "192.0.2.99"}

            def logged(src):
                return alpha.succeed(f"kubectl logs -l app=edgelog --prefix --tail=400 2>/dev/null | grep -c 'REMOTEADDR={src}:' || true").strip()

            def forged_round(tag):
                for what, src in FORGED.items():
                    if src != C4:
                        router.succeed(f"ip addr add {src}/32 dev lo")
                    before = logged(src)
                    router.succeed(f"python3 /tmp/udpsend.py {src} 172.16.1.116")
                    time.sleep(3)
                    finding(f"G1 {tag}: 12 datagrams from {what} {src}: logged by the pods", f"{before} -> {logged(src)}")
                    if src != C4:
                        router.succeed(f"ip addr del {src}/32 dev lo")
            finding("G1 logger sample", sh(alpha, "kubectl logs -l app=edgelog --prefix --tail=3 2>&1 | cut -c1-200"))
            forged_round("no border guard")
            finding("G1 logger sample after", sh(alpha, "kubectl logs -l app=edgelog --prefix --tail=4 2>&1 | cut -c1-200"))
            # --- G9: the DP-S1 source filter on the edge tunnels (integration) ---
            import ipaddress

            def st_key(cidr):
                net = ipaddress.ip_network(cidr)
                raw = net.prefixlen.to_bytes(4, "little") + net.network_address.packed
                return " ".join(f"{b:02x}" for b in raw)

            def st_hits(m):
                return sh(m, "bpftool map dump pinned /sys/fs/bpf/stmaps/deny4 | grep -oE '\"value\": [0-9]+|value: ([0-9a-f]{2} ?)+' | tr '\\n' ' '", 600)

            def st_attach(prog):
                for n, m in M.items():
                    devs = m.succeed("ls /sys/class/net | grep '^ei-' | tr '\\n' ' '").split()
                    done = [sh(m, f"bpftool net attach tcx_ingress pinned /sys/fs/bpf/st/{prog} dev {d} prepend") for d in devs]
                    finding(f"G9 {n}: {prog} on {devs}", str(done)[:400] + " | " + sh(m, f"bpftool net show dev {devs[0]} | grep -E 'tcx/ingress' | tr -s ' ' | tr '\\n' ';'; ip -d link show {devs[0]} | grep -oE 'link/[a-z]+|wireguard|veth' | tr '\\n' ' '", 700))

            for n, m in M.items():
                finding(f"G9 {n} load", sh(m, "bpftool prog loadall /etc/sender-truth.o /sys/fs/bpf/st pinmaps /sys/fs/bpf/stmaps && ls /sys/fs/bpf/st | tr '\\n' ' '"))
                for c4 in ["192.168.77.0/24", "10.1.0.0/16"]:
                    m.succeed(f"bpftool map update pinned /sys/fs/bpf/stmaps/deny4 key hex {st_key(c4)} value hex 00 00 00 00 00 00 00 00")
            st_attach("st_tcx")
            forged_round("the round-2 filter (reads an Ethernet header) on the edge tunnels")
            for n, m in M.items():
                finding(f"G9 {n} hits (Ethernet-header filter)", st_hits(m))
            st_attach("st_tcx_net")
            forged_round("the network-header filter too (both attached) on the edge tunnels")
            for n, m in M.items():
                finding(f"G9 {n} hits (network-header filter)", st_hits(m))
            finding("G9 spread with the filter on every edge tunnel (control)", tried("G9c", lambda: spread("http://172.16.1.100/hostname", 30)))
            finding("G9 v6 and UDP with the filter (control)", str(tried("G9d", lambda: spread("http://[fd11:1::201]/hostname", 15, CL6))) + " " + sh(router, f"head -c 1200 /dev/zero | tr '\\0' a | timeout 5 nc -u -w 2 -s {C4} 172.16.1.115 9000 | wc -c"))
            for m in M.values():
                for c4 in ["192.168.77.0/24", "10.1.0.0/16"]:
                    m.succeed(f"bpftool map delete pinned /sys/fs/bpf/stmaps/deny4 key hex {st_key(c4)}")
            finding("G9 the deny set emptied (the filter stays attached): the forged sources pass again, so the border guard is judged alone", "ok")

            guard = (
                "table inet edgeguard\ndelete table inet edgeguard\ntable inet edgeguard {\n chain pre {\n  type filter hook prerouting priority -310; policy accept;\n"
                "  iifname \"eth1\" ip daddr 172.16.1.96/27 ip saddr { 192.168.77.0/24, 10.0.0.0/8, 172.16.0.0/12, 198.19.0.0/16 } counter drop\n"
                "  iifname \"eth1\" ip6 daddr { fd11:1::100/120, fd11:1::200/120, 2001:db8:5::100/120 } ip6 saddr fd00::/8 counter drop\n }\n}\n"
            )
            finding("G1 alpha border guard", nft_load(alpha, "edgeguard", guard))
            forged_round("border guard")
            finding("G1 border guard counters", counters(alpha, "inet edgeguard"))
            finding("G1 spread with the guard (control)", tried("G1c", lambda: spread("http://172.16.1.100/hostname", 20)))

            # --- G6: resilient next-hop group on the border ---------------------
            nh = {"beta": (900011, TUN[("alpha", "beta")][1], "eo-beta"), "zeta": (900012, TUN[("alpha", "zeta")][1], "eo-zeta"), "alpha": (900013, SELF["alpha"][1], "eo-self")}
            for n, (i, gw, dev) in nh.items():
                finding(f"G6 nexthop {n}", sh(alpha, f"ip nexthop add id {i} via {gw} dev {dev}"))
            RES = "type resilient buckets 128 idle_timer 60 unbalanced_timer 0"
            finding("G6 resilient group", sh(alpha, f"ip nexthop add id 900100 group 900011/900012/900013 {RES}; ip nexthop add id 900101 group 900011/900012/900013; ip nexthop show | tr '\\n' ';'", 900))
            g6code = alpha.execute("ip route add 172.16.1.100/32 nhid 900100 table 4299 && ip rule add pref 890 iif eth1 to 172.16.1.100 lookup 4299")[0]
            RT = "table 4299" if g6code == 0 else "table 4300 metric 1"
            RTS = RT.split(" metric")[0]
            if g6code != 0:
                finding("G6 a table outside the VRF refused the group; route in the VRF table instead", sh(alpha, f"ip route add 172.16.1.100/32 nhid 900100 {RT}"))
            finding("G6 route", sh(alpha, f"ip route show {RTS} | grep 172.16.1.100; ip route get 172.16.1.100 from 198.51.100.7 iif eth1"))
            finding("G6 spread over the resilient group", tried("G6s", lambda: spread("http://172.16.1.100/hostname", 60)))
            finding("G6 buckets per nexthop", sh(alpha, "ip nexthop bucket show id 900100 | grep -oE 'nhid [0-9]+' | sort | uniq -c | tr '\\n' ';'"))
            finding("G6 resilient: 24 flows, nothing changes (control)", flow_run("g6c", drip, 24, lambda: "none", 120))
            finding("G6 resilient: 24 flows, zeta leaves the group (its pod stays)", flow_run("g6a", drip, 24, lambda: sh(alpha, f"ip nexthop replace id 900100 group 900011/900013 {RES}"), 120))
            finding("G6 buckets per nexthop after the leave", sh(alpha, "ip nexthop bucket show id 900100 | grep -oE 'nhid [0-9]+' | sort | uniq -c | tr '\\n' ';'"))
            finding("G6 resilient: 24 flows, zeta joins the group", flow_run("g6b", drip, 24, lambda: sh(alpha, f"ip nexthop replace id 900100 group 900011/900012/900013 {RES}"), 120))
            time.sleep(3)
            finding("G6 buckets per nexthop after the join, flows ended", sh(alpha, "ip nexthop bucket show id 900100 | grep -oE 'nhid [0-9]+' | sort | uniq -c | tr '\\n' ';'"))
            finding("G6 switch to the plain group", sh(alpha, f"ip route replace 172.16.1.100/32 nhid 900101 {RT}; ip route show {RTS} | grep 172.16.1.100"))
            finding("G6 plain: 24 flows, nothing changes (control)", flow_run("g6f", drip, 24, lambda: "none", 120))
            finding("G6 plain: 24 flows, zeta leaves the group (its pod stays)", flow_run("g6d", drip, 24, lambda: sh(alpha, "ip nexthop replace id 900101 group 900011/900013"), 120))
            finding("G6 plain: 24 flows, zeta joins the group", flow_run("g6e", drip, 24, lambda: sh(alpha, "ip nexthop replace id 900101 group 900011/900012/900013"), 120))
            finding("G6 cleanup", sh(alpha, f"ip rule del pref 890; ip route del 172.16.1.100/32 {RT}; ip nexthop del id 900100; ip nexthop del id 900101; for i in 900011 900012 900013; do ip nexthop del id $i; done; ip nexthop show | wc -l"))

            # --- G4: path MTU discovery through the border's ECMP ---------------
            router.succeed(
                "ip netns add cl && ip link add cl0 type veth peer name cl1 netns cl && ip addr add 198.51.100.65/26 dev cl0 && ip -6 addr add 2001:db8:ff::101/120 dev cl0 nodad && ip link set cl0 up"
                " && ip netns exec cl ip link set lo up && ip netns exec cl ip link set cl1 up"
                " && for i in 71 72 73 74 75 76; do ip netns exec cl ip addr add 198.51.100.$i/26 dev cl1; ip netns exec cl ip -6 addr add 2001:db8:ff::1$i/120 dev cl1 nodad; done"
                " && ip netns exec cl ip route add default via 198.51.100.65 && ip netns exec cl ip -6 route add default via 2001:db8:ff::101"
                " && sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1"
            )
            router.succeed("cat > /tmp/icmpcount.nft <<'EOF'\ntable inet icmpcount {\n chain out {\n  type filter hook output priority 0; policy accept;\n  icmp type destination-unreachable icmp code 4 counter\n  icmpv6 type packet-too-big counter\n }\n}\nEOF")
            router.succeed("nft -f /tmp/icmpcount.nft")

            def limit(i):
                router.succeed(f"ip route replace 198.51.100.{i}/32 dev cl0 mtu 1300 && ip -6 route replace 2001:db8:ff::1{i}/128 dev cl0 mtu 1300")

            def downloads(i, count=9, v6=False):
                src = f"2001:db8:ff::1{i}" if v6 else f"198.51.100.{i}"
                url = "http://[fd11:1::201]/bytes/300000" if v6 else "http://172.16.1.100/bytes/300000"
                out = router.execute(f"for p in $(seq 47001 {47000 + count}); do ip netns exec cl curl -s --max-time 6 --interface {src} --local-port $p -o /dev/null -w '%{{size_download}} ' {url}; done")[1].split()
                return {"complete": sum(1 for s in out if s == "300000"), "of": count, "sizes": sorted(set(out))[:6], "router icmp": counters(router, "inet icmpcount")}

            finding("G4 control, no small hop: v4", downloads(71))
            finding("G4 control, no small hop: v6", downloads(71, v6=True))
            finding("G4 the client's SYN and the backend's packets (capture at the router)", sh(router, "(timeout 6 tcpdump -nn -i cl0 -c 6 'tcp[tcpflags] & tcp-syn != 0 or greater 1300' 2>/dev/null &) ; sleep 1; ip netns exec cl curl -s --max-time 4 --interface 198.51.100.71 -o /dev/null http://172.16.1.100/bytes/100000; sleep 5", 1500))
            for n in ["alpha", "beta"]:
                label(n, False)
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --no-headers | wc -l) -eq 1", timeout=120)
            time.sleep(8)
            limit(72)
            alpha.execute(f"(timeout 40 kubectl -n kube-system exec {cpodname('zeta')} -c cilium-agent -- cilium-dbg monitor --type drop > /tmp/g4-drop.txt 2>&1 &)")
            time.sleep(2)
            finding("G4 a 1300 hop, one backend (zeta): v4", downloads(72, 5))
            finding("G4 a 1300 hop, one backend (zeta): v6", downloads(72, 5, v6=True))
            finding("G4 zeta cilium drops", sh(alpha, "grep -vE '^(Listening|Press)' /tmp/g4-drop.txt | grep -iE 'icmp|198.51.100|2001:db8:ff' | cut -c1-220 | head -n 8", 2400))
            zpod = alpha.succeed("kubectl get pods -l app=edgeweb --field-selector spec.nodeName=zeta -o jsonpath='{.items[0].metadata.name}'").strip()
            zpid = zeta.execute(f"{cri} inspect $({cri} ps -q --label io.kubernetes.pod.name={zpod} | head -n 1) | jq -r .info.pid")[1].strip()
            finding("G4 zeta's pod: learned path MTU", sh(zeta, f"nsenter -t {zpid} -n ip route get 198.51.100.72; nsenter -t {zpid} -n ip -6 route get 2001:db8:ff::172; nsenter -t {zpid} -n ip link show eth0 | grep -o 'mtu [0-9]*'", 900))
            for n in ["alpha", "beta"]:
                label(n)
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --field-selector status.phase=Running --no-headers | wc -l) -eq 3", timeout=180)
            time.sleep(10)
            limit(73)
            finding("G4 a 1300 hop, three backends, L4 hash: v4", downloads(73))
            finding("G4 a 1300 hop, three backends, L4 hash: v6", downloads(73, v6=True))
            dup = "table ip edgepmtu\ndelete table ip edgepmtu\ntable ip edgepmtu {\n chain pre {\n  type filter hook prerouting priority -150; policy accept;\n"
            dup6 = "table ip6 edgepmtu\ndelete table ip6 edgepmtu\ntable ip6 edgepmtu {\n chain pre {\n  type filter hook prerouting priority -150; policy accept;\n"
            for n, (i, gw, dev) in nh.items():
                gw6 = (SELF["alpha"] if n == "alpha" else TUN[("alpha", n)])[3]
                dup += f"  iifname \"eth1\" ip daddr 172.16.1.96/27 icmp type destination-unreachable icmp code 4 counter dup to {gw} device \"{dev}\"\n"
                dup6 += f"  iifname \"eth1\" ip6 daddr fd11:1::200/120 icmpv6 type packet-too-big counter dup to {gw6} device \"{dev}\"\n"
            finding("G4 alpha: copy 'too big' errors to every backend", nft_load(alpha, "edgepmtu", dup + " }\n}\n") + " " + nft_load(alpha, "edgepmtu6", dup6 + " }\n}\n"))
            limit(74)
            finding("G4 a 1300 hop, three backends, errors copied: v4", downloads(74))
            finding("G4 a 1300 hop, three backends, errors copied: v6", downloads(74, v6=True))
            finding("G4 copy counters", counters(alpha, "ip edgepmtu") + " " + counters(alpha, "ip6 edgepmtu"))
            alpha.execute("nft delete table ip edgepmtu; nft delete table ip6 edgepmtu")
            finding("G4 alpha: L3 hash (policy 0)", sh(alpha, "sysctl -w net.ipv4.fib_multipath_hash_policy=0 net.ipv6.fib_multipath_hash_policy=0 | tr '\\n' ' '"))
            limit(75)
            finding("G4 a 1300 hop, three backends, L3 hash: v4", downloads(75))
            finding("G4 a 1300 hop, three backends, L3 hash: v6", downloads(75, v6=True))
            finding("G4 L3 hash: spread of one client", tried("G4s", lambda: spread("http://172.16.1.100/hostname", 30)))
            alpha.succeed("sysctl -qw net.ipv4.fib_multipath_hash_policy=1 net.ipv6.fib_multipath_hash_policy=1")
            clamp = (
                "table inet edgemss\ndelete table inet edgemss\ntable inet edgemss {\n chain fw {\n  type filter hook forward priority mangle; policy accept;\n"
                "  iifname \"eth1\" ip daddr 172.16.1.96/27 tcp flags syn tcp option maxseg size set 1240 counter\n"
                "  iifname \"eth1\" ip6 daddr fd11:1::200/120 tcp flags syn tcp option maxseg size set 1220 counter\n }\n}\n"
            )
            finding("G4 alpha: clamp the client's MSS to 1240 / 1220", nft_load(alpha, "edgemss", clamp))
            limit(76)
            finding("G4 a 1300 hop, three backends, L4 hash, MSS clamped at the border: v4", downloads(76))
            finding("G4 a 1300 hop, three backends, L4 hash, MSS clamped at the border: v6", downloads(76, v6=True))
            finding("G4 clamp counters", counters(alpha, "inet edgemss"))
            alpha.execute("nft delete table inet edgemss")

            # --- G3: a backend dies hard (no goodbye) ---------------------------
            zeta.succeed("cat > /tmp/dead.nft <<'EOF'\ntable inet dead {\n chain pre {\n  type filter hook prerouting priority -500; policy accept;\n  iifname \"eth1\" counter drop\n }\n chain post {\n  type filter hook postrouting priority 500; policy accept;\n  oifname \"eth1\" counter drop\n }\n}\nEOF")

            def cut_off(seconds):
                # the driver's block() does not cut this NIC: drop everything on the uplink instead
                zeta.succeed("nft -f /tmp/dead.nft")
                time.sleep(seconds)
                out = zeta.succeed("nft list table inet dead | grep -oE 'packets [0-9]+' | tr '\\n' ' '; nft delete table inet dead").strip()
                return f"zeta cut off for {seconds} s (dropped: {out})"

            # --- G7: a border that sends what it should not (a compromised or misconfigured border)
            zt = TUN[("alpha", "zeta")]
            zpodip = alpha.succeed("kubectl get pods -l app=edgeweb --field-selector spec.nodeName=zeta -o jsonpath='{.items[0].status.podIP}'").strip()
            ptmpl = json.loads(json.dumps(tmpl))
            ptmpl["metadata"]["labels"]["app"] = "edgeplain"
            ptmpl["metadata"]["labels"].pop("clan.lol/outside", None)
            finding("G7 a workload without the outside label", put("edgeplain", {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "edgeplain", "namespace": "default"},
                    "spec": {"selector": {"matchLabels": {"app": "edgeplain"}}, "template": ptmpl}}))
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeplain --field-selector status.phase=Running --no-headers | wc -l) -eq 3", timeout=300)
            time.sleep(6)
            plain = alpha.succeed("kubectl get pods -l app=edgeplain --field-selector spec.nodeName=zeta -o jsonpath='{.items[0].status.podIP}'").strip()
            finding("G7 pod labels (edgeweb, edgeplain)", sh(alpha, "kubectl get pods -l 'app in (edgeweb,edgeplain)' --field-selector spec.nodeName=zeta -o jsonpath='{range .items[*]}{.metadata.labels}{\"\\n\"}{end}'", 900))
            finding("G7 the border widens its own allowed-ips (a compromised border can)", sh(alpha, "wg set eo-zeta peer $(wg show eo-zeta peers) allowed-ips 0.0.0.0/0,::/0; wg show eo-zeta allowed-ips | cut -f2"))
            cip = alpha.succeed("kubectl get svc edge-a -o jsonpath='{.spec.clusterIP}'").strip()
            for what, dst, port in [("zeta's public backend pod (labelled outside=allow)", zpodip, 8080), ("zeta's unlabelled pod", plain, 8080), ("a ClusterIP", cip, 80), ("zeta's fabric address, the kubelet", FAB4["zeta"], 10250), ("zeta's fabric address, ssh", FAB4["zeta"], 22)]:
                alpha.execute(f"ip route replace {dst}/32 via {zt[1]} dev eo-zeta table 4300")
                finding(f"G7 the border sends into the edge tunnel to {what} {dst}:{port}", sh(alpha, f"ip vrf exec edge curl -sk -o /dev/null --max-time 3 --interface eo-zeta -w '%{{http_code}} %{{errormsg}}' http://{dst}:{port}/ | cut -c1-80"))
                alpha.execute(f"ip route del {dst}/32 table 4300")
            alpha.execute(f"ip route replace 172.16.1.113/32 via {zt[1]} dev eo-zeta table 4299; ip rule add pref 889 oif eo-zeta to 172.16.1.113 lookup 4299")
            finding("G7 control: the border reaches the entry address the same way", sh(alpha, "ip vrf exec edge curl -s --max-time 3 --interface eo-zeta http://172.16.1.113/hostname | cut -c1-60"))
            alpha.execute("ip rule del pref 889; ip route flush table 4299")
            finding("G7 allowed-ips restored", sh(alpha, f"wg set eo-zeta peer $(wg show eo-zeta peers) allowed-ips {zt[1]}/32,{zt[3]}/128,172.16.1.96/27,fd11:1::100/120,fd11:1::200/120; wg show eo-zeta allowed-ips | cut -f2"))

            # --- G8: a backend's Cilium agent restarts --------------------------
            def agent_restart():
                alpha.succeed("kubectl -n kube-system delete pod -l k8s-app=cilium --field-selector spec.nodeName=zeta --wait=false")
                rows = []
                for sec in range(0, 30, 3):
                    rows.append(f"t+{sec}s paths=" + alpha.succeed("ip route show vrf edge 172.16.1.113 | grep -c nexthop || true").strip())
                    time.sleep(3)
                return " ".join(rows)

            finding("G8 zeta's Cilium agent restarts under traffic", loop_run("g8a", "http://172.16.1.113/hostname", agent_restart, 600, 10))
            alpha.wait_until_succeeds("kubectl -n kube-system rollout status ds/cilium --timeout=20s", timeout=300)
            time.sleep(10)
            finding("G8 24 flows while zeta's agent restarts", flow_run("g8b", "http://172.16.1.113/drip?duration=9s&numbytes=20&code=200&delay=0s", 24, lambda: alpha.succeed("kubectl -n kube-system delete pod -l k8s-app=cilium --field-selector spec.nodeName=zeta --wait=false").strip(), 120))
            alpha.wait_until_succeeds("kubectl -n kube-system rollout status ds/cilium --timeout=20s", timeout=300)
            time.sleep(15)
            finding("G8 spread after the restarts", tried("G8s", lambda: spread("http://172.16.1.113/hostname", 30)))

            finding("G3 paths before", nexthops("alpha", "172.16.1.113"))
            finding("G3 zeta cut off, edge sessions with timers 3 9", loop_run("g3a", "http://172.16.1.113/hostname", lambda: cut_off(14), 600, 14))
            time.sleep(25)
            finding("G3 paths after zeta is back", nexthops("alpha", "172.16.1.113"))
            for m in M.values():
                sh(m, "for i in 'ei-*' 'eo-*' edge; do nft add rule inet nixos-fw input-allow iifname \"$i\" udp dport { 3784, 4784 } accept; done")
            zb = TUN[("alpha", "zeta")]
            finding("G3 zeta's BGP instances and edge neighbours", sh(zeta, "vtysh -c 'show running-config' | grep -nE '^router bgp|neighbor (10.250|fd00:250).* remote-as' | tr '\\n' ';'", 900))
            zasn = zeta.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()
            zres = vty(zeta, f"router bgp {zasn}\n neighbor {zb[0]} bfd\n neighbor {zb[2]} bfd\nexit")
            finding("G3 BFD on zeta's sessions to alpha", zres.replace("\n", " | ")[:700])
            if zres.startswith("rc=0"):
                finding("G3 BFD on alpha's sessions to zeta", vty(alpha, f"router bgp {VRF_ASN['alpha']} vrf edge\n neighbor {zb[1]} bfd\n neighbor {zb[3]} bfd\nexit").replace("\n", " | ")[:400])
            time.sleep(12)
            finding("G3 alpha BFD peers", sh(alpha, f"vtysh -c 'show bfd peers brief' | grep -E '10.250|fd00:250' | head -n 6; vtysh -c 'show bgp vrf edge neighbors {zb[1]}' | grep -iE 'bfd|Detect' | head -n 4", 1500))
            finding("G3 zeta cut off, edge sessions with BFD", loop_run("g3b", "http://172.16.1.113/hostname", lambda: cut_off(14), 600, 14))
            time.sleep(25)
            finding("G3 paths after zeta is back (BFD)", nexthops("alpha", "172.16.1.113"))
            finding("G3 spread at the end", tried("G3s", lambda: spread("http://172.16.1.113/hostname", 30)))

            # === round 6 (probe K): host services on a kube node ===============
            # K1, K2 and K6 are the G3, G4, G1/G7/G8/G9 steps above, now on
            # Cilium 1.20.5 and without `timers delayopen` (run-k.md).
            finding("K0 versions", sh(alpha, "kubectl -n kube-system get ds cilium -o jsonpath='{.spec.template.spec.containers[0].image}'; echo; vtysh -c 'show version' | head -n 1; grep -c delayopen /etc/frr/frr.conf || true"))
            HV, DV = "172.16.1.104", "172.16.1.105"
            zasn6 = zeta.succeed("vtysh -c 'show running-config' | awk '/^router bgp/{print $3; exit}'").strip()
            zeta.succeed("cat > /tmp/k3diag.nft <<'EOF'\ntable inet k3diag {\n chain pre {\n  type filter hook prerouting priority -400; policy accept;\n"
                         "  iifname \"ei-*\" ip daddr { 172.16.1.104, 172.16.1.105 } counter comment \"arrives\"\n }\n"
                         " chain inp {\n  type filter hook input priority 10; policy accept;\n  iifname \"ei-*\" ip daddr 172.16.1.104 counter comment \"past-the-input-hooks\"\n }\n"
                         " chain out {\n  type filter hook output priority 10; policy accept;\n"
                         "  ip saddr 172.16.1.104 oifname \"ei-*\" counter comment \"reply-by-the-tunnel\"\n  ip saddr 172.16.1.104 oifname != \"ei-*\" counter comment \"reply-elsewhere\"\n }\n}\nEOF")

            def k3diag():
                return sh(zeta, "nft list table inet k3diag | grep -oE 'packets [0-9]+ bytes [0-9]+ comment \"[a-z-]+\"' | sed -E 's/packets ([0-9]+) bytes [0-9]+ comment \"([a-z-]+)\"/\\2=\\1/' | tr '\\n' ' '")

            def drop_counters(m):
                return sh(m, "nft list ruleset | grep -E 'counter packets [1-9].*(drop|reject)' | tr -s ' ' | head -n 12 | tr '\\n' ';'", 2500)

            def host_requests(vip, n=6, port=80):
                out = router.execute(f"for i in $(seq 1 {n}); do curl -s --max-time 2 {CL} http://{vip}:{port}/ || echo FAIL; done")[1]
                return " | ".join(sorted(set(out.strip().splitlines())))[:400] + f" ({sum(1 for line in out.splitlines() if 'FAIL' not in line)} of {n})"

            # --- K3: a systemd service on a kube node, behind an entry address -
            k3 = [
                "ip link add edge0 type dummy 2>/dev/null || true",
                "ip link set edge0 up",
                f"ip addr replace {HV}/32 dev edge0",
                f"ip rule add pref 950 from {HV} lookup 4401",
                f"nft add rule inet nixos-fw input-allow iifname \"ei-*\" ip daddr {HV} tcp dport 80 accept",
                f"nft add rule inet nixos-fw input-allow iifname \"ei-*\" ip daddr {HV} udp dport 9000 accept",
                "nft -f /tmp/k3diag.nft",
                f"systemd-run --unit=k3web python3 /etc/edge-server.py zeta-host {HV} 80 9000",
            ]
            finding("K3 zeta: the address on edge0, the reply rule, the firewall rows, the service", sh(zeta, " && ".join(k3)))
            zeta.wait_until_succeeds(f"curl -s --max-time 2 http://{HV}/ | grep zeta-host >/dev/null", timeout=60)
            finding("K3 zeta FRR: announce the connected entry address on the edge sessions", vty(zeta, "\n".join([
                f"ip prefix-list K3-HOST seq 5 permit {HV}/32",
                "route-map K3-HOST permit 10\n match ip address prefix-list K3-HOST\nexit",
                "bgp as-path access-list EDGE-LOCAL seq 10 permit ^$",
                f"router bgp {zasn6}\n address-family ipv4 unicast\n  redistribute connected route-map K3-HOST\n exit-address-family\nexit"])))
            router.succeed(f"ip route replace {HV}/32 via {UL['alpha']} dev eth1")
            time.sleep(10)
            finding("K3 alpha paths to the host entry", nexthops("alpha", HV))
            finding("K3 zeta: is edge0 a Cilium device; programs on ei-alpha", sh(alpha, f"kubectl -n kube-system exec {cpodname('zeta')} -c cilium-agent -- cilium-dbg status --verbose 2>&1 | grep -iE '^ *(devices|Host Routing|KubeProxyReplacement)' | head -n 4") + " | " + sh(zeta, "bpftool net show dev ei-alpha 2>/dev/null | tr -s ' ' | tr '\\n' ';'"))
            drops_before = drop_counters(zeta)
            alpha.execute(f"rm -f /tmp/k3-drop.txt; (timeout 14 kubectl -n kube-system exec {cpodname('zeta')} -c cilium-agent -- cilium-dbg monitor --type drop > /tmp/k3-drop.txt 2>&1 &)")
            time.sleep(2)
            finding("K3 TCP from the outside client to the host service (6 requests)", host_requests(HV))
            finding("K3 UDP from the outside client to the host service", sh(router, f"echo x | timeout 5 nc -u -w 2 -s {C4} {HV} 9000"))
            time.sleep(10)
            finding("K3 zeta counters", k3diag())
            finding("K3 zeta drop counters before / after", drops_before + " || " + drop_counters(zeta))
            finding("K3 cilium drops on zeta", sh(alpha, f"grep -vE '^(Listening|Press)' /tmp/k3-drop.txt | grep -E '{HV}' | cut -c1-220 | head -n 6", 1400))
            k3ok = "zeta-host 198.51.100.7" in host_requests(HV, 3)
            finding("K3 verdict input", {"answers with the client address kept": k3ok})
            if not k3ok:
                zeta.execute("rm -f /tmp/k3.pcap; (timeout 8 tcpdump -U -ni ei-alpha -c 20 -w /tmp/k3.pcap host 172.16.1.104 >/dev/null 2>&1 &)")
                time.sleep(1)
                host_requests(HV, 2)
                time.sleep(8)
                finding("K3 capture on zeta's ei-alpha", sh(zeta, "tcpdump -nn -r /tmp/k3.pcap 2>/dev/null | head -n 10", 1500))
                finding("K3 zeta route for the reply", sh(zeta, f"ip route get {C4} from {HV} iif lo; ip route get {HV} from {C4} iif ei-alpha"))

            # --- K4: one entry address and port claimed twice ----------------
            # .113:80 is the Kubernetes Service edge-b; a host socket on zeta
            # binds the same address and port. Print only.
            k4 = tried("K4 setup", lambda: sh(zeta, " && ".join([
                "ip addr replace 172.16.1.113/32 dev edge0",
                "nft add rule inet nixos-fw input-allow iifname \"ei-*\" ip daddr 172.16.1.113 tcp dport 80 accept",
                "systemd-run --unit=k4web python3 /etc/edge-server.py zeta-host-k4 172.16.1.113 80 9010",
                "sleep 3", "ss -Hltn 'sport = :80' | tr -s ' ' | tr '\\n' ';'"])))
            finding("K4 zeta: a host socket on the Service's entry address and port", k4)
            finding("K4 who answers 172.16.1.113:80 (30 requests)", tried("K4a", lambda: spread("http://172.16.1.113/hostname", 30)))
            finding("K4 raw answers", sh(router, f"for i in $(seq 1 8); do curl -s --max-time 2 {CL} http://172.16.1.113/ | head -c 60; echo; done | sort | uniq -c | tr -s ' ' | tr '\\n' ';'"))
            finding("K4 from zeta itself", sh(zeta, "curl -s --max-time 2 http://172.16.1.113/ | head -c 80"))
            zeta.execute("systemctl stop k4web; ip addr del 172.16.1.113/32 dev edge0")
            finding("K4 after the host socket is gone (control)", tried("K4c", lambda: spread("http://172.16.1.113/hostname", 20)))

            # --- K5: a Docker container on a kube node behind an entry address -
            if k3ok:
                before = tried("K5 pods through zeta before Docker", lambda: spread("http://172.16.1.100/hostname", 20))
                finding("K5 pods before Docker (control)", before)
                k5 = [
                    "systemctl start docker.service",
                    "docker load -i /etc/busybox.tar",
                    f"ip addr replace {DV}/32 dev edge0",
                    f"docker run -d --name k5 -p {DV}:80:8080 busybox:1.36.1 sh -c 'mkdir -p /w && echo zeta-docker > /w/index.html && exec httpd -f -p 8080 -h /w'",
                    f"ip rule add pref 950 from {DV} lookup 4401",
                ]
                finding("K5 zeta: Docker, the container on the entry address", sh(zeta, " && ".join(k5), 1500))
                mark = ("table inet edgemark {\n chain pre {\n  type filter hook prerouting priority mangle; policy accept;\n"
                        "  iifname \"ei-*\" ct state new ct mark set 0x4401\n  iifname != \"ei-*\" ct mark 0x4401 meta mark set 0x4401\n }\n}\n")
                finding("K5 zeta: mark on the edge tunnel, replies by the mark (run H3)", nft_load(zeta, "edgemark", mark) + " " + sh(zeta, "ip rule add pref 949 fwmark 0x4401 lookup 4401; nft add rule inet nixos-fw rpfilter-allow iifname docker0 accept"))
                vty(zeta, f"ip prefix-list K3-HOST seq 10 permit {DV}/32")
                router.succeed(f"ip route replace {DV}/32 via {UL['alpha']} dev eth1")
                time.sleep(10)
                finding("K5 docker's tables on zeta", sh(zeta, "nft list tables | tr '\\n' ' '; iptables -S FORWARD 2>/dev/null | head -n 4 | tr '\\n' ';'", 900))
                finding("K5 TCP from the outside client to the container (6 requests)", host_requests(DV))
                finding("K5 zeta drop counters", drop_counters(zeta))
                finding("K5 node health with Docker: pods through zeta", tried("K5p", lambda: spread("http://172.16.1.100/hostname", 20)))
                finding("K5 node health with Docker: node, agent", sh(alpha, f"kubectl get node zeta --no-headers | tr -s ' '; kubectl -n kube-system exec {cpodname('zeta')} -c cilium-agent -- cilium-dbg status --brief 2>&1 | head -n 2"))
                finding("K5 node health with Docker: pod to pod", sh(alpha, "kubectl get pods -l app=httpbin -o wide --no-headers | awk '{print $6}' | head -n 3 | while read ip; do curl -s -o /dev/null -w \"$ip %{http_code};\" --max-time 2 http://$ip:8080/get; done"))
                zeta.execute("docker rm -f k5; systemctl stop docker.service docker.socket; ip link del docker0; iptables -P FORWARD ACCEPT; nft delete table inet edgemark; ip rule del pref 949")
                time.sleep(5)
                finding("K5 after Docker is removed: pods through zeta", tried("K5r", lambda: spread("http://172.16.1.100/hostname", 20)))
            else:
                finding("K5 NOT-RUN", "K3 did not answer: no container probe")

            # --- end: drops and counters --------------------------------------
            for n in NODES:
                finding(f"END {n} nft drop counters", sh(M[n], "nft list ruleset | grep -E 'drop' | grep -E 'packets [1-9]' | tr -s ' ' | head -n 12", 2500))

        for machine in [alpha, beta, zeta]:
            print(f"FINDING guard drops on {machine.name} at the end of the suite: " + " | ".join(l.strip() for l in machine.succeed("nft list ruleset | awk '/^table inet (routed-fabric|kube)-/,/^}/' | grep 'counter packets [1-9]' || true").splitlines()))
        print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName)}_OK")
    except Exception:
        safe_dump(alpha)
        safe_dump(beta)
        safe_dump(zeta)
        safe_dump(router)
        raise
  '';
}
