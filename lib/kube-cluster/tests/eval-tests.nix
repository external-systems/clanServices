{
  lib,
  inputs,
  pkgs,
}: let
  kube = import ../default.nix {inherit lib;};
  clanLib = inputs.clan-core.lib;
  cidr = import ../cidr.nix {inherit lib;};

  # Minimal valid cluster settings for rendering tests.
  domain = "example.org";
  baseConfig = {
    inherit domain;
    network = {
      fabric = "fleet";
      podCIDRv4 = null;
      podCIDRv6 = null;
      serviceCIDRv4 = null;
      serviceCIDRv6 = null;
    };
    cilium = {
      id = 1;
      helmValues = {};
    };
    pools = {};
    coredns.rewrites = [];
    packages = {
      images = [];
    };
  };

  # Evaluate the cluster interface so option defaults are applied.
  evalSettings = extraConfig:
    (lib.evalModules {
      modules = [
        kube.interfaces.cluster
        (_: {
          config = lib.recursiveUpdate baseConfig extraConfig;
        })
      ];
    }).config;

  baseSettings = evalSettings {};

  # Native transport device facts: EVERY datapath interface, smallest
  # interface MTU (D58 — the derived profile MTU).
  transportFacts = {
    interfaces = [
      "wg-fleet-1"
      "wg-fleet-2"
    ];
    directRoutingDevice = "wg-fleet-1";
    mtu = 1404;
  };

  # The same facts via the generic resolver (profile validation, D58).
  nativeProfile = kube.transport.resolve {
    instanceName = "test";
    machineName = "node-1";
    transport = {
      schemaVersion = 1;
      ipv4 = "10.0.0.1";
      ipv6 = "fd00::1";
      endpoint = null;
      interfaces = {
        "wg-fleet-1" = {
          mtu = 1404;
        };
        "wg-fleet-2" = {
          mtu = 1420;
        };
      };
      directRoutingDevice = "wg-fleet-1";
    };
  };

  instanceName = "test";

  # mkCiliumValues with the resolved Cilium id, as the service passes it
  mkCilium = args:
    kube.render.mkCiliumValues (args
      // {
        ciliumId = kube.resolveCiliumId {
          instanceName = args.instanceName or "test";
          inherit (args) settings;
        };
      });

  ciliumValues = mkCilium {
    settings = baseSettings;
    inherit transportFacts instanceName;
    k8sServiceHost = "kubeapi-test.example.org";
    k8sServicePort = 6443;
  };

  # --- Bundle rendering (D26/D40) --------------------------------------

  ciliumVersions = import (inputs.org-pkgs + "/pkgs/cilium/versions.nix");
  baseManifest = inputs.org-pkgs + "/manifests/cilium/${ciliumVersions.chartVersion}.yaml";

  corednsVersions = import (inputs.org-pkgs + "/pkgs/coredns/versions.nix");

  members = [
    {
      machineName = "node-1";
      ipv4 = "10.0.0.1";
      ipv6 = "fd00::1";
    }
    {
      machineName = "node-2";
      ipv4 = "10.0.0.2";
      ipv6 = "fd00::2";
    }
  ];

  # ClusterMesh members (placement selection needs role + settings).
  meshMembers = [
    {
      machineName = "node-1";
      role = "server";
      ipv4 = "10.0.0.1";
      ipv6 = "fd00::1";
      settings = {
        nodeLabels = {};
        topology = {
          region = null;
          zone = null;
        };
      };
    }
    {
      machineName = "node-2";
      role = "server";
      ipv4 = "10.0.0.2";
      ipv6 = "fd00::2";
      settings = {
        nodeLabels = {};
        topology = {
          region = null;
          zone = null;
        };
      };
    }
  ];

  manifestLabels = kube.render.mkManifestLabels {inherit instanceName;};

  # The ClusterMesh resolution seam the distro services use (D60, D83).
  mkTestMesh = {
    settings,
    peers ? {},
  }:
    kube.mesh.resolve {
      inherit
        instanceName
        settings
        peers
        ;
      domain = "example.org";
      members = meshMembers;
      fabricBlocks = kube.bgp.fabricBlocks {
        ciliumId = 1;
        inherit settings;
      };
    };

  mkTestBundle = mkTestBundleWith {};
  # `extra`: mkBundle arguments beside the defaults (D78: outsidePolicy)
  mkTestBundleWith = extra: settings: let
    # The same data-plane resolution seam the distro services use
    # (D9/D10/D19/D49).
    dp = kube.resolveDataPlane {
      inherit settings instanceName members;
      ciliumId = 1;
      # every node's Cilium dials its fabric node ASN
      hostAsns = lib.genAttrs (map (m: m.machineName) members) (_: 4238856295);
    };
  in
    kube.render.mkBundle ({
        inherit
          pkgs
          settings
          instanceName
          manifestLabels
          baseManifest
          ;
        kubenixSrc = inputs.kubenix;
        # the guard policies as the services pass them (DP-K10)
        guardPolicies = kube.render.mkGuardPolicies {
          inherit manifestLabels;
          offLimits = ["2001:db8:a1:0:64::/96"];
        };
        profile = mkCilium {
          inherit settings transportFacts instanceName;
          k8sServiceHost = "kubeapi-test.example.org";
          k8sServicePort = 6443;
        };
        pools = kube.render.resolvePools {
          inherit settings;
          extraPools = lib.optionalAttrs (dp.fabricPool != null) {${dp.fabricPool.name} = dp.fabricPool;};
        };
        podIPCidr = "10.1.0.0/16,fd10:1::/56";
        clusterDNS = "10.2.0.10";
        coreDNSImage = "${corednsVersions.repo}:${corednsVersions.tag}@${corednsVersions.digest}";
        k8sServiceHost = "kubeapi-test.example.org";
        bgp = dp.bgpBundle;
        mesh = mkTestMesh {inherit settings;};
        # DP-K12: the admission policies render always
        serviceSources = {
          defaults = ["10.1.0.0/16" "fd10:1::/56"];
          allowed = ["10.1.0.0/16" "fd10:1::/56"];
        };
      }
      // extra);

  bundle = mkTestBundle baseSettings;
  bundleAgain = mkTestBundle baseSettings;
  bundleObjects = builtins.fromJSON bundle.json;

  findObj = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null bundleObjects;

  ciliumConfig = (findObj "ConfigMap" "cilium-config").data;

  # A bundle whose helmValues violate invariants must throw at eval.
  violatingBundle = mkTestBundle (evalSettings {
    cilium.helmValues.gatewayAPI.enabled = true;
  });
  violatingThrew =
    !(builtins.tryEval (builtins.deepSeq violatingBundle.json violatingBundle.json)).success;

  ipamKubernetesBundle = mkTestBundle (evalSettings {
    cilium.helmValues.ipam.mode = "kubernetes";
  });
  ipamKubernetesOk =
    (builtins.tryEval (builtins.deepSeq ipamKubernetesBundle.json ipamKubernetesBundle.json)).success;

  unknownKeyBundle = mkTestBundle (evalSettings {
    cilium.helmValues.hubble.relay.enabled = true;
  });
  unknownKeyThrew =
    !(builtins.tryEval (builtins.deepSeq unknownKeyBundle.json unknownKeyBundle.json)).success;

  bundleWithPools = mkTestBundle (evalSettings {
    pools.ingress = {
      blocks = [
        "203.0.113.0/28"
        "fd20:99::/64"
      ];
      delivery = "shared-bgp";
    };
    coredns.rewrites = ["name suffix svc.test.example.org svc.cluster.local answer auto"];
  });

  # Assertion helpers.
  failedAssertion = assertions: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) assertions;

  # A fake package for the generator tests.
  fakePackage = lib.warn "fake package used for assertion test" (
    builtins.derivation {
      name = "fake";
      system = "x86_64-linux";
      builder = "/bin/sh";
      args = [
        "-c"
        "echo ok > $out"
      ];
    }
  );

  # One-member role list for assertion tests.
  oneServer = [
    {
      machineName = "alpha";
      role = "server";
      settings = {
        clusterInit = true;
      };
    }
  ];

  # Two-member role list (server + agent) for the parity tests.
  parityMembers = [
    {
      machineName = "alpha";
      role = "server";
      settings = {
        clusterInit = true;
      };
    }
    {
      machineName = "beta";
      role = "agent";
      settings = {
        clusterInit = false;
      };
    }
  ];

  # Hand-built kube_cluster exports for the fleet checks (the applied
  # exports tree shape: scope string -> { kube_cluster = { ... }; }).
  # schemaVersion 1 shape (D58/D60): the mesh group is the fabric.
  mkKubeExport = {
    name,
    ciliumId,
    fabricInstance ? "fleet",
    meshPeers ? null,
    maxConnectedClusters ? 255,
    exposure ? {vip4 = "172.16.${toString ciliumId}.79";},
    podCIDRv4 ? "10.1.0.0/16",
    podCIDRv6 ? "fd10:1::/56",
    serviceCIDRv4 ? "10.2.0.0/16",
    serviceCIDRv6 ? "fd10:2::/112",
  }: {
    inherit name ciliumId;
    network = {
      inherit
        podCIDRv4
        podCIDRv6
        serviceCIDRv4
        serviceCIDRv6
        ;
      fabric = fabricInstance;
    };
    mesh = {
      peers = meshPeers;
      inherit
        maxConnectedClusters
        exposure
        ;
    };
    members = {};
    pools = {};
    schemaVersion = 1;
  };

  # Two clusters (rke2/prod + k3s/prod2), alpha shared → D16 violation;
  # distinct names/ids/CIDRs otherwise.
  fleetExportsOverlap = {
    "rke2:prod:server:alpha".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 1;
    };
    "k3s:prod2:server:alpha".kube_cluster = mkKubeExport {
      name = "prod2";
      ciliumId = 2;
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  fleetExportsIdCollision = {
    "rke2:prod:server:alpha".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 5;
    };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 5;
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # Same name claimed by two instances (different ids/CIDRs).
  fleetExportsNameCollision = {
    "rke2:prod:server:alpha".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 1;
    };
    "k3s:prod:server:beta".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 2;
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # Same group, overlapping pod CIDRs (different ids, explicit CIDRs).
  fleetExportsCidrOverlap = {
    "rke2:prod:server:alpha".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 1;
    };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 2;
      podCIDRv4 = "10.1.128.0/17";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # Same overlap but DIFFERENT mesh groups → allowed.
  fleetExportsCidrSeparateGroups = {
    "rke2:prod:server:alpha".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 1;
    };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 2;
      fabricInstance = "other";
      podCIDRv4 = "10.1.128.0/17";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # Same group, different transport instances → rejected.

  fleetChecksPass = kube.mkFleetChecks clanLib fleetExportsSeparateGroupsPass;
  fleetExportsSeparateGroupsPass = fleetExportsCidrSeparateGroups;

  # --- BGP / fabric fixtures (D9/D10/D19/D49/D55) --------------------------

  # BGP ASN collision via the export facts (phase-5 schema).
  fleetExportsAsnCollision = {
    "rke2:prod:server:alpha".kube_cluster =
      (mkKubeExport {
        name = "prod";
        ciliumId = 1;
      })
      // {
        bgp = {
          ciliumAsn = 4200000001;
        };
      };
    "k3s:staging:server:beta".kube_cluster =
      (mkKubeExport {
        name = "staging";
        ciliumId = 2;
        podCIDRv4 = "10.3.0.0/16";
        podCIDRv6 = "fd10:3::/56";
        serviceCIDRv4 = "10.4.0.0/16";
        serviceCIDRv6 = "fd10:4::/112";
      })
      // {
        bgp = {
          ciliumAsn = 4200000001;
        };
      };
  };

  # --- ClusterMesh + transport fixtures (D58/D60) --------------------------

  apiserverDeploy = findObj "Deployment" "clustermesh-apiserver";
  apiserverService = findObj "Service" "clustermesh-apiserver";
  remoteUsers = (findObj "ConfigMap" "clustermesh-remote-users").data."users.yaml";

  meshThrows = extraMesh:
    !(builtins.tryEval (
      builtins.deepSeq (mkTestMesh {settings = evalSettings {mesh = extraMesh;};}) true
    )).success;

  transportThrows = transport:
    !(builtins.tryEval (
      builtins.deepSeq (kube.transport.resolve {
        inherit instanceName;
        machineName = "node-1";
        inherit transport;
      })
      true
    )).success;

  ciliumThrows = helmValues:
    !(builtins.tryEval (
      builtins.deepSeq (mkCilium {
        settings = evalSettings {
          cilium.helmValues = helmValues;
        };
        transportFacts = {
          interfaces = ["wg-fleet-1"];
          directRoutingDevice = "wg-fleet-1";
          mtu = 1404;
        };
        inherit instanceName;
        k8sServiceHost = "kubeapi-test.example.org";
      })
      true
    )).success;

  # Uniformity: mixed maxConnectedClusters inside one group is
  # rejected; identical members pass.

  fleetExportsSameGroupMccBase = {
    "rke2:prod:server:alpha".kube_cluster = mkKubeExport {
      name = "prod";
      ciliumId = 1; # default maxConnectedClusters = 255
    };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 2;
      maxConnectedClusters = 511;
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # Selective peers: symmetric A↔B passes; one-directional is rejected;
  # unknown peers are rejected.
  fleetExportsSelectiveOk = {
    "rke2:prod:server:alpha".kube_cluster =
      (mkKubeExport {
        name = "prod";
        ciliumId = 1;
      })
      // {
        mesh.peers = ["staging"];
      };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 2;
      meshPeers = ["prod"];
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  fleetExportsSelectiveAsymmetric = {
    "rke2:prod:server:alpha".kube_cluster =
      (mkKubeExport {
        name = "prod";
        ciliumId = 1;
      })
      // {
        mesh.peers = ["staging"];
      };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 2;
      meshPeers = ["other"];
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # VIP collision fleet check: explicit fabric block pins colliding at
  # offset 79 across clusters.
  fleetExportsVipCollision = {
    "rke2:prod:server:alpha".kube_cluster =
      (mkKubeExport {
        name = "prod";
        ciliumId = 1;
      })
      // {
        mesh.exposure.vip4 = "172.16.7.79";
      };
    "k3s:staging:server:beta".kube_cluster = mkKubeExport {
      name = "staging";
      ciliumId = 2;
      exposure = {
        vip4 = "172.16.7.79";
      };
      podCIDRv4 = "10.3.0.0/16";
      podCIDRv6 = "fd10:3::/56";
      serviceCIDRv4 = "10.4.0.0/16";
      serviceCIDRv6 = "fd10:4::/112";
    };
  };

  # --- Mesh vars generators (D60) ------------------------------------------

  meshCaGen = kube.vars.mkMeshCaGenerator {
    pkgs = fakePackage;
    group = "clan";
  };
  meshCertGen = kube.vars.mkMeshCertGenerator {
    pkgs = fakePackage;
    instanceName = "test";
    group = "clan";
    sans = {
      dns = [
        "test.mesh.example.org"
        "mesh.example.org"
      ];
      ip = [
        "172.16.1.79"
        "10.0.0.1"
      ];
    };
  };
in {
  # D78 (specs/kube.md): one clusterwide policy refuses
  # `world` to every pod that is not labelled clan.lol/outside=allow
  # (itself or its namespace); the ClusterMesh API server is labelled.
  # R23 (owner 2026-12-08): no option turns it off.
  # DP-F19, DP-K13, decision 9: the datapath the profile asks for is
  # explicit in cilium-config: BPF host routing, socket LB on (not the
  # chart's misleading `false`), netkit with BPF TPROXY off, the
  # bandwidth manager with BBR. A helm value that turns legacy routing
  # on, socket LB off, or TPROXY on beside netkit throws.
  # D95: every one of them is the pkgs profile's; a helm value that
  # names one throws. D99: no XDP acceleration. D100: CT clock and pools.
  test_ciliumDatapathProfile = let
    throws = helmValues: let
      b = mkTestBundle (evalSettings {cilium.helmValues = helmValues;});
    in
      !(builtins.tryEval (builtins.deepSeq b.json true)).success;
  in {
    expr = {
      inherit
        (ciliumConfig)
        enable-host-legacy-routing
        datapath-mode
        bpf-lb-sock
        enable-bpf-tproxy
        enable-bandwidth-manager
        enable-bbr
        bpf-lb-acceleration
        enable-bpf-clock-probe
        bpf-distributed-lru
        bpf-map-dynamic-size-ratio
        ;
      xdp = throws {loadBalancer.acceleration = "best-effort";};
      legacyRouting = throws {bpf.hostLegacyRouting = true;};
      noSocketLB = throws {socketLB.enabled = false;};
      tproxyNetkit = throws {bpf.tproxy = true;};
      tproxyVeth = throws {
        bpf = {
          tproxy = true;
          datapathMode = "veth";
        };
      };
      vethAlone = throws {bpf.datapathMode = "veth";};
      noBandwidthManager = throws {bandwidthManager.enabled = false;};
    };
    expected = {
      enable-host-legacy-routing = "false";
      datapath-mode = "netkit";
      bpf-lb-sock = "true";
      enable-bpf-tproxy = "false";
      enable-bandwidth-manager = "true";
      enable-bbr = "true";
      bpf-lb-acceleration = "disabled";
      enable-bpf-clock-probe = "true";
      bpf-distributed-lru = "true";
      bpf-map-dynamic-size-ratio = "0.01";
      xdp = true;
      legacyRouting = true;
      noSocketLB = true;
      tproxyNetkit = true;
      tproxyVeth = true;
      vethAlone = true;
      noBandwidthManager = true;
    };
  };

  test_outsidePolicy = let
    policy = findObj "CiliumClusterwideNetworkPolicy" "clan-outside-to-pods";
  in {
    expr = {
      inherit (policy) apiVersion;
      inherit (policy.spec) ingressDeny enableDefaultDeny;
      selector = policy.spec.endpointSelector.matchExpressions;
      apiserver = (findObj "Deployment" "clustermesh-apiserver").spec.template.metadata.labels."clan.lol/outside";
      noSwitch = !(builtins.functionArgs kube.render.mkGuardPolicies ? outsidePolicy) && !(baseSettings ? outsideIngress);
    };
    expected = {
      apiVersion = "cilium.io/v2";
      ingressDeny = [{fromEntities = ["world"];}];
      enableDefaultDeny = {
        ingress = false;
        egress = false;
      };
      selector = [
        {
          key = "clan.lol/outside";
          operator = "NotIn";
          values = ["allow"];
        }
        {
          key = "io.cilium.k8s.namespace.labels.clan.lol/outside";
          operator = "NotIn";
          values = ["allow"];
        }
      ];
      apiserver = "allow";
      noSwitch = true;
    };
  };

  # DP-K7, DP-K10, DP-K17: the guard policies are one list with two
  # forms: an API object in the bundle and a whole object for a file on
  # every node. No pod sends to a cloud's metadata address or to a range
  # another service marks as off limits.
  test_guardPolicies = let
    policies = kube.render.mkGuardPolicies {
      inherit manifestLabels;
      offLimits = ["2001:db8:a1:0:64::/96"];
    };
    files = map kube.render.guardPolicyObject policies;
    offLimits = findObj "CiliumClusterwideNetworkPolicy" "clan-pods-off-limits";
  in {
    expr = {
      names = map (policy: policy.name) policies;
      files = map (object: {inherit (object) apiVersion kind;} // {inherit (object.metadata) name;}) files;
      # the file and the API object say the same
      sameSpec = (lib.findFirst (object: object.metadata.name == "clan-pods-off-limits") null files).spec == offLimits.spec;
      inherit (offLimits.spec) egressDeny enableDefaultDeny endpointSelector;
    };
    expected = {
      names = ["clan-outside-to-pods" "clan-pods-off-limits"];
      files = [
        {
          apiVersion = "cilium.io/v2";
          kind = "CiliumClusterwideNetworkPolicy";
          name = "clan-outside-to-pods";
        }
        {
          apiVersion = "cilium.io/v2";
          kind = "CiliumClusterwideNetworkPolicy";
          name = "clan-pods-off-limits";
        }
      ];
      sameSpec = true;
      egressDeny = [{toCIDR = ["169.254.169.254/32" "fd00:ec2::254/128" "2001:db8:a1:0:64::/96"];}];
      enableDefaultDeny = {
        ingress = false;
        egress = false;
      };
      endpointSelector = {};
    };
  };

  # DP-K25, DP-K8: the BPF ip-masq-agent's ConfigMap: a pod keeps its
  # own address toward the listed ranges only; null renders none.
  test_ipMasqAgent = let
    objs = builtins.fromJSON (mkTestBundleWith {nonMasqueradeCIDRs = ["10.0.0.0/8" "fd10::/16" "198.19.0.0/16"];} baseSettings).json;
    config = lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "ip-masq-agent") null objs;
  in {
    expr = {
      inherit (config.metadata) namespace;
      config = builtins.fromJSON config.data.config;
      agent = ciliumConfig."enable-ip-masq-agent" or null;
      noneByDefault = lib.all (o: o.metadata.name != "ip-masq-agent") bundleObjects;
    };
    expected = {
      namespace = "kube-system";
      config.nonMasqueradeCIDRs = ["10.0.0.0/8" "fd10::/16" "198.19.0.0/16"];
      agent = "true";
      noneByDefault = true;
    };
  };

  # D78, DP-K2, DP-K3, DP-K4, DP-K13, DP-K15, DP-K21, DP-S4: the admission
  # policies. Cilium judges source ranges on every front; the policies
  # refuse a Service that would answer every source, fill in the default
  # ranges, set the traffic policy to Local, keep a requested address in
  # its pool and allow only listed Cilium annotations. Bound in every
  # namespace, every one of them always (DP-K12).
  test_serviceSources = let
    sources = {
      defaults = [
        "198.19.0.0/16"
        "10.1.0.0/16"
      ];
      allowed = [
        "198.19.0.0/16"
        "10.1.0.0/16"
        "192.0.2.0/24"
      ];
    };
    bundle =
      mkTestBundleWith {
        serviceSources = sources;
        admissionPools = {
          public = {
            blocks = ["203.0.113.0/28"];
            public = true;
          };
          test-fabric = {
            blocks = ["172.16.1.0/24"];
            public = false;
          };
        };
        refuseHelmCharts = true;
      }
      baseSettings;
    objs = builtins.fromJSON bundle.json;
    named = name: kind: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null objs;
    policies = lib.filter (o: lib.hasSuffix "AdmissionPolicy" o.kind) objs;
    bindings = lib.filter (o: lib.hasSuffix "AdmissionPolicyBinding" o.kind) objs;
    vap = named "clan-service-sources" "ValidatingAdmissionPolicy";
    variable = name: (lib.findFirst (v: v.name == name) null vap.spec.variables).expression;
    patchOf = name: (builtins.head (named name "MutatingAdmissionPolicy").spec.mutations).jsonPatch.expression;
    rulesOf = name: builtins.head (named name "ValidatingAdmissionPolicy").spec.matchConstraints.resourceRules;
  in {
    expr = {
      flag = ciliumConfig."bpf-lb-source-range-all-types";
      policies = lib.sort builtins.lessThan (map (o: "${o.kind}/${o.metadata.name}") policies);
      allowed = variable "allowed";
      pools = variable "pools";
      validations = builtins.length vap.spec.validations;
      failClosed = lib.unique (map (o: o.spec.failurePolicy) policies);
      ranges = patchOf "clan-service-sources";
      local = patchOf "clan-service-local";
      # bound in every namespace: no binding carries a selector
      everyNamespace = lib.all (o: !(o.spec ? matchResources)) bindings && builtins.length bindings == builtins.length policies;
      deny = lib.unique (map (o: o.spec.validationActions) (lib.filter (o: o.kind == "ValidatingAdmissionPolicyBinding") objs));
      publicMayTakeAnyRange = lib.any (v: lib.hasInfix "variables.pool in ['public'] ||" v.expression) vap.spec.validations;
      pods = (rulesOf "clan-cilium-annotations").resources;
      helm = (rulesOf "clan-no-helm-charts").apiGroups;
      # B6: rendered without any option (the default test bundle)
      alwaysRendered = lib.sort builtins.lessThan (map (o: o.metadata.name) (lib.filter (o: o.kind == "ValidatingAdmissionPolicy") bundleObjects));
    };
    expected = {
      flag = "true";
      policies = [
        "MutatingAdmissionPolicy/clan-service-local"
        "MutatingAdmissionPolicy/clan-service-sources"
        "ValidatingAdmissionPolicy/clan-cilium-annotations"
        "ValidatingAdmissionPolicy/clan-host-ports-pods"
        "ValidatingAdmissionPolicy/clan-no-helm-charts"
        "ValidatingAdmissionPolicy/clan-service-sources"
        "ValidatingAdmissionPolicy/clan-status-annotations"
      ];
      allowed = "['198.19.0.0/16', '10.1.0.0/16', '192.0.2.0/24']";
      pools = "{'public': ['203.0.113.0/28'], 'test-fabric': ['172.16.1.0/24']}";
      validations = 8;
      failClosed = ["Fail"];
      # DP-K13: the defaults name no member
      ranges = "[JSONPatch{op: 'add', path: '/spec/loadBalancerSourceRanges', value: ['198.19.0.0/16', '10.1.0.0/16']}]";
      local = "[JSONPatch{op: 'add', path: '/spec/externalTrafficPolicy', value: 'Local'}]";
      everyNamespace = true;
      deny = [["Deny"]];
      publicMayTakeAnyRange = true;
      pods = ["pods" "namespaces"];
      helm = ["helm.cattle.io"];
      alwaysRendered = [
        "clan-cilium-annotations"
        "clan-host-ports-pods"
        "clan-service-sources"
        "clan-status-annotations"
      ];
    };
  };

  # D302: the pool of the tailnet's people
  test_privatePool = let
    poolsOf = id: extra:
      (kube.resolveDataPlane {
        inherit instanceName members;
        ciliumId = id;
        settings = evalSettings (lib.recursiveUpdate {privatePool.enable = true;} extra);
      })
      .effectivePools;
    failedOf = id: extra:
      map (a: a.message) (lib.filter (a: !a.assertion) (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = id;
        settings = evalSettings (lib.recursiveUpdate {privatePool.enable = true;} extra);
        reservedCidrs = ["10.${toString (2 * id - 1)}.0.0/16" "10.${toString (2 * id)}.0.0/16"];
      }));
    fails = id: extra: part: lib.any (lib.hasInfix part) (failedOf id extra);
    off = kube.resolveDataPlane {
      inherit instanceName members;
      ciliumId = 1;
      settings = baseSettings;
    };
  in {
    expr = {
      off = off.effectivePools ? private;
      first = (poolsOf 1 {}).private.blocks;
      last = (poolsOf 63 {}).private.blocks;
      own = (poolsOf 90 {privatePool.ipv4Block = "10.200.0.0/16";}).private.blocks;
      # no BGP session carries it, so its size has no limit there
      onBgp =
        lib.elem "private"
        (kube.resolveDataPlane {
          inherit instanceName members;
          ciliumId = 1;
          settings = evalSettings {privatePool.enable = true;};
        })
        .sharedBgpPoolNames;
      clean = map (id: failedOf id {}) [1 63];
      highId = fails 64 {} "no range of its own";
      highIdWithBlock = failedOf 90 {privatePool.ipv4Block = "10.200.0.0/16";};
      overlap = fails 1 {privatePool.ipv4Block = "10.2.0.0/17";} "overlap the cluster's pod/service CIDRs";
      name = fails 1 {
        pools.private = {
          blocks = ["192.0.2.0/24"];
          delivery = "shared-bgp";
        };
      } "give the declared pool another name";
    };
    expected = {
      off = false;
      first = ["10.129.0.0/16" "fd12:1::/112"];
      last = ["10.191.0.0/16" "fd12:63::/112"];
      own = ["10.200.0.0/16" "fd12:90::/112"];
      onBgp = false;
      clean = [[] []];
      highId = true;
      highIdWithBlock = [];
      overlap = true;
      name = true;
    };
  };

  # D302: a Service of the private pool answers the tailnet, every other
  # Service keeps its rules
  test_privatePoolAdmission = let
    bundle =
      mkTestBundleWith {
        serviceSources = {
          defaults = ["10.1.0.0/16"];
          allowed = ["10.1.0.0/16"];
          private = {
            pool = "private";
            ranges = ["100.64.0.0/10"];
          };
        };
      }
      baseSettings;
    objs = builtins.fromJSON bundle.json;
    named = kind: lib.findFirst (o: o.kind == kind && o.metadata.name == "clan-service-sources") null objs;
    pool = "(has(object.metadata.labels) && 'clan.lol/pool' in object.metadata.labels ? object.metadata.labels['clan.lol/pool'] : '')";
  in {
    expr = {
      default = (builtins.head (named "MutatingAdmissionPolicy").spec.mutations).jsonPatch.expression;
      allowed = (lib.findFirst (v: v.name == "allowed") null (named "ValidatingAdmissionPolicy").spec.variables).expression;
    };
    expected = {
      default = "[JSONPatch{op: 'add', path: '/spec/loadBalancerSourceRanges', value: (${pool} == 'private' ? ['100.64.0.0/10'] : ['10.1.0.0/16'])}]";
      allowed = "['10.1.0.0/16'] + (${pool} == 'private' ? ['100.64.0.0/10'] : [])";
    };
  };

  # D302: the label `tailnet` exists with the pool only
  test_outsideTailnet = let
    policies = tailnetRanges:
      kube.render.mkGuardPolicies {
        inherit manifestLabels tailnetRanges;
        adminSources = ["192.0.2.7/32"];
      };
    with' = policies ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
    names = map (p: p.name);
    of = name: (lib.findFirst (p: p.name == name) null with').spec;
  in {
    expr = {
      without = lib.filter (lib.hasPrefix "clan-outside") (names (policies null));
      with' = lib.filter (lib.hasPrefix "clan-outside") (names with');
      closed = map (e: e.values) (of "clan-outside-to-pods").endpointSelector.matchExpressions;
      deny = (of "clan-outside-tailnet").ingressDeny;
      same = (of "clan-outside-tailnet").ingressDeny == (of "clan-outside-tailnet-namespace").ingressDeny;
    };
    expected = {
      without = ["clan-outside-to-pods"];
      with' = ["clan-outside-to-pods" "clan-outside-tailnet" "clan-outside-tailnet-namespace"];
      closed = [["allow" "tailnet"] ["allow" "tailnet"]];
      deny = [
        {
          fromCIDRSet = [
            {
              cidr = "0.0.0.0/0";
              except = ["100.64.0.0/10" "192.0.2.7/32"];
            }
            {
              cidr = "::/0";
              except = ["fd7a:115c:a1e0::/48"];
            }
          ];
        }
      ];
      same = true;
    };
  };

  # D302: people reach the pool, and no tagged machine gets anything new
  test_privatePoolGrant = let
    of = privateBlocks:
      kube.tailnet.export {
        inherit privateBlocks;
        tags = kube.tailnet.tags "test";
        isServer = true;
        kubeapiPort = 6443;
        supervisorPort = null;
        beaconPort = 9000;
        resolvedCidrs = {
          podCIDRv4 = "10.1.0.0/16";
          podCIDRv6 = "fd10:1::/56";
        };
      };
    blocks = ["10.129.0.0/16" "fd12:1::/112"];
  in {
    expr = {
      new = lib.subtractLists (of null).grants (of blocks).grants;
      routes = removeAttrs (of blocks).routes (builtins.attrNames (of null).routes);
    };
    expected = {
      new = [
        {
          src = ["autogroup:member"];
          dst = blocks;
          ip = ["*"];
        }
      ];
      routes = lib.genAttrs blocks (_: ["tag:test-server" "tag:test-worker"]);
    };
  };

  # D302: a private block is nobody else's in the clan
  test_privatePoolFleet = let
    cluster = id: privateBlocks: {
      kube_cluster = {
        name = "c${toString id}";
        ciliumId = id;
        network = {
          podCIDRv4 = "10.${toString (2 * id - 1)}.0.0/16";
          podCIDRv6 = "fd10:${toString (2 * id - 1)}::/56";
          serviceCIDRv4 = "10.${toString (2 * id)}.0.0/16";
          serviceCIDRv6 = "fd10:${toString (2 * id)}::/112";
        };
        pools.private = {
          delivery = "tailnet";
          blocks = privateBlocks;
        };
      };
    };
    ok = other:
      (kube.mkFleetChecks clanLib {
        "k3s:c1::alpha" = cluster 1 ["10.129.0.0/16"];
        "k3s:c65::beta" = cluster 65 other;
      })
      .kube-cluster-private-pool-overlap.assertion;
  in {
    expr = {
      # the pods of id 65 are 10.129.0.0/16
      pods = ok ["10.200.0.0/16"];
      name =
        (kube.mkFleetChecks clanLib {
          "k3s:c1::alpha" = cluster 1 ["10.129.0.0/16"];
          "k3s:c2::beta" = cluster 2 ["10.130.0.0/16"];
        })
        .kube-cluster-private-pool-overlap.assertion;
      same =
        (kube.mkFleetChecks clanLib {
          "k3s:c1::alpha" = cluster 1 ["10.129.0.0/16"];
          "k3s:c2::beta" = cluster 2 ["10.129.0.0/17"];
        })
        .kube-cluster-private-pool-overlap.assertion;
    };
    expected = {
      pods = false;
      name = true;
      same = false;
    };
  };

  # KUBE GUARDS (review 2026-12-05, items 5, 8, 21): the hostPort
  # refusal, the helm finalizer exception and the status writes.
  test_admissionHostPortsStatusHelm = let
    bundle =
      mkTestBundleWith {
        refuseHelmCharts = true;
        hostPorts = [9100];
      }
      baseSettings;
    objs = builtins.fromJSON bundle.json;
    vapOf = name: lib.findFirst (o: o.kind == "ValidatingAdmissionPolicy" && o.metadata.name == name) null objs;
    bindingOf = name: lib.findFirst (o: o.kind == "ValidatingAdmissionPolicyBinding" && o.metadata.name == name) null objs;
    hostPorts = vapOf "clan-host-ports-pods";
    status = vapOf "clan-status-annotations";
    helm = vapOf "clan-no-helm-charts";
    statusRule = builtins.head status.spec.matchConstraints.resourceRules;
    expressions = policy: map (v: v.expression) policy.spec.validations;
  in {
    expr = {
      # item 5: no hostPort unless the pod is on the host's network (the
      # Cilium agent, envoy, operator); every namespace (no selector)
      hostPortRefused = builtins.head (expressions hostPorts);
      hostServicePort = lib.any (lib.hasInfix "[9100]") (expressions hostPorts);
      hostPortsEveryNamespace = !((bindingOf "clan-host-ports-pods").spec ? matchResources);
      # item 21: the status subresources, UPDATE only; only a change of
      # an annotation is judged (a kubelet's status write passes)
      statusResources = statusRule.resources;
      statusOperations = statusRule.operations;
      judgesChangesOnly = lib.any (v: lib.hasInfix "oldObject.metadata.annotations" v.expression) status.spec.variables;
      poolLabelKept = lib.any (lib.hasInfix "oldObject.metadata.labels['clan.lol/pool']") (expressions status);
      # the main policies do not match a status write (a pod admitted
      # before keeps its status updates)
      mainRules = map (name: (builtins.head (vapOf name).spec.matchConstraints.resourceRules).resources) ["clan-cilium-annotations" "clan-host-ports-pods" "clan-service-sources"];
      # item 8: an object being deleted may lose its finalizer
      helmFinalizer = expressions helm;
    };
    expected = {
      hostPortRefused = "(has(object.spec.hostNetwork) && object.spec.hostNetwork) || variables.containers.all(c, !has(c.ports) || c.ports.all(p, !has(p.hostPort)))";
      hostServicePort = true;
      hostPortsEveryNamespace = true;
      statusResources = ["pods/status" "services/status" "namespaces/status"];
      statusOperations = ["UPDATE"];
      judgesChangesOnly = true;
      poolLabelKept = true;
      mainRules = [["pods" "namespaces"] ["pods"] ["services"]];
      helmFinalizer = ["request.operation == 'UPDATE' && has(oldObject.metadata.deletionTimestamp) && has(object.spec) == has(oldObject.spec) && (!has(object.spec) || object.spec == oldObject.spec)"];
    };
  };

  # KUBE GUARDS (item 3): the guard copy. One ConfigMap in the bundle
  # holds every admission policy and binding and the guard policies' API
  # objects, as applied (labels and config hash), far below the 1 MiB a
  # ConfigMap holds. The mutated fields the re-judge compares are
  # exactly the fields the mutating policies patch.
  test_guardCopy = let
    bundle = mkTestBundleWith {refuseHelmCharts = true;} baseSettings;
    objs = builtins.fromJSON bundle.json;
    copy = lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == kube.render.guardCopy.name) null objs;
    stored = builtins.fromJSON copy.data.${kube.render.guardCopy.key};
    cilium = builtins.fromJSON copy.data.${kube.render.guardCopy.ciliumKey};
    ids = os: lib.sort builtins.lessThan (map (o: "${o.kind}/${o.metadata.name}") os);
    isGuard = o: lib.hasSuffix "AdmissionPolicy" o.kind || lib.hasSuffix "AdmissionPolicyBinding" o.kind || (o.kind == "CiliumClusterwideNetworkPolicy" && lib.hasPrefix "clan-" o.metadata.name);
    patched = map (o: (builtins.head o.spec.mutations).jsonPatch.expression) (lib.filter (o: o.kind == "MutatingAdmissionPolicy") objs);
  in {
    expr = {
      inherit (copy.metadata) namespace;
      cluster = copy.metadata.labels."clan.lol/cluster" or null;
      inherit (stored) kind;
      sameObjects = ids stored.items == ids (lib.filter isGuard objs);
      asApplied = stored.items == lib.filter isGuard objs;
      podGuards = lib.filter (lib.hasPrefix "CiliumClusterwideNetworkPolicy/") (ids stored.items);
      noCilium = lib.all (o: o.kind != "DaemonSet" && o.kind != "CiliumLoadBalancerIPPool") stored.items;
      underLimit = bundle.guards.bytes < 512 * 1024 && bundle.guards.bytes > 0;
      fieldsMatchPatches = lib.all (field: lib.any (lib.hasInfix "/spec/${field}'") patched) kube.render.mutatedFields && builtins.length patched == builtins.length kube.render.mutatedFields;
      # R23, DP-K30: the drift baseline, as applied: the bundle id, the
      # safety keys of cilium-config, every BGP, LB-IPAM and pod pool
      # object with its spec
      ciliumId = cilium.configHash == (lib.findFirst (o: o.metadata.name == "cilium-config") null objs).metadata.labels."clan.lol/config-hash";
      ciliumKeys =
        lib.all (key: lib.elem key kube.render.ciliumDrift.configKeys) (builtins.attrNames cilium.config.data)
        && lib.all (key: cilium.config.data ? ${key}) ["enable-host-legacy-routing" "bpf-lb-sock" "static-cnp-path" "ipv4-native-routing-cidr" "ipv6-native-routing-cidr" "kube-proxy-replacement" "enable-policy"];
      ciliumObjects = lib.sort builtins.lessThan (map (o: "${o.kind}/${o.name}") cilium.objects) == ids (lib.filter (o: lib.elem o.kind kube.render.ciliumDrift.kinds) objs);
      ciliumSpecs = lib.all (o: o.spec == (lib.findFirst (x: x.kind == o.kind && x.metadata.name == o.name) null objs).spec && o.resource == "${lib.toLower o.kind}s.cilium.io") cilium.objects;
    };
    expected = {
      ciliumId = true;
      ciliumKeys = true;
      ciliumObjects = true;
      ciliumSpecs = true;
      namespace = "kube-system";
      cluster = instanceName;
      kind = "List";
      sameObjects = true;
      asApplied = true;
      podGuards = [
        "CiliumClusterwideNetworkPolicy/clan-outside-to-pods"
        "CiliumClusterwideNetworkPolicy/clan-pods-off-limits"
      ];
      noCilium = true;
      underLimit = true;
      fieldsMatchPatches = true;
    };
  };
  # F7 (review 2026-12-08): the bundle reads back the static policy
  # directory: a manifest whose agent would start without it
  # (DirectoryOrCreate), or loads another path, throws at eval.
  test_staticPolicyDirectoryReadBack = let
    edited = from: to:
      builtins.toFile "cilium-edited.yaml" (builtins.replaceStrings [from] [to] (builtins.readFile baseManifest));
    throws = manifest: !(builtins.tryEval (builtins.deepSeq (mkTestBundleWith {baseManifest = manifest;} baseSettings).json true)).success;
  in {
    expr = {
      asShipped = throws baseManifest;
      orCreate = throws (edited "type: Directory\n" "type: DirectoryOrCreate\n");
      otherPath = throws (edited "static-cnp-path: /var/lib/clan-cnp" "static-cnp-path: /var/lib/elsewhere");
    };
    expected = {
      asShipped = false;
      orCreate = true;
      otherPath = true;
    };
  };

  # B12: cluster-admin is bound to the admin kubeconfig's user only (no
  # system:masters); without the user no binding renders. B8: only the
  # ClusterMesh API server's own Service may request its VIP.
  test_adminBindingAndMeshVip = let
    objs = builtins.fromJSON (mkTestBundleWith {adminUser = "clan-admin-0123";} baseSettings).json;
    plain = builtins.fromJSON (mkTestBundle baseSettings).json;
    binding = os: lib.findFirst (o: o.kind == "ClusterRoleBinding" && o.metadata.name == "clan-cluster-admin") null os;
    sources = lib.findFirst (o: o.kind == "ValidatingAdmissionPolicy" && o.metadata.name == "clan-service-sources") null objs;
    vipRule = lib.findFirst (v: lib.hasInfix "clustermesh-apiserver" v.expression) null sources.spec.validations;
  in {
    expr = {
      role = (binding objs).roleRef.name;
      inherit ((binding objs)) subjects;
      none = binding plain;
      vipRule = vipRule != null && lib.hasInfix "in variables.requested" vipRule.expression;
    };
    expected = {
      role = "cluster-admin";
      subjects = [
        {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "User";
          name = "clan-admin-0123";
        }
      ];
      none = null;
      vipRule = true;
    };
  };

  # D95: clanServices sets the per-cluster facts only
  test_ciliumValues_perClusterOnly = {
    expr = {
      keys = builtins.attrNames ciliumValues;
      inherit (ciliumValues) MTU devices;
      inherit (ciliumValues.cluster) name id;
    };
    expected = {
      keys = ["MTU" "cluster" "clustermesh" "devices" "ipv4NativeRoutingCIDR" "ipv6NativeRoutingCIDR" "k8sServiceHost" "k8sServicePort" "nodePort" "operator"];
      MTU = 1404;
      devices = "wg-fleet-1 wg-fleet-2";
      name = "test";
      id = 1;
    };
  };

  # D95, D1, D55, D96: the static profile as rendered (the pkgs
  # profile, read back from the bundle's ConfigMap)
  test_ciliumConfigStaticProfile = {
    expr = {
      inherit
        (ciliumConfig)
        routing-mode
        auto-direct-node-routes
        kube-proxy-replacement
        install-iptables-rules
        bpf-lb-source-range-all-types
        enable-l7-proxy
        external-envoy-proxy
        enable-hubble
        hubble-listen-address
        hubble-redact-enabled
        tofqdns-proxy-port
        ;
      gatewayApi = ciliumConfig.enable-gateway-api or "false";
      ingress = ciliumConfig.enable-ingress-controller or "false";
      envoyConfig = ciliumConfig.enable-envoy-config or "false";
      fakeKey = ciliumConfig ? clustermesh-enable;
    };
    expected = {
      routing-mode = "native";
      auto-direct-node-routes = "false";
      kube-proxy-replacement = "true";
      install-iptables-rules = "true";
      bpf-lb-source-range-all-types = "true";
      enable-l7-proxy = "true";
      external-envoy-proxy = "true";
      enable-hubble = "true";
      hubble-listen-address = ":4244";
      hubble-redact-enabled = "true";
      tofqdns-proxy-port = "10094";
      gatewayApi = "false";
      ingress = "false";
      envoyConfig = "false";
      fakeKey = false;
    };
  };

  # D96: the Relay names the agents by this cluster's name (the chart's
  # `default` fails every agent's certificate); the rest stays the chart's
  test_hubbleRelayClusterName = {
    expr = let
      lines = lib.splitString "\n" (findObj "ConfigMap" "hubble-relay-config").data."config.yaml";
    in {
      name = lib.filter (lib.hasPrefix "cluster-name:") lines;
      peer = lib.any (lib.hasPrefix "peer-service:") lines;
      ca = lib.any (lib.hasPrefix "tls-hubble-server-ca-files:") lines;
    };
    expected = {
      name = ["cluster-name: test"];
      peer = true;
      ca = true;
    };
  };

  # --- bundle tests -----------------------------------------------------

  # Two independent evals of the same inputs produce identical bytes.
  test_bundleDeterministic = {
    expr = bundle.json == bundleAgain.json;
    expected = true;
  };

  # The singleton ClusterMesh Deployment mounts this ConfigMap even though
  # the chart omits it while clustermesh.config is disabled.
  test_bundleSingletonClusterMeshUsers = {
    expr = (findObj "ConfigMap" "clustermesh-remote-users").data."users.yaml";
    expected = "users:\n";
  };

  # Post-merge invariant validation (§6.4): gatewayAPI.enabled=true throws.
  test_bundleInvariantGatewayApiThrows = {
    expr = violatingThrew;
    expected = true;
  };

  # D95: ipam.mode is the pkgs profile's; an override throws.
  test_bundleIpamOverrideRefused = {
    expr = ipamKubernetesOk;
    expected = false;
  };

  # helmValues keys with no layer-2 translation throw instead of being
  # silently dropped.
  test_bundleUnknownHelmValueThrows = {
    expr = unknownKeyThrew;
    expected = true;
  };

  # DP-K21: Node IPAM is off in the rendered cilium-config ConfigMap
  # (the chart writes the key only when it is on).
  test_bundleNodeIpamInConfigMap = {
    expr = {
      nodeIpam = ciliumConfig.enable-node-ipam or "false";
      inherit (ciliumConfig) default-lb-service-ipam enable-bgp-control-plane;
    };
    expected = {
      nodeIpam = "false";
      default-lb-service-ipam = "lbipam";
      enable-bgp-control-plane = "true";
    };
  };

  # Per-cluster identity + KPR endpoint land in the bundle. The agent
  # container is named "cilium-agent" in the committed base manifest.
  test_bundleClusterIdentityAndKpr = {
    expr = let
      ds = findObj "DaemonSet" "cilium";
      agentContainer = lib.findFirst (c: c.name == "cilium-agent") null ds.spec.template.spec.containers;
      envHost =
        (lib.findFirst (e: e.name == "KUBERNETES_SERVICE_HOST") {value = null;} agentContainer.env).value;
      envPort =
        (lib.findFirst (e: e.name == "KUBERNETES_SERVICE_PORT") {value = null;} agentContainer.env).value;
    in {
      inherit
        (ciliumConfig)
        cluster-name
        cluster-id
        routing-mode
        auto-direct-node-routes
        direct-routing-device
        install-iptables-rules
        ;
      # The native base chart still emits the inert tunnel-protocol
      # template key; the datapath signal is routing-mode + no
      # cilium_vxlan device (probe lesson), so only routing-mode is
      # asserted here.
      inherit envHost envPort;
    };
    expected = {
      cluster-name = "test";
      cluster-id = "1";
      routing-mode = "native";
      auto-direct-node-routes = "false";
      direct-routing-device = "wg-fleet-1";
      install-iptables-rules = "true";
      envHost = "kubeapi-test.example.org";
      envPort = "6443";
    };
  };

  # The dual-stack pod CIDRs land in the default CiliumPodIPPool.
  test_bundlePodIPPool = {
    expr = let
      p = findObj "CiliumPodIPPool" "default";
    in {
      v4 = p.spec.ipv4.cidrs;
      v6 = p.spec.ipv6.cidrs;
    };
    expected = {
      v4 = ["10.1.0.0/16"];
      v6 = ["fd10:1::/56"];
    };
  };

  # DP-K21: only declared pools (and the fabric pool) render as
  # CiliumLoadBalancerIPPool CRs: no pool of a node's own addresses. A
  # Service draws from a pool by the label clan.lol/pool = <pool name>.
  test_bundlePools = {
    expr = let
      objects = builtins.fromJSON bundleWithPools.json;
      pools = lib.filter (o: o.kind == "CiliumLoadBalancerIPPool") objects;
      ingress = lib.findFirst (o: o.metadata.name == "ingress") null pools;
    in {
      names = lib.sort builtins.lessThan (map (o: o.metadata.name) pools);
      ingressBlocks = ingress.spec.blocks;
      ingressSelector = ingress.spec.serviceSelector.matchLabels;
    };
    expected = {
      names = ["ingress" "test-fabric"];
      ingressBlocks = [
        {cidr = "203.0.113.0/28";}
        {cidr = "fd20:99::/64";}
      ];
      ingressSelector."clan.lol/pool" = "ingress";
    };
  };

  # D46: the uniform clan CoreDNS renders in the minimal base — Service
  # pinned to the derived clusterDNS IP, rewrites folded into the Corefile,
  # digest-pinned image.
  test_bundleCoreDNSMinimal = {
    expr = let
      objects = builtins.fromJSON bundleWithPools.json;
      deploy = lib.findFirst (o: o.kind == "Deployment" && o.metadata.name == "coredns") null objects;
      svc = lib.findFirst (o: o.kind == "Service" && o.metadata.name == "kube-dns") null objects;
      cm = lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "coredns") null objects;
      sa = lib.findFirst (o: o.kind == "ServiceAccount" && o.metadata.name == "coredns") null objects;
      crb =
        lib.findFirst (
          o: o.kind == "ClusterRoleBinding" && o.metadata.name == "coredns"
        )
        null
        objects;
      container = lib.findFirst (c: c.name == "coredns") null deploy.spec.template.spec.containers;
      legacyCm =
        lib.findFirst (
          o: o.kind == "ConfigMap" && o.metadata.name == "coredns-custom"
        )
        null
        objects;
    in {
      deployPresent = deploy != null;
      saPresent = sa != null;
      crbPresent = crb != null;
      clusterIP = svc.spec.clusterIP;
      rewriteFolded = lib.hasInfix "rewrite name suffix svc.test.example.org svc.cluster.local answer auto" cm.data.Corefile;
      clusterLocalZone = lib.hasInfix "kubernetes cluster.local in-addr.arpa ip6.arpa" cm.data.Corefile;
      imageDigestPinned = lib.hasInfix "@sha256:" container.image;
      # minimal mode: the legacy distro-import ConfigMap is NOT rendered
      # (rewrites fold into the clan Corefile)
      legacyAbsent = legacyCm == null;
      replicas = deploy.spec.replicas;
      dnsPolicy = deploy.spec.template.spec.dnsPolicy;
    };
    expected = {
      deployPresent = true;
      saPresent = true;
      crbPresent = true;
      clusterIP = "10.2.0.10";
      rewriteFolded = true;
      clusterLocalZone = true;
      imageDigestPinned = true;
      legacyAbsent = true;
      replicas = 2;
      dnsPolicy = "Default";
    };
  };

  # Every object carries the §6.11 manifest labels incl. config-hash.
  test_bundleManifestLabelsEverywhere = {
    expr =
      lib.all (
        o: let
          l = o.metadata.labels or {};
        in
          (l."app.kubernetes.io/managed-by" or null)
          == "clan"
          && (l."clan.lol/cluster" or null) == instanceName
          && l ? "clan.lol/component"
          && l ? "clan.lol/config-hash"
      )
      bundleObjects;
    expected = true;
  };

  # Kubernetes label VALUES cap at 63 bytes — a full sha256 hex (64 chars)
  # is rejected by the apiserver ("must be no more than 63 bytes"). The
  # config-hash label carries a 32-hex-char prefix; the bundle's configHash
  # output stays full-length. Every label value on every object must fit.
  test_bundleLabelValuesFitKubernetes = {
    expr = {
      tooLong =
        lib.concatMap (
          o:
            map (kv: "${o.kind}/${o.metadata.name}:${kv.name}") (
              lib.filter (kv: builtins.stringLength kv.value > 63) (lib.attrsToList (o.metadata.labels or {}))
            )
        )
        bundleObjects;
      hashLabel = (builtins.head bundleObjects).metadata.labels."clan.lol/config-hash";
    };
    expected = {
      tooLong = [];
      hashLabel = builtins.substring 0 32 bundle.configHash;
    };
  };

  # Every container in every pod template carries a non-empty image: a
  # named-container patch keyed on the wrong name silently APPENDS an
  # imageless phantom container that the apiserver rejects
  # (spec.template.spec.containers[i].image is Required). The cilium-agent
  # container must exist exactly once and carry the KPR endpoint env — and
  # so must the API-talking init containers (config runs cilium-dbg
  # build-config against the API; clean-cilium-state runs the cleanup
  # client), exactly as the chart renders them when k8sServiceHost is set.
  test_bundleContainersHaveImages = {
    expr = let
      imageless =
        lib.concatMap (
          o: let
            t = o.spec.template.spec or null;
          in
            if t == null
            then []
            else
              map (c: "${o.kind}/${o.metadata.name}:${c.name or "?"}") (
                lib.filter (c: (c.image or "") == "") ((t.containers or []) ++ (t.initContainers or []))
              )
        )
        bundleObjects;
      ds = findObj "DaemonSet" "cilium";
      agentContainers = lib.filter (c: c.name == "cilium-agent") ds.spec.template.spec.containers;
      agentEnv = map (e: e.name) (builtins.head agentContainers).env;
      initEnvs = map (c: map (e: e.name) c.env) (
        lib.filter (
          c:
            lib.elem c.name [
              "config"
              "clean-cilium-state"
            ]
        )
        ds.spec.template.spec.initContainers
      );
    in {
      inherit imageless;
      agentContainerCount = builtins.length agentContainers;
      agentHasKprEnv = lib.all (e: lib.elem e agentEnv) [
        "KUBERNETES_SERVICE_HOST"
        "KUBERNETES_SERVICE_PORT"
      ];
      initKprEnvCount = builtins.length (lib.filter (lib.elem "KUBERNETES_SERVICE_HOST") initEnvs);
    };
    expected = {
      imageless = [];
      agentContainerCount = 1;
      agentHasKprEnv = true;
      initKprEnvCount = 2;
    };
  };

  # Every container image reference in the bundle is digest-pinned: the
  # artifact-flake Cilium images plus the clan CoreDNS image (D46). The
  # validateBundle check enforces that the committed base manifest's
  # references survive unchanged.
  test_bundleImagesPinned = {
    expr = let
      imageStringsOf = v:
        if builtins.isAttrs v
        then lib.concatMap (kv: imageStringsOf kv.value) (lib.attrsToList v)
        else if builtins.isList v
        then lib.concatMap imageStringsOf v
        else if
          builtins.isString v
          && (lib.hasPrefix "quay.io/cilium/" v || lib.hasPrefix "registry.k8s.io/coredns/" v)
        then [v]
        else [];
      images = lib.unique (lib.concatMap imageStringsOf bundleObjects);
    in {
      count = builtins.length images;
      allDigestPinned = lib.all (i: lib.hasInfix "@sha256:" i) images;
    };
    expected = {
      # agent, Envoy, operator, clustermesh-apiserver, Hubble Relay, UI
      # and UI backend, and the clan CoreDNS
      count = 8;
      allDigestPinned = true;
    };
  };

  # The mkLBService helper pins ETP Local + the LB-IPAM class (invariants
  # 5/6) for clan-rendered external-facing Services.
  test_mkLBService = {
    expr = kube.render.mkLBService {
      name = "probe";
      namespace = "kube-system";
      inherit manifestLabels;
      ports = [
        {
          port = 80;
          targetPort = 8080;
        }
      ];
      selector.app = "probe";
    };
    expected = {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        name = "probe";
        namespace = "kube-system";
        labels = manifestLabels;
      };
      spec = {
        type = "LoadBalancer";
        externalTrafficPolicy = "Local";
        loadBalancerClass = "io.cilium/bgp-control-plane";
        ports = [
          {
            port = 80;
            targetPort = 8080;
          }
        ];
        selector.app = "probe";
      };
    };
  };

  # Pool assertions (D8, DP-K21): overlap, a node's own address, the
  # removed deliveries, floating coverage.
  test_poolOverlapAssertion = {
    expr = failedAssertion (kube.assertions.mkPoolAssertions {
      inherit instanceName members;
      ciliumId = 1;
      settings = evalSettings {
        pools.one = {
          blocks = ["198.51.100.0/28"];
          delivery = "shared-bgp";
        };
        pools.two = {
          blocks = ["198.51.100.8/29"];
          delivery = "shared-bgp";
        };
      };
    }) "overlapping pool blocks";
    expected = true;
  };

  # DP-K21: a Service on a node's own address takes the node's ports
  # past its firewall; no pool block may hold one.
  test_poolHoldsNodeAddress = let
    with' = blocks:
      failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        nodeAddresses = ["10.0.0.1/32" "fd00::1/128" "192.168.1.2/32"];
        settings = evalSettings {
          pools.nodes = {
            inherit blocks;
            delivery = "shared-bgp";
          };
        };
      }) "holds a node's own address";
  in {
    expr = {
      exact = with' ["10.0.0.1/32"];
      inside = with' ["192.168.1.0/24"];
      v6 = with' ["fd00::/64"];
      free = with' ["198.51.100.0/28"];
    };
    expected = {
      exact = true;
      inside = true;
      v6 = true;
      free = false;
    };
  };

  # DP-F5, R1: the fabric-delivered pools hold at most the fabric's
  # route budget per family (with the default fabric pool: a /24 and a
  # /120); a public pool has the same bound; a Service pool that BGP
  # does not carry is not counted. The default fabric block is a /120,
  # and the node's Cilium session limit comes from the same budget.
  test_poolRouteBudget = let
    with' = pools:
      failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        settings = evalSettings {inherit pools;};
      }) "LoadBalancer routes per cluster and family";
    bgp = blocks: {
      inherit blocks;
      delivery = "shared-bgp";
    };
  in {
    expr = {
      defaults = with' {};
      v6Slash64 = with' {big = bgp ["fd30::/64"];};
      v6Fits = with' {small = bgp ["fd30::/120"];};
      v4Sum = with' {
        a = bgp ["198.51.100.0/23"];
        b = bgp ["203.0.112.0/23"];
      };
      publicBig = with' {web = bgp ["2001:db8:5::/64"] // {public = true;};};
      publicFits = with' {web = bgp ["203.0.113.8/29"] // {public = true;};};
      fabricBlock =
        ((import ../bgp.nix {inherit lib;}).fabricBlocks {
          ciliumId = 3;
          settings = evalSettings {};
        }).v6;
      inherit ((import ../frr.nix {inherit lib;})) routeLimit;
    };
    expected = {
      defaults = false;
      v6Slash64 = true;
      v6Fits = false;
      v4Sum = true;
      publicBig = true;
      publicFits = false;
      fabricBlock = "fd11:3::/120";
      routeLimit = 2112;
    };
  };

  # DP-K21: the deliveries that needed Node IPAM or a cloud controller
  # are gone, and so is `floating` (a moving address is a floating edge
  # entry, DP-K22): the option type refuses them.
  test_poolScopeModeAssertion = {
    expr = map (delivery:
      (builtins.tryEval (builtins.deepSeq
        (evalSettings {
          pools.bound = {
            blocks = ["198.51.100.0/28"];
            inherit delivery;
          };
        }).pools
        true)).success) ["node-fate-bound" "external-class" "floating" "shared-bgp"];
    expected = [false false false true];
  };

  # No pool is made for a machine any more, so a pool may carry a
  # machine's name.
  test_poolNameCollisionAssertion = {
    expr = lib.filter (item: !item.assertion) (kube.assertions.mkPoolAssertions {
      inherit instanceName members;
      ciliumId = 1;
      settings = evalSettings {
        pools.node-1 = {
          blocks = ["198.51.100.32/28"];
          delivery = "shared-bgp";
        };
      };
    });
    expected = [];
  };

  # DP-K12, DP-K15: `distroDefaults` is gone; the cluster interface
  # does not know it.
  test_noDistroDefaultsOption = {
    expr = baseSettings ? distroDefaults || (builtins.tryEval (builtins.deepSeq (evalSettings {distroDefaults.enable = true;}) true)).success;
    expected = false;
  };

  # R23 (owner 2026-12-08): Cilium and the guards are always Nix-owned;
  # no option hands the bundle away.
  test_noBootstrapOffRamp = {
    expr = baseSettings ? bootstrap;
    expected = false;
  };

  test_missingClusterInitAssertion = {
    expr = let
      assertions = kube.assertions.mkClusterAssertions {
        inherit instanceName transportFacts;
        settings = baseSettings;
        roleMembers = [
          {
            machineName = "alpha";
            role = "server";
            settings = {
              clusterInit = false;
            };
          }
        ];
      };
    in
      failedAssertion assertions "exactly one server must set clusterInit";
    expected = true;
  };

  # D76: a member without a node_transport export is named.
  test_missingFabricExportAssertion = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      inherit instanceName;
      settings = baseSettings;
      transportFacts = {};
      roleMembers = oneServer;
    }) "no node_transport export from network.fabric";
    expected = true;
  };

  test_uniqueAddressesAssertion = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      inherit instanceName;
      settings = baseSettings;
      transportFacts = {
        alpha = {
          ipv4 = "10.0.0.1";
          ipv6 = "fd00::1";
        };
        beta = {
          ipv4 = "10.0.0.1";
          ipv6 = "fd00::2";
        };
      };
      roleMembers = parityMembers;
    }) "unique IPv4";
    expected = true;
  };

  # K1: one generator per token, so a distro service gives an agent the
  # agent token only.
  test_tokenGeneratorNames = {
    expr = let
      args = {
        pkgs = {
          openssl = fakePackage;
        };
        inherit instanceName;
      };
    in {
      server = builtins.attrNames (kube.vars.mkServerTokenGenerator args);
      agent = builtins.attrNames (kube.vars.mkAgentTokenGenerator args);
    };
    expected = {
      server = ["kube-server-token-test"];
      agent = ["kube-agent-token-test"];
    };
  };

  # K15: the haproxy generator has no stats password any more.
  test_haproxyGeneratorNoStatsPassword = {
    expr =
      builtins.attrNames
      (kube.vars.mkHaproxyGenerator {
        pkgs = {
          openssl = fakePackage;
          coreutils = fakePackage;
        };
        inherit instanceName;
      })."kube-haproxy-test".files;
    expected = [
      "kubeapi-ca.crt"
      "kubeapi-client.pem"
    ];
  };

  test_pkiGenerator = {
    expr = let
      pki = kube.vars.mkPkiGenerator {
        pkgs = {
          openssl = fakePackage;
          coreutils = fakePackage;
          gawk = fakePackage;
        };
        inherit instanceName;
      };
      gen = pki."kube-pki-${instanceName}";
    in {
      inherit (gen) share;
      secretFiles = builtins.sort builtins.lessThan (
        lib.filter (n: gen.files.${n}.secret or true) (builtins.attrNames gen.files)
      );
      publicFiles = builtins.sort builtins.lessThan (
        lib.filter (n: !(gen.files.${n}.secret or true)) (builtins.attrNames gen.files)
      );
    };
    expected = {
      share = true;
      secretFiles = [
        "client-ca.key"
        "etcd-peer-ca.key"
        "etcd-server-ca.key"
        "intermediate-ca.key"
        "request-header-ca.key"
        "root-ca.key"
        "server-ca.key"
        "service.key"
      ];
      publicFiles = [
        "ca-hash"
        "client-ca.crt"
        "etcd-peer-ca.crt"
        "etcd-server-ca.crt"
        "intermediate-ca.pem"
        "request-header-ca.crt"
        "root-ca.pem"
        "server-ca.crt"
      ];
    };
  };

  test_haproxyGenerator = {
    expr = let
      gen =
        (kube.vars.mkHaproxyGenerator {
          pkgs = {
            openssl = fakePackage;
            coreutils = fakePackage;
          };
          inherit instanceName;
        })."kube-haproxy-${instanceName}";
    in {
      inherit (gen) share dependencies;
      clientPem =
        gen.files."kubeapi-client.pem"
        // {
          # runtime-only attrs are fine to compare here
        };
      caCrtPublic = !(gen.files."kubeapi-ca.crt".secret or true);
    };
    expected = {
      share = true;
      dependencies = ["kube-pki-test"];
      clientPem = {
        owner = "haproxy";
        group = "haproxy";
        mode = "0400";
        restartUnits = ["haproxy.service"];
      };
      caCrtPublic = true;
    };
  };

  test_adminKubeconfigGeneratorServerUrl = {
    expr = let
      gen =
        (kube.vars.mkAdminKubeconfigGenerator {
          pkgs = {
            openssl = fakePackage;
            coreutils = fakePackage;
          };
          inherit instanceName;
          server = "https://kubeapi-test.example.org:7443";
        })."kube-admin-kubeconfig-${instanceName}";
    in {
      inherit (gen) share dependencies;
      hasServerUrl = lib.hasInfix "server: https://kubeapi-test.example.org:7443" gen.script;
    };
    expected = {
      share = true;
      dependencies = ["kube-pki-test"];
      hasServerUrl = true;
    };
  };

  # K10, D304: people's identities (a per-generation user, B12), the HAProxy
  # health check, the CAs and the mesh leaves have long lives (one expiry
  # on every node at once is an outage of its own); every serial is
  # random (no fixed 1/3, no sequential serial file).
  test_certificateValidityAndSerials = let
    fakePkgs = {
      openssl = fakePackage;
      coreutils = fakePackage;
      gawk = fakePackage;
    };
    scripts = {
      pki =
        (kube.vars.mkPkiGenerator {
          pkgs = fakePkgs;
          inherit instanceName;
        })."kube-pki-${instanceName}".script;
      haproxy =
        (kube.vars.mkHaproxyGenerator {
          pkgs = fakePkgs;
          inherit instanceName;
        })."kube-haproxy-${instanceName}".script;
      admin =
        (kube.vars.mkAdminKubeconfigGenerator {
          pkgs = fakePkgs;
          inherit instanceName;
          server = "https://kubeapi-test.example.org:7443";
        })."kube-admin-kubeconfig-${instanceName}".script;
      mesh = meshCertGen."kube-clustermesh-test".script;
      meshCa = meshCaGen."kube-clustermesh-ca-clan".script;
    };
    days = script: map builtins.head (builtins.filter builtins.isList (builtins.split "-days ([0-9]+)" script));
  in {
    expr = {
      days = lib.mapAttrs (_: days) scripts;
      # a command line with a fixed serial or a sequential serial file
      fixedSerial =
        lib.filterAttrs (_: s:
          builtins.any (
            l: builtins.match " *-set_serial [0-9].*" l != null || builtins.match " *-CAcreateserial.*" l != null
          ) (lib.splitString "\n" s))
        scripts;
      randomSerial = lib.mapAttrs (_: s: lib.hasInfix "-set_serial \"0x$(openssl rand -hex 16)\"" s || lib.hasInfix "rand_serial = yes" s) scripts;
    };
    expected = {
      days = {
        pki = ["7300" "3700" "3700"];
        haproxy = ["3650"];
        admin = ["3650"];
        # one per leaf: server, remote, local, admin
        mesh = ["3650" "3650" "3650" "3650"];
        meshCa = ["3650"];
      };
      fixedSerial = {};
      randomSerial = {
        pki = true;
        haproxy = true;
        admin = true;
        mesh = true;
        meshCa = true;
      };
    };
  };

  test_haproxyConfigRender = {
    expr = let
      cfg = kube.render.mkHaproxyConfig {
        inherit instanceName;
        nodeIPv4 = "192.168.77.1";
        nodeIPv6 = "fd00:77::1";
        backends = [
          {
            name = "alpha";
            ipv4 = "192.168.77.1";
            ipv6 = "fd00:77::1";
            backup = false;
          }
          {
            name = "beta";
            ipv4 = "192.168.77.2";
            ipv6 = "fd00:77::2";
            backup = true;
          }
        ];
        lbKubeapiPort = 7443;
        caCrtPath = "/run/secrets/shared/kube-haproxy-test/kubeapi-ca.crt";
        clientPemPath = "/run/secrets/shared/kube-haproxy-test/kubeapi-client.pem";
        healthCheckSni = "kubeapi-test.example.org";
      };
    in {
      # D76: the fronts bind loopback only
      bindsKubeapiLb = lib.hasInfix "bind 127.0.0.1:7443" cfg && lib.hasInfix "bind [::1]:7443" cfg;
      bindsSupervisorLb = lib.hasInfix "bind 127.0.0.1:8443" cfg && lib.hasInfix "bind [::1]:8443" cfg;
      noNodeAddressBind = !(lib.hasInfix "bind 192.168.77.1" cfg) && !(lib.hasInfix "bind [fd00:77::1]" cfg);
      # every connection to a server leaves with this node's address
      sourcePinned = lib.hasInfix "server alpha-4 192.168.77.1:6443 source 192.168.77.1\n" cfg && lib.hasInfix "server alpha-6 [fd00:77::1]:6443 source [fd00:77::1]\n" cfg;
      # K15: the read-only stats page is on loopback, with no password
      bindsStats = lib.hasInfix "bind 127.0.0.1:8404" cfg && lib.hasInfix "bind [::1]:8404" cfg;
      statsNotOnNodeAddress = !(lib.hasInfix "bind [fd00:77::1]:8404" cfg);
      noStatsPassword = !(lib.hasInfix "userlist" cfg) && !(lib.hasInfix "stats admin" cfg);
      # K15: the health check names the kubeapi FQDN, on both backends
      verifyhost = builtins.length (lib.splitString "verify required verifyhost kubeapi-test.example.org ca-file" cfg) == 3;
      backupFlag = lib.hasInfix "server beta-4 192.168.77.2:6443 source 192.168.77.1 backup" cfg;
      noBackupOnSelf = !(lib.hasInfix "server alpha-4 192.168.77.1:6443 source 192.168.77.1 backup" cfg);
      supervisorTargets9345 = lib.hasInfix "server beta-6 [fd00:77::2]:9345 source [fd00:77::1] backup" cfg;
      checkSslDataStaysRaw = lib.hasInfix "default-server check check-ssl verify required" cfg;
      supervisorChecksRealApiPort = lib.hasInfix "default-server check check-ssl port 6443" cfg;
      sni = lib.hasInfix "sni str(kubeapi-test.example.org)" cfg;
    };
    expected = {
      bindsKubeapiLb = true;
      bindsSupervisorLb = true;
      noNodeAddressBind = true;
      sourcePinned = true;
      bindsStats = true;
      statsNotOnNodeAddress = true;
      noStatsPassword = true;
      verifyhost = true;
      backupFlag = true;
      noBackupOnSelf = true;
      supervisorTargets9345 = true;
      checkSslDataStaysRaw = true;
      supervisorChecksRealApiPort = true;
      sni = true;
    };
  };

  test_pkiSyncFragment = {
    expr = let
      frag = kube.nixos.mkPkiSync {
        pkgs = {
          inherit lib;
          coreutils = "/nix/store/fake-coreutils";
          diffutils = "/nix/store/fake-diffutils";
          writeShellScript = name: text: "script:${name}:${text}";
        };
        pkiGenerator.files = {
          "server-ca.crt".path = "/run/secrets/shared/kube-pki-test/server-ca.crt";
          "server-ca.key".path = "/run/secrets/shared/kube-pki-test/server-ca.key";
          "client-ca.crt".path = "/run/secrets/shared/kube-pki-test/client-ca.crt";
          "client-ca.key".path = "/run/secrets/shared/kube-pki-test/client-ca.key";
          "request-header-ca.crt".path = "/run/secrets/shared/kube-pki-test/request-header-ca.crt";
          "request-header-ca.key".path = "/run/secrets/shared/kube-pki-test/request-header-ca.key";
          "etcd-peer-ca.crt".path = "/run/secrets/shared/kube-pki-test/etcd-peer-ca.crt";
          "etcd-peer-ca.key".path = "/run/secrets/shared/kube-pki-test/etcd-peer-ca.key";
          "etcd-server-ca.crt".path = "/run/secrets/shared/kube-pki-test/etcd-server-ca.crt";
          "etcd-server-ca.key".path = "/run/secrets/shared/kube-pki-test/etcd-server-ca.key";
          "service.key".path = "/run/secrets/shared/kube-pki-test/service.key";
        };
        tlsDir = "/var/lib/rancher/rke2/server/tls";
        beforeUnit = "rke2-server.service";
        namePrefix = "rke2-test";
      };
      unit = frag.systemd.services."rke2-test-pki-sync-tls";
    in {
      # K10: no path unit copies a changed CA into a running server
      pathUnits = frag.systemd.paths or {};
      inherit (unit) before requiredBy;
      # a missing secret fails the unit (specs/gateway.md §16.3 item 12)
      asserted = unit.unitConfig.AssertPathExists;
      skippable = unit.unitConfig ? ConditionPathExists;
      syncsTlsDir = lib.hasInfix "TLS_DIR=\"/var/lib/rancher/rke2/server/tls\"" unit.serviceConfig.ExecStart;
      syncsEtcdCas = lib.hasInfix "/etcd/peer-ca.crt" unit.serviceConfig.ExecStart;
      # a live set is never overwritten: only the first start copies
      copiesOnlyWithoutLiveSet = lib.hasInfix "if [ ! -e \"$TLS_DIR/server-ca.crt\" ]; then" unit.serviceConfig.ExecStart;
      stagesChangedSet = lib.hasInfix "STAGED_DIR=\"/var/lib/rancher/rke2/server/tls-staged\"" unit.serviceConfig.ExecStart;
    };
    expected = {
      pathUnits = {};
      before = ["rke2-server.service"];
      requiredBy = ["rke2-server.service"];
      asserted = "/run/secrets/shared/kube-pki-test/server-ca.key";
      skippable = false;
      syncsTlsDir = true;
      syncsEtcdCas = true;
      copiesOnlyWithoutLiveSet = true;
      stagesChangedSet = true;
    };
  };

  test_manifestLabels = {
    expr = kube.render.mkManifestLabels {inherit instanceName;};
    expected = {
      "app.kubernetes.io/managed-by" = "clan";
      "clan.lol/kube-cluster" = "core-component";
      "clan.lol/cluster" = "test";
      "clan.lol/component" = "bootstrap";
    };
  };

  # --- hashed cilium ids (§6.2) -------------------------------------------

  # The hash contract is pinned: changing the hash function is a
  # fleet-breaking change and must be deliberate.
  test_hashCiliumIdPinnedValues = {
    expr = {
      foo = kube.hashCiliumId "foo";
      k3s = kube.hashCiliumId "k3s";
      rke2 = kube.hashCiliumId "rke2";
      test = kube.hashCiliumId "test";
      alpha = kube.hashCiliumId "alpha";
      borg = kube.hashCiliumId "borg";
      prod = kube.hashCiliumId "prod";
      staging = kube.hashCiliumId "staging";
    };
    expected = {
      foo = 83;
      k3s = 7;
      rke2 = 39;
      test = 68;
      alpha = 106;
      borg = 94;
      prod = 10;
      staging = 96;
    };
  };

  test_resolveCiliumId = {
    expr = {
      explicit = kube.resolveCiliumId {
        instanceName = "test";
        settings = evalSettings {cilium.id = 42;};
      };
      hashed = kube.resolveCiliumId {
        instanceName = "test";
        settings = evalSettings {cilium.id = lib.mkForce null;};
      };
    };
    expected = {
      explicit = 42;
      hashed = 68;
    };
  };

  # null id is the interface default (hashed resolution happens at use).
  test_ciliumIdDefaultNull = {
    expr = (evalSettings {cilium.id = null;}).cilium.id;
    expected = null;
  };

  test_resolveCidrsDerived = {
    expr = kube.render.resolveCidrs {
      settings = baseSettings;
      ciliumId = 1;
    };
    expected = {
      clusterCidr = "10.1.0.0/16,fd10:1::/56";
      serviceCidr = "10.2.0.0/16,fd10:2::/112";
      clusterDNS = "10.2.0.10";
      podCIDRv4 = "10.1.0.0/16";
      podCIDRv6 = "fd10:1::/56";
      serviceCIDRv4 = "10.2.0.0/16";
      serviceCIDRv6 = "fd10:2::/112";
    };
  };

  # clusterDNS follows an explicit service v4 CIDR (10th address) — the
  # >127 path, where the id-derived DNS address would overflow the /8.
  test_resolveCidrsExplicitServiceDns = {
    expr =
      (kube.render.resolveCidrs {
        settings = evalSettings {
          network.podCIDRv4 = "172.16.0.0/16";
          network.serviceCIDRv4 = "172.17.0.0/16";
        };
        ciliumId = 200;
      }).clusterDNS;
    expected = "172.17.0.10";
  };

  # Explicit ids above 127 require explicit v4 CIDRs (§6.2).
  test_idAbove127RequiresCidrs = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      transportFacts = {};
      inherit instanceName;
      settings = evalSettings {cilium.id = 200;};
      roleMembers = oneServer;
    }) "above 127";
    expected = true;
  };

  test_idAbove127WithCidrsAccepted = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      transportFacts = {};
      inherit instanceName;
      settings = evalSettings {
        cilium.id = 200;
        network.podCIDRv4 = "10.200.0.0/16";
        network.serviceCIDRv4 = "10.201.0.0/16";
      };
      roleMembers = oneServer;
    }) "above 127";
    expected = false;
  };

  test_nativeRoutingCidrContainment = {
    expr =
      map
      (
        settings:
          failedAssertion (kube.assertions.mkClusterAssertions {
            transportFacts = {};
            inherit instanceName settings;
            roleMembers = oneServer;
            resolvedCidrs = kube.render.resolveCidrs {
              inherit settings;
              ciliumId = kube.resolveCiliumId {inherit instanceName settings;};
            };
          }) "nativeRoutingCIDR"
      )
      [
        (evalSettings {
          network.podCIDRv4 = "172.16.0.0/16";
          network.podCIDRv6 = "fd10:200::/56";
        })
        (evalSettings {
          network.podCIDRv4 = "10.200.0.0/16";
          network.podCIDRv6 = "fd20::/56";
        })
        (evalSettings {
          network.podCIDRv4 = "10.200.0.0/16";
          network.podCIDRv6 = "fd10:200::/56";
        })
        # D49: the native ranges are an option; the derived CIDRs then
        # lie outside, and explicit ones inside pass
        (evalSettings {network.nativeRoutingCIDRv4 = "100.64.0.0/10";})
        (evalSettings {
          network = {
            nativeRoutingCIDRv4 = "100.64.0.0/10";
            podCIDRv4 = "100.64.0.0/16";
            podCIDRv6 = "fd10:200::/56";
            serviceCIDRv4 = "100.65.0.0/16";
            serviceCIDRv6 = "fd10:201::/112";
          };
        })
        (evalSettings {
          network = {
            nativeRoutingCIDRv4 = "100.64.0.0/10";
            podCIDRv4 = "100.64.0.0/16";
            podCIDRv6 = "fd10:200::/56";
            serviceCIDRv4 = "10.65.0.0/16";
            serviceCIDRv6 = "fd10:201::/112";
          };
        })
      ];
    expected = [
      true
      true
      false
      true
      false
      true
    ];
  };

  # D49: the profile and the cilium-config follow the option; a helm
  # value that contradicts it throws
  test_nativeRoutingCidrOption = let
    settings = evalSettings {
      network = {
        nativeRoutingCIDRv4 = "100.64.0.0/10";
        podCIDRv4 = "100.64.0.0/16";
        podCIDRv6 = "fd10:200::/56";
        serviceCIDRv4 = "100.65.0.0/16";
        serviceCIDRv6 = "fd10:201::/112";
      };
    };
    values = mkCilium {
      inherit settings transportFacts instanceName;
      k8sServiceHost = "kubeapi-test.example.org";
    };
    contradicted = builtins.tryEval (builtins.deepSeq (mkCilium {
        settings = evalSettings {cilium.helmValues.ipv4NativeRoutingCIDR = "10.0.0.0/8";};
        inherit transportFacts instanceName;
        k8sServiceHost = "kubeapi-test.example.org";
      })
      true);
    contradictedOption = builtins.tryEval (builtins.deepSeq (mkCilium {
        settings = evalSettings {
          network.nativeRoutingCIDRv4 = "100.64.0.0/10";
          cilium.helmValues.ipv4NativeRoutingCIDR = "10.0.0.0/8";
        };
        inherit transportFacts instanceName;
        k8sServiceHost = "kubeapi-test.example.org";
      })
      true);
  in {
    expr = {
      inherit (values) ipv4NativeRoutingCIDR ipv6NativeRoutingCIDR;
      sameAsDefault = contradicted.success;
      contradicts = contradictedOption.success;
    };
    expected = {
      ipv4NativeRoutingCIDR = "100.64.0.0/10";
      ipv6NativeRoutingCIDR = "fd10::/16";
      sameAsDefault = true;
      contradicts = false;
    };
  };

  # All members must resolve the same id — per-member pin drift rejected.
  test_memberIdDriftRejected = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      transportFacts = {};
      inherit instanceName;
      settings = baseSettings;
      roleMembers = [
        {
          machineName = "alpha";
          role = "server";
          settings = {
            clusterInit = true;
            cilium.id = 70;
          };
        }
      ];
    }) "same cilium.id";
    expected = true;
  };

  # --- topology labels (invariant 7) --------------------------------------

  test_topologyEmptyRejected = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      transportFacts = {};
      inherit instanceName;
      settings = baseSettings;
      roleMembers = [
        {
          machineName = "alpha";
          role = "server";
          settings = {
            clusterInit = true;
            topology.region = "";
          };
        }
      ];
    }) "topology.region/zone must be non-empty";
    expected = true;
  };

  test_topologyNullAndOverrideAccepted = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      transportFacts = {};
      inherit instanceName;
      settings = baseSettings;
      roleMembers = [
        {
          machineName = "alpha";
          role = "server";
          settings = {
            clusterInit = true;
            topology.region = "hel1";
          };
        }
      ];
    }) "topology.region/zone must be non-empty";
    expected = false;
  };

  # --- every member rides the fabric (D76) --------------------------------

  test_postureMissingFactsRejected = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      inherit instanceName;
      settings = baseSettings;
      transportFacts = {
        alpha = {
          ipv4 = "10.42.0.1";
          ipv6 = "fd10:42::1";
        };
      };
      roleMembers = [
        {
          machineName = "alpha";
          role = "server";
          settings = {
            clusterInit = true;
            network.fabric = "fleet";
          };
        }
        {
          machineName = "beta";
          role = "agent";
          settings = {
            clusterInit = false;
            network.fabric = "fleet";
          };
        }
      ];
    }) "no node_transport export from network.fabric";
    expected = true;
  };

  test_postureUniformAccepted = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      inherit instanceName;
      settings = baseSettings;
      transportFacts = {
        alpha = {
          ipv4 = "10.42.0.1";
          ipv6 = "fd10:42::1";
        };
        beta = {
          ipv4 = "10.42.0.2";
          ipv6 = "fd10:42::2";
        };
      };
      roleMembers = [
        {
          machineName = "alpha";
          role = "server";
          settings = {
            clusterInit = true;
            network.fabric = "fleet";
          };
        }
        {
          machineName = "beta";
          role = "agent";
          settings = {
            clusterInit = false;
            network.fabric = "fleet";
          };
        }
      ];
    }) "no node_transport export from network.fabric";
    expected = false;
  };

  # --- cross-role parity (per-machine cluster-level settings) ---------------

  test_parityUniformAccepted = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      inherit instanceName;
      settings = baseSettings;
      transportFacts = {};
      roleMembers = parityMembers;
      roleSettings = [
        {
          name = "server/alpha";
          settings = baseSettings;
        }
        {
          name = "agent/beta";
          settings = baseSettings;
        }
      ];
    }) "identical across all machines";
    expected = false;
  };

  # Per-machine overrides are covered: a drifted machine is named
  # "<role>/<machine>" in the message.
  test_parityMachineDriftRejected = {
    expr = let
      assertions = kube.assertions.mkClusterAssertions {
        inherit instanceName;
        settings = baseSettings;
        transportFacts = {};
        roleMembers = parityMembers;
        roleSettings = [
          {
            name = "server/alpha";
            settings = baseSettings;
          }
          {
            name = "agent/beta";
            settings = evalSettings {cilium.id = 2;};
          }
        ];
      };
      driftAssertion =
        lib.findFirst (
          item: !item.assertion && lib.hasInfix "identical across all machines" item.message
        )
        null
        assertions;
    in {
      fires = driftAssertion != null;
      namesMember = driftAssertion != null && lib.hasInfix "agent/beta" driftAssertion.message;
    };
    expected = {
      fires = true;
      namesMember = true;
    };
  };

  test_parityFabricSettingsDriftRejected = {
    expr = failedAssertion (kube.assertions.mkClusterAssertions {
      inherit instanceName;
      settings = baseSettings;
      transportFacts = {};
      roleMembers = parityMembers;
      roleSettings = [
        {
          name = "server/alpha";
          settings = baseSettings;
        }
        {
          name = "agent/beta";
          settings = evalSettings {fabric.ipv4Block = "100.64.7.0/24";};
        }
      ];
    }) "identical across all machines";
    expected = true;
  };

  # --- fleet checks (§6.2, D16/D33) ----------------------------------------

  test_fleetChecksCleanTreePasses = {
    expr = lib.mapAttrs (_: c: c.assertion) fleetChecksPass;
    expected = {
      edge-entry-one-owner = true;
      edge-entry-public-pool = true;
      fleet-schema-versions = true;
      kube-cluster-meshed-cidr-overlap = true;
      kube-cluster-mesh-group-uniformity = true;
      kube-cluster-mesh-peers = true;
      kube-cluster-mesh-vip-collisions = true;
      kube-cluster-node-in-two-clusters = true;
      kube-cluster-one-cluster-per-site = true;
      kube-cluster-private-pool-overlap = true;
      kube-cluster-unique-bgp-asns = true;
      kube-cluster-unique-cilium-ids = true;
      kube-cluster-unique-names = true;
    };
  };

  # DP-E1, DP-E2: a fleet whose machines carry exports of two schema
  # versions does not evaluate; an entry address has one owner.
  test_fleetCheckSchemaAndEntries = let
    mixed = kube.mkFleetChecks clanLib {
      "edge:a:border:b1".edge = {
        schemaVersion = 1;
        entries.web.addresses = ["203.0.113.0/28"];
      };
      "edge:b:border:b2".edge = {
        schemaVersion = 2;
        entries.other.addresses = ["203.0.113.8/29"];
      };
      "routed-fabric:mesh:leaf:b1".node_transport.schemaVersion = 1;
    };
    clean = kube.mkFleetChecks clanLib {
      "edge:a:border:b1".edge = {
        schemaVersion = 1;
        entries.web.addresses = ["203.0.113.0/28"];
      };
      # the same instance on another border: one owner
      "edge:a:border:b2".edge = {
        schemaVersion = 1;
        entries.web.addresses = ["203.0.113.0/28"];
      };
    };
  in {
    expr = {
      versions = mixed.fleet-schema-versions.assertion;
      names = lib.hasInfix "edge:b:border:b2: edge has schema version 2" mixed.fleet-schema-versions.message;
      owners = mixed.edge-entry-one-owner.assertion;
      cleanVersions = clean.fleet-schema-versions.assertion;
      cleanOwners = clean.edge-entry-one-owner.assertion;
      # R27: an export without a version is wrong, not skipped
      unversioned = (kube.mkFleetChecks clanLib {"routed-fabric:mesh:leaf:b1".fabric_origin.prefixes = ["192.0.2.0/24"];}).fleet-schema-versions.assertion;
      # fabric_origin carries its version
      originVersion = (lib.evalModules {modules = [../../../services/routed-fabric/fabric-origin-interface.nix];}).config.schemaVersion;
    };
    expected = {
      versions = false;
      names = true;
      owners = false;
      cleanVersions = true;
      cleanOwners = true;
      unversioned = false;
      originVersion = 1;
    };
  };

  test_fleetCheckNodeInTwoClusters = {
    expr = let
      check = (kube.mkFleetChecks clanLib fleetExportsOverlap).kube-cluster-node-in-two-clusters;
    in {
      inherit (check) assertion;
      namesMachine = lib.hasInfix "alpha" check.message;
      namesBoth = lib.hasInfix "rke2/prod" check.message && lib.hasInfix "k3s/prod2" check.message;
    };
    expected = {
      assertion = false;
      namesMachine = true;
      namesBoth = true;
    };
  };

  test_fleetCheckIdCollision = {
    expr = let
      check = (kube.mkFleetChecks clanLib fleetExportsIdCollision).kube-cluster-unique-cilium-ids;
    in {
      inherit (check) assertion;
      namesInstances = lib.hasInfix "rke2/prod" check.message && lib.hasInfix "k3s/staging" check.message;
    };
    expected = {
      assertion = false;
      namesInstances = true;
    };
  };

  test_fleetCheckNameCollision = {
    expr = let
      check = (kube.mkFleetChecks clanLib fleetExportsNameCollision).kube-cluster-unique-names;
    in {
      inherit (check) assertion;
      namesInstances = lib.hasInfix "rke2/prod" check.message && lib.hasInfix "k3s/prod" check.message;
    };
    expected = {
      assertion = false;
      namesInstances = true;
    };
  };

  test_fleetCheckMeshedCidrOverlap = {
    expr = let
      check = (kube.mkFleetChecks clanLib fleetExportsCidrOverlap).kube-cluster-meshed-cidr-overlap;
    in {
      inherit (check) assertion;
      namesInstances = lib.hasInfix "rke2/prod" check.message && lib.hasInfix "k3s/staging" check.message;
    };
    expected = {
      assertion = false;
      namesInstances = true;
    };
  };

  # The same CIDR overlap in SEPARATE mesh groups is allowed (the trust
  # domains never route into each other).
  test_fleetCheckSeparateGroupsAllowOverlap = {
    expr =
      (kube.mkFleetChecks clanLib fleetExportsCidrSeparateGroups)
      .kube-cluster-meshed-cidr-overlap.assertion;
    expected = true;
  };

  # The bootstrap-apply oneshot (D40, revised G11): etc path, SSA apply,
  # re-run on a changed bundle, CRDs before CRs, bounded retry, prune.
  test_bootstrapApplyFragment = {
    expr = let
      frag = kube.mkBootstrapApply {
        pkgs = {
          kubectl = "/nix/store/fake-kubectl";
          coreutils = "/nix/store/fake-coreutils";
          jq = "/nix/store/fake-jq";
          yq-go = "/nix/store/fake-yq";
          gnugrep = "/nix/store/fake-gnugrep";
          util-linux = "/nix/store/fake-util-linux";
          writeShellScript = name: text: "script:${name}:${text}";
        };
        nodeName = "alpha";
        # the deployed file, as a specialisation or a deploy changes it
        config.environment.etc."clan-bootstrap/test/bundle.yaml".source = "/nix/store/deployed-bundle.yaml";
        inherit instanceName;
        namePrefix = "k3s";
        serverUnit = "k3s.service";
        kubeconfigPath = "/etc/rancher/k3s/k3s.yaml";
        bundle = "/nix/store/fake-bundle.yaml";
      };
      unit = frag.systemd.services."k3s-test-bootstrap-apply";
      script = unit.serviceConfig.ExecStart;
      has = s: lib.hasInfix s script;
      pos = s: lib.stringLength (builtins.head (lib.splitString s script));
    in {
      etcSource = frag.environment.etc."clan-bootstrap/test/bundle.yaml".source;
      inherit (unit) after requires restartTriggers;
      inherit (unit.serviceConfig) Type RemainAfterExit Restart RestartSec RestartMaxDelaySec;
      inherit (unit.unitConfig) StartLimitIntervalSec StartLimitBurst;
      ssaApply = has "kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap";
      waitsReadyz = has "get --raw=/readyz";
      waitsEstablished = has "wait --for=condition=Established";
      crdsBeforeCrs = pos "condition=Established" < pos ''-f "$work/crs.json"'' && pos ''-f "$work/base.json"'' < pos "condition=Established";
      boundedCrdWait = has "SECONDS + 900";
      prunesBySelector = has "-l 'clan.lol/cluster=test'";
      # kubectl hides managedFields unless asked (k3s-single, G11)
      prunesOwnObjectsOnly = has ''.manager == "clan-bootstrap"'' && has "--show-managed-fields";
      prunesAfterApply = pos ''-f "$work/crs.json"'' < pos "api-resources";
      # R23: the writer Lease before any apply, a lock between the deploy
      # unit and the repair timer, the Lease released on stop
      leaseFirst = pos "clan-writer-test" < pos ''-f "$work/base.json"'' && has "WRITER CONFLICT";
      locked = has "flock 9";
      releases = lib.hasInfix "release" unit.serviceConfig.ExecStop;
      repairTimer = frag.systemd.timers."k3s-test-bootstrap-repair".timerConfig.OnUnitInactiveSec;
    };
    expected = {
      etcSource = "/nix/store/fake-bundle.yaml";
      leaseFirst = true;
      locked = true;
      releases = true;
      repairTimer = "300s";
      after = ["k3s.service" "kube-cluster-test-image-digest-aliases.service"];
      requires = ["k3s.service"];
      restartTriggers = ["/nix/store/deployed-bundle.yaml"];
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = 10;
      RestartMaxDelaySec = 120;
      StartLimitIntervalSec = 3600;
      StartLimitBurst = 12;
      ssaApply = true;
      waitsReadyz = true;
      waitsEstablished = true;
      crdsBeforeCrs = true;
      boundedCrdWait = true;
      prunesBySelector = true;
      prunesOwnObjectsOnly = true;
      prunesAfterApply = true;
    };
  };

  # The ClusterMesh secrets oneshot (K4, K8): a regenerated leaf key
  # restarts it, key material never reaches a command line, and the
  # rollout decision is persistent state (a pod-template digest).
  test_clustermeshSecretsFragment = {
    expr = let
      files =
        lib.genAttrs ["ca.crt" "server.crt" "server.key" "admin.crt" "admin.key" "remote.crt" "remote.key" "local.crt" "local.key"]
        (f: {path = "/run/secrets/kube-clustermesh-test/${f}";});
      frag = kube.mkClustermeshSecretsApply {
        pkgs = {
          kubectl = "/nix/store/fake-kubectl";
          coreutils = "/nix/store/fake-coreutils";
          jq = "/nix/store/fake-jq";
          writeShellScript = name: text: "script:${name}:${text}";
        };
        inherit instanceName files;
        namePrefix = "k3s";
        bootstrapUnit = "k3s-test-bootstrap-apply.service";
        serverUnit = "k3s.service";
        kubeconfigPath = "/etc/rancher/k3s/k3s.yaml";
      };
      script = frag.systemd.services."k3s-test-clustermesh-secrets".serviceConfig.ExecStart;
    in {
      restartUnits = lib.mapAttrs (_: f: f.restartUnits) frag.clan.core.vars.generators."kube-clustermesh-test".files;
      keyViaRawfile = lib.hasInfix "--rawfile key /run/secrets/kube-clustermesh-test/server.key" script;
      noKeyOnCmdline = !(lib.hasInfix "base64 -w0" script) && !(lib.hasInfix "--arg key" script);
      digestState = lib.hasInfix "clan.lol/mesh-secrets" script;
      noBlindRestart = !(lib.hasInfix "rollout restart" script);
      # D292: boot does not wait for servers that have not joined
      noWait = !(lib.hasInfix "rollout status" script);
    };
    expected = {
      restartUnits = lib.genAttrs ["server.key" "admin.key" "remote.key" "local.key"] (_: ["k3s-test-clustermesh-secrets.service"]);
      keyViaRawfile = true;
      noKeyOnCmdline = true;
      digestState = true;
      noBlindRestart = true;
      noWait = true;
    };
  };

  # --- BGP / fabric / private CoreDNS -------------------------------------

  # The ASN derivation contract is pinned: changing the hash is a
  # fleet-breaking change and must be deliberate (same discipline as
  # test_hashCiliumIdPinnedValues).
  test_hashBgpAsnsPinnedValues = {
    expr = {
      foo = kube.bgp.hashBgpAsns "foo";
      k3s = kube.bgp.hashBgpAsns "k3s";
      rke2 = kube.bgp.hashBgpAsns "rke2";
      test = kube.bgp.hashBgpAsns "test";
      prod = kube.bgp.hashBgpAsns "prod";
    };
    expected = {
      foo.cilium = 4260531340;
      k3s.cilium = 4240343820;
      rke2.cilium = 4200812391;
      test.cilium = 4250252234;
      prod.cilium = 4227504799;
    };
  };

  # Deterministic, inside the RFC 6996 private 32-bit range, cilium != host.
  test_hashBgpAsnsRangeDeterminism = {
    expr = let
      names = [
        "a"
        "b"
        "cluster-1"
        "prod-eu"
        "x"
        "k3s"
        "rke2"
        "staging"
      ];
      asns = map kube.bgp.hashBgpAsns names;
      inRange = a: a >= 4200000000 && a <= 4294967294;
    in {
      deterministic = kube.bgp.hashBgpAsns "k3s" == kube.bgp.hashBgpAsns "k3s";
      allInRange = lib.all (a: inRange a.cilium) asns;
    };
    expected = {
      deterministic = true;
      allInRange = true;
    };
  };

  # Explicit pins win over the hashed defaults (collision escape hatch).
  test_resolveBgpAsnsOverride = {
    expr = kube.bgp.resolveBgpAsns {
      instanceName = "test";
      settings = evalSettings {
        bgp.ciliumASN = 4290000001;
      };
    };
    expected.cilium = 4290000001;
  };

  # D10: the fabric pool derives from the resolved cilium id, stays inside
  # 172.16/12 + fd11::/16, and is a cluster-global shared-bgp pool.
  test_fabricPoolDerived = {
    expr = kube.bgp.mkFabricPool {
      instanceName = "test";
      ciliumId = 1;
      settings = baseSettings;
    };
    expected = {
      name = "test-fabric";
      blocks = [
        "172.16.1.0/24"
        "fd11:1::/120"
      ];
      serviceSelector."clan.lol/pool" = "test-fabric";
      delivery = "shared-bgp";
      owner = null;
    };
  };

  test_fabricPoolOverride = {
    expr =
      (kube.bgp.mkFabricPool {
        instanceName = "test";
        ciliumId = 1;
        settings = evalSettings {
          fabric.ipv4Block = "100.64.7.0/24";
          fabric.ipv6Block = "fd12:7::/64";
        };
      }).blocks;
    expected = [
      "100.64.7.0/24"
      "fd12:7::/64"
    ];
  };

  # The internal ClusterMesh IPv4 VIP is pinned at host offset 79 of the
  # fabric pool's IPv4 block (D10 round 17/D60 amended 2026-10-26).
  test_meshVips = {
    expr = kube.mesh.meshVips {
      fabricBlocks = kube.bgp.fabricBlocks {
        ciliumId = 1;
        settings = baseSettings;
      };
    };
    expected.ipv4 = "172.16.1.79";
  };

  # Each node has one local session and selects common pod/shared routes;
  # node-bgp advertisements are rendered only for their owner (D8/D49).
  test_bundleBgpResources = {
    expr = let
      cc1 = findObj "CiliumBGPClusterConfig" "test-node-1";
      cc2 = findObj "CiliumBGPClusterConfig" "test-node-2";
      pc = findObj "CiliumBGPPeerConfig" "test-node-1-frr";
      adv = findObj "CiliumBGPAdvertisement" "test-node-1-service-vips";
      podAdv = findObj "CiliumBGPAdvertisement" "test-node-1-pod-pools";
      instance = builtins.head cc1.spec.bgpInstances;
      peer = builtins.head instance.peers;
    in {
      cc1Selector = cc1.spec.nodeSelector.matchLabels;
      cc2Present = cc2 != null;
      inherit (instance) localASN;
      inherit (peer) peerASN peerAddress;
      noLocalPort = !(instance ? localPort);
      timers = pc.spec.timers;
      families = map (f: f.afi) pc.spec.families;
      advertLabels = pc.spec.families;
      advType = (builtins.head adv.spec.advertisements).advertisementType;
      advAddresses = (builtins.head adv.spec.advertisements).service.addresses;
      advSelector = (builtins.head adv.spec.advertisements).selector.matchExpressions;
      advMatchedByPeer =
        (builtins.head pc.spec.families).advertisements.matchLabels
        == lib.intersectAttrs adv.metadata.labels (builtins.head pc.spec.families)
          .advertisements.matchLabels;
      advLabelValue = adv.metadata.labels."clan.lol/bgp-advertisement-node";
      podAdvType = (builtins.head podAdv.spec.advertisements).advertisementType;
      podAdvSelector = (builtins.head podAdv.spec.advertisements).selector.matchLabels;
      advertisementNames = builtins.sort builtins.lessThan (
        map (o: o.metadata.name) (builtins.filter (o: o.kind == "CiliumBGPAdvertisement") bundleObjects)
      );
      cmBgp = ciliumConfig."enable-bgp-control-plane";
    };
    expected = {
      cc1Selector."kubernetes.io/hostname" = "node-1";
      cc2Present = true;
      localASN = 4250252234;
      peerASN = 4238856295;
      peerAddress = "::1";
      noLocalPort = true;
      timers = {
        holdTimeSeconds = 9;
        keepAliveTimeSeconds = 3;
        connectRetryTimeSeconds = 5;
      };
      families = [
        "ipv4"
        "ipv6"
      ];
      advertLabels = [
        {
          afi = "ipv4";
          safi = "unicast";
          advertisements.matchLabels."clan.lol/bgp-advertisement-node" = "node-1";
        }
        {
          afi = "ipv6";
          safi = "unicast";
          advertisements.matchLabels."clan.lol/bgp-advertisement-node" = "node-1";
        }
      ];
      advType = "Service";
      advAddresses = ["LoadBalancerIP"];
      advSelector = [
        {
          key = "clan.lol/pool";
          operator = "In";
          values = ["test-fabric"];
        }
      ];
      advMatchedByPeer = true;
      advLabelValue = "node-1";
      podAdvType = "CiliumPodIPPool";
      podAdvSelector."clan.lol/cluster" = "test";
      advertisementNames = [
        "test-node-1-pod-pools"
        "test-node-1-service-vips"
        "test-node-2-pod-pools"
        "test-node-2-service-vips"
      ];
      cmBgp = "true";
    };
  };

  test_bundleBgpNodeBgpPoolSelector = {
    expr = let
      objects =
        builtins.fromJSON
        (mkTestBundle (evalSettings {
          pools."pub-v4" = {
            blocks = ["198.51.100.0/28"];
            delivery = "node-bgp";
            owner = "node-1";
          };
        })).json;
      find = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null objects;
      ownerAdv = find "CiliumBGPAdvertisement" "test-node-1-node-vips";
      otherOwnerAdv = find "CiliumBGPAdvertisement" "test-node-2-node-vips";
      sharedAdv = find "CiliumBGPAdvertisement" "test-node-1-service-vips";
    in {
      ownerPools = (builtins.head ownerAdv.spec.advertisements).selector.matchExpressions;
      ownerOnly = otherOwnerAdv == null;
      sharedPools = (builtins.head sharedAdv.spec.advertisements).selector.matchExpressions;
    };
    expected = {
      ownerPools = [
        {
          key = "clan.lol/pool";
          operator = "In";
          values = ["pub-v4"];
        }
      ];
      ownerOnly = true;
      sharedPools = [
        {
          key = "clan.lol/pool";
          operator = "In";
          values = ["test-fabric"];
        }
      ];
    };
  };

  # The fabric pool renders as a CiliumLoadBalancerIPPool by default (D10).
  test_bundleFabricPool = {
    expr = let
      p = findObj "CiliumLoadBalancerIPPool" "test-fabric";
    in {
      inherit (p.spec) blocks;
      selector = p.spec.serviceSelector.matchLabels;
    };
    expected = {
      blocks = [
        {cidr = "172.16.1.0/24";}
        {cidr = "fd11:1::/120";}
      ];
      selector."clan.lol/pool" = "test-fabric";
    };
  };

  # T19, DP-F21: no ClusterIP is announced one by one and no option
  # does it; an `admin` leaf gets each Service CIDR as one prefix from
  # the fabric. The BGP resources are cilium.io/v2 (v2alpha1 is
  # deprecated); the pod pool has no v2 yet.
  test_noClusterIpAdvertisement = let
    objects = builtins.fromJSON (mkTestBundle baseSettings).json;
    adverts = builtins.filter (o: o.kind == "CiliumBGPAdvertisement") objects;
    option = builtins.tryEval (builtins.deepSeq (evalSettings {bgp.advertiseClusterIPs = true;}).bgp true);
    versionOf = kind: lib.unique (map (o: o.apiVersion) (builtins.filter (o: o.kind == kind) objects));
  in {
    expr = {
      announcesClusterIp = lib.any (a: lib.any (adv: lib.elem "ClusterIP" (adv.service.addresses or [])) a.spec.advertisements) adverts;
      optionExists = option.success;
      bgp = map versionOf ["CiliumBGPAdvertisement" "CiliumBGPClusterConfig" "CiliumBGPPeerConfig" "CiliumLoadBalancerIPPool"];
      podPool = versionOf "CiliumPodIPPool";
    };
    expected = {
      announcesClusterIp = false;
      optionExists = false;
      bgp = [["cilium.io/v2"] ["cilium.io/v2"] ["cilium.io/v2"] ["cilium.io/v2"]];
      podPool = ["cilium.io/v2alpha1"];
    };
  };

  # Fabric/pool blocks may not overlap the pod/service CIDRs
  # (reservedCidrs), and tiny fabric blocks are rejected (the offset-79
  # ClusterMesh VIPs need at least 128 v4 addresses, D10 round 17).
  test_fabricReservedOverlapAndSize = {
    expr = {
      overlap = failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        reservedCidrs = ["10.1.0.0/16"];
        settings = evalSettings {
          fabric.ipv4Block = "10.1.64.0/24";
        };
      }) "pod/service CIDRs";
      tooSmall = failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        settings = evalSettings {
          fabric.ipv4Block = "172.16.1.0/26";
        };
      }) "at least 128 addresses";
      fitsAt25 =
        !(failedAssertion (kube.assertions.mkPoolAssertions {
          inherit instanceName members;
          ciliumId = 1;
          settings = evalSettings {
            fabric.ipv4Block = "172.16.1.0/25";
          };
        }) "at least 128 addresses");
    };
    expected = {
      overlap = true;
      tooSmall = true;
      fitsAt25 = true;
    };
  };

  # --- ClusterMesh apiserver rendering (D60) -------------------------------

  test_bundleContainsNoPrivateKeyMaterial = {
    expr = !(lib.hasInfix "PRIVATE KEY-----" (builtins.toJSON bundleObjects));
    expected = true;
  };

  # The default bundle (fabric pool on, auto exposure) renders the
  # internal-load-balancer exposure: pinned offset-79 VIPs projected via
  # lbipam, the BGP class, ETP Local, and the D60 placement shape.
  test_clustermeshInternalLbExposure = {
    expr = {
      deploy = {
        replicas = apiserverDeploy.spec.replicas;
        strategy = apiserverDeploy.spec.strategy;
        requiredAntiAffinity =
          apiserverDeploy.spec.template.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution
          != [];
        nodeSelector = apiserverDeploy.spec.template.spec.nodeSelector;
      };
      svc = {
        type = apiserverService.spec.type;
        inherit (apiserverService.spec) externalTrafficPolicy loadBalancerClass;
        annotations = apiserverService.metadata.annotations;
        poolLabel = apiserverService.metadata.labels."clan.lol/pool";
        ipPolicy = apiserverService.spec.ipFamilyPolicy;
        hasNodePort = apiserverService.spec.ports ? nodePort;
        # D78: the peers dial the address, never a NodePort; the members
        # (and the peers' members) are the source ranges
        allocateNodePorts = apiserverService.spec.allocateLoadBalancerNodePorts;
        ranges = apiserverService.spec.loadBalancerSourceRanges;
      };
      usersEmptySingleton = remoteUsers == "users:\n";
      maxConn = ciliumConfig."max-connected-clusters";
    };
    expected = {
      deploy = {
        replicas = 2; # min(3, eligible) — two fixture servers
        strategy = {
          type = "RollingUpdate";
          rollingUpdate = {
            maxSurge = 0;
            maxUnavailable = 1;
          };
        };
        requiredAntiAffinity = true;
        nodeSelector = {
          "kubernetes.io/os" = "linux";
          cluster = "test";
          role = "server";
        };
      };
      svc = {
        type = "LoadBalancer";
        externalTrafficPolicy = "Local";
        loadBalancerClass = "io.cilium/bgp-control-plane";
        annotations."lbipam.cilium.io/ips" = "172.16.1.79";
        poolLabel = "test-fabric";
        ipPolicy = "SingleStack";
        hasNodePort = false;
        allocateNodePorts = false;
        ranges = [
          "10.0.0.1/32"
          "10.0.0.2/32"
        ];
      };
      usersEmptySingleton = true;
      maxConn = "255";
    };
  };

  # The provider's balancer as a mesh exposure is gone (part 2 §3.2): the
  # option type refuses it.
  test_clustermeshExternalExposure = {
    expr = (builtins.tryEval (builtins.deepSeq (evalSettings {mesh.exposure = "external-load-balancer";}).mesh true)).success;
    expected = false;
  };

  # The peer remote configs: one cilium-clustermesh + cilium-kvstoremesh
  # secret entry per peered cluster, endpoints = the peer's published set;
  # the etcd users file gets one remote-<cluster> user per peer.
  test_clustermeshPeerRendering = {
    expr = let
      peer = {
        name = "peer-b";
        mesh.exposure = {
          vip4 = "172.16.2.79";
        };
      };
      meshWithPeer = mkTestMesh {
        settings = baseSettings;
        peers = {
          peer-b = peer;
        };
      };
      meshSelective = mkTestMesh {
        settings = evalSettings {mesh.peers = ["peer-b"];};
        peers = {
          peer-b = peer;
          peer-c =
            peer
            // {
              name = "peer-c";
              mesh.exposure = {
                vip4 = "172.16.3.79";
              };
            };
        };
      };
    in {
      resolvedPeers = meshWithPeer.peerConfigs;
      selectivePeers = meshSelective.peerConfigs;
      # DP-K8: pods keep their address toward the dialled peers' VIPs only
      inherit (meshWithPeer) peerVips;
      selectiveVips = meshSelective.peerVips;
      singletonVips = (mkTestMesh {settings = baseSettings;}).peerVips;
      singletonPeers = (mkTestMesh {settings = baseSettings;}).peerConfigs;
      users = kube.mesh.remoteUsersYaml meshWithPeer.peerConfigs;
      singletonUsers = kube.mesh.remoteUsersYaml [];
      missingPeerSkipped =
        (mkTestMesh {
          settings = baseSettings;
          peers = {
            peer-b = {
              name = "peer-b";
            };
          };
        }).peerConfigs;
      remoteConfig = kube.mesh.remoteClusterConfig {
        endpoints = ["https://172.16.2.79:2379"];
      };
    };
    expected = {
      resolvedPeers = [
        {
          name = "peer-b";
          vip = "172.16.2.79";
          endpoints = [
            "https://172.16.2.79:2379"
          ];
        }
      ];
      selectivePeers = [
        {
          name = "peer-b";
          vip = "172.16.2.79";
          endpoints = [
            "https://172.16.2.79:2379"
          ];
        }
      ];
      singletonPeers = [];
      peerVips = ["172.16.2.79"];
      selectiveVips = ["172.16.2.79"];
      singletonVips = [];
      users = "users:\n- name: remote-peer-b\n  role: remote\n";
      singletonUsers = "users:\n";
      missingPeerSkipped = [];
      remoteConfig = "endpoints:\n- https://172.16.2.79:2379\ntrusted-ca-file: /var/lib/cilium/clustermesh/common-etcd-client-ca.crt\nkey-file: /var/lib/cilium/clustermesh/common-etcd-client.key\ncert-file: /var/lib/cilium/clustermesh/common-etcd-client.crt";
    };
  };

  # --- ClusterMesh negatives (D60) -----------------------------------------

  test_clustermeshPlacementNegatives = {
    expr = {
      # replicas beyond the eligible count.
      tooManyReplicas = meshThrows {
        replicas = 3; # only two fixture servers
      };
      # zero-match label placement.
      zeroMatchLabels = meshThrows {
        placement = "labels";
        placementLabels.disk = "nvme";
      };
      # empty selector with placement = labels.
      emptyLabels = meshThrows {
        placement = "labels";
      };
    };
    expected = {
      tooManyReplicas = true;
      zeroMatchLabels = true;
      emptyLabels = true;
    };
  };

  # VIP containment: a /25 fabric block still holds offset 79; a block
  # where offset 79 falls outside the network rejects (explicit pins are
  # the escape hatch).
  test_clustermeshVipContainment = {
    expr = {
      ok =
        (mkTestMesh {
          settings = evalSettings {
            fabric.ipv4Block = "172.16.1.128/25";
          };
        }).vip4
        == "172.16.1.207";
      outside =
        !(builtins.tryEval (
          builtins.deepSeq (mkTestMesh {
            settings = evalSettings {
              fabric.ipv4Block = "172.16.1.128/26";
            };
          })
          true
        )).success;
    };
    expected = {
      ok = true;
      outside = true;
    };
  };

  # --- Generic node_transport consumption (D58) ----------------------------

  test_transportProfileDerivation = {
    expr = {
      nativeMtu = nativeProfile.mtu;
      nativeDevices = nativeProfile.interfaces;
    };
    expected = {
      nativeMtu = 1388; # 16 under the minimum interface MTU (1404), DP-F16
      nativeDevices = [
        "wg-fleet-1"
        "wg-fleet-2"
      ];
    };
  };

  test_transportUnsupportedProfiles = {
    expr = {
      # H9 (round 73): only version 1 exists; any other is refused
      badVersion = transportThrows {
        schemaVersion = 2;
        ipv4 = "10.0.0.1";
        ipv6 = "fd00::1";
        endpoint = null;
        interfaces.wg0.mtu = 1400;
        directRoutingDevice = "wg0";
      };
      badDirectDevice = transportThrows {
        schemaVersion = 1;
        ipv4 = "10.0.0.1";
        ipv6 = "fd00::1";
        endpoint = null;
        interfaces.wg0.mtu = 1400;
        directRoutingDevice = "wg-other";
      };
      emptyInterfaces = transportThrows {
        schemaVersion = 1;
        ipv4 = "10.0.0.1";
        ipv6 = "fd00::1";
        endpoint = null;
        interfaces = {};
        directRoutingDevice = "wg0";
      };
    };
    expected = {
      badVersion = true;
      badDirectDevice = true;
      emptyInterfaces = true;
    };
  };

  # Admin cilium.helmValues cannot contradict the transport-derived
  # profile. (A static key such as `routingMode` is no per-cluster key:
  # the bundle refuses it, test_ciliumDatapathProfile.)
  test_ciliumHelmValuesContradictions = {
    expr = {
      nativeCidr4 = ciliumThrows {
        ipv4NativeRoutingCIDR = "10.1.0.0/16";
      };
      nativeCidr6 = ciliumThrows {
        ipv6NativeRoutingCIDR = "fd10:1::/32";
      };
      mtu = ciliumThrows {
        MTU = 1500;
      };
      directDevice = ciliumThrows {
        nodePort.directRoutingDevice = "eth0";
      };
      devices = ciliumThrows {
        devices = "eth0";
      };
      maxConnDrift = ciliumThrows {
        clustermesh.maxConnectedClusters = 511;
      };
      # Compatible overrides stay fine (devices superset).
      devicesSupersetOk =
        (builtins.tryEval (
          builtins.deepSeq (mkCilium {
            settings = evalSettings {
              cilium.helmValues.devices = "wg-fleet-1 eth1";
            };
            transportFacts = {
              interfaces = ["wg-fleet-1"];
              directRoutingDevice = "wg-fleet-1";
              mtu = 1404;
            };
            inherit instanceName;
            k8sServiceHost = "kubeapi-test.example.org";
          })
          true
        )).success;
    };
    expected = {
      nativeCidr4 = true;
      nativeCidr6 = true;
      mtu = true;
      directDevice = true;
      devices = true;
      maxConnDrift = true;
      devicesSupersetOk = true;
    };
  };

  # --- ClusterMesh fleet checks (D54/D60) ----------------------------------

  test_clustermeshFleetChecks = {
    expr = {
      # Mixed maxConnectedClusters inside one group.
      mixedMcc = let
        checks = kube.mkFleetChecks clanLib fleetExportsSameGroupMccBase;
      in
        !checks."kube-cluster-mesh-group-uniformity".assertion;
      # Symmetric selective peers pass.
      selectiveOk = let
        checks = kube.mkFleetChecks clanLib fleetExportsSelectiveOk;
      in
        checks."kube-cluster-mesh-peers".assertion;
      # One-directional selective peering is rejected.
      asymmetric = let
        checks = kube.mkFleetChecks clanLib fleetExportsSelectiveAsymmetric;
      in
        !checks."kube-cluster-mesh-peers".assertion;
      unknownPeers = let
        checks = kube.mkFleetChecks clanLib fleetExportsSelectiveAsymmetric;
      in
        lib.any (p: lib.hasInfix "unknown peer 'other'" p) [
          checks."kube-cluster-mesh-peers".message
        ];
      basePass = let
        checks = kube.mkFleetChecks clanLib fleetExportsSeparateGroupsPass;
      in
        checks."kube-cluster-mesh-group-uniformity".assertion
        && checks."kube-cluster-mesh-peers".assertion
        && checks."kube-cluster-mesh-vip-collisions".assertion;
    };
    expected = {
      mixedMcc = true;
      selectiveOk = true;
      asymmetric = true;
      unknownPeers = true;
      basePass = true;
    };
  };

  test_clustermeshCollisionFleetChecks = {
    expr = {
      vip =
        !(kube.mkFleetChecks clanLib fleetExportsVipCollision)."kube-cluster-mesh-vip-collisions".assertion;
      vipMessage = let
        check = (kube.mkFleetChecks clanLib fleetExportsVipCollision)."kube-cluster-mesh-vip-collisions";
      in
        lib.hasInfix "172.16.7.79 claimed by" check.message
        && lib.hasInfix "rke2/prod" check.message
        && lib.hasInfix "k3s/staging" check.message;
      distinctOk = let
        checks = kube.mkFleetChecks clanLib fleetExportsOverlap;
      in
        checks."kube-cluster-mesh-vip-collisions".assertion;
    };
    expected = {
      vip = true;
      vipMessage = true;
      distinctOk = true;
    };
  };

  # --- Mesh vars generators (D60) ------------------------------------------

  test_meshVarsGenerators = {
    expr = {
      caFiles = builtins.attrNames meshCaGen."kube-clustermesh-ca-clan".files;
      certFiles = builtins.attrNames meshCertGen."kube-clustermesh-test".files;
      caShare = meshCaGen."kube-clustermesh-ca-clan".share;
      certShare = meshCertGen."kube-clustermesh-test".share;
      certDeps = meshCertGen."kube-clustermesh-test".dependencies;
      certValidation = meshCertGen."kube-clustermesh-test".validation.endpoints;
      caSecretDeploy =
        meshCaGen."kube-clustermesh-ca-clan".files."ca.key".secret
        && !meshCaGen."kube-clustermesh-ca-clan".files."ca.key".deploy;
      certFilesDeploy = lib.all (file: file.deploy or true) (
        builtins.attrValues meshCertGen."kube-clustermesh-test".files
      );
      # The remote cert CN is the etcd user remote clusters dial with.
      remoteCn = lib.hasInfix "CN=remote-test" meshCertGen."kube-clustermesh-test".script;
      sanInServer =
        lib.hasInfix
        "subjectAltName=IP:172.16.1.79,IP:10.0.0.1,DNS:test.mesh.example.org,DNS:mesh.example.org"
        meshCertGen."kube-clustermesh-test".script;
    };
    expected = {
      caFiles = [
        "ca.crt"
        "ca.key"
      ];
      certFiles = [
        "admin.crt"
        "admin.key"
        "ca.crt"
        "local.crt"
        "local.key"
        "remote.crt"
        "remote.key"
        "server.crt"
        "server.key"
      ];
      caShare = true;
      certShare = true;
      certDeps = ["kube-clustermesh-ca-clan"];
      certValidation = builtins.toJSON {
        dns = [
          "test.mesh.example.org"
          "mesh.example.org"
        ];
        ip = [
          "172.16.1.79"
          "10.0.0.1"
        ];
      };
      caSecretDeploy = true;
      certFilesDeploy = true;
      remoteCn = true;
      sanInServer = true;
    };
  };

  # D8: node-bgp pools require an owner that is a cluster member.
  test_nodeBgpOwnerAssertion = {
    expr = {
      missing = failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        settings = evalSettings {
          pools."pub-v4" = {
            blocks = ["198.51.100.0/28"];
            delivery = "node-bgp";
          };
        };
      }) "node-bgp pools need an owner";
      outsider = failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        settings = evalSettings {
          pools."pub-v4" = {
            blocks = ["198.51.100.0/28"];
            delivery = "node-bgp";
            owner = "not-a-member";
          };
        };
      }) "node-bgp pools need an owner";
      memberOk = failedAssertion (kube.assertions.mkPoolAssertions {
        inherit instanceName members;
        ciliumId = 1;
        settings = evalSettings {
          pools."pub-v4" = {
            blocks = ["198.51.100.0/28"];
            delivery = "node-bgp";
            owner = "node-1";
          };
        };
      }) "node-bgp pools need an owner";
    };
    expected = {
      missing = true;
      outsider = true;
      memberOk = false;
    };
  };

  # Fleet check: ASN collisions across clusters are eval errors.
  test_fleetCheckAsnCollision = {
    expr = let
      check = (kube.mkFleetChecks clanLib fleetExportsAsnCollision).kube-cluster-unique-bgp-asns;
    in {
      inherit (check) assertion;
      namesBoth = lib.hasInfix "rke2/prod" check.message && lib.hasInfix "k3s/staging" check.message;
    };
    expected = {
      assertion = false;
      namesBoth = true;
    };
  };

  # cidr.nix phase-5 helpers.
  test_cidrContainsAndV6 = {
    expr = {
      sub4 = cidr.contains "172.16.0.0/12" "172.16.1.5/32";
      super4 = cidr.contains "172.16.1.0/24" "172.16.0.0/12";
      crossFamily = cidr.contains "10.0.0.0/8" "fd11::/16";
      sub6 = cidr.contains "fd11::/16" "fd11:1::5/128";
      v6at = cidr.addressAtV6 "fd11:1::/120" 83;
      v6carry = cidr.addressAtV6 "fd11:1::/120" 65537;
    };
    expected = {
      sub4 = true;
      super4 = false;
      crossFamily = false;
      sub6 = true;
      v6at = "fd11:1:0:0:0:0:0:53";
      v6carry = "fd11:1:0:0:0:0:1:1";
    };
  };

  # --- Round G11 kube hardening -------------------------------------------

  # K6: half-explicit CIDR pairs, pod/service overlap, and pod CIDRs
  # smaller than Cilium's per-node /24 and /64 are eval errors.
  test_cidrPairsAndOverlap = let
    check = network: needle: let
      settings = evalSettings {inherit network;};
      resolvedCidrs = kube.render.resolveCidrs {
        inherit settings;
        ciliumId = 1;
      };
    in
      failedAssertion (kube.assertions.mkClusterAssertions {
        transportFacts = {};
        inherit instanceName settings resolvedCidrs;
        roleMembers = oneServer;
      })
      needle;
  in {
    expr = {
      podHalf = check {podCIDRv4 = "10.200.0.0/16";} "network.podCIDRv4 and network.podCIDRv6 together";
      serviceHalf = check {serviceCIDRv6 = "fd10:200::/112";} "network.serviceCIDRv4 and network.serviceCIDRv6 together";
      overlap = check {
        podCIDRv4 = "10.200.0.0/16";
        podCIDRv6 = "fd10:200::/56";
        serviceCIDRv4 = "10.200.128.0/17";
        serviceCIDRv6 = "fd10:201::/112";
      } "pod IPv4 10.200.0.0/16 overlaps service IPv4 10.200.128.0/17";
      podV4TooSmall = check {
        podCIDRv4 = "10.200.0.0/25";
        podCIDRv6 = "fd10:200::/56";
      } "smaller than the per-node /24";
      podV6TooSmall = check {
        podCIDRv4 = "10.200.0.0/16";
        podCIDRv6 = "fd10:200::/72";
      } "smaller than the per-node /64";
      derivedClean = lib.all (item: item.assertion || !(lib.any (n: lib.hasInfix n item.message) ["together" "overlap" "per-node"])) (kube.assertions.mkClusterAssertions {
        transportFacts = {};
        inherit instanceName;
        settings = baseSettings;
        roleMembers = oneServer;
        resolvedCidrs = kube.render.resolveCidrs {
          settings = baseSettings;
          ciliumId = 1;
        };
      });
    };
    expected = {
      podHalf = true;
      serviceHalf = true;
      overlap = true;
      podV4TooSmall = true;
      podV6TooSmall = true;
      derivedClean = true;
    };
  };

  # K7: two etcd voters are refused; an even count above two warns.
  test_evenServerCount = let
    servers = n:
      lib.genList (i: {
        machineName = "s${toString i}";
        role = "server";
        settings = {
          clusterInit = i == 0;
        };
      })
      n;
    refused = n:
      failedAssertion (kube.assertions.mkClusterAssertions {
        transportFacts = {};
        inherit instanceName;
        settings = baseSettings;
        roleMembers = servers n;
      }) "two servers is refused";
    warned = n:
      kube.assertions.mkClusterWarnings {
        inherit instanceName;
        roleMembers = servers n;
      }
      != [];
  in {
    expr = map (n: {
      inherit n;
      refused = refused n;
      warned = warned n;
    }) [1 2 3 4 5 6];
    expected = [
      {
        n = 1;
        refused = false;
        warned = false;
      }
      {
        n = 2;
        refused = true;
        warned = false;
      }
      {
        n = 3;
        refused = false;
        warned = false;
      }
      {
        n = 4;
        refused = false;
        warned = true;
      }
      {
        n = 5;
        refused = false;
        warned = false;
      }
      {
        n = 6;
        refused = false;
        warned = true;
      }
    ];
  };

  # K11: the instance name is Cilium's cluster-name.
  test_instanceNameIsCiliumClusterName = {
    expr =
      map (
        name:
          failedAssertion (kube.assertions.mkClusterAssertions {
            transportFacts = {};
            instanceName = name;
            settings = baseSettings;
            roleMembers = oneServer;
          }) "the instance name is the Cilium cluster name"
      ) [
        "k3s"
        "prod-eu-1"
        "a2345678901234567890123456789012"
        "a23456789012345678901234567890123"
        "Prod"
        "prod_1"
        "-prod"
        "prod-"
      ];
    expected = [
      false
      false
      false
      true
      true
      true
      true
      true
    ];
  };

  # K12: ConfigMap booleans render as "true"/"false", never "1"/"".
  test_configMapBooleans = {
    expr =
      (kube.render.normalizeDoc {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata.name = "x";
        data = {
          on = true;
          off = false;
          n = 3;
          s = "keep";
        };
      }).data;
    expected = {
      on = "true";
      off = "false";
      n = "3";
      s = "keep";
    };
  };

  # The Cilium chart writes `controller-group-metrics` as a plain scalar
  # on the lines after its key (agent metrics on). The reader folds it.
  # specs/host-services.md §8: what one cluster reads from the fleet's
  # `host_service` exports: the scrapers of its nodes' host ports, the
  # endpoints its pods may reach (TCP). A machine with no fabric role,
  # two endpoints on one port and two of one name are errors.
  test_hostServiceResolve = let
    transport = index: {
      schemaVersion = 1;
      ipv4 = "192.168.77.${toString index}";
      ipv6 = "fd00:77::${toString index}";
    };
    resolved = kube.hostServices.resolve {
      inherit clanLib;
      clusterName = "k3s";
      members = ["alpha" "beta"];
      exports = {
        "routed-fabric:mesh:leaf:mon".node_transport = transport 3;
        "routed-fabric:mesh:spine:alpha".node_transport = transport 1;
        "app:apps:default:mon".host_service = {
          scrape = {
            clusters = ["k3s"];
            hostPorts = [9100];
          };
          endpoints.remote-write = {
            port = 9090;
            fromClusters = ["k3s" "other"];
          };
        };
        "app:apps:default:alpha".host_service = {
          scrape = {
            clusters = ["k3s"];
            hostPorts = [];
          };
          endpoints.remote-write = {
            port = 9191;
            fromClusters = ["k3s"];
          };
        };
        "app:apps:default:lost".host_service = {
          scrape = {
            clusters = ["other"];
            hostPorts = [1];
          };
          endpoints.stray = {
            port = 7;
            fromClusters = ["k3s"];
          };
        };
      };
    };
  in {
    expr = {
      scrapers = map (scraper: "${scraper.machine}:${toString scraper.hostPorts}") resolved.scrapers;
      endpoints =
        map (endpoint: "${endpoint.machine}:${endpoint.name}:${toString endpoint.port}:${
          if endpoint.onNode
          then "node"
          else "member"
        }")
        resolved.endpoints;
      inherit (resolved) withoutFabric duplicates;
    };
    expected = {
      # alpha reads no host port: it scrapes nothing
      scrapers = ["mon:9100"];
      endpoints = ["alpha:remote-write:9191:node" "lost:stray:7:member" "mon:remote-write:9090:member"];
      withoutFabric = ["'lost' offers 'stray' to k3s and holds no routed-fabric role"];
      duplicates = ["two host endpoints are named 'remote-write': the name is the namespace label clan.lol/to-remote-write"];
    };
  };

  # DP-K20 (specs/host-services.md §3): a scraper reads node ports and
  # no pod: the outside guard has no exception for it, and there is no
  # scrape object. DP-K24: one egress deny per endpoint, by the
  # NAMESPACE label; a service on a node is `host` and `remote-node`,
  # one on a member its loopback.
  test_hostServiceGuards = let
    with' = kube.render.mkGuardPolicies {
      inherit manifestLabels;
      hostEndpoints = [
        {
          name = "remote-write";
          port = 9090;
          onNode = false;
          address = {
            ipv4 = "192.168.77.3";
            ipv6 = "fd00:77::3";
          };
        }
        {
          name = "node-app";
          port = 9191;
          protocol = "udp";
          onNode = true;
          address = {
            ipv4 = "192.168.77.1";
            ipv6 = "fd00:77::1";
          };
        }
      ];
    };
    by = name: lib.findFirst (policy: policy.name == name) null with';
    plain = kube.render.mkGuardPolicies {inherit manifestLabels;};
  in {
    expr = {
      names = map (policy: policy.name) with';
      guard = (by "clan-outside-to-pods").spec.ingressDeny;
      member = (by "clan-host-service-remote-write").spec.egressDeny;
      node = map (rule: rule.toEntities) (by "clan-host-service-node-app").spec.egressDeny;
      # `host_service` endpoints name their protocol (default tcp)
      nodeProtocol = map (rule: (builtins.head (builtins.head rule.toPorts).ports).protocol) (by "clan-host-service-node-app").spec.egressDeny;
      namespaceOnly = map (expression: expression.key) (by "clan-host-service-remote-write").spec.endpointSelector.matchExpressions;
      plainNames = map (policy: policy.name) plain;
    };
    expected = {
      names = ["clan-outside-to-pods" "clan-host-service-remote-write" "clan-host-service-node-app" "clan-pods-off-limits"];
      guard = [{fromEntities = ["world"];}];
      member = [
        {
          toCIDR = ["192.168.77.3/32" "fd00:77::3/128"];
          toPorts = [
            {
              ports = [
                {
                  port = "9090";
                  protocol = "TCP";
                }
              ];
            }
          ];
        }
      ];
      node = [["host" "remote-node"]];
      nodeProtocol = ["UDP"];
      namespaceOnly = ["io.cilium.k8s.namespace.labels.clan.lol/to-remote-write"];
      plainNames = ["clan-outside-to-pods" "clan-pods-off-limits"];
    };
  };

  # DP-K1, DP-F21 (owner 2026-12-05, "admin reaches all"): the pod
  # guard refuses `world` except the `admin` leaves' exact addresses;
  # without admin leaves it stays the plain `world` deny
  test_outsidePolicyAdmitsAdmins = let
    guard = adminSources: (lib.findFirst (policy: policy.name == "clan-outside-to-pods") null (kube.render.mkGuardPolicies {inherit manifestLabels adminSources;})).spec.ingressDeny;
  in {
    expr = {
      none = guard [];
      admins = guard ["192.168.77.3/32" "fd00:77::3/128"];
    };
    expected = {
      none = [{fromEntities = ["world"];}];
      admins = [
        {
          fromCIDRSet = [
            {
              cidr = "0.0.0.0/0";
              except = ["192.168.77.3/32"];
            }
            {
              cidr = "::/0";
              except = ["fd00:77::3/128"];
            }
          ];
        }
      ];
    };
  };

  test_yamlPlainScalarOverLines = {
    # Hubble's metrics list holds `httpV2:exemplars=true;...`: a colon
    # before a non-blank stays in the scalar
    expr = (import ../yaml.nix {inherit lib;}).fromYAML "data:\n  a: \"1\"\n  groups:\n    one\n    two\n  # a comment\n  metrics:\n    dns\n    httpV2:exemplars=true;labelsContext=source_namespace\n  b: x\nkind: ConfigMap\n";
    expected = {
      data = {
        a = "1";
        groups = "one two";
        metrics = "dns httpV2:exemplars=true;labelsContext=source_namespace";
        b = "x";
      };
      kind = "ConfigMap";
    };
  };
  # DP-K12: the flag allowlists hold no flag that can switch a guard,
  # the audit log, authentication or the node's identity off.
  test_flagAllowlistsHoldNoGuardFlag = let
    forbidden = [
      "anonymous-auth"
      "authorization-mode"
      "client-ca-file"
      "read-only-port"
      "port"
      "hostname-override"
      "node-ip"
      "provider-id"
      "cloud-provider"
      "node-labels"
      "register-with-taints"
      "shutdown-grace-period"
      "shutdown-grace-period-critical-pods"
      "enable-admission-plugins"
      "disable-admission-plugins"
      "admission-control-config-file"
      "audit-policy-file"
      "audit-log-path"
      "service-cluster-ip-range"
      "service-node-port-range"
      "feature-gates"
      "runtime-config"
      "token-auth-file"
      "enable-bootstrap-token-auth"
    ];
  in {
    expr = lib.filter (flag: lib.elem flag forbidden) (kube.flags.kubelet ++ kube.flags.apiServer);
    expected = [];
  };

  # D76 (specs/kube.md): the matrix renders one rule per
  # row and family, by source, guarded by the fabric links and the local
  # pod links. A member without fabric links is refused.
  test_firewallRenderMatrix = let
    render = args:
      kube.render.renderFirewallMatrix ({
          guardInterfaces = ["wg0"];
          sources = {
            members = {
              v4 = ["10.0.0.1" "10.0.0.2"];
              v6 = ["fd00::1" "fd00::2"];
            };
            servers = {
              v4 = ["10.0.0.1"];
              v6 = ["fd00::1"];
            };
            pods = {
              v4 = ["10.1.0.0/16"];
              v6 = ["fd10:1::/56"];
            };
            # D96: this cluster's and a mesh peer's pods
            meshPods = {
              v4 = ["10.1.0.0/16" "10.3.0.0/16"];
              v6 = ["fd10:1::/56" "fd10:3::/56"];
            };
          };
        }
        // args);
    rows = isServer:
      kube.render.firewallMatrix {
        inherit isServer;
        supervisor = true;
        kubeapiPort = 6443;
        supervisorPort = 9345;
      };
    guard = ''iifname { "wg0", "lxc*", "cilium*" } '';
  in {
    expr = {
      server = render {rows = rows true;};
      agent = render {rows = rows false;};
      noFabricLinks =
        (builtins.tryEval (render {
          guardInterfaces = [];
          rows = rows false;
        }))
        .success;
      # a host service of the node: its fabric address only (K20)
      to = render {
        rows = [
          {
            name = "host-service-app";
            ports = [9191];
            from = ["pods"];
            to = {
              v4 = ["10.0.0.1"];
              v6 = [];
            };
          }
        ];
      };
    };
    expected = {
      server = lib.concatStringsSep "\n" [
        "${guard}ip saddr { 10.0.0.1, 10.0.0.2, 10.1.0.0/16 } tcp dport { 6443 } accept"
        "${guard}ip6 saddr { fd00::1, fd00::2, fd10:1::/56 } tcp dport { 6443 } accept"
        "${guard}ip saddr { 10.0.0.1, 10.0.0.2 } tcp dport { 9345 } accept"
        "${guard}ip6 saddr { fd00::1, fd00::2 } tcp dport { 9345 } accept"
        "${guard}ip saddr { 10.0.0.1 } tcp dport { 10250 } accept"
        "${guard}ip6 saddr { fd00::1 } tcp dport { 10250 } accept"
        "${guard}ip saddr { 10.1.0.0/16, 10.3.0.0/16 } tcp dport { 4244 } accept"
        "${guard}ip6 saddr { fd10:1::/56, fd10:3::/56 } tcp dport { 4244 } accept"
        "${guard}ip saddr { 10.0.0.1, 10.0.0.2 } tcp dport { 4240 } accept"
        "${guard}ip6 saddr { fd00::1, fd00::2 } tcp dport { 4240 } accept"
        "${guard}ip saddr { 10.0.0.1 } tcp dport { 2379, 2380 } accept"
        "${guard}ip6 saddr { fd00::1 } tcp dport { 2379, 2380 } accept"
        ""
      ];
      agent = lib.concatStringsSep "\n" [
        "${guard}ip saddr { 10.0.0.1 } tcp dport { 10250 } accept"
        "${guard}ip6 saddr { fd00::1 } tcp dport { 10250 } accept"
        "${guard}ip saddr { 10.1.0.0/16, 10.3.0.0/16 } tcp dport { 4244 } accept"
        "${guard}ip6 saddr { fd10:1::/56, fd10:3::/56 } tcp dport { 4244 } accept"
        "${guard}ip saddr { 10.0.0.1, 10.0.0.2 } tcp dport { 4240 } accept"
        "${guard}ip6 saddr { fd00::1, fd00::2 } tcp dport { 4240 } accept"
        ""
      ];
      to = lib.concatStringsSep "\n" [
        "${guard}ip saddr { 10.1.0.0/16 } ip daddr { 10.0.0.1 } tcp dport { 9191 } accept"
        ""
      ];
      noFabricLinks = false;
    };
  };

  # D78: the init decider waits for the fabric, founds only on `empty`
  # from every member, refuses on `data`/`joined` and on silence at the
  # deadline, turns the rejoin marker into the joiner drop-in and never
  # removes the drop-in; the found marker allows one start.
  test_initDeciderLogic = let
    guardUnits =
      (kube.nixos.mkInitGuard {
        pkgs = {
          # a script interpolated into a unit line shows its text
          writeShellScript = name: text: {
            inherit name text;
            outPath = text;
          };
          coreutils = "/nix/store/fake-coreutils";
          bash = "/nix/store/fake-bash";
        };
        namePrefix = "k3s-test";
        beforeUnit = "k3s.service";
        etcdDir = "/var/lib/rancher/k3s/server/db/etcd";
        peers = [
          "10.0.0.2"
          "fd00::3"
        ];
        beaconPort = 9443;
        foundMark = "/var/lib/rancher/k3s/server/allow-new-cluster-test";
        rejoinMark = "/var/lib/rancher/k3s/server/rejoin-test";
        startedMark = "/var/lib/rancher/k3s/server/started-test";
        rejoinDropin = "/etc/rancher/k3s/config.yaml.d/90-rejoin-test.yaml";
        clusterInitKey = true;
        joinUrl = "https://kubeapi-test.clan:7443";
      }).systemd.services;
    unit = guardUnits.k3s-test-init-guard;
    script = unit.serviceConfig.ExecStart.text;
    # R8: the mark comes from mkStartedMark, on every server
    startedWriter =
      builtins.head
      (kube.nixos.mkStartedMark {
        pkgs = {
          writeShellScript = name: text: {
            inherit name text;
            outPath = text;
          };
          coreutils = "/nix/store/fake-coreutils";
        };
        namePrefix = "k3s-test";
        serverUnit = "k3s.service";
        etcdDir = "/var/lib/rancher/k3s/server/db/etcd";
        startedMark = "/var/lib/rancher/k3s/server/started-test";
      }).systemd.services.k3s.serviceConfig.ExecStartPost;
    has = text: lib.hasInfix text script;
  in {
    expr = {
      inherit (unit) after requiredBy;
      inherit (unit.environment) INIT_GUARD_PEERS INIT_GUARD_BEACON_PORT INIT_GUARD_WAIT;
      emptyIsFine = has "empty) ;;";
      remembered = has "data | joined) remembered=";
      silentIsUnknown = has ''*) silent="$silent $peer" ;;'';
      refusesOnMemory = has ''if [ -n "$remembered" ]; then'';
      refusesAtDeadline = has ''-ge "$deadline" ]'';
      foundConsumed = has ''rm -f "$INIT_GUARD_FOUND"'';
      dropinNeverRemoved = !(has ''rm -f "$INIT_GUARD_REJOIN_DROPIN"'');
      # the joiner check comes before the etcd check (a failed join
      # leaves an etcd directory without data)
      joinerFirst = lib.hasInfix ''if [ -d "$INIT_GUARD_ETCD_DIR" ]'' (lib.last (lib.splitString ''if [ -e "$INIT_GUARD_REJOIN_DROPIN" ]'' script));
      # etcd data counts only after a good start of this server: a failed
      # join's directory asks the members (it never founds)
      dataNeedsStart = has ''if [ -d "$INIT_GUARD_ETCD_DIR" ] && [ -e "$INIT_GUARD_STARTED" ]; then'';
      startedAfterStart = lib.hasInfix "touch /var/lib/rancher/k3s/server/started-test" startedWriter;
    };
    expected = {
      after = [
        "network-online.target"
        "ifstate.service"
        "frr.service"
      ];
      requiredBy = ["k3s.service"];
      INIT_GUARD_PEERS = "10.0.0.2 fd00::3";
      INIT_GUARD_BEACON_PORT = "9443";
      INIT_GUARD_WAIT = "300";
      emptyIsFine = true;
      remembered = true;
      silentIsUnknown = true;
      refusesOnMemory = true;
      refusesAtDeadline = true;
      foundConsumed = true;
      dropinNeverRemoved = true;
      joinerFirst = true;
      dataNeedsStart = true;
      startedAfterStart = true;
    };
  };

  # D78: the state beacon listens on the node addresses with FreeBind,
  # one connection per answer, in a sandbox without network or
  # capabilities, and answers data / joined / empty.
  test_stateBeacon = let
    cfg = kube.nixos.mkStateBeacon {
      pkgs.writeShellScript = name: text: {inherit name text;};
      namePrefix = "k3s-test";
      dataDir = "/var/lib/rancher/k3s";
      addresses = [
        "10.0.0.1"
        "fd00::1"
      ];
      port = 9443;
    };
    service = cfg.systemd.services."k3s-test-state@";
  in {
    expr = {
      inherit (cfg.systemd.sockets.k3s-test-state.socketConfig) ListenStream FreeBind Accept;
      inherit (service.serviceConfig) PrivateNetwork CapabilityBoundingSet ProtectSystem StandardOutput;
      words = map (w: lib.hasInfix "echo ${w}" service.serviceConfig.ExecStart.text) ["data" "joined" "empty"];
    };
    expected = {
      ListenStream = [
        "10.0.0.1:9443"
        "[fd00::1]:9443"
      ];
      FreeBind = true;
      Accept = true;
      PrivateNetwork = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      StandardOutput = "socket";
      words = [true true true];
    };
  };

  # specs/topolvm.md §5: the evaluation checks, one row each, and the
  # clean cluster that fires none.
  test_topolvmChecks = let
    classes = {
      ssd = {
        volumeGroup = "vg0";
        default = true;
      };
      thin = {
        volumeGroup = "vg0";
        type = "thin";
        thinPool = "pool0";
        overprovisionRatio = 2;
      };
    };
    settingsOf = topolvm: evalSettings {storage.topolvm = {enable = true;} // topolvm;};
    member = machineName: nodeDeviceClasses: {
      inherit machineName;
      role = "server";
      settings = {inherit nodeDeviceClasses;};
    };
    members = [(member "alpha" ["ssd" "thin"]) (member "beta" [])];
    failed = args:
      map (item: item.message) (builtins.filter (item: !item.assertion) (kube.topolvm.assertions ({
          prefix = "k3s/test";
          settings = settingsOf {deviceClasses = classes;};
          roleMembers = members;
          support = {
            schedulerKubeconfig = "/scheduler.kubeconfig";
            snapshotController = true;
          };
          minor = "1.36";
          minorSupported = true;
        }
        // args)));
    fires = needle: args: let
      messages = failed args;
    in
      builtins.length messages == 1 && lib.hasInfix needle (builtins.head messages);
    withClasses = change: {settings = settingsOf {deviceClasses = lib.recursiveUpdate classes change;};};
  in {
    expr = {
      clean = failed {};
      extenderClean = failed {
        settings = settingsOf {
          deviceClasses = classes;
          scoring = "extender";
          snapshots = true;
        };
      };
      off = failed {
        settings = evalSettings {};
        roleMembers = [(member "alpha" [])];
      };
      unknownClass = fires "names a device class the cluster does not declare" {roleMembers = [(member "alpha" ["ssd" "nvme"])];};
      noDefault = fires "exactly one device class is the default" (withClasses {ssd.default = false;});
      twoDefaults = fires "exactly one device class is the default" (withClasses {thin.default = true;});
      thinWithoutPool = fires "names its thin pool" (withClasses {
        thin = {
          volumeGroup = "vg1";
          thinPool = null;
        };
      });
      ratioBelowOne = fires "overprovisionRatio of 1 or more" (withClasses {thin.overprovisionRatio = 0.5;});
      extenderWithoutConfig = fires "needs a scheduler configuration file" {
        settings = settingsOf {
          deviceClasses = classes;
          scoring = "extender";
        };
        support = {
          schedulerKubeconfig = null;
          snapshotController = true;
        };
      };
      noNode = fires "no machine has a device class" {roleMembers = [(member "alpha" [])];};
      minor = fires "not a minor org-pkgs lists for TopoLVM" {
        minor = "1.37";
        minorSupported = false;
      };
      # more than §5 names
      distroNotBuilt = fires "built and proven on k3s only" {support = null;};
      snapshotsNeedThin = fires "snapshots needs a thin device class" {
        settings = settingsOf {
          deviceClasses = {inherit (classes) ssd;};
          snapshots = true;
        };
        roleMembers = [(member "alpha" ["ssd"])];
      };
      twoDefaultStorageClasses = fires "at most one StorageClass is the cluster's default" (withClasses {
        ssd.storageClass.default = true;
        thin.storageClass.default = true;
      });
      sharedPool = fires "cannot share one volume group and thin pool" (withClasses {
        other = {
          volumeGroup = "vg0";
          type = "thin";
          thinPool = "pool0";
          overprovisionRatio = 1;
        };
      });
      classWithoutTopolvm = fires "storage.topolvm.enable is false" {
        settings = evalSettings {};
        roleMembers = [(member "alpha" ["ssd"])];
      };
      # the pkgs matrix itself: the default minor is listed, 1.37 is not
      pkgsListsDefault = inputs.org-pkgs.lib.versions.supports "topolvm" inputs.org-pkgs.lib.versions.defaultMinor;
      pkgsRefuses137 = inputs.org-pkgs.lib.versions.supports "topolvm" "1.37";
    };
    expected = {
      clean = [];
      extenderClean = [];
      off = [];
      unknownClass = true;
      noDefault = true;
      twoDefaults = true;
      thinWithoutPool = true;
      ratioBelowOne = true;
      extenderWithoutConfig = true;
      noNode = true;
      minor = true;
      distroNotBuilt = true;
      snapshotsNeedThin = true;
      twoDefaultStorageClasses = true;
      sharedPool = true;
      classWithoutTopolvm = true;
      pkgsListsDefault = true;
      pkgsRefuses137 = false;
    };
  };

  # specs/topolvm.md §4.2: the host's lvmd.yaml and the scheduler's flags.
  test_topolvmHost = let
    settings = evalSettings {
      storage.topolvm = {
        enable = true;
        deviceClasses = {
          ssd = {
            volumeGroup = "vg0";
            default = true;
            spareGb = 2;
          };
          thin = {
            volumeGroup = "vg1";
            type = "thin";
            thinPool = "pool0";
            overprovisionRatio = 3;
          };
        };
      };
    };
    lvmd = names:
      kube.topolvm.lvmdConfig {
        inherit settings names;
        socket = "/run/topolvm/lvmd.sock";
        lvm = "/bin/lvm";
      };
    args = scoring: minor:
      kube.topolvm.schedulerArgs {
        settings = lib.recursiveUpdate settings {storage.topolvm = {inherit scoring;};};
        inherit minor;
        gate = inputs.org-pkgs.lib.topolvm.storageCapacityScoringGate;
        configFile = "/scheduler.yaml";
      };
    config = kube.topolvm.schedulerConfig {
      inherit (inputs.org-pkgs.lib.topolvm.scheduler) extender;
      kubeconfig = "/scheduler.kubeconfig";
    };
  in {
    expr = {
      both = lvmd ["ssd" "thin"];
      # a machine without the cluster's default class has no default
      thinOnly = map (class: class ? default) (lvmd ["thin"]).device-classes;
      gate = args "capacity" "1.36";
      gateIsDefault = args "capacity" "1.37";
      extender = args "extender" "1.36";
      schedulerConfig = {
        inherit (config) apiVersion kind clientConnection;
        extenders = map (extender: {inherit (extender) urlPrefix filterVerb prioritizeVerb;}) config.extenders;
      };
    };
    expected = {
      both = {
        socket-name = "/run/topolvm/lvmd.sock";
        lvm-command-prefix = ["/bin/lvm"];
        device-classes = [
          {
            name = "ssd";
            volume-group = "vg0";
            default = true;
            spare-gb = 2;
          }
          {
            name = "thin";
            volume-group = "vg1";
            type = "thin";
            thin-pool = {
              name = "pool0";
              overprovision-ratio = 3;
            };
          }
        ];
      };
      thinOnly = [false];
      gate = ["feature-gates=StorageCapacityScoring=true"];
      gateIsDefault = [];
      extender = ["config=/scheduler.yaml"];
      schedulerConfig = {
        apiVersion = "kubescheduler.config.k8s.io/v1";
        kind = "KubeSchedulerConfiguration";
        clientConnection.kubeconfig = "/scheduler.kubeconfig";
        extenders = [
          {
            urlPrefix = "http://127.0.0.1:9251";
            filterVerb = "predicate";
            prioritizeVerb = "prioritize";
          }
        ];
      };
    };
  };

  # specs/topolvm.md §4.2: what the bundle takes, per choice.
  test_topolvmObjects = let
    settingsOf = topolvm:
      evalSettings {
        storage.topolvm =
          {
            enable = true;
            deviceClasses = {
              ssd = {
                volumeGroup = "vg0";
                default = true;
                storageClass.default = true;
              };
              thin = {
                volumeGroup = "vg0";
                type = "thin";
                thinPool = "pool0";
                overprovisionRatio = 2;
                storageClass = {
                  fsType = "ext4";
                  reclaimPolicy = "Retain";
                };
              };
            };
          }
          // topolvm;
      };
    labels = kube.render.mkManifestLabels {
      instanceName = "test";
      component = "topolvm";
    };
    objectsOf = topolvm: extra:
      kube.topolvm.objects ({
          orgLib = inputs.org-pkgs.lib;
          settings = settingsOf topolvm;
          nodeNames = ["alpha" "beta"];
          inherit labels;
          snapshotController = true;
          webhookSecretName = "topolvm-mutatingwebhook";
          inherit (kube.render) normalizeDoc;
        }
        // extra);
    plain = objectsOf {} {};
    extender = objectsOf {scoring = "extender";} {caBundle = "Q0E=";};
    snapshots = objectsOf {snapshots = true;} {};
    snapshotsOwnController = objectsOf {snapshots = true;} {snapshotController = false;};
    find = objects: kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null objects;
    has = objects: kind: name: find objects kind name != null;
    kinds = objects: lib.unique (map (o: o.kind) objects);
    containers = objects: kind: name: map (c: c.name) (find objects kind name).spec.template.spec.containers;
    classes = lib.listToAttrs (map (o: lib.nameValuePair o.metadata.name o) (builtins.filter (o: o.kind == "StorageClass") plain));
  in {
    expr = {
      first = (builtins.head plain).kind;
      namespace = (find plain "Namespace" "topolvm-system").metadata.labels."pod-security.kubernetes.io/enforce";
      storageClasses = builtins.attrNames classes;
      ssd = {
        inherit (classes.topolvm-ssd) provisioner parameters volumeBindingMode reclaimPolicy allowVolumeExpansion;
        default = classes.topolvm-ssd.metadata.annotations."storageclass.kubernetes.io/is-default-class";
      };
      thin = {
        inherit (classes.topolvm-thin) parameters reclaimPolicy;
        default = classes.topolvm-thin.metadata ? annotations;
      };
      nodePlugin = (find plain "DaemonSet" "topolvm-node").spec.template.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms;
      lvmdSocket = lib.elem "--lvmd-socket=${inputs.org-pkgs.lib.topolvm.lvmdSocket}" (builtins.head (find plain "DaemonSet" "topolvm-node").spec.template.spec.containers).command;
      # no lvmd in the cluster, no Secret and nothing of cert-manager in any variant
      noLvmd = lib.all (objects: !(lib.any (o: lib.hasInfix "lvmd" o.metadata.name) objects)) [plain extender snapshots];
      noSecret = lib.all (objects: !(lib.elem "Secret" (kinds objects))) [plain extender snapshots];
      noCertManager = lib.all (objects: !(lib.any (o: lib.hasInfix "cert-manager" o.apiVersion) objects)) [plain extender snapshots];
      # every object but a CRD carries the cluster's labels: the writer
      # prunes by them, and a pruned CRD would take its objects along
      labelled = lib.all (o: (o.kind == "CustomResourceDefinition") != ((o.metadata.labels."clan.lol/cluster" or null) == "test")) (extender ++ snapshots);
      crds = map (o: o.metadata.name) (builtins.filter (o: o.kind == "CustomResourceDefinition") plain);
      # helm's `1e+06` reaches the API as an integer
      priority = (find plain "PriorityClass" "topolvm").value;
      capacity = {
        scheduler = has plain "DaemonSet" "topolvm-scheduler";
        webhook = has plain "MutatingWebhookConfiguration" "topolvm-hook";
        snapshotClass = lib.elem "VolumeSnapshotClass" (kinds plain);
        snapshotter = lib.elem "csi-snapshotter" (containers plain "Deployment" "topolvm-controller");
        crdOfKind = kube.topolvm.crdOfKind (settingsOf {});
      };
      extender = {
        scheduler = has extender "DaemonSet" "topolvm-scheduler";
        caBundle = (builtins.head (find extender "MutatingWebhookConfiguration" "topolvm-hook").webhooks).clientConfig.caBundle;
        secretMounted = lib.any (volume: (volume.secret.secretName or null) == "topolvm-mutatingwebhook") (find extender "Deployment" "topolvm-controller").spec.template.spec.volumes;
        # no CA yet (before `clan vars generate`): an error, never a webhook with a made-up CA
        withoutCa = (builtins.tryEval (builtins.deepSeq (objectsOf {scoring = "extender";} {caBundle = "";}) true)).success;
      };
      snapshots = {
        snapshotClass = {inherit (find snapshots "VolumeSnapshotClass" "topolvm") driver deletionPolicy;};
        snapshotter = lib.elem "csi-snapshotter" (containers snapshots "Deployment" "topolvm-controller");
        controller = has snapshots "Deployment" "snapshot-controller";
        crds = lib.all (crd: has snapshots "CustomResourceDefinition" crd) inputs.org-pkgs.lib.snapshot-controller.crds;
        # the class is applied after its CRD is Established
        classAfterCrds = (lib.last snapshots).kind;
        crdOfKind = kube.topolvm.crdOfKind (settingsOf {snapshots = true;});
        # a distro with its own snapshot controller gets the class only
        ownController = {
          controller = has snapshotsOwnController "Deployment" "snapshot-controller";
          snapshotClass = has snapshotsOwnController "VolumeSnapshotClass" "topolvm";
        };
      };
    };
    expected = {
      first = "Namespace";
      namespace = "privileged";
      storageClasses = ["topolvm-ssd" "topolvm-thin"];
      ssd = {
        provisioner = "topolvm.io";
        parameters = {
          "csi.storage.k8s.io/fstype" = "xfs";
          "topolvm.io/device-class" = "ssd";
        };
        volumeBindingMode = "WaitForFirstConsumer";
        reclaimPolicy = "Delete";
        allowVolumeExpansion = true;
        default = "true";
      };
      thin = {
        parameters = {
          "csi.storage.k8s.io/fstype" = "ext4";
          "topolvm.io/device-class" = "thin";
        };
        reclaimPolicy = "Retain";
        default = false;
      };
      nodePlugin = [
        {
          matchExpressions = [
            {
              key = "kubernetes.io/hostname";
              operator = "In";
              values = ["alpha" "beta"];
            }
          ];
        }
      ];
      lvmdSocket = true;
      noLvmd = true;
      noSecret = true;
      noCertManager = true;
      labelled = true;
      crds = ["logicalvolumes.topolvm.io"];
      priority = 1000000;
      capacity = {
        scheduler = false;
        webhook = false;
        snapshotClass = false;
        snapshotter = false;
        crdOfKind = {};
      };
      extender = {
        scheduler = true;
        caBundle = "Q0E=";
        secretMounted = true;
        withoutCa = false;
      };
      snapshots = {
        snapshotClass = {
          driver = "topolvm.io";
          deletionPolicy = "Delete";
        };
        snapshotter = true;
        controller = true;
        crds = true;
        classAfterCrds = "VolumeSnapshotClass";
        crdOfKind.VolumeSnapshotClass = "volumesnapshotclasses.snapshot.storage.k8s.io";
        ownController = {
          controller = false;
          snapshotClass = true;
        };
      };
    };
  };

  # D301: a developer's role names no Secret, no role and no wildcard; the
  # binding names the certificates' users only; nobody, no object.
  test_developers = let
    of = users:
      kube.developers.objects {
        inherit users;
        enforce = "baseline";
        labels = {};
      };
    objects = of ["clan-developer-dan-01"];
    role = lib.findFirst (o: o.kind == "ClusterRole") null objects;
    resources = lib.concatMap (rule: rule.resources) role.rules;
    written = lib.concatMap (rule: rule.resources) (lib.filter (rule: lib.elem "update" rule.verbs) role.rules);
    generator =
      (kube.vars.mkDeveloperKubeconfigGenerator {
        pkgs = {
          openssl = fakePackage;
          coreutils = fakePackage;
        };
        inherit instanceName;
        developer = "dan";
        server = "https://kubeapi-test.example.org:7443";
      })."kube-developer-dan-${instanceName}";
  in {
    expr = {
      nobody = of [];
      forbidden = lib.filter (resource: lib.hasInfix "secret" resource || lib.hasInfix "role" resource || lib.hasInfix "*" resource || lib.hasInfix "token" resource || lib.hasInfix "proxy" resource) resources;
      verbs = lib.subtractLists ["get" "list" "watch" "create" "update" "patch" "delete" "deletecollection"] (lib.concatMap (rule: rule.verbs) role.rules);
      cluster = lib.intersectLists ["nodes" "namespaces" "serviceaccounts" "persistentvolumes"] written;
      bound = (lib.findFirst (o: o.kind == "ClusterRoleBinding") null objects).subjects;
      inherit (generator) share;
      deploy = generator.files."kubeconfig.yaml".deploy;
      public = !generator.files.user.secret;
      subject = lib.hasInfix "/O=clan:developers/CN=$user" generator.script;
      tenYears = lib.hasInfix "-days 3650 " generator.script;
    };
    expected = {
      nobody = [];
      forbidden = [];
      verbs = [];
      cluster = [];
      bound = [
        {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "User";
          name = "clan-developer-dan-01";
        }
      ];
      share = true;
      deploy = false;
      public = true;
      subject = true;
      tenYears = true;
    };
  };
}
