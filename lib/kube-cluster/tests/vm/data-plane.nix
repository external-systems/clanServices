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
    nodePorts.allowedSources = routerSources ++ ["198.51.100.7/32" "2001:db8:ff::7/128"];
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
      ];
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

    zeta = {...}: {
      imports =
        [commonNode]
        ++ fixture [
          "192.168.1.4/24"
          "2001:db8:1::4/64"
        ];
      services.${distro}.images = [httpbinImage];
      systemd.tmpfiles.rules = rke2ImageLinks;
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
            ranges = [C4 + "/32", C6 + "/128", "192.168.1.3/32", "2001:db8:1::3/128"]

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

            # --- E9: hostile --------------------------------------------------
            pod_ip = alpha.succeed("kubectl get pods -l app=edgeweb --field-selector spec.nodeName=beta -o jsonpath='{.items[0].status.podIP}'").strip()
            cip = alpha.succeed("kubectl get svc edge-a -o jsonpath='{.spec.clusterIP}'").strip()
            for name, dst, how in [("a pod", pod_ip, f"curl -s --max-time 3 {CL} http://{pod_ip}:8080/get"),
                                   ("a ClusterIP", cip, f"curl -s --max-time 3 {CL} http://{cip}/get"),
                                   ("a fabric loopback", "192.168.77.2", f"ping -c 2 -W 1 -I {C4} 192.168.77.2"),
                                   ("a private VIP", "172.16.1.80", f"curl -s --max-time 3 {CL} http://172.16.1.80/get")]:
                router.succeed(f"ip route replace {dst}/32 via 192.168.1.1 dev eth1")
                finding(f"E9 outside -> {name} {dst} through the border (must fail)", sh(router, how + " | head -c 120"))
                router.succeed(f"ip route del {dst}/32 via 192.168.1.1 dev eth1")
            before = spoof_drops()
            zeta.succeed(f"ip route add default dev ei-alpha table 999; ip rule add pref 800 from 192.168.77.3 to {C4} lookup 999")
            finding("E9 zeta sends a non-public source into its edge tunnel", sh(zeta, f"ping -c 3 -W 1 -I 192.168.77.3 {C4} | tail -n 2"))
            zeta.succeed(f"ip rule del pref 800 from 192.168.77.3 to {C4} lookup 999; ip route flush table 999")
            finding("E9 router counters before / after (192.168.77.0/24 seen)", f"{before} || {spoof_drops()}")
            router.succeed("ip route replace 172.16.1.120/32 via 192.168.1.1 dev eth1")
            finding("E9 an unused entry address, no unreachable route", sh(router, f"curl -s --max-time 3 {CL} http://172.16.1.120/ -o /dev/null -w '%{{http_code}}'; nft list chain inet spoof pre | grep -o 'packets [0-9]*'"))
            for b in BORDERS:
                M[b].succeed("ip route add unreachable 172.16.1.96/27 metric 4000 vrf edge; ip -6 route add unreachable fd11:1::100/120 metric 4000 vrf edge; ip -6 route add unreachable fd11:1::200/120 metric 4000 vrf edge")
            finding("E9 an unused entry address, with unreachable routes", sh(router, f"curl -s --max-time 3 {CL} http://172.16.1.120/ -o /dev/null -w '%{{http_code}} %{{time_total}}'; nft list chain inet spoof pre | grep -o 'packets [0-9]*'"))
            router.succeed("ip route del 172.16.1.120/32 via 192.168.1.1 dev eth1")
            finding("E5 the border's own address still local", sh(router, "ping -c 2 -W 1 192.168.1.1 | tail -n 1; ping -6 -c 2 -W 1 2001:db8:1::1 | tail -n 1"))

            # --- E4: the floating address moves alpha -> beta, with traffic ---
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

            def move(entry, old, new):
                anchors(new, entry, True)
                holder_route(new, entry, True)
                provider(entry, new)
                time.sleep(1)
                holder_route(old, entry, False)
                anchors(old, entry, False)
                return f"{entry}: {old} -> {new}"
            finding("E4 fip moves alpha -> beta under traffic", loop_run("e4", "http://172.16.1.100/hostname", lambda: move("fip", "alpha", "beta")))
            time.sleep(5)
            for n in NODES:
                finding(f"E4 {n} relay table 4401 after the move", sh(M[n], "ip route show table 4401 | grep -vE 'throw|blackhole'; ip route | grep 192.168.78.1"))
            finding("E4 beta paths to .100", nexthops("beta", "172.16.1.100"))
            finding("E4 drops", spoof_drops())

            # --- E11: two holders at once (fip on beta, fsub and home on alpha)
            finding("E11 fip via beta", tried("E11a", lambda: spread("http://172.16.1.100/hostname", 30)))
            finding("E11 fsub via alpha", tried("E11b", lambda: spread("http://172.16.1.113/hostname", 30)))
            finding("E11 home via alpha", tried("E11c", lambda: spread("http://[2001:db8:5::101]/hostname", 30, CL6)))
            finding("E11 drops", spoof_drops())

            # --- E6: long flows while a backend leaves, and when one joins ---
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
            finding("E6 24 flows (fip on beta; backends alpha beta zeta), zeta's backend leaves", flow_run("e6a", drip, 24, lambda: label("zeta", False), 120))
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --no-headers | wc -l) -eq 2", timeout=120)
            time.sleep(6)
            finding("E6 24 flows (backends alpha beta), zeta's backend joins", flow_run("e6b", drip, 24, lambda: label("zeta"), 120))
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --field-selector status.phase=Running --no-headers | wc -l) -eq 3", timeout=180)
            time.sleep(8)
            finding("E6 24 flows, nothing changes (control)", flow_run("e6c", drip, 24, lambda: "none", 120))

            # --- E10: FRR restarts (the runtime edge config is re-applied after each)
            def reapply(n):
                out = [backend_conf_apply(n)]
                if n in BORDERS:
                    out.append(vty(M[n], border_conf(n)))
                    for e, h in HOLDER.items():
                        if h == n:
                            anchors(n, e, True)
                return out

            def backend_conf_apply(n):
                return vty(M[n], backend_conf(n))

            def gshut_restart(n):
                M[n].succeed(f"vtysh -c 'configure terminal' -c 'router bgp {asn[n]}' -c 'bgp graceful-shutdown'")
                if n in BORDERS:
                    M[n].succeed(f"vtysh -c 'configure terminal' -c 'router bgp {VRF_ASN[n]} vrf edge' -c 'bgp graceful-shutdown'")
                time.sleep(3)
                M[n].succeed("systemctl restart frr")
                M[n].wait_until_succeeds("vtysh -c 'show bgp summary' >/dev/null", timeout=60)
                return reapply(n)
            finding("E10 zeta (backend) FRR restart with graceful-shutdown, fip traffic", loop_run("e10a", "http://172.16.1.100/hostname", lambda: gshut_restart("zeta"), settle=20))
            finding("E10 alpha (holder of fsub) FRR restart with graceful-shutdown, fsub traffic", loop_run("e10b", "http://172.16.1.113/hostname", lambda: gshut_restart("alpha"), settle=25))
            time.sleep(5)
            finding("E10 alpha VRF paths after", nexthops("alpha", "172.16.1.113"))
            finding("E10 beta (holder of fip) FRR restart without graceful-shutdown, fip traffic", loop_run("e10c", "http://172.16.1.100/hostname",
                    lambda: (M["beta"].succeed("systemctl restart frr"), M["beta"].wait_until_succeeds("vtysh -c 'show bgp summary' >/dev/null", timeout=60), reapply("beta")), settle=25))

            # --- E14: an on-link provider (asks ARP/NDP for the entry): proxy answers
            router.succeed("ip route replace 172.16.1.112/28 dev eth1; ip neigh flush to 172.16.1.112/28 dev eth1")
            finding("E14 v4 on-link, no proxy entry (must fail)", tried("E14a", lambda: spread("http://172.16.1.113/hostname", 6)))
            alpha.succeed("ip neigh add proxy 172.16.1.113 dev eth1")
            router.succeed("ip neigh flush to 172.16.1.112/28 dev eth1")
            finding("E14 v4 on-link, proxy ARP for 172.16.1.113 on the holder", tried("E14b", lambda: spread("http://172.16.1.113/hostname", 20)))
            finding("E14 router's neighbour entry", sh(router, "ip neigh show 172.16.1.113"))
            router.succeed("ip -6 route replace 2001:db8:5::100/120 dev eth1; ip -6 neigh flush to 2001:db8:5::100/120 dev eth1")
            finding("E14 v6 on-link, no proxy entry (must fail)", tried("E14c", lambda: spread("http://[2001:db8:5::101]/hostname", 6, CL6)))
            alpha.succeed("sysctl -qw net.ipv6.conf.eth1.proxy_ndp=1; ip -6 neigh add proxy 2001:db8:5::101 dev eth1")
            router.succeed("ip -6 neigh flush to 2001:db8:5::100/120 dev eth1")
            finding("E14 v6 on-link, proxy NDP for 2001:db8:5::101", tried("E14d", lambda: spread("http://[2001:db8:5::101]/hostname", 20, CL6)))
            finding("E14 v6 diag: router neighbour, alpha proxy entries and sysctls", sh(router, "ip -6 neigh show 2001:db8:5::101; ip -6 route get 2001:db8:5::101") + " || " + sh(alpha, "ip -6 neigh show proxy; sysctl net.ipv6.conf.eth1.proxy_ndp net.ipv6.conf.eth1.forwarding net.ipv6.conf.all.forwarding"))
            alpha.execute("rm -f /tmp/nd.txt; (timeout 8 tcpdump -nn -i eth1 -c 10 icmp6 > /tmp/nd.txt 2>&1 &)")
            time.sleep(1)
            router.execute(f"ip -6 neigh flush to 2001:db8:5::100/120 dev eth1; curl -s -m 3 {CL6} http://[2001:db8:5::101]/hostname")
            time.sleep(5)
            finding("E14 v6 diag: ND on alpha's uplink", sh(alpha, "grep -E 'IP6' /tmp/nd.txt | grep -v 3784 | cut -c17-140 | head -n 8", 2000))
            finding("E14 v6 diag: the router after the answer", sh(router, f"ip -6 neigh show 2001:db8:5::101; curl -s -m 3 {CL6} http://[2001:db8:5::101]/hostname; echo; ip -6 neigh show 2001:db8:5::101"))
            finding("E14 alpha local table untouched (no local entry address)", sh(alpha, "ip route show table local | grep -cE '172.16.1.11|2001:db8:5' ; ip -6 route show table local | grep -c 2001:db8:5"))
            alpha.succeed("ip neigh del proxy 172.16.1.113 dev eth1; ip -6 neigh del proxy 2001:db8:5::101 dev eth1")
            provider("fsub", "alpha")
            provider("home", "alpha")

            # --- E12: a provider with BGP (simulated): ECMP to both borders ---
            SPOOF_OFF.add("fsub")
            anchors("beta", "fsub", True)
            holder_route("beta", "fsub", True)
            router.succeed("ip route del 172.16.1.112/28 via 192.168.1.1 dev eth1 || true; ip -6 route del fd11:1::200/120 || true")
            spoof_apply()
            router.succeed("systemctl start frr")
            router.wait_until_succeeds("ip route show 172.16.1.113 | grep -c nexthop | grep -x 2 >/dev/null", timeout=180)
            finding("E12 router's route to 172.16.1.113", sh(router, "ip route show 172.16.1.113"))
            for n in NODES:
                finding(f"E12 {n} return table {RET_T}", sh(M[n], f"ip route show table {RET_T} | grep -vE 'throw|blackhole'"))
            finding("E12 spread through both borders", tried("E12", lambda: spread("http://172.16.1.113/hostname", 60)))
            finding("E12 border counters (packets in on eth1 to the entry)", sh(router, "true"))
            for b in BORDERS:
                finding(f"E12 {b} edge tunnel transfer", sh(M[b], "wg show all transfer | grep -E '^eo-' | tr '\\t' ' '"))

            # --- E15: pods' own internet traffic: a normal node uses its uplink; a border uses its VRF
            router.succeed("mkdir -p /tmp/www && echo ok > /tmp/www/index.html; systemd-run --unit=httpsrv -p WorkingDirectory=/tmp/www -p StandardError=file:/tmp/srv.log $(command -v timeout) 150 $(command -v python3) -m http.server --bind 198.51.100.7 8000")
            router.wait_until_succeeds("ss -tln | grep ':8000 ' >/dev/null", timeout=30)
            time.sleep(2)
            finding("E15 server listening", sh(router, "ss -tln | grep 8000"))
            for n in ["zeta", "alpha"]:
                alpha.execute(f"(timeout 30 kubectl -n kube-system exec $(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={n} -o name) -c cilium-agent -- cilium-dbg monitor -v > /tmp/eg-{n}.txt 2>&1 &)")
            time.sleep(2)
            alpha.succeed("cat > /tmp/etrace.nft <<'EOF'\ntable inet etrace {\n chain pre {\n  type filter hook prerouting priority -350; policy accept;\n  tcp dport 8000 meta nftrace set 1\n  tcp sport 8000 meta nftrace set 1\n }\n chain out {\n  type filter hook output priority -350; policy accept;\n  tcp dport 8000 meta nftrace set 1\n }\n}\nEOF")
            alpha.succeed("nft -f /tmp/etrace.nft")
            alpha.execute("rm -f /tmp/etrace.txt; (timeout 25 nft monitor trace > /tmp/etrace.txt 2>&1 &)")
            router.execute("rm -f /tmp/ec.txt; (timeout 25 tcpdump -nn -i eth1 -c 20 tcp port 8000 > /tmp/ec.txt 2>&1 &)")
            time.sleep(1)
            for n in ["zeta", "alpha"]:
                cpod = alpha.succeed(f"kubectl get pods -l app=client --field-selector spec.nodeName={n} -o jsonpath='{{.items[0].metadata.name}}'").strip()
                finding(f"E15 {n}'s pod -> 198.51.100.7:8000", sh(alpha, f"kubectl exec {cpod} -- wget -q -T 5 -O - http://198.51.100.7:8000/"))
                time.sleep(2)
            time.sleep(3)
            finding("E15 alpha trace (border pod egress)", sh(alpha, "grep -E 'packet:|verdict|policy' /tmp/etrace.txt | sed -E 's/trace id [0-9a-f]+ //; s/ether [^ ]+ [^ ]+ //g' | cut -c1-170 | uniq -c | head -n 30", 6000))
            finding("E15 router capture port 8000", sh(router, "grep IP /tmp/ec.txt | cut -c17-140 | head -n 12", 3000))
            finding("E15 alpha conntrack for :8000", sh(alpha, "cat /proc/net/nf_conntrack 2>/dev/null | grep 'dport=8000' | head -n 4; conntrack -L -p tcp --dport 8000 2>/dev/null | head -n 4"))
            finding("E15 the sources the internet saw", sh(router, "cat /tmp/srv.log | head -n 6"))
            time.sleep(3)
            for n in ["zeta", "alpha"]:
                finding(f"E15 {n} cilium events for :8000", sh(alpha, f"grep -B1 -A1 ':8000' /tmp/eg-{n}.txt | cut -c1-220 | head -n 12", 3000))
            finding("E15 policies that select the client pods", sh(alpha, "kubectl get cnp,ccnp,netpol -A --no-headers 2>/dev/null | head -n 12"))

            # --- H2: beta alone again (after everything), with a capture at the router
            label("zeta", False)
            label("alpha", False)
            alpha.wait_until_succeeds("test $(kubectl get pods -l app=edgeweb --no-headers | wc -l) -eq 1", timeout=120)
            time.sleep(12)
            router.execute("rm -f /tmp/rc.txt; (timeout 14 tcpdump -nn -i eth1 -c 24 'host 198.51.100.7 and tcp port 80' > /tmp/rc.txt 2>&1 &)")
            time.sleep(1)
            finding("H2 beta alone (fip on beta, fsub on alpha): fip", tried("H2a", lambda: spread("http://172.16.1.100/hostname", 8)))
            finding("H2 beta alone: fsub", tried("H2b", lambda: spread("http://172.16.1.113/hostname", 8)))
            time.sleep(3)
            finding("H2 router capture", sh(router, "grep IP /tmp/rc.txt | cut -c17-150 | head -n 12", 3000))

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
