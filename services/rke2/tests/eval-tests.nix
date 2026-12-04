{
  lib,
  module,
  clanLib,
  exportInterfaces,
  inputs,
  self,
  ...
}: let
  rke2Module = module;
  k3sModule = lib.modules.importApply ../../k3s/default.nix {inherit inputs;};
  kube = import ../../../lib/kube-cluster {inherit lib;};

  machineConfigs =
    lib.genAttrs
    [
      "alpha"
      "beta"
      "gamma"
      "delta"
    ]
    (_: {
      nixpkgs.hostPlatform = "x86_64-linux";
    });

  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      directory = ./fixtures;
      # D71 reads the members' netif and nat_gateway exports
      exportInterfaces =
        exportInterfaces
        // {
          netif = ../../netif/netif-interface.nix;
          nat_gateway = ../../nat-gateway/nat-gateway-interface.nix;
          router = ../../router/router-interface.nix;
          # the README quick start rides a routed-fabric instance
          routed_fabric = ../../routed-fabric/routed-fabric-interface.nix;
          # a router exports its fabric zones (SPEC.md D77, D79)
          fabric_origin = ../../routed-fabric/fabric-origin-interface.nix;
        };
      # Fleet-wide kube-cluster assertions (§6.2) as clan.checks — enforced
      # by clanLib.clan's checkConfig.
      imports = [kube.fleetChecksModule];
      modules = {
        fake-transport = fakeTransportModule;
        rke2 = rke2Module;
        modes = ../../modes/default.nix;
        k3s = k3sModule;
        inherit (self.clan.modules) netif nat-gateway router routed-fabric;
      };
      machines = machineConfigs;
      inherit inventory;
    };

  # D76: every cluster rides a fabric. `mkMesh` is a fake-transport
  # instance holding the given machines (10.0.0.<n>, fd00::<n>).
  fakeFabric = {
    service = "fake-transport";
    instance = "mesh";
  };
  meshAddrs = {
    alpha = 1;
    beta = 2;
    gamma = 3;
    delta = 4;
  };
  mkMesh = names: {
    module.name = "fake-transport";
    module.input = "self";
    roles.node.machines = lib.genAttrs names (name: {
      settings = {
        ipv4 = "10.0.0.${toString meshAddrs.${name}}";
        ipv6 = "fd00::${toString meshAddrs.${name}}";
        asn = 4258224171 + meshAddrs.${name};
      };
    });
  };

  # Two servers on the fake fabric (the base fixture of most tests).
  pairInventory = {
    instances = {
      mesh = mkMesh ["alpha" "beta"];
      rke2 = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = fakeFabric;
            # Pinned id (§6.2): keeps CIDRs/clusterDNS/HAProxy ports stable.
            cilium.id = 1;
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings.clusterInit = false;
          };
        };
      };
    };
  };

  pairEvaled = mkEvaled pairInventory;

  # A cluster a fleet may run as it is: one server and one agent
  # (`test_configClean`; the two servers of `pairInventory` are refused).
  cleanEvaled = mkEvaled {
    instances = {
      mesh = mkMesh ["alpha" "beta"];
      rke2 = let
        settings = {
          network.fabric = fakeFabric;
          cilium.id = 1;
        };
      in {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          inherit settings;
          machines.alpha.settings.clusterInit = true;
        };
        roles.agent = {
          inherit settings;
          machines.beta = {};
        };
      };
    };
  };
  alphaPair = pairEvaled.config.nixosConfigurations.alpha.config;

  # Inventory backed by a native node_transport instance (the fake
  # transport below; SPEC.md D72): two servers plus one agent.
  transportInventory = {
    instances = {
      mesh = {
        module.name = "fake-transport";
        module.input = "self";
        roles.node.machines = {
          alpha.settings = {
            ipv4 = "10.42.0.1";
            ipv6 = "fd10:42::1";
            asn = 4258224172;
          };
          beta.settings = {
            ipv4 = "10.42.0.2";
            ipv6 = "fd10:42::2";
            asn = 4258224173;
          };
          gamma.settings = {
            ipv4 = "10.42.0.3";
            ipv6 = "fd10:42::3";
            asn = 4258224174;
          };
        };
      };
      rke2 = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "mesh";
            };
            cilium.id = 1;
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings = {
              clusterInit = false;
              # Topology override (invariant 7): per-machine wins.
              topology.zone = "dc2";
            };
          };
        };
        roles.agent = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "mesh";
            };
            cilium.id = 1;
          };
          machines.gamma = {};
        };
      };
    };
  };

  transportEvaled = mkEvaled transportInventory;
  alphaTransport = transportEvaled.config.nixosConfigurations.alpha.config;
  betaTransport = transportEvaled.config.nixosConfigurations.beta.config;
  gammaTransport = transportEvaled.config.nixosConfigurations.gamma.config;

  failedAssertion = machineConfig: needle:
    lib.any (item: !item.assertion && lib.hasInfix needle item.message) machineConfig.assertions;

  # Mode scoping (specs/netif.md N4): the same gates as k3s.
  modesInstance = machines: {
    module.name = "modes";
    module.input = "self";
    roles.default.machines = machines;
  };
  modesSingle =
    (mkEvaled {
      instances = {
        mesh = mkMesh ["alpha"];
        modes = modesInstance {
          alpha.settings.modes = {
            default.manager = "networkmanager";
            kubernetes.manager = "ifstate";
          };
        };
        rke2 = {
          module.name = "rke2";
          module.input = "self";
          roles.server = {
            settings = {
              network.fabric = fakeFabric;
              cilium.id = 1;
            };
            machines.alpha.settings = {
              clusterInit = true;
              modes = ["kubernetes"];
            };
          };
        };
      };
    }).config.nixosConfigurations.alpha.config;
  modesVoter =
    (mkEvaled (
      lib.recursiveUpdate pairInventory {
        instances = {
          modes = modesInstance {
            alpha.settings.modes = {
              default.manager = "ifstate";
              maintenance.manager = "ifstate";
            };
          };
          rke2.roles.server.machines.alpha.settings.modes = ["default"];
        };
      }
    )).config.nixosConfigurations.alpha.config;
  modeView = config: {
    mode = config.clanServices.networking.mode.name;
    rke2 = config.services.rke2.enable;
    haproxy = config.services.haproxy.enable;
    bpffs = config.fileSystems ? "/sys/fs/bpf";
    pkiSync = lib.any (lib.hasInfix "pki") (builtins.attrNames config.systemd.services);
    # what clan reads from the parent configuration stays in every mode
    generator = config.clan.core.vars.generators ? "rancher-pki-rke2";
    checks = failedAssertion config "rke2/rke2";
  };

  # The rendered bootstrap bundle on the clusterInit node (D40).
  bundleObjs = builtins.fromJSON alphaTransport.clan.kubeClusters.rke2.bundleJson;
  findObj = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null bundleObjs;
  ciliumConfigData = (findObj "ConfigMap" "cilium-config").data;
  agentEnv =
    (
      lib.findFirst (c: c.name == "cilium-agent") null
      (findObj "DaemonSet" "cilium").spec.template.spec.containers
    ).env;
  envValue = name: (lib.findFirst (e: e.name == name) {value = null;} agentEnv).value;

  # The rendered config.yaml (via the environment.etc source derivation is
  # not directly inspectable; the service mirrors it into the internal
  # clan.kubeClusters seam, and the nixpkgs module mirrors the join URL
  # into serverAddr and the token files into tokenFile).
  alphaRenderedConfig = alphaTransport.clan.kubeClusters.rke2.renderedDistroConfig;

  alphaHaproxyConfig = alphaTransport.services.haproxy.config;
  gammaHaproxyConfig = gammaTransport.services.haproxy.config;

  # A cluster with two clusterInit servers should fail.
  dualInitInventory = lib.recursiveUpdate pairInventory {
    instances.rke2.roles.server.machines.beta.settings.clusterInit = true;
  };
  dualInitEvaled = mkEvaled dualInitInventory;
  alphaDualInit = dualInitEvaled.config.nixosConfigurations.alpha.config;

  # The kube_cluster export of the transport-backed instance (per-member
  # scope; identical content on every member).
  kubeClusterExport =
    (clanLib.getExport {
        serviceName = "rke2";
        instanceName = "rke2";
        roleName = "server";
        machineName = "alpha";
      }
      transportEvaled.config.exports).kube_cluster;

  # All-or-none posture (§6.3): gamma is a cluster member but not a mesh
  # member — the cluster mixes transport-provided and manual addresses.
  postureInventory =
    transportInventory
    // {
      instances =
        transportInventory.instances
        // {
          mesh =
            transportInventory.instances.mesh
            // {
              roles.node.machines = {
                inherit (transportInventory.instances.mesh.roles.node.machines) alpha beta;
              };
            };
        };
    };
  postureEvaled = mkEvaled postureInventory;

  # D16 cross-service: a k3s instance claims alpha, which the rke2
  # instance already runs. The fleet check (clan.checks from the
  # fleet-checks module) throws at clan eval.
  dualClaimEvaled = mkEvaled (
    lib.recursiveUpdate transportInventory {
      instances.k3s2 = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "mesh";
            };
            cilium.id = 2;
          };
          machines.alpha.settings.clusterInit = true;
        };
      };
    }
  );

  # --- D58: a THIRD-PARTY overlay implementing the neutral node_transport
  # schemaVersion 1 seam — rke2 must consume it with NO provider branching.
  # Native profile (local-router exchange, both exposure capabilities) with
  # per-link MTUs to exercise the minimum-MTU derivation.
  fakeTransportModule = {
    _class = "clan.service";
    manifest = {
      name = "fake-transport";
      description = "Third-party fake overlay transport (D58 eval fixture)";
      categories = ["System"];
      readme = "Eval fixture only: a native node_transport provider.";
      exports = {
        inputs = [];
        out = ["node_transport"];
      };
    };
    roles.node = {
      description = "Fake transport node.";
      interface = {lib, ...}: {
        options = {
          ipv4 = lib.mkOption {
            type = lib.types.str;
            description = "Node IPv4 on the fake overlay.";
          };
          ipv6 = lib.mkOption {
            type = lib.types.str;
            description = "Node IPv6 on the fake overlay.";
          };
          mtu = lib.mkOption {
            type = lib.types.ints.positive;
            default = 1500;
            description = "Underlay MTU of the fake link.";
          };
          asn = lib.mkOption {
            type = lib.types.ints.u32;
            description = "Allocated host routing ASN on the fake overlay.";
          };
        };
      };
      perInstance = {
        instanceName,
        machine,
        roles,
        mkExports,
        ...
      }: let
        allMembers = roles.node.machines;
        own = allMembers.${machine.name}.settings;
        ifaces = [
          "fk-${machine.name}-1"
          "fk-${machine.name}-2"
        ];
      in {
        exports = mkExports {
          node_transport = {
            schemaVersion = 1;
            inherit (own) ipv4 ipv6 asn;
            service = "routed-fabric";
            instance = instanceName;
            endpoint = null;
            port = 59999;
            interfaces = {
              ${builtins.head ifaces} = {
                mtu = own.mtu - 100;
              };
              ${builtins.elemAt ifaces 1} = {
                inherit (own) mtu;
              };
            };
            directRoutingDevice = builtins.head ifaces;
            native.routeExchange = "local-router";
            internalLoadBalancer = true;
            nodePort = true;
          };
        };
        nixosModule = _: {};
      };
    };
  };

  fakeInventory = {
    instances = {
      fabric = {
        module.name = "fake-transport";
        module.input = "self";
        roles.node.machines = {
          alpha.settings = {
            ipv4 = "192.168.77.1";
            ipv6 = "fd77::1";
            mtu = 1500;
            asn = 4258224172;
          };
          beta.settings = {
            ipv4 = "192.168.77.2";
            ipv6 = "fd77::2";
            mtu = 1400;
            asn = 4258224173;
          };
          gamma.settings = {
            ipv4 = "192.168.77.3";
            ipv6 = "fd77::3";
            mtu = 1500;
            asn = 4258224174;
          };
          delta.settings = {
            ipv4 = "192.168.77.4";
            ipv6 = "fd77::4";
            mtu = 1500;
            asn = 4258224175;
          };
        };
      };
      rke2-a = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "fabric";
            };
            cilium.id = 1;
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings.clusterInit = false;
          };
        };
      };
      rke2-b = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "fabric";
            };
            cilium.id = 2;
          };
          machines = {
            gamma.settings.clusterInit = true;
            delta.settings.clusterInit = false;
          };
        };
      };
    };
  };

  fakeEvaled = mkEvaled fakeInventory;

  alphaFake = fakeEvaled.config.nixosConfigurations.alpha.config;
  gammaFake = fakeEvaled.config.nixosConfigurations.gamma.config;

  fakeBundleObjs = builtins.fromJSON alphaFake.clan.kubeClusters.rke2-a.bundleJson;
  fakeFindObj = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null fakeBundleObjs;
  fakeCiliumConfigData = (fakeFindObj "ConfigMap" "cilium-config").data;
  fakeUsers = (fakeFindObj "ConfigMap" "clustermesh-remote-users").data."users.yaml";
  fakeApiserverDeploy = fakeFindObj "Deployment" "clustermesh-apiserver";
  fakeApiserverSvc = fakeFindObj "Service" "clustermesh-apiserver";
  fakeClustermeshSecret = fakeFindObj "Secret" "cilium-clustermesh";

  # SPEC.md D71: alpha and beta are nat-gateway clients with IPv6-only
  # underlays of different names; beta also has a tailnet link. gamma is
  # the gateway (it is in another cluster).
  d71Inventory = lib.recursiveUpdate fakeInventory {
    instances = {
      links = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines = {
          alpha.settings.links.wan = {
            interface = "eno1";
            zone = "wan";
            static.ipv6 = ["2001:db8:c::1/64"];
            ra = false;
          };
          beta.settings.links = {
            wan = {
              interface = "wlp2s0";
              zone = "wan";
              ra = false;
            };
            tailnet = {
              interface = "tailscale0";
              zone = "vpn";
              ra = false;
            };
          };
          gamma.settings.links.wan = {
            interface = "eth0";
            zone = "wan";
            static.ipv4 = ["198.51.100.1/24"];
            static.ipv6 = ["2001:db8:c::3/64"];
            ra = false;
          };
          # a plain dual-stack member (no nat-gateway role, no router):
          # the link of its default route
          delta.settings.links.lan = {
            interface = "enp7s0";
            zone = "lan";
            dhcp.ipv4 = true;
            ra = false;
          };
        };
      };
      nat64 = {
        module.name = "nat-gateway";
        module.input = "self";
        roles = {
          gateway.machines.gamma.settings = {
            pool6 = "2001:db8:a1:0:64::/96";
          };
          client.machines = {
            alpha.settings.clat.address = "2001:db8:c::c1a7";
            beta.settings = {
              clat.address = "2001:db8:c::c1a8";
              sources = ["2001:db8:c::2"];
            };
          };
        };
      };
    };
  };
  d71Evaled = mkEvaled d71Inventory;
  d71Alpha = d71Evaled.config.nixosConfigurations.alpha.config;
  d71Devices = let
    objs = builtins.fromJSON d71Alpha.clan.kubeClusters.rke2-a.bundleJson;
  in
    (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null objs).data.devices;
  # gamma is a gateway in cluster rke2-b: its uplink joins devices
  d71GatewayDevices = let
    objs = builtins.fromJSON d71Evaled.config.nixosConfigurations.gamma.config.clan.kubeClusters.rke2-b.bundleJson;
  in
    (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null objs).data.devices;
  # delta is also a router: its WAN is its default-route link, and its
  # zone link has the name of gamma's uplink, which is a device
  d71Router = mkEvaled (lib.recursiveUpdate d71Inventory {
    instances = {
      links.roles.default.machines.delta.settings.links.inner = {
        interface = "eth0";
        zone = "inner";
        static.ipv4 = ["192.168.50.1/24"];
        ra = false;
      };
      edge = {
        module.name = "router";
        module.input = "self";
        roles.router.machines.delta.settings = {
          wanZone = "lan";
          zones.inner = {};
        };
      };
    };
  });
  # alpha's underlay address inside 10.0.0.0/8
  d71TenUnderlay = mkEvaled (lib.recursiveUpdate d71Inventory {
    instances.links.roles.default.machines.alpha.settings.links.wan.static.ipv4 = ["10.20.0.5/24"];
  });
  d71Vpn = mkEvaled (lib.recursiveUpdate d71Inventory {
    instances.rke2-a.roles.server.settings.cilium.helmValues.devices = "fk-alpha-1 fk-alpha-2 fk-beta-1 fk-beta-2 clat0 eno1 wlp2s0 tailscale0";
  });

  fakeExportOf = instanceName:
    (clanLib.getExport {
        serviceName = "rke2";
        inherit instanceName;
        roleName = "server";
        machineName =
          if instanceName == "rke2-a"
          then "alpha"
          else "gamma";
      }
      fakeEvaled.config.exports).kube_cluster;

  # One-directional selective peers: the symmetry fleet check throws at
  # clan eval.
  fakeAsymmetricEvaled = mkEvaled {
    instances = {
      fabric = fakeInventory.instances.fabric;
      rke2-a = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "fabric";
            };
            cilium.id = 1;
            mesh.peers = ["rke2-b"];
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings.clusterInit = false;
          };
        };
      };
      rke2-b = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "fabric";
            };
            cilium.id = 2;
          };
          machines = {
            gamma.settings.clusterInit = true;
            delta.settings.clusterInit = false;
          };
        };
      };
    };
  };

  # Contradicting admin overrides on the fake transport must eval-fail.
  fakeContradictionEvaled = mkEvaled {
    instances = {
      fabric = fakeInventory.instances.fabric;
      rke2-a = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = {
              service = "fake-transport";
              instance = "fabric";
            };
            cilium.id = 1;
            cilium.helmValues.MTU = 9000;
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings.clusterInit = false;
          };
        };
      };
    };
  };
in {
  # A server's and an agent's whole configuration evaluate clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map (name: cleanEvaled.config.nixosConfigurations.${name}.config) ["alpha" "beta"]);

  # The shared guards on a node (lib/guards; DP-H1, DP-H3, DP-K9, DP-S1).
  test_sharedGuards = let
    guards = alphaTransport.clanServices.guards;
  in {
    expr = {
      inherit (guards) enable tables;
      inherit (guards.forward) groups;
      pairs = map (pair: "${pair.from}-${pair.to}") guards.forward.allow;
      filter = guards.sourceFilter;
      verifier = alphaTransport.systemd.services ? clan-guard-verifier;
    };
    expected = {
      enable = true;
      tables = ["inet kube-rke2"];
      groups = {
        fabric = ["fk-alpha-1" "fk-alpha-2"];
        # the fake transport has no outside link: nothing to filter
        outside = [];
        pods = ["cilium*" "lxc*"];
      };
      pairs = ["pods-pods" "pods-fabric" "fabric-pods" "pods-outside"];
      filter = {
        allow = {};
        # the members, then the pod CIDRs: no outside sender may claim them
        deny = ["10.42.0.1/32" "fd10:42::1/128" "10.42.0.2/32" "fd10:42::2/128" "10.42.0.3/32" "fd10:42::3/128" "10.1.0.0/16" "fd10:1::/56"];
        links = [];
      };
      verifier = true;
    };
  };

  test_serviceEnabled = {
    expr = alphaPair.services.rke2.enable;
    expected = true;
  };

  # K-A1: `packages.rke2` is the runtime and the source of the
  # distro's airgap images (one package, so their tags match).
  test_packageOverrideIsRuntime = let
    fakeImages = {
      type = "derivation";
      name = "rke2-images-test";
      outPath = "/nix/store/00000000000000000000000000000001-rke2-images-test";
    };
    fakePackage = {
      type = "derivation";
      name = "rke2-test-1.99.0";
      version = "1.99.0";
      outPath = "/nix/store/00000000000000000000000000000000-rke2-test-1.99.0";
      images-core-linux-amd64-tar-zst = fakeImages;
    };
    alpha =
      (mkEvaled (lib.recursiveUpdate pairInventory {
        instances.rke2.roles.server.settings.packages.rke2 = fakePackage;
      })).config.nixosConfigurations.alpha.config;
  in {
    expr = {
      runtime = alpha.services.rke2.package.outPath;
      images = (builtins.head alpha.services.rke2.images).outPath;
    };
    expected = {
      runtime = fakePackage.outPath;
      images = fakeImages.outPath;
    };
  };

  test_roleServer = {
    expr = alphaPair.services.rke2.role;
    expected = "server";
  };

  test_roleAgent = {
    expr = gammaTransport.services.rke2.role;
    expected = "agent";
  };

  test_pairNodeIpDualStack = {
    expr = alphaPair.services.rke2.nodeIP;
    expected = "10.0.0.1,fd00::1";
  };

  test_transportNodeIpDualStack = {
    expr = alphaTransport.services.rke2.nodeIP;
    expected = "10.42.0.1,fd10:42::1";
  };

  test_initServerHasEmptyServerAddr = {
    expr = alphaTransport.services.rke2.serverAddr;
    expected = "";
  };

  test_joinServerUsesLocalHaproxy = {
    expr = betaTransport.services.rke2.serverAddr;
    expected = "https://kubeapi-rke2.clan:8443";
  };

  # An agent's supervisor front has the supervisor's own port (D76,
  # specs/design-kube.md §3.6): its tunnel dials the servers on the port
  # of its join URL.
  test_agentUsesLocalHaproxy = {
    expr = gammaTransport.services.rke2.serverAddr;
    expected = "https://kubeapi-rke2.clan:9345";
  };

  test_generatorNamesServer = {
    expr = builtins.attrNames alphaPair.clan.core.vars.generators;
    expected = [
      "rancher-admin-kubeconfig-rke2"
      "rancher-agent-token-rke2"
      "rancher-clustermesh-ca-mesh"
      "rancher-clustermesh-rke2"
      "rancher-haproxy-rke2"
      "rancher-pki-rke2"
      "rancher-server-token-rke2"
      "state-version"
    ];
  };

  test_generatorNamesAgentNoPki = {
    # K1: an agent gets the agent token and the haproxy healthcheck
    # material only: never the server token, the mesh material, the PKI
    # or the admin kubeconfig.
    expr = builtins.attrNames gammaTransport.clan.core.vars.generators;
    expected = [
      "rancher-agent-token-rke2"
      "rancher-haproxy-rke2"
      "state-version"
    ];
  };

  # K1: a joining server gets the server token, but the mesh material
  # stays on the clusterInit server (its secrets oneshot is the reader).
  test_generatorNamesJoiningServer = {
    expr = builtins.attrNames betaTransport.clan.core.vars.generators;
    expected = [
      "rancher-admin-kubeconfig-rke2"
      "rancher-agent-token-rke2"
      "rancher-haproxy-rke2"
      "rancher-pki-rke2"
      "rancher-server-token-rke2"
      "state-version"
    ];
  };

  # D78 (K34): both join tokens carry the CA pin, the PKI's root hash.
  test_tokensCarryCaPin = let
    gen = role: alphaTransport.clan.core.vars.generators."rancher-${role}-token-rke2";
    shape = role: word: {
      deps = (gen role).dependencies;
      pinned = lib.hasInfix "$in/rancher-pki-rke2/ca-hash" (gen role).script;
      form = lib.hasInfix "K10%s::${word}:%s" (gen role).script;
    };
  in {
    expr = [
      (shape "server" "server")
      (shape "agent" "node")
    ];
    expected = lib.replicate 2 {
      deps = ["rancher-pki-rke2"];
      pinned = true;
      form = true;
    };
  };

  # T4 (D78): every server checks its token stamp before it starts and
  # writes it after a good start; an agent has no stamp.
  test_tokenStamp = let
    stamp = cfg: cfg.systemd.services."rke2-rke2-token-stamp" or null;
  in {
    expr = {
      init = (stamp alphaTransport).requiredBy;
      joining = (stamp betaTransport).requiredBy;
      agent = stamp gammaTransport;
      written = builtins.length alphaTransport.systemd.services."rke2-server".serviceConfig.ExecStartPost;
    };
    expected = {
      init = ["rke2-server.service"];
      joining = ["rke2-server.service"];
      agent = null;
      written = 1;
    };
  };

  # D78: the service's admission policy allows the members' node
  # addresses and the pod CIDRs; the outside-to-pods policy renders.
  test_serviceSourcesFromMembers = let
    vap = findObj "ValidatingAdmissionPolicy" "clan-service-sources";
    allowed = (lib.findFirst (v: v.name == "allowed") null vap.spec.variables).expression;
  in {
    expr = {
      members = lib.all (a: lib.hasInfix "'${a}'" allowed) [
        "10.42.0.1/32"
        "fd10:42::1/128"
      ];
      outsidePolicy = findObj "CiliumClusterwideNetworkPolicy" "clan-outside-to-pods" != null;
    };
    expected = {
      members = true;
      outsidePolicy = true;
    };
  };

  # D58/D72: the transport derives the native routing profile.
  test_ciliumValuesNativeMode = {
    expr = {
      routing = ciliumConfigData."routing-mode";
      autoDirect = ciliumConfigData."auto-direct-node-routes";
      ciliumIptables = ciliumConfigData."install-iptables-rules";
      directDevice = ciliumConfigData."direct-routing-device";
    };
    expected = {
      routing = "native";
      autoDirect = "false";
      ciliumIptables = "true";
      directDevice = "fk-alpha-1";
    };
  };

  test_ciliumValuesKubeProxyReplacement = {
    expr = ciliumConfigData."kube-proxy-replacement";
    expected = "true";
  };

  test_ciliumValuesMtu = {
    # DP-F16: 16 bytes under the cluster-wide minimum interface MTU
    # (the fake links are 1500 and 1400).
    expr = ciliumConfigData."mtu";
    expected = "1384";
  };

  test_ciliumValuesApiViaLocalHaproxy = {
    expr = {
      host = envValue "KUBERNETES_SERVICE_HOST";
      port = envValue "KUBERNETES_SERVICE_PORT";
    };
    expected = {
      host = "kubeapi-rke2.clan";
      port = "7443";
    };
  };

  # The bootstrap bundle replaces the distro manifests dir and the
  # HelmChartConfig machinery (D40): bundle at the clan-owned etc path,
  # SSA oneshot on the clusterInit node, no distro manifests wiring.
  test_bootstrapBundleWiring = {
    expr = {
      bundleEtc = alphaTransport.environment.etc ? "clan-bootstrap/rke2/bundle.yaml";
      applyUnit = alphaTransport.systemd.services ? rke2-rke2-bootstrap-apply;
      oneshotRetries = let
        u = alphaTransport.systemd.services.rke2-rke2-bootstrap-apply;
      in
        u.serviceConfig.Type
        == "oneshot"
        && u.serviceConfig.Restart == "on-failure"
        # D40 (G11): bounded retries; a changed deployed bundle re-runs it
        && u.unitConfig.StartLimitBurst == 12
        && u.restartTriggers == [alphaTransport.environment.etc."clan-bootstrap/rke2/bundle.yaml".source]
        # R6-2: after this node's images are imported and tagged
        && u.after == ["rke2-server.service" "kube-cluster-rke2-image-digest-aliases.service"];
      noManifests = alphaTransport.services.rke2.manifests == {};
      agentNoBundle = !(gammaTransport.environment.etc ? "clan-bootstrap/rke2/bundle.yaml");
      agentNoUnit = !(gammaTransport.systemd.services ? rke2-rke2-bootstrap-apply);
      # DP-K10: every server applies the bundle on its own deploy, and
      # keeps and proves the guards on a timer; every node holds the
      # guard policies as files
      everyServerApplies = betaTransport.systemd.services ? rke2-rke2-bootstrap-apply && betaTransport.environment.etc ? "clan-bootstrap/rke2/bundle.yaml";
      guardsTimer = map (node: node.systemd.timers ? rke2-rke2-guards) [alphaTransport betaTransport gammaTransport];
      policyFiles = map (node: {
        unit = node.systemd.services ? rke2-rke2-static-policies;
        directory = lib.elem "d /var/lib/clan-cnp 0755 root root -" node.systemd.tmpfiles.rules;
      }) [alphaTransport betaTransport gammaTransport];
    };
    expected = {
      bundleEtc = true;
      applyUnit = true;
      oneshotRetries = true;
      noManifests = true;
      agentNoBundle = true;
      agentNoUnit = true;
      everyServerApplies = true;
      # servers alpha and beta; gamma is an agent
      guardsTimer = [true true false];
      policyFiles =
        lib.genList (_: {
          unit = true;
          directory = true;
        })
        3;
    };
  };

  # The digest-alias oneshot (D26/D40 airgap): the bundle references images
  # digest-pinned; preloaded tarballs only register repo:tag, so every node
  # tags each pinned image under its name@digest alias for offline CRI
  # resolution. Server nodes order after rke2-server, agents after
  # rke2-agent.
  test_imageDigestAliasWiring = {
    expr = let
      unit = alphaTransport.systemd.services.kube-cluster-rke2-image-digest-aliases or null;
      agentUnit = gammaTransport.systemd.services.kube-cluster-rke2-image-digest-aliases or null;
      aliases =
        if unit == null
        then [{alias = "";}]
        else unit.serviceConfig.ExecStart.passthru.aliases;
    in {
      serverHasUnit = unit != null;
      agentHasUnit = agentUnit != null;
      # 4 Cilium images + 1 clan CoreDNS, every alias in name@digest form
      aliasesPinnedDigests =
        builtins.length aliases == 5 && lib.all (a: lib.hasInfix "@sha256:" a.alias) aliases;
      serverAfterRuntime = unit == null || unit.after == ["rke2-server.service"];
      agentAfterRuntime = agentUnit == null || agentUnit.after == ["rke2-agent.service"];
    };
    expected = {
      serverHasUnit = true;
      agentHasUnit = true;
      aliasesPinnedDigests = true;
      serverAfterRuntime = true;
      agentAfterRuntime = true;
    };
  };

  # DP-K18, probe Z: the node is named like the machine; every node
  # carries the kubelet's graceful shutdown; a server drains itself
  # before a planned shutdown (an agent has no admin credential).
  test_drainAndNodeName = {
    expr = {
      nodeName = map (node: node.clan.kubeClusters.rke2.renderedDistroConfig.node-name) [alphaTransport gammaTransport];
      shutdown = map (node: lib.any (lib.hasInfix "agent/etc/kubelet.conf.d/90-clan-shutdown.conf") node.systemd.tmpfiles.rules) [alphaTransport gammaTransport];
      drain = map (node: node.systemd.services ? rke2-rke2-drain-watch && node.systemd.services ? rke2-rke2-drain) [alphaTransport gammaTransport];
      inhibit = alphaTransport.services.logind.settings.Login.InhibitDelayMaxSec;
    };
    expected = {
      nodeName = ["alpha" "gamma"];
      shutdown = [true true];
      # alpha is a server, gamma an agent
      drain = [true false];
      inhibit = 150;
    };
  };

  # DP-K15 (owner P7): the distro runs only what the contract names.
  # Every packaged add-on is disabled, and no key is rendered that the
  # distro does not know.
  test_distroRunsNoPackagedAddon = {
    expr = {
      # rke2 knows neither key: it logs "Unknown flag" and goes on
      helmKey = alphaRenderedConfig ? disable-helm-controller;
      initKey = alphaRenderedConfig ? cluster-init;
      ingress = alphaRenderedConfig.ingress-controller;
      addons = alphaRenderedConfig.disable;
    };
    expected = {
      helmKey = false;
      initKey = false;
      ingress = "none";
      addons = [
        "rke2-cilium"
        "rke2-coredns"
        "rke2-ingress-nginx"
        "rke2-metrics-server"
        "rke2-snapshot-controller"
        "rke2-snapshot-controller-crd"
        "rke2-snapshot-validation-webhook"
        "rke2-gateway-api-crd"
        "rke2-runtimeclasses"
        "rke2-security-responder"
        "rke2-traefik"
        "rke2-traefik-crd"
      ];
    };
  };

  test_ciliumNodeIpamDefault = {
    expr = {
      nodeIpam = ciliumConfigData."enable-node-ipam";
      defaultLbIpam = ciliumConfigData."default-lb-service-ipam";
    };
    expected = {
      # DP-K21: LB-IPAM pools only
      nodeIpam = "false";
      defaultLbIpam = "lbipam";
    };
  };

  test_haproxyEnabledEverywhere = {
    expr = {
      server = alphaTransport.services.haproxy.enable;
      agent = gammaTransport.services.haproxy.enable;
    };
    expected = {
      server = true;
      agent = true;
    };
  };

  test_haproxyPortDerivation = {
    # cilium.id = 1 -> kubeapi LB 7443, supervisor LB 8443, stats 8404.
    expr = {
      # D76: the fronts bind loopback only
      kubeapi = lib.hasInfix "bind 127.0.0.1:7443" alphaHaproxyConfig;
      kubeapi6 = lib.hasInfix "bind [::1]:7443" alphaHaproxyConfig;
      notOnNodeAddress = !(lib.hasInfix "bind 10.42.0.1" alphaHaproxyConfig) && !(lib.hasInfix "bind [fd10:42::1]" alphaHaproxyConfig);
      supervisor = lib.hasInfix "bind 127.0.0.1:8443" alphaHaproxyConfig;
      # an agent's supervisor front has the supervisor's own port (§3.6)
      agentSupervisor = lib.hasInfix "bind 127.0.0.1:9345" gammaHaproxyConfig && lib.hasInfix "bind [::1]:9345" gammaHaproxyConfig;
      # K15: the stats page is on loopback
      stats = lib.hasInfix "bind 127.0.0.1:8404" alphaHaproxyConfig;
    };
    expected = {
      kubeapi = true;
      kubeapi6 = true;
      notOnNodeAddress = true;
      supervisor = true;
      agentSupervisor = true;
      stats = true;
    };
  };

  test_haproxyBackendsAllServers = {
    # alpha (server) lists itself plain and beta as backup, both families,
    # targeting the real apiserver port 6443 and supervisor port 9345.
    expr = {
      # every connection leaves with this node's address (D76)
      selfPlain = lib.hasInfix "server alpha-4 10.42.0.1:6443 source 10.42.0.1\n" alphaHaproxyConfig;
      peerBackup = lib.hasInfix "server beta-4 10.42.0.2:6443 source 10.42.0.1 backup" alphaHaproxyConfig;
      peerBackup6 = lib.hasInfix "server beta-6 [fd10:42::2]:9345 source [fd10:42::1] backup" alphaHaproxyConfig;
    };
    expected = {
      selfPlain = true;
      peerBackup = true;
      peerBackup6 = true;
    };
  };

  test_haproxyAgentBackupsPlain = {
    # Agents list every server plain (no backup flag).
    expr = {
      alphaPlain = lib.hasInfix "server alpha-4 10.42.0.1:6443 source 10.42.0.3\n" gammaHaproxyConfig;
      betaPlain = lib.hasInfix "server beta-4 10.42.0.2:6443 source 10.42.0.3\n" gammaHaproxyConfig;
      noBackups = !(lib.hasInfix " backup" gammaHaproxyConfig);
    };
    expected = {
      alphaPlain = true;
      betaPlain = true;
      noBackups = true;
    };
  };

  # D76: the kubeapi FQDN resolves to loopback, where the fronts listen.
  test_kubeapiFqdnOnLoopback = {
    expr = {
      alpha = alphaTransport.networking.extraHosts;
      gamma = gammaTransport.networking.extraHosts;
      haproxyAfterIfstate = lib.elem "ifstate.service" (gammaTransport.systemd.services.haproxy.after or []);
    };
    expected = {
      alpha = "127.0.0.1 kubeapi-rke2.clan\n::1 kubeapi-rke2.clan\n";
      gamma = "127.0.0.1 kubeapi-rke2.clan\n::1 kubeapi-rke2.clan\n";
      haproxyAfterIfstate = true;
    };
  };

  test_pkiSyncServerOnly = {
    expr = {
      serverHas = alphaTransport.systemd.services ? rke2-rke2-pki-sync-tls;
      agentHas = gammaTransport.systemd.services ? rke2-rke2-pki-sync-tls;
      # K10: no path unit copies a regenerated CA into a running server
      serverPath = alphaTransport.systemd.paths ? rke2-rke2-pki-sync-tls;
    };
    expected = {
      serverHas = true;
      agentHas = false;
      serverPath = false;
    };
  };

  test_haproxyHealthcheckTls = {
    expr = {
      checkSsl = lib.hasInfix "default-server check check-ssl verify required" alphaHaproxyConfig;
      supervisorRealApiPort = lib.hasInfix "default-server check check-ssl port 6443" alphaHaproxyConfig;
      sni = lib.hasInfix "sni str(kubeapi-rke2.clan)" alphaHaproxyConfig;
      readyz = lib.hasInfix "option httpchk GET /readyz" alphaHaproxyConfig;
    };
    expected = {
      checkSsl = true;
      supervisorRealApiPort = true;
      sni = true;
      readyz = true;
    };
  };

  test_ciliumFirewallForwarding = {
    expr = {
      nftables = alphaTransport.networking.nftables.enable;
      reversePathTransport = lib.hasInfix ''iifname "fk-alpha-1" accept'' alphaTransport.networking.firewall.extraReversePathFilterRules;
      reversePathProxy = lib.hasInfix "meta mark and 0x0f00 == 0x0200 accept" alphaTransport.networking.firewall.extraReversePathFilterRules;
      fromPods = lib.hasInfix ''iifname { "cilium*", "lxc*" } accept'' alphaTransport.networking.firewall.extraForwardRules;
      toPods = lib.hasInfix ''oifname { "cilium*", "lxc*" } accept'' alphaTransport.networking.firewall.extraForwardRules;
    };
    expected = {
      nftables = true;
      reversePathTransport = true;
      reversePathProxy = true;
      fromPods = true;
      toPods = true;
    };
  };

  test_twoClusterInitAssertion = {
    expr = failedAssertion alphaDualInit "exactly one server must set clusterInit";
    expected = true;
  };

  # K-A8: the distro's own options are cluster-level too: a server with
  # `profile = "cis"` beside an agent without it is refused.
  test_profileParity = let
    evaled = mkEvaled (lib.recursiveUpdate transportInventory {
      instances.rke2.roles.server.settings.profile = "cis";
    });
  in {
    expr = failedAssertion evaled.config.nixosConfigurations.alpha.config "/network.fabric/profile/apiServer uniformly";
    expected = true;
  };

  # D78: `profile` is null or "cis" (the one hardening mode a suite runs,
  # rke2-cis); "cis" maps to the module's cisHardening.
  test_profileEnum = let
    withProfile = profile:
      (mkEvaled (lib.recursiveUpdate transportInventory {
        instances.rke2.roles.server.settings.profile = profile;
        instances.rke2.roles.agent.settings.profile = profile;
      })).config.nixosConfigurations.alpha.config;
  in {
    expr = {
      other = (builtins.tryEval (withProfile "hardened").services.rke2.cisHardening).success;
      cis = (withProfile "cis").services.rke2.cisHardening;
    };
    expected = {
      other = false;
      cis = true;
    };
  };

  # D79: under the CIS profile the ClusterMesh API server takes its
  # peers (the profile's kube-system policy admits kube-system only):
  # one CiliumNetworkPolicy, the Service's own ranges and the node
  # entities, on the etcd port; without the profile there is none
  test_cisMeshPolicy = let
    policyOf = profile: let
      config =
        (mkEvaled (lib.recursiveUpdate transportInventory {
          instances.rke2.roles.server.settings.profile = profile;
          instances.rke2.roles.agent.settings.profile = profile;
        })).config.nixosConfigurations.alpha.config;
      objs = builtins.fromJSON config.clan.kubeClusters.rke2.bundleJson;
    in
      lib.findFirst (o: o.kind == "CiliumNetworkPolicy" && o.metadata.name == "clan-clustermesh-apiserver") null objs;
    cis = policyOf "cis";
    service = findObj "Service" "clustermesh-apiserver";
  in {
    expr = {
      namespace = cis.metadata.namespace;
      selector = cis.spec.endpointSelector.matchLabels;
      ranges = (builtins.head cis.spec.ingress).fromCIDR == service.spec.loadBalancerSourceRanges;
      entities = (builtins.elemAt cis.spec.ingress 1).fromEntities;
      ports = lib.unique (map (rule: rule.toPorts) cis.spec.ingress);
      without = policyOf null;
    };
    expected = {
      namespace = "kube-system";
      selector."k8s-app" = "clustermesh-apiserver";
      ranges = true;
      entities = ["host" "remote-node"];
      ports = [
        [
          {
            ports = [
              {
                port = "2379";
                protocol = "TCP";
              }
            ];
          }
        ]
      ];
      without = null;
    };
  };

  # D76: network.fabric is required (manual addresses are gone), and a
  # member outside the fabric instance is named by an assertion.
  test_fabricRequired = {
    expr =
      (builtins.tryEval
        (mkEvaled {
          instances = {
            mesh = mkMesh ["alpha"];
            rke2 = {
              module.name = "rke2";
              module.input = "self";
              roles.server.machines.alpha.settings.clusterInit = true;
            };
          };
        }).config.nixosConfigurations.alpha.config.services.haproxy.config).success;
    expected = false;
  };

  # K-A7: addresses and the domain are typed; a prefix length in a
  # CIDR's place or a domain with a space fails at evaluation.
  test_typedOptions = let
    evalWith = settings:
      (builtins.tryEval (
        builtins.toJSON
        (mkEvaled (lib.recursiveUpdate pairInventory {
          instances.rke2.roles.server.settings = settings;
        })).config.nixosConfigurations.alpha.config.clan.kubeClusters.rke2.renderedDistroConfig
      )).success;
  in {
    expr = {
      podCidrNoPrefix = evalWith {
        network = {
          podCIDRv4 = "10.9.0.0";
          podCIDRv6 = "fd10:9::/56";
        };
      };
      podCidrV6InV4 = evalWith {
        network = {
          podCIDRv4 = "fd10:9::/56";
          podCIDRv6 = "fd10:9::/56";
        };
      };
      badDomain = evalWith {domain = "bad domain";};
      goodDomain = evalWith {domain = "example.org";};
    };
    expected = {
      podCidrNoPrefix = false;
      podCidrV6InV4 = false;
      badDomain = false;
      goodDomain = true;
    };
  };

  # H7: the README quick start evaluates with no failed assertion, and
  # the README shows it verbatim.
  test_readmeQuickStart = let
    inventory = import ./readme-inventory.nix;
    alpha = (mkEvaled inventory).config.nixosConfigurations.alpha.config;
  in {
    expr = {
      shown = lib.hasInfix (builtins.readFile ./readme-inventory.nix) (builtins.readFile ../README.md);
      # the services' own assertions (the machine has no disk or boot
      # loader in this fixture)
      failed = lib.filter (m: lib.hasInfix "kube" m || lib.hasInfix "fabric" m) (
        map (a: a.message) (lib.filter (a: !a.assertion) alpha.assertions)
      );
      rendered = builtins.isString alpha.services.haproxy.config;
    };
    expected = {
      shown = true;
      failed = [];
      rendered = true;
    };
  };

  # --- kube_cluster export (§6.2) ------------------------------------------

  test_kubeClusterExport = {
    expr = {
      inherit
        (kubeClusterExport)
        schemaVersion
        name
        ciliumId
        meshGroup
        ;
      inherit (kubeClusterExport) network;
      meshPeers = kubeClusterExport.mesh.peers;
      meshPlacement = kubeClusterExport.mesh.placement;
      meshExposure = kubeClusterExport.mesh.exposure;
      inherit (kubeClusterExport) datapath;
      controlRole = kubeClusterExport.controlDomain.role;
      memberNames = builtins.attrNames kubeClusterExport.members;
      alphaMember = kubeClusterExport.members.alpha;
      betaTopology = kubeClusterExport.members.beta.topology;
      poolNames = builtins.attrNames kubeClusterExport.pools;
      fabricPool = removeAttrs kubeClusterExport.pools.rke2-fabric ["blocks"];
    };
    expected = {
      schemaVersion = 1;
      name = "rke2";
      ciliumId = 1;
      meshGroup = "mesh";
      meshPeers = null;
      meshPlacement = "voters";
      # D60: a native transport exposes the internalLoadBalancer capability
      # and the default fabric pool exists → auto resolves to the internal
      # LoadBalancer on the fabric VIP (offset 79).
      meshExposure = {
        method = "internal-load-balancer";
        nodePort = null;
        replicas = 2;
        vip4 = "172.16.1.79";
        loadBalancerClass = "io.cilium/bgp-control-plane";
        published = ["https://172.16.1.79:2379"];
      };
      datapath = {
        routeExchange = "local-router";
        devices = [
          "fk-alpha-1"
          "fk-alpha-2"
        ];
        directRoutingDevice = "fk-alpha-1";
        mtu = 1384;
        internalLoadBalancer = true;
        nodePort = true;
      };
      network = {
        podCIDRv4 = "10.1.0.0/16";
        podCIDRv6 = "fd10:1::/56";
        # the published pod block (routed-fabric R11)
        podMaskSizeV4 = 24;
        podMaskSizeV6 = 64;
        serviceCIDRv4 = "10.2.0.0/16";
        serviceCIDRv6 = "fd10:2::/112";
        clusterDNS = "10.2.0.10";
        fabric = {
          service = "fake-transport";
          instance = "mesh";
        };
      };
      controlRole = "standalone";
      memberNames = [
        "alpha"
        "beta"
        "gamma"
      ];
      alphaMember = {
        role = "server";
        ipv4 = "10.42.0.1";
        ipv6 = "fd10:42::1";
        endpoint = null;
        interfaces = [
          "fk-alpha-1"
          "fk-alpha-2"
        ];
        mtu = 1384;
        port = 59999;
        topology = {
          region = "rke2";
          zone = "rke2";
        };
      };
      betaTopology = {
        region = "rke2";
        zone = "dc2";
      };
      # DP-K21: no pool of node addresses; the fabric pool only
      poolNames = ["rke2-fabric"];
      fabricPool = {
        serviceSelector."clan.lol/pool" = "rke2-fabric";
        owner = null;
        public = false;
        delivery = "shared-bgp";
      };
    };
  };

  # Deep eval of the whole exports tree (the clan CLI trap): every leaf
  # must be defined.
  test_exportsDeepEval = {
    expr = builtins.deepSeq transportEvaled.config.exports true;
    expected = true;
  };

  # --- topology labels (invariant 7) ----------------------------------------

  test_topologyLabelsDefaultToInstanceName = {
    expr = alphaTransport.services.rke2.nodeLabel;
    expected = [
      "cluster=rke2"
      "role=server"
      "machine=alpha"
      "topology.kubernetes.io/region=rke2"
      "topology.kubernetes.io/zone=rke2"
    ];
  };

  test_topologyLabelsPerMachineOverride = {
    expr = builtins.filter (lib.hasPrefix "topology.kubernetes.io/") betaTransport.services.rke2.nodeLabel;
    expected = [
      "topology.kubernetes.io/region=rke2"
      "topology.kubernetes.io/zone=dc2"
    ];
  };

  test_topologyLabelsAgent = {
    expr = builtins.filter (lib.hasPrefix "topology.kubernetes.io/") gammaTransport.services.rke2.nodeLabel;
    expected = [
      "topology.kubernetes.io/region=rke2"
      "topology.kubernetes.io/zone=rke2"
    ];
  };

  # --- all-or-none transport posture (§6.3) ---------------------------------

  test_postureMissingMemberRejected = {
    expr = failedAssertion postureEvaled.config.nixosConfigurations.alpha.config "no node_transport export from network.fabric";
    expected = true;
  };

  # --- D16: one cluster per node, across distro services ---------------------

  test_nodeInTwoClustersCrossServiceThrows = {
    expr = !(builtins.tryEval (builtins.deepSeq dualClaimEvaled.config true)).success;
    expected = true;
  };

  # --- phase 5: BGP / fabric / BIRD (D9/D10/D19/D22) ---------------------------

  # The native third-party transport renders the BGP v2 resource set.
  test_bgpResourcesInBundle = {
    expr = let
      ccAlpha = fakeFindObj "CiliumBGPClusterConfig" "rke2-a-alpha";
      ccBeta = fakeFindObj "CiliumBGPClusterConfig" "rke2-a-beta";
      ccGamma = fakeFindObj "CiliumBGPClusterConfig" "rke2-a-gamma";
      pc = fakeFindObj "CiliumBGPPeerConfig" "rke2-a-alpha-frr";
      adv = fakeFindObj "CiliumBGPAdvertisement" "rke2-a-alpha-service-vips";
      podAdv = fakeFindObj "CiliumBGPAdvertisement" "rke2-a-alpha-pod-pools";
      instance = builtins.head ccAlpha.spec.bgpInstances;
      fabricPool = fakeFindObj "CiliumLoadBalancerIPPool" "rke2-a-fabric";
    in {
      perNode = ccAlpha != null && ccBeta != null && ccGamma == null;
      selector = ccAlpha.spec.nodeSelector.matchLabels."kubernetes.io/hostname";
      asns = {
        local = instance.localASN;
        peer = (builtins.head instance.peers).peerASN;
      };
      dialOut = (builtins.head instance.peers).peerAddress;
      noListener = !(instance ? localPort);
      timers = pc.spec.timers;
      fabricBlocks = fabricPool.spec.blocks;
      advPools = (builtins.head adv.spec.advertisements).selector.matchExpressions;
      podAdvType = (builtins.head podAdv.spec.advertisements).advertisementType;
      podAdvSelector = (builtins.head podAdv.spec.advertisements).selector.matchLabels;
      noClusterIpAdvert = fakeFindObj "CiliumBGPAdvertisement" "rke2-a-alpha-cluster-ips" == null;
    };
    expected = {
      perNode = true;
      selector = "alpha";
      asns = {
        local = 4268898264;
        peer = 4258224172;
      };
      dialOut = "::1";
      noListener = true;
      podAdvType = "CiliumPodIPPool";
      podAdvSelector."clan.lol/cluster" = "rke2-a";
      timers = {
        holdTimeSeconds = 9;
        keepAliveTimeSeconds = 3;
        connectRetryTimeSeconds = 5;
      };
      fabricBlocks = [
        {cidr = "172.16.1.0/24";}
        {cidr = "fd11:1::/64";}
      ];
      advPools = [
        {
          key = "clan.lol/pool";
          operator = "In";
          values = ["rke2-a-fabric"];
        }
      ];
      noClusterIpAdvert = true;
    };
  };

  # Member-facing private DNS is wholly day-2 (D22): no private CoreDNS
  # objects or offset-53 VIP appear in the bootstrap bundle.
  test_noPrivateCoreDNSInBundle = {
    expr =
      lib.all (o: o.metadata.name != "coredns-private") bundleObjs
      && !(lib.hasInfix "172.16.1.53" (builtins.toJSON bundleObjs));
    expected = true;
  };

  # D19 revised: routed-fabric owns the ONE host routing stack (FRR) — the
  # distro service renders no second routing stack or legacy loopback-link unit.
  test_noSecondRoutingStack = {
    expr = !(alphaTransport.systemd.services ? kube-cluster-rke2-bgp-link);
    expected = true;
  };

  # §6.12: disabling the fabric while leaving bgp.enable on is an eval error.
  test_bgpCouplingServiceAssertion = {
    expr = let
      bad = mkEvaled (
        lib.recursiveUpdate fakeInventory {
          instances.rke2-a.roles.server.settings.fabric.enable = false;
        }
      );
    in
      failedAssertion bad.config.nixosConfigurations.alpha.config "BGP only for node-bgp/shared-bgp pools";
    expected = true;
  };

  # D9 (round 22 PR review): a routed-fabric node ASN equal to the cluster's
  # Cilium ASN would make the Cilium→FRR `::1` session accidental iBGP. The
  # default fake fleet's allocations are disjoint and no host pin is set.
  test_bgpAsnCollisionSilentByDefault = {
    expr = {
      collision = failedAssertion alphaFake "accidental iBGP";
      hostPin = failedAssertion alphaFake "bgp.hostASN must match";
    };
    expected = {
      collision = false;
      hostPin = false;
    };
  };

  # A Cilium/host collision offers only remedies that change one side of the
  # real FRR session: a different Cilium ASN or a regenerated fabric ASN.
  test_bgpAsnCollisionCiliumPinRejected = {
    expr = let
      bad = mkEvaled (
        lib.recursiveUpdate fakeInventory {
          instances.rke2-a.roles.server.settings.bgp.ciliumASN = 4258224173;
        }
      );
      badAlpha = bad.config.nixosConfigurations.alpha.config;
    in {
      fired = failedAssertion badAlpha "accidental iBGP";
      namesCluster = failedAssertion badAlpha "kube-cluster/rke2-a";
      namesAsn = failedAssertion badAlpha "4258224173";
      namesMachine = failedAssertion badAlpha "machine(s) beta";
      namesCiliumPinFix = failedAssertion badAlpha "bgp.ciliumASN";
      namesRegenerateFix = failedAssertion badAlpha "clan vars generate beta --generator routed-fabric-fabric-asn --regenerate";
    };
    expected = {
      fired = true;
      namesCluster = true;
      namesAsn = true;
      namesMachine = true;
      namesCiliumPinFix = true;
      namesRegenerateFix = true;
    };
  };

  # FRR ignores a hostASN override, so a pin that differs from the allocated
  # transport ASN is rejected instead of silently changing Cilium's peer.
  test_bgpHostAsnPinMismatchRejected = {
    expr = let
      bad = mkEvaled (
        lib.recursiveUpdate fakeInventory {
          instances.rke2-a.roles.server.machines = {
            alpha.settings.bgp.hostASN = 4258224172;
            beta.settings.bgp.hostASN = 4268898264;
          };
        }
      );
      badAlpha = bad.config.nixosConfigurations.alpha.config;
    in {
      fired = failedAssertion badAlpha "bgp.hostASN must match the local-router transport ASN";
      namesMachine = failedAssertion badAlpha "machine beta";
      namesPin = failedAssertion badAlpha "pins 4268898264";
      namesAllocated = failedAssertion badAlpha "transport allocates 4258224173";
      namesRemoveFix = failedAssertion badAlpha "remove the bgp.hostASN pin";
      namesRegenerateFix = failedAssertion badAlpha "clan vars generate beta --generator routed-fabric-fabric-asn --regenerate";
    };
    expected = {
      fired = true;
      namesMachine = true;
      namesPin = true;
      namesAllocated = true;
      namesRemoveFix = true;
      namesRegenerateFix = true;
    };
  };

  # A pin equal to the transport allocation is a valid consistency check.
  test_bgpHostAsnPinEqualAccepted = {
    expr = let
      fixed = mkEvaled (
        lib.recursiveUpdate fakeInventory {
          instances.rke2-a.roles.server.machines = {
            alpha.settings.bgp.hostASN = 4258224172;
            beta.settings.bgp.hostASN = 4258224173;
          };
        }
      );
      fixedAlpha = fixed.config.nixosConfigurations.alpha.config;
    in {
      hostPin = failedAssertion fixedAlpha "bgp.hostASN must match";
      collision = failedAssertion fixedAlpha "accidental iBGP";
    };
    expected = {
      hostPin = false;
      collision = false;
    };
  };

  # D19 revised: ONE dual-AF `::1` session to the node-local FRR, no
  # localPort (timers pinned per D9/D55).
  test_localFrrSessionShape = {
    expr = let
      find = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null fakeBundleObjs;
      instance = builtins.head (find "CiliumBGPClusterConfig" "rke2-a-alpha").spec.bgpInstances;
      peer = builtins.head instance.peers;
      pc = find "CiliumBGPPeerConfig" "rke2-a-alpha-frr";
    in {
      inherit (peer) peerASN peerAddress;
      noLocalPort = !(instance ? localPort);
      peerRef = peer.peerConfigRef.name;
      bothFamilies = map (f: f.afi) pc.spec.families;
      timers = pc.spec.timers;
    };
    expected = {
      peerASN = 4258224172;
      peerAddress = "::1";
      noLocalPort = true;
      peerRef = "rke2-a-alpha-frr";
      bothFamilies = [
        "ipv4"
        "ipv6"
      ];
      timers = {
        holdTimeSeconds = 9;
        keepAliveTimeSeconds = 3;
        connectRetryTimeSeconds = 5;
      };
    };
  };

  # A local-router transport renders the pod-route BGP plane and the
  # private fabric pool (D9, D10).
  test_kubeClusterExportBgpFabric = {
    expr = {
      inherit
        (kubeClusterExport.bgp)
        enabled
        ciliumAsn
        hostAsn
        advertiseClusterIPs
        ;
      inherit (kubeClusterExport) fabric;
      fabricPoolAbsent = !(kubeClusterExport.pools ? rke2-fabric);
    };
    expected = {
      enabled = true;
      ciliumAsn = 4200812391;
      hostAsn = 4258224172;
      advertiseClusterIPs = false;
      fabric = {
        enabled = true;
        pool = "rke2-fabric";
        ipv4Block = "172.16.1.0/24";
        ipv6Block = "fd11:1::/64";
      };
      fabricPoolAbsent = false;
    };
  };

  # --- D58: generic node_transport consumption (third-party overlay) -------

  test_fakeTransportNodeAddresses = {
    expr = alphaFake.services.rke2.nodeIP;
    expected = "192.168.77.1,fd77::1";
  };

  test_fakeTransportDerivedProfile = {
    expr = {
      routing = fakeCiliumConfigData."routing-mode";
      autoDirect = fakeCiliumConfigData."auto-direct-node-routes";
      directDevice = fakeCiliumConfigData."direct-routing-device";
      # Devices cover EVERY member's datapath interfaces; the MTU is the
      # cluster-wide minimum (beta's 1400-underlay link is 1300), minus 16 (DP-F16).
      devices = fakeCiliumConfigData."devices";
      mtu = fakeCiliumConfigData."mtu";
    };
    expected = {
      routing = "native";
      autoDirect = "false";
      directDevice = "fk-alpha-1";
      devices = "fk-alpha-1 fk-alpha-2 fk-beta-1 fk-beta-2";
      mtu = "1284";
    };
  };

  test_fakeTransportExportFacts = {
    expr = {
      a = {
        inherit (fakeExportOf "rke2-a") meshGroup datapath;
        exposure = (fakeExportOf "rke2-a").mesh.exposure;
      };
      bExposure = (fakeExportOf "rke2-b").mesh.exposure;
    };
    expected = {
      a = {
        meshGroup = "fabric";
        datapath = {
          routeExchange = "local-router";
          devices = [
            "fk-alpha-1"
            "fk-alpha-2"
          ];
          directRoutingDevice = "fk-alpha-1";
          mtu = 1284;
          internalLoadBalancer = true;
          nodePort = true;
        };
        exposure = {
          method = "internal-load-balancer";
          nodePort = null;
          replicas = 2;
          vip4 = "172.16.1.79";
          loadBalancerClass = "io.cilium/bgp-control-plane";
          published = ["https://172.16.1.79:2379"];
        };
      };
      bExposure = {
        method = "internal-load-balancer";
        nodePort = null;
        replicas = 2;
        vip4 = "172.16.2.79";
        loadBalancerClass = "io.cilium/bgp-control-plane";
        published = ["https://172.16.2.79:2379"];
      };
    };
  };

  # --- D60: ClusterMesh rendering across the fake overlay -------------------

  test_clustermeshBundleRendering = {
    expr = {
      replicas = fakeApiserverDeploy.spec.replicas;
      strategy = fakeApiserverDeploy.spec.strategy;
      requiredAntiAffinity =
        fakeApiserverDeploy.spec.template.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution
        != [];
      svcType = fakeApiserverSvc.spec.type;
      etp = fakeApiserverSvc.spec.externalTrafficPolicy;
      class = fakeApiserverSvc.spec.loadBalancerClass;
      lbipam = fakeApiserverSvc.metadata.annotations."lbipam.cilium.io/ips";
      users = fakeUsers;
      peersKeyPresent = fakeClustermeshSecret != null;
      # K5: `data` (base64), never `stringData`
      peersEndpoints = fakeClustermeshSecret.data."rke2-b" or null;
      peersStringData = fakeClustermeshSecret ? stringData;
      clustermeshEnable = fakeCiliumConfigData."clustermesh-enable";
    };
    expected = {
      replicas = 2;
      strategy = {
        type = "RollingUpdate";
        rollingUpdate = {
          maxSurge = 0;
          maxUnavailable = 1;
        };
      };
      requiredAntiAffinity = true;
      svcType = "LoadBalancer";
      etp = "Local";
      class = "io.cilium/bgp-control-plane";
      lbipam = "172.16.1.79";
      users = "users:\n- name: remote-rke2-b\n  role: remote\n";
      peersKeyPresent = true;
      # base64 of "endpoints:\n- https://172.16.2.79:2379\n…" (coreutils base64)
      peersEndpoints = "ZW5kcG9pbnRzOgotIGh0dHBzOi8vMTcyLjE2LjIuNzk6MjM3OQp0cnVzdGVkLWNhLWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQtY2EuY3J0CmtleS1maWxlOiAvdmFyL2xpYi9jaWxpdW0vY2x1c3Rlcm1lc2gvY29tbW9uLWV0Y2QtY2xpZW50LmtleQpjZXJ0LWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQuY3J0";
      peersStringData = false;
      clustermeshEnable = "true";
    };
  };

  test_clustermeshReverseBundleRendering = {
    expr = let
      objs = builtins.fromJSON gammaFake.clan.kubeClusters.rke2-b.bundleJson;
      secret = lib.findFirst (o: o.kind == "Secret" && o.metadata.name == "cilium-clustermesh") null objs;
      users =
        (lib.findFirst (
            o: o.kind == "ConfigMap" && o.metadata.name == "clustermesh-remote-users"
          )
          null
          objs).data."users.yaml";
    in {
      endpoints = secret.data."rke2-a" or null;
      inherit users;
    };
    expected = {
      endpoints = "ZW5kcG9pbnRzOgotIGh0dHBzOi8vMTcyLjE2LjEuNzk6MjM3OQp0cnVzdGVkLWNhLWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQtY2EuY3J0CmtleS1maWxlOiAvdmFyL2xpYi9jaWxpdW0vY2x1c3Rlcm1lc2gvY29tbW9uLWV0Y2QtY2xpZW50LmtleQpjZXJ0LWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQuY3J0";
      users = "users:\n- name: remote-rke2-a\n  role: remote\n";
    };
  };

  test_clustermeshSecretsUnit = {
    expr = {
      initHasUnit = alphaFake.systemd.services ? rke2-rke2-a-clustermesh-secrets;
      afterBootstrap =
        alphaFake.systemd.services.rke2-rke2-a-clustermesh-secrets.after
        == [
          "rke2-server.service"
          "rke2-rke2-a-bootstrap-apply.service"
        ];
      nonInitNoUnit = !(gammaFake.systemd.services ? rke2-rke2-a-clustermesh-secrets);
      caGen =
        fakeEvaled.config.nixosConfigurations.alpha.config.clan.core.vars.generators
          ? "rancher-clustermesh-ca-fabric";
    };
    expected = {
      initHasUnit = true;
      afterBootstrap = true;
      nonInitNoUnit = true;
      caGen = true;
    };
  };

  test_clustermeshAsymmetricPeersRejected = {
    expr = !(builtins.tryEval (builtins.deepSeq fakeAsymmetricEvaled.config true)).success;
    expected = true;
  };

  test_forwardingFact = {
    expr = alphaPair.clan.networkFacts.forwarding;
    expected = true;
  };
  # O7 (specs/design-gateway.md §3.5): pods are forwarded; a CLAT host
  # leaves the pod links to Cilium
  test_forwardLinksFact = {
    expr = lib.all (link: lib.elem link alphaPair.clan.networkFacts.forwardLinks) ["cilium*" "lxc*"];
    expected = true;
  };

  # D69: NodePorts answer on the members' node addresses only, as host
  # prefixes, never on another address of a `devices` link.
  test_nodePortAddresses = let
    entries = lib.splitString "," fakeCiliumConfigData."nodeport-addresses";
  in {
    expr = {
      hostPrefixes = lib.all (entry: lib.hasSuffix "/32" entry || lib.hasSuffix "/128" entry) entries;
      alpha = lib.elem "192.168.77.1/32" entries && lib.elem "fd77::1/128" entries;
      perMember = builtins.length entries / 2 >= 2;
    };
    expected = {
      hostPrefixes = true;
      alpha = true;
      perMember = true;
    };
  };

  # D70: with two or more members the CoreDNS replicas never share a node.
  test_coreDNSSpread = {
    expr = (fakeFindObj "Deployment" "coredns").spec.template.spec.topologySpreadConstraints;
    expected = [
      {
        labelSelector.matchLabels."k8s-app" = "kube-dns";
        maxSkew = 1;
        minDomains = 2;
        topologyKey = "kubernetes.io/hostname";
        whenUnsatisfiable = "DoNotSchedule";
      }
    ];
  };

  # The cluster's ranges reach the overlap checks (lib/ownership.nix).
  test_clusterRangesFact = let
    clusters = builtins.attrValues alphaFake.clan.networkFacts.clusters;
  in {
    expr =
      map (cluster: {
        inherit (cluster) distro ciliumId podCIDRv4 serviceCIDRv4;
      })
      clusters;
    expected = [
      {
        distro = "rke2";
        ciliumId = 1;
        podCIDRv4 = "10.1.0.0/16";
        serviceCIDRv4 = "10.2.0.0/16";
      }
    ];
  };

  test_fakeTransportContradictingOverridesRejected = {
    expr = !(builtins.tryEval (builtins.deepSeq fakeContradictionEvaled.config true)).success;
    expected = true;
  };

  # N4: a single-node cluster may be limited to some of its machine's
  # modes; a voter of a cluster with other machines may not.
  test_singleNodeClusterRendersOnlyInItsModes = {
    expr = {
      default = modeView modesSingle;
      kubernetes = modeView modesSingle.specialisation.kubernetes.configuration;
    };
    expected = {
      default = {
        mode = "default";
        rke2 = false;
        haproxy = false;
        bpffs = false;
        pkiSync = false;
        generator = true;
        checks = false;
      };
      kubernetes = {
        mode = "kubernetes";
        rke2 = true;
        haproxy = true;
        bpffs = true;
        pkiSync = true;
        generator = true;
        checks = false;
      };
    };
  };
  test_voterMustBeInEveryMode = {
    expr = failedAssertion modesVoter "is an etcd voter of a cluster with other machines and must be active in every mode, but 'modes' leaves out maintenance";
    expected = true;
  };
  # SPEC.md D71: devices are rendered from facts. The CLAT link and the
  # IPv6-only underlay links of every member join the transport's links;
  # names come from netif, whatever each machine calls its link; a VPN
  # link never joins.
  test_d71RenderedDevices = {
    expr = lib.splitString " " d71Devices;
    expected = [
      "fk-alpha-1"
      "fk-alpha-2"
      "fk-beta-1"
      "fk-beta-2"
      "clat0"
      "eno1"
      "wlp2s0"
    ];
  };
  # specs/gateway.md §14.5 point 5: a gateway that is a node gets its
  # uplink (its public IPv4) into devices, and no CLAT.
  test_d71GatewayUplink = {
    expr = {
      uplink = lib.elem "eth0" (lib.splitString " " d71GatewayDevices);
      clat = lib.elem "clat0" (lib.splitString " " d71GatewayDevices);
    };
    expected = {
      uplink = true;
      clat = false;
    };
  };
  # A member's default-route link joins devices whatever its role: its
  # pods leave there, and Cilium masquerades on a devices link only
  # (specs/gateway.md §16.4).
  test_d71DefaultRouteLink = {
    expr = lib.elem "enp7s0" (lib.splitString " " d71GatewayDevices);
    expected = true;
  };
  # specs/gateway.md G25: a router's zone link is never a Cilium
  # device; the one cluster-wide list of names would make it one.
  test_d71RouterZoneLinkRefused = {
    expr = failedAssertion d71Router.config.nixosConfigurations.delta.config "'eth0' is a zone link of the router 'delta' and also a Cilium device";
    expected = true;
  };
  # specs/gateway.md §16.3: an underlay inside Cilium's fixed
  # native-routing range is refused
  # specs/gateway.md §16.3 items 1, 4, 5, 7, 12, 13
  test_g10Hardening = {
    expr = let
      peerConfig = lib.findFirst (o: o.kind == "CiliumBGPPeerConfig") null bundleObjs;
      agents = findObj "DaemonSet" "cilium";
      guard = alphaTransport.systemd.services."rke2-rke2-init-guard";
    in {
      ciliumGracefulRestart = peerConfig.spec.gracefulRestart;
      configHash = builtins.stringLength agents.spec.template.metadata.annotations."clan.lol/cilium-config-hash" > 0;
      rollout = agents.spec.updateStrategy.rollingUpdate.maxUnavailable;
      operators = (findObj "Deployment" "cilium-operator").spec.replicas;
      initGuard = {
        inherit (guard) before;
        inherit (guard) requiredBy;
        onInitOnly = !(betaTransport.systemd.services ? "rke2-rke2-init-guard");
      };
      pkiAsserted = lib.any (unit: (unit.unitConfig.AssertPathExists or null) != null) (lib.attrValues (lib.filterAttrs (name: _: lib.hasInfix "pki" name) alphaTransport.systemd.services));
      tunnel = lib.hasInfix "timeout tunnel  1h" alphaHaproxyConfig;
    };
    expected = {
      ciliumGracefulRestart = {
        enabled = true;
        restartTimeSeconds = 300;
      };
      configHash = true;
      rollout = 1;
      operators = 2;
      initGuard = {
        before = ["rke2-server.service"];
        requiredBy = ["rke2-server.service"];
        onInitOnly = true;
      };
      pkiAsserted = true;
      tunnel = true;
    };
  };
  test_underlayInNativeRoutingRange = {
    expr = failedAssertion d71TenUnderlay.config.nixosConfigurations.alpha.config "10.20.0.5/24 of 'alpha'";
    expected = true;
  };
  test_d71VpnLinkRefused = {
    expr = failedAssertion d71Vpn.config.nixosConfigurations.alpha.config "'tailscale0' is a VPN link";
    expected = true;
  };
  test_d71NoVpnByDefault = {
    expr = lib.any (item: !item.assertion && lib.hasInfix "VPN link" item.message) d71Alpha.assertions;
    expected = false;
  };
  # specs/gateway.md §14.1 point 4: a gateway trusts the members of a
  # kube cluster by default.
  test_clusterMembersTrusted = {
    expr = d71Evaled.config.nixosConfigurations.gamma.config.clanServices.gateway.nat64.allow;
    expected = {
      default = [];
      trusted = [
        "2001:db8:c::c1a7"
        "2001:db8:c::1"
        "2001:db8:c::c1a8"
        "2001:db8:c::2"
      ];
    };
  };

  # --- Round G11 kube hardening -------------------------------------------

  # D76 (specs/design-kube.md §3.2): the node firewall is one matrix of
  # rows (data); each row opens its ports to classes of sources.
  test_firewallMatrixRows = let
    rows = args:
      map (row: row.name) (kube.render.firewallMatrix ({
          kubeapiPort = 6443;
          supervisorPort = 9345;
          supervisor = true;
        }
        // args));
    kubelet = args:
      (lib.findFirst (row: row.name == "kubelet") null (kube.render.firewallMatrix ({
          isServer = false;
          kubeapiPort = 6443;
          supervisorPort = 9345;
          supervisor = true;
        }
        // args))).from;
  in {
    expr = {
      server = rows {isServer = true;};
      agent = rows {isServer = false;};
      kubelet = kubelet {};
      kubeletFromPods = kubelet {kubeletFromPods = true;};
    };
    expected = {
      server = ["api" "supervisor" "kubelet" "cilium-health" "etcd"];
      agent = ["kubelet" "cilium-health"];
      kubelet = ["servers"];
      kubeletFromPods = ["servers" "pods"];
    };
  };

  # The rendered rows on a server and an agent: by source, only on the
  # fabric links and the local pod links; no HAProxy front, no 2381, no
  # trusted Cilium link.
  test_firewallBySource = let
    server = alphaTransport.networking.firewall.extraInputRules;
    agent = gammaTransport.networking.firewall.extraInputRules;
  in {
    expr = {
      api = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2, 10.42.0.3, 10.1.0.0/16 } tcp dport { 6443 } accept" server;
      api6 = lib.hasInfix "ip6 saddr { fd10:42::1, fd10:42::2, fd10:42::3, fd10:1::/56 } tcp dport { 6443 } accept" server;
      supervisor = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2, 10.42.0.3 } tcp dport { 9345 } accept" server;
      kubelet = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2 } tcp dport { 10250 } accept" server;
      health = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2, 10.42.0.3 } tcp dport { 4240 } accept" server;
      etcd = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2 } tcp dport { 2379, 2380 } accept" server;
      noFront = !(lib.hasInfix "7443" server || lib.hasInfix "8443" server || lib.hasInfix "7443" agent || lib.hasInfix "8443" agent);
      no2381 = !(lib.hasInfix "2381" server);
      agentNoApi = !(lib.hasInfix "6443" agent || lib.hasInfix "2379" agent || lib.hasInfix "9345" agent);
      agentKubelet = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2 } tcp dport { 10250 } accept" agent;
      guard = lib.hasInfix ''iifname { "fk-gamma-1", "fk-gamma-2", "lxc*", "cilium*" } ip saddr'' agent;
      noBlanketPodAccept = !(lib.hasInfix ''iifname { "cilium*", "lxc*" } accept'' server);
      trusted = alphaTransport.networking.firewall.trustedInterfaces;
    };
    expected = {
      api = true;
      api6 = true;
      supervisor = true;
      kubelet = true;
      health = true;
      etcd = true;
      noFront = true;
      no2381 = true;
      agentNoApi = true;
      agentKubelet = true;
      guard = true;
      noBlanketPodAccept = true;
      trusted = ["lo"];
    };
  };

  # firewall.kubeletFromPods opens the kubelet to the pod CIDRs.
  test_firewallKubeletFromPods = let
    rules =
      (mkEvaled (lib.recursiveUpdate pairInventory {
        instances.rke2.roles.server.settings.firewall.kubeletFromPods = true;
      })).config.nixosConfigurations.alpha.config.networking.firewall.extraInputRules;
  in {
    expr = lib.hasInfix "ip saddr { 10.0.0.1, 10.0.0.2, 10.1.0.0/16 } tcp dport { 10250 } accept" rules;
    expected = true;
  };

  # L1 (specs/design-kube.md §3.3): on a fabric, a pod or Service
  # address is reached only over the fabric links, the pod links and
  # loopback; any other link is dropped and counted. Every member has
  # fabric links (D76), so every member renders the table.
  test_kubeIngressTable = let
    content = gammaTransport.networking.nftables.tables."kube-rke2".content;
  in {
    expr = {
      hook = lib.hasInfix "type filter hook prerouting priority raw; policy accept;" content;
      inside = lib.hasInfix ''iifname { "fk-gamma-1", "fk-gamma-2", "lo", "cilium*", "lxc*" } accept'' content;
      drop4 = lib.hasInfix ''ip daddr { 10.1.0.0/16, 10.2.0.0/16 } counter drop comment "outside to the cluster's pods and Services"'' content;
      drop6 = lib.hasInfix ''ip6 daddr { fd10:1::/56, fd10:2::/112 } counter drop comment "outside to the cluster's pods and Services"'' content;
      everyMember = alphaPair.networking.nftables.tables ? "kube-rke2";
    };
    expected = {
      hook = true;
      inside = true;
      drop4 = true;
      drop6 = true;
      everyMember = true;
    };
  };

  # D78: the init decider waits for IfState and FRR, asks EVERY other
  # member (the agent gamma too) on its state beacon, and knows its
  # found marker, its rejoin marker and drop-in, and its own join URL.
  # Every member runs the beacon socket on its node addresses, open to
  # the servers.
  test_initDecider = let
    guard = alphaTransport.systemd.services.rke2-rke2-init-guard;
    socket = cfg: cfg.systemd.sockets."rke2-rke2-state" or null;
  in {
    expr = {
      afterFabric = lib.all (u: lib.elem u guard.after) [
        "ifstate.service"
        "frr.service"
      ];
      inherit
        (guard.environment)
        INIT_GUARD_PEERS
        INIT_GUARD_BEACON_PORT
        INIT_GUARD_FOUND
        INIT_GUARD_REJOIN_MARK
        INIT_GUARD_REJOIN_DROPIN
        INIT_GUARD_JOIN_URL
        ;
      onInitOnly = !(betaTransport.systemd.services ? "rke2-rke2-init-guard");
      beacon = map (cfg: (socket cfg).socketConfig.ListenStream) [
        alphaTransport
        gammaTransport
      ];
      beaconRow = lib.hasInfix "ip saddr { 10.42.0.1, 10.42.0.2 } tcp dport { 9443 } accept" gammaTransport.networking.firewall.extraInputRules;
    };
    expected = {
      afterFabric = true;
      INIT_GUARD_PEERS = "10.42.0.2 10.42.0.3";
      INIT_GUARD_BEACON_PORT = "9443";
      INIT_GUARD_FOUND = "/var/lib/rancher/rke2/server/allow-new-cluster-rke2";
      INIT_GUARD_REJOIN_MARK = "/var/lib/rancher/rke2/server/rejoin-rke2";
      INIT_GUARD_REJOIN_DROPIN = "/etc/rancher/rke2/config.yaml.d/90-rejoin-rke2.yaml";
      INIT_GUARD_JOIN_URL = "https://kubeapi-rke2.clan:8443";
      onInitOnly = true;
      beacon = [
        [
          "10.42.0.1:9443"
          "[fd10:42::1]:9443"
        ]
        [
          "10.42.0.3:9443"
          "[fd10:42::3]:9443"
        ]
      ];
      beaconRow = true;
    };
  };

  # K7: two servers are refused; one is fine.
  test_twoServersRefused = {
    expr = {
      two = failedAssertion alphaPair "two servers is refused";
      one = failedAssertion modesSingle "two servers is refused";
    };
    expected = {
      two = true;
      one = false;
    };
  };

  # K11: the instance name is Cilium's cluster-name (at most 32 chars).
  test_longInstanceNameRefused = {
    expr = let
      bad = mkEvaled {
        instances.mesh = mkMesh ["alpha"];
        instances.a-cluster-name-that-is-longer-than-32 = {
          module.name = "rke2";
          module.input = "self";
          roles.server = {
            settings = {
              network.fabric = fakeFabric;
              cilium.id = 1;
            };
            machines.alpha.settings = {
              clusterInit = true;
            };
          };
        };
      };
    in
      failedAssertion bad.config.nixosConfigurations.alpha.config "the instance name is the Cilium cluster name";
    expected = true;
  };

  # DP-K12: no free-form distro config. `configOverrides` and
  # `distroDefaults` do not exist; `kubelet.args` and `apiServer.args`
  # take the flags of lib/kube-cluster/flags.nix and refuse the rest at
  # evaluation.
  test_noFreeFormDistroConfig = let
    with' = settings:
      (mkEvaled (lib.recursiveUpdate pairInventory {instances.rke2.roles.server.settings = settings;})).config.nixosConfigurations.alpha.config.clan.kubeClusters.rke2.renderedDistroConfig;
    refused = settings: !(builtins.tryEval (builtins.deepSeq (with' settings) true)).success;
  in {
    expr = {
      kubelet = (with' {kubelet.args.max-pods = "200";}).kubelet-arg;
      configOverrides = refused {configOverrides.kubelet-arg = ["max-pods=200"];};
      distroDefaults = refused {distroDefaults.enable = true;};
      readOnlyPort = refused {kubelet.args.read-only-port = "10255";};
      cloudProvider = refused {kubelet.args.cloud-provider = "external";};
      admissionOff = refused {apiServer.args.disable-admission-plugins = "ValidatingAdmissionPolicy";};
      featureGates = refused {apiServer.args.feature-gates = "ValidatingAdmissionPolicy=false";};
      auditFlag = refused {apiServer.args.audit-log-maxage = "1";};
    };
    expected = {
      kubelet = ["max-pods=200"];
      configOverrides = true;
      distroDefaults = true;
      readOnlyPort = true;
      cloudProvider = true;
      admissionOff = true;
      featureGates = true;
      auditFlag = true;
    };
  };

  # D78 (owner decision O4): every namespace enforces `baseline` unless
  # labelled; the API server writes a metadata audit log. The service's
  # API server flags come first; the operator's allowlisted flags
  # (`apiServer.args`) are appended.
  test_podSecurityAndAudit = let
    config = alphaPair.clan.kubeClusters.rke2.renderedDistroConfig;
    psa = builtins.fromJSON alphaPair.environment.etc."rancher/rke2/pod-security.yaml".text;
    plugin = (builtins.head psa.plugins).configuration;
    policy = builtins.fromJSON alphaPair.environment.etc."rancher/rke2/audit-policy.yaml".text;
    withArgs = args:
      mkEvaled (
        lib.recursiveUpdate pairInventory {
          instances.rke2.roles.server.settings.apiServer.args = args;
        }
      );
    merge = withArgs {request-timeout = "2m";};
  in {
    expr = {
      args = {
        inherit (config) pod-security-admission-config-file audit-policy-file;
      };
      inherit (plugin) defaults exemptions;
      mode = alphaPair.environment.etc."rancher/rke2/pod-security.yaml".mode;
      auditRules = map (r: r.level) policy.rules;
      merged = merge.config.nixosConfigurations.alpha.config.clan.kubeClusters.rke2.renderedDistroConfig.kube-apiserver-arg;
    };
    expected = {
      args = {
        pod-security-admission-config-file = "/etc/rancher/rke2/pod-security.yaml";
        audit-policy-file = "/etc/rancher/rke2/audit-policy.yaml";
      };
      defaults = {
        enforce = "baseline";
        enforce-version = "latest";
        warn = "restricted";
        warn-version = "latest";
        audit = "restricted";
        audit-version = "latest";
      };
      exemptions = {
        usernames = [];
        runtimeClasses = [];
        namespaces = ["kube-system"];
      };
      mode = "0644";
      auditRules = [
        "None"
        "Metadata"
      ];
      merged = ["request-timeout=2m"];
    };
  };

  # K15: the stats page is read-only on loopback; the health check
  # verifies the kubeapi FQDN.
  test_haproxyStatsLoopbackVerifyhost = {
    expr = {
      loopback = lib.hasInfix "bind 127.0.0.1:8404" alphaHaproxyConfig;
      noUserlist = !(lib.hasInfix "userlist" alphaHaproxyConfig);
      verifyhost = lib.hasInfix "verify required verifyhost kubeapi-rke2.clan" alphaHaproxyConfig;
    };
    expected = {
      loopback = true;
      noUserlist = true;
      verifyhost = true;
    };
  };
}
