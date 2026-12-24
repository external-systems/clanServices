# nix-unit tests of `site` (specs/site.md §9): the exports of the kinds
# `lan` and `hcloud` and every evaluation check of §7 that is built, the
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
    # more settings of the cluster
    extra ? {},
  }: let
    settings =
      {
        inherit network;
        cilium.id = id;
      }
      // extra;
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

  # --- a site of kind `hcloud` ----------------------------------------
  # A provider's private network 10.0.0.0/8 with the node subnet
  # 10.0.0.0/24 (IPv4 only, MTU 1450, a /32 per machine and a route to
  # the network by the provider's gateway), and a public card with a /32
  # and a routed /64 per machine (documentation ranges).
  cloudNumber = host;
  cloudPrivate = name: {
    interface = "eth2";
    static.ipv4 = ["10.0.0.${toString cloudNumber.${name}}/32"];
    mtu = 1450;
    routes = [
      {
        destination = "10.0.0.0/8";
        gateway = "10.0.0.1";
        onLink = true;
      }
    ];
    ra = false;
  };
  cloudPublic = name: {
    interface = "eth1";
    static = {
      ipv4 = ["198.51.100.${toString cloudNumber.${name}}/32"];
      ipv6 = ["2001:db8:${toString cloudNumber.${name}}::1/64"];
    };
    gateway = {
      ipv4 = "198.51.100.1";
      ipv6 = "fe80::1";
      onLink = true;
    };
    ra = false;
  };
  cloudLinks = name: {
    private = cloudPrivate name;
    public = cloudPublic name;
  };
  # links: { <machine> = { private; public; }; }
  cloudNet = links: {
    module.name = "netif";
    module.input = "self";
    roles.default.machines = lib.mapAttrs (_: value: {settings.links = value;}) links;
  };
  cloudNetOf = names: cloudNet (lib.genAttrs names cloudLinks);
  cloudSettings = {
    kind = "hcloud";
    links = {
      node = "private";
      public = "public";
    };
    network4 = "10.0.0.0/8";
  };
  cloudPlain = mkEvaled {
    instances = {
      net = cloudNetOf ["alpha" "beta" "mon"];
      home = site {
        nodes = ["alpha" "beta"];
        hosts = ["mon"];
        settings = cloudSettings;
      };
    };
  };
  # one machine, its links changed
  cloudWithLinks = change:
    mkEvaled {
      instances = {
        net = cloudNet {alpha = change (cloudLinks "alpha");};
        home = site {
          nodes = ["alpha"];
          settings = cloudSettings;
        };
      };
    };
  cloudWithSettings = settings:
    mkEvaled {
      instances = {
        net = cloudNetOf ["alpha"];
        home = site {
          nodes = ["alpha"];
          inherit settings;
        };
      };
    };
  cloudKube = {
    links ? lib.genAttrs ["alpha" "beta" "mon"] cloudLinks,
    network ? {},
    settings ? cloudSettings,
    # more settings of the cluster
    extra ? {},
  }:
    mkEvaled {
      instances = {
        net = cloudNet links;
        home = site {
          nodes = ["alpha" "beta"];
          hosts = ["mon"];
          inherit settings;
        };
        k3s = cluster {
          network = {site = "home";} // network;
          inherit extra;
        };
      };
    };
  onCloud = cloudKube {};
  cloudAlpha = configOf onCloud "alpha";
  cloudBeta = configOf onCloud "beta";
  cloudObjects = builtins.fromJSON cloudAlpha.clan.kubeClusters.k3s.bundleJson;
  cloudCilium = (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null cloudObjects).data;
  cloudKinds = lib.unique (map (o: o.kind) cloudObjects);
  podBlocksUnit = config: config.systemd.services.k3s-k3s-pod-blocks or null;
  cloudAlphaPlain = configOf cloudPlain "alpha";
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

  # --- §4.1: the export of an `hcloud` site ----------------------------

  # the private address and the public one of the routed /64; both
  # cards with their MTU; the network's range as the range whose senders
  # are true; the /64 the IPv6 pod block is cut from
  test_hcloudExportNode = {
    expr = transportOf cloudPlain "node" "alpha";
    expected = {
      schemaVersion = 2;
      ipv4 = "10.0.0.11";
      ipv6 = "2001:db8:11::1";
      asn = null;
      endpoint = "2001:db8:11::1";
      interfaces = {
        eth1.mtu = 1500;
        eth2.mtu = 1450;
      };
      directRoutingDevice = "eth2";
      insideRanges = ["10.0.0.0/8"];
      access = "member";
      site = {
        kind = "hcloud";
        role = "node";
        prefix6 = "2001:db8:11::/64";
      };
    };
  };

  test_hcloudExportHost = {
    expr = let
      export = transportOf cloudPlain "host" "mon";
    in {
      inherit (export) ipv4 ipv6 access;
      inherit (export.site) kind role;
    };
    expected = {
      ipv4 = "10.0.0.19";
      ipv6 = "2001:db8:19::1";
      access = "member";
      kind = "hcloud";
      role = "host";
    };
  };

  test_hcloudConfigClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map (configOf cloudPlain) ["alpha" "beta" "mon"]);

  # the rule of D170, as the nodes and the suite's prediction read it
  test_podBlockRule = {
    expr = {
      block = kube.podBlocks.ofNode {
        podRange4 = "10.1.0.0/16";
        ipv4 = "10.0.0.11";
        prefix6 = "2001:db8:11::/64";
      };
      # a host part the range cannot hold
      small =
        (kube.podBlocks.ofNode {
          podRange4 = "10.1.0.0/20";
          ipv4 = "10.0.0.200";
          prefix6 = "2001:db8:11::/64";
        }).fits;
      # a range smaller than one block
      tiny =
        (kube.podBlocks.ofNode {
          podRange4 = "10.1.0.0/25";
          ipv4 = "10.0.0.0";
          prefix6 = "2001:db8:11::/64";
        }).fits;
      prefix = kube.podBlocks.prefix6Of "2001:DB8:0:5:1:2:3:4";
    };
    expected = {
      block = {
        number = 11;
        fits = true;
        ipv4 = "10.1.11.0/24";
        ipv6 = "2001:db8:11:0:1::/80";
      };
      small = false;
      tiny = false;
      prefix = "2001:db8:0:5::/64";
    };
  };

  # --- §7: the checks of an `hcloud` site -----------------------------

  # "`hcloud` links": no public link named
  test_hcloudNeedsPublicLink = {
    expr = let
      evaled = cloudWithSettings (cloudSettings // {links.node = "private";});
    in {
      refused = failed (configOf evaled "alpha") "an `hcloud` site names its public link";
      exported = (transportOf evaled "node" "alpha") != null;
    };
    expected = {
      refused = true;
      exported = false;
    };
  };

  # ... one link named twice
  test_hcloudLinksDiffer = {
    expr = failed (configOf (cloudWithSettings (cloudSettings
      // {
        links = {
          node = "private";
          public = "private";
        };
      })) "alpha") "links.public and links.node name one link";
    expected = true;
  };

  # ... a public link netif does not declare
  test_hcloudPublicLinkMissing = {
    expr = failed (configOf (cloudWithLinks (links: {inherit (links) private;})) "alpha") "no netif instance of this machine declares a link named 'public' (links.public)";
    expected = true;
  };

  # ... a public link without a /64 (an IPv4-only card, and a /128)
  test_hcloudPublicNeedsSlash64 = {
    expr = {
      none = failed (configOf (cloudWithLinks (links: links // {public = links.public // {static = {inherit (links.public.static) ipv4;};};})) "alpha") "(links.public) has no static /64";
      host = failed (configOf (cloudWithLinks (links: lib.recursiveUpdate links {public.static.ipv6 = ["2001:db8:11::1/128"];})) "alpha") "(links.public) has no static /64";
    };
    expected = {
      none = true;
      host = true;
    };
  };

  test_hcloudNeedsNetwork4 = {
    expr = {
      unset = failed (configOf (cloudWithSettings (removeAttrs cloudSettings ["network4"])) "alpha") "an `hcloud` site names its network";
      wrong = failed (configOf (cloudWithSettings (cloudSettings // {network4 = "fd00::/64";})) "alpha") "is no IPv4 range";
    };
    expected = {
      unset = true;
      wrong = true;
    };
  };

  # "Static addresses": DHCP on either card, no IPv4 address on the
  # node link
  test_hcloudDhcpRefused = {
    expr = {
      node = failed (configOf (cloudWithLinks (links:
        links
        // {
          private = {
            interface = "eth2";
            dhcp.ipv4 = true;
          };
        })) "alpha") "the netif link 'private' takes its addresses by DHCP";
      noAddress = failed (configOf (cloudWithLinks (links:
        links
        // {
          private = removeAttrs links.private ["static" "routes"];
        })) "alpha") "the netif link 'private' has no static IPv4 address";
    };
    expected = {
      node = true;
      noAddress = true;
    };
  };

  # a node address the provider does not vouch for
  test_hcloudNodeOutsideNetwork4 = {
    expr = let
      evaled = cloudWithSettings (cloudSettings // {network4 = "10.9.0.0/16";});
    in {
      refused = failed (configOf evaled "alpha") "the node address 10.0.0.11 on 'private' lies outside network4 10.9.0.0/16";
      exported = (transportOf evaled "node" "alpha") != null;
    };
    expected = {
      refused = true;
      exported = false;
    };
  };

  # "`hcloud` size": a node subnet wider than a /24 (the host part would
  # no longer name one node); a /24 and the provider's /32 pass
  test_hcloudNodeSubnetTooWide = {
    expr = let
      with4 = address: configOf (cloudWithLinks (links: lib.recursiveUpdate links {private.static.ipv4 = [address];})) "alpha";
    in {
      wide = failed (with4 "10.0.0.11/23") "is in a subnet wider than a /24";
      slash24 = failed (with4 "10.0.0.11/24") "is in a subnet wider than a /24";
      slash32 = failed cloudAlphaPlain "is in a subnet wider than a /24";
    };
    expected = {
      wide = true;
      slash24 = false;
      slash32 = false;
    };
  };

  # two nodes with one host part, in two /24 of the network: one block
  test_hcloudSameHostPart = {
    expr = let
      evaled = mkEvaled {
        instances = {
          net = cloudNet {
            alpha = cloudLinks "alpha";
            beta = lib.recursiveUpdate (cloudLinks "beta") {private.static.ipv4 = ["10.0.7.11/32"];};
          };
          home = site {
            nodes = ["alpha" "beta"];
            settings = cloudSettings;
          };
        };
      };
    in {
      alpha = failed (configOf evaled "alpha") "host part 11: alpha (10.0.0.11), beta (10.0.7.11)";
      beta = failed (configOf evaled "beta") "share the host part of their address";
      # the control: the nodes of the plain site do not collide
      plain = failed cloudAlphaPlain "share the host part";
    };
    expected = {
      alpha = true;
      beta = true;
      plain = false;
    };
  };

  # a host is no node and writes no block: its host part is free
  test_hcloudHostSharesNoBlock = {
    expr = failed (configOf (mkEvaled {
        instances = {
          net = cloudNet {
            alpha = cloudLinks "alpha";
            mon = lib.recursiveUpdate (cloudLinks "mon") {private.static.ipv4 = ["10.0.7.11/32"];};
          };
          home = site {
            nodes = ["alpha"];
            hosts = ["mon"];
            settings = cloudSettings;
          };
        };
      })
      "alpha") "share the host part";
    expected = false;
  };

  # --- §4.2: a cluster on an `hcloud` site -----------------------------

  test_hcloudKubeConfigClean = (import ../../../tests/config-clean.nix {inherit lib;}) [cloudAlpha cloudBeta];

  # the `native` profile with the keys of an `hcloud` site: the provider
  # routes the blocks (no direct node routes), IPv6 pods are public (no
  # IPv6 masquerade); both cards are Cilium's, the MTU is the private
  # card's
  test_hcloudKubeCilium = {
    expr = {
      inherit
        (cloudCilium)
        ipam
        routing-mode
        auto-direct-node-routes
        enable-ipv6-masquerade
        enable-ipv4-masquerade
        k8s-require-ipv4-pod-cidr
        k8s-require-ipv6-pod-cidr
        devices
        direct-routing-device
        mtu
        nodeport-addresses
        ;
      podPool = lib.elem "CiliumPodIPPool" cloudKinds;
      bgp = builtins.filter (lib.hasPrefix "CiliumBGP") cloudKinds;
    };
    expected = {
      ipam = "kubernetes";
      routing-mode = "native";
      auto-direct-node-routes = "false";
      enable-ipv6-masquerade = "false";
      enable-ipv4-masquerade = "true";
      k8s-require-ipv4-pod-cidr = "true";
      k8s-require-ipv6-pod-cidr = "true";
      devices = "eth1 eth2";
      direct-routing-device = "eth2";
      # 16 under the private card's 1450 (DP-F16)
      mtu = "1434";
      nodeport-addresses = "10.0.0.11/32,2001:db8:11::1/128,10.0.0.12/32,2001:db8:12::1/128";
      podPool = false;
      bgp = [];
    };
  };

  # a pod keeps its address inside the provider's network and the
  # cluster's ranges, and leaves behind its node's address elsewhere
  test_hcloudKubeMasquerade = {
    expr = (builtins.fromJSON (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "ip-masq-agent") null cloudObjects).data.config).nonMasqueradeCIDRs;
    expected = ["10.0.0.0/8" "fd10::/16"];
  };

  # no allocator: the node writes its blocks (D148). The node address
  # is the private one and the public one of the /64.
  test_hcloudKubeDistroConfig = {
    expr = {
      inherit (cloudAlpha.clan.kubeClusters.k3s.renderedDistroConfig) cluster-cidr kubelet-arg kube-controller-manager-arg;
      # an agent has no controller manager
      agent = cloudBeta.clan.kubeClusters.k3s.renderedDistroConfig ? kube-controller-manager-arg;
      # the control: a `lan` site keeps Kubernetes' allocator
      lan = alpha.clan.kubeClusters.k3s.renderedDistroConfig ? kube-controller-manager-arg;
    };
    expected = {
      cluster-cidr = "10.1.0.0/16,fd10:1::/56";
      kubelet-arg = ["node-ip=10.0.0.11,2001:db8:11::1"];
      kube-controller-manager-arg = ["allocate-node-cidrs=false"];
      agent = false;
      lan = false;
    };
  };

  # the unit that writes the blocks, with exactly the two the rule
  # gives; a `lan` node has no such unit
  test_hcloudPodBlocksUnit = {
    expr = {
      alpha = builtins.fromJSON (podBlocksUnit cloudAlpha).environment.POD_BLOCKS;
      beta = builtins.fromJSON (podBlocksUnit cloudBeta).environment.POD_BLOCKS;
      inherit ((podBlocksUnit cloudAlpha)) after;
      lan = podBlocksUnit alpha;
    };
    expected = {
      alpha = ["10.1.11.0/24" "2001:db8:11:0:1::/80"];
      beta = ["10.1.12.0/24" "2001:db8:12:0:1::/80"];
      after = ["k3s.service"];
      lan = null;
    };
  };

  # the node firewall names the pods by the blocks they really hold:
  # IPv6 pods of an `hcloud` site are no part of the cluster's range
  test_hcloudKubePodSources = {
    expr = {
      # the API server's row takes the members and the pods
      api = lib.any (line: lib.all (part: lib.hasInfix part line) ["ip6 saddr" "6443" "2001:db8:11::1" "2001:db8:11:0:1::/80" "2001:db8:12:0:1::/80"]) (lib.splitString "\n" cloudAlpha.networking.firewall.extraInputRules);
      placeholder = lib.hasInfix "fd10:1::/56" cloudAlpha.networking.firewall.extraInputRules;
    };
    expected = {
      api = true;
      placeholder = false;
    };
  };

  # --- §6: the guards of a site (step 4) ------------------------------

  # In an `hcloud` site a family's true senders arrive on one card: the
  # IPv4 rows name the node link, the IPv6 rows the public link. On a
  # `lan` site (the control) both families name the node link.
  test_hcloudMatrixLinks = {
    expr = let
      rows = config: family: lib.filter (line: lib.hasInfix "${family} saddr" line && lib.hasInfix "accept" line) (lib.splitString "\n" config.networking.firewall.extraInputRules);
      onLinks = links: line: lib.hasPrefix ''iifname { ${lib.concatMapStringsSep ", " (name: ''"${name}"'') (links ++ ["lxc*" "cilium*"])} }'' line;
    in {
      v4 = lib.all (onLinks ["eth2"]) (rows cloudAlpha "ip");
      v6 = lib.all (onLinks ["eth1"]) (rows cloudAlpha "ip6");
      rows = rows cloudAlpha "ip" != [] && rows cloudAlpha "ip6" != [];
      lan = lib.all (onLinks ["eth1"]) (rows alpha "ip" ++ rows alpha "ip6");
    };
    expected = {
      v4 = true;
      v6 = true;
      rows = true;
      lan = true;
    };
  };

  # The source filter on a site's own links. `hcloud`: the public link;
  # no sender there is the private network, an IPv4 pod or this node's
  # own /64, and the other nodes' /64 are at home there. `lan`: the node
  # link; the other members and the pods are at home there, this node's
  # own address is not. A fabric (the control) filters no fabric link.
  test_siteSourceFilter = {
    expr = let
      filter = config: {
        inherit (config.clanServices.guards.sourceFilter) links allow;
        deny = lib.sort builtins.lessThan config.clanServices.guards.sourceFilter.deny;
      };
    in {
      cloud = filter cloudAlpha;
      lan = filter alpha;
      fabric = {inherit (filter (configOf onFabric "alpha")) links allow;};
    };
    expected = {
      cloud = {
        links = ["eth1"];
        allow.eth1 = ["2001:db8:12::/64"];
        deny = ["10.0.0.0/8" "10.0.0.11/32" "10.0.0.12/32" "10.1.0.0/16" "2001:db8:11:0:1::/80" "2001:db8:11::/64" "2001:db8:11::1/128" "2001:db8:12:0:1::/80" "2001:db8:12::1/128"];
      };
      lan = {
        links = ["eth1"];
        allow.eth1 = ["192.168.10.12/32" "fd00:10::12/128" "10.1.0.0/16" "fd10:1::/56"];
        deny = ["10.1.0.0/16" "192.168.10.11/32" "192.168.10.12/32" "fd00:10::11/128" "fd00:10::12/128" "fd10:1::/56"];
      };
      fabric = {
        links = [];
        allow = {};
      };
    };
  };

  # D151: the host policy of a node on a site, from the same rows as
  # its nftables input rules. A server's holds the API, etcd and the
  # kubelet; an agent's holds no server port.
  test_hostPolicyFromMatrix = {
    expr = let
      policy = config: config.clan.kubeClusters.k3s.hostPolicy;
      # the rules of the rows: every rule but the ones for every sender
      # (what the machine's own NixOS firewall opens, and ICMP echo)
      ports = config: lib.sort builtins.lessThan (lib.unique (lib.concatMap (rule: lib.concatMap (entry: map (port: port.port) entry.ports) (rule.toPorts or [])) (lib.filter (rule: (rule.fromEntities or []) != ["all"]) (policy config).spec.ingress)));
      open = config: lib.filter (rule: (rule.fromEntities or []) == ["all"]) (policy config).spec.ingress;
      heads = config: port: lib.concatMap (rule: lib.optionals (lib.any (entry: lib.any (item: item.port == port) entry.ports) (rule.toPorts or [])) (rule.fromEntities or (map (_: "pods") (rule.fromEndpoints or [])))) (policy config).spec.ingress;
      inNft = config: port: lib.hasInfix port config.networking.firewall.extraInputRules;
    in {
      inherit ((policy cloudAlpha)) kind;
      inherit ((policy cloudAlpha).metadata) name;
      inherit ((policy cloudAlpha).spec) nodeSelector;
      server = ports cloudAlpha;
      agent = ports cloudBeta;
      # every port of the policy is a port of the nftables rows
      same = lib.all (inNft cloudAlpha) (ports cloudAlpha) && lib.all (inNft cloudBeta) (ports cloudBeta);
      api = heads cloudAlpha "6443";
      etcd = heads cloudAlpha "2379";
      hubble = heads cloudAlpha "4244";
      # ICMP echo of both families passes from every sender
      echo = map (field: field.type) (lib.concatMap (rule: lib.concatMap (entry: entry.fields) (rule.icmps or [])) (open cloudAlpha));
      lan = (policy alpha).metadata.name;
      fabric = policy (configOf onFabric "alpha");
    };
    expected = {
      kind = "CiliumClusterwideNetworkPolicy";
      name = "clan-host-firewall";
      nodeSelector = {};
      server = ["10250" "2379" "2380" "4240" "4244" "6443" "9443"];
      agent = ["10250" "4240" "4244" "9443"];
      same = true;
      echo = [8 128];
      api = ["host" "remote-node" "pods"];
      etcd = ["host" "remote-node"];
      hubble = ["pods"];
      lan = "clan-host-firewall";
      fabric = null;
    };
  };

  # D173: the mode. `audit` (the default) and `enforce` load the policy
  # file and keep the host endpoint's audit option; `off` renders
  # neither. A cluster on a fabric has none of it.
  test_hostPolicyMode = {
    expr = let
      of = config: {
        unit = let
          unit = config.systemd.services.k3s-k3s-host-policy-mode or null;
        in
          if unit == null
          then null
          else lib.last (lib.splitString " " unit.serviceConfig.ExecStart);
        file = lib.hasInfix "clan-host-firewall.yaml" config.systemd.services.k3s-k3s-static-policies.script;
        policy = config.clan.kubeClusters.k3s.hostPolicy != null;
      };
      withMode = mode: of (configOf (cloudKube {extra.firewall.hostPolicy = mode;}) "alpha");
    in {
      default = of cloudAlpha;
      enforce = withMode "enforce";
      off = withMode "off";
      fabric = of (configOf onFabric "alpha");
    };
    expected = {
      default = {
        unit = "audit";
        file = true;
        policy = true;
      };
      enforce = {
        unit = "enforce";
        file = true;
        policy = true;
      };
      off = {
        unit = null;
        file = false;
        policy = false;
      };
      fabric = {
        unit = null;
        file = false;
        policy = false;
      };
    };
  };

  # a block the cluster's range does not hold
  test_hcloudBlockOutsideRange = {
    expr = failed (configOf (cloudKube {
        network = {
          podCIDRv4 = "10.1.0.0/21";
          podCIDRv6 = "fd10:1::/56";
        };
      })
      "alpha") "takes block number 11 of the IPv4 pod range 10.1.0.0/21, and the range does not hold it";
    expected = true;
  };

  # a pod range the provider's network does not cover
  test_hcloudPodRangeOutsideNetwork = {
    expr = let
      narrow = lib.mapAttrs (_: links:
        lib.recursiveUpdate links {
          private.routes = [
            {
              destination = "10.0.0.0/16";
              gateway = "10.0.0.1";
              onLink = true;
            }
          ];
        }) (lib.genAttrs ["alpha" "beta" "mon"] cloudLinks);
    in
      failed (configOf (cloudKube {
          links = narrow;
          settings = cloudSettings // {network4 = "10.0.0.0/16";};
        })
        "alpha") "the IPv4 pod range 10.1.0.0/16 lies outside the site's network (10.0.0.0/16)";
    expected = true;
  };

  # the control of the two: the plain cluster passes both
  test_hcloudBlocksAccepted = {
    expr = {
      outsideRange = failed cloudAlpha "does not hold it";
      outsideNetwork = failed cloudAlpha "lies outside the site's network";
      sameBlock = failed cloudAlpha "compute one IPv4 pod block";
      # a private node address is inside the range pods keep their
      # address toward, on purpose: the provider routes the answer
      underlay = failed cloudAlpha "the range Cilium never masquerades";
    };
    expected = {
      outsideRange = false;
      outsideNetwork = false;
      sameBlock = false;
      underlay = false;
    };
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
