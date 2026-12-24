# nix-unit tests of `site` (specs/site.md §9): the export of kind `lan`
# and every evaluation check of §7 that applies to a `lan` site, the
# cluster's side included (a cluster on a site is the k3s module here).
{
  module,
  clanLib,
  exportInterfaces,
  lib,
  self,
  ...
}: let
  kube = import ../../../lib/kube-cluster {inherit lib;};

  machineConfigs = lib.genAttrs ["alpha" "beta" "gamma" "mon"] (_: {
    nixpkgs.hostPlatform = "x86_64-linux";
  });

  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      # the k3s fixtures: the public vars a cluster's evaluation reads
      directory = ../../k3s/tests/fixtures;
      exportInterfaces =
        exportInterfaces
        // {
          kube_cluster = ../../../lib/kube-cluster/kube-cluster-interface.nix;
          router = ../../router/router-interface.nix;
          fabric_origin = ../../routed-fabric/fabric-origin-interface.nix;
        };
      imports = [kube.fleetChecksModule];
      modules = {
        site = module;
        fake-transport = ../../../tests/fake-transport.nix;
        inherit (self.clan.modules) netif k3s;
      };
      machines = machineConfigs;
      inherit inventory;
    };

  # The LAN: 192.168.10.0/24 and fd00:10::/64, outside the clusters'
  # native-routing ranges (10.0.0.0/8, fd10::/16).
  host = {
    alpha = 11;
    beta = 12;
    gamma = 13;
    mon = 19;
  };
  link = name: {
    interface = "eth1";
    static = {
      ipv4 = ["192.168.10.${toString host.${name}}/24"];
      ipv6 = ["fd00:10::${toString host.${name}}/64"];
    };
    ra = false;
  };
  lan = links: {
    module.name = "netif";
    module.input = "self";
    roles.default.machines = lib.mapAttrs (_: value: {settings.links.lan = value;}) links;
  };
  lanOf = names: lan (lib.genAttrs names link);

  siteSettings = {
    kind = "lan";
    links.node = "lan";
  };
  site = {
    nodes,
    hosts ? [],
    settings ? siteSettings,
  }: {
    module.name = "site";
    module.input = "self";
    roles =
      {
        node = {
          inherit settings;
          machines = lib.genAttrs nodes (_: {});
        };
      }
      // lib.optionalAttrs (hosts != []) {
        host = {
          inherit settings;
          machines = lib.genAttrs hosts (_: {});
        };
      };
  };

  cluster = {
    network,
    server ? "alpha",
    agents ? ["beta"],
    id ? 1,
  }: let
    settings = {
      inherit network;
      cilium.id = id;
    };
  in {
    module.name = "k3s";
    module.input = "self";
    roles.server = {
      inherit settings;
      machines.${server}.settings.clusterInit = true;
    };
    roles.agent = {
      inherit settings;
      machines = lib.genAttrs agents (_: {});
    };
  };

  transportOf = evaled: role: machineName:
    (clanLib.getExport {
        serviceName = "site";
        instanceName = "home";
        roleName = role;
        inherit machineName;
      }
      evaled.config.exports).node_transport;

  configOf = evaled: name: evaled.config.nixosConfigurations.${name}.config;
  failed = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  # the verdicts of a machine's assertions, not their messages (a passing
  # assertion's message need not evaluate)
  throws = config: !(builtins.tryEval (builtins.deepSeq (map (item: item.assertion) config.assertions) true)).success;

  # --- the site alone -------------------------------------------------
  plain = mkEvaled {
    instances = {
      lan = lanOf ["alpha" "beta" "mon"];
      home = site {
        nodes = ["alpha" "beta"];
        hosts = ["mon"];
      };
    };
  };

  withLink = value:
    mkEvaled {
      instances = {
        lan = lan {alpha = value;};
        home = site {nodes = ["alpha"];};
      };
    };
  withSettings = settings:
    mkEvaled {
      instances = {
        lan = lanOf ["alpha"];
        home = site {
          nodes = ["alpha"];
          inherit settings;
        };
      };
    };

  # --- a cluster on the site ------------------------------------------
  onSite = mkEvaled {
    instances = {
      lan = lanOf ["alpha" "beta" "mon"];
      home = site {
        nodes = ["alpha" "beta"];
        hosts = ["mon"];
      };
      k3s = cluster {network.site = "home";};
    };
  };
  alpha = configOf onSite "alpha";
  objects = builtins.fromJSON alpha.clan.kubeClusters.k3s.bundleJson;
  ciliumConfig = (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null objects).data;
  kinds = lib.unique (map (o: o.kind) objects);

  # the same cluster on a fabric: what must not change
  onFabric = mkEvaled {
    instances = {
      mesh = {
        module.name = "fake-transport";
        module.input = "self";
        roles.node.machines = {
          alpha.settings = {
            ipv4 = "192.168.77.1";
            ipv6 = "fd00:77::1";
            asn = 4258224172;
          };
          beta.settings = {
            ipv4 = "192.168.77.2";
            ipv6 = "fd00:77::2";
            asn = 4258224173;
          };
        };
      };
      k3s = cluster {network.fabric = "mesh";};
    };
  };
  fabricObjects = builtins.fromJSON (configOf onFabric "alpha").clan.kubeClusters.k3s.bundleJson;
  fabricConfig = (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null fabricObjects).data;

  kubeWith = instances:
    mkEvaled {
      instances =
        {
          lan = lanOf ["alpha" "beta" "gamma" "mon"];
          home = site {
            nodes = ["alpha" "beta"];
            hosts = ["mon"];
          };
        }
        // instances;
    };
in {
  # --- §4.1: the export of a `lan` site -------------------------------

  test_exportNode = {
    expr = transportOf plain "node" "alpha";
    expected = {
      schemaVersion = 2;
      ipv4 = "192.168.10.11";
      ipv6 = "fd00:10::11";
      asn = null;
      endpoint = "192.168.10.11";
      interfaces.eth1.mtu = 1500;
      directRoutingDevice = "eth1";
      insideRanges = [];
      access = "member";
      site = {
        kind = "lan";
        role = "node";
        prefix6 = null;
      };
    };
  };

  test_exportHost = {
    expr = let
      export = transportOf plain "host" "mon";
    in {
      inherit (export) ipv4 ipv6 access schemaVersion;
      inherit (export.site) role;
    };
    expected = {
      ipv4 = "192.168.10.19";
      ipv6 = "fd00:10::19";
      access = "member";
      schemaVersion = 2;
      role = "host";
    };
  };

  # the MTU is netif's: the path MTU, else the link's, else Ethernet's
  test_mtuFromNetif = {
    expr = map (value: (transportOf (withLink (link "alpha" // value)) "node" "alpha").interfaces.eth1.mtu) [
      {}
      {mtu = 9000;}
      {
        mtu = 9000;
        pathMtu = 1400;
      }
    ];
    expected = [1500 9000 1400];
  };

  # a link-local address is no node address
  test_linkLocalIsNoNodeAddress = {
    expr = failed (configOf (withLink (link "alpha" // {static.ipv6 = ["fe80::1/64"];})) "alpha") "no static IPv6 address that is not link-local";
    expected = true;
  };

  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map (configOf plain) ["alpha" "beta" "mon"]);

  # the whole export tree evaluates (the clan CLI deep-evaluates it)
  test_exportsDeepEval = {
    expr = builtins.deepSeq plain.config.exports true;
    expected = true;
  };

  # --- §7: one site per machine ---------------------------------------

  test_oneSitePerMachine = {
    expr = failed (configOf (mkEvaled {
        instances = {
          lan = lanOf ["alpha"];
          home = site {nodes = ["alpha"];};
          office = site {nodes = ["alpha"];};
        };
      })
      "alpha") "is a member of 2 sites";
    expected = true;
  };

  # --- §7: static addresses -------------------------------------------

  test_dhcpRefused = {
    expr = failed (configOf (withLink {
        interface = "eth1";
        dhcp.ipv4 = true;
        static.ipv6 = ["fd00:10::11/64"];
        ra = false;
      })
      "alpha") "takes its addresses by DHCP";
    expected = true;
  };

  test_missingFamilyRefused = {
    expr = let
      without = family: configOf (withLink (lib.recursiveUpdate (link "alpha") {static.${family} = [];})) "alpha";
    in {
      v4 = failed (without "ipv4") "no static IPv4 address";
      v6 = failed (without "ipv6") "no static IPv6 address";
      # ... and such a machine exports no transport
      exported = (transportOf (withLink (lib.recursiveUpdate (link "alpha") {static.ipv4 = [];})) "node" "alpha") != null;
    };
    expected = {
      v4 = true;
      v6 = true;
      exported = false;
    };
  };

  test_missingLinkRefused = {
    expr = failed (configOf (withSettings (siteSettings // {links.node = "wan";})) "alpha") "declares a link named 'wan'";
    expected = true;
  };

  # --- what is not built yet stops the evaluation ---------------------

  test_hcloudNotBuilt = {
    expr = let
      evaled = withSettings {
        kind = "hcloud";
        links = {
          node = "lan";
          public = "lan";
        };
        network4 = "10.0.0.0/16";
      };
    in {
      refused = failed (configOf evaled "alpha") "kind `hcloud` is not built yet";
      exported = (transportOf evaled "node" "alpha") != null;
    };
    expected = {
      refused = true;
      exported = false;
    };
  };

  test_gatewayNotBuilt = {
    expr = failed (configOf (mkEvaled {
        instances = {
          lan = lanOf ["alpha"];
          home = lib.recursiveUpdate (site {nodes = ["alpha"];}) {roles.gateway.machines.alpha.settings = siteSettings;};
        };
      })
      "alpha") "the role `gateway`, which is not built yet";
    expected = true;
  };

  test_lanTakesNoCloudSettings = {
    expr = {
      public = failed (configOf (withSettings (lib.recursiveUpdate siteSettings {links.public = "lan";})) "alpha") "a `lan` site has no public link";
      network4 = failed (configOf (withSettings (siteSettings // {network4 = "192.168.10.0/24";})) "alpha") "a `lan` site sets no network4";
    };
    expected = {
      public = true;
      network4 = true;
    };
  };

  test_settingsAreTheSites = {
    expr = failed (configOf (mkEvaled {
        instances = {
          lan = lan {
            alpha = link "alpha";
            mon = link "mon";
          };
          home = {
            module.name = "site";
            module.input = "self";
            roles.node = {
              settings = siteSettings;
              machines.alpha = {};
            };
            roles.host.machines.mon.settings = siteSettings // {links.node = "other";};
          };
        };
      })
      "alpha") "must be the same on every machine";
    expected = true;
  };

  test_nodeAndHostRefused = {
    expr = failed (configOf (mkEvaled {
        instances = {
          lan = lanOf ["alpha"];
          home = site {
            nodes = ["alpha"];
            hosts = ["alpha"];
          };
        };
      })
      "alpha") "holds the roles `node` and `host`";
    expected = true;
  };

  # --- §4.2: a cluster on the site ------------------------------------

  test_kubeConfigClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map (configOf onSite) ["alpha" "beta"]);

  # the `native` profile with the keys of a `lan` site; devices and the
  # MTU from the node link
  test_kubeCiliumNative = {
    expr = {
      inherit
        (ciliumConfig)
        ipam
        routing-mode
        auto-direct-node-routes
        enable-ipv6-masquerade
        enable-ipv4-masquerade
        k8s-require-ipv4-pod-cidr
        k8s-require-ipv6-pod-cidr
        enable-host-firewall
        policy-audit-mode
        devices
        direct-routing-device
        mtu
        nodeport-addresses
        ;
    };
    expected = {
      ipam = "kubernetes";
      routing-mode = "native";
      auto-direct-node-routes = "true";
      enable-ipv6-masquerade = "true";
      enable-ipv4-masquerade = "true";
      k8s-require-ipv4-pod-cidr = "true";
      k8s-require-ipv6-pod-cidr = "true";
      enable-host-firewall = "true";
      policy-audit-mode = "false";
      devices = "eth1";
      direct-routing-device = "eth1";
      # 16 under the link (DP-F16)
      mtu = "1484";
      nodeport-addresses = "192.168.10.11/32,fd00:10::11/128,192.168.10.12/32,fd00:10::12/128";
    };
  };

  # no pod pool (Kubernetes IPAM) and no BGP object (no FRR on a node);
  # the LoadBalancer pools stay
  test_kubeNoPodPoolNoBgp = {
    expr = {
      podPool = lib.elem "CiliumPodIPPool" kinds;
      bgp = builtins.filter (lib.hasPrefix "CiliumBGP") kinds;
      lbPool = lib.elem "CiliumLoadBalancerIPPool" kinds;
    };
    expected = {
      podPool = false;
      bgp = [];
      lbPool = true;
    };
  };

  # a pod keeps its address toward the cluster's native ranges only: the
  # LAN and the internet see the node (D134)
  test_kubeMasquerade = {
    expr = (builtins.fromJSON (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "ip-masq-agent") null objects).data.config).nonMasqueradeCIDRs;
    expected = ["10.0.0.0/8" "fd10::/16"];
  };

  # the node's flags: both families of the cluster's ranges reach
  # Kubernetes' allocator (D170), the node address is the LAN's
  test_kubeDistroConfig = {
    expr = {
      inherit (alpha.clan.kubeClusters.k3s.renderedDistroConfig) cluster-cidr kubelet-arg;
    };
    expected = {
      cluster-cidr = "10.1.0.0/16,fd10:1::/56";
      kubelet-arg = ["node-ip=192.168.10.11,fd00:10::11"];
    };
  };

  # the guards: the node link is the inside link; no FRR, no fabric
  test_kubeGuards = {
    expr = {
      inherit (alpha.clanServices.guards.forward) groups;
      guardLinks = alpha.clanServices.guards.sourceFilter.guard.links;
      frr = alpha.services.frr.bgpd.enable or false;
      matrix = lib.hasInfix ''iifname { "eth1", "lxc*", "cilium*" } ip saddr { 192.168.10.11, 192.168.10.12 }'' alpha.networking.firewall.extraInputRules;
    };
    expected = {
      groups = {
        fabric = ["eth1"];
        outside = [];
        pods = ["cilium*" "lxc*"];
      };
      guardLinks = ["eth1"];
      frr = false;
      matrix = true;
    };
  };

  test_kubeExportNamesTheSite = {
    expr = let
      export =
        (clanLib.getExport {
            serviceName = "k3s";
            instanceName = "k3s";
            roleName = "server";
            machineName = "alpha";
          }
          onSite.config.exports).kube_cluster;
    in {
      inherit (export.network) site fabric;
      members = lib.mapAttrs (_: member: member.ipv4) export.members;
    };
    expected = {
      site = "home";
      fabric = null;
      members = {
        alpha = "192.168.10.11";
        beta = "192.168.10.12";
      };
    };
  };

  # the fabric path keeps its profile
  test_fabricProfileUnchanged = {
    expr = {
      inherit (fabricConfig) ipam auto-direct-node-routes;
      hostFirewall = fabricConfig.enable-host-firewall or "false";
      podPool = lib.any (o: o.kind == "CiliumPodIPPool") fabricObjects;
      bgp = lib.any (o: o.kind == "CiliumBGPClusterConfig") fabricObjects;
    };
    expected = {
      ipam = "multi-pool";
      auto-direct-node-routes = "false";
      hostFirewall = "false";
      podPool = true;
      bgp = true;
    };
  };

  # --- §7: not both transports ----------------------------------------

  test_notBothTransports = {
    expr = let
      both = kubeWith {
        k3s = cluster {
          network = {
            site = "home";
            fabric = "home";
          };
        };
      };
      neither = kubeWith {k3s = cluster {network = {};};};
    in {
      both = failed (configOf both "alpha") "a cluster names a site or a fabric, exactly one";
      neither = failed (configOf neither "alpha") "a cluster names a site or a fabric, exactly one";
    };
    expected = {
      both = true;
      neither = true;
    };
  };

  # a site named as a fabric, and a fabric named as a site, do not
  # evaluate: the schema version says which a transport is
  test_transportKindIsChecked = {
    expr = {
      siteAsFabric = throws (configOf (kubeWith {k3s = cluster {network.fabric = "home";};}) "alpha");
      fabricAsSite =
        throws
        (configOf (mkEvaled {
          instances =
            onFabric.config.inventory.instances
            // {
              k3s = cluster {network.site = "mesh";};
            };
        }) "alpha");
      # the controls: each named as what it is
      site = throws alpha;
      fabric = throws (configOf onFabric "alpha");
    };
    expected = {
      siteAsFabric = true;
      fabricAsSite = true;
      site = false;
      fabric = false;
    };
  };

  # --- §7: the whole cluster in one site ------------------------------

  test_memberOutsideTheSite = {
    # gamma has the link and no role in the site
    expr = failed (configOf (kubeWith {
      k3s = cluster {
        network.site = "home";
        agents = ["beta" "gamma"];
      };
    }) "alpha") "no node_transport export from network.site";
    expected = true;
  };

  test_memberIsHostOfTheSite = {
    expr =
      throws
      (configOf (kubeWith {
        k3s = cluster {
          network.site = "home";
          agents = ["beta" "mon"];
        };
      }) "alpha");
    expected = true;
  };

  # --- §7: one cluster per site ---------------------------------------

  test_oneClusterPerSite = {
    # a fleet check (clan.checks): the clan does not evaluate
    expr = let
      clusters = second: {
        k3s-a = cluster {
          network.site = "home";
          agents = [];
        };
        k3s-b = cluster {
          network.site = second;
          server = "beta";
          agents = [];
          id = 2;
        };
      };
      evaluates = evaled: (builtins.tryEval (builtins.deepSeq (map (item: item.assertion) (configOf evaled "alpha").assertions) true)).success;
    in {
      oneSite = evaluates (kubeWith (clusters "home"));
      # the control: the second cluster on a site of its own
      twoSites = evaluates (mkEvaled {
        instances =
          {
            lan = lanOf ["alpha" "beta"];
            home = site {nodes = ["alpha"];};
            office = site {nodes = ["beta"];};
          }
          // clusters "office";
      });
    };
    expected = {
      oneSite = false;
      twoSites = true;
    };
  };

  # --- §7: ranges differ (inside one site) ----------------------------

  # a node address inside the range pods keep their address toward:
  # the LAN's other machines could not answer a pod
  test_nodeAddressInsideNativeRange = {
    expr = failed (configOf (mkEvaled {
        instances = {
          lan = lan (lib.genAttrs ["alpha" "beta"] (name: link name // {static.ipv4 = ["10.0.1.${toString host.${name}}/24"];}));
          home = site {nodes = ["alpha" "beta"];};
          k3s = cluster {network.site = "home";};
        };
      })
      "alpha") "is inside 10.0.0.0/8, the range Cilium never masquerades";
    expected = true;
  };
}
