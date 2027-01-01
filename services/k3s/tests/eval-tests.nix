{
  lib,
  module,
  clanLib,
  exportInterfaces,
  self,
  ...
}: let
  k3sModule = module;
  kube = import ../../../lib/kube-cluster {inherit lib;};

  machineConfigs =
    lib.genAttrs
    [
      "alpha"
      "beta"
      "gamma"
      "delta"
      "epsilon"
    ]
    (_: {
      nixpkgs.hostPlatform = "x86_64-linux";
    });

  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      directory = ./fixtures;
      # every interface of this repo: D71 reads the members' netif and
      # router exports, the tailnet its clients'
      exportInterfaces = exportInterfaces // import ../../../lib/export-interfaces.nix;
      # Fleet-wide kube-cluster assertions (§6.2) as clan.checks — enforced
      # by clanLib.clan's checkConfig.
      imports = [kube.fleetChecksModule];
      modules = {
        fake-transport = fakeTransportModule;
        fake-ingress = fakeIngressModule;
        k3s = k3sModule;
        modes = ../../modes/default.nix;
        inherit (self.clan.modules) edge floating-ip headscale monitoring netif router routed-fabric;
      };
      machines = machineConfigs;
      inherit inventory;
    };

  # D76: every cluster rides a fabric. `mkMesh` is a fake-transport
  # instance holding the given machines (10.0.0.<n>, fd00::<n>).
  fakeFabric = "mesh";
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
      k3s = {
        module.name = "k3s";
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
      k3s = let
        settings = {
          network.fabric = fakeFabric;
          cilium.id = 1;
        };
      in {
        module.name = "k3s";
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

  # Mode scoping (specs/netif.md N4, U2): a single-node cluster that
  # exists only in the machine's `kubernetes` mode.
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
        k3s = {
          module.name = "k3s";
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
          k3s.roles.server.machines.alpha.settings.modes = ["default"];
        };
      }
    )).config.nixosConfigurations.alpha.config;
  modeView = config: {
    mode = config.clanServices.networking.mode.name;
    k3s = config.services.k3s.enable;
    haproxy = config.services.haproxy.enable;
    bpffs = config.fileSystems ? "/sys/fs/bpf";
    seed = config.systemd.services ? "k3s-k3s-pki-seed";
    # what clan reads from the parent configuration stays in every mode
    generator = config.clan.core.vars.generators ? "kube-pki-k3s";
    checks = failedAssertion config "k3s/k3s";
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
      k3s = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "mesh";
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
            network.fabric = "mesh";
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

  # The rendered bootstrap bundle on the clusterInit node (D40).
  bundleObjs = builtins.fromJSON alphaTransport.clan.kubeClusters.k3s.bundleJson;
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
  alphaRenderedConfig = alphaTransport.clan.kubeClusters.k3s.renderedDistroConfig;

  alphaHaproxyConfig = alphaTransport.services.haproxy.config;
  gammaHaproxyConfig = gammaTransport.services.haproxy.config;

  # A cluster with two clusterInit servers should fail.
  dualInitInventory = lib.recursiveUpdate pairInventory {
    instances.k3s.roles.server.machines.beta.settings.clusterInit = true;
  };
  dualInitEvaled = mkEvaled dualInitInventory;
  alphaDualInit = dualInitEvaled.config.nixosConfigurations.alpha.config;

  # The kube_cluster export of the transport-backed instance (per-member
  # scope; identical content on every member).
  kubeClusterExport =
    (clanLib.getExport {
        serviceName = "k3s";
        instanceName = "k3s";
        roleName = "server";
        machineName = "alpha";
      }
      transportEvaled.config.exports).kube_cluster;

  # D75: a node-bgp pool's owner reaches the export (routed-fabric lets
  # only the owner originate it)
  ownedPoolExport =
    (clanLib.getExport {
        serviceName = "k3s";
        instanceName = "k3s";
        roleName = "server";
        machineName = "alpha";
      }
      (mkEvaled (lib.recursiveUpdate transportInventory {
        instances.k3s.roles.server.settings.pools.owned = {
          blocks = ["192.0.2.128/28"];
          delivery = "node-bgp";
          owner = "beta";
        };
        instances.k3s.roles.agent.settings.pools.owned = {
          blocks = ["192.0.2.128/28"];
          delivery = "node-bgp";
          owner = "beta";
        };
      })).config.exports).kube_cluster.pools.owned;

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

  # D16 within one service: a second k3s instance claims alpha, which the
  # first already runs. The fleet check (clan.checks from the fleet-checks
  # module) throws at clan eval.
  dualClaimEvaled = mkEvaled (
    lib.recursiveUpdate transportInventory {
      instances.k3s-b = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "mesh";
            cilium.id = 2;
          };
          machines.alpha.settings.clusterInit = true;
        };
      };
    }
  );

  # --- D58: a THIRD-PARTY overlay implementing the neutral node_transport
  # schemaVersion 1 seam — k3s must consume it with NO provider branching.
  # The fake transport publishes a NATIVE profile (local-router exchange,
  # per-link MTUs to exercise the
  # minimum-MTU derivation.
  # An `ingress` instance, as its export only (specs/ingress.md §10.1).
  fakeIngressModule = {
    _class = "clan.service";
    manifest = {
      name = "fake-ingress";
      description = "Eval fixture: the export of an ingress instance";
      categories = ["System"];
      readme = "Eval fixture only.";
      exports.out = ["ingress"];
    };
    roles.entry = {
      description = "The fixture's entry machine.";
      interface = {lib, ...}: {
        options = {
          namespace = lib.mkOption {type = lib.types.str;};
          dnsToken = lib.mkOption {
            type = lib.types.bool;
            default = false;
          };
        };
      };
      perInstance = {
        settings,
        instanceName,
        mkExports,
        ...
      }: {
        exports = mkExports {
          ingress = {
            instance = instanceName;
            cluster = "k3s";
            namespaces = [settings.namespace];
            providers.crd = true;
            dnsTokenSecret =
              if settings.dnsToken
              then {
                namespace = "cert-manager";
                name = "dns";
                key = "token";
              }
              else null;
            sites.hostnames = ["*.lab.example.com" "host.example.com"];
            gateway = {
              enable = true;
              inherit (settings) namespace;
              httpPort = 18000;
              listeners = {
                wild = {
                  hostname = "*.example.com";
                  secret = "wild-tls";
                  ownPort = 18443;
                };
                own = {
                  hostname = "own.example.org";
                  tls = "passthrough";
                  ownPort = 18443;
                };
              };
            };
          };
        };
      };
    };
  };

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
          access = lib.mkOption {
            type = lib.types.enum ["member" "client" "admin"];
            default = "member";
            description = "The member's access level, as routed-fabric exports it (DP-F21).";
          };
        };
      };
      perInstance = {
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
            inherit (own) ipv4 ipv6 asn access;
            endpoint = null;
            interfaces = {
              ${builtins.head ifaces} = {
                mtu = own.mtu - 100;
              };
              ${builtins.elemAt ifaces 1} = {
                inherit (own) mtu;
              };
            };
            directRoutingDevice = builtins.head ifaces;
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
      k3s-a = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "fabric";
            cilium.id = 1;
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings.clusterInit = false;
          };
        };
      };
      k3s-b = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "fabric";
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

  fakeBundleObjs = builtins.fromJSON alphaFake.clan.kubeClusters.k3s-a.bundleJson;
  fakeFindObj = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null fakeBundleObjs;
  fakeCiliumConfigData = (fakeFindObj "ConfigMap" "cilium-config").data;
  fakeUsers = (fakeFindObj "ConfigMap" "clustermesh-remote-users").data."users.yaml";
  fakeApiserverDeploy = fakeFindObj "Deployment" "clustermesh-apiserver";
  fakeApiserverSvc = fakeFindObj "Service" "clustermesh-apiserver";
  fakeClustermeshSecret = fakeFindObj "Secret" "cilium-clustermesh";

  # SPEC.md D71: alpha and beta have default-route links of different
  # names; beta also has a tailnet link. gamma and delta are in another
  # cluster.
  d71Inventory = lib.recursiveUpdate fakeInventory {
    instances = {
      links = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines = {
          alpha.settings.links.wan = {
            interface = "eno1";
            zone = "wan";
            dhcp.ipv4 = true;
            static.ipv6 = ["2001:db8:c::1/64"];
            ra = false;
          };
          beta.settings.links = {
            wan = {
              interface = "wlp2s0";
              zone = "wan";
              dhcp.ipv4 = true;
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
            dhcp.ipv4 = true;
            static.ipv6 = ["2001:db8:c::3/64"];
            ra = false;
          };
          # the link of its default route
          delta.settings.links.lan = {
            interface = "enp7s0";
            zone = "lan";
            dhcp.ipv4 = true;
            ra = false;
          };
        };
      };
    };
  };
  d71Evaled = mkEvaled d71Inventory;
  d71Alpha = d71Evaled.config.nixosConfigurations.alpha.config;
  d71Devices = let
    objs = builtins.fromJSON d71Alpha.clan.kubeClusters.k3s-a.bundleJson;
  in
    (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null objs).data.devices;
  # gamma is in cluster k3s-b: its default-route link joins devices
  d71GatewayDevices = let
    objs = builtins.fromJSON d71Evaled.config.nixosConfigurations.gamma.config.clan.kubeClusters.k3s-b.bundleJson;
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
  # R25: the check reads network.nativeRoutingCIDRv4: with the range
  # moved to 100.64.0.0/10, the 10.x underlay is fine and a 100.64.x one
  # is refused
  d71MovedRange = underlay:
    mkEvaled (lib.recursiveUpdate d71Inventory {
      instances.links.roles.default.machines.alpha.settings.links.wan.static.ipv4 = [underlay];
      # one value per mesh group (fleet check)
      instances.k3s-a.roles.server.settings.network.nativeRoutingCIDRv4 = "100.64.0.0/10";
      instances.k3s-b.roles.server.settings.network.nativeRoutingCIDRv4 = "100.64.0.0/10";
    });
  d71Vpn = mkEvaled (lib.recursiveUpdate d71Inventory {
    instances.k3s-a.roles.server.settings.cilium.helmValues.devices = "fk-alpha-1 fk-alpha-2 fk-beta-1 fk-beta-2 eno1 wlp2s0 tailscale0";
  });

  fakeExportOf = instanceName:
    (clanLib.getExport {
        serviceName = "k3s";
        inherit instanceName;
        roleName = "server";
        machineName =
          if instanceName == "k3s-a"
          then "alpha"
          else "gamma";
      }
      fakeEvaled.config.exports).kube_cluster;

  # The same fake fleet with one-directional selective peers: the symmetry
  # fleet check must throw at clan eval.
  fakeAsymmetricEvaled = mkEvaled {
    instances = {
      fabric = fakeInventory.instances.fabric;
      k3s-a = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "fabric";
            cilium.id = 1;
            mesh.peers = ["k3s-b"];
          };
          machines = {
            alpha.settings.clusterInit = true;
            beta.settings.clusterInit = false;
          };
        };
      };
      k3s-b = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "fabric";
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

  # Contradicting admin overrides on the fake transport must eval-fail
  # (D58 post-merge validation).
  fakeContradictionEvaled = mkEvaled {
    instances = {
      fabric = fakeInventory.instances.fabric;
      k3s-a = {
        module.name = "k3s";
        module.input = "self";
        roles.server = {
          settings = {
            network.fabric = "fabric";
            cilium.id = 1;
            cilium.helmValues.routingMode = "tunnel";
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
      tables = ["inet kube-k3s"];
      groups = {
        fabric = ["fk-alpha-1" "fk-alpha-2"];
        # the fake transport has no outside link: nothing to filter
        outside = [];
        pods = ["cilium*" "lxc*"];
      };
      pairs = ["pods-pods" "pods-fabric" "fabric-pods" "pods-outside"];
      filter = {
        admit = {};
        answering = [];
        allow = {};
        # the members, then the pod CIDRs: no outside sender may claim them
        deny = ["10.42.0.1/32" "fd10:42::1/128" "10.42.0.2/32" "fd10:42::2/128" "10.42.0.3/32" "fd10:42::3/128" "10.1.0.0/16" "fd10:1::/56"];
        links = [];
        # DP-K1, DP-F21: the Service CIDRs, judged ahead of Cilium on
        # the fabric links; no `admin` leaf here, so nobody passes
        guard = {
          links = ["fk-alpha-1" "fk-alpha-2"];
          destinations = ["10.2.0.0/16" "fd10:2::/112"];
          sources = [];
        };
      };
      verifier = true;
    };
  };

  test_serviceEnabled = {
    expr = alphaPair.services.k3s.enable;
    expected = true;
  };

  # K-A1: `packages.k3s` is the runtime and the source of the
  # distro's airgap images (one package, so their tags match).
  test_packageOverrideIsRuntime = let
    fakeImages = {
      type = "derivation";
      name = "k3s-images-test";
      outPath = "/nix/store/00000000000000000000000000000001-k3s-images-test";
    };
    fakePackage = {
      type = "derivation";
      name = "k3s-test-1.99.0";
      version = "1.99.0";
      outPath = "/nix/store/00000000000000000000000000000000-k3s-test-1.99.0";
      airgap-images-amd64-tar-zst = fakeImages;
    };
    alpha =
      (mkEvaled (lib.recursiveUpdate pairInventory {
        instances.k3s.roles.server.settings.packages.k3s = fakePackage;
      })).config.nixosConfigurations.alpha.config;
  in {
    expr = {
      runtime = alpha.services.k3s.package.outPath;
      images = (builtins.head alpha.services.k3s.images).outPath;
    };
    expected = {
      runtime = fakePackage.outPath;
      images = fakeImages.outPath;
    };
  };

  test_roleServer = {
    expr = alphaPair.services.k3s.role;
    expected = "server";
  };

  test_roleAgent = {
    expr = gammaTransport.services.k3s.role;
    expected = "agent";
  };

  test_pairNodeIpDualStack = {
    expr = alphaPair.services.k3s.nodeIP;
    expected = "10.0.0.1,fd00::1";
  };

  test_transportNodeIpDualStack = {
    expr = alphaTransport.services.k3s.nodeIP;
    expected = "10.42.0.1,fd10:42::1";
  };

  test_initServerHasEmptyServerAddr = {
    expr = alphaTransport.services.k3s.serverAddr;
    expected = "";
  };

  test_joinServerUsesLocalHaproxy = {
    expr = betaTransport.services.k3s.serverAddr;
    expected = "https://kubeapi-k3s.clan:7443";
  };

  test_agentUsesLocalHaproxy = {
    expr = gammaTransport.services.k3s.serverAddr;
    expected = "https://kubeapi-k3s.clan:7443";
  };

  test_generatorNamesServer = {
    expr = builtins.attrNames alphaPair.clan.core.vars.generators;
    expected = [
      "kube-admin-kubeconfig-k3s"
      "kube-agent-token-k3s"
      "kube-clustermesh-ca-mesh"
      "kube-clustermesh-k3s"
      "kube-haproxy-k3s"
      "kube-hubble-ca-mesh"
      "kube-hubble-k3s"
      "kube-pki-k3s"
      "kube-server-token-k3s"
      "state-version"
    ];
  };

  test_generatorNamesAgentNoPki = {
    # K1: an agent gets the agent token and the haproxy healthcheck
    # material only: never the server token, the mesh material, the PKI
    # or the admin kubeconfig.
    expr = builtins.attrNames gammaTransport.clan.core.vars.generators;
    expected = [
      "kube-agent-token-k3s"
      "kube-haproxy-k3s"
      "state-version"
    ];
  };

  # K1: a joining server gets the server token, but the mesh material
  # stays on the clusterInit server (its secrets oneshot is the reader).
  test_generatorNamesJoiningServer = {
    expr = builtins.attrNames betaTransport.clan.core.vars.generators;
    expected = [
      "kube-admin-kubeconfig-k3s"
      "kube-agent-token-k3s"
      "kube-haproxy-k3s"
      "kube-server-token-k3s"
      "state-version"
    ];
  };

  # D78 (K34): both join tokens carry the CA pin, the PKI's root hash.
  test_tokensCarryCaPin = let
    gen = role: alphaTransport.clan.core.vars.generators."kube-${role}-token-k3s";
    shape = role: word: {
      deps = (gen role).dependencies;
      pinned = lib.hasInfix "$in/kube-pki-k3s/ca-hash" (gen role).script;
      form = lib.hasInfix "K10%s::${word}:%s" (gen role).script;
    };
  in {
    expr = [
      (shape "server" "server")
      (shape "agent" "node")
    ];
    expected = lib.replicate 2 {
      deps = ["kube-pki-k3s"];
      pinned = true;
      form = true;
    };
  };

  # T4 (D78): every server checks its token stamp before it starts and
  # writes it after a good start; an agent has no stamp.
  test_tokenStamp = let
    stamp = cfg: cfg.systemd.services."k3s-k3s-token-stamp" or null;
  in {
    expr = {
      init = (stamp alphaTransport).requiredBy;
      joining = (stamp betaTransport).requiredBy;
      agent = stamp gammaTransport;
      # the token stamp writer and the init decider's started mark
      written = builtins.length alphaTransport.systemd.services."k3s".serviceConfig.ExecStartPost;
    };
    expected = {
      init = ["k3s.service"];
      joining = ["k3s.service"];
      agent = null;
      written = 2;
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

  # D79: a router's fabric zones on the cluster's fabric are allowed
  # sources of a Service front (delta is a router on the same fake
  # fabric as alpha's cluster); the default ranges stay the members and
  # the pods
  test_serviceSourcesFabricOrigin = let
    objsOf = evaled: builtins.fromJSON evaled.config.nixosConfigurations.alpha.config.clan.kubeClusters.k3s-a.bundleJson;
    allowedOf = evaled: let
      vap = lib.findFirst (o: o.kind == "ValidatingAdmissionPolicy" && o.metadata.name == "clan-service-sources") null (objsOf evaled);
    in
      (lib.findFirst (v: v.name == "allowed") null vap.spec.variables).expression;
    defaultOf = evaled: let
      map' = lib.findFirst (o: o.kind == "MutatingAdmissionPolicy" && o.metadata.name == "clan-service-sources") null (objsOf evaled);
    in
      (builtins.head map'.spec.mutations).jsonPatch.expression;
    fabricZone = mkEvaled (lib.recursiveUpdate d71Inventory {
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
            zones.inner.fabric = true;
          };
        };
      };
    });
    leaf = last: access: {
      settings = {
        ipv4 = "10.42.0.${toString last}";
        ipv6 = "fd10:42::${toString last}";
        mtu = 1400;
        asn = 4200000000 + last;
        inherit access;
      };
    };
    withLeaves = mkEvaled (lib.recursiveUpdate d71Inventory {
      instances.fabric.roles.node.machines = {
        laptop = leaf 21 "client";
        ops = leaf 22 "admin";
        guest = leaf 23 "member";
      };
    });
  in {
    expr = {
      origin = lib.hasInfix "'192.168.50.0/24'" (allowedOf fabricZone);
      plainZone = lib.hasInfix "'192.168.50.0/24'" (allowedOf d71Router);
      notDefault = lib.hasInfix "'192.168.50.0/24'" (defaultOf fabricZone);
      # DP-K13: the defaults are the pod CIDRs, no member by name
      defaults = defaultOf fabricZone;
      # DP-F21: a `client` and an `admin` leaf of the fabric may be named
      # by a Service; a `member` leaf never
      leaves = map (address: lib.hasInfix "'${address}/32'" (allowedOf withLeaves)) ["10.42.0.21" "10.42.0.22" "10.42.0.23"];
      leafNotDefault = lib.hasInfix "10.42.0.21" (defaultOf withLeaves);
    };
    expected = {
      origin = true;
      plainZone = false;
      notDefault = false;
      defaults = "[JSONPatch{op: 'add', path: '/spec/loadBalancerSourceRanges', value: ['10.1.0.0/16', 'fd10:1::/56']}]";
      # client, admin, member
      leaves = [true true false];
      leafNotDefault = false;
    };
  };

  # DP-K1, DP-F21 (owner 2026-12-05, "admin reaches all"): the pod
  # guard admits the `admin` leaves of the fabric by exact address, and
  # the destination guard ahead of Cilium lets only them reach the
  # Service CIDRs, on the fabric links and the outside links. A
  # `client` and a `member` leaf stay refused.
  test_adminReachesAll = let
    leaf = last: access: {
      settings = {
        ipv4 = "10.42.0.${toString last}";
        ipv6 = "fd10:42::${toString last}";
        mtu = 1400;
        asn = 4200000000 + last;
        inherit access;
      };
    };
    evaled = mkEvaled (lib.recursiveUpdate d71Inventory {
      instances.fabric.roles.node.machines = {
        laptop = leaf 21 "client";
        ops = leaf 22 "admin";
        guest = leaf 23 "member";
      };
    });
    alpha = evaled.config.nixosConfigurations.alpha.config;
    objs = builtins.fromJSON alpha.clan.kubeClusters.k3s-a.bundleJson;
    policy = lib.findFirst (o: o.kind == "CiliumClusterwideNetworkPolicy" && o.metadata.name == "clan-outside-to-pods") null objs;
    inherit (alpha.clanServices.guards.rendered.filter) guard;
  in {
    expr = {
      except = map (set: set.except) (builtins.head policy.spec.ingressDeny).fromCIDRSet;
      inherit (guard) destinations sources;
      # inside links only: the outside links carry the source deny
      fabricLinks = guard.links != [] && lib.all (link: !(lib.elem link alpha.clanServices.guards.sourceFilter.links)) guard.links;
      unit = alpha.systemd.services ? clan-source-filter;
    };
    expected = {
      except = [["10.42.0.22/32"] ["fd10:42::22/128"]];
      destinations = ["10.2.0.0/16" "fd10:2::/112"];
      sources = ["10.42.0.22/32" "fd10:42::22/128"];
      fabricLinks = true;
      unit = true;
    };
  };

  # Per-machine taints, registry mirrors with a password that never
  # enters the store, and the datapath check on every node (DP-F19).
  test_nodeTaintsRegistriesDatapath = let
    evaled = mkEvaled (lib.recursiveUpdate pairInventory {
      instances.k3s.roles.server = {
        settings.registries = {
          mirrors."docker.io".endpoints = ["https://mirror.example.org"];
          configs."mirror.example.org".auth = {
            username = "pull";
            passwordFile = "/run/keys/registry";
          };
        };
        machines.alpha.settings.nodeTaints = [
          {
            key = "CriticalAddonsOnly";
            value = "true";
            effect = "NoExecute";
          }
          {
            key = "example.org/border";
            effect = "NoSchedule";
          }
        ];
      };
    });
    alpha = evaled.config.nixosConfigurations.alpha.config;
    registries = alpha.systemd.services.k3s-k3s-registries;
    template = builtins.head (builtins.filter (t: lib.hasSuffix "-registries.json" (toString t)) registries.restartTriggers);
    refused = taint:
      !(builtins.tryEval (builtins.deepSeq
        (mkEvaled (lib.recursiveUpdate pairInventory {
          instances.k3s.roles.server.machines.alpha.settings.nodeTaints = [taint];
        })).config.nixosConfigurations.alpha.config.clan.kubeClusters.k3s.renderedDistroConfig
        true)).success;
  in {
    expr = {
      taints = alpha.clan.kubeClusters.k3s.renderedDistroConfig.node-taint;
      cloudTaint = refused {
        key = "node.cloudprovider.kubernetes.io/uninitialized";
        effect = "NoSchedule";
      };
      readsPassword = lib.hasInfix "/run/keys/registry" registries.script;
      beforeDistro = registries.before;
      distroRestarts = lib.elem template alpha.systemd.services.k3s.restartTriggers;
      noTaintsOnBeta = !(evaled.config.nixosConfigurations.beta.config.clan.kubeClusters.k3s.renderedDistroConfig ? node-taint);
      datapathTimer = alpha.systemd.timers.k3s-k3s-datapath-check.timerConfig.OnUnitActiveSec;
      datapathNotBoot = !(alpha.systemd.services.k3s-k3s-datapath-check ? wantedBy) || alpha.systemd.services.k3s-k3s-datapath-check.wantedBy == [];
    };
    expected = {
      taints = ["CriticalAddonsOnly=true:NoExecute" "example.org/border:NoSchedule"];
      cloudTaint = true;
      readsPassword = true;
      beforeDistro = ["k3s.service"];
      distroRestarts = true;
      noTaintsOnBeta = true;
      datapathTimer = "5min";
      datapathNotBoot = true;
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
      host = "kubeapi-k3s.clan";
      port = "7443";
    };
  };

  test_ciliumValuesClusterCidrs = {
    expr = let
      pool = findObj "CiliumPodIPPool" "default";
    in {
      v4 = pool.spec.ipv4.cidrs;
      v6 = pool.spec.ipv6.cidrs;
    };
    expected = {
      v4 = ["10.1.0.0/16"];
      v6 = ["fd10:1::/56"];
    };
  };

  # The bootstrap bundle replaces the distro manifests dir and charts
  # (D40): bundle at the clan-owned etc path, SSA oneshot on the
  # clusterInit node, and NO distro manifests/charts wiring.
  # KUBE GUARDS (item 3, DP-K10, DP-K11): the guards keeper runs on
  # every server, the writer included, and proves each admission policy
  # by a refused dry-run.
  test_guardsKeeperWiring = let
    keeper = node: node.systemd.services.k3s-k3s-guards or null;
  in {
    expr = {
      onServers = map (node: keeper node != null) [alphaTransport betaTransport gammaTransport];
      inherit ((keeper betaTransport)) after;
      refusals = map (r: r.policy) (keeper betaTransport).serviceConfig.ExecStart.passthru.refusals;
    };
    expected = {
      onServers = [true true false];
      after = ["k3s.service"];
      refusals = ["clan-service-sources" "clan-service-sources" "clan-cilium-annotations" "clan-host-ports-pods"];
    };
  };

  test_bootstrapBundleWiring = {
    expr = {
      bundleEtc = alphaTransport.environment.etc ? "clan-bootstrap/k3s/bundle.yaml";
      applyUnit = alphaTransport.systemd.services ? k3s-k3s-bootstrap-apply;
      oneshotRetries = let
        u = alphaTransport.systemd.services.k3s-k3s-bootstrap-apply;
      in
        u.serviceConfig.Type
        == "oneshot"
        && u.serviceConfig.Restart == "on-failure"
        # D40 (G11): bounded retries; a changed deployed bundle re-runs it
        && u.unitConfig.StartLimitBurst == 12
        && u.restartTriggers == [alphaTransport.environment.etc."clan-bootstrap/k3s/bundle.yaml".source]
        # R6-2: after this node's images are imported and tagged
        && u.after == ["k3s.service" "kube-cluster-k3s-image-digest-aliases.service"];
      noManifests = alphaTransport.services.k3s.manifests == {};
      noCharts = alphaTransport.services.k3s.charts == {};
      agentNoBundle = !(gammaTransport.environment.etc ? "clan-bootstrap/k3s/bundle.yaml");
      agentNoUnit = !(gammaTransport.systemd.services ? k3s-k3s-bootstrap-apply);
      # D40 (item 3): the clusterInit server is the one writer; every
      # server keeps and proves the guards on a timer from the
      # cluster's copy; every node holds the guard policies as files
      onlyInitWrites = !(betaTransport.systemd.services ? k3s-k3s-bootstrap-apply) && !(betaTransport.environment.etc ? "clan-bootstrap/k3s/bundle.yaml");
      guardsTimer = map (node: node.systemd.timers ? k3s-k3s-guards) [alphaTransport betaTransport gammaTransport];
      policyFiles = map (node: {
        unit = node.systemd.services ? k3s-k3s-static-policies;
        directory = lib.elem "d /var/lib/clan-cnp 0755 root root -" node.systemd.tmpfiles.rules;
      }) [alphaTransport betaTransport gammaTransport];
    };
    expected = {
      bundleEtc = true;
      applyUnit = true;
      oneshotRetries = true;
      noManifests = true;
      noCharts = true;
      agentNoBundle = true;
      agentNoUnit = true;
      onlyInitWrites = true;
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
  # resolution.
  test_imageDigestAliasWiring = {
    expr = let
      unit = alphaTransport.systemd.services.kube-cluster-k3s-image-digest-aliases or null;
      aliases =
        if unit == null
        then [{alias = "";}]
        else unit.serviceConfig.ExecStart.passthru.aliases;
    in {
      serverHasUnit = unit != null;
      agentHasUnit = gammaTransport.systemd.services ? kube-cluster-k3s-image-digest-aliases;
      # 7 Cilium images (agent, Envoy, operator, clustermesh-apiserver,
      # Hubble Relay, UI and UI backend) + 1 clan CoreDNS, every alias in
      # name@digest form
      aliasesPinnedDigests =
        builtins.length aliases == 8 && lib.all (a: lib.hasInfix "@sha256:" a.alias) aliases;
      afterRuntime = unit == null || unit.after == ["k3s.service"];
    };
    expected = {
      serverHasUnit = true;
      agentHasUnit = true;
      aliasesPinnedDigests = true;
      afterRuntime = true;
    };
  };

  # R23 (owner 2026-12-08): Cilium and the guards are always Nix-owned.
  # The clusterInit server alone holds the bundle, its apply unit and the
  # repair timer (drift repair, the writer Lease); every server keeps the
  # guards; no `bootstrap` option exists. R8: every server writes the
  # started mark, so another server can be made clusterInit.
  test_writerAndRepair = {
    expr = let
      alpha = pairEvaled.config.nixosConfigurations.alpha.config;
      beta = pairEvaled.config.nixosConfigurations.beta.config;
      startedOn = node: lib.any (step: lib.hasInfix "-started" (toString step)) (node.systemd.services.k3s.serviceConfig.ExecStartPost or []);
    in {
      writerApply = alpha.systemd.services ? k3s-k3s-bootstrap-apply;
      writerRepair = (alpha.systemd.timers ? k3s-k3s-bootstrap-repair) && (alpha.systemd.services ? k3s-k3s-bootstrap-repair);
      releasesLease = alpha.systemd.services.k3s-k3s-bootstrap-apply.serviceConfig ? ExecStop;
      otherNoWriter = !(beta.systemd.services ? k3s-k3s-bootstrap-apply) && !(beta.systemd.timers ? k3s-k3s-bootstrap-repair);
      keeperEverywhere = (alpha.systemd.timers ? k3s-k3s-guards) && (beta.systemd.timers ? k3s-k3s-guards);
      startedMarkEverywhere = startedOn alpha && startedOn beta;
      noOption =
        (builtins.tryEval (builtins.deepSeq
            (mkEvaled (
              lib.recursiveUpdate pairInventory {
                instances.k3s.roles.server.settings.bootstrap.apply = false;
              }
            ))
        .config
        .nixosConfigurations
        .alpha
        .config
        .system
        .build
        .toplevel
        .drvPath
            true))
      .success;
    };
    expected = {
      writerApply = true;
      writerRepair = true;
      releasesLease = true;
      otherNoWriter = true;
      keeperEverywhere = true;
      startedMarkEverywhere = true;
      noOption = false;
    };
  };

  # DP-K18, probe Z: the node is named like the machine; every node
  # carries the kubelet's graceful shutdown and cordons itself before a
  # planned shutdown (an agent with its kubelet's credential); a server
  # also drains.
  test_drainAndNodeName = {
    expr = {
      nodeName = map (node: node.clan.kubeClusters.k3s.renderedDistroConfig.node-name) [alphaTransport gammaTransport];
      shutdown = map (node: lib.any (lib.hasInfix "f+ /var/lib/rancher/k3s/agent/etc/kubelet.conf.d/90-clan-shutdown.conf") node.systemd.tmpfiles.rules) [alphaTransport gammaTransport];
      # D282: a server never drops its kubelet's certificate
      rejoin = map (node: lib.any (lib.hasInfix "-rejoin") (lib.toList (node.systemd.services.k3s.serviceConfig.ExecStartPre or []))) [alphaTransport gammaTransport];
      drain = map (node: node.systemd.services ? k3s-k3s-drain-watch && node.systemd.services ? k3s-k3s-drain) [alphaTransport gammaTransport];
      inhibit = alphaTransport.services.logind.settings.Login.InhibitDelayMaxSec;
    };
    expected = {
      nodeName = ["alpha" "gamma"];
      rejoin = [false true];
      shutdown = [true true];
      # alpha is a server, gamma an agent: both cordon themselves
      drain = [true true];
      inhibit = 150;
    };
  };

  # DP-K15 (owner P7): the distro runs only what the contract names.
  # Every packaged add-on is disabled, and no key is rendered that the
  # distro does not know.
  test_distroRunsNoPackagedAddon = {
    expr = {
      helm = alphaRenderedConfig.disable-helm-controller or false;
      cloud = alphaRenderedConfig.disable-cloud-controller or false;
      # a k3s server does not know `disable-apiserver-lb`; an agent does
      serverLb = alphaRenderedConfig ? disable-apiserver-lb;
      agentLb = gammaTransport.clan.kubeClusters.k3s.renderedDistroConfig.disable-apiserver-lb or false;
      addons = alphaRenderedConfig.disable;
    };
    expected = {
      helm = true;
      cloud = true;
      serverLb = false;
      agentLb = true;
      addons = [
        "servicelb"
        "coredns"
        "traefik"
        "local-storage"
        "metrics-server"
        "gateway-api-crd"
        "runtimes"
      ];
    };
  };

  test_ciliumNodeIpamDefault = {
    expr = {
      nodeIpam = ciliumConfigData."enable-node-ipam" or "false";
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
    # cilium.id = 1 -> kubeapi LB 7443 and stats 8404, with no supervisor LB.
    expr = {
      # D76: the fronts bind loopback only
      kubeapi = lib.hasInfix "bind 127.0.0.1:7443" alphaHaproxyConfig;
      kubeapi6 = lib.hasInfix "bind [::1]:7443" alphaHaproxyConfig;
      notOnNodeAddress = !(lib.hasInfix "bind 10.42.0.1" alphaHaproxyConfig) && !(lib.hasInfix "bind [fd10:42::1]" alphaHaproxyConfig);
      supervisorDisabled = !(lib.hasInfix "k3s_supervisor" alphaHaproxyConfig);
      # K15: the stats page is on loopback
      stats = lib.hasInfix "bind 127.0.0.1:8404" alphaHaproxyConfig;
    };
    expected = {
      kubeapi = true;
      kubeapi6 = true;
      notOnNodeAddress = true;
      supervisorDisabled = true;
      stats = true;
    };
  };

  test_haproxyBackendsAllServers = {
    # alpha (server) lists itself plain and beta as backup, both families,
    # targeting the real apiserver port 6443.
    expr = {
      # every connection leaves with this node's address (D76)
      selfPlain = lib.hasInfix "server alpha-4 10.42.0.1:6443 source 10.42.0.1\n" alphaHaproxyConfig;
      peerBackup = lib.hasInfix "server beta-4 10.42.0.2:6443 source 10.42.0.1 backup" alphaHaproxyConfig;
      peerBackup6 = lib.hasInfix "server beta-6 [fd10:42::2]:6443 source [fd10:42::1] backup" alphaHaproxyConfig;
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
      alpha = "127.0.0.1 kubeapi-k3s.clan\n::1 kubeapi-k3s.clan\n";
      gamma = "127.0.0.1 kubeapi-k3s.clan\n::1 kubeapi-k3s.clan\n";
      haproxyAfterIfstate = true;
    };
  };

  test_pkiSeedInitOnly = {
    expr = {
      initHas = alphaTransport.systemd.services ? k3s-k3s-pki-seed;
      joiningServerHas = betaTransport.systemd.services ? k3s-k3s-pki-seed;
      agentHas = gammaTransport.systemd.services ? k3s-k3s-pki-seed;
      initPathWatcher = alphaTransport.systemd.paths ? k3s-k3s-pki-seed;
      joiningServerGenerator = betaTransport.clan.core.vars.generators ? kube-pki-k3s;
    };
    expected = {
      initHas = true;
      joiningServerHas = false;
      agentHas = false;
      initPathWatcher = false;
      joiningServerGenerator = false;
    };
  };

  test_haproxyHealthcheckTls = {
    expr = {
      checkSsl = lib.hasInfix "default-server check check-ssl verify required" alphaHaproxyConfig;
      sni = lib.hasInfix "sni str(kubeapi-k3s.clan)" alphaHaproxyConfig;
      readyz = lib.hasInfix "option httpchk GET /readyz" alphaHaproxyConfig;
    };
    expected = {
      checkSsl = true;
      sni = true;
      readyz = true;
    };
  };

  test_ciliumFirewallForwarding = {
    expr = {
      nftables = alphaTransport.networking.nftables.enable;
      reversePathTransport = lib.hasInfix ''iifname "fk-alpha-1" accept'' alphaTransport.networking.firewall.extraReversePathFilterRules;
      # DP-K27: only a proxy-marked packet on a transparent socket
      reversePathProxy = lib.hasInfix "meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept" alphaTransport.networking.firewall.extraReversePathFilterRules;
      inputProxy = lib.hasInfix "meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept" alphaTransport.networking.firewall.extraInputRules;
      fromPods = lib.hasInfix ''iifname { "cilium*", "lxc*" } accept'' alphaTransport.networking.firewall.extraForwardRules;
      toPods = lib.hasInfix ''oifname { "cilium*", "lxc*" } accept'' alphaTransport.networking.firewall.extraForwardRules;
    };
    expected = {
      nftables = true;
      reversePathTransport = true;
      reversePathProxy = true;
      inputProxy = true;
      fromPods = true;
      toPods = true;
    };
  };

  test_twoClusterInitAssertion = {
    expr = failedAssertion alphaDualInit "exactly one server must set clusterInit";
    expected = true;
  };

  # D76, D162: a transport is required (manual addresses are gone), and a
  # member outside the fabric instance is named by an assertion.
  test_fabricRequired = {
    # a cluster names a fabric or a site (specs/site.md §7): with
    # neither, an assertion says so
    expr =
      failedAssertion
      (mkEvaled {
        instances = {
          mesh = mkMesh ["alpha"];
          k3s = {
            module.name = "k3s";
            module.input = "self";
            roles.server.machines.alpha.settings.clusterInit = true;
          };
        };
      }).config.nixosConfigurations.alpha.config "a cluster names a site, a fabric or a tailnet, exactly one";
    expected = true;
  };

  # D166: only a cluster on a site names its mesh group; on a fabric the
  # group is the fabric (D54)
  test_meshGroupOnFabricRefused = {
    expr =
      failedAssertion
      (mkEvaled {
        instances = {
          mesh = mkMesh ["alpha"];
          k3s = {
            module.name = "k3s";
            module.input = "self";
            roles.server = {
              settings = {
                network.fabric = "mesh";
                mesh.group = "lab";
              };
              machines.alpha.settings.clusterInit = true;
            };
          };
        };
      }).config.nixosConfigurations.alpha.config "is set on a cluster of a fabric";
    expected = true;
  };

  # K-A7: addresses and the domain are typed; a prefix length in a
  # CIDR's place or a domain with a space fails at evaluation.
  test_typedOptions = let
    evalWith = settings:
      (builtins.tryEval (
        builtins.toJSON
        (mkEvaled (lib.recursiveUpdate pairInventory {
          instances.k3s.roles.server.settings = settings;
        })).config.nixosConfigurations.alpha.config.clan.kubeClusters.k3s.renderedDistroConfig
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
        ;
      inherit (kubeClusterExport) network;
      meshPeers = kubeClusterExport.mesh.peers;
      meshExposure = kubeClusterExport.mesh.exposure;
      memberNames = builtins.attrNames kubeClusterExport.members;
      alphaMember = kubeClusterExport.members.alpha;
      poolNames = builtins.attrNames kubeClusterExport.pools;
      fabricPool = removeAttrs kubeClusterExport.pools.k3s-fabric ["blocks"];
    };
    expected = {
      schemaVersion = 1;
      name = "k3s";
      ciliumId = 1;
      meshPeers = null;
      # D60, D83: the internal LoadBalancer on the fabric VIP (offset 79).
      meshExposure = {
        vip4 = "172.16.1.79";
      };
      network = {
        podCIDRv4 = "10.1.0.0/16";
        podCIDRv6 = "fd10:1::/56";
        # the published pod block (routed-fabric R11)
        podMaskSizeV4 = 24;
        podMaskSizeV6 = 64;
        serviceCIDRv4 = "10.2.0.0/16";
        serviceCIDRv6 = "fd10:2::/112";
        fabric = "mesh";
        # null on a fabric (specs/site.md)
        site = null;
        # D49: the native-routing CIDRs, equal on one fabric
        nativeRoutingCIDRv4 = "10.0.0.0/8";
        nativeRoutingCIDRv6 = "fd10::/16";
      };
      memberNames = [
        "alpha"
        "beta"
        "gamma"
      ];
      alphaMember = {
        ipv4 = "10.42.0.1";
        server = true;
      };
      # DP-K21: no pool of node addresses; the fabric pool only
      poolNames = ["k3s-fabric"];
      fabricPool = {
        owner = null;
        public = false;
        delivery = "shared-bgp";
      };
    };
  };

  test_nodeBgpOwnerExported = {
    expr = {inherit (ownedPoolExport) owner delivery;};
    expected = {
      owner = "beta";
      delivery = "node-bgp";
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
    expr = alphaTransport.services.k3s.nodeLabel;
    expected = [
      "cluster=k3s"
      "machine=alpha"
      "role=server"
      "topology.kubernetes.io/region=k3s"
      "topology.kubernetes.io/zone=k3s"
    ];
  };

  test_topologyLabelsPerMachineOverride = {
    expr = builtins.filter (lib.hasPrefix "topology.kubernetes.io/") betaTransport.services.k3s.nodeLabel;
    expected = [
      "topology.kubernetes.io/region=k3s"
      "topology.kubernetes.io/zone=dc2"
    ];
  };

  # --- every member needs a fabric export (D76) ---------------------------------

  test_postureMissingMemberRejected = {
    expr = failedAssertion postureEvaled.config.nixosConfigurations.alpha.config "no node_transport export from network.fabric";
    expected = true;
  };

  # --- D16: one cluster per node (within the same distro service) ------------

  test_nodeInTwoClustersSameServiceThrows = {
    expr = !(builtins.tryEval (builtins.deepSeq dualClaimEvaled.config true)).success;
    expected = true;
  };

  # --- phase 5: BGP / fabric / BIRD (D9/D10/D19/D22) ---------------------------

  # The native third-party transport renders the BGP v2 resource set.
  test_bgpResourcesInBundle = {
    expr = let
      find = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null fakeBundleObjs;
      ccAlpha = find "CiliumBGPClusterConfig" "k3s-a-alpha";
      ccBeta = find "CiliumBGPClusterConfig" "k3s-a-beta";
      ccGamma = find "CiliumBGPClusterConfig" "k3s-a-gamma";
      pc = find "CiliumBGPPeerConfig" "k3s-a-alpha-frr";
      adv = find "CiliumBGPAdvertisement" "k3s-a-alpha-service-vips";
      podAdv = find "CiliumBGPAdvertisement" "k3s-a-alpha-pod-pools";
      instance = builtins.head ccAlpha.spec.bgpInstances;
      fabricPool = find "CiliumLoadBalancerIPPool" "k3s-a-fabric";
    in {
      perNode = ccAlpha != null && ccBeta != null && ccGamma == null;
      selector = ccAlpha.spec.nodeSelector.matchLabels."kubernetes.io/hostname";
      asns = {
        local = instance.localASN;
        peer = (builtins.head instance.peers).peerASN;
      };
      dialOut = (builtins.head instance.peers).peerAddress;
      noListener = !(instance ? localPort);
      podAdvType = (builtins.head podAdv.spec.advertisements).advertisementType;
      podAdvSelector = (builtins.head podAdv.spec.advertisements).selector.matchLabels;
      timers = pc.spec.timers;
      advPools = (builtins.head adv.spec.advertisements).selector.matchExpressions;
      fabricBlocks = fabricPool.spec.blocks;
      # D13 default off for ClusterIPs; pod-pool advertisement is
      # always on (native routing, D49).
      noClusterIpAdvert = find "CiliumBGPAdvertisement" "k3s-a-alpha-cluster-ips" == null;
    };
    expected = {
      perNode = true;
      selector = "alpha";
      asns = {
        local = 4255026608;
        peer = 4258224172;
      };
      dialOut = "::1";
      noListener = true;
      podAdvType = "CiliumPodIPPool";
      podAdvSelector."clan.lol/cluster" = "k3s-a";
      timers = {
        holdTimeSeconds = 9;
        keepAliveTimeSeconds = 3;
        connectRetryTimeSeconds = 5;
      };
      advPools = [
        {
          key = "clan.lol/pool";
          operator = "In";
          values = ["k3s-a-fabric"];
        }
      ];
      fabricBlocks = [
        {cidr = "172.16.1.0/24";}
        {cidr = "fd11:1::/120";}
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
    expr = !(alphaTransport.systemd.services ? kube-cluster-k3s-bgp-link);
    expected = true;
  };

  # D9 (round 22 PR review): a routed-fabric node ASN equal to the cluster's
  # Cilium ASN would make the Cilium→FRR `::1` session accidental iBGP. The
  # default fake fleet's allocations are disjoint and no host pin is set.
  test_bgpAsnCollisionSilentByDefault = {
    expr = {
      collision = failedAssertion alphaFake "accidental iBGP";
    };
    expected = {
      collision = false;
    };
  };

  # A Cilium/host collision offers only remedies that change one side of the
  # real FRR session: a different Cilium ASN or a regenerated fabric ASN.
  test_bgpAsnCollisionCiliumPinRejected = {
    expr = let
      bad = mkEvaled (
        lib.recursiveUpdate fakeInventory {
          instances.k3s-a.roles.server.settings.bgp.ciliumASN = 4258224173;
        }
      );
      badAlpha = bad.config.nixosConfigurations.alpha.config;
    in {
      fired = failedAssertion badAlpha "accidental iBGP";
      namesCluster = failedAssertion badAlpha "kube-cluster/k3s-a";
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

  # D19 revised: the Cilium side dials the node-local FRR at `::1` in ONE
  # dual-AF session (no localPort) — the rendered bundle carries no
  # Cilium-to-Cilium peering and no per-cluster listener port.
  test_localFrrSessionShape = {
    expr = let
      find = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null fakeBundleObjs;
      instance = builtins.head (find "CiliumBGPClusterConfig" "k3s-a-alpha").spec.bgpInstances;
      peer = builtins.head instance.peers;
      pc = find "CiliumBGPPeerConfig" "k3s-a-alpha-frr";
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
      peerRef = "k3s-a-alpha-frr";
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
      inherit (kubeClusterExport.bgp) ciliumAsn;
      noClusterIpFact = !(kubeClusterExport.bgp ? advertiseClusterIPs);
      inherit (kubeClusterExport) fabric;
      fabricPoolAbsent = !(kubeClusterExport.pools ? k3s-fabric);
    };
    expected = {
      ciliumAsn = 4240343820;
      noClusterIpFact = true;
      fabric = {
        ipv4Block = "172.16.1.0/24";
        ipv6Block = "fd11:1::/120";
      };
      fabricPoolAbsent = false;
    };
  };

  # --- D58: generic node_transport consumption (third-party overlay) -------

  test_fakeTransportNodeAddresses = {
    # k3s takes its node addresses from the fake provider's node_transport
    # export — no provider-name branching anywhere.
    expr = alphaFake.services.k3s.nodeIP;
    expected = "192.168.77.1,fd77::1";
  };

  test_fakeTransportDerivedProfile = {
    expr = {
      routing = fakeCiliumConfigData."routing-mode";
      autoDirect = fakeCiliumConfigData."auto-direct-node-routes";
      directDevice = fakeCiliumConfigData."direct-routing-device";
      devices = fakeCiliumConfigData."devices";
      # The minimum interface MTU wins (1400 < 1500).
      mtu = fakeCiliumConfigData."mtu";
      # Cluster-wide: the smallest member MTU (beta's 1400 underlay).
    };
    expected = {
      routing = "native";
      autoDirect = "false";
      directDevice = "fk-alpha-1";
      # Devices cover EVERY member's datapath interfaces (one cilium-config
      # serves all nodes); the MTU is the cluster-wide minimum (beta's
      # 1400-underlay link is 1300), minus 16 (DP-F16).
      devices = "fk-alpha-1 fk-alpha-2 fk-beta-1 fk-beta-2";
      mtu = "1284";
    };
  };

  test_fakeTransportExportFacts = {
    expr = {
      aFabric = (fakeExportOf "k3s-a").network.fabric;
      aExposure = (fakeExportOf "k3s-a").mesh.exposure;
      bExposure = (fakeExportOf "k3s-b").mesh.exposure;
    };
    expected = {
      aFabric = "fabric";
      aExposure.vip4 = "172.16.1.79";
      bExposure.vip4 = "172.16.2.79";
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
      peersEndpoints = fakeClustermeshSecret.data."k3s-b" or null;
      peersStringData = fakeClustermeshSecret ? stringData;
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
      users = "users:\n- name: remote-k3s-b\n  role: remote\n";
      peersKeyPresent = true;
      # base64 of "endpoints:\n- https://172.16.2.79:2379\n…" (coreutils base64)
      peersEndpoints = "ZW5kcG9pbnRzOgotIGh0dHBzOi8vMTcyLjE2LjIuNzk6MjM3OQp0cnVzdGVkLWNhLWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQtY2EuY3J0CmtleS1maWxlOiAvdmFyL2xpYi9jaWxpdW0vY2x1c3Rlcm1lc2gvY29tbW9uLWV0Y2QtY2xpZW50LmtleQpjZXJ0LWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQuY3J0";
      peersStringData = false;
    };
  };

  # The reverse direction: cluster b's bundle points at a's VIP.
  test_clustermeshReverseBundleRendering = {
    expr = let
      objs = builtins.fromJSON gammaFake.clan.kubeClusters.k3s-b.bundleJson;
      secret = lib.findFirst (o: o.kind == "Secret" && o.metadata.name == "cilium-clustermesh") null objs;
      users =
        (lib.findFirst (
            o: o.kind == "ConfigMap" && o.metadata.name == "clustermesh-remote-users"
          )
          null
          objs).data."users.yaml";
    in {
      endpoints = secret.data."k3s-a" or null;
      inherit users;
    };
    expected = {
      endpoints = "ZW5kcG9pbnRzOgotIGh0dHBzOi8vMTcyLjE2LjEuNzk6MjM3OQp0cnVzdGVkLWNhLWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQtY2EuY3J0CmtleS1maWxlOiAvdmFyL2xpYi9jaWxpdW0vY2x1c3Rlcm1lc2gvY29tbW9uLWV0Y2QtY2xpZW50LmtleQpjZXJ0LWZpbGU6IC92YXIvbGliL2NpbGl1bS9jbHVzdGVybWVzaC9jb21tb24tZXRjZC1jbGllbnQuY3J0";
      users = "users:\n- name: remote-k3s-a\n  role: remote\n";
    };
  };

  # The apiserver TLS secrets oneshot consumes the clan vars material on
  # the clusterInit node (both clusters' groups share one CA generator).
  test_clustermeshSecretsUnit = {
    expr = {
      initHasUnit = alphaFake.systemd.services ? k3s-k3s-a-clustermesh-secrets;
      afterBootstrap =
        alphaFake.systemd.services.k3s-k3s-a-clustermesh-secrets.after
        == [
          "k3s.service"
          "k3s-k3s-a-bootstrap-apply.service"
        ];
      nonInitNoUnit = !(gammaFake.systemd.services ? k3s-k3s-a-clustermesh-secrets);
      caGen =
        fakeEvaled.config.nixosConfigurations.alpha.config.clan.core.vars.generators
          ? "kube-clustermesh-ca-fabric";
    };
    expected = {
      initHasUnit = true;
      afterBootstrap = true;
      nonInitNoUnit = true;
      caGen = true;
    };
  };

  # Asymmetric selective peers: the fleet check throws at clan eval (D54).
  test_clustermeshAsymmetricPeersRejected = {
    expr = !(builtins.tryEval (builtins.deepSeq fakeAsymmetricEvaled.config true)).success;
    expected = true;
  };

  test_forwardingFact = {
    expr = alphaPair.clan.networkFacts.forwarding;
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

  # D290: the server with the cluster's CA declares the certificate of a
  # monitoring server too, with the same files: the clan CLI finds the CA
  # on the machines that declare the certificate, and nowhere else.
  test_metricsCertificate = let
    machinesOf = kubeMetrics:
      (mkEvaled {
        instances = {
          net = {
            module.name = "headscale";
            module.input = "self";
            roles.client = {
              settings.loginServer = "https://hs.test";
              machines = lib.genAttrs ["alpha" "gamma"] (_: {});
            };
          };
          wan = {
            module.name = "netif";
            module.input = "self";
            roles.default.machines.alpha.settings.links.wan = {
              interface = "eth7";
              static.ipv4 = ["192.0.2.2/24"];
              gateway.ipv4 = "192.0.2.1";
            };
          };
          k3s = {
            module.name = "k3s";
            module.input = "self";
            roles.server = {
              settings.network.tailnet = "net";
              machines.alpha.settings.clusterInit = true;
            };
          };
          watch = {
            module.name = "monitoring";
            module.input = "self";
            roles.server.machines.gamma.settings = {
              inherit kubeMetrics;
              clusters = ["k3s"];
              tailnetAddress = {
                ipv4 = "10.90.0.1";
                ipv6 = "fd00:90::1";
              };
            };
          };
        };
      }).config.nixosConfigurations;
    generatorsOf = kubeMetrics: name: (machinesOf kubeMetrics).${name}.config.clan.core.vars.generators;
    name = "monitoring-watch-kube-k3s";
    # what the CLI compares between the machines
    shape = generator: {
      inherit (generator) share dependencies;
      files = lib.mapAttrs (_: file: {inherit (file) secret deploy neededFor;}) generator.files;
    };
  in {
    expr = {
      ca = generatorsOf true "alpha" ? kube-pki-k3s;
      same = shape (generatorsOf true "alpha").${name} == shape (generatorsOf true "gamma").${name};
      caStaysHome = generatorsOf true "gamma" ? kube-pki-k3s;
      off = generatorsOf false "alpha" ? ${name};
    };
    expected = {
      ca = true;
      same = true;
      caStaysHome = false;
      off = false;
    };
  };

  # specs/tailnet-services.md §5, D272: the uplink from netif is a Cilium
  # device, or a pod's packets leave with the pod's address. A NodePort
  # answers on the tailnet only, and an unknown uplink is refused.
  test_tailnetUplink = let
    configOf = uplink:
      (mkEvaled {
        instances =
          {
            net = {
              module.name = "headscale";
              module.input = "self";
              roles.client = {
                settings.loginServer = "https://hs.test";
                machines.alpha = {};
              };
            };
            k3s = {
              module.name = "k3s";
              module.input = "self";
              roles.server = {
                settings.network.tailnet = "net";
                machines.alpha.settings.clusterInit = true;
              };
            };
          }
          // lib.optionalAttrs uplink {
            wan = {
              module.name = "netif";
              module.input = "self";
              roles.default.machines.alpha.settings.links.wan = {
                interface = "eth7";
                static.ipv4 = ["192.0.2.2/24"];
                gateway.ipv4 = "192.0.2.1";
              };
            };
          };
      }).config.nixosConfigurations.alpha.config;
    known = configOf true;
    filter = known.clanServices.guards.sourceFilter;
    unknown = "the uplink of 'alpha' is not known";
  in {
    expr = {
      filtered = filter.links;
      inside = lib.all (range: lib.elem range filter.deny) ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
      refusedWithout = failedAssertion (configOf false) unknown;
      acceptedWith = failedAssertion known unknown;
      # DP-K27: with the packet's mark in the source check, Cilium's L7
      # rules drop every IPv4 packet
      markInSourceCheck = {
        sysctl = known.boot.kernel.sysctl."net.ipv4.conf.all.src_valid_mark";
        tailscaled = known.systemd.services.tailscaled.environment.TS_DEBUG_DISABLE_SRC_VALID_MARK;
      };
      # a start of tailscaled takes the pod routes away
      routesFollow = lib.elem "tailscaled.service" known.systemd.services.k3s-k3s-pod-routes.partOf;
    };
    expected = {
      filtered = ["eth7"];
      inside = true;
      refusedWithout = true;
      acceptedWith = false;
      markInSourceCheck = {
        sysctl = 0;
        tailscaled = "true";
      };
      routesFollow = true;
    };
  };

  # An elastic worker is an image: it holds no secret and no name, and no
  # member knows of it (specs/tailnet-services.md §9).
  test_elasticWorker = let
    configOf = elastic:
      lib.mapAttrs (_: machine:
        (machine.extendModules {
          modules = [
            {
              fileSystems."/" = {
                device = "/dev/sda1";
                fsType = "ext4";
              };
            }
          ];
        }).config)
      (mkEvaled {
        instances = {
          net = {
            module.name = "headscale";
            module.input = "self";
            roles.client = {
              settings.loginServer = "https://hs.test";
              machines = {
                alpha = {};
                beta = {};
                gamma.settings = {inherit elastic;};
              };
            };
          };
          wan = {
            module.name = "netif";
            module.input = "self";
            roles.default.machines = lib.genAttrs ["alpha" "beta" "gamma"] (_: {
              settings.links.wan = {
                interface = "eth7";
                dhcp.ipv4 = true;
              };
            });
          };
          k3s = {
            module.name = "k3s";
            module.input = "self";
            roles = {
              server = {
                settings.network.tailnet = "net";
                machines.alpha.settings.clusterInit = true;
              };
              agent = {
                settings.network.tailnet = "net";
                machines.beta = {};
              };
              elastic = {
                settings.network.tailnet = "net";
                machines.gamma = {};
              };
            };
          };
        };
      }).config.nixosConfigurations;
    good = configOf true;
    inherit (good) alpha beta gamma;
  in {
    expr = {
      role = gamma.services.k3s.role;
      token = gamma.services.k3s.tokenFile;
      vars = builtins.filter (lib.hasPrefix "kube-") (builtins.attrNames gamma.clan.core.vars.generators);
      key = gamma.services.tailscale.authKeyFile;
      named = lib.any (lib.hasPrefix "--hostname") gamma.services.tailscale.extraUpFlags;
      hostName = gamma.networking.hostName;
      first = gamma.systemd.services.clan-elastic.requiredBy;
      nodeName = map (config: config.clan.kubeClusters.k3s.renderedDistroConfig.node-name or null) [alpha beta gamma];
      # D289: this one's kubelet leaves the pods to the drain
      grace = map (config: lib.any (lib.hasInfix ''"shutdownGracePeriod":"0s"'') config.systemd.tmpfiles.rules) [beta gamma];
      # D287: a power cut leaves no empty files
      root = map (config: builtins.elem "nodelalloc" config.fileSystems."/".options) [beta gamma];
      # nobody else has the unit
      notOnMembers = alpha.systemd.services ? clan-elastic || beta.systemd.services ? clan-elastic;
      refused = failedAssertion (configOf false).gamma "with `elastic = true`";
      accepted = failedAssertion gamma "with `elastic = true`";
    };
    expected = {
      role = "agent";
      token = "/run/clan-elastic/token";
      vars = [];
      key = "/run/clan-elastic/authkey";
      named = false;
      hostName = "";
      first = ["tailscaled.service" "tailscaled-autoconnect.service" "haproxy.service" "k3s.service"];
      grace = [false true];
      root = [false true];
      nodeName = ["alpha" "beta" null];
      notOnMembers = false;
      refused = true;
      accepted = false;
    };
  };

  # D274: an entry reads the addresses from its cluster, a node of the
  # cluster takes its part with no setting, and FRR is not ordered before
  # the network (tailscaled would never start).
  test_tailnetEntry = let
    configOf = {
      entry ? "gamma",
      cluster ? "k3s",
      public ? true,
      floating ? "k3s",
    }:
      (mkEvaled {
        instances = {
          web-ip = {
            module.name = "floating-ip";
            module.input = "self";
            roles.candidate.machines = lib.optionalAttrs (entry == "alpha") {alpha.settings.entry = floating;};
          };
          net = {
            module.name = "headscale";
            module.input = "self";
            roles.client = {
              settings.loginServer = "https://hs.test";
              machines = lib.genAttrs ["alpha" "gamma"] (_: {});
            };
          };
          wan = {
            module.name = "netif";
            module.input = "self";
            roles.default.machines.alpha.settings.links.wan = {
              interface = "eth7";
              static.ipv4 = ["192.0.2.2/24"];
              gateway.ipv4 = "192.0.2.1";
            };
          };
          k3s = {
            module.name = "k3s";
            module.input = "self";
            roles.server = {
              settings = {
                network.tailnet = "net";
                pools.web = {
                  blocks = ["203.0.113.10/32" "2001:db8:f::10/128"];
                  delivery = "shared-bgp";
                  inherit public;
                };
              };
              machines.alpha.settings.clusterInit = true;
            };
          };
          edge = {
            module.name = "edge";
            module.input = "self";
            roles.entry.machines.${entry}.settings = {
              inherit cluster;
              uplink = "eth0";
            };
          };
        };
      }).config.nixosConfigurations;
    good = configOf {};
    part = config: {
      inherit (config.clanServices.publicEntry) entry node pools;
      peers = config.clanServices.tailnetPeers.queries.public-entry.tags;
    };
    combined = (configOf {entry = "alpha";}).alpha.config;
    pools = ["203.0.113.10/32" "2001:db8:f::10/128"];
  in {
    expr = {
      entry = part good.gamma.config;
      node = part good.alpha.config;
      both = part combined;
      # the uplink of an entry is the kernel's, not Cilium's, and still filtered
      bothFiltersUplink = lib.elem "eth0" combined.clanServices.guards.rendered.filter.links;
      # D293: a reapply of the network leaves its rules and links alone
      owned = {inherit (combined.clanServices.networking.owners.public-entry) tables rulePriorities neighbours;};
      # the mover runs as no root, and may write that one state
      mover = {
        inherit (combined.systemd.services.floating-ip-web-ip.serviceConfig) DynamicUser ReadWritePaths SupplementaryGroups;
        paths = combined.systemd.paths.public-entry-apply.pathConfig.PathChanged;
        named = failedAssertion combined "is no 'floating' entry";
        refused =
          failedAssertion
          (configOf {
            entry = "alpha";
            floating = "other";
          }).alpha.config "is no 'floating' entry";
      };
      # D298: a connection finds its node through any entry; a node that is
      # none needs nothing
      spreads = map (config: lib.filterAttrs (name: value: lib.hasInfix "fib_multipath_hash" name && value != null) config.boot.kernel.sysctl) [good.gamma.config combined good.alpha.config];
      frrBefore = map (name: good.${name}.config.systemd.services.frr.before) ["alpha" "gamma"];
      # D288: a node moves its traffic away as a shutdown begins; an entry
      # that is no node has none
      drains = map (config: config.systemd.services ? public-entry-drain-watch) [good.alpha.config combined good.gamma.config];
      # with a public pool the fleet check `edge-entry-public-pool` stops it first
      refusedCluster =
        failedAssertion
        (configOf {
          cluster = "other";
          public = false;
        }).gamma.config "there is no cluster 'other'";
      refusedPool = failedAssertion (configOf {public = false;}).gamma.config "has no pool with 'public = true'";
      accepted = lib.any (failedAssertion good.gamma.config) ["there is no cluster" "has no pool"];
    };
    expected = {
      entry = {
        entry = true;
        node = false;
        inherit pools;
        peers = ["tag:k3s-server" "tag:k3s-worker"];
      };
      both = {
        entry = true;
        node = true;
        inherit pools;
        peers = ["tag:k3s-server" "tag:k3s-worker" "tag:k3s-entry"];
      };
      bothFiltersUplink = true;
      owned = {
        tables = [7200 7300 7400];
        rulePriorities = [79 80 81 90 91 5280 5281 82];
        neighbours = ["^eth0$"];
      };
      node = {
        entry = false;
        node = true;
        inherit pools;
        peers = ["tag:k3s-entry"];
      };
      mover = {
        DynamicUser = true;
        ReadWritePaths = ["/run/public-entry"];
        SupplementaryGroups = ["frrvty"];
        paths = "/run/public-entry/state";
        named = false;
        refused = true;
      };
      spreads = let
        same = {
          "net.ipv4.fib_multipath_hash_seed" = 141284159;
          "net.ipv4.fib_multipath_hash_policy" = 3;
          "net.ipv6.fib_multipath_hash_policy" = 3;
          "net.ipv4.fib_multipath_hash_fields" = 55;
          "net.ipv6.fib_multipath_hash_fields" = 55;
        };
      in [same same {}];
      frrBefore = [[] []];
      drains = [true true false];
      refusedCluster = true;
      refusedPool = true;
      accepted = false;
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
        distro = "k3s";
        ciliumId = 1;
        podCIDRv4 = "10.1.0.0/16";
        serviceCIDRv4 = "10.2.0.0/16";
      }
    ];
  };

  # Contradicting cilium.helmValues on the fake transport eval-fail (D58).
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
        k3s = false;
        haproxy = false;
        bpffs = false;
        seed = false;
        generator = true;
        checks = false;
      };
      kubernetes = {
        mode = "kubernetes";
        k3s = true;
        haproxy = true;
        bpffs = true;
        seed = true;
        generator = true;
        checks = false;
      };
    };
  };
  test_voterMustBeInEveryMode = {
    expr = failedAssertion modesVoter "is an etcd voter of a cluster with other machines and must be active in every mode, but 'modes' leaves out maintenance";
    expected = true;
  };

  # SPEC.md D71: devices are rendered from facts. The default-route
  # link of every member joins the transport's links;
  # names come from netif, whatever each machine calls its link; a VPN
  # link never joins.
  test_d71RenderedDevices = {
    expr = lib.splitString " " d71Devices;
    expected = [
      "fk-alpha-1"
      "fk-alpha-2"
      "fk-beta-1"
      "fk-beta-2"
      "eno1"
      "wlp2s0"
    ];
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
      guard = alphaTransport.systemd.services."k3s-k3s-init-guard";
    in {
      ciliumGracefulRestart = peerConfig.spec.gracefulRestart;
      configHash = builtins.stringLength agents.spec.template.metadata.annotations."clan.lol/cilium-config-hash" > 0;
      rollout = agents.spec.updateStrategy.rollingUpdate.maxUnavailable;
      operators = (findObj "Deployment" "cilium-operator").spec.replicas;
      initGuard = {
        inherit (guard) before;
        inherit (guard) requiredBy;
        onInitOnly = !(betaTransport.systemd.services ? "k3s-k3s-init-guard");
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
        before = ["k3s.service"];
        requiredBy = ["k3s.service"];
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
  test_underlayFollowsNativeRange = {
    expr = {
      tenAllowed = failedAssertion (d71MovedRange "10.20.0.5/24").config.nixosConfigurations.alpha.config "10.20.0.5/24 of 'alpha'";
      insideRefused = failedAssertion (d71MovedRange "100.64.9.5/24").config.nixosConfigurations.alpha.config "100.64.9.5/24 of 'alpha'";
    };
    expected = {
      tenAllowed = false;
      insideRefused = true;
    };
  };
  test_d71VpnLinkRefused = {
    expr = failedAssertion d71Vpn.config.nixosConfigurations.alpha.config "'tailscale0' is a VPN link";
    expected = true;
  };
  test_d71NoVpnByDefault = {
    expr = lib.any (item: !item.assertion && lib.hasInfix "VPN link" item.message) d71Alpha.assertions;
    expected = false;
  };

  # --- Round G11 kube hardening -------------------------------------------

  # D76 (specs/kube.md): the node firewall is one matrix of
  # rows (data); each row opens its ports to classes of sources.
  test_firewallMatrixRows = let
    rows = args:
      map (row: row.name) (kube.render.firewallMatrix ({
          kubeapiPort = 6443;
          supervisorPort = 9345;
          supervisor = false;
        }
        // args));
    kubelet = args:
      (lib.findFirst (row: row.name == "kubelet") null (kube.render.firewallMatrix ({
          isServer = false;
          kubeapiPort = 6443;
          supervisorPort = 9345;
          supervisor = false;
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
      server = ["api" "kubelet" "hubble" "cilium-health" "etcd"];
      agent = ["kubelet" "hubble" "cilium-health"];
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
        instances.k3s.roles.server.settings.firewall.kubeletFromPods = true;
      })).config.nixosConfigurations.alpha.config.networking.firewall.extraInputRules;
  in {
    expr = lib.hasInfix "ip saddr { 10.0.0.1, 10.0.0.2, 10.1.0.0/16 } tcp dport { 10250 } accept" rules;
    expected = true;
  };

  # L1 (specs/kube.md): on a fabric, a pod or Service
  # address is reached only over the fabric links, the pod links and
  # loopback; any other link is dropped and counted. Every member has
  # fabric links (D76), so every member renders the table.
  test_kubeIngressTable = let
    content = gammaTransport.networking.nftables.tables."kube-k3s".content;
  in {
    expr = {
      hook = lib.hasInfix "type filter hook prerouting priority raw; policy accept;" content;
      inside = lib.hasInfix ''iifname { "fk-gamma-1", "fk-gamma-2", "lo", "cilium*", "lxc*" } accept'' content;
      drop4 = lib.hasInfix ''ip daddr { 10.1.0.0/16, 10.2.0.0/16 } counter drop comment "outside to the cluster's pods and Services"'' content;
      drop6 = lib.hasInfix ''ip6 daddr { fd10:1::/56, fd10:2::/112 } counter drop comment "outside to the cluster's pods and Services"'' content;
      everyMember = alphaPair.networking.nftables.tables ? "kube-k3s";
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
    guard = alphaTransport.systemd.services.k3s-k3s-init-guard;
    socket = cfg: cfg.systemd.sockets."k3s-k3s-state" or null;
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
      onInitOnly = !(betaTransport.systemd.services ? "k3s-k3s-init-guard");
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
      INIT_GUARD_FOUND = "/var/lib/rancher/k3s/server/allow-new-cluster-k3s";
      INIT_GUARD_REJOIN_MARK = "/var/lib/rancher/k3s/server/rejoin-k3s";
      INIT_GUARD_REJOIN_DROPIN = "/etc/rancher/k3s/config.yaml.d/90-rejoin-k3s.yaml";
      INIT_GUARD_JOIN_URL = "https://kubeapi-k3s.clan:7443";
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

  # D78: never the module's `clusterInit` (the flag `--cluster-init`
  # would beat the decider's rejoin drop-in); the init server's
  # config.yaml carries `cluster-init: true`.
  test_clusterInitInConfigOnly = {
    expr = {
      flag = alphaTransport.services.k3s.clusterInit;
      config = alphaTransport.clan.kubeClusters.k3s.renderedDistroConfig.cluster-init or null;
      joiner = betaTransport.clan.kubeClusters.k3s.renderedDistroConfig ? cluster-init;
    };
    expected = {
      flag = false;
      config = true;
      joiner = false;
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
          module.name = "k3s";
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
      (mkEvaled (lib.recursiveUpdate pairInventory {instances.k3s.roles.server.settings = settings;})).config.nixosConfigurations.alpha.config.clan.kubeClusters.k3s.renderedDistroConfig;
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
      # the service's own node address flag first (DP-K16), then the operator's
      kubelet = ["node-ip=10.0.0.1,fd00::1" "max-pods=200"];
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
    config = alphaPair.clan.kubeClusters.k3s.renderedDistroConfig;
    psa = builtins.fromJSON alphaPair.environment.etc."rancher/k3s/pod-security.yaml".text;
    plugin = (builtins.head psa.plugins).configuration;
    policy = builtins.fromJSON alphaPair.environment.etc."rancher/k3s/audit-policy.yaml".text;
    withArgs = args:
      mkEvaled (
        lib.recursiveUpdate pairInventory {
          instances.k3s.roles.server.settings.apiServer.args = args;
        }
      );
    merge = withArgs {request-timeout = "2m";};
  in {
    expr = {
      args = config.kube-apiserver-arg;
      inherit (plugin) defaults exemptions;
      mode = alphaPair.environment.etc."rancher/k3s/pod-security.yaml".mode;
      auditRules = map (r: r.level) policy.rules;
      merged = merge.config.nixosConfigurations.alpha.config.clan.kubeClusters.k3s.renderedDistroConfig.kube-apiserver-arg;
    };
    expected = {
      args = [
        "admission-control-config-file=/etc/rancher/k3s/pod-security.yaml"
        "audit-policy-file=/etc/rancher/k3s/audit-policy.yaml"
        "audit-log-path=/var/lib/rancher/k3s/server/logs/audit.log"
        "audit-log-maxage=30"
        "audit-log-maxbackup=10"
        "audit-log-maxsize=100"
      ];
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
      merged = [
        "admission-control-config-file=/etc/rancher/k3s/pod-security.yaml"
        "audit-policy-file=/etc/rancher/k3s/audit-policy.yaml"
        "audit-log-path=/var/lib/rancher/k3s/server/logs/audit.log"
        "audit-log-maxage=30"
        "audit-log-maxbackup=10"
        "audit-log-maxsize=100"
        "request-timeout=2m"
      ];
    };
  };

  # K15: the stats page is read-only on loopback; the health check
  # verifies the kubeapi FQDN.
  test_haproxyStatsLoopbackVerifyhost = {
    expr = {
      loopback = lib.hasInfix "bind 127.0.0.1:8404" alphaHaproxyConfig;
      noUserlist = !(lib.hasInfix "userlist" alphaHaproxyConfig);
      verifyhost = lib.hasInfix "verify required verifyhost kubeapi-k3s.clan" alphaHaproxyConfig;
    };
    expected = {
      loopback = true;
      noUserlist = true;
      verifyhost = true;
    };
  };

  # K9: Secrets are encrypted at rest in etcd on every k3s server (rke2
  # does it by default).
  # cilium.version (round 6, proposed): the release is an enum of what
  # org-pkgs ships, the default is the org-pkgs default, and it picks
  # the manifest the clusterInit server applies and the images every
  # node preloads. The per-machine seam clan.kubeClusters.<i>.ciliumVersion
  # stages an upgrade on one machine (a specialisation sets it).
  test_ciliumVersion = let
    ciliumLib = self.inputs.org-pkgs.lib.cilium;
    oldest = builtins.head ciliumLib.versions;
    oldPins = (import (self.inputs.org-pkgs + "/pkgs/cilium/versions.nix")).releases.${oldest};
    withVersion = v:
      mkEvaled (lib.recursiveUpdate pairInventory {
        instances.k3s.roles.server.settings.cilium.version = v;
      });
    agentImageOf = cfg: let
      objs = builtins.fromJSON cfg.clan.kubeClusters.k3s.bundleJson;
      ds = lib.findFirst (o: o.kind == "DaemonSet" && o.metadata.name == "cilium") null objs;
    in
      (lib.findFirst (c: c.name == "cilium-agent") null ds.spec.template.spec.containers).image;
    aliasesOf = cfg: map (a: a.alias) cfg.systemd.services.kube-cluster-k3s-image-digest-aliases.serviceConfig.ExecStart.passthru.aliases;
    oldAlpha = (withVersion oldest).config.nixosConfigurations.alpha;
    # the seam, set the way the upgrade suite's specialisation sets it
    staged =
      (oldAlpha.extendModules {
        modules = [{clan.kubeClusters.k3s.ciliumVersion = ciliumLib.default;}];
      }).config;
  in {
    expr = {
      default = alphaTransport.clan.kubeClusters.k3s.ciliumVersion;
      defaultImage = lib.hasInfix ":v${ciliumLib.default}@" (agentImageOf alphaTransport);
      oldImage = lib.hasInfix ":v${oldest}@" (agentImageOf oldAlpha.config);
      oldAliases = lib.all (img: lib.elem "${img.repo}@${img.digest}" (aliasesOf oldAlpha.config)) oldPins.images;
      stagedImage = lib.hasInfix ":v${ciliumLib.default}@" (agentImageOf staged);
      stagedAliases = aliasesOf staged == aliasesOf alphaTransport;
      unknownRefused = !(builtins.tryEval (builtins.deepSeq (withVersion "1.19.0").config.nixosConfigurations.alpha.config.clan.kubeClusters.k3s.bundleJson true)).success;
    };
    expected = {
      inherit (ciliumLib) default;
      defaultImage = true;
      oldImage = true;
      oldAliases = true;
      stagedImage = true;
      stagedAliases = true;
      unknownRefused = true;
    };
  };

  test_secretsEncryption = {
    expr = {
      init = alphaRenderedConfig.secrets-encryption;
      joining = betaTransport.clan.kubeClusters.k3s.renderedDistroConfig.secrets-encryption;
      agent = gammaTransport.clan.kubeClusters.k3s.renderedDistroConfig ? secrets-encryption;
    };
    expected = {
      init = true;
      joining = true;
      agent = false;
    };
  };

  # specs/ingress.md §10.2: two instances read the cluster. `front` is on
  # delta and epsilon, `side` on epsilon, and on gamma, a node: Cilium
  # knows a node by its identity, so it gets no rule by address.
  test_ingressInstances = let
    entry = namespace: machines: {
      module.name = "fake-ingress";
      module.input = "self";
      roles.entry = {
        settings = {inherit namespace;};
        machines = lib.genAttrs machines (_: {});
      };
    };
    evaluated =
      (mkEvaled (lib.recursiveUpdate transportInventory {
        instances = {
          mesh.roles.node.machines = {
            delta.settings = {
              ipv4 = "10.42.0.4";
              ipv6 = "fd10:42::4";
              asn = 4258224175;
            };
            epsilon.settings = {
              ipv4 = "10.42.0.5";
              ipv6 = "fd10:42::5";
              asn = 4258224176;
            };
          };
          front = entry "web" ["delta" "epsilon"];
          side = lib.recursiveUpdate (entry "tenant" ["epsilon" "gamma"]) {roles.entry.settings.dnsToken = true;};
        };
      })).config.nixosConfigurations;
    alpha = evaluated.alpha.config;
    gamma = evaluated.gamma.config;
    objects = builtins.fromJSON alpha.clan.kubeClusters.k3s.bundleJson;
    find = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null objects;
    keysOf = name: lib.unique (map (e: lib.removePrefix "io.cilium.k8s.namespace.labels." e.key) (find "CiliumClusterwideNetworkPolicy" name).spec.endpointSelector.matchExpressions);
    denied = name: (builtins.head (find "CiliumClusterwideNetworkPolicy" name).spec.ingressDeny).fromCIDR;
    unit = alpha.systemd.services.k3s-ingress-tokens;
    gateway = find "Gateway" "ingress-front";
    args = cfg: cfg.clan.kubeClusters.k3s.renderedDistroConfig.kube-apiserver-arg or [];
  in {
    expr = {
      # the entry machine of two instances opens the pods of both
      gate = {
        delta = keysOf "clan-ingress-delta";
        epsilon = keysOf "clan-ingress-epsilon";
        epsilonAddresses = denied "clan-ingress-epsilon";
        node = find "CiliumClusterwideNetworkPolicy" "clan-ingress-gamma";
        # and the rule for everybody outside leaves them out
        holes = (builtins.head (builtins.head (find "CiliumClusterwideNetworkPolicy" "clan-outside-to-pods").spec.ingressDeny).fromCIDRSet).except;
      };
      # neither is ever pruned: it would take what is inside
      namespaceLabels = removeAttrs (find "Namespace" "web").metadata.labels ["clan.lol/config-hash"];
      crdsInTheTree = find "CustomResourceDefinition" "gateways.gateway.networking.k8s.io";
      gateway = {
        inherit (gateway.metadata) namespace;
        listeners = map (l: [l.name l.port l.protocol]) gateway.spec.listeners;
      };
      bindings = map (o: [o.metadata.namespace (builtins.head o.subjects).name]) (builtins.filter (o: o.kind == "RoleBinding" && lib.hasPrefix "clan-ingress-" o.metadata.name) objects);
      # no instance reads Nodes or Ingress objects (D257)
      readsNodes = map (name: lib.any (r: lib.elem "nodes" r.resources) (find "ClusterRole" name).rules) ["clan-ingress-front" "clan-ingress-side"];
      ingressClasses = map (o: o.metadata.name) (builtins.filter (o: o.kind == "IngressClass") objects);
      # every kind an instance reads has its rule, bound to its namespaces
      admission = {
        kinds = map (o: lib.removePrefix "clan-ingress-side-" o.metadata.name) (builtins.filter (o: o.kind == "ValidatingAdmissionPolicy" && lib.hasPrefix "clan-ingress-side-" o.metadata.name) objects);
        bound = lib.unique (map (o: [o.spec.validationActions o.spec.matchResources.namespaceSelector.matchLabels]) (builtins.filter (o: o.kind == "ValidatingAdmissionPolicyBinding" && lib.hasPrefix "clan-ingress-front-" o.metadata.name) objects));
      };
      # their values are on the init server only
      secretVars = map (cfg: builtins.filter (lib.hasSuffix "-cluster-dns") (builtins.attrNames cfg.clan.core.vars.generators)) [alpha evaluated.beta.config gamma];
      secretsUnit = map (cfg: cfg.systemd.services ? k3s-k3s-ingress-secrets) [alpha evaluated.beta.config gamma];
      tokens = {
        flag = lib.elem "token-auth-file=/run/clan-k3s-tokens/ingress.csv" (args alpha);
        inherit (unit) before requiredBy;
        onAgent = gamma.systemd.services ? k3s-ingress-tokens;
        agentHasNoToken = !(gamma.clan.core.vars.generators ? ingress-front-token);
      };
    };
    expected = {
      gate = {
        delta = ["clan.lol/outside" "clan.lol/ingress-front"];
        epsilon = ["clan.lol/outside" "clan.lol/ingress-front" "clan.lol/ingress-side"];
        epsilonAddresses = ["10.42.0.5/32" "fd10:42::5/128"];
        node = null;
        holes = ["10.42.0.4/32" "10.42.0.5/32"];
      };
      namespaceLabels."clan.lol/ingress-front" = "allow";
      crdsInTheTree = null;
      gateway = {
        namespace = "web";
        listeners = [["http" 18000 "HTTP"] ["own" 18443 "TLS"] ["wild" 18443 "HTTPS"]];
      };
      bindings = [["web" "clan-ingress-front"] ["tenant" "clan-ingress-side"]];
      readsNodes = [false false];
      ingressClasses = [];
      admission = {
        kinds = ["gateways" "grpcroutes" "httproutes" "ingressroutes" "ingressroutetcps" "ingressrouteudps" "listenersets" "middlewares" "tlsoptions" "tlsroutes" "tlsstores" "traefikservices"];
        bound = [[["Deny"] {"clan.lol/ingress-front" = "allow";}]];
      };
      secretVars = [["ingress-side-cluster-dns"] [] []];
      secretsUnit = [true false false];
      tokens = {
        flag = true;
        before = ["k3s.service"];
        requiredBy = ["k3s.service"];
        onAgent = false;
        agentHasNoToken = true;
      };
    };
  };

  # specs/topolvm.md: TopoLVM through the whole service. alpha (the
  # server) and gamma (an agent) have a device class; beta has none.
  test_topolvmService = let
    withTopolvm = topolvm:
      (mkEvaled (lib.recursiveUpdate transportInventory {
        instances.k3s.roles = let
          settings.storage.topolvm =
            {
              enable = true;
              deviceClasses = {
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
            }
            // topolvm;
        in {
          server = {
            inherit settings;
            machines.alpha.settings.nodeDeviceClasses = ["ssd" "thin"];
          };
          agent = {
            inherit settings;
            machines.gamma.settings.nodeDeviceClasses = ["ssd"];
          };
        };
      })).config.nixosConfigurations;
    capacity = withTopolvm {snapshots = true;};
    extender = withTopolvm {scoring = "extender";};
    alpha = capacity.alpha.config;
    beta = capacity.beta.config;
    gamma = capacity.gamma.config;
    objects = builtins.fromJSON alpha.clan.kubeClusters.k3s.bundleJson;
    has = kind: name: lib.any (o: o.kind == kind && o.metadata.name == name) objects;
    aliasesOf = cfg: map (a: a.alias) cfg.systemd.services.kube-cluster-k3s-image-digest-aliases.serviceConfig.ExecStart.passthru.aliases;
    lvmd = alpha.systemd.services.lvmd-k3s;
    plain = builtins.fromJSON alphaTransport.clan.kubeClusters.k3s.bundleJson;
    writer = cfg: cfg.systemd.services.k3s-k3s-bootstrap-apply.serviceConfig.ExecStart;
  in {
    expr = {
      clean = map (cfg: failedAssertion cfg.config "k3s/k3s") [capacity.alpha capacity.beta capacity.gamma extender.alpha];
      # scoring `capacity`: the gate, on the servers
      gate = map (cfg: cfg.clan.kubeClusters.k3s.renderedDistroConfig.kube-scheduler-arg or null) [alpha beta gamma];
      # lvmd: a host unit on the machines with a device class, ordered
      # before the distro, required by nothing
      lvmd = {
        units = map (cfg: cfg.systemd.services ? lvmd-k3s) [alpha beta gamma];
        inherit (lvmd) before wantedBy;
        requiredByDistro = lib.elem "lvmd-k3s.service" (alpha.systemd.services.k3s.requires ++ alpha.systemd.services.k3s.bindsTo);
        thinTools = map (cfg: cfg.services.lvm.boot.thin.enable) [alpha beta gamma];
        socketDirectory = lib.elem "d /run/topolvm 0700 root root -" alpha.systemd.tmpfiles.rules;
        noMetricsPort = lib.hasSuffix "--metrics-bind-address=" lvmd.serviceConfig.ExecStart;
      };
      bundle = {
        namespace = has "Namespace" "topolvm-system";
        controller = has "Deployment" "topolvm-controller";
        storageClasses = map (o: o.metadata.name) (builtins.filter (o: o.kind == "StorageClass") objects);
        snapshotController = has "Deployment" "snapshot-controller";
        nodes = (builtins.head (builtins.head (lib.findFirst (o: o.kind == "DaemonSet" && o.metadata.name == "topolvm-node") null objects).spec.template.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms).matchExpressions).values;
        # Cilium's objects are the same with and without TopoLVM
        ciliumUntouched = let
          strip = map (o: removeAttrs o ["metadata"] // {inherit (o.metadata) name;});
          own = o: o.kind != "ConfigMap" || o.metadata.name != "clan-guards";
        in
          lib.all (o: lib.elem o (strip objects)) (strip (builtins.filter own plain));
      };
      # every node preloads the images, and resolves their digests
      images = map (cfg: lib.any (lib.hasPrefix "ghcr.io/topolvm/topolvm-with-sidecar@sha256:") (aliasesOf cfg)) [alpha beta gamma];
      snapshotImage = lib.any (lib.hasInfix "snapshot-controller@sha256:") (aliasesOf beta);
      # the writer waits for the VolumeSnapshotClass CRD by its name
      writerWaits = lib.hasInfix "volumesnapshotclasses.snapshot.storage.k8s.io" (writer alpha).text;
      extender = {
        arg = map (lib.hasPrefix "config=/nix/store/") extender.alpha.config.clan.kubeClusters.k3s.renderedDistroConfig.kube-scheduler-arg;
        generator = map (cfg: cfg.config.clan.core.vars.generators ? kube-topolvm-webhook-k3s) [extender.alpha extender.beta extender.gamma];
        keyNeverDeployed = extender.alpha.config.clan.core.vars.generators.kube-topolvm-webhook-k3s.files."ca.key".deploy;
        secretsUnit = {
          inherit (extender.alpha.config.systemd.services.k3s-k3s-topolvm-secrets) before;
          onOthers = map (cfg: cfg.config.systemd.services ? k3s-k3s-topolvm-secrets) [extender.beta extender.gamma];
        };
        # the fixture has no generated CA: the bundle is refused, never
        # rendered with a webhook nobody can verify
        bundleWithoutCa = (builtins.tryEval (builtins.deepSeq extender.alpha.config.clan.kubeClusters.k3s.bundleJson true)).success;
      };
      # off by default (D155): nothing of TopoLVM on a cluster that does
      # not name it
      off = {
        arg = alphaRenderedConfig ? kube-scheduler-arg;
        lvmd = alphaTransport.systemd.services ? lvmd-k3s;
        objects = lib.any (o: lib.hasInfix "topolvm" (builtins.toJSON o)) plain;
        generator = alphaTransport.clan.core.vars.generators ? kube-topolvm-webhook-k3s;
        images = lib.any (lib.hasInfix "topolvm") (aliasesOf alphaTransport);
      };
    };
    expected = {
      clean = [false false false false];
      gate = [["feature-gates=StorageCapacityScoring=true"] ["feature-gates=StorageCapacityScoring=true"] null];
      lvmd = {
        units = [true false true];
        before = ["k3s.service"];
        wantedBy = ["multi-user.target"];
        requiredByDistro = false;
        thinTools = [true false false];
        socketDirectory = true;
        noMetricsPort = true;
      };
      bundle = {
        namespace = true;
        controller = true;
        storageClasses = ["topolvm-ssd" "topolvm-thin"];
        snapshotController = true;
        nodes = ["alpha" "gamma"];
        ciliumUntouched = true;
      };
      images = [true true true];
      snapshotImage = true;
      writerWaits = true;
      extender = {
        arg = [true];
        generator = [true false false];
        keyNeverDeployed = false;
        secretsUnit = {
          before = ["k3s-k3s-bootstrap-apply.service"];
          onOthers = [false false];
        };
        bundleWithoutCa = false;
      };
      off = {
        arg = false;
        lvmd = false;
        objects = false;
        generator = false;
        images = false;
      };
    };
  };

  # D301: the groups `network.people` names are a row of the tailnet's
  # policy and a class of the server's own table, by the same setting.
  test_tailnetPeople = let
    evaled = {
      extra ? {},
      # of the headscale server; null: no groups
      groups ? {
        developer = {
          users = ["dan"];
          reach = ["machines:22"];
        };
        guest.users = ["sam"];
      },
    }: people:
      mkEvaled {
        instances = {
          net = {
            module.name = "headscale";
            module.input = "self";
            roles = {
              server.machines.gamma.settings = {
                serverUrl = "https://hs.test";
                baseDomain = "tail.test";
                people = groups;
              };
              client.machines = {
                alpha = {};
                beta = {};
              };
            };
          };
          wan = {
            module.name = "netif";
            module.input = "self";
            roles.default.machines = lib.genAttrs ["alpha" "beta"] (_: {
              settings.links.wan = {
                interface = "eth7";
                static.ipv4 = ["192.0.2.2/24"];
                gateway.ipv4 = "192.0.2.1";
              };
            });
          };
          k3s = {
            module.name = "k3s";
            module.input = "self";
            roles = {
              server = {
                settings =
                  lib.recursiveUpdate {
                    network = {
                      tailnet = "net";
                      inherit people;
                    };
                  }
                  extra;
                machines.alpha.settings.clusterInit = true;
              };
              agent = {
                settings =
                  lib.recursiveUpdate {
                    network = {
                      tailnet = "net";
                      inherit people;
                    };
                  }
                  extra;
                machines.beta = {};
              };
            };
          };
        };
      };
    machines = people: (evaled {} people).config.nixosConfigurations;
    # D302: who reaches the private pool
    poolSources = groups: extra: let
      fleet =
        (evaled {
          extra = lib.recursiveUpdate {privatePool.enable = true;} extra;
          inherit groups;
        } [])
        .config.nixosConfigurations;
      served = builtins.fromJSON fleet.gamma.config.environment.etc."headscale/net-policy.json".text;
    in
      map (grant: grant.src) (lib.filter (grant: lib.elem "fd12:1::/112" grant.dst) served.grants);
    groupsOf = {
      super-admin = {
        users = ["ann"];
        reach = ["*"];
      };
      developer.users = ["dan"];
      later = {};
    };
    table = config: config.networking.nftables.tables.kube-k3s-tailnet.content;
    some = machines ["developer"];
    none = machines [];
    query = config: config.clanServices.tailnetPeers.queries.k3s-k3s-people or null;
    policy = builtins.fromJSON some.gamma.config.environment.etc."headscale/net-policy.json".text;
  in {
    expr = {
      inherit ((query some.alpha.config)) users;
      waits = (query some.alpha.config).required;
      worker = query some.beta.config;
      row = lib.hasInfix "ip saddr @people4 return" (table some.alpha.config);
      without = lib.hasInfix "people" (table none.alpha.config);
      grant = lib.filter (grant: grant.src == ["group:developer"]) policy.grants;
      pool = poolSources groupsOf {cilium.id = 1;};
      poolWithoutGroups = poolSources {} {cilium.id = 1;};
      unknown = failedAssertion (machines ["nope"]).alpha.config "network.people names nope";
    };
    expected = {
      users = ["dan"];
      waits = false;
      worker = null;
      row = true;
      without = false;
      grant = [
        {
          src = ["group:developer"];
          dst = ["tag:k3s-server"];
          ip = ["tcp:6443"];
        }
      ];
      pool = [["group:developer" "group:super-admin"]];
      poolWithoutGroups = [["autogroup:member"]];
      unknown = true;
    };
  };
}
