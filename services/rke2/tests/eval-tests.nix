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
      # every interface of this repo: D71 reads the members' netif and
      # router exports, the tailnet its clients'
      exportInterfaces = exportInterfaces // import ../../../lib/export-interfaces.nix;
      # Fleet-wide kube-cluster assertions (§6.2) as clan.checks — enforced
      # by clanLib.clan's checkConfig.
      imports = [kube.fleetChecksModule];
      modules = {
        rke2 = rke2Module;
        modes = ../../modes/default.nix;
        k3s = k3sModule;
        inherit (self.clan.modules) edge headscale netif router;
      };
      machines = machineConfigs;
      inherit inventory;
    };

  # Every cluster is on a tailnet: `mkMesh` is a headscale instance with
  # the given machines as its clients.
  tailnet = "mesh";
  mkMesh = names: {
    module.name = "headscale";
    module.input = "self";
    roles.client = {
      settings.loginServer = "https://hs.test";
      machines = lib.genAttrs names (_: {});
    };
  };
  # That instance as `mesh`, and the uplink each machine has.
  mkNet = names: {
    mesh = mkMesh names;
    wan = {
      module.name = "netif";
      module.input = "self";
      roles.default.machines = lib.genAttrs names (_: {
        settings.links.wan = {
          interface = "eth7";
          static.ipv4 = ["192.0.2.2/24"];
          gateway.ipv4 = "192.0.2.1";
        };
      });
    };
  };

  # Two servers on the fake fabric (the base fixture of most tests).
  pairInventory = {
    instances =
      mkNet ["alpha" "beta"]
      // {
        rke2 = {
          module.name = "rke2";
          module.input = "self";
          roles.server = {
            settings = {
              network.tailnet = tailnet;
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

  # The pair with a public pool, and gamma as the cluster's entry.
  poolEvaledWith = settings:
    (mkEvaled (lib.recursiveUpdate pairInventory {
      instances = {
        mesh.roles.client.machines.gamma = {};
        edge = {
          module.name = "edge";
          module.input = "self";
          roles.entry.machines.gamma.settings = {
            cluster = "rke2";
            uplink = "eth0";
          };
        };
        rke2.roles.server.settings =
          {
            pools.web = {
              blocks = ["203.0.113.0/28" "2001:db8:f::/120"];
              public = true;
            };
          }
          // settings;
      };
    })).config.nixosConfigurations.alpha.config;
  poolObjs = builtins.fromJSON (poolEvaledWith {}).clan.kubeClusters.rke2.bundleJson;
  poolFind = kind: name: lib.findFirst (o: o.kind == kind && o.metadata.name == name) null poolObjs;

  # A cluster a fleet may run as it is: one server and one agent
  # (`test_configClean`; the two servers of `pairInventory` are refused).
  cleanEvaled = mkEvaled {
    instances =
      mkNet ["alpha" "beta"]
      // {
        rke2 = let
          settings = {
            network.tailnet = tailnet;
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

  # Two servers plus one agent.
  transportInventory = {
    instances =
      mkNet ["alpha" "beta" "gamma"]
      // {
        rke2 = {
          module.name = "rke2";
          module.input = "self";
          roles.server = {
            settings = {
              network.tailnet = "mesh";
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
              network.tailnet = "mesh";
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
      instances =
        mkNet ["alpha"]
        // {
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
                network.tailnet = tailnet;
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
    generator = config.clan.core.vars.generators ? "kube-pki-rke2";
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
              roles.client.machines = {
                inherit (transportInventory.instances.mesh.roles.client.machines) alpha beta;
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
            network.tailnet = "mesh";
            cilium.id = 2;
          };
          machines.alpha.settings.clusterInit = true;
        };
      };
    }
  );

  fakeInventory = {
    instances = {
      fabric = mkMesh ["alpha" "beta" "gamma" "delta"];
      rke2-a = {
        module.name = "rke2";
        module.input = "self";
        roles.server = {
          settings = {
            network.tailnet = "fabric";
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
            network.tailnet = "fabric";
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

  # SPEC.md D71: alpha and beta have default-route links of different
  # names; beta also has a VPN's link. gamma and delta are in another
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
            vpn = {
              interface = "wg9";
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
    objs = builtins.fromJSON d71Alpha.clan.kubeClusters.rke2-a.bundleJson;
  in
    (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null objs).data.devices;
  # gamma is in cluster rke2-b: its default-route link joins devices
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
    instances.rke2-a.roles.server.settings.cilium.helmValues.devices = "tailscale0 eno1 wlp2s0 wg9";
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
            network.tailnet = "fabric";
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
            network.tailnet = "fabric";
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
            network.tailnet = "fabric";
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
      tables = ["inet kube-rke2" "inet kube-rke2-tailnet"];
      groups = {
        fabric = ["tailscale0"];
        outside = ["eth7"];
        pods = ["cilium*" "lxc*"];
      };
      pairs = ["pods-pods" "pods-fabric" "fabric-pods" "pods-outside"];
      filter = {
        admit = {};
        answering = [];
        allow = {};
        # the tailnet, then the pod CIDRs: no outside sender may claim them
        deny = ["100.64.0.0/10" "fd7a:115c:a1e0::/48" "10.1.0.0/16" "fd10:1::/56"];
        links = ["eth7"];
        # DP-K1, DP-F21: the Service CIDRs, judged ahead of Cilium on
        # the tailnet's link; nobody passes
        guard = {
          links = ["tailscale0"];
          destinations = ["10.2.0.0/16" "fd10:2::/112"];
          sources = [];
        };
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

  test_initServerHasEmptyServerAddr = {
    expr = alphaTransport.services.rke2.serverAddr;
    expected = "";
  };

  test_joinServerUsesLocalHaproxy = {
    expr = betaTransport.services.rke2.serverAddr;
    expected = "https://kubeapi-rke2.clan:8443";
  };

  # An agent's supervisor front has the supervisor's own port (D76,
  # specs/kube.md): its tunnel dials the servers on the port
  # of its join URL.
  test_agentUsesLocalHaproxy = {
    expr = gammaTransport.services.rke2.serverAddr;
    expected = "https://kubeapi-rke2.clan:9345";
  };

  test_generatorNamesServer = {
    expr = builtins.attrNames alphaPair.clan.core.vars.generators;
    expected = [
      "headscale-mesh-machine-authkey"
      "kube-admin-kubeconfig-rke2"
      "kube-agent-token-rke2"
      "kube-clustermesh-ca-mesh"
      "kube-clustermesh-rke2"
      "kube-haproxy-rke2"
      "kube-hubble-ca-mesh"
      "kube-hubble-rke2"
      "kube-pki-rke2"
      "kube-server-token-rke2"
      "state-version"
    ];
  };

  test_generatorNamesAgentNoPki = {
    # K1: an agent gets the agent token and the haproxy healthcheck
    # material only: never the server token, the mesh material, the PKI
    # or the admin kubeconfig.
    expr = builtins.attrNames gammaTransport.clan.core.vars.generators;
    expected = [
      "headscale-mesh-machine-authkey"
      "kube-agent-token-rke2"
      "kube-haproxy-rke2"
      "state-version"
    ];
  };

  # K1: a joining server gets the server token, but the mesh material
  # stays on the clusterInit server (its secrets oneshot is the reader).
  test_generatorNamesJoiningServer = {
    expr = builtins.attrNames betaTransport.clan.core.vars.generators;
    expected = [
      "headscale-mesh-machine-authkey"
      "kube-admin-kubeconfig-rke2"
      "kube-agent-token-rke2"
      "kube-haproxy-rke2"
      "kube-pki-rke2"
      "kube-server-token-rke2"
      "state-version"
    ];
  };

  # D78 (K34): both join tokens carry the CA pin, the PKI's root hash.
  test_tokensCarryCaPin = let
    gen = role: alphaTransport.clan.core.vars.generators."kube-${role}-token-rke2";
    shape = role: word: {
      deps = (gen role).dependencies;
      pinned = lib.hasInfix "$in/kube-pki-rke2/ca-hash" (gen role).script;
      form = lib.hasInfix "K10%s::${word}:%s" (gen role).script;
    };
  in {
    expr = [
      (shape "server" "server")
      (shape "agent" "node")
    ];
    expected = lib.replicate 2 {
      deps = ["kube-pki-rke2"];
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
      # the token stamp writer and the init decider's started mark
      written = builtins.length alphaTransport.systemd.services."rke2-server".serviceConfig.ExecStartPost;
    };
    expected = {
      init = ["rke2-server.service"];
      joining = ["rke2-server.service"];
      agent = null;
      written = 2;
    };
  };

  # D78: without `serviceSources.allowed` a Service may name the pod CIDRs
  # only; the outside-to-pods policy renders.
  test_serviceSources = let
    vap = findObj "ValidatingAdmissionPolicy" "clan-service-sources";
  in {
    expr = {
      allowed = (lib.findFirst (v: v.name == "allowed") null vap.spec.variables).expression;
      outsidePolicy = findObj "CiliumClusterwideNetworkPolicy" "clan-outside-to-pods" != null;
    };
    expected = {
      allowed = "['10.1.0.0/16', 'fd10:1::/56']";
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
      directDevice = "tailscale0";
    };
  };

  test_ciliumValuesKubeProxyReplacement = {
    expr = ciliumConfigData."kube-proxy-replacement";
    expected = "true";
  };

  test_ciliumValuesMtu = {
    # DP-F16: 16 bytes under the tailnet's MTU, 1360.
    expr = ciliumConfigData."mtu";
    expected = "1344";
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
  # KUBE GUARDS (item 3, DP-K10, DP-K11): the guards keeper runs on
  # every server, the writer included, and proves each admission policy
  # by a refused dry-run (rke2: the HelmChart refusal too).
  test_guardsKeeperWiring = let
    keeper = node: node.systemd.services.rke2-rke2-guards or null;
  in {
    expr = {
      onServers = map (node: keeper node != null) [alphaTransport betaTransport gammaTransport];
      inherit ((keeper betaTransport)) after;
      refusals = map (r: r.policy) (keeper betaTransport).serviceConfig.ExecStart.passthru.refusals;
    };
    expected = {
      onServers = [true true false];
      after = ["rke2-server.service"];
      refusals = ["clan-service-sources" "clan-service-sources" "clan-cilium-annotations" "clan-host-ports-pods" "clan-no-helm-charts"];
    };
  };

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
      # D40 (item 3): the clusterInit server is the one writer; every
      # server keeps and proves the guards on a timer from the
      # cluster's copy; every node holds the guard policies as files
      onlyInitWrites = !(betaTransport.systemd.services ? rke2-rke2-bootstrap-apply) && !(betaTransport.environment.etc ? "clan-bootstrap/rke2/bundle.yaml");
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
      # 7 Cilium images (agent, Envoy, operator, clustermesh-apiserver,
      # Hubble Relay, UI and UI backend) + 1 clan CoreDNS, every alias in
      # name@digest form
      aliasesPinnedDigests =
        builtins.length aliases == 8 && lib.all (a: lib.hasInfix "@sha256:" a.alias) aliases;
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
  # carries the kubelet's graceful shutdown and cordons itself before a
  # planned shutdown (an agent with its kubelet's credential); a server
  # also drains.
  test_drainAndNodeName = {
    expr = {
      nodeName = map (node: node.clan.kubeClusters.rke2.renderedDistroConfig.node-name) [alphaTransport gammaTransport];
      shutdown = map (node: lib.any (lib.hasInfix "f+ /var/lib/rancher/rke2/agent/etc/kubelet.conf.d/90-clan-shutdown.conf") node.systemd.tmpfiles.rules) [alphaTransport gammaTransport];
      # D282: a server never drops its kubelet's certificate
      rejoin = map (node: lib.any (lib.hasInfix "-rejoin") (lib.toList (node.systemd.services.rke2-agent.serviceConfig.ExecStartPre or []))) [alphaTransport gammaTransport];
      drain = map (node: node.systemd.services ? rke2-rke2-drain-watch && node.systemd.services ? rke2-rke2-drain) [alphaTransport gammaTransport];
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

  # D314: the kubelet reads a copy of the machine's resolv.conf without
  # its search domains, made before the distro starts.
  test_podsDns = {
    expr = {
      file = alphaRenderedConfig.resolv-conf;
      inherit (alphaTransport.systemd.services.rke2-pods-dns) before wantedBy;
      drops = lib.hasInfix "(search|domain)" alphaTransport.systemd.services.rke2-pods-dns.script;
      follows = alphaTransport.systemd.paths.rke2-pods-dns.pathConfig.PathChanged == "/run/systemd/resolve/resolv.conf" || !alphaTransport.services.resolved.enable;
    };
    expected = {
      file = "/run/rke2-pods-dns/resolv.conf";
      before = ["rke2-server.service"];
      wantedBy = ["rke2-server.service"];
      drops = true;
      follows = true;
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

  # DP-K16 (probe 2026-12-05): rke2 runs no cloud controller. The
  # server says `disable-cloud-controller` (agents read it from the
  # server), and every node passes both node addresses itself, since
  # without the controller the kubelet would pick one of its own.
  test_noCloudController = let
    agent = gammaTransport.clan.kubeClusters.rke2.renderedDistroConfig;
  in {
    expr = {
      server = alphaRenderedConfig.disable-cloud-controller or false;
      noCloudFlag = !(lib.any (lib.hasPrefix "cloud-provider") (alphaRenderedConfig.kubelet-arg ++ agent.kubelet-arg));
    };
    expected = {
      server = true;
      noCloudFlag = true;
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
    # the servers are found at run time: the file holds the place of their
    # lines, and no address (lib/kube-cluster/tailnet-node.py)
    expr = map (config: {
      place = lib.hasInfix "@SERVERS_api@" config;
      address = builtins.match ".*\n *server [^\n]*" config != null;
    }) [alphaHaproxyConfig gammaHaproxyConfig];
    expected = lib.replicate 2 {
      place = true;
      address = false;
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
      reversePathTransport = lib.hasInfix ''iifname "tailscale0" accept'' alphaTransport.networking.firewall.extraReversePathFilterRules;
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

  # K-A8: the distro's own options are cluster-level too: a server with
  # `profile = "cis"` beside an agent without it is refused.
  test_profileParity = let
    evaled = mkEvaled (lib.recursiveUpdate transportInventory {
      instances.rke2.roles.server.settings.profile = "cis";
    });
  in {
    expr = failedAssertion evaled.config.nixosConfigurations.alpha.config "/network.nativeRoutingCIDRv4/v6/profile/apiServer uniformly";
    expected = true;
  };

  # D78: `profile` is null or "cis" (the one hardening mode a suite runs,
  # rke2-join); "cis" maps to the module's cisHardening.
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

  # D79, B8: the ClusterMesh API server's policy renders always (with or
  # without the CIS profile): its peers' ranges on etcd only, the local
  # cluster on every port, the peers' pods by cluster on etcd.
  test_meshPolicy = let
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
    plain = policyOf null;
    service = findObj "Service" "clustermesh-apiserver";
    etcd = [
      {
        ports = [
          {
            port = "2379";
            protocol = "TCP";
          }
        ];
      }
    ];
  in {
    expr = {
      namespace = cis.metadata.namespace;
      selector = cis.spec.endpointSelector.matchLabels;
      ranges = (builtins.head cis.spec.ingress).fromCIDR == service.spec.loadBalancerSourceRanges;
      rangesOnEtcd = (builtins.head cis.spec.ingress).toPorts == etcd;
      cluster = (builtins.elemAt cis.spec.ingress 1).fromEntities;
      clusterEveryPort = !((builtins.elemAt cis.spec.ingress 1) ? toPorts);
      always = plain != null && plain.spec == cis.spec;
    };
    expected = {
      namespace = "kube-system";
      selector."k8s-app" = "clustermesh-apiserver";
      ranges = true;
      rangesOnEtcd = true;
      cluster = ["cluster"];
      clusterEveryPort = true;
      always = true;
    };
  };

  # specs/tailnet-services.md §5: the addresses are found at run time
  test_tailnetAccepted = {
    expr = let
      inherit ((mkEvaled {
        instances = {
          rke2 = {
            module.name = "rke2";
            module.input = "self";
            roles.server = {
              settings.network.tailnet = "net";
              machines.alpha.settings.clusterInit = true;
            };
          };
        };
      }).config.nixosConfigurations.alpha) config;
    in {
      refused = failedAssertion config "network.tailnet is not built for";
      inherit (config.services.rke2) nodeIP;
    };
    expected = {
      refused = false;
      nodeIP = null;
    };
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
        ;
      inherit (kubeClusterExport) network;
      meshPeers = kubeClusterExport.mesh.peers;
      meshExposure = kubeClusterExport.mesh.exposure;
      memberNames = builtins.attrNames kubeClusterExport.members;
      alphaMember = kubeClusterExport.members.alpha;
      poolNames = builtins.attrNames kubeClusterExport.pools;
      fabricPool = removeAttrs kubeClusterExport.pools.rke2-fabric ["blocks"];
    };
    expected = {
      schemaVersion = 1;
      name = "rke2";
      ciliumId = 1;
      meshPeers = null;
      # D60, D83: the internal LoadBalancer on the fabric VIP (offset 79).
      meshExposure = {
        vip4 = "172.16.1.79";
      };
      network = {
        podCIDRv4 = "10.1.0.0/16";
        podCIDRv6 = "fd10:1::/56";
        # the published pod block
        podMaskSizeV4 = 24;
        podMaskSizeV6 = 64;
        serviceCIDRv4 = "10.2.0.0/16";
        serviceCIDRv6 = "fd10:2::/112";
        # D49: the native-routing CIDRs, equal in one clan
        nativeRoutingCIDRv4 = "10.0.0.0/8";
        nativeRoutingCIDRv6 = "fd10::/16";
      };
      memberNames = [
        "alpha"
        "beta"
        "gamma"
      ];
      alphaMember = {
        ipv4 = null;
        server = true;
      };
      # DP-K21: no pool of node addresses; the fabric pool only
      poolNames = ["rke2-fabric"];
      fabricPool = {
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
      "machine=alpha"
      "role=server"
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

  # --- every member needs a fabric export (D76) ---------------------------------

  test_postureMissingMemberRejected = {
    expr = failedAssertion postureEvaled.config.nixosConfigurations.alpha.config "are no client of network.tailnet";
    expected = true;
  };

  # --- D16: one cluster per node, across distro services ---------------------

  test_nodeInTwoClustersCrossServiceThrows = {
    expr = !(builtins.tryEval (builtins.deepSeq dualClaimEvaled.config true)).success;
    expected = true;
  };

  # --- phase 5: BGP / fabric / BIRD (D9/D10/D19/D22) ---------------------------

  # D276: one BGP object set for every node; Cilium announces the public
  # pools to the FRR of its own node in one session for both families, and
  # listens on no port. Without a public pool there is none.
  test_bgpResourcesInBundle = {
    expr = let
      instance = builtins.head (poolFind "CiliumBGPClusterConfig" "rke2-node").spec.bgpInstances;
      peer = builtins.head instance.peers;
      config = (poolFind "CiliumBGPPeerConfig" "rke2-node").spec;
    in {
      asns = {
        local = instance.localASN;
        peer = peer.peerASN;
      };
      inherit (peer) peerAddress;
      listener = instance ? localPort;
      families = map (family: family.afi) config.families;
      inherit (config) timers gracefulRestart;
      announced =
        map (one: {
          inherit (one) advertisementType;
          pools = map (match: match.values) one.selector.matchExpressions;
        })
        (poolFind "CiliumBGPAdvertisement" "rke2-node").spec.advertisements;
      privateBlocks = (poolFind "CiliumLoadBalancerIPPool" "rke2-fabric").spec.blocks;
      withoutPool = lib.any (o: lib.hasPrefix "CiliumBGP" o.kind) bundleObjs;
    };
    expected = {
      asns = {
        local = 4200812391;
        peer = 4209999001;
      };
      peerAddress = "::1";
      listener = false;
      families = ["ipv4" "ipv6"];
      timers = {
        holdTimeSeconds = 9;
        keepAliveTimeSeconds = 3;
        connectRetryTimeSeconds = 5;
      };
      gracefulRestart = {
        enabled = true;
        restartTimeSeconds = 300;
      };
      announced = [
        {
          advertisementType = "Service";
          pools = [["web"]];
        }
      ];
      privateBlocks = [
        {cidr = "172.16.1.0/24";}
        {cidr = "fd11:1::/120";}
      ];
      withoutPool = false;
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

  # D9: the ASN of a node's own FRR is refused for Cilium: the session
  # between the two would be iBGP.
  test_bgpAsnCollisionRefused = {
    expr = map (settings: failedAssertion (poolEvaledWith settings) "would be iBGP, not eBGP") [{} {bgp.ciliumASN = 4209999001;}];
    expected = [false true];
  };

  # A local-router transport renders the pod-route BGP plane and the
  # private fabric pool (D9, D10).
  test_kubeClusterExportBgpFabric = {
    expr = {
      inherit (kubeClusterExport.bgp) ciliumAsn;
      noClusterIpFact = !(kubeClusterExport.bgp ? advertiseClusterIPs);
      inherit (kubeClusterExport) fabric;
      fabricPoolAbsent = !(kubeClusterExport.pools ? rke2-fabric);
    };
    expected = {
      ciliumAsn = 4200812391;
      noClusterIpFact = true;
      fabric = {
        ipv4Block = "172.16.1.0/24";
        ipv6Block = "fd11:1::/120";
      };
      fabricPoolAbsent = false;
    };
  };

  # --- ClusterMesh between two clusters of one tailnet (D60) ---------------

  test_clustermeshVips = {
    expr = {
      aExposure = (fakeExportOf "rke2-a").mesh.exposure;
      bExposure = (fakeExportOf "rke2-b").mesh.exposure;
    };
    expected = {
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
      # no peer: nothing is connected over the tailnet yet
      users = "users:\n";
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
          ? "kube-clustermesh-ca-fabric";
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

  # D69: NodePorts answer on the nodes' tailnet addresses only, never on
  # another address of a `devices` link.
  test_nodePortAddresses = {
    expr = fakeCiliumConfigData."nodeport-addresses";
    expected = "100.64.0.0/10,fd7a:115c:a1e0::/48";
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
  # SPEC.md D71: devices are rendered from facts. The default-route
  # link of every member joins the transport's links;
  # names come from netif, whatever each machine calls its link; a VPN
  # link never joins.
  test_d71RenderedDevices = {
    expr = lib.splitString " " d71Devices;
    expected = [
      "tailscale0"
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
      agents = findObj "DaemonSet" "cilium";
      guard = alphaTransport.systemd.services."rke2-rke2-init-guard";
    in {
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
    expr = failedAssertion d71Vpn.config.nixosConfigurations.alpha.config "'wg9' is a VPN link";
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
      server = ["api" "supervisor" "kubelet" "hubble" "cilium-health" "etcd"];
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
      api = lib.hasInfix "ip saddr { 100.64.0.0/10, 10.1.0.0/16 } tcp dport { 6443 } accept" server;
      api6 = lib.hasInfix "ip6 saddr { fd7a:115c:a1e0::/48, fd10:1::/56 } tcp dport { 6443 } accept" server;
      supervisor = lib.hasInfix "ip saddr { 100.64.0.0/10 } tcp dport { 9345 } accept" server;
      kubelet = lib.hasInfix "ip saddr { 100.64.0.0/10 } tcp dport { 10250 } accept" server;
      health = lib.hasInfix "ip saddr { 100.64.0.0/10 } tcp dport { 4240 } accept" server;
      etcd = lib.hasInfix "ip saddr { 100.64.0.0/10 } tcp dport { 2379, 2380 } accept" server;
      noFront = !(lib.hasInfix "7443" server || lib.hasInfix "8443" server || lib.hasInfix "7443" agent || lib.hasInfix "8443" agent);
      no2381 = !(lib.hasInfix "2381" server);
      agentNoApi = !(lib.hasInfix "6443" agent || lib.hasInfix "2379" agent || lib.hasInfix "9345" agent);
      agentKubelet = lib.hasInfix "ip saddr { 100.64.0.0/10 } tcp dport { 10250 } accept" agent;
      guard = lib.hasInfix ''iifname { "tailscale0", "lxc*", "cilium*" } ip saddr'' agent;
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
    expr = lib.hasInfix "ip saddr { 100.64.0.0/10, 10.1.0.0/16 } tcp dport { 10250 } accept" rules;
    expected = true;
  };

  # L1 (specs/kube.md): a pod or Service address is reached only over the
  # tailnet, the pod links and loopback; any other link is dropped and
  # counted.
  test_kubeIngressTable = let
    content = gammaTransport.networking.nftables.tables."kube-rke2".content;
  in {
    expr = {
      hook = lib.hasInfix "type filter hook prerouting priority raw; policy accept;" content;
      inside = lib.hasInfix ''iifname { "tailscale0", "lo", "cilium*", "lxc*" } accept'' content;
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
      beaconRow = lib.hasInfix "ip saddr { 100.64.0.0/10 } tcp dport { 9443 } accept" gammaTransport.networking.firewall.extraInputRules;
    };
    expected = {
      afterFabric = true;
      INIT_GUARD_PEERS = "";
      INIT_GUARD_BEACON_PORT = "9443";
      INIT_GUARD_FOUND = "/var/lib/rancher/rke2/server/allow-new-cluster-rke2";
      INIT_GUARD_REJOIN_MARK = "/var/lib/rancher/rke2/server/rejoin-rke2";
      INIT_GUARD_REJOIN_DROPIN = "/etc/rancher/rke2/config.yaml.d/90-rejoin-rke2.yaml";
      INIT_GUARD_JOIN_URL = "https://kubeapi-rke2.clan:8443";
      onInitOnly = true;
      beacon = ["[::]:9443" "[::]:9443"];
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
              network.tailnet = tailnet;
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
