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
          tailnet = ../../../lib/tailnet-interface.nix;
          router = ../../router/router-interface.nix;
          fabric_origin = ../../routed-fabric/fabric-origin-interface.nix;
          floating_ip = ../../floating-ip/floating-ip-interface.nix;
        };
      imports = [kube.fleetChecksModule];
      modules = {
        site = module;
        fake-transport = ../../../tests/fake-transport.nix;
        inherit (self.clan.modules) netif k3s edge floating-ip;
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

  # --- `edge` on an `hcloud` site (§10 step 5) -------------------------
  # Both nodes are border and backend; the uplink is the public card.
  # The entry is a floating IPv4 address and a part of a floating /64.
  entry4 = "203.0.113.16/28";
  entry6 = "2001:db8:f::100/120";
  edgeInstance = {
    borders ? ["alpha" "beta"],
    backends ? ["alpha" "beta"],
    settings ? {},
    backendSettings ? {},
  }: {
    module.name = "edge";
    module.input = "self";
    roles =
      {
        border = {
          settings =
            {
              uplink = "eth1";
              gateway4 = "198.51.100.1";
              gateway6 = "fe80::1";
              entries.web = {
                kind = "floating";
                addresses = [entry4 entry6];
              };
            }
            // settings;
          machines = lib.genAttrs borders (_: {});
        };
      }
      // lib.optionalAttrs (backends != []) {
        backend = {
          settings = backendSettings;
          machines = lib.genAttrs backends (_: {});
        };
      };
  };
  cloudEdgeWith = edgeArgs:
    mkEvaled {
      instances = {
        net = cloudNetOf ["alpha" "beta" "mon"];
        home = site {
          nodes = ["alpha" "beta"];
          hosts = ["mon"];
          settings = cloudSettings;
        };
        k3s = cluster {
          network.site = "home";
          extra.pools.public = {
            blocks = [entry4 entry6];
            delivery = "shared-bgp";
            public = true;
          };
        };
        edge = edgeInstance edgeArgs;
      };
    };
  cloudEdge = cloudEdgeWith {};
  edgeAlpha = configOf cloudEdge "alpha";
  edgeObjects = builtins.fromJSON edgeAlpha.clan.kubeClusters.k3s.bundleJson;
  edgeCilium = (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null edgeObjects).data;
  edgeExport = name:
    (clanLib.getExport {
        serviceName = "edge";
        instanceName = "edge";
        roleName = "border";
        machineName = name;
      }
      cloudEdge.config.exports).edge;
  edgeLinks = edgeAlpha.networking.ifstate.settings.interfaces;
  edgeTunnel = lib.findFirst (name: lib.hasPrefix "ei-" name && name != "ei-self") null (builtins.attrNames edgeLinks);
  cloudLocal = cloudEdgeWith {
    backends = [];
    settings.entryKind = "local";
  };
  localAlpha = configOf cloudLocal "alpha";
  localObjects = builtins.fromJSON localAlpha.clan.kubeClusters.k3s.bundleJson;
  localCilium = (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null localObjects).data;

  # --- §5: two sites, linked by their gateways -------------------------
  # `home`: a LAN with alpha (node and gateway), the cluster `k3s`
  # (cilium.id 2: pods 10.3.0.0/16, Services 10.4.0.0/16).
  # `cloud`: beta and gamma on a provider's network 10.0.0.0/15, both
  # gateways, the cluster `kube` (cilium.id 1: pods 10.1.0.0/16,
  # Services 10.2.0.0/16). The `floating-ip` instance `gw` names the
  # cloud site's holder.
  homeEndpoint = "2001:db8:c::20";
  linkTo = peer: "sg-${builtins.substring 0 8 (builtins.hashString "sha256" peer)}";
  linked = {
    group ? "lab",
    homeGroup ? group,
    homeGateway ? {endpoint = homeEndpoint;},
    homeGateways ? ["alpha"],
    homeHosts ? [],
    cloudNetwork4 ? "10.0.0.0/15",
    # the site `home` as a second cloud site, on a network of its own
    homeIsCloud ? false,
    cloudGateway ? {},
    cloudGateways ? ["beta" "gamma"],
    mover ? {
      gateway = "cloud";
      provider.command = ["/run/current-system/sw/bin/provider-routes"];
    },
  }: let
    linkedCloudSettings = cloudSettings // {network4 = cloudNetwork4;};
    homeSettings =
      if homeIsCloud
      then cloudSettings // {network4 = "10.2.0.0/15";}
      else siteSettings;
  in
    mkEvaled {
      instances =
        {
          lan = lanOf (lib.optional (!homeIsCloud) "alpha" ++ homeHosts);
          net = cloudNetOf (["beta" "gamma"] ++ lib.optional homeIsCloud "alpha");
          home = {
            module.name = "site";
            module.input = "self";
            roles =
              {
                node = {
                  settings = homeSettings;
                  machines.alpha = {};
                };
                gateway = {
                  settings = homeSettings // homeGateway;
                  machines = lib.genAttrs homeGateways (_: {});
                };
              }
              // lib.optionalAttrs (homeHosts != []) {
                host = {
                  settings = siteSettings;
                  machines = lib.genAttrs homeHosts (_: {});
                };
              };
          };
          cloud = {
            module.name = "site";
            module.input = "self";
            roles = {
              node = {
                settings = linkedCloudSettings;
                machines = lib.genAttrs ["beta" "gamma"] (_: {});
              };
              gateway = {
                settings = linkedCloudSettings // cloudGateway;
                machines = lib.genAttrs cloudGateways (_: {});
              };
            };
          };
          k3s = cluster {
            network.site = "home";
            agents = [];
            id = 2;
            extra.mesh.group = homeGroup;
          };
          kube = cluster {
            network.site = "cloud";
            server = "beta";
            agents = ["gamma"];
            extra.mesh.group = group;
          };
        }
        // lib.optionalAttrs (mover != null) {
          gw = {
            module.name = "floating-ip";
            module.input = "self";
            roles.candidate = {
              settings = mover;
              machines = lib.genAttrs cloudGateways (name: {settings.target = name;});
            };
          };
        };
    };
  twoSites = linked {};
  gatewayOf = evaled: instanceName: machineName:
    (clanLib.getExport {
        serviceName = "site";
        inherit instanceName machineName;
        roleName = "gateway";
      }
      evaled.config.exports).site_gateway;
  siteTransport = evaled: instanceName: machineName:
    (clanLib.getExport {
        serviceName = "site";
        inherit instanceName machineName;
        roleName = "node";
      }
      evaled.config.exports).node_transport;
  linkedAlpha = configOf twoSites "alpha";
  linkedBeta = configOf twoSites "beta";
  # a fixture key: what the other site's gateways hold in public
  # the nodes' link of an `hcloud` site (D260) and a node's key on it
  nodeLink = instance: "sn-${builtins.substring 0 8 (builtins.hashString "sha256" instance)}";
  nodeKeyOf = instance: name: lib.trim (builtins.readFile (../../k3s/tests/fixtures/vars/per-machine + "/${name}/site-node-${instance}-key/publickey/value"));
  keyOf = name: lib.trim (builtins.readFile (../../k3s/tests/fixtures/vars/shared + "/site-gateway-${name}-key/publickey/value"));
  bundleOf = config: instance: builtins.fromJSON config.clan.kubeClusters.${instance}.bundleJson;
  dataOf = objects: name: (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == name) null objects).data;
in {
  # --- §10 step 5: `edge` on an `hcloud` site, the entry kind `ecmp` ---

  test_hcloudEdgeConfigClean = (import ../../../tests/config-clean.nix {inherit lib;}) [edgeAlpha (configOf cloudEdge "beta")];

  # The public card is the border's uplink: no Cilium device (D173). The
  # private card and the edge tunnels are.
  test_hcloudEdgeDevices = {
    expr = {
      devices = lib.partition (lib.hasPrefix "ei-") (lib.splitString " " edgeCilium.devices);
      inherit (edgeCilium) direct-routing-device;
    };
    expected = {
      devices = {
        right = lib.sort builtins.lessThan (builtins.filter (lib.hasPrefix "ei-") (lib.unique (lib.concatMap (name: (edgeExport name).ciliumLinks) ["alpha" "beta"])));
        wrong = ["eth2"];
      };
      direct-routing-device = "eth2";
    };
  };

  # No fabric: the backend's BGP instance is the service's, with an AS
  # number of its own; the node's Cilium dials it and announces the
  # public pool, and no pod pool (there is none).
  test_hcloudEdgeBgp = {
    expr = let
      asn = (edgeExport "alpha").backendAsn;
      frrConfig = edgeAlpha.services.frr.config;
      node = lib.findFirst (o: o.kind == "CiliumBGPClusterConfig" && o.metadata.name == "k3s-alpha") null edgeObjects;
      advertisements = map (o: o.metadata.name) (builtins.filter (o: o.kind == "CiliumBGPAdvertisement") edgeObjects);
    in {
      derived = asn >= 4210000000 && asn < 4290000000;
      differ = asn != (edgeExport "beta").backendAsn;
      instance = lib.hasInfix "router bgp ${toString asn}\n" frrConfig;
      cilium = lib.hasInfix "neighbor ::1 remote-as" frrConfig;
      noFib = lib.hasInfix "ip prefix-list rf_nofib4 seq 5 permit ${entry4} le 32" frrConfig;
      borderSession = lib.hasInfix "route-map EDGEB-OUT4 out" frrConfig;
      zebra = edgeAlpha.services.frr.zebra.extraOptions;
      bfdd = edgeAlpha.services.frr.bfdd.enable;
      peer = (builtins.head (builtins.head node.spec.bgpInstances).peers).peerASN == asn;
      podPools = builtins.filter (lib.hasInfix "pod-pools") advertisements;
      vips = builtins.filter (lib.hasInfix "service-vips") advertisements != [];
    };
    expected = {
      derived = true;
      differ = true;
      instance = true;
      cilium = true;
      noFib = true;
      borderSession = true;
      zebra = ["-r" "-K120"];
      bfdd = true;
      peer = true;
      podPools = [];
      vips = true;
    };
  };

  # The tunnels run on the private card: the peer's node address, the
  # card's MTU minus 80 (D179).
  test_hcloudEdgeTunnels = {
    expr = {
      inherit (edgeLinks.${edgeTunnel}.link) mtu;
      endpoint = lib.hasPrefix "10.0.0.12:" ((builtins.head (builtins.attrValues edgeLinks.${edgeTunnel}.wireguard.peers)).endpoint or "");
    };
    expected = {
      mtu = 1370;
      endpoint = true;
    };
  };

  # D174: the node's own pods leave by the self link with the sources
  # they have here (the cluster's IPv4 range, the node's own /80), and
  # only IPv4 is hidden behind the node at the uplink.
  test_hcloudEdgeOwnPods = {
    expr = let
      rules = builtins.filter (rule: (rule.priority or 0) == 951) edgeAlpha.networking.ifstate.settings.routing.rules;
      table = edgeAlpha.networking.nftables.tables.edge.content;
      ownPods = lib.last (lib.splitString "chain own-pods" table);
    in {
      from = lib.sort builtins.lessThan (map (rule: rule.from) rules);
      masquerade4 = lib.hasInfix "ip saddr" ownPods && lib.hasInfix "masquerade" ownPods;
      masquerade6 = lib.hasInfix "ip6 saddr" ownPods;
      reversePath = lib.hasInfix ''iifname { "eo-self", "edge" } ip6 saddr 2001:db8:11:0:1::/80 accept'' edgeAlpha.networking.firewall.extraReversePathFilterRules;
      localRule = lib.hasInfix "rule add pref 100 lookup local protocol kernel" edgeAlpha.systemd.services.edge-l3mdev.script;
      owned = lib.elem 100 edgeAlpha.clanServices.networking.owners.edge.rulePriorities;
    };
    expected = {
      from = ["10.1.0.0/16" "2001:db8:11:0:1::/80"];
      masquerade4 = true;
      masquerade6 = false;
      reversePath = true;
      localRule = true;
      owned = true;
    };
  };

  # D232 holds on a border too: its public card is no Cilium device, and
  # the filter still drops every node's /64 there.
  test_hcloudEdgeUplinkFilter = {
    expr = let
      inherit (edgeAlpha.clanServices.guards) sourceFilter;
    in {
      link = lib.elem "eth1" sourceFilter.links;
      denied = map (prefix: lib.elem prefix sourceFilter.deny) ["2001:db8:11::/64" "2001:db8:12::/64"];
      atHome = sourceFilter.allow.eth1 or [];
    };
    expected = {
      link = true;
      denied = [true true];
      atHome = [];
    };
  };

  # D260: a border's own pods leave by the self link, but not toward the
  # other nodes and their pods: those lie behind the nodes' link. Nor
  # toward the own pods: the host's address towards them is in their range.
  test_hcloudEdgeNodeLink = {
    expr = let
      rules = builtins.filter (rule: (rule.priority or 0) == 940) edgeAlpha.networking.ifstate.settings.routing.rules;
    in {
      others = lib.all (range: lib.any (rule: rule.to == range && rule.table == 254) rules) ["2001:db8:12::1/128" "2001:db8:12:0:1::/80"];
      own = map (rule: rule.to) (builtins.filter (rule: lib.hasPrefix "2001:db8:11:" rule.to && rule.table == 254) rules);
    };
    expected = {
      others = true;
      own = ["2001:db8:11:0:1::/80"];
    };
  };

  # The border end of a tunnel is at home on it, although it lies in the
  # provider's network (10.0.0.0/8), a source the filter denies; and the
  # host policy names it for BGP and BFD (D173).
  test_hcloudEdgeSessions = {
    expr = let
      inherit (edgeAlpha.clanServices.guards) sourceFilter;
      policy = edgeAlpha.clan.kubeClusters.k3s.hostPolicy;
      rulesFor = port: builtins.filter (rule: lib.any (to: lib.any (p: p.port == port) to.ports) (rule.toPorts or [])) policy.spec.ingress;
      sources = (edgeExport "alpha").sessionSources;
    in {
      denied = lib.elem "10.0.0.0/8" sourceFilter.deny;
      atHome = lib.any (address: lib.elem address sources) (sourceFilter.allow.${edgeTunnel} or []);
      sources = builtins.length sources;
      bgp = lib.sort builtins.lessThan (lib.concatMap (rule: rule.fromCIDR or []) (rulesFor "179")) == lib.sort builtins.lessThan sources;
      bfd = lib.any (rule: lib.any (to: lib.any (p: p.protocol == "UDP") to.ports) rule.toPorts) (rulesFor "3784");
    };
    expected = {
      denied = true;
      atHome = true;
      # one per border: the tunnel from beta and alpha's own self link
      sources = 2;
      bgp = true;
      bfd = true;
    };
  };

  # --- §7: the checks of `edge` on a site ------------------------------

  test_hcloudEdgeChecks = {
    expr = {
      # beta is a node whose public card has the name of alpha's uplink
      # and is no border: it would lose the card as a Cilium device
      notEveryNode = failed (configOf (cloudEdgeWith {borders = ["alpha"];}) "beta") "which is no edge border, and the uplink of an edge border of the cluster";
      nodeLink = failed (configOf (cloudEdgeWith {settings.uplink = "eth2";}) "alpha") "is its site's node link";
      # mon is a host of the site: it runs no pod
      host = failed (configOf (cloudEdgeWith {backends = ["alpha" "beta" "mon"];}) "alpha") "are no member of exactly one cluster";
      ciliumAsn = failed (configOf (cloudEdgeWith {backendSettings.asn = (builtins.head (lib.findFirst (o: o.kind == "CiliumBGPClusterConfig") null edgeObjects).spec.bgpInstances).localASN;}) "alpha") "have the AS number of their cluster's Cilium";
      clean = builtins.filter (item: !item.assertion && lib.any (needle: lib.hasInfix needle item.message) ["edge/" "kube-cluster" "clanServices"]) edgeAlpha.assertions;
    };
    expected = {
      notEveryNode = true;
      nodeLink = true;
      host = true;
      ciliumAsn = true;
      clean = [];
    };
  };

  # --- the entry kind `local` (D172) -----------------------------------

  test_hcloudLocalConfigClean = (import ../../../tests/config-clean.nix {inherit lib;}) [localAlpha];

  # Nothing is built on the host: the uplink stays a Cilium device, no
  # FRR, no tunnel, no VRF and no BGP object; the entry is still a
  # declared one (the public pool and `floating-ip` read it).
  test_hcloudLocal = {
    expr = let
      export =
        (clanLib.getExport {
            serviceName = "edge";
            instanceName = "edge";
            roleName = "border";
            machineName = "alpha";
          }
          cloudLocal.config.exports).edge;
    in {
      inherit (localCilium) devices;
      bgp = builtins.filter (lib.hasPrefix "CiliumBGP") (lib.unique (map (o: o.kind) localObjects));
      frr = localAlpha.services.frr.bgpd.enable or false;
      links = builtins.filter (name: lib.hasPrefix "eo-" name || lib.hasPrefix "ei-" name || name == "edge") (builtins.attrNames (localAlpha.networking.ifstate.settings.interfaces or {}));
      table = localAlpha.networking.nftables.tables ? edge;
      inherit (export) kind border uplink ciliumLinks backendAsn sessionSources;
      entry = {inherit (export.entries.web) kind addresses anchors;};
      tool = lib.any (package: (package.name or "") == "edge-entry") localAlpha.environment.systemPackages;
      clean = builtins.filter (item: !item.assertion && lib.any (needle: lib.hasInfix needle item.message) ["edge/" "kube-cluster" "clanServices"]) localAlpha.assertions;
    };
    expected = {
      devices = "eth1 eth2";
      bgp = [];
      frr = false;
      links = [];
      table = false;
      kind = "local";
      border = true;
      uplink = "eth1";
      ciliumLinks = [];
      backendAsn = null;
      sessionSources = [];
      entry = {
        kind = "floating";
        addresses = [entry4 entry6];
        anchors = [];
      };
      tool = true;
      clean = [];
    };
  };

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
        # the kernel's own link is `hcloud`'s only (D260)
        nodeLink6 = null;
        # no gateway, no linked site (§5)
        gatewayLinks = [];
        remote = {
          nodes = [];
          pods = [];
        };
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

  # --- §5, §8: the gateway and its export ------------------------------

  # what a gateway tells the other site: where it is dialled, what its
  # site owns, IPv4 only
  test_gatewayExports = {
    expr = {
      home = gatewayOf twoSites "home" "alpha";
      cloud = gatewayOf twoSites "cloud" "beta";
    };
    expected = {
      home = {
        schemaVersion = 1;
        kind = "lan";
        group = "lab";
        address = "192.168.10.11";
        endpoint = homeEndpoint;
        ports.cloud = 51820;
        linkMtu = 1420;
        routes = ["192.168.10.0/24" "10.3.0.0/16"];
        nodes = ["192.168.10.11/32"];
        pods = ["10.3.0.0/16"];
        services = ["10.4.0.0/16"];
      };
      cloud = {
        schemaVersion = 1;
        kind = "hcloud";
        group = "lab";
        address = "10.0.0.12";
        # no 'endpoint' set: the machine's public IPv6 address
        endpoint = "2001:db8:12::1";
        ports.home = 51820;
        linkMtu = 1420;
        # the pod range lies inside the network
        routes = ["10.0.0.0/15"];
        nodes = ["10.0.0.12/32" "10.0.0.13/32"];
        pods = ["10.1.0.0/16"];
        services = ["10.2.0.0/16"];
      };
    };
  };

  # the link is a datapath interface of the gateway with its own MTU,
  # named as a gateway link; every machine of the site learns the other
  # site's machines and pods
  test_gatewayTransport = {
    expr = let
      alpha = siteTransport twoSites "home" "alpha";
      beta = siteTransport twoSites "cloud" "beta";
    in {
      alpha = {
        inherit (alpha) interfaces;
        inherit (alpha.site) gatewayLinks remote;
      };
      beta = {
        inherit (beta) interfaces;
        inherit (beta.site) gatewayLinks remote;
      };
    };
    expected = {
      alpha = {
        interfaces = {
          eth1.mtu = 1500;
          ${linkTo "cloud"}.mtu = 1420;
        };
        gatewayLinks = [(linkTo "cloud")];
        remote = {
          nodes = ["10.0.0.12/32" "10.0.0.13/32"];
          pods = ["10.1.0.0/16"];
        };
      };
      beta = {
        interfaces = {
          eth1.mtu = 1500;
          eth2.mtu = 1450;
          ${linkTo "home"}.mtu = 1420;
          ${nodeLink "cloud"}.mtu = 1390;
        };
        gatewayLinks = [(linkTo "home")];
        remote = {
          nodes = ["192.168.10.11/32"];
          pods = ["10.3.0.0/16"];
        };
      };
    };
  };

  # the WireGuard link: the other site is the one peer, its machines and
  # pods are the allowed addresses and nothing of IPv6 is; the one
  # gateway of a LAN waits for the cloud site's holder, which dials it
  test_gatewayLinks = {
    expr = let
      home = linkedAlpha.networking.ifstate.settings.interfaces.${linkTo "cloud"};
      cloud = linkedBeta.networking.ifstate.settings.interfaces.${linkTo "home"};
      peerOf = link: key: removeAttrs link.wireguard.peers.${key} ["preshared_key"];
    in {
      home = {
        inherit (home) link;
        port = home.wireguard.listen_port;
        peers = builtins.attrNames home.wireguard.peers;
        peer = peerOf home (keyOf "cloud");
      };
      cloud = {
        inherit (cloud) link;
        port = cloud.wireguard.listen_port;
        peers = builtins.attrNames cloud.wireguard.peers;
        peer = peerOf cloud (keyOf "home");
      };
      open = {
        home = lib.elem 51820 linkedAlpha.networking.firewall.allowedUDPPorts;
        cloud = lib.elem 51820 linkedBeta.networking.firewall.allowedUDPPorts;
      };
      # one key per site, shared by its gateways
      generators = builtins.filter (lib.hasPrefix "site-gateway") (builtins.attrNames linkedBeta.clan.core.vars.generators);
      shared = linkedBeta.clan.core.vars.generators.site-gateway-cloud-key.share;
      forwards = {
        home = linkedAlpha.clanServices.guards.forwarding.ipv4;
        cloud = linkedBeta.clanServices.guards.forwarding.ipv4;
      };
    };
    expected = {
      home = {
        link = {
          kind = "wireguard";
          state = "up";
          mtu = 1420;
        };
        port = 51820;
        peers = [(keyOf "cloud")];
        peer.allowedips = ["10.0.0.12/32" "10.0.0.13/32" "10.1.0.0/16"];
      };
      cloud = {
        link = {
          kind = "wireguard";
          state = "up";
          mtu = 1420;
        };
        port = 51820;
        peers = [(keyOf "home")];
        peer = {
          allowedips = ["192.168.10.11/32" "10.3.0.0/16"];
          endpoint = "[${homeEndpoint}]:51820";
        };
      };
      open = {
        home = true;
        cloud = true;
      };
      generators = ["site-gateway-cloud-key" "site-gateway-psk-cloud-home"];
      shared = true;
      forwards = {
        home = true;
        cloud = true;
      };
    };
  };

  # the routes to the other site (D170): a LAN gateway routes into its
  # link for good; every cloud machine sends them to the provider's
  # gateway, and the holder's own routes are the decider's
  test_gatewayRoutes = {
    expr = let
      remoteOf = config: ranges: builtins.filter (route: lib.elem route.to ranges) config.networking.ifstate.settings.routing.routes;
    in {
      home = remoteOf linkedAlpha ["10.0.0.0/15"];
      cloud = remoteOf linkedBeta ["192.168.10.0/24" "10.3.0.0/16"];
      hook = {
        inherit (linkedBeta.clanServices.siteGateway.cloud) routes;
        ignored = linkedBeta.clanServices.networking.owners.site-gateway.routes;
      };
      # a LAN gateway has nothing a decider moves
      homeHook = linkedAlpha.clanServices.siteGateway;
      lease =
        (clanLib.getExport {
            serviceName = "floating-ip";
            instanceName = "gw";
            roleName = "candidate";
            machineName = "beta";
          }
          twoSites.config.exports).floating_ip;
    };
    expected = {
      home = [
        {
          to = "10.0.0.0/15";
          dev = linkTo "cloud";
          src = "192.168.10.11";
        }
      ];
      cloud = [
        {
          to = "192.168.10.0/24";
          via = "10.0.0.1";
          dev = "eth2";
          onlink = true;
          preference = 100;
        }
        {
          to = "10.3.0.0/16";
          via = "10.0.0.1";
          dev = "eth2";
          onlink = true;
          preference = 100;
        }
      ];
      hook = {
        routes = ["192.168.10.0/24" "10.3.0.0/16"];
        ignored = [{proto = 201;}];
      };
      homeHook = {};
      lease = {
        schemaVersion = 1;
        lease = "floating-ip-gw";
        candidates = ["beta" "gamma"];
        gateway = "cloud";
      };
    };
  };

  # the cluster's side: the link is no Cilium device and its MTU counts;
  # a pod keeps its address toward the other site; the other cluster's
  # pods reach a pod, its machines do not; the other site's senders are
  # true only where the gateway hands them on
  test_gatewayCluster = {
    expr = let
      home = dataOf (bundleOf linkedAlpha "k3s") "cilium-config";
      cloud = dataOf (bundleOf linkedBeta "kube") "cilium-config";
      masq = config: instance: (builtins.fromJSON (dataOf (bundleOf config instance) "ip-masq-agent").config).nonMasqueradeCIDRs;
      guard = lib.findFirst (o: o.kind == "CiliumClusterwideNetworkPolicy" && o.metadata.name == "clan-outside-to-pods") null (bundleOf linkedAlpha "k3s");
    in {
      devices = {
        home = home.devices;
        cloud = cloud.devices;
      };
      mtu = {
        home = home.mtu;
        cloud = cloud.mtu;
      };
      masquerade = {
        home = lib.all (range: lib.elem range (masq linkedAlpha "k3s")) ["10.0.0.12/32" "10.0.0.13/32" "10.1.0.0/16"];
        cloud = lib.all (range: lib.elem range (masq linkedBeta "kube")) ["192.168.10.11/32" "10.3.0.0/16"];
      };
      podGuard = {
        pods = lib.hasInfix "10.1.0.0/16" (builtins.toJSON guard);
        machines = lib.hasInfix "10.0.0.12/32" (builtins.toJSON guard);
      };
      filter = {
        # the LAN gateway takes the other site from its link only
        home = {
          denied = lib.all (range: lib.elem range linkedAlpha.clanServices.guards.sourceFilter.deny) ["10.0.0.12/32" "10.1.0.0/16"];
          allowed = lib.elem "10.1.0.0/16" (linkedAlpha.clanServices.guards.sourceFilter.allow.eth1 or []);
        };
        # never on a cloud node's public card
        cloud = {
          inherit (linkedBeta.clanServices.guards.sourceFilter) links;
          denied = lib.all (range: lib.elem range linkedBeta.clanServices.guards.sourceFilter.deny) ["192.168.10.11/32" "10.3.0.0/16"];
        };
      };
      tables = {
        home = lib.elem "inet site-home" linkedAlpha.clanServices.guards.tables;
        cloud = lib.elem "inet site-cloud" linkedBeta.clanServices.guards.tables;
      };
    };
    expected = {
      devices = {
        home = "eth1";
        cloud = "eth1 eth2";
      };
      # 16 under the link's 1420
      mtu = {
        home = "1404";
        cloud = "1374";
      };
      masquerade = {
        home = true;
        cloud = true;
      };
      podGuard = {
        pods = true;
        machines = false;
      };
      filter = {
        home = {
          denied = true;
          allowed = false;
        };
        cloud = {
          links = ["eth1"];
          denied = true;
        };
      };
      tables = {
        home = true;
        cloud = true;
      };
    };
  };

  # the clean pair raises nothing
  test_gatewayClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map (configOf twoSites) ["alpha" "beta" "gamma"]);

  # clusters that name no mesh group are linked to nobody: a gateway
  # then holds no link, and nothing is asked of it
  test_gatewayWithoutGroup = {
    expr = let
      evaled = linked {
        group = null;
        mover = null;
      };
    in {
      links = (siteTransport evaled "cloud" "beta").site.gatewayLinks;
      clean = ((import ../../../tests/config-clean.nix {inherit lib;}) [(configOf evaled "alpha") (configOf evaled "beta")]).expr;
      wireguard = builtins.filter (lib.hasPrefix "sg-") (builtins.attrNames ((configOf evaled "alpha").networking.ifstate.settings.interfaces or {}));
    };
    expected = {
      links = [];
      clean = [];
      wireguard = [];
    };
  };

  # --- §7: what stops the evaluation of linked sites -------------------

  test_gatewayMissing = {
    expr = failed (configOf (linked {homeGateways = [];}) "alpha") "no machine of this site holds the role `gateway`";
    expected = true;
  };

  test_gatewayTwoOnLan = {
    expr = failed (configOf (linked {
        homeGateways = ["alpha" "mon"];
        homeHosts = ["mon"];
      })
      "alpha") "a `lan` site has one gateway";
    expected = true;
  };

  # the cloud site's holder dials: the LAN gateway needs an address
  test_gatewayNoEndpoint = {
    expr = let
      evaled = linked {homeGateway = {};};
    in {
      home = failed (configOf evaled "alpha") "this `lan` site's gateway has no 'endpoint'";
      cloud = failed (configOf evaled "beta") "has no 'endpoint': the holder of this cloud site dials it";
    };
    expected = {
      home = true;
      cloud = true;
    };
  };

  test_gatewayEndpointIsAName = {
    expr = failed (configOf (linked {homeGateway.endpoint = "gateway.example.org";}) "alpha") "is no IP literal";
    expected = true;
  };

  # D163: the holder of a cloud site is the one a Lease names
  test_gatewayCloudWithoutLease = {
    expr = failed (configOf (linked {mover = null;}) "beta") "no `floating-ip` instance names it in 'gateway'";
    expected = true;
  };

  # each holder of two cloud sites moves, and neither knows where the
  # other is: not built
  test_gatewayTwoCloudSites = {
    expr = failed (configOf (linked {
        homeIsCloud = true;
        homeGateway = {};
      })
      "beta") "are both of kind `hcloud`";
    expected = true;
  };

  # a built-in provider moves addresses, no routes (step 7)
  test_gatewayBuiltInProvider = {
    expr = failed (configOf (linked {mover = {gateway = "cloud";};}) "beta") "moves addresses and no routes yet";
    expected = true;
  };

  # a candidate that is no gateway of the site it names
  test_gatewayCandidateIsNoGateway = {
    expr = failed (configOf (linked {
        mover = {
          gateway = "elsewhere";
          provider.command = ["/run/current-system/sw/bin/provider-routes"];
        };
      })
      "beta") "is no gateway of a `site` instance of that name";
    expected = true;
  };

  # the cloud site's network holds the other cluster's pod range: a
  # packet would have two homes
  test_gatewayRangesOverlap = {
    expr = failed (configOf (linked {cloudNetwork4 = "10.0.0.0/14";}) "alpha") "ranges of linked sites overlap";
    expected = true;
  };

  # a gateway is a machine of the site
  test_gatewayIsNoMember = {
    expr = failed (configOf (linked {
        homeGateways = ["alpha" "mon"];
      })
      "mon") "neither `node` nor `host`";
    expected = true;
  };

  # the other site does not name the group: no link, and the site that
  # does has nobody to link to
  test_gatewayOneSidedGroup = {
    expr = let
      evaled = linked {
        homeGroup = null;
        mover = null;
      };
    in {
      home = (siteTransport evaled "home" "alpha").site.gatewayLinks;
      cloud = (siteTransport evaled "cloud" "beta").site.gatewayLinks;
    };
    expected = {
      home = [];
      cloud = [];
    };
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
        ${nodeLink "home"}.mtu = 1390;
      };
      directRoutingDevice = "eth2";
      insideRanges = ["10.0.0.0/8"];
      access = "member";
      site = {
        kind = "hcloud";
        role = "node";
        prefix6 = "2001:db8:11::/64";
        # the link to the other nodes, for IPv6 (D260)
        nodeLink6 = {
          name = nodeLink "home";
          port = 51819;
          ranges = ["2001:db8:12::1/128" "2001:db8:12:0:1::/80"];
        };
        # no gateway, no linked site (§5)
        gatewayLinks = [];
        remote = {
          nodes = [];
          pods = [];
        };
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

  # D260: the link admits, and is routed, exactly the other nodes'
  # addresses and IPv6 pod blocks; it dials the private address. A host
  # of the site, a site's only node and a `lan` site have none.
  test_hcloudNodeLink = {
    expr = let
      name = nodeLink "home";
      link = cloudAlphaPlain.networking.ifstate.settings.interfaces.${name};
      linksOf = config: builtins.filter (lib.hasPrefix "sn-") (builtins.attrNames config.networking.ifstate.settings.interfaces);
      single = mkEvaled {
        instances = {
          net = cloudNetOf ["alpha"];
          home = site {
            nodes = ["alpha"];
            settings = cloudSettings;
          };
        };
      };
    in {
      inherit (link) link addresses;
      inherit (link.wireguard) listen_port peers;
      routes = builtins.filter (route: (route.dev or null) == name) cloudAlphaPlain.networking.ifstate.settings.routing.routes;
      none = map linksOf [(configOf cloudPlain "mon") (configOf single "alpha") alpha];
    };
    expected = {
      link = {
        kind = "wireguard";
        state = "up";
        mtu = 1390;
      };
      addresses = ["2001:db8:11::1/128"];
      listen_port = 51819;
      peers.${nodeKeyOf "home" "beta"} = {
        allowedips = ["2001:db8:12::1/128" "2001:db8:12:0:1::/80"];
        endpoint = "10.0.0.12:51819";
      };
      routes = map (to: {
        inherit to;
        dev = nodeLink "home";
      }) ["2001:db8:12::1/128" "2001:db8:12:0:1::/80"];
      none = [[] [] []];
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
      # 16 under the nodes' link (DP-F16), 60 under the private card's 1450
      mtu = "1374";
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

  # In an `hcloud` site a family's true senders arrive on one link: the
  # IPv4 rows name the node link, the IPv6 rows the nodes' link. On a
  # `lan` site (the control) both families name the node link.
  test_hcloudMatrixLinks = {
    expr = let
      rows = config: family: lib.filter (line: lib.hasInfix "${family} saddr" line && lib.hasInfix "accept" line) (lib.splitString "\n" config.networking.firewall.extraInputRules);
      onLinks = links: line: lib.hasPrefix ''iifname { ${lib.concatMapStringsSep ", " (name: ''"${name}"'') (links ++ ["lxc*" "cilium*"])} }'' line;
    in {
      v4 = lib.all (onLinks ["eth2"]) (rows cloudAlpha "ip");
      v6 = lib.all (onLinks [(nodeLink "home")]) (rows cloudAlpha "ip6");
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
  # own /64, nor any other node's (D232). `lan`: the node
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
        allow = {};
        deny = ["10.0.0.0/8" "10.0.0.11/32" "10.0.0.12/32" "10.1.0.0/16" "2001:db8:11:0:1::/80" "2001:db8:11::/64" "2001:db8:11::1/128" "2001:db8:12:0:1::/80" "2001:db8:12::/64" "2001:db8:12::1/128"];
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
      server = ["10250" "2379" "2380" "4240" "4244" "51819" "6443" "9443"];
      agent = ["10250" "4240" "4244" "51819" "9443"];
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
      both = failed (configOf both "alpha") "a cluster names a site, a fabric or a tailnet, exactly one";
      neither = failed (configOf neither "alpha") "a cluster names a site, a fabric or a tailnet, exactly one";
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
