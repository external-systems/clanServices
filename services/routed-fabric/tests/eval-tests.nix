{
  lib,
  module,
  clanLib,
  inputs,
  exportInterfaces,
  ...
}: let
  fabric = import ../../../lib/kube-cluster/fabric.nix {inherit lib;};
  frr = import ../../../lib/kube-cluster/frr.nix {inherit lib;};
  # The prefix-list entries a route-map of a rendered frr.conf matches
  # (every `match ... prefix-list` of every entry of the map).
  policyEntries = conf: routeMap: let
    lines = lib.splitString "\n" conf;
    indexed = lib.imap0 (index: line: {inherit index line;}) lines;
    listNames = map (
      entry: lib.last (lib.splitString " " (lib.trim (builtins.elemAt lines (entry.index + 1))))
    ) (builtins.filter (entry: lib.hasPrefix "route-map ${routeMap} permit " entry.line) indexed);
  in
    lib.concatMap (
      name:
        map (line: lib.concatStringsSep " " (lib.drop 1 (lib.splitString " permit " line))) (
          builtins.filter (
            line: (lib.hasPrefix "ip prefix-list ${name} " line || lib.hasPrefix "ipv6 prefix-list ${name} " line) && lib.hasInfix " permit " line
          )
          lines
        )
    )
    listNames;
  # the session policy of one adjacency on one machine
  sessionPolicy = config: localName: remoteName: let
    name = frr.symbol (fabric.adjacencyKey "fleet" localName remoteName);
    conf = config.services.frr.config;
  in
    lib.genAttrs ["rin4" "rin6" "rout4" "rout6"] (suffix: policyEntries conf "${name}_${suffix}");
  aclOf = config: remoteName: let
    interface = config.clan.networkFacts.fabric.fleet.adjacencies.${remoteName}.interface;
  in
    (builtins.head (lib.attrValues config.networking.ifstate.settings.interfaces.${interface}.wireguard.peers)).allowedips;

  machineConfigs =
    lib.genAttrs [
      "spine-a"
      "spine-b"
      "client"
      "admin"
      "node-a"
      "dup4-a"
      "dup4-b"
      "dup6-a"
      "dup6-b"
      "asn-a"
      "asn-b"
      "port-spine"
      "port-a"
      "port-b"
      "transfer-spine"
      "transfer-a"
      "transfer-b"
      "isolated-a"
      "isolated-b"
      "overlap-a"
      "overlap-b"
    ] (_: {
      nixpkgs.hostPlatform = "x86_64-linux";
    });

  # A foreign overlay on the same host (wireguard-mesh did this until
  # SPEC.md D72): one IfState WireGuard link and its own allocation pools.
  # It exercises the shared base's host-wide checks against a second
  # owner: WireGuard ports, the deploy target, pool overlaps.
  foreignOverlayModule = {
    _class = "clan.service";
    manifest = {
      name = "foreign-overlay";
      description = "Eval-only foreign overlay fixture";
      readme = "A WireGuard link and allocation pools that are not routed-fabric's.";
    };
    roles.default = {
      description = "One WireGuard link and its pools";
      interface = {lib, ...}: {
        options = {
          port = lib.mkOption {
            type = lib.types.port;
            description = "WireGuard listen port.";
          };
          address = lib.mkOption {
            type = lib.types.str;
            description = "IPv4 address on the link.";
          };
          pools = lib.mkOption {
            type = lib.types.listOf lib.types.attrs;
            default = [];
            description = "Allocation pools ({ name, cidr }).";
          };
        };
      };
      perInstance = {
        instanceName,
        settings,
        ...
      }: {
        nixosModule = {
          networking.ifstate.settings.interfaces."wg-${instanceName}" = {
            link.kind = "wireguard";
            wireguard.listen_port = settings.port;
            addresses = ["${settings.address}/32"];
          };
          clan._networkFacts.allocationPools."foreign-overlay/${instanceName}" = settings.pools;
        };
      };
    };
  };

  # D77: a service that asks the fabric to carry a network of its machine
  # (a router's fabric zone, specs/gateway.md G32)
  originModule = {
    _class = "clan.service";
    manifest = {
      name = "fabric-origin-fixture";
      description = "Eval-only fabric_origin export fixture";
      readme = "Publishes fabric_origin prefixes for routed-fabric tests.";
      exports.out = ["fabric_origin"];
    };
    roles.default = {
      description = "Publish the machine's fabric origin";
      interface = {lib, ...}: {
        options.prefixes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          description = "Networks to originate.";
        };
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports {fabric_origin.prefixes = settings.prefixes;};
      };
    };
  };

  clusterModule = {
    _class = "clan.service";
    manifest = {
      name = "k3s";
      description = "Eval-only cluster export fixture";
      readme = "Cluster export fixture for routed-fabric tests.";
      exports.out = ["kube_cluster"];
    };
    roles.default = {
      description = "Publish one cluster's non-secret facts";
      perInstance = {
        instanceName,
        mkExports,
        ...
      }: let
        second = instanceName == "cluster-b";
        # R1/R11: one cluster on two single-homed leaves of different
        # dedicated spines, with a /26 pod block per node
        split = instanceName == "cluster-split";
        member =
          if second
          then "spine-b"
          else if split
          then "isolated-a"
          else "node-a";
      in {
        exports = mkExports {
          kube_cluster = {
            schemaVersion = 1;
            name = instanceName;
            ciliumId =
              if second
              then 2
              else 1;
            network = {
              podCIDRv4 =
                if instanceName == "cluster-overlap"
                then "198.18.0.0/16"
                else if second
                then "10.3.0.0/16"
                else if split
                then "10.5.0.0/16"
                else "10.1.0.0/16";
              podCIDRv6 =
                if second
                then "fd10:3::/56"
                else "fd10:1::/56";
              serviceCIDRv4 =
                if second
                then "10.4.0.0/16"
                else "10.2.0.0/16";
              serviceCIDRv6 =
                if second
                then "fd10:4::/112"
                else "fd10:2::/112";
              podMaskSizeV4 =
                if split
                then 26
                else 24;
              fabric = "fleet";
            };
            members =
              lib.optionalAttrs split {
                isolated-b = {
                  ipv4 = "198.18.77.21";
                };
              }
              // {
                ${member} = {
                  ipv4 =
                    if second
                    then "198.18.77.2"
                    else "198.18.77.4";
                };
              };
            # D75: a node-bgp pool owned by isolated-a (the split cluster)
            pools =
              lib.optionalAttrs split {
                owned = {
                  delivery = "node-bgp";
                  owner = "isolated-a";
                  blocks = ["172.16.9.0/24" "fd11:9::/64"];
                };
              }
              // {
                fabric = {
                  delivery = "shared-bgp";
                  blocks = [
                    (
                      if second
                      then "172.16.2.0/24"
                      else "172.16.1.0/24"
                    )
                    (
                      if second
                      then "fd11:2::/64"
                      else "fd11:1::/64"
                    )
                  ];
                };
              };
            # D10: the private fabric pool, what a `client` leaf is sent
            fabric = {
              ipv4Block =
                if second
                then "172.16.2.0/24"
                else "172.16.1.0/24";
              ipv6Block =
                if second
                then "fd11:2::/64"
                else "fd11:1::/64";
            };
            bgp = {
              ciliumAsn =
                if second
                then 4200000002
                else 4200000001;
            };
          };
        };
      };
    };
  };

  # D59 shape: two spines whose pair is derived automatically, leaves
  # attaching every spine by default, one explicit single-homed leaf.
  baseInventory = {
    instances = {
      fleet = {
        module.name = "routed-fabric";
        module.input = "self";
        roles = {
          # D75 (A5): a pinned IPv6 loopback lies in loopback6Pool; the
          # pinned IPv4 ones lie in the default loopback4Pool
          spine.settings.loopback6Pool = "fd77::/64";
          leaf.settings.loopback6Pool = "fd77::/64";
          spine.machines = {
            spine-a.settings = {
              ipv4 = "198.18.77.1";
              ipv6 = "fd77::1";
              endpoint = "192.0.2.1";
            };
            spine-b.settings = {
              ipv4 = "198.18.77.2";
              ipv6 = "fd77::2";
              endpoint = "192.0.2.2";
            };
          };
          leaf.machines = {
            client.settings = {
              ipv4 = "198.18.77.10";
              ipv6 = "fd77::10";
              access = "client";
            };
            admin.settings = {
              ipv4 = "198.18.77.11";
              ipv6 = "fd77::11";
              access = "admin";
              endpoint = "192.0.2.11";
              spines = ["spine-a"];
            };
            node-a.settings = {
              ipv4 = "198.18.77.4";
              ipv6 = "fd77::4";
            };
          };
        };
      };
      cluster-a = {
        module.name = "k3s";
        module.input = "self";
        roles.default.machines.node-a = {};
      };
      cluster-b = {
        module.name = "k3s";
        module.input = "self";
        roles.default.machines.spine-b = {};
      };
    };
  };

  mkEvaledAt = directory: machines: inventory:
    clanLib.clan {
      self = {};
      inherit directory exportInterfaces machines;
      modules = {
        routed-fabric = module;
        netif = lib.modules.importApply ../../netif/default.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
        };
        foreign-overlay = foreignOverlayModule;
        fabric-origin-fixture = originModule;
        k3s = clusterModule;
        modes = ../../modes/default.nix;
      };
      inherit inventory;
    };

  mkEvaledWith = mkEvaledAt ./fixtures;
  mkEvaled = mkEvaledWith machineConfigs;

  evaled = mkEvaled baseInventory;
  configs = evaled.config.nixosConfigurations;
  client = configs.client.config;
  admin = configs.admin.config;
  spine = configs.spine-a.config;
  spineB = configs.spine-b.config;
  node = configs.node-a.config;

  failedAssertion = config: needle:
    lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  # a setting of the wrong type fails evaluation of what reads it
  typeError = eval: name: read: !(builtins.tryEval (builtins.deepSeq (read eval.config.nixosConfigurations.${name}.config) true)).success;
  interfacesFor = config:
    lib.filterAttrs (
      name: _: lib.hasPrefix "rf" name && !lib.hasPrefix "rflo" name
    )
    (config.networking.ifstate.settings.interfaces or {});
  allowedFor = config:
    map (interface: (builtins.head (lib.attrValues interface.wireguard.peers)).allowedips) (
      builtins.attrValues (interfacesFor config)
    );

  withoutSpines = mkEvaled (
    baseInventory
    // {
      instances =
        baseInventory.instances
        // {
          fleet =
            baseInventory.instances.fleet
            // {
              roles =
                baseInventory.instances.fleet.roles
                // {
                  spine.machines = {};
                };
            };
        };
    }
  );
  badSpine = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.leaf.machines.client.settings.spines = ["admin"];
    }
  );
  spineDeclaresSpines = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.spine.machines.spine-a.settings.spines = ["spine-b"];
    }
  );
  portEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      # an explicit adjacency endpoint (an IP literal) on the client
      instances.fleet.roles.leaf.machines.client.settings.adjacencies.spine-a.endpoint = "192.0.2.1";
    }
  );
  portClient = portEval.config.nixosConfigurations.client.config;
  portSpine = portEval.config.nixosConfigurations.spine-a.config;
  allocatedEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.leaf.machines.client.settings = {
        ipv4 = null;
        ipv6 = null;
      };
    }
  );
  allocatedClient = allocatedEval.config.nixosConfigurations.client.config;

  # Mode scoping (N4): the client leaf has a NetworkManager default mode
  # and an IfState developer mode, and is a fabric leaf in the latter.
  modesInstance = machines: {
    module.name = "modes";
    module.input = "self";
    roles.default.machines = machines;
  };
  twoModes = {
    default.manager = "networkmanager";
    developer.manager = "ifstate";
  };
  modesInventory = lib.recursiveUpdate baseInventory {
    instances = {
      modes = modesInstance {client.settings.modes = twoModes;};
      fleet.roles.leaf.machines.client.settings.modes = ["developer"];
    };
  };
  modesClient = (mkEvaled modesInventory).config.nixosConfigurations.client.config;
  modesDeveloper = modesClient.specialisation.developer.configuration;
  modesUnscopedClient =
    (mkEvaled (
      lib.recursiveUpdate modesInventory {
        instances.fleet.roles.leaf.machines.client.settings.modes = lib.mkForce [];
      }
    )).config.nixosConfigurations.client.config;
  modesUnknownClient =
    (mkEvaled (
      lib.recursiveUpdate modesInventory {
        instances.fleet.roles.leaf.machines.client.settings.modes = lib.mkForce ["kubernetes"];
      }
    )).config.nixosConfigurations.client.config;
  modesScopedSpine =
    (mkEvaled (
      lib.recursiveUpdate baseInventory {
        instances = {
          modes = modesInstance {
            spine-a.settings.modes = {
              default.manager = "ifstate";
              maintenance.manager = "ifstate";
            };
          };
          fleet.roles.spine.machines.spine-a.settings.modes = ["default"];
        };
      }
    )).config.nixosConfigurations.spine-a.config;
  modeView = config: {
    mode = config.clanServices.networking.mode.name;
    links = builtins.attrNames (interfacesFor config) != [];
    bgp = config.services.frr.bgpd.enable;
    # D73: the guard table and the per-link BGP and BFD input rules
    firewall = config.networking.nftables.tables ? "routed-fabric-fleet" && lib.hasInfix "tcp dport 179 accept" config.networking.firewall.extraInputRules;
    # what clan reads from the parent configuration stays in every mode
    generator = config.clan.core.vars.generators ? "routed-fabric-fleet-asn";
    fact = config.clan.networkFacts.fabric ? fleet;
  };

  pairInventory = {
    instanceName ? "fleet",
    spine ? "spine-a",
    leaf ? "client",
    spineSettings ? {},
    leafSettings ? {},
    extraInstances ? {},
  }: {
    instances =
      {
        ${instanceName} = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.machines.${spine}.settings = {endpoint = "192.0.2.1";} // spineSettings;
            leaf.machines.${leaf}.settings = leafSettings;
          };
        };
      }
      // extraInstances;
  };
  allocationEval = mkEvaled (pairInventory {});
  duplicateIpv4Eval = mkEvaled (pairInventory {
    spine = "dup4-a";
    leaf = "dup4-b";
  });
  duplicateIpv6Eval = mkEvaled (pairInventory {
    spine = "dup6-a";
    leaf = "dup6-b";
  });
  duplicateAsnEval = mkEvaled (pairInventory {
    spine = "asn-a";
    leaf = "asn-b";
  });
  duplicatePortInventory = {
    instances.fleet = {
      module.name = "routed-fabric";
      module.input = "self";
      roles = {
        spine.machines.port-spine.settings.endpoint = "192.0.2.1";
        leaf.machines = {
          port-a = {};
          port-b = {};
        };
      };
    };
  };
  duplicatePortEval = mkEvaled duplicatePortInventory;
  duplicateTransferInventory = {
    instances.fleet = {
      module.name = "routed-fabric";
      module.input = "self";
      roles = {
        spine.machines.transfer-spine.settings.endpoint = "192.0.2.1";
        leaf.machines = {
          transfer-a = {};
          transfer-b = {};
        };
      };
    };
  };
  duplicateTransferEval = mkEvaled duplicateTransferInventory;
  unrelatedTransferEval = mkEvaled {
    instances.fleet = {
      module.name = "routed-fabric";
      module.input = "self";
      roles = {
        spine.machines = {
          spine-a.settings.endpoint = "192.0.2.1";
          spine-b.settings.endpoint = "192.0.2.2";
        };
        leaf.machines = {
          isolated-a.settings.spines = ["spine-a"];
          isolated-b.settings.spines = ["spine-b"];
        };
      };
    };
  };
  # R1: two dedicated (non-Kubernetes) spines, one Kubernetes leaf on
  # each; the only path between the leaves is the spine pair.
  splitEval = mkEvaled {
    instances = {
      fleet = {
        module.name = "routed-fabric";
        module.input = "self";
        roles = {
          spine.machines = {
            spine-a.settings.endpoint = "192.0.2.1";
            spine-b.settings.endpoint = "192.0.2.2";
          };
          leaf.machines = {
            isolated-a.settings.spines = ["spine-a"];
            isolated-b.settings.spines = ["spine-b"];
          };
        };
      };
      cluster-split = {
        module.name = "k3s";
        module.input = "self";
        roles.default.machines.isolated-a = {};
      };
    };
  };
  splitSpineA = splitEval.config.nixosConfigurations.spine-a.config;
  splitNodeA = splitEval.config.nixosConfigurations.isolated-a.config;
  splitNodeB = splitEval.config.nixosConfigurations.isolated-b.config;
  # D75 (A5): the base fixture without its loopback6Pool, and with an
  # IPv4 pin outside loopback4Pool
  unpooledEval = mkEvaled (lib.recursiveUpdate baseInventory {
    instances.fleet.roles = {
      spine.settings.loopback6Pool = lib.mkForce null;
      leaf.settings.loopback6Pool = lib.mkForce null;
      leaf.machines.node-a.settings.ipv4 = lib.mkForce "203.0.113.4";
    };
  });
  # D75: settings of the wrong type
  badPinEval = overrideEval {leaf.machines.client.settings.ipv4 = "198.18.77.10/32";};
  splitSpineB = splitEval.config.nixosConfigurations.spine-b.config;
  # R6: one-sided adjacency overrides
  overrideEval = settings: mkEvaled (lib.recursiveUpdate baseInventory {instances.fleet.roles = settings;});
  # DP-F22: a member kept drained by its settings
  drainedEval = overrideEval {
    spine.machines.spine-a.settings.drained = true;
  };
  # item 16: an underlay MTU for a member whose endpoint is no netif export
  underlayMtuEval = overrideEval {
    leaf.machines.client.settings.underlayMtu = 1450;
  };
  missingNodeEval = mkEvaledAt ./fixtures-missing-node machineConfigs (pairInventory {});
  missingAdjacencyEval = mkEvaledAt ./fixtures-missing-adj machineConfigs (pairInventory {});
  unequalPoolEval = mkEvaled (pairInventory {
    leafSettings.loopback4Pool = "198.18.64.0/18";
  });
  internalPoolOverlapEval = mkEvaled (pairInventory {
    instanceName = "overlap";
    spine = "overlap-a";
    leaf = "overlap-b";
  });
  membershipDriftEval = mkEvaled (pairInventory {
    instanceName = "overlap";
    spine = "overlap-a";
    leaf = "overlap-b";
    spineSettings.loopback4Pool = "198.18.64.0/18";
    leafSettings.loopback4Pool = "198.18.64.0/18";
  });
  poolEvalWithLoopback = value:
    mkEvaled (pairInventory {
      instanceName = "overlap";
      spine = "overlap-a";
      leaf = "overlap-b";
      spineSettings.loopback4Pool = value;
      leafSettings.loopback4Pool = value;
    });
  canonicalPoolEval = poolEvalWithLoopback "198.18.0.1/17";
  malformedPoolEvals = map poolEvalWithLoopback [
    "198.18.0.0"
    "198.18.0.0/33"
    "not-a-cidr"
  ];
  reservedPortRangeEval = mkEvaledWith (
    machineConfigs
    // {
      spine-a = {
        nixpkgs.hostPlatform = "x86_64-linux";
        clanServices.networking.reservedPorts = ["20000-21000"];
      };
    }
  ) (pairInventory {});
  explicitForeignPoolEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.leaf.machines.client.settings.ipv4 = "198.18.128.1";
      instances.mesh = meshInstance 51822;
    }
  );
  crossServicePoolEval = mkEvaled (pairInventory {
    extraInstances.cross = meshInstanceWith 51822 [
      {
        name = "ipv4Pool";
        cidr = "198.18.0.0/18";
      }
      {
        name = "loopback6";
        cidr = "fd68:6868:6868::/64";
      }
    ];
  });
  netifPoolOverlapEval = mkEvaled (pairInventory {
    extraInstances.underlay = {
      module.name = "netif";
      module.input = "self";
      roles.default.machines.spine-a.settings.links.wan = {
        interface = "enp1s0";
        static.ipv4 = ["198.18.0.1/32"];
      };
    };
  });
  ulaPoolOverlapEval = mkEvaled (pairInventory {
    extraInstances.underlay = {
      module.name = "netif";
      module.input = "self";
      roles.default.machines.spine-a.settings.links.wan = {
        interface = "enp1s0";
        static.ipv6 = ["fd64:6464:6464::1/64"];
      };
    };
  });
  kubePoolOverlapEval = mkEvaled (
    baseInventory
    // {
      instances =
        (removeAttrs baseInventory.instances ["cluster-a"])
        // {
          cluster-overlap = baseInventory.instances.cluster-a;
        };
    }
  );

  mtuEval = mkEvaled mtuInventory;
  mtuInventory = lib.recursiveUpdate baseInventory {
    instances = {
      underlay = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines = {
          spine-a.settings = {
            endpoint = "203.0.113.2";
            links.wan = {
              interface = "enp1s0f0np0";
              mtu = 1400;
              static.ipv4 = ["203.0.113.2/30"];
              endpoint = true;
            };
          };
          client.settings = {
            endpoint = "198.51.100.2";
            links.wan = {
              interface = "enp1s0f1np1";
              mtu = 1400;
              static.ipv4 = ["198.51.100.2/30"];
              endpoint = true;
            };
          };
        };
      };
      fleet.roles = {
        spine.machines.spine-a.settings.endpointSources = [
          {
            service = "netif";
            instance = "underlay";
          }
        ];
        leaf.machines.client.settings.endpointSources = [
          {
            service = "netif";
            instance = "underlay";
          }
        ];
      };
    };
  };
  mtuClient = mtuEval.config.nixosConfigurations.client.config;
  # A declared path MTU below the link MTU wins (netif N17).
  pathMtuClient =
    (mkEvaled (
      lib.recursiveUpdate mtuInventory {
        instances.underlay.roles.default.machines.client.settings.links.wan.pathMtu = 1380;
      }
    )).config.nixosConfigurations.client.config;

  originEval = prefixes:
    mkEvaled (
      lib.recursiveUpdate baseInventory {
        instances.zones = {
          module.name = "fabric-origin-fixture";
          module.input = "self";
          roles.default.machines.client.settings = {inherit prefixes;};
        };
      }
    );
  originConfigs = (originEval ["192.168.50.0/24" "fd50::/64"]).config.nixosConfigurations;

  duplicateMembership = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.other = {
        module.name = "routed-fabric";
        module.input = "self";
        roles = {
          spine.machines.spine-a.settings.endpoint = "192.0.2.1";
          leaf.machines.client.settings = {};
        };
      };
    }
  );

  # Endpoint derivation through an export source (the clan-core internet
  # underlay): spines dial each other's underlay hosts; leaves stay
  # outbound-only, so spine-side leaf peers render no Endpoint.
  endpointSourcesEval = clanLib.clan {
    self = {};
    directory = ./fixtures;
    inherit exportInterfaces;
    modules = {
      routed-fabric = module;
      internet = inputs.clan-core + "/clanServices/internet";
    };
    machines = machineConfigs;
    inventory = {
      instances = {
        underlay = {
          module.name = "internet";
          module.input = "self";
          roles.default.machines = {
            spine-a.settings.host = "192.168.1.4";
            spine-b.settings.host = "192.168.1.5";
            client.settings.host = "192.168.1.10";
            admin.settings.host = "192.168.1.11";
            node-a.settings.host = "192.168.1.12";
          };
        };
        fleet =
          baseInventory.instances.fleet
          // {
            roles = {
              spine.settings.loopback6Pool = "fd77::/64";
              leaf.settings.loopback6Pool = "fd77::/64";
              spine.machines = {
                spine-a.settings = {
                  ipv4 = "198.18.77.1";
                  ipv6 = "fd77::1";
                  endpointSources = [
                    {
                      service = "clan-core/internet";
                      instance = "underlay";
                    }
                  ];
                };
                spine-b.settings = {
                  ipv4 = "198.18.77.2";
                  ipv6 = "fd77::2";
                  endpointSources = [
                    {
                      service = "clan-core/internet";
                      instance = "underlay";
                    }
                  ];
                };
              };
              leaf.machines = {
                client.settings = {
                  ipv4 = "198.18.77.10";
                  ipv6 = "fd77::10";
                };
                admin.settings = {
                  ipv4 = "198.18.77.11";
                  ipv6 = "fd77::11";
                  spines = ["spine-a"];
                };
                node-a.settings = {
                  ipv4 = "198.18.77.4";
                  ipv6 = "fd77::4";
                };
              };
            };
          };
      };
    };
  };
  endpointSpineA = endpointSourcesEval.config.nixosConfigurations.spine-a.config;
  endpointSpineB = endpointSourcesEval.config.nixosConfigurations.spine-b.config;
  endpointClient = endpointSourcesEval.config.nixosConfigurations.client.config;
  spineSpineKey = fabric.adjacencyKey "fleet" "spine-a" "spine-b";
  spineSpineInterface = fabric.adjacencyName spineSpineKey;
  peerEndpoint = config: interfaceName: let
    interface = config.networking.ifstate.settings.interfaces.${interfaceName};
  in
    (builtins.head (lib.attrValues interface.wireguard.peers)).endpoint or null;

  afMismatchEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.spine.machines.spine-b.settings.endpoint = "2001:db8::2";
    }
  );
  hostnameEndpointEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.spine.machines.spine-a.settings.endpoint = "spine-a.test";
    }
  );
  wanInventory = lib.recursiveUpdate baseInventory {
    instances.fleet.roles.spine.machines.spine-a.settings.site = "helsinki";
    instances.fleet.roles.spine.machines.spine-b.settings.site = "texas";
  };
  wanEval = mkEvaled wanInventory;
  # both spines name one site: the fast timers between them
  sameSiteEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.fleet.roles.spine.machines.spine-a.settings.site = "home";
      instances.fleet.roles.spine.machines.spine-b.settings.site = "home";
    }
  );
  targetHostOverrideEval =
    mkEvaledWith (
      machineConfigs
      // {
        client = {
          nixpkgs.hostPlatform = "x86_64-linux";
          clan.core.networking.targetHost = "root@[fd77:0:0::10]:22";
        };
      }
    )
    baseInventory;
  forwardingNetifEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.underlay-netif = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines.spine-a.settings.links.wan = {
          interface = "enp1s0";
          dhcp.ipv4 = true;
          # router advertisements are opt-in (netif N48)
          ra = true;
        };
      };
    }
  );
  nonForwardingBorderNetifEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.underlay-netif = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines.client.settings.links.wan = {
          interface = "enp1s0";
          dhcp.ipv4 = true;
          # router advertisements are opt-in (netif N48)
          ra = true;
        };
      };
    }
  );
  reservedPortsEval =
    mkEvaledWith (
      machineConfigs
      // {
        client = {
          nixpkgs.hostPlatform = "x86_64-linux";
          clanServices.networking.reservedPorts = [
            "30000-32767"
            "51820"
          ];
        };
      }
    ) (lib.recursiveUpdate baseInventory {
      instances = {
        underlay-netif = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.client.settings.links.wan = {
            interface = "enp1s0";
            static.ipv4 = ["192.0.2.10/32"];
          };
        };
        mesh = meshInstance 51822;
      };
    });
  deployInstance = endpoint: {
    module.name = "netif";
    module.input = "self";
    roles.default.machines.client.settings = {
      inherit endpoint;
      targetHost = true;
    };
  };
  meshInstanceWith = port: pools: {
    module.name = "foreign-overlay";
    module.input = "self";
    roles.default.machines.client.settings = {
      inherit port pools;
      address = "10.42.0.1";
    };
  };
  # The pools wireguard-mesh's `mesh` instance held in these fixtures.
  meshInstance = port:
    meshInstanceWith port [
      {
        name = "ipv4Pool";
        cidr = "198.18.128.0/17";
      }
      {
        name = "loopback6";
        cidr = "fd66:6666:6666::/64";
      }
    ];
  targetHostFabricEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.deploy = deployInstance "198.18.77.10";
    }
  );
  clientTransfer = client.clan.networkFacts.fabric.fleet.adjacencies.spine-a.ipv4;
  targetHostTransferEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.deploy = deployInstance clientTransfer;
    }
  );
  targetHostTunnelEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.deploy = deployInstance "10.42.0.1";
      instances.mesh = meshInstance 51820;
    }
  );
  meshPortCollisionEval = mkEvaled (
    lib.recursiveUpdate baseInventory {
      instances.mesh = meshInstance 20001;
    }
  );
in {
  # One whole configuration per role evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [portClient portSpine];

  rendering = {
    # D73 (I9): BGP and BFD answer a link's peer address only, sent to
    # this end's address on the link; no port is open per interface or
    # globally, and the multihop BFD port is closed on fabric links.
    # The behaviour proof is hostile-fabric F03, F04, F23, F24.
    test_bgpBfdExposureIsScoped = {
      expr = let
        rules = spine.networking.firewall.extraInputRules;
        links = builtins.attrValues spine.clan.networkFacts.fabric.fleet.adjacencies;
        remoteOf = link: family: configs.${link.remote}.config.clan.networkFacts.fabric.fleet.adjacencies.spine-a.${family};
      in {
        globalTcp = spine.networking.firewall.allowedTCPPorts;
        globalBfd = lib.any (port: lib.elem port spine.networking.firewall.allowedUDPPorts) [3784 4784];
        perInterface = lib.all (interface: !(lib.elem 179 interface.allowedTCPPorts) && interface.allowedUDPPorts == []) (builtins.attrValues spine.networking.firewall.interfaces);
        perLink =
          lib.all (
            link:
              lib.hasInfix ''iifname "${link.interface}" ip saddr ${remoteOf link "ipv4"} ip daddr ${link.ipv4} tcp dport 179 accept'' rules
              && lib.hasInfix ''iifname "${link.interface}" ip saddr ${remoteOf link "ipv4"} ip daddr ${link.ipv4} udp dport 3784 ip ttl 255 accept'' rules
              && lib.hasInfix ''iifname "${link.interface}" ip6 saddr ${remoteOf link "ipv6"} ip6 daddr ${link.ipv6} tcp dport 179 accept'' rules
              && lib.hasInfix ''iifname "${link.interface}" ip6 saddr ${remoteOf link "ipv6"} ip6 daddr ${link.ipv6} udp dport 3784 ip6 hoplimit 255 accept'' rules
          )
          links;
        someLink = links != [];
        noMultihopBfd = !(lib.hasInfix "4784" rules);
        noGtsm = !(lib.hasInfix "ttl-security" spine.services.frr.config);
        # no rule opens BGP outside a fabric link (there is no upstream
        # session; outside traffic arrives by `edge`)
        bgpOnLinksOnly = lib.all (line: !(lib.hasInfix "dport 179" line) || lib.hasPrefix "iifname" (lib.trim line)) (lib.splitString "\n" rules);
      };
      expected = {
        globalTcp = [];
        globalBfd = false;
        perInterface = true;
        perLink = true;
        someLink = true;
        noMultihopBfd = true;
        noGtsm = true;
        bgpOnLinksOnly = true;
      };
    };
    test_wireguardPortsReserved = {
      expr = client.boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports";
      expected = "20001,20002";
    };
    test_sharedIfstateModuleDeduplicatesAndMergesReservations = {
      expr = reservedPortsEval.config.nixosConfigurations.client.config.boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports";
      expected = "30000-32767,51820,20001,20002,51822";
    };
    test_publicNodeAllocation = {
      expr = {
        inherit (allocatedClient.clan.networkFacts.fabric.fleet) ipv4 ipv6 asn;
      };
      expected = {
        ipv4 = "198.18.0.10";
        ipv6 = "fd64:6464:6464::10";
        asn = 4200000010;
      };
    };
    test_forwardingNetifAcceptsRouterAdvertisements = {
      expr = forwardingNetifEval.config.nixosConfigurations.spine-a.config.networking.ifstate.settings.interfaces.enp1s0.sysctl.ipv6.accept_ra;
      expected = 2;
    };
    test_nonForwardingBorderUsesHostRouterAdvertisementMode = {
      expr = nonForwardingBorderNetifEval.config.nixosConfigurations.client.config.networking.ifstate.settings.interfaces.enp1s0.sysctl.ipv6.accept_ra;
      expected = 1;
    };
    test_stabilityProfilesAndRecovery = {
      expr = let
        wanConfig = wanEval.config.nixosConfigurations.spine-a.config.services.frr.config;
        sameSite = sameSiteEval.config.nixosConfigurations.spine-a.config.services.frr.config;
      in {
        siteBfd = lib.hasInfix "profile site" spine.services.frr.config;
        # specs/gateway.md §16.3 point 3: no site named means the wan
        # timers; the site timers need both ends to name the same site
        siteTimers = lib.hasInfix "timers 3 9" sameSite && lib.hasInfix "bfd profile site" sameSite;
        unsetIsWan = !(lib.hasInfix "timers 3 9" spine.services.frr.config) && lib.hasInfix "timers 10 30" spine.services.frr.config;
        # point 2: graceful restart on the fabric, BFD still authoritative
        gracefulRestart = lib.hasInfix "bgp graceful-restart preserve-fw-state" spine.services.frr.config && lib.hasInfix "bfd check-control-plane-failure" spine.services.frr.config;
        zebra = spine.services.frr.zebra.extraOptions;
        # point 9: a leaf marks what it learns NO_EXPORT, a spine does not
        leafNoExport = lib.hasInfix "set community no-export additive" configs.client.config.services.frr.config;
        spineExports = !(lib.hasInfix "no-export" spine.services.frr.config);
        siteDefaultsImplicit = !(lib.hasInfix "receive-interval 300" spine.services.frr.config);
        plainBfd = lib.hasInfix " bfd\n" spine.services.frr.config;
        wanBfd = lib.hasInfix "bfd profile wan" wanConfig;
        wanTimers = lib.hasInfix "timers 10 30" wanConfig;
        # DP-F31: no DelayOpen anywhere (FRR 10.7.1 aborts when
        # ConnectRetry expires while DelayOpen runs)
        delayOpen = lib.hasInfix "delayopen" wanConfig || lib.hasInfix "delayopen" node.services.frr.config;
        connectRetry = lib.hasInfix "timers connect 10" wanConfig && !(lib.hasInfix "timers connect 5" wanConfig);
      };
      expected = {
        siteBfd = true;
        siteTimers = true;
        unsetIsWan = true;
        gracefulRestart = true;
        zebra = ["-r" "-K120"];
        leafNoExport = true;
        spineExports = true;
        siteDefaultsImplicit = true;
        plainBfd = true;
        wanBfd = true;
        wanTimers = true;
        delayOpen = false;
        connectRetry = true;
      };
    };
    # DP-F4: a prefix-list is named after its session, never after its
    # content, and every route-map has its two entries always. So a
    # reload edits list entries in place and never touches a route-map
    # (a route-map entry without its match line permits everything).
    test_prefixListNamesAreStable = let
      conf = spine.services.frr.config;
      lines = lib.splitString "\n" conf;
      listNames = lib.unique (map (line: builtins.elemAt (lib.splitString " " (lib.trim line)) 2) (builtins.filter (line: builtins.match " *(ip|ipv6) prefix-list rf_[0-9a-f]{16}_r.*" line != null) lines));
      session = frr.symbol (fabric.adjacencyKey "fleet" "spine-a" "client");
      mapEntries = name: builtins.filter (lib.hasPrefix "route-map ${name} permit ") (map lib.trim lines);
    in {
      expr = {
        shape = lib.all (name: builtins.match "rf_[0-9a-f]{16}_r(in|out)[46]_[hr]" name != null) listNames;
        # four sessions, two directions, two families, two lists
        count = builtins.length listNames;
        contentNamed = lib.hasInfix "prefix-list rf_p4_" conf || lib.hasInfix "prefix-list rf_p6_" conf;
        entries = mapEntries "${session}_rin4";
        matches = lib.hasInfix "match ip address prefix-list ${session}_rin4_h" conf && lib.hasInfix "match ip address prefix-list ${session}_rin4_r" conf;
        delayTimer = lib.hasInfix "route-map delay-timer" conf;
      };
      expected = {
        shape = true;
        count = 32;
        contentNamed = false;
        entries = ["route-map ${session}_rin4 permit 10" "route-map ${session}_rin4 permit 20"];
        matches = true;
        delayTimer = false;
      };
    };

    # DP-F21: a leaf is sent the routes of its access level and no more
    # (beside the loopback pool, which every member consumes). `member`:
    # nothing else. `client`: the clusters' fabric pools, the private
    # LoadBalancer addresses. `admin`: also the pod blocks and the
    # Service CIDRs (T19: always, as one prefix each). A Kubernetes node:
    # every LoadBalancer block and the pod blocks, whatever its access.
    test_routesByAccessLevel = let
      got = config: name: builtins.filter (entry: !(lib.hasPrefix "198.18." entry)) (sessionPolicy config name "spine-a").rin4;
      memberEval = overrideEval {leaf.machines.client.settings.access = "member";};
    in {
      expr = {
        member = got memberEval.config.nixosConfigurations.client.config "client";
        client = got client "client";
        admin = got configs.admin.config "admin";
        node = got node "node-a";
        nodeAccess = node.clan.networkFacts.fabric.fleet.access;
        # a node of a cluster originates its Service CIDR, as one prefix
        nodeOriginates = lib.hasInfix "network 10.2.0.0/16" node.services.frr.config;
        leafOriginatesNone = lib.hasInfix "network 10.2.0.0/16" client.services.frr.config;
      };
      expected = {
        member = [];
        client = ["172.16.1.0/24 ge 32 le 32" "172.16.2.0/24 ge 32 le 32"];
        admin = [
          "172.16.1.0/24 ge 32 le 32"
          "172.16.2.0/24 ge 32 le 32"
          "10.1.0.0/16 ge 24 le 24"
          "10.3.0.0/16 ge 24 le 24"
          "10.2.0.0/16"
          "10.4.0.0/16"
        ];
        node = ["172.16.1.0/24 ge 32 le 32" "172.16.2.0/24 ge 32 le 32" "10.1.0.0/16 ge 24 le 24" "10.3.0.0/16 ge 24 le 24"];
        nodeAccess = "member";
        nodeOriginates = true;
        leafOriginatesNone = false;
      };
    };

    # R19 (DP-F21): a node announces its Service aggregates to every
    # fabric peer only while a route from its Cilium session (::1) is in
    # the BGP table; a member with no cluster renders no condition.
    test_serviceAggregatesFollowCilium = let
      lines = config: map lib.trim (lib.splitString "\n" config.services.frr.config);
      has = config: line: lib.elem line (lines config);
      # every fabric neighbor (not the Cilium session)
      peers = config:
        lib.unique (map (line: builtins.elemAt (lib.splitString " " line) 1) (
          builtins.filter (line: lib.hasPrefix "neighbor " line && lib.hasInfix " remote-as " line && !(lib.hasPrefix "neighbor ::1 " line)) (lines config)
        ));
      conditioned = config:
        map (
          peer:
            if lib.hasInfix ":" peer
            then has config "neighbor ${peer} advertise-map rf_svc6 exist-map rf_cilium_up"
            else has config "neighbor ${peer} advertise-map rf_svc4 exist-map rf_cilium_up"
        ) (peers config);
    in {
      expr = {
        node = lib.unique (conditioned node) ++ [(builtins.length (peers node) >= 2)];
        lists = {
          four = has node "ip prefix-list rf_svc4 seq 5 permit 10.2.0.0/16";
          six = has node "ipv6 prefix-list rf_svc6 seq 5 permit fd10:2::/112";
          exist = has node "match peer ::1";
          timer = has node "bgp conditional-advertisement timer 5";
        };
        spine = lib.hasInfix "advertise-map" spine.services.frr.config;
        leaf = lib.hasInfix "advertise-map" client.services.frr.config;
      };
      expected = {
        node = [true true];
        lists = {
          four = true;
          six = true;
          exist = true;
          timer = true;
        };
        spine = false;
        leaf = false;
      };
    };

    # DP-F5: every fabric session has a hard prefix limit per family,
    # counted from its contract and rounded up to a power of two; past
    # it the session is torn down alone and returns after five minutes.
    test_fabricRouteLimitIsHard = {
      expr = let
        fabricLines = builtins.filter (lib.hasInfix "maximum-prefix") (lib.splitString "\n" spine.services.frr.config);
      in {
        limits = lib.unique (map (line: lib.last (lib.splitString "maximum-prefix " line)) fabricLines);
        count = builtins.length fabricLines;
        warningOnly = lib.hasInfix "warning-only" spine.services.frr.config;
      };
      expected = {
        # members, origins, pod blocks, 1024 LoadBalancer addresses for
        # each of the fixture's three clusters (an IPv6 /64 pool) and the
        # margin
        limits = ["4096 restart 5"];
        count = 8;
        warningOnly = false;
      };
    };
    # DP-F5: the LoadBalancer routes are counted per cluster: its
    # fabric-delivered pools in the larger family, at most 1024 for one
    # cluster
    test_serviceRoutesPerCluster = {
      expr = {
        one = fabric.serviceRoutes 1024 [["172.16.1.0/24" "fd11:1::/120"]];
        three = fabric.serviceRoutes 1024 [
          ["172.16.1.0/24" "fd11:1::/120"]
          ["172.16.2.0/25" "fd11:2::/64"]
          ["172.16.3.0/26" "172.16.4.0/26" "fd11:3::/122"]
        ];
        none = fabric.serviceRoutes 1024 [];
      };
      expected = {
        one = 256;
        three = 256 + 1024 + 128;
        none = 0;
      };
    };
    # R8: no maximum-paths line: FRR's default (its compile-time limit,
    # 64) is the width, and a rendered default would make every reload's
    # diff non-empty; there is no member option
    test_maximumPathsIsFrrDefault = {
      expr = let
        lines = config: builtins.filter (lib.hasInfix "maximum-paths") (lib.splitString "\n" config.services.frr.config);
      in {
        spine = lines spine;
        client = lines client;
        noOption = !(spine.clan.networkFacts.fabric.fleet ? maximumPaths);
      };
      expected = {
        spine = [];
        client = [];
        noOption = true;
      };
    };
    # DP-F22: `settings.drained` puts the drain into frr.conf (a reload
    # keeps it) and into the facts; the default renders neither line.
    test_drainedSetting = let
      drained = drainedEval.config.nixosConfigurations.spine-a.config;
      lines = config: map lib.trim (lib.splitString "\n" config.services.frr.config);
      count = line: config: builtins.length (builtins.filter (entry: entry == line) (lines config));
    in {
      expr = {
        drained = {
          gshut = count "bgp graceful-shutdown" drained;
          bfdShutdown = count "shutdown" drained;
          fact = drained.clan.networkFacts.fabric.fleet.drained;
        };
        serving = {
          gshut = count "bgp graceful-shutdown" spine;
          bfdShutdown = count "shutdown" spine;
          fact = spine.clan.networkFacts.fabric.fleet.drained;
        };
        # the peer of a drained spine renders as before
        peerUnchanged = drainedEval.config.nixosConfigurations.client.config.services.frr.config == client.services.frr.config;
      };
      expected = {
        drained = {
          gshut = 1;
          # BFD stays up in a persistent drain (R28): admin down is for
          # the stop path only (`fabric-drain stop`)
          bfdShutdown = 0;
          fact = true;
        };
        serving = {
          gshut = 0;
          bfdShutdown = 0;
          fact = false;
        };
        peerUnchanged = true;
      };
    };
    # DP-F18 (item 10): ECMP hashes per flow (L4) on every member
    test_multipathHashPerFlow = {
      expr = map (config: {
        ipv4 = config.boot.kernel.sysctl."net.ipv4.fib_multipath_hash_policy";
        ipv6 = config.boot.kernel.sysctl."net.ipv6.fib_multipath_hash_policy";
      }) [spine client node];
      expected = lib.replicate 3 {
        ipv4 = 1;
        ipv6 = 1;
      };
    };
    # R10: a host set is one prefix-list, shared by every session that
    # carries it
    test_sharedHostPrefixList = {
      expr = builtins.length (
        builtins.filter (lib.hasInfix "permit 198.18.77.10/32 ge 32 le 32") (lib.splitString "\n" spine.services.frr.config)
      );
      # the client's own on its session; every other session carries
      # the loopback pool (D77, consumption by pool)
      expected = 1;
    };
    # R2: a deploy that changes frr.conf reloads FRR; it restarts nothing
    test_frrDeployReloads = {
      expr = map (config: config.systemd.services.frr.reloadIfChanged) [spine client node];
      expected = lib.replicate 3 true;
    };
    test_oneInterfacePerAdjacency = {
      expr = {
        dualHomedLeaf = builtins.length (builtins.attrNames (interfacesFor client));
        singleHomedLeaf = builtins.length (builtins.attrNames (interfacesFor admin));
        spineA = builtins.length (builtins.attrNames (interfacesFor spine));
        spineB = builtins.length (builtins.attrNames (interfacesFor spineB));
      };
      expected = {
        dualHomedLeaf = 2;
        singleHomedLeaf = 1;
        spineA = 4;
        spineB = 3;
      };
    };
    test_derivedSpinePairAdjacency = {
      expr = let
        remoteNames =
          builtins.attrNames
          evaled.config.nixosConfigurations.spine-a.config.clan.networkFacts.fabric.fleet.adjacencies;
      in {
        # The spine<->spine adjacency exists with no settings on either side.
        spinePairOnA = builtins.elem "spine-b" remoteNames;
        spinePairOnB = builtins.elem "spine-a" (
          builtins.attrNames
          evaled.config.nixosConfigurations.spine-b.config.clan.networkFacts.fabric.fleet.adjacencies
        );
        noLeafLeaf =
          !(builtins.elem "client" (
            builtins.attrNames
            evaled.config.nixosConfigurations.admin.config.clan.networkFacts.fabric.fleet.adjacencies
          ));
      };
      expected = {
        spinePairOnA = true;
        spinePairOnB = true;
        noLeafLeaf = true;
      };
    };
    test_namesPortsAndMtu = {
      expr = lib.sortOn (entry: entry.listenPort) (
        lib.mapAttrsToList (
          name: interface: let
            peer = builtins.head (lib.attrValues interface.wireguard.peers);
          in {
            nameLength = lib.stringLength name;
            peerCount = builtins.length (lib.attrValues interface.wireguard.peers);
            inherit (interface.link) mtu;
            listenPort = interface.wireguard.listen_port;
            allowedDefaultAclOnly = !(lib.hasInfix "0.0.0.0/0" (builtins.toJSON peer.allowedips));
          }
        ) (interfacesFor client)
      );
      expected = [
        {
          nameLength = 15;
          peerCount = 1;
          mtu = 1420;
          listenPort = 20001;
          allowedDefaultAclOnly = true;
        }
        {
          nameLength = 15;
          peerCount = 1;
          mtu = 1420;
          listenPort = 20002;
          allowedDefaultAclOnly = true;
        }
      ];
    };
    test_netifExportMtuDerivation = {
      expr = map (interface: interface.link.mtu) (builtins.attrValues (interfacesFor mtuClient));
      expected = [
        1320
        1320
      ];
    };
    # item 16: `underlayMtu` sets the underlay of a member with no netif
    # export (1450 - 80 on both of its links; the default is 1500), and a
    # netif export still wins over it
    test_underlayMtuSetting = {
      expr = {
        set = map (interface: interface.link.mtu) (builtins.attrValues (interfacesFor underlayMtuEval.config.nixosConfigurations.client.config));
        # R28 (A10): both set and different is an eval error; equal is fine
        conflict =
          failedAssertion
          (mkEvaled (
            lib.recursiveUpdate mtuInventory {
              instances.fleet.roles.leaf.machines.client.settings.underlayMtu = 1450;
            }
          )).config.nixosConfigurations.client.config "Set the path MTU on the netif link";
        equal = map (interface: interface.link.mtu) (builtins.attrValues (interfacesFor
          (mkEvaled (
            lib.recursiveUpdate mtuInventory {
              instances.fleet.roles.leaf.machines.client.settings.underlayMtu = 1400;
            }
          )).config.nixosConfigurations.client.config));
      };
      expected = {
        set = [1370 1370];
        conflict = true;
        equal = [1320 1320];
      };
    };
    test_netifPathMtuPreferred = {
      expr = map (interface: interface.link.mtu) (builtins.attrValues (interfacesFor pathMtuClient));
      expected = [
        1300
        1300
      ];
    };
    test_netifAndFabricShareIfstateBase = {
      expr = {
        version = mtuClient.networking.ifstate.package.version;
        networkd = mtuClient.systemd.network.enable;
        useNetworkd = mtuClient.networking.useNetworkd;
      };
      expected = {
        version = "2.5.4";
        networkd = false;
        useNetworkd = false;
      };
    };
    test_endpointSourcesResolution = {
      expr = let
        leafInterfaces =
          lib.filterAttrs (
            n: _: lib.hasPrefix "rf" n && !lib.hasPrefix "rflo" n && n != spineSpineInterface
          )
          endpointSpineA.networking.ifstate.settings.interfaces;
      in {
        spinePairOnA = peerEndpoint endpointSpineA spineSpineInterface;
        spinePairOnB = peerEndpoint endpointSpineB spineSpineInterface;
        leafPeersOnSpineHaveNoEndpoint = lib.all (
          interface: (builtins.head (lib.attrValues interface.wireguard.peers)).endpoint or null == null
        ) (builtins.attrValues leafInterfaces);
        dualHomedLeafDialsBothSpines =
          (peerEndpoint endpointClient "rfd0d91d1f47a84" == "192.168.1.4:20001")
          && (peerEndpoint endpointClient "rfaa5538a64228d" == "192.168.1.5:20002");
      };
      expected = {
        spinePairOnA = "192.168.1.5:20006";
        spinePairOnB = "192.168.1.4:20006";
        leafPeersOnSpineHaveNoEndpoint = true;
        dualHomedLeafDialsBothSpines = true;
      };
    };
    test_wireguardLinkLocalAddressing = {
      expr = let
        interfaces = builtins.attrValues (interfacesFor spine);
      in {
        linkLocal =
          lib.all (
            interface:
              lib.any (
                address: builtins.isString address && lib.hasPrefix "fe80::" address && lib.hasSuffix "/64" address
              )
              interface.addresses
          )
          interfaces;
        transferScope =
          lib.all (
            interface:
              lib.all (address: address.scope == "link") (builtins.filter builtins.isAttrs interface.addresses)
          )
          interfaces;
      };
      expected = {
        linkLocal = true;
        transferScope = true;
      };
    };
    test_loopbackAndIntegratedFrr = {
      expr = {
        addresses =
          spine.networking.ifstate.settings.interfaces.${spine.clan.networkFacts.fabric.fleet.loopback}.addresses;
        bgpd = spine.services.frr.bgpd.enable;
        bfdd = spine.services.frr.bfdd.enable;
        bfd = lib.hasInfix "bfd" spine.services.frr.config;
        originatesStable =
          lib.hasInfix "network 198.18.77.1/32" spine.services.frr.config
          && lib.hasInfix "network fd77::1/128" spine.services.frr.config;
        nextHopSelf = lib.hasInfix "next-hop-self" spine.services.frr.config;
        leafNextHopSelf = lib.hasInfix "next-hop-self" client.services.frr.config;
        ibgp = lib.hasInfix "route-reflector" spine.services.frr.config;
        preferredSource =
          lib.hasInfix "set src 198.18.77.1" spine.services.frr.config
          && lib.hasInfix "set src fd77::1" spine.services.frr.config
          && lib.hasInfix "ip protocol bgp route-map rf_source4" spine.services.frr.config
          && lib.hasInfix "ipv6 protocol bgp route-map rf_source6" spine.services.frr.config;
      };
      expected = {
        addresses = [
          "198.18.77.1/32"
          "fd77::1/128"
        ];
        bgpd = true;
        bfdd = true;
        bfd = true;
        originatesStable = true;
        nextHopSelf = true;
        preferredSource = true;
        leafNextHopSelf = false;
        ibgp = false;
      };
    };
    # SPEC.md D72: every routed-fabric machine checks its rendered
    # frr.conf with `vtysh --dryrun` at build time (lib/frr-check.nix).
    test_frrConfigCheckedAtBuild = {
      expr = map (config: {
        enabled = config.clanServices.frr.checkConfig;
        checked = builtins.any (check: check.name == "frr-conf-check") config.system.checks;
      }) [spine client node];
      expected = lib.replicate 3 {
        enabled = true;
        checked = true;
      };
    };
    # Each member of a cluster exports its facts: a cluster with two
    # members renders its Cilium neighbor block once on each.
    test_ciliumNeighborOnce = let
      twice = mkEvaled (lib.recursiveUpdate baseInventory {
        instances.cluster-a.roles.default.machines.spine-a = {};
      });
      count = config: lib.length (lib.filter (line: lib.trim line == "neighbor ::1 remote-as 4200000001") (lib.splitString "\n" config.services.frr.config));
    in {
      expr = count twice.config.nixosConfigurations.node-a.config;
      expected = 1;
    };
    test_localCiliumFrr = {
      expr = {
        peer = lib.hasInfix "neighbor ::1 remote-as 4200000001" node.services.frr.config;
        extendedNextHop = lib.hasInfix "neighbor ::1 capability extended-nexthop" node.services.frr.config;
        bfd = lib.hasInfix "neighbor ::1 bfd" node.services.frr.config;
        nextHopRewrite =
          lib.hasInfix "set ip next-hop 198.18.77.4" node.services.frr.config
          && lib.hasInfix "set ipv6 next-hop global fd77::4" node.services.frr.config;
        podPolicy = lib.hasInfix "10.1.0.0/16 ge 24 le 24" node.services.frr.config;
        vipPolicy = lib.hasInfix "172.16.1.0/24 ge 32 le 32" node.services.frr.config;
        secondClusterPeer = lib.hasInfix "neighbor ::1 remote-as 4200000002" evaled.config.nixosConfigurations.spine-b.config.services.frr.config;
        secondClusterPods = lib.hasInfix "10.3.0.0/16 ge 24 le 24" node.services.frr.config;
        # DP-F5: the node's own Cilium session has a hard limit too
        routeLimitHard =
          lib.hasInfix "neighbor ::1 maximum-prefix ${toString frr.routeLimit} restart 5" node.services.frr.config
          && !(lib.hasInfix "warning-only" node.services.frr.config);
      };
      expected = {
        peer = true;
        extendedNextHop = true;
        bfd = false;
        nextHopRewrite = true;
        podPolicy = true;
        vipPolicy = true;
        secondClusterPeer = true;
        secondClusterPods = true;
        routeLimitHard = true;
      };
    };
  };

  policy = {
    test_clientVipsOnly = {
      expr = {
        text = builtins.toJSON (allowedFor client);
        pods = lib.hasInfix "10.1.0.0/16" (builtins.toJSON (allowedFor client));
        services = lib.hasInfix "10.2.0.0/16" (builtins.toJSON (allowedFor client));
      };
      expected = {
        text = builtins.toJSON (allowedFor client);
        pods = false;
        services = false;
      };
    };
    test_adminPodsAndServices = {
      expr = let
        text = builtins.toJSON (allowedFor admin);
      in {
        pods = lib.hasInfix "10.1.0.0/16" text;
        services = lib.hasInfix "10.2.0.0/16" text;
      };
      expected = {
        pods = true;
        services = true;
      };
    };
    # D73: what a Kubernetes node originates is what its peer may
    # address on it (the link's destinations), no longer part of the
    # WireGuard ACL (the ACL is the sources the peer may send)
    test_kubernetesLocalAdvertisements = {
      expr = let
        text = builtins.toJSON (map (link: link.destinations) (builtins.attrValues node.clan.networkFacts.fabric.fleet.adjacencies));
      in {
        pods = lib.hasInfix "10.1.0.0/16" text;
        services = lib.hasInfix "10.2.0.0/16" text;
      };
      expected = {
        pods = true;
        services = true;
      };
    };
    test_spineReadvertisesWithAclParity = {
      expr = {
        vip = lib.hasInfix "172.16.1.0/24" (builtins.toJSON (allowedFor spine));
        pod = lib.hasInfix "10.1.0.0/16" (builtins.toJSON (allowedFor spine));
        policy = lib.hasInfix "172.16.1.0/24 ge 32 le 32" spine.services.frr.config;
      };
      expected = {
        vip = true;
        pod = true;
        policy = true;
      };
    };
  };

  spinePair = {
    # R1: dedicated spines pass pod routes between leaves that hang on
    # different spines; the same set on both ends of the pair
    test_spinePairCarriesLeafRoutes = {
      expr = let
        pods4 = "10.5.0.0/16 ge 26 le 26";
        pods6 = "fd10:1::/56 ge 64 le 64";
        onEnd = config: localName: remoteName: let
          policy = sessionPolicy config localName remoteName;
          acl = aclOf config remoteName;
        in {
          import = builtins.elem pods4 policy.rin4 && builtins.elem pods6 policy.rin6;
          export = builtins.elem pods4 policy.rout4 && builtins.elem pods6 policy.rout6;
          acl = builtins.elem "10.5.0.0/16" acl && builtins.elem "fd10:1::/56" acl;
        };
      in {
        spineA = onEnd splitSpineA "spine-a" "spine-b";
        spineB = onEnd splitSpineB "spine-b" "spine-a";
        symmetric = (sessionPolicy splitSpineA "spine-a" "spine-b").rin4 == (sessionPolicy splitSpineB "spine-b" "spine-a").rout4;
      };
      expected = let
        end = {
          import = true;
          export = true;
          acl = true;
        };
      in {
        spineA = end;
        spineB = end;
        symmetric = true;
      };
    };
    # R11: the pod route length is the cluster's published pod block
    test_podMaskFromClusterFacts = {
      expr = {
        split = builtins.elem "10.5.0.0/16 ge 26 le 26" (sessionPolicy splitSpineA "spine-a" "isolated-a").rin4;
        default = lib.hasInfix "10.1.0.0/16 ge 24 le 24" node.services.frr.config;
        bundleDefault = import ../../../lib/kube-cluster/pod-mask.nix;
      };
      expected = {
        split = true;
        default = true;
        bundleDefault = {
          ipv4 = 24;
          ipv6 = 64;
        };
      };
    };
  };

  firewall = {
    # R5, D75: the fabric is no trust zone, and there is no option to
    # make it one (`firewall.trust` is gone)
    test_fabricLinksNeverTrusted = {
      expr = map (config: builtins.filter (lib.hasPrefix "rf") config.networking.firewall.trustedInterfaces) [spine client node];
      expected = [[] [] []];
    };
    # D73: the guard. Every member with an adjacency has the table and
    # its chains; rule text is not compared (the hostile suites prove
    # the behaviour).
    test_guardOnEveryMember = {
      expr = let
        table = config: config.networking.nftables.tables."routed-fabric-fleet".content or "";
        chains = ["chain ingress {" "chain forward {" "chain from_fabric {" "chain into_fabric {" "chain egress {"];
        shaped = config: lib.all (chain: lib.hasInfix chain (table config)) chains;
        linkChains = config:
          lib.all (link: lib.hasInfix "chain link_${link.interface} {" (table config)) (
            builtins.attrValues config.clan.networkFacts.fabric.fleet.adjacencies
          );
      in {
        everyMember = lib.all shaped [spine client node];
        everyLink = lib.all linkChains [spine client node];
        # only a spine relays between fabric links
        relayOnSpineOnly = let
          fromFabric = config: builtins.head (lib.splitString "chain into_fabric {" (lib.last (lib.splitString "chain from_fabric {" (table config))));
          relays = config: lib.hasInfix ''oifname { "rf'' (fromFabric config);
        in {
          spine = relays spine;
          leaf = relays client;
        };
        # D75 (A5): F is the pools and nothing else, so a member that
        # joins changes no other member's sets
        fabricIsPools = let
          setOf = name: config: builtins.head (lib.splitString "}" (lib.last (lib.splitString "set ${name} {" (table config))));
        in
          map (config: {
            four = lib.hasInfix "198.18.0.0/17, 198.19.0.0/16" (setOf "fabric4" config) && !(lib.hasInfix "/32" (setOf "fabric4" config));
            six = lib.hasInfix "fd77::/64" (setOf "fabric6" config) && !(lib.hasInfix "/128" (setOf "fabric6" config));
          }) [spine client];
        waitsForGuard = builtins.length spine.systemd.services.frr.serviceConfig.ExecStartPre >= 1;
        transitAccept = lib.hasInfix "routed-fabric transit" spine.networking.firewall.extraForwardRules;
        # R6: on every member only root and FRR send BGP and BFD on a
        # fabric link; BGP on the loopback is root's on a Cilium member
        fabricControlForFrr = map (config: {
          bgp = lib.hasInfix ''tcp dport 179 meta skuid != { root, frr } counter reject comment "BGP and BFD on a fabric link are for FRR"'' (table config);
          bfd = lib.hasInfix ''udp dport { 3784, 3785, 4784 } meta skuid != { root, frr } counter reject'' (table config);
          loopback = lib.hasInfix ''oifname "lo" tcp dport 179 meta skuid != 0'' (table config);
          checked = lib.hasInfix "skuid != { root, nobody }" config.networking.nftables.preCheckRuleset;
        }) [spine client node];
        # A12: Cilium's links are local on a Cilium member only
        podLinks = map (config: lib.hasInfix ''"lxc*"'' (table config)) [spine client node];
      };
      expected = {
        everyMember = true;
        everyLink = true;
        relayOnSpineOnly = {
          spine = true;
          leaf = false;
        };
        fabricIsPools = lib.replicate 2 {
          four = true;
          six = true;
        };
        waitsForGuard = true;
        transitAccept = true;
        fabricControlForFrr = [
          {
            bgp = true;
            bfd = true;
            loopback = false;
            checked = true;
          }
          {
            bgp = true;
            bfd = true;
            loopback = false;
            checked = true;
          }
          {
            bgp = true;
            bfd = true;
            loopback = true;
            checked = true;
          }
        ];
        podLinks = [false false true];
      };
    };
    # D73: one value per adjacency. What one end accepts as a source is
    # what the other end is sent routes for; WireGuard carries exactly
    # the sources; no fabric link has a 0/0 ACL.
    test_contractMirror = {
      expr = let
        members = ["spine-a" "client" "node-a"];
        links = name: configs.${name}.config.clan.networkFacts.fabric.fleet.adjacencies;
        transfer = name: remote: let
          link = (links name).${remote};
        in ["${link.ipv4}/32" "${link.ipv6}/128"];
        pairs = lib.concatMap (name: map (remote: {inherit name remote;}) (builtins.attrNames (links name))) members;
        known = builtins.filter (pair: lib.elem pair.remote members) pairs;
        mirrored = pair: let
          own = (links pair.name).${pair.remote};
          other = (links pair.remote).${pair.name};
        in
          lib.sort builtins.lessThan (lib.subtractLists (transfer pair.remote pair.name) own.sources)
          == lib.sort builtins.lessThan (lib.subtractLists (transfer pair.remote pair.name) other.destinations);
      in {
        somePairs = known != [];
        mirror = lib.all mirrored known;
        aclIsSources = lib.all (pair: let own = (links pair.name).${pair.remote}; in own.allowedIPs == own.sources) pairs;
        noZeroAcl = lib.all (pair: lib.all (prefix: !(lib.hasSuffix "/0" prefix)) (links pair.name).${pair.remote}.allowedIPs) pairs;
      };
      expected = {
        somePairs = true;
        mirror = true;
        aclIsSources = true;
        noZeroAcl = true;
      };
    };
    # D73 (I6): `access` is enforced on the spine. A client is sent no
    # pod and no Service route, so it may address neither.
    # D77: consumption by pool. A member that joins (admin,
    # on spine-a only) changes its spine's rendering and nothing of
    # another leaf: not its FRR configuration, its WireGuard ACLs or its
    # guard table. A spine still imports each leaf's own addresses
    # exactly.
    test_memberJoinTouchesSpinesOnly = let
      inherit (baseInventory.instances) fleet;
      withoutAdmin = mkEvaled {
        instances =
          baseInventory.instances
          // {
            fleet =
              fleet
              // {
                roles =
                  fleet.roles
                  // {
                    leaf =
                      fleet.roles.leaf
                      // {
                        machines = removeAttrs fleet.roles.leaf.machines ["admin"];
                      };
                  };
              };
          };
      };
      before = withoutAdmin.config.nixosConfigurations;
      rendering = config: {
        frr = config.services.frr.config;
        acl = allowedFor config;
        guard = config.networking.nftables.tables."routed-fabric-fleet".content;
      };
    in {
      expr = {
        client = rendering before.client.config == rendering client;
        node = rendering before.node-a.config == rendering node;
        spine = (rendering before.spine-a.config).guard == (rendering spine).guard;
        poolImport = builtins.elem "198.18.0.0/17 ge 32 le 32" (sessionPolicy client "client" "spine-a").rin4;
        exactFromLeaf = (sessionPolicy spine "spine-a" "client").rin4;
        noHostListOnLeaf = lib.any (prefix: prefix == "198.18.77.11/32") (aclOf client "spine-a");
      };
      expected = {
        client = true;
        node = true;
        spine = false;
        poolImport = true;
        exactFromLeaf = ["198.18.77.10/32 ge 32 le 32"];
        noHostListOnLeaf = false;
      };
    };
    # D77 (fabric origin): a member's declared networks (a router's
    # fabric zones) are its own routes and sources: it originates them,
    # its spine imports them from it only and exactly, every other member
    # consumes them, and no other link carries them as a source.
    test_fabricOriginCarried = let
      origin = originConfigs.client.config;
      originSpine = originConfigs.spine-a.config;
      originNode = originConfigs.node-a.config;
    in {
      expr = {
        originated = lib.hasInfix "network 192.168.50.0/24" origin.services.frr.config && lib.hasInfix "network fd50::/64" origin.services.frr.config;
        fromOriginOnly = builtins.elem "192.168.50.0/24" (sessionPolicy originSpine "spine-a" "client").rin4;
        exactOnly = builtins.filter (lib.hasPrefix "192.168.50.") (sessionPolicy originSpine "spine-a" "client").rin4;
        notFromOthers = builtins.filter (lib.hasPrefix "192.168.50.") (sessionPolicy originSpine "spine-a" "node-a").rin4;
        aclFromOrigin = builtins.elem "192.168.50.0/24" (aclOf originSpine "client");
        aclFromOthers = builtins.elem "192.168.50.0/24" (aclOf originSpine "node-a");
        consumed = builtins.elem "192.168.50.0/24" (sessionPolicy originNode "node-a" "spine-a").rin4 && builtins.elem "fd50::/64" (aclOf originNode "spine-a");
        notConsumedBack = builtins.elem "192.168.50.0/24" (sessionPolicy origin "client" "spine-a").rin4;
        overlapRejected = failedAssertion (originEval ["198.18.0.0/24"]).config.nixosConfigurations.client.config "fabric_origin prefixes of 'client'";
        notACidrRejected = failedAssertion (originEval ["zone"]).config.nixosConfigurations.client.config "fabric_origin prefixes of 'client'";
        accepted = failedAssertion origin "fabric_origin";
        # DP-F9, DP-E3: an origin that holds a member's endpoint (the
        # tunnel would run inside itself) is refused on every member
        capturesEndpoint = map (name: failedAssertion (originEval ["192.0.2.0/24"]).config.nixosConfigurations.${name}.config "must not hold a member's endpoint") ["client" "spine-a"];
        capturesEndpointHost = failedAssertion (originEval ["192.0.2.1/32"]).config.nixosConfigurations.client.config "holds or overlaps the fabric endpoint 192.0.2.1/32";
        cleanOrigin = failedAssertion origin "must not hold a member's endpoint";
      };
      expected = {
        originated = true;
        fromOriginOnly = true;
        exactOnly = ["192.168.50.0/24"];
        notFromOthers = [];
        aclFromOrigin = true;
        aclFromOthers = false;
        consumed = true;
        notConsumedBack = false;
        overlapRejected = true;
        notACidrRejected = true;
        accepted = false;
        capturesEndpoint = [true true];
        capturesEndpointHost = true;
        cleanOrigin = false;
      };
    };
    test_clientContractHasNoPods = {
      expr = let
        toClient = spine.clan.networkFacts.fabric.fleet.adjacencies.client.destinations;
      in {
        pods = lib.any (lib.hasPrefix "10.1.") toClient;
        services = lib.any (lib.hasPrefix "10.2.") toClient;
        loopbacks = lib.any (lib.hasSuffix "/32") toClient;
      };
      expected = {
        pods = false;
        services = false;
        loopbacks = true;
      };
    };
  };

  exports = {
    test_deepEval = {
      expr = builtins.deepSeq evaled.config.exports true;
      expected = true;
    };
    test_nodeTransportNativeProfile = {
      expr = let
        exported =
          clanLib.getExport {
            serviceName = "routed-fabric";
            instanceName = "fleet";
            roleName = "leaf";
            machineName = "client";
          }
          evaled.config.exports;
        transport = exported.node_transport;
      in {
        transportVersion = transport.schemaVersion;
        inherit (transport) access;
        # the loopback and one link per adjacency
        adjacencyCount = builtins.length (builtins.attrNames transport.interfaces) - 1;
        noDatapathMode = !(transport ? datapath);
        interfacesKeyedByLinuxName = lib.all (
          name:
            name == transport.directRoutingDevice || (lib.hasPrefix "rf" name && lib.stringLength name == 15)
        ) (builtins.attrNames transport.interfaces);
        directRoutingDeviceNamesInterface = builtins.elem transport.directRoutingDevice (
          builtins.attrNames transport.interfaces
        );
        directRoutingDeviceIsStableLoopback = lib.hasPrefix "rflo" transport.directRoutingDevice;
        everyInterfaceHasMtu = lib.all (iface: iface.mtu == 1420) (
          builtins.attrValues transport.interfaces
        );
      };
      expected = {
        transportVersion = 1;
        access = "client";
        adjacencyCount = 2;
        noDatapathMode = true;
        interfacesKeyedByLinuxName = true;
        directRoutingDeviceNamesInterface = true;
        directRoutingDeviceIsStableLoopback = true;
        everyInterfaceHasMtu = true;
      };
    };
    test_networkFactsDeepEvalAndParity = {
      expr = {
        deep = builtins.deepSeq client.clan.networkFacts true;
        schemaVersion = client.clan.networkFacts.schemaVersion;
        node = client.clan.networkFacts.node.name;
        role = client.clan.networkFacts.fabric.fleet.topology;
        access = client.clan.networkFacts.fabric.fleet.access;
        adjacencies = builtins.length (
          builtins.attrNames client.clan.networkFacts.fabric.fleet.adjacencies
        );
        graphEdges = builtins.length client.clan.networkFacts.graphs.fabric;
      };
      expected = {
        deep = true;
        schemaVersion = 1;
        node = "client";
        role = "leaf";
        access = "client";
        adjacencies = 2;
        graphEdges = 2;
      };
    };
    # O7 (specs/gateway.md): the fabric's links are forward
    # links, judged by the guard table; a CLAT host leaves them to it
    test_fabricLinksAreForwardLinks = {
      expr = {
        client = lib.sort lib.lessThan client.clan.networkFacts.forwardLinks;
        spine = lib.sort lib.lessThan spine.clan.networkFacts.forwardLinks;
      };
      expected = {
        client = lib.sort lib.lessThan (map (link: link.interface) (builtins.attrValues client.clan.networkFacts.fabric.fleet.adjacencies));
        spine = lib.sort lib.lessThan (map (link: link.interface) (builtins.attrValues spine.clan.networkFacts.fabric.fleet.adjacencies));
      };
    };
  };

  vars = let
    generators = client.clan.core.vars.generators;
    spineGenerators = spine.clan.core.vars.generators;
    adjacencyGenerators = client.clan.networkFacts.fabric.fleet.adjacencies.spine-a.generator;
    portGenerator = builtins.elemAt adjacencyGenerators 0;
    transfer4Generator = builtins.elemAt adjacencyGenerators 1;
    transfer6Generator = builtins.elemAt adjacencyGenerators 2;
    declaration = set: name: let
      generator = set.${name};
    in {
      inherit (generator) share script;
      dependencies = generator.dependencies or [];
      validation = generator.validation or {};
      files = lib.mapAttrs (_: file: {inherit (file) secret deploy;}) generator.files;
    };
    poolGeneratorNames = [
      "routed-fabric-fleet-loopback4-pool"
      "routed-fabric-fleet-transfer4-pool"
    ];
    allocationNames =
      [
        "routed-fabric-fleet-ula"
        "routed-fabric-fleet-node4"
        "routed-fabric-fleet-node6"
        "routed-fabric-fleet-asn"
      ]
      ++ poolGeneratorNames
      ++ adjacencyGenerators;
  in {
    test_allocationFilesArePublicAndNotDeployed = {
      expr =
        lib.all (
          name:
            lib.all (file: !file.secret && !file.deploy) (
              builtins.attrValues generators.${name}.files
            )
        )
        allocationNames;
      expected = true;
    };
    # D77 (specs/routed-fabric.md, probe P3): a key pair per adjacency end and a
    # preshared key per adjacency, for transit tunnels too. No machine
    # key: one link's keys rotate alone.
    test_keysPerLink = let
      link = config: remote: config.clan.networkFacts.fabric.fleet.adjacencies.${remote};
      peerOf = config: remote: builtins.head (lib.attrValues config.networking.ifstate.settings.interfaces.${(link config remote).interface}.wireguard.peers);
      keyOf = config: remote: generators: generators.${(link config remote).keyGenerator};
      pskOf = config: remote: generators: generators.${(link config remote).pskGenerator};
    in {
      expr = {
        noMachineKey = !(generators ? "routed-fabric-fleet");
        sameNameBothEnds = (link client "spine-a").keyGenerator == (link spine "client").keyGenerator && (link client "spine-a").pskGenerator == (link spine "client").pskGenerator;
        distinctPerLink = (link client "spine-a").pskGenerator != (link client "spine-b").pskGenerator && (link client "spine-a").keyGenerator != (link client "spine-b").keyGenerator;
        keyNotShared = !((keyOf client "spine-a" generators).share or false);
        keyFiles = lib.mapAttrs (_: file: {inherit (file) secret deploy;}) (keyOf client "spine-a" generators).files;
        pskShared = (pskOf client "spine-a" generators).share;
        pskSecret = (pskOf client "spine-a" generators).files.psk.secret;
        restartsIfstate = (pskOf client "spine-a" generators).files.psk.restartUnits;
        presharedOnEveryPeer = lib.all (remote: lib.hasPrefix "!include " (peerOf client remote).preshared_key) ["spine-a" "spine-b"];
      };
      expected = {
        noMachineKey = true;
        sameNameBothEnds = true;
        distinctPerLink = true;
        keyNotShared = true;
        keyFiles = {
          privatekey = {
            secret = true;
            deploy = true;
          };
          publickey = {
            secret = false;
            deploy = false;
          };
        };
        pskShared = true;
        pskSecret = true;
        restartsIfstate = ["ifstate.service"];
        presharedOnEveryPeer = true;
      };
    };
    test_sharedGeneratorsAndDependencies = {
      expr = {
        ulaShared = generators.routed-fabric-fleet-ula.share;
        ulaValidation = generators.routed-fabric-fleet-ula.validation or {};
        poolRecordsShared = lib.all (name: generators.${name}.share) poolGeneratorNames;
        poolRecordsByteIdentical = lib.all (name: declaration generators name == declaration spineGenerators name) poolGeneratorNames;
        poolRecordValidation = {
          loopback = generators.routed-fabric-fleet-loopback4-pool.validation;
          transfer = generators.routed-fabric-fleet-transfer4-pool.validation;
        };
        adjacencyShared = lib.all (name: generators.${name}.share) adjacencyGenerators;
        adjacencyByteIdentical = lib.all (name: declaration generators name == declaration spineGenerators name) adjacencyGenerators;
        node4Dependencies = generators.routed-fabric-fleet-node4.dependencies;
        node6Dependencies = generators.routed-fabric-fleet-node6.dependencies;
        portDependencies = generators.${portGenerator}.dependencies or [];
        portValidation = generators.${portGenerator}.validation;
        transfer4Dependencies = generators.${transfer4Generator}.dependencies;
        transfer6Dependencies = generators.${transfer6Generator}.dependencies;
      };
      expected = {
        ulaShared = true;
        ulaValidation = null;
        poolRecordsShared = true;
        poolRecordsByteIdentical = true;
        poolRecordValidation = {
          loopback.pool = "198.18.0.0/17";
          transfer.pool = "198.19.0.0/16";
        };
        adjacencyShared = true;
        adjacencyByteIdentical = true;
        node4Dependencies = ["routed-fabric-fleet-loopback4-pool"];
        node6Dependencies = ["routed-fabric-fleet-ula"];
        portDependencies = [];
        portValidation = {
          portStart = "10000";
          portEnd = "29999";
        };
        transfer4Dependencies = ["routed-fabric-fleet-transfer4-pool"];
        transfer6Dependencies = ["routed-fabric-fleet-ula"];
      };
    };
  };

  validation = {
    test_leafNeedsSpine = {
      expr = failedAssertion withoutSpines.config.nixosConfigurations.client.config "must attach to at least one spine";
      expected = true;
    };
    test_leafSpineRoleReference = {
      expr = failedAssertion badSpine.config.nixosConfigurations.client.config "invalid or non-spine references";
      expected = true;
    };
    test_spineMustNotDeclareSpines = {
      expr = failedAssertion spineDeclaresSpines.config.nixosConfigurations.spine-a.config "must not declare settings.spines";
      expected = true;
    };
    test_oneFabricMembership = {
      expr = failedAssertion duplicateMembership.config.nixosConfigurations.client.config "at most one instance";
      expected = true;
    };
    test_literalAddressFamilyMismatchRejected = {
      expr = failedAssertion afMismatchEval.config.nixosConfigurations.spine-a.config "must share an address family";
      expected = true;
    };
    test_hostnameEndpointRejected = {
      expr = {
        # an endpoint is typed an IP literal: a name is a type error
        named = typeError hostnameEndpointEval "spine-a" (config: map (item: item.assertion) config.assertions);
        literalBase = failedAssertion client "uses a hostname";
        literalBaseWarnings = client.warnings;
      };
      expected = {
        named = true;
        literalBase = false;
        literalBaseWarnings = [];
      };
    };

    # DP-F9: no option widens a link contract. `extraPrefixes` is gone,
    # so a default route (or any prefix) cannot be added to one adjacency.
    test_noExtraPrefixes = {
      expr = typeError (overrideEval {
        leaf.machines.client.settings.adjacencies.spine-a.extraPrefixes = ["0.0.0.0/0"];
      }) "client" (config: map (item: item.assertion) config.assertions);
      expected = true;
    };

    test_targetHostFabricAddressRejected = {
      expr = failedAssertion targetHostFabricEval.config.nixosConfigurations.client.config "keep the deploy target on the underlay";
      expected = true;
    };
    test_targetHostTransferAddressRejected = {
      expr = failedAssertion targetHostTransferEval.config.nixosConfigurations.client.config "keep the deploy target on the underlay";
      expected = true;
    };
    test_targetHostTunnelAddressRejected = {
      expr = failedAssertion targetHostTunnelEval.config.nixosConfigurations.client.config "keep the deploy target on the underlay";
      expected = true;
    };
    test_finalNormalizedTargetHostOverrideRejected = {
      expr = failedAssertion targetHostOverrideEval.config.nixosConfigurations.client.config "keep the deploy target on the underlay";
      expected = true;
    };
    test_meshRoutedFabricPortCollisionRejected = {
      expr = failedAssertion meshPortCollisionEval.config.nixosConfigurations.client.config "WireGuard listen ports must be unique across all interfaces on a machine";
      expected = true;
    };
    test_allocationPositive = {
      expr = {
        collisions = failedAssertion allocationEval.config.nixosConfigurations.spine-a.config "collides with";
        pools = failedAssertion allocationEval.config.nixosConfigurations.spine-a.config "allocation pools overlap";
      };
      expected = {
        collisions = false;
        pools = false;
      };
    };
    test_completeAllocationTwinAccepted = {
      expr =
        builtins.deepSeq {
          inherit (allocationEval.config.nixosConfigurations.client.config.clan.networkFacts.fabric.fleet) ipv4;
          transfer4 = allocationEval.config.nixosConfigurations.client.config.clan.networkFacts.fabric.fleet.adjacencies.spine-a.prefix4;
        }
        true;
      expected = true;
    };
    test_missingNodeVarRejected = {
      expr =
        !(builtins.tryEval (
          builtins.deepSeq missingNodeEval.config.nixosConfigurations.client.config.clan.networkFacts.fabric.fleet.ipv4 true
        )).success;
      expected = true;
    };
    test_missingAdjacencyVarRejected = {
      expr =
        !(builtins.tryEval (
          builtins.deepSeq missingAdjacencyEval.config.nixosConfigurations.client.config.clan.networkFacts.fabric.fleet.adjacencies.spine-a.prefix4 true
        )).success;
      expected = true;
    };
    test_duplicateLoopbackIpv4Rejected = {
      expr = failedAssertion duplicateIpv4Eval.config.nixosConfigurations.dup4-a.config "loopback IPv4 198.18.0.40 collides on owners dup4-a, dup4-b; regenerate the newer machine: clan vars generate <newer-machine> --generator routed-fabric-fleet-node4 --regenerate";
      expected = true;
    };
    test_duplicateLoopbackIpv6Rejected = {
      expr = failedAssertion duplicateIpv6Eval.config.nixosConfigurations.dup6-a.config "loopback IPv6 fd64:6464:6464::50 collides on owners dup6-a, dup6-b; regenerate the newer machine: clan vars generate <newer-machine> --generator routed-fabric-fleet-node6 --regenerate";
      expected = true;
    };
    test_duplicateAsnRejected = {
      expr = failedAssertion duplicateAsnEval.config.nixosConfigurations.asn-a.config "ASN 4200000060 collides on owners asn-a, asn-b; regenerate the newer machine: clan vars generate <newer-machine> --generator routed-fabric-fleet-asn --regenerate";
      expected = true;
    };
    test_duplicatePortOnOneHostRejected = {
      expr = failedAssertion duplicatePortEval.config.nixosConfigurations.port-spine.config "port 20700 collides on owners fleet:port-a:port-spine and fleet:port-b:port-spine; regenerate the newer machine: clan vars generate <newer-machine>";
      expected = true;
    };
    test_duplicateTransferOnOneHostRejected = {
      expr = let
        config = duplicateTransferEval.config.nixosConfigurations.transfer-spine.config;
      in {
        ipv4 = failedAssertion config "transfer4 198.19.8.0/31 collides on owners fleet:transfer-a:transfer-spine and fleet:transfer-b:transfer-spine; regenerate the newer machine: clan vars generate <newer-machine>";
        ipv6 = failedAssertion config "transfer6 fd64:6464:6464:1:800::/127 collides on owners fleet:transfer-a:transfer-spine and fleet:transfer-b:transfer-spine; regenerate the newer machine: clan vars generate <newer-machine>";
      };
      expected = {
        ipv4 = true;
        ipv6 = true;
      };
    };
    test_duplicateTransferOnUnrelatedHostsAccepted = {
      expr = {
        ipv4 = failedAssertion unrelatedTransferEval.config.nixosConfigurations.spine-a.config "transfer4";
        ipv6 = failedAssertion unrelatedTransferEval.config.nixosConfigurations.spine-b.config "transfer6";
      };
      expected = {
        ipv4 = false;
        ipv6 = false;
      };
    };
    test_unequalPoolsRejected = {
      expr = failedAssertion unequalPoolEval.config.nixosConfigurations.spine-a.config "allocation settings differ on client; set loopback4Pool and loopback6Pool identically on every member";
      expected = true;
    };
    test_internalPoolOverlapRejected = {
      expr = failedAssertion internalPoolOverlapEval.config.nixosConfigurations.overlap-a.config "allocation pools overlap (loopback4Pool=198.19.0.0/16 with transfer4Pool=198.19.0.0/16); set loopback4Pool and transfer4Pool to disjoint member-uniform values";
      expected = true;
    };
    test_netifPoolOverlapRejected = {
      expr = failedAssertion netifPoolOverlapEval.config.nixosConfigurations.spine-a.config "loopback4Pool=198.18.0.0/17 with 198.18.0.1/32";
      expected = true;
    };
    test_ulaPoolOverlapRejected = {
      expr = failedAssertion ulaPoolOverlapEval.config.nixosConfigurations.spine-a.config "loopback6=fd64:6464:6464:0::/64 with fd64:6464:6464::1/64";
      expected = true;
    };
    test_kubePoolOverlapRejected = {
      expr = failedAssertion kubePoolOverlapEval.config.nixosConfigurations.node-a.config "loopback4Pool=198.18.0.0/17 with 198.18.0.0/16";
      expected = true;
    };
    test_allocatedValueOutsidePoolRejected = {
      expr = failedAssertion membershipDriftEval.config.nixosConfigurations.overlap-a.config "overlap-a/ipv4=198.19.0.10 outside loopback4Pool=198.18.64.0/18";
      expected = true;
    };
    test_recordedLoopbackPoolDriftNamesOnlyLoopbackGenerator = {
      expr = let
        config = membershipDriftEval.config.nixosConfigurations.overlap-a.config;
      in {
        own = failedAssertion config "routed-fabric/overlap: recorded loopback4Pool differs from settings; run: clan vars generate overlap-a --generator routed-fabric-overlap-loopback4-pool --regenerate to update the record, then regenerate routed-fabric-overlap-node4 to re-roll only unpinned IPv4 loopbacks";
        other = failedAssertion config "--generator routed-fabric-overlap-transfer4-pool --regenerate";
      };
      expected = {
        own = true;
        other = false;
      };
    };
    test_nonCanonicalPoolRejected = {
      expr = failedAssertion canonicalPoolEval.config.nixosConfigurations.overlap-a.config "must be a canonical IPv4 CIDR with host bits clear";
      expected = true;
    };
    # D75: a pool that is no IPv4 prefix is a type error; one with host
    # bits set is typed right and still fails the canonical assertion
    test_malformedPoolsAreTypeErrors = {
      expr = {
        malformed = map (eval: typeError eval "overlap-a" (config: map (item: item.assertion) config.assertions)) malformedPoolEvals;
        hostBits = failedAssertion canonicalPoolEval.config.nixosConfigurations.overlap-a.config "must be a canonical IPv4 CIDR with host bits clear";
      };
      expected = {
        malformed = [true true true];
        hostBits = true;
      };
    };
    test_reservedPortRangeRejected = {
      expr = failedAssertion reservedPortRangeEval.config.nixosConfigurations.spine-a.config "portRange 10000-29999 overlaps reserved or Kubernetes NodePort ranges";
      expected = true;
    };
    test_crossServicePoolOverlapRejected = {
      expr = failedAssertion crossServicePoolEval.config.nixosConfigurations.client.config "allocation pools overlap across instances/services on one host";
      expected = true;
    };
    test_explicitAddressInForeignPoolRejected = {
      expr = failedAssertion explicitForeignPoolEval.config.nixosConfigurations.client.config "ipv4=198.18.128.1/32 overlaps foreign-overlay/mesh/ipv4Pool=198.18.128.0/17";
      expected = true;
    };
    test_explicitOverridesBeatVars = {
      expr = {
        inherit (client.clan.networkFacts.fabric.fleet) ipv4 ipv6;
      };
      expected = {
        ipv4 = "198.18.77.10";
        ipv6 = "fd77::10";
      };
    };
  };

  # D75: fabric steps 3, 5 and 7 of the round-61 target design
  hardening = {
    # R-A5, I10: a node-bgp pool is originated by its owner only. The
    # spine of a non-owner neither imports it from that leaf nor lets it
    # in as a source; consumption still carries it everywhere.
    test_nodeBgpOwnerOnly = let
      owned4 = entries: lib.any (lib.hasPrefix "172.16.9.0/24") entries;
      owned6 = entries: lib.any (lib.hasPrefix "fd11:9::/64") entries;
      cilium = config: policyEntries config.services.frr.config "${frr.symbol "cilium:cluster-split"}_rin4";
    in {
      expr = {
        ownerSpineImports = owned4 (sessionPolicy splitSpineA "spine-a" "isolated-a").rin4 && owned6 (sessionPolicy splitSpineA "spine-a" "isolated-a").rin6;
        ownerExports = owned4 (sessionPolicy splitNodeA "isolated-a" "spine-a").rout4;
        ownerAcl = builtins.elem "172.16.9.0/24" (aclOf splitSpineA "isolated-a");
        ownerCilium = owned4 (cilium splitNodeA);
        otherSpineImports = owned4 (sessionPolicy splitSpineB "spine-b" "isolated-b").rin4 || owned6 (sessionPolicy splitSpineB "spine-b" "isolated-b").rin6;
        otherExports = owned4 (sessionPolicy splitNodeB "isolated-b" "spine-b").rout4;
        otherAcl = builtins.elem "172.16.9.0/24" (aclOf splitSpineB "isolated-b");
        otherSources = builtins.elem "172.16.9.0/24" splitSpineB.clan.networkFacts.fabric.fleet.adjacencies.isolated-b.sources;
        otherCilium = owned4 (cilium splitNodeB);
        # consumption: the non-owner leaf and the spine pair still get it
        otherConsumes = owned4 (sessionPolicy splitNodeB "isolated-b" "spine-b").rin4;
        spinePair = owned4 (sessionPolicy splitSpineB "spine-b" "spine-a").rin4;
      };
      expected = {
        ownerSpineImports = true;
        ownerExports = true;
        ownerAcl = true;
        ownerCilium = true;
        otherSpineImports = false;
        otherExports = false;
        otherAcl = false;
        otherSources = false;
        otherCilium = false;
        otherConsumes = true;
        spinePair = true;
      };
    };
    # A5: a pinned loopback lies in its pool
    test_pinnedLoopbackInPool = {
      expr = {
        pooled = failedAssertion spine "pinned loopbacks must lie in their pool";
        ipv6 = failedAssertion unpooledEval.config.nixosConfigurations.spine-a.config "spine-a/ipv6=fd77::1 outside the generated fd64:6464:6464:0::/64";
        ipv4 = failedAssertion unpooledEval.config.nixosConfigurations.spine-a.config "node-a/ipv4=203.0.113.4 outside loopback4Pool=198.18.0.0/17";
      };
      expected = {
        pooled = false;
        ipv6 = true;
        ipv4 = true;
      };
    };
    # R-A9: addresses and prefixes are typed
    test_typedAddresses = {
      expr = {
        pinWithLength = typeError badPinEval "client" (config: config.clan.networkFacts.fabric.fleet.ipv4);
        good = typeError evaled "client" (config: config.clan.networkFacts.fabric.fleet.adjacencies.spine-a.sources);
      };
      expected = {
        pinWithLength = true;
        good = false;
      };
    };
    # DP-F18, DP-F22: FRR has no start limit; the drain unit starts
    # after FRR and is part of it, so it stops first, and its stop is
    # the drain; the relink unit puts one link's three addresses back.
    test_drainRelinkAndStartLimit = let
      units = spine.systemd.services;
      link = builtins.head (lib.attrValues spine.clan.networkFacts.fabric.fleet.adjacencies);
    in {
      expr = {
        frrStartLimit = units.frr.startLimitIntervalSec;
        drain = {
          inherit (units.fabric-drain) after partOf wantedBy restartIfChanged;
          inherit (units.fabric-drain.serviceConfig) Type RemainAfterExit TimeoutStopSec;
          stopDrains = lib.hasSuffix "/bin/fabric-drain stop" units.fabric-drain.serviceConfig.ExecStop;
        };
        tool = lib.any (package: (package.name or "") == "fabric-drain") spine.environment.systemPackages;
        relink = let
          unit = units."routed-fabric-fleet-relink";
        in {
          inherit (unit.serviceConfig) Restart;
          monitors = lib.hasInfix "ip -o monitor link" unit.script;
          link = lib.hasInfix "${link.interface})" unit.script;
          addresses = builtins.length (builtins.filter (lib.hasInfix "addr replace") (lib.splitString "\n" unit.script)) == 3 * builtins.length (lib.attrValues spine.clan.networkFacts.fabric.fleet.adjacencies);
          noDad = lib.hasInfix "nodad" unit.script;
        };
      };
      expected = {
        frrStartLimit = 0;
        drain = {
          after = ["frr.service"];
          partOf = ["frr.service"];
          # FRR wants it: a start of FRR starts the drain unit again
          wantedBy = ["multi-user.target" "frr.service"];
          # a deploy that changes the unit never stops it (no drain)
          restartIfChanged = false;
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStopSec = 30;
          stopDrains = true;
        };
        tool = true;
        relink = {
          Restart = "always";
          monitors = true;
          link = true;
          addresses = true;
          noDad = true;
        };
      };
    };

    # DP-F3, DP-F10, DP-F11: the guard's egress drop reads the whole
    # contract; a spine holds no state for what it relays between fabric
    # links, a leaf relays nothing; fabric links are exempt from the
    # reverse-path check on every member.
    test_guardContractRelayAndReversePath = let
      guardOf = config: config.networking.nftables.tables."routed-fabric-fleet".content;
      links = config: lib.attrValues (lib.mapAttrs (_: adjacency: adjacency.interface) config.clan.networkFacts.fabric.fleet.adjacencies);
      exempt = config: lib.all (link: lib.hasInfix ''iifname "${link}" accept'' config.networking.firewall.extraReversePathFilterRules) (links config);
    in {
      expr = {
        egress = lib.hasInfix ''ip daddr @contract4 counter drop comment "fabric destination on a link outside the fabric"'' (guardOf client) && lib.hasInfix "ip6 daddr @contract6 counter drop" (guardOf client);
        contractHoldsPods = lib.hasInfix "10.1.0.0/16" (guardOf client) && lib.hasInfix "172.16.1.0/24" (guardOf client);
        spineRelaysUntracked = lib.hasInfix ''notrack comment "relayed: no state"'' (guardOf spine);
        leafHasNoRelayRule = lib.hasInfix "notrack" (guardOf client);
        reversePath = [(exempt spine) (exempt client)];
      };
      expected = {
        egress = true;
        contractHoldsPods = true;
        spineRelaysUntracked = true;
        leafHasNoRelayRule = false;
        reversePath = [true true];
      };
    };

    # DP-F3 (I8): every prefix of the consumed contract is unreachable
    # in the main table, on a spine and on a leaf alike: the fabric's
    # pools, the pod CIDRs, the LoadBalancer blocks and the fabric
    # origins. A BGP route or a connected route is more specific or has
    # a lower metric. No dev, no table.
    test_unreachableAggregates = let
      aggregates = config: builtins.filter (route: (route.type or null) == "unreachable") config.networking.ifstate.settings.routing.routes;
      prefixes = config: map (route: route.to) (aggregates config);
    in {
      expr = {
        same = prefixes spine == prefixes client;
        metric = lib.unique (map (route: route.preference) (aggregates spine ++ aggregates client));
        shape = lib.all (route: !(route ? dev) && !(route ? table)) (aggregates spine);
        pools = lib.all (prefix: builtins.elem prefix (prefixes client)) ["198.18.0.0/17" "198.19.0.0/16" "fd64:6464:6464::/48" "fd77::/64"];
        pods = lib.all (prefix: builtins.elem prefix (prefixes client)) ["10.1.0.0/16" "fd10:1::/56" "10.3.0.0/16" "fd10:3::/56"];
        vips = lib.all (prefix: builtins.elem prefix (prefixes client)) ["172.16.1.0/24" "fd11:1::/64" "172.16.2.0/24" "fd11:2::/64"];
        default = lib.any (prefix: builtins.elem prefix ["0.0.0.0/0" "::/0"]) (prefixes client ++ prefixes spine);
      };
      expected = {
        same = true;
        metric = [4294967000];
        shape = true;
        pools = true;
        pods = true;
        vips = true;
        default = false;
      };
    };
    # specs/routed-fabric.md: every fabric link takes no redirect, no source route,
    # no router advertisement; no rp_filter (it does not hold)
    test_linkSysctls = {
      expr = lib.unique (lib.mapAttrsToList (_: interface: interface.sysctl) (interfacesFor spine // interfacesFor client));
      expected = [
        {
          ipv4 = {
            accept_redirects = 0;
            secure_redirects = 0;
            send_redirects = 0;
            accept_source_route = 0;
          };
          ipv6 = {
            accept_redirects = 0;
            accept_source_route = 0;
            accept_ra = 0;
          };
        }
      ];
    };
    # F20: no member answers ARP for its fabric loopback on the underlay
    test_arpSysctls = {
      expr = map (config: {
        ignore = config.boot.kernel.sysctl."net.ipv4.conf.all.arp_ignore";
        announce = config.boot.kernel.sysctl."net.ipv4.conf.all.arp_announce";
      }) [spine client node];
      expected = lib.replicate 3 {
        ignore = 1;
        announce = 2;
      };
    };
    # probe P6: BGP on the loopback is for root, on a member with a
    # Cilium neighbor only
    test_bgpLoopbackForRoot = let
      table = config: config.networking.nftables.tables."routed-fabric-fleet".content;
      rule = ''oifname "lo" tcp dport 179 meta skuid != 0 counter reject'';
    in {
      expr = {
        node = lib.hasInfix rule (table node);
        # the loopback rule is for a Cilium member only; the fabric-link
        # rule (R6) is on every member (test_guardOnEveryMember)
        client = lib.hasInfix rule (table client);
        spine = lib.hasInfix rule (table spine);
      };
      expected = {
        node = true;
        client = false;
        spine = false;
      };
    };
  };

  # N4: a leaf may be limited to some of its machine's modes; a spine
  # may not.
  modes = {
    test_leafRendersOnlyInItsModes = {
      expr = {
        default = modeView modesClient;
        developer = modeView modesDeveloper;
      };
      expected = {
        default = {
          mode = "default";
          links = false;
          bgp = false;
          firewall = false;
          generator = true;
          fact = true;
        };
        developer = {
          mode = "developer";
          links = true;
          bgp = true;
          firewall = true;
          generator = true;
          fact = true;
        };
      };
    };
    test_scopedLeafPassesItsChecks = {
      expr = {
        default = failedAssertion modesClient "routed-fabric/fleet";
        developer = failedAssertion modesDeveloper "routed-fabric/fleet";
      };
      expected = {
        default = false;
        developer = false;
      };
    };
    test_activeInNetworkManagerModeRejected = {
      expr = failedAssertion modesUnscopedClient "is active in mode 'default', which uses NetworkManager";
      expected = true;
    };
    test_unknownModeRejected = {
      expr = failedAssertion modesUnknownClient "limits this instance to mode(s) it does not have: kubernetes";
      expected = true;
    };
    test_spineMustBeInEveryMode = {
      expr = failedAssertion modesScopedSpine "is a spine and must be active in every mode, but 'modes' leaves out maintenance";
      expected = true;
    };
  };
}
