{ifstateOverlay}: {
  clanLib,
  directory,
  lib,
  ...
}: let
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  modeScope = import ../../lib/mode-scope.nix {inherit lib;};
  fabric = import ../../lib/kube-cluster/fabric.nix {inherit lib;};
  frr = import ../../lib/kube-cluster/frr.nix {inherit lib;};
  ip = import ../../lib/ip.nix {inherit lib;};
  baseline = import ../../lib/sysctl-baseline.nix;

  pairs = values:
    lib.concatMap (
      i:
        map (j: {
          first = builtins.elemAt values i;
          second = builtins.elemAt values j;
        }) (lib.range (i + 1) (builtins.length values - 1))
    ) (lib.range 0 (builtins.length values - 2));

  endpointSourceOptions = lib.types.submodule {
    options = {
      service = lib.mkOption {
        type = lib.types.str;
        description = "Service manifest name exporting peer hosts.";
      };
      instance = lib.mkOption {
        type = lib.types.str;
        description = "Service instance exporting peer hosts.";
      };
    };
  };

  adjacencyOptions = lib.types.submodule {
    options = {
      endpoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Override the remote peer hostname or address for this adjacency.";
      };
      port = lib.mkOption {
        type = lib.types.nullOr lib.types.port;
        default = null;
        description = "Override the allocated UDP port for this adjacency. Both ends use one port: when both set it, the values must match.";
      };
      underlayMtu = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Override the smallest underlay MTU used for this adjacency. Both ends use the smaller of the two ends' overrides.";
      };
      timerProfile = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.enum [
            "site"
            "wan"
          ]
        );
        default = null;
        description = "Override the symmetric adjacency timer profile; null selects site for equal sites and wan otherwise.";
      };
    };
  };

  roleInterface = {lib, ...}: {
    options = {
      modes = modeScope.option;
      ipv4 = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv4;
        default = null;
        description = "Stable fabric IPv4 host address without a prefix; null reads the public node allocation. A pinned address must lie in loopback4Pool.";
      };
      ipv6 = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv6;
        default = null;
        description = "Stable fabric IPv6 host address without a prefix; null reads the public node allocation. A pinned address must lie in loopback6Pool (or, with none set, in the generated ULA's loopback /64).";
      };
      loopback6Pool = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv6Cidr;
        default = null;
        example = "fd00:77::/64";
        description = "Member-uniform IPv6 prefix for pinned loopbacks (settings.ipv6). Null: the generated ULA's loopback /64, which no operator can know in advance. Unpinned members always take a generated address in the ULA. The prefix joins the fabric's own addresses (the guard and the unreachable aggregates), so it must not overlap anything outside the fabric.";
      };
      loopback4Pool = lib.mkOption {
        type = ip.types.ipv4Cidr;
        default = "198.18.0.0/17";
        description = "Member-uniform IPv4 loopback allocation pool recorded by the shared prefix generator.";
      };
      transfer4Pool = lib.mkOption {
        type = ip.types.ipv4Cidr;
        default = "198.19.0.0/16";
        description = "Member-uniform IPv4 transfer allocation pool recorded by the shared prefix generator.";
      };
      site = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "home";
        description = "Failure-domain site label. Two members that name the same site get the fast `site` timers between them (one LAN). Every other pair, and every member that names none, gets the `wan` timers: fast timers over the internet drop a healthy peer on a second of jitter (specs/gateway.md §16.3 point 3).";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 51820;
        description = "Base transport UDP port published in node_transport; per-adjacency ports are allocated independently.";
      };
      portRange = lib.mkOption {
        type = lib.types.submodule {
          options = {
            start = lib.mkOption {
              type = lib.types.port;
              default = 10000;
              description = "First port available to adjacency allocation.";
            };
            end = lib.mkOption {
              type = lib.types.port;
              default = 29999;
              description = "Last port available to adjacency allocation; defaults stay below Kubernetes NodePorts.";
            };
          };
        };
        default = {};
        description = "Member-uniform inclusive range for allocated adjacency ports.";
      };
      underlayMtu = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1500;
        description = "Underlay MTU; WireGuard MTU is this minus the dual-stack overhead with a 1280 floor.";
      };
      endpoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Reachable hostname or address without brackets or a port; null is outbound-only/NAT.";
      };
      endpointSources = lib.mkOption {
        type = lib.types.listOf endpointSourceOptions;
        default = [];
        description = "Ordered peer export sources used when endpoint is null.";
      };
      spines = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Leaf-only explicit subset of spine-role machines to attach to; empty attaches every spine. Must stay empty on spines.";
      };
      access = lib.mkOption {
        type = lib.types.enum [
          "member"
          "client"
          "admin"
        ];
        default = "member";
        description = "What this member is sent routes for: member, fabric VIP client, or pod/ClusterIP admin. Enforced on the spine: a member reaches only what it is sent routes for (the link's destinations in the guard).";
      };
      maximumPaths = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = "Maximum equal-cost paths retained for each fabric address family.";
      };
      maxServiceRoutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1024;
        description = "The most LoadBalancer addresses a fabric session may carry in one family, when a cluster rides the fabric. It is part of each session's hard prefix limit (members, fabric origins, one pod block per node, this and a margin of 16, rounded up to a power of two, 64 at least): a neighbour that sends more is torn down alone and comes back by itself after five minutes (DP-F5). Raise it for a cluster with more LoadBalancer Services.";
      };
      adjacencies = lib.mkOption {
        type = lib.types.attrsOf adjacencyOptions;
        default = {};
        description = "Optional per-remote adjacency overrides keyed by remote machine name.";
      };
      border = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              ownedPrefixes = lib.mkOption {
                type = lib.types.listOf ip.types.cidr;
                default = [];
                description = "Prefixes that end on this border: the upstream export filter, the transit tunnels' reach, the return rules. Nothing originates them: the route to them is the operator's (H5). None may be shorter than /8 (IPv4) or /16 (IPv6), nor overlap the fabric's own addresses or a cluster's pod or Service CIDRs.";
              };
              upstreamPeers = lib.mkOption {
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      address = lib.mkOption {
                        type = ip.types.address;
                        description = "Upstream BGP peer literal unzoned IPv4 or IPv6 address.";
                      };
                      asn = lib.mkOption {
                        type = lib.types.ints.between 1 4294967295;
                        description = "Upstream BGP peer ASN.";
                      };
                      acceptedPrefixes = lib.mkOption {
                        type = lib.types.listOf lib.types.str;
                        default = [];
                        example = ["0.0.0.0/0"];
                        description = "Routes this border accepts from the peer, each an FRR prefix-list match: a prefix, optionally followed by `ge N` and/or `le N` (asserted). Empty accepts nothing: the session only announces ownedPrefixes.";
                      };
                      ttlSecurity = lib.mkOption {
                        type = lib.types.bool;
                        default = false;
                        description = "GTSM (`ttl-security hops 1`, RFC 5082): accept the session only from a directly connected peer. The peer must set it too, else the session never comes up.";
                      };
                    };
                  }
                );
                default = [];
                description = "External BGP peers, independent of fabric spine/leaf topology.";
              };
              ndpInterfaces = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [];
                description = "LAN interfaces on which to answer NDP for owned IPv6 prefixes.";
              };
              transit = lib.mkOption {
                type = lib.types.attrsOf (
                  lib.types.submodule {
                    options = {
                      return = lib.mkOption {
                        type = lib.types.bool;
                        default = true;
                        description = "Replies from ownedPrefixes leave through this tunnel: a policy rule per owned prefix selects a table whose default route is the tunnel.";
                      };
                      table = lib.mkOption {
                        type = lib.types.nullOr lib.types.ints.u32;
                        default = null;
                        description = "Override the return policy table; reserved kernel/Cilium, netif, and duplicate tables are rejected.";
                      };
                      priority = lib.mkOption {
                        type = lib.types.nullOr lib.types.ints.u32;
                        default = null;
                        description = "Override the return rule priority; values at or above 32766 and netif or duplicate collisions are rejected.";
                      };
                      port = lib.mkOption {
                        type = lib.types.nullOr lib.types.port;
                        default = null;
                        description = "Override the allocated UDP port of the tunnel (both ends listen on it).";
                      };
                      underlayMtu = lib.mkOption {
                        type = lib.types.nullOr lib.types.ints.positive;
                        default = null;
                        description = "Override the smallest underlay MTU of the tunnel; null takes the smaller of the two ends' underlay MTUs.";
                      };
                    };
                  }
                );
                default = {};
                example = {cloud = {};};
                description = "Transit tunnels that bring outside traffic for ownedPrefixes to this border, keyed by the member that has the public path (the upstream end). Each is its own WireGuard link, outside the fabric: no BGP, no transfer prefix, never a trusted source of cluster traffic. The upstream end is derived: it routes ownedPrefixes into the tunnel, its WireGuard accepts only owned sources, and it forwards. Outside traffic ends on this border.";
              };
            };
          }
        );
        default = null;
        description = "Optional external/upstream transit configuration; orthogonal to leaf/spine and access.";
      };
      firewall = {
        openPort = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Open allocated WireGuard UDP listen ports.";
        };
      };
    };
  };

  resolveHostValue = host:
    host.plain or (
      if host ? var
      then clanLib.getPublicValue (host.var // {default = "";})
      else throw "routed-fabric: unsupported peer host value ${builtins.toJSON host}"
    );

  endpointFromSources = {
    exports,
    sources,
    machineName,
  }: let
    hostsForSource = source: let
      matches = lib.attrValues (
        clanLib.selectExports (
          scope:
            scope.serviceName
            == source.service
            && scope.instanceName == source.instance
            && scope.machineName == machineName
        )
        exports
      );
    in
      lib.concatMap (value: value.peer.hosts or []) matches;
    values = lib.filter (value: value != "" && value != null) (
      map (host: lib.trim (resolveHostValue host)) (lib.concatMap hostsForSource sources)
    );
  in
    if values == []
    then null
    else builtins.head values;

  mtuFromSources = {
    exports,
    sources,
    machineName,
  }: let
    mtusForSource = source: let
      matches = lib.attrValues (
        clanLib.selectExports (
          scope:
            scope.serviceName
            == source.service
            && scope.instanceName == source.instance
            && scope.machineName == machineName
        )
        exports
      );
    in
      # the declared path MTU first, then the link MTU (netif N17)
      lib.filter (mtu: mtu != null) (
        map (
          value:
            if (value.netif.pathMtu or null) != null
            then value.netif.pathMtu
            else value.netif.mtu or null
        )
        matches
      );
    values = lib.concatMap mtusForSource sources;
  in
    if values == []
    then null
    else builtins.head values;

  endpointString = host: port:
    if host == null
    then null
    else if lib.hasInfix ":" host
    then "[${host}]:${toString port}"
    else "${host}:${toString port}";

  endpointFamily = host:
    if host == null
    then null
    else if ip.isIpv4 host
    then 4
    else if ip.isIpv6 host
    then 6
    else null;

  roleFor = roles: machineName:
    if (roles.spine.machines or {}) ? ${machineName}
    then "spine"
    else if (roles.leaf.machines or {}) ? ${machineName}
    then "leaf"
    else null;

  # D59: a leaf attaches every spine by default; an explicit spines
  # subset is allowed. Spines derive their attachments symmetrically.
  attachedSpines = roles: leafName: let
    leafSettings = roles.leaf.machines.${leafName}.settings;
    allSpines = lib.sort builtins.lessThan (builtins.attrNames (roles.spine.machines or {}));
  in
    if leafSettings.spines == []
    then allSpines
    else lib.unique leafSettings.spines;

  leavesAttachedTo = roles: spineName:
    lib.sort builtins.lessThan (
      builtins.attrNames (
        lib.filterAttrs (
          name: _leaf: name != spineName && builtins.elem spineName (attachedSpines roles name)
        ) (roles.leaf.machines or {})
      )
    );

  perInstance = {
    instanceName,
    machine,
    roles,
    exports,
    mkExports,
    ...
  }: let
    allMachines = (roles.leaf.machines or {}) // (roles.spine.machines or {});
    ownRole = roleFor roles machine.name;
    ownSettings = allMachines.${machine.name}.settings;
    ulaGenerator = "routed-fabric-${instanceName}-ula";
    loopback4PoolGenerator = "routed-fabric-${instanceName}-loopback4-pool";
    transfer4PoolGenerator = "routed-fabric-${instanceName}-transfer4-pool";
    node4Generator = "routed-fabric-${instanceName}-node4";
    node6Generator = "routed-fabric-${instanceName}-node6";
    asnGenerator = "routed-fabric-${instanceName}-asn";
    adjacencyGeneratorBase = remoteName: let
      key = fabric.adjacencyKey instanceName machine.name remoteName;
    in "routed-fabric-${instanceName}-adj-${builtins.substring 0 16 (builtins.hashString "sha256" key)}";
    adjacencyPortGeneratorName = remoteName: "${adjacencyGeneratorBase remoteName}-port";
    adjacencyTransfer4GeneratorName = remoteName: "${adjacencyGeneratorBase remoteName}-transfer4";
    adjacencyTransfer6GeneratorName = remoteName: "${adjacencyGeneratorBase remoteName}-transfer6";
    # D77 (design §3.9): a key pair per adjacency end (same name on both
    # ends, each machine's own store) and a preshared key per adjacency
    # (shared by its two ends only)
    adjacencyKeyGeneratorName = remoteName: "${adjacencyGeneratorBase remoteName}-key";
    adjacencyPskGeneratorName = remoteName: "${adjacencyGeneratorBase remoteName}-psk";
    # D77 (O1): a transit tunnel is its own link beside any adjacency of
    # the same two machines, so its key differs from the adjacency's
    transitKey = owner: upstream: "transit:${fabric.adjacencyKey instanceName owner upstream}";
    transitGeneratorBase = owner: upstream: "routed-fabric-${instanceName}-transit-${builtins.substring 0 16 (builtins.hashString "sha256" (transitKey owner upstream))}";

    allocation = {
      generator,
      file,
      machineName ? null,
      generateMachine ? machine.name,
    }:
      lib.trim (
        clanLib.getPublicValue {
          inherit generator file;
          flake = directory;
          machine = machineName;
          default = throw "routed-fabric/${instanceName}: no allocation for ${
            if machineName == null
            then generateMachine
            else machineName
          } (${generator}/${file}); run: clan vars generate ${generateMachine} --generator ${generator}";
        }
      );

    addressOf = name: {
      ipv4 =
        if allMachines.${name}.settings.ipv4 != null
        then allMachines.${name}.settings.ipv4
        else
          allocation {
            generator = node4Generator;
            machineName = name;
            generateMachine = name;
            file = "ipv4";
          };
      ipv6 =
        if allMachines.${name}.settings.ipv6 != null
        then allMachines.${name}.settings.ipv6
        else
          allocation {
            generator = node6Generator;
            machineName = name;
            generateMachine = name;
            file = "ipv6";
          };
    };
    asnOf = name:
      builtins.fromJSON (
        allocation {
          generator = asnGenerator;
          machineName = name;
          generateMachine = name;
          file = "asn";
        }
      );
    ownAddress = addressOf machine.name;

    allExports = lib.attrValues (clanLib.selectExports (_: true) exports);
    clusterExports = builtins.filter (value: value ? kube_cluster) allExports;
    # Every member of a cluster exports the same `kube_cluster` facts, so
    # one cluster comes once per member: keep the first of each name. A
    # second copy rendered the `neighbor ::1` block (and every per-cluster
    # list) twice.
    clusterList = let
      matching = map (value: value.kube_cluster) (
        builtins.filter (
          value: let
            facts = value.kube_cluster;
            reference = facts.network.fabric or facts.transport;
          in
            reference.service
            != null
            && reference.instance != null
            && reference.service == "routed-fabric"
            && reference.instance == instanceName
        )
        clusterExports
      );
    in
      builtins.foldl' (kept: facts:
        if lib.any (other: other.name == facts.name) kept
        then kept
        else kept ++ [facts]) []
      matching;
    kubernetesMachines = lib.unique (
      lib.concatMap (facts: builtins.attrNames facts.members) clusterList
    );
    isKubernetes = name: builtins.elem name kubernetesMachines;

    poolFile = generator:
      allocation {
        inherit generator;
        file = "pool";
      };
    loopback4PoolRecord = poolFile loopback4PoolGenerator;
    transfer4PoolRecord = poolFile transfer4PoolGenerator;
    ulaBase = builtins.head (
      lib.splitString "::" (
        allocation {
          generator = ulaGenerator;
          file = "ula48";
        }
      )
    );
    poolRecordDrift =
      lib.optional (loopback4PoolRecord != ownSettings.loopback4Pool) "routed-fabric/${instanceName}: recorded loopback4Pool differs from settings; run: clan vars generate ${machine.name} --generator ${loopback4PoolGenerator} --regenerate to update the record, then regenerate ${node4Generator} to re-roll only unpinned IPv4 loopbacks"
      ++ lib.optional (transfer4PoolRecord != ownSettings.transfer4Pool) "routed-fabric/${instanceName}: recorded transfer4Pool differs from settings; run: clan vars generate ${machine.name} --generator ${transfer4PoolGenerator} --regenerate to update the record, then regenerate each adjacency -transfer4 generator to re-roll only transfer4 prefixes";
    allocationPools =
      [
        {
          name = "loopback4Pool";
          cidr = loopback4PoolRecord;
        }
        {
          name = "transfer4Pool";
          cidr = transfer4PoolRecord;
        }
        {
          name = "loopback6";
          cidr = "${ulaBase}:0::/64";
        }
        {
          name = "transfer6";
          cidr = "${ulaBase}:1::/64";
        }
      ]
      ++ lib.optional (ownSettings.loopback6Pool != null) {
        name = "loopback6Pool";
        cidr = ownSettings.loopback6Pool;
      };
    # D75 (A5): the fabric's own addresses are its pools and nothing
    # else, because a pinned loopback must lie in its pool. A member
    # that joins changes no other member's guard sets.
    # where every member's loopback lies (A5): IPv4 in loopback4Pool,
    # IPv6 in the generated ULA's /64 or, pinned, in loopback6Pool
    loopbackPools =
      [
        loopback4PoolRecord
        "${ulaBase}:0::/64"
      ]
      ++ lib.optional (ownSettings.loopback6Pool != null) ownSettings.loopback6Pool;
    fabricPools = {
      "4" = [loopback4PoolRecord transfer4PoolRecord];
      "6" = ["${ulaBase}::/48"] ++ lib.optional (ownSettings.loopback6Pool != null) ownSettings.loopback6Pool;
    };
    pinnedOutsidePool = lib.concatMap (
      name: let
        memberSettings = allMachines.${name}.settings;
        pool6 =
          if memberSettings.loopback6Pool != null
          then memberSettings.loopback6Pool
          else "${ulaBase}:0::/64";
      in
        lib.optional (
          memberSettings.ipv4 != null && cidr.validV4Pool ownSettings.loopback4Pool && !cidr.contains ownSettings.loopback4Pool "${memberSettings.ipv4}/32"
        ) "${name}/ipv4=${memberSettings.ipv4} outside loopback4Pool=${ownSettings.loopback4Pool}"
        ++ lib.optional (
          memberSettings.ipv6 != null && !cidr.contains pool6 "${memberSettings.ipv6}/128"
        ) "${name}/ipv6=${memberSettings.ipv6} outside ${
          if memberSettings.loopback6Pool != null
          then "loopback6Pool=${pool6}"
          else "the generated ${pool6} (set loopback6Pool on every member to pin IPv6 loopbacks)"
        }"
    ) (builtins.attrNames allMachines);
    memberNames = builtins.attrNames allMachines;
    unequalPoolMembers =
      builtins.filter (
        name: let
          memberSettings = allMachines.${name}.settings;
        in
          memberSettings.loopback4Pool
          != ownSettings.loopback4Pool
          || memberSettings.transfer4Pool != ownSettings.transfer4Pool
          || memberSettings.loopback6Pool != ownSettings.loopback6Pool
          || memberSettings.portRange != ownSettings.portRange
      )
      memberNames;
    memberNetifExports = lib.attrValues (
      clanLib.selectExports (
        scope: scope.serviceName == "netif" && builtins.elem scope.machineName memberNames
      )
      exports
    );
    # D75 (A7): a pool in a private or shared range on a member whose
    # underlay takes DHCP. A LAN that hands out that range later would
    # have its hosts dropped as "fabric source from outside the fabric".
    ownDhcp4 = lib.any (value: lib.any (link: link.dhcp4) (builtins.attrValues value.netif.links)) (
      builtins.filter (value: value ? netif) (lib.attrValues (
        clanLib.selectExports (
          scope: scope.serviceName == "netif" && scope.machineName == machine.name
        )
        exports
      ))
    );
    privatePools = builtins.filter (pool: cidr.validV4Pool pool && lib.any (cidr.overlap pool) ["10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10"]) [
      ownSettings.loopback4Pool
      ownSettings.transfer4Pool
    ];
    underlayCidrs = lib.unique (
      lib.concatMap (
        value: lib.concatMap (link: link.addresses) (builtins.attrValues value.netif.links)
      )
      memberNetifExports
    );
    memberClusterList =
      builtins.filter (
        facts: lib.any (name: facts.members ? ${name}) memberNames
      )
      clusterList;
    clusterCidrs = lib.unique (
      lib.concatMap (
        facts:
          [
            facts.network.podCIDRv4
            facts.network.podCIDRv6
            facts.network.serviceCIDRv4
            facts.network.serviceCIDRv6
          ]
          ++ lib.optionals facts.fabric.enabled [
            facts.fabric.ipv4Block
            facts.fabric.ipv6Block
          ]
      )
      memberClusterList
    );
    externalCidrs = underlayCidrs ++ clusterCidrs;
    externalPoolOverlaps =
      lib.concatMap (
        pool:
          map (prefix: {inherit pool prefix;}) (
            builtins.filter (other: cidr.overlap pool.cidr other) externalCidrs
          )
      )
      allocationPools;
    internalPoolOverlaps = builtins.filter (
      pair: cidr.overlap pair.first.cidr pair.second.cidr
    ) (pairs allocationPools);

    clusterRoutes = facts: let
      # A public pool (an edge entry, specs/edge-ecmp.md) is no part
      # of the fabric: its addresses arrive on a border's uplink and
      # reach a node over an edge tunnel, never over a fabric link.
      pools =
        lib.filterAttrs (
          _: pool: !(pool.public or false) && (pool.delivery == "shared-bgp" || pool.delivery == "node-bgp")
        )
        facts.pools;
    in {
      hosts = [];
      vips = lib.unique (lib.concatMap (pool: pool.blocks) (builtins.attrValues pools));
      # one route per node: the pod block size the cluster publishes
      pods = [
        {
          cidr = facts.network.podCIDRv4;
          mask = facts.network.podMaskSizeV4;
        }
        {
          cidr = facts.network.podCIDRv6;
          mask = facts.network.podMaskSizeV6;
        }
      ];
      services = lib.optionals facts.bgp.advertiseClusterIPs [
        facts.network.serviceCIDRv4
        facts.network.serviceCIDRv6
      ];
      extra = [];
    };
    # D75 (R-A5, I10): what a member may originate. A shared-bgp pool
    # from every node of its cluster; a node-bgp pool from its owner
    # only (D8), so a non-owner's announcement of it never passes the
    # spine's import filter or its WireGuard ACL. Consumption
    # (`consumptionRoutes`) still reads every pool of `clusterRoutes`.
    originRoutes = name: facts: let
      pools =
        lib.filterAttrs (
          _: pool:
            !(pool.public or false)
            && (
              pool.delivery
              == "shared-bgp"
              || (pool.delivery == "node-bgp" && pool.owner == name)
            )
        )
        facts.pools;
    in
      clusterRoutes facts
      // {
        vips = lib.unique (lib.concatMap (pool: pool.blocks) (builtins.attrValues pools));
      };
    # What the local Cilium may announce to this member's FRR: its
    # origin routes, and the public pools. FRR sends those on over the
    # edge sessions only (the `edge` service); no fabric session's
    # filter names them.
    ciliumRoutes = name: facts: let
      origin = originRoutes name facts;
      public = lib.filterAttrs (_: pool: (pool.public or false) && (pool.delivery == "shared-bgp" || (pool.delivery == "node-bgp" && pool.owner == name))) facts.pools;
    in
      origin // {vips = lib.unique (origin.vips ++ lib.concatMap (pool: pool.blocks) (builtins.attrValues public));};
    # D77 (fabric origin): networks a service on a member asks the
    # fabric to carry as that member's own routes and sources (a router's
    # fabric zones, specs/gateway.md G32), from the member's
    # `fabric_origin` exports. Read from the inventory, never from the
    # wire: only that member may originate them, exactly.
    fabricOriginOf = name:
      lib.unique (
        lib.concatMap (value: value.fabric_origin.prefixes or []) (
          lib.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports)
        )
      );
    # DP-F21 (T19): an `admin` leaf reaches ClusterIPs. Every node of a
    # cluster originates the cluster's Service CIDRs as one prefix
    # each; any node serves a ClusterIP that arrives on a fabric link
    # (Cilium `bpf-lb-external-clusterip`). Only `admin` leaves are sent
    # the routes. The kube guard still refuses the underlay.
    serviceAggregates = name:
      lib.unique (
        lib.concatMap (facts: [facts.network.serviceCIDRv4 facts.network.serviceCIDRv6]) (
          builtins.filter (facts: facts.members ? ${name}) clusterList
        )
      );
    originRoutesFor = name:
      frr.mergeRoutes (
        [
          (frr.emptyRoutes // {extra = fabricOriginOf name ++ serviceAggregates name;})
        ]
        ++ map (originRoutes name) (builtins.filter (facts: facts.members ? ${name}) clusterList)
      );
    localRoutes =
      originRoutesFor machine.name
      // {
        hosts = [
          "${ownAddress.ipv4}/32"
          "${ownAddress.ipv6}/128"
        ];
      };

    # specs/host-services.md §3, §5 (DP-K20, DP-K25): a member that
    # scrapes pods, or that pods push to, needs the way back to those
    # pods: the pod routes of the clusters its `host_service` export
    # names, and nothing else of them (no Service route, no `admin`).
    hostServicesOf = name:
      builtins.filter (value: value != null) (
        map (value: value.host_service or null) (lib.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports))
      );
    hostServiceClusters = name:
      lib.unique (
        lib.concatMap (
          hostService:
            lib.optionals (hostService.scrape.podPorts != []) hostService.scrape.clusters
            ++ lib.concatMap (endpoint: endpoint.fromClusters) (lib.attrValues hostService.endpoints)
        ) (hostServicesOf name)
      );
    consumptionRoutes = name: let
      access = allMachines.${name}.settings.access;
      includePods = isKubernetes name || access == "admin";
      hostServicePods = lib.concatMap (facts: (clusterRoutes facts).pods) (builtins.filter (facts: lib.elem facts.name (hostServiceClusters name)) clusterList);
      includeServices = access == "admin" && !isKubernetes name;
      localFacts = builtins.filter (facts: facts.members ? ${name}) clusterList;
      fullPeering = lib.all (facts: (facts.mesh.peers or null) == null) localFacts;
      selectedPeers = lib.unique (
        lib.concatMap (
          facts:
            if (facts.mesh.peers or null) == null
            then []
            else facts.mesh.peers
        )
        localFacts
      );
      accessibleFacts =
        builtins.filter (
          facts: facts.members ? ${name} || fullPeering || builtins.elem facts.name selectedPeers
        )
        clusterList;
      accessibleRoutes = frr.mergeRoutes (map clusterRoutes accessibleFacts);
      # DP-F21: routes by access level, and no more. A Kubernetes node
      # gets every LoadBalancer block (native routing needs them); a
      # `client` or `admin` leaf gets the clusters' fabric pools (the
      # private LoadBalancer addresses); a `member` leaf gets none.
      fabricPoolVips = lib.unique (
        lib.concatMap (facts: lib.optionals facts.fabric.enabled [facts.fabric.ipv4Block facts.fabric.ipv6Block]) accessibleFacts
      );
      vips =
        if isKubernetes name
        then accessibleRoutes.vips
        else if access == "client" || access == "admin"
        then fabricPoolVips
        else [];
    in {
      # D77 (design §3.11): every member's loopback is consumed by its
      # pool (a host route out of it), not one by one, so a member that
      # joins changes only its spines. What a member may originate (a
      # spine's import from a leaf) stays exact.
      hosts = [];
      hostPools = loopbackPools;
      inherit vips;
      pods =
        if includePods
        then accessibleRoutes.pods
        else hostServicePods;
      services = lib.optionals includeServices accessibleRoutes.services;
      # every other member's fabric origin: a pod that answers a router
      # zone's host needs the route back; and for an `admin` leaf the
      # Service CIDRs of the clusters it may reach (T19: always, not
      # only when a cluster advertises each ClusterIP)
      extra = lib.unique (
        lib.concatMap fabricOriginOf (builtins.filter (other: other != name) memberNames)
        ++ lib.optionals includeServices (lib.concatMap (facts: [facts.network.serviceCIDRv4 facts.network.serviceCIDRv6]) accessibleFacts)
      );
    };

    # R1: what a spine<->spine session carries. A spine is the only
    # path between leaves attached to different spines, so the session
    # between two spines carries everything any member consumes or
    # originates. One set for every spine pair, the same on both ends.
    spineTransitRoutes = frr.mergeRoutes (
      map consumptionRoutes memberNames ++ map originRoutesFor memberNames
    );
    # D73: the prefixes of a route set, as the link contract reads them
    cidrsOf = routes:
      routes.hosts
      ++ routes.hostPools or []
      ++ routes.vips
      ++ map (pod: pod.cidr) routes.pods
      ++ routes.services
      ++ routes.extra;
    spineTransitCidrs = cidrsOf spineTransitRoutes;
    # DP-F3: the consumed contract, whole: the fabric's pools and
    # everything any member consumes or originates (pod CIDRs,
    # LoadBalancer blocks, advertised Service CIDRs, fabric origins). A
    # destination in it never leaves by a link outside the fabric: not
    # at boot, not with BGP down, not during a partial deploy.
    contractCidrs = lib.unique (fabricPools."4" ++ fabricPools."6" ++ spineTransitCidrs);

    spineNames = lib.sort builtins.lessThan (builtins.attrNames (roles.spine.machines or {}));
    peerNames =
      if ownRole == "spine"
      then
        lib.unique (
          (builtins.filter (name: name != machine.name) spineNames) ++ leavesAttachedTo roles machine.name
        )
      else attachedSpines roles machine.name;

    endpointOf = name: let
      machineSettings = allMachines.${name}.settings;
    in
      if machineSettings.endpoint != null
      then machineSettings.endpoint
      else
        endpointFromSources {
          inherit exports;
          sources = machineSettings.endpointSources;
          machineName = name;
        };

    underlayMtuOf = name: let
      machineSettings = allMachines.${name}.settings;
      exportedMtu = mtuFromSources {
        inherit exports;
        sources = machineSettings.endpointSources;
        machineName = name;
      };
    in
      if exportedMtu != null
      then exportedMtu
      else machineSettings.underlayMtu;

    mkAdjacency = remoteName: let
      remoteSettings = allMachines.${remoteName}.settings;
      key = fabric.adjacencyKey instanceName machine.name remoteName;
      portGenerator = adjacencyPortGeneratorName remoteName;
      transfer4Generator = adjacencyTransfer4GeneratorName remoteName;
      transfer6Generator = adjacencyTransfer6GeneratorName remoteName;
      keyGenerator = adjacencyKeyGeneratorName remoteName;
      pskGenerator = adjacencyPskGeneratorName remoteName;
      generator = [
        portGenerator
        transfer4Generator
        transfer6Generator
      ];
      allocatedPort = builtins.fromJSON (
        allocation {
          generator = portGenerator;
          file = "port";
        }
      );
      prefixes = {
        ipv4 = allocation {
          generator = transfer4Generator;
          file = "transfer4";
        };
        ipv6 = allocation {
          generator = transfer6Generator;
          file = "transfer6";
        };
      };
      ordered = lib.sort builtins.lessThan [
        machine.name
        remoteName
      ];
      localIsFirst = machine.name == builtins.head ordered;
      firstAddress = {
        ipv4 = cidr.addressAt prefixes.ipv4 0;
        ipv6 = cidr.addressAtV6 prefixes.ipv6 0;
      };
      secondAddress = {
        ipv4 = cidr.addressAt prefixes.ipv4 1;
        ipv6 = cidr.addressAtV6 prefixes.ipv6 1;
      };
      localAddress =
        if localIsFirst
        then firstAddress
        else secondAddress;
      remoteAddress =
        if localIsFirst
        then secondAddress
        else firstAddress;
      localOverride = ownSettings.adjacencies.${remoteName} or {};
      remoteOverride = remoteSettings.adjacencies.${machine.name} or {};
      port =
        if (localOverride.port or null) != null
        then localOverride.port
        else if (remoteOverride.port or null) != null
        then remoteOverride.port
        else allocatedPort;
      # R6: one port for both ends; two different overrides never meet
      portOverrideConflict =
        (localOverride.port or null)
        != null
        && (remoteOverride.port or null) != null
        && localOverride.port != remoteOverride.port;
      remotePort = port;
      endpointHost =
        if (localOverride.endpoint or null) != null
        then localOverride.endpoint
        else endpointOf remoteName;
      endpoint = endpointString endpointHost remotePort;
      # R6: an override on either end binds both ends (the smaller wins),
      # so the two ends of one tunnel never differ in MTU
      mtuOverrides = builtins.filter (mtu: mtu != null) [
        (localOverride.underlayMtu or null)
        (remoteOverride.underlayMtu or null)
      ];
      underlayMtu =
        if mtuOverrides != []
        then lib.foldl' lib.min (builtins.head mtuOverrides) mtuOverrides
        else lib.min (underlayMtuOf machine.name) (underlayMtuOf remoteName);
      mtu = fabric.adjacencyMtu underlayMtu;
      # No option widens a link contract (DP-F9): the contract is the
      # routes of both ends, nothing an operator adds per adjacency.
      extraRoutes = frr.emptyRoutes;
      localEndpointHost = endpointOf machine.name;
      localFamily = endpointFamily localEndpointHost;
      remoteFamily = endpointFamily endpointHost;
      addressFamilyMismatch =
        localFamily != null && remoteFamily != null && localFamily != remoteFamily;
      hostnameEndpoint =
        (localEndpointHost != null && localFamily == null)
        || (endpointHost != null && remoteFamily == null);
      timerProfile =
        if (localOverride.timerProfile or null) != null
        then localOverride.timerProfile
        else if (remoteOverride.timerProfile or null) != null
        then remoteOverride.timerProfile
        else if ownSettings.site != null && ownSettings.site == remoteSettings.site
        then "site"
        else "wan";
      timerOverrideConflict =
        (localOverride.timerProfile or null)
        != null
        && (remoteOverride.timerProfile or null) != null
        && localOverride.timerProfile != remoteOverride.timerProfile;
      remoteRole = roleFor roles remoteName;
      importRoutes = frr.mergeRoutes [
        importBase
        extraRoutes
      ];
      importBase =
        if ownRole == "spine" && remoteRole == "spine"
        then spineTransitRoutes
        else if ownRole == "spine"
        then
          (originRoutesFor remoteName)
          // {
            hosts = let
              address = addressOf remoteName;
            in [
              "${address.ipv4}/32"
              "${address.ipv6}/128"
            ];
          }
        else consumptionRoutes machine.name;
      export = frr.mergeRoutes [
        (
          if ownRole == "spine" && remoteRole == "spine"
          then spineTransitRoutes
          else if ownRole == "spine"
          then consumptionRoutes remoteName
          else localRoutes
        )
        extraRoutes
      ];
      # D73 (link contract): `import` is what the peer may announce on
      # this link, and so every source it may send; `export` is what it
      # is sent routes for, and so every destination it may address.
      # WireGuard's AllowedIPs, the FRR lists and the nft sets all read
      # these two values.
      sources = lib.unique (cidrsOf importRoutes
        ++ [
          "${remoteAddress.ipv4}/32"
          "${remoteAddress.ipv6}/128"
        ]);
      destinations = lib.unique (cidrsOf export
        ++ [
          "${localAddress.ipv4}/32"
          "${localAddress.ipv6}/128"
        ]);
      # D77: a fabric link never carries outside sources (a transit
      # tunnel is its own link), so its ACL is its sources, exactly
      allowedIPs = sources;
      name = fabric.adjacencyName key;
      linkLocal = let
        hash = builtins.hashString "sha256" "${key}:${machine.name}";
      in "fe80::${builtins.substring 0 4 hash}:${builtins.substring 4 4 hash}:${builtins.substring 8 4 hash}:${builtins.substring 12 4 hash}";
    in {
      # `import` shadows the builtin as a binding name; keep it as the attribute.
      import = importRoutes;
      inherit
        addressFamilyMismatch
        allowedIPs
        destinations
        endpoint
        export
        generator
        hostnameEndpoint
        key
        keyGenerator
        portOverrideConflict
        linkLocal
        mtu
        name
        port
        portGenerator
        prefixes
        pskGenerator
        remoteName
        transfer4Generator
        transfer6Generator
        sources
        timerOverrideConflict
        timerProfile
        underlayMtu
        ;
      local = localAddress;
      remote = remoteAddress;
      remoteAsn = asnOf remoteName;
      nextHopSelf = ownRole == "spine";
      leaf = ownRole == "leaf";
      # DP-F5: the most prefixes this session may carry in one family,
      # from the contract: every member's host route, every fabric
      # origin, one pod block per Kubernetes node and, with a cluster on
      # the fabric, its LoadBalancer addresses (`maxServiceRoutes`); a
      # small margin for a change in flight. Past it FRR tears this
      # session down alone.
      # The number is a power of two, 64 at least: a member that joins
      # changes no other member's configuration until a step is crossed
      # (D77).
      prefixLimit = let
        counted =
          lib.length memberNames
          + lib.length (lib.concatMap fabricOriginOf memberNames)
          + lib.length kubernetesMachines
          + (
            if kubernetesMachines != []
            then ownSettings.maxServiceRoutes
            else 0
          )
          + 16;
        step = limit:
          if counted <= limit
          then limit
          else step (limit * 2);
      in
        step 64;
    };

    adjacencies = map mkAdjacency peerNames;
    ownFabricOrigin = fabricOriginOf machine.name;
    # a fabric origin is a prefix, of no other member, outside the
    # fabric's own addresses and every cluster's pod and Service CIDRs
    badFabricOrigin = builtins.filter (prefix: !(ip.isCidr prefix)) ownFabricOrigin;
    fabricOriginOverlaps = lib.concatMap (
      prefix:
        map (other: "${prefix} overlaps ${other}") (
          builtins.filter (cidr.overlap prefix) (
            fabricPools."4"
            ++ fabricPools."6"
            ++ clusterCidrs
            ++ lib.concatMap fabricOriginOf (builtins.filter (other: other != machine.name) memberNames)
          )
        )
    ) (builtins.filter ip.isCidr ownFabricOrigin);

    # DP-F9, DP-E3: nothing the fabric carries may capture the underlay.
    # A fabric origin, a LoadBalancer block or a pod CIDR that holds a
    # member's endpoint, lies in the network of the link that endpoint
    # is on, or holds this machine's deploy target would win over the
    # connected route (a more specific prefix) and pull the tunnels and
    # the deploy into the fabric. Checked for the whole contract beyond
    # the fabric's own pools (those have their own check).
    hostCidr = address:
      if lib.hasInfix ":" address
      then "${address}/128"
      else "${address}/32";
    endpointHosts = builtins.filter (host: host != null && ip.isLiteral host) (map endpointOf memberNames);
    endpointLinkCidrs = lib.unique (
      lib.concatMap (
        value:
          lib.concatMap (
            link:
              lib.optionals (lib.any (address: lib.elem (ip.addressFromCIDR address) endpointHosts) link.addresses) link.addresses
          ) (builtins.attrValues value.netif.links)
      )
      memberNetifExports
    );
    contractBeyondPools = builtins.filter (prefix: ip.isCidr prefix && !(lib.any (cidr.overlap prefix) (fabricPools."4" ++ fabricPools."6"))) spineTransitCidrs;
    underlayCaptures = targetAddress:
      lib.unique (
        lib.concatMap (
          prefix:
            map (other: "${prefix} holds or overlaps ${other.what} ${other.cidr}") (
              builtins.filter (other: cidr.overlap prefix other.cidr) (
                map (host: {
                  what = "the fabric endpoint";
                  cidr = hostCidr host;
                })
                endpointHosts
                ++ map (network: {
                  what = "the underlay network";
                  cidr = network;
                })
                endpointLinkCidrs
                ++ lib.optional (targetAddress != null && ip.isLiteral targetAddress) {
                  what = "the deploy target";
                  cidr = hostCidr targetAddress;
                }
              )
            )
        )
        contractBeyondPools
      );

    # D77 (O1, design §3.4): transit tunnels. Declared on the owner
    # (`border.transit.<upstream>`); the upstream end is derived, as
    # spine pairs are.
    transitOf = name: let
      memberBorder = allMachines.${name}.settings.border;
    in
      if memberBorder != null
      then memberBorder.transit
      else {};
    ownedPrefixesOf = name: let
      memberBorder = allMachines.${name}.settings.border;
    in
      if memberBorder != null
      then memberBorder.ownedPrefixes
      else [];
    # I am the owner of these tunnels: their upstream ends
    transitUp = builtins.filter (name: allMachines ? ${name} && name != machine.name) (builtins.attrNames (transitOf machine.name));
    # I am the upstream end of these tunnels: their owners
    transitDown = builtins.filter (name: name != machine.name && (transitOf name) ? ${machine.name}) memberNames;
    mkTransit = {
      owner,
      upstream,
    }: let
      isOwner = owner == machine.name;
      remoteName =
        if isOwner
        then upstream
        else owner;
      declared = (transitOf owner).${upstream};
      key = transitKey owner upstream;
      base = transitGeneratorBase owner upstream;
      portGenerator = "${base}-port";
      keyGenerator = "${base}-key";
      pskGenerator = "${base}-psk";
      port =
        if declared.port != null
        then declared.port
        else
          builtins.fromJSON (
            allocation {
              generator = portGenerator;
              file = "port";
            }
          );
      underlayMtu =
        if declared.underlayMtu != null
        then declared.underlayMtu
        else lib.min (underlayMtuOf owner) (underlayMtuOf upstream);
      endpointHost = endpointOf remoteName;
      owned = ownedPrefixesOf owner;
    in {
      inherit isOwner key keyGenerator owned port portGenerator pskGenerator remoteName underlayMtu;
      inherit (declared) return;
      name = "rt${builtins.substring 0 13 (builtins.hashString "sha256" key)}";
      mtu = fabric.adjacencyMtu underlayMtu;
      endpoint = endpointString endpointHost port;
      # The owner takes any source from the tunnel (its ingress rule
      # lets only owned destinations in); the upstream end takes only
      # the owner's own prefixes and sends it nothing else.
      allowedIPs =
        if isOwner
        then [
          "0.0.0.0/0"
          "::/0"
        ]
        else owned;
      table =
        if declared.table != null
        then declared.table
        else 1000 + lib.mod (asnOf upstream) 30000;
      priority =
        if declared.priority != null
        then declared.priority
        else 10000 + lib.mod (asnOf upstream) 20000;
    };
    transits =
      map (upstream:
        mkTransit {
          owner = machine.name;
          inherit upstream;
        })
      transitUp
      ++ map (owner:
        mkTransit {
          inherit owner;
          upstream = machine.name;
        })
      transitDown;
    ownerTransits = builtins.filter (transit: transit.isOwner) transits;
    upstreamTransits = builtins.filter (transit: !transit.isOwner) transits;
    returnTransits = builtins.filter (transit: transit.return) ownerTransits;
    transitNames = map (transit: transit.name) transits;
    # A2: a tunnel names another member, and never both ways
    badTransitKeys = builtins.filter (name: !(allMachines ? ${name}) || name == machine.name) (builtins.attrNames (transitOf machine.name));
    mutualTransits = builtins.filter (name: (transitOf name) ? ${machine.name}) transitUp;
    # D77: forwarding is derived. A spine relays the fabric; the
    # upstream end of a transit tunnel forwards the owner's prefixes. A
    # border ends outside traffic and relays none.
    forwarding = ownRole == "spine" || transitDown != [];
    # every WireGuard link of this member: the fabric's and the tunnels'
    wireguardLinks =
      map (adjacency: {inherit (adjacency) name port portGenerator key;}) adjacencies
      ++ map (transit: {inherit (transit) name port portGenerator key;}) transits;
    ownAsn = asnOf machine.name;
    poolsValid = cidr.validV4Pool ownSettings.loopback4Pool && cidr.validV4Pool ownSettings.transfer4Pool;
    allocationMembershipErrors =
      if !poolsValid
      then []
      else
        lib.concatMap (
          name: let
            memberSettings = allMachines.${name}.settings;
            address = addressOf name;
          in
            lib.optional (
              memberSettings.ipv4
              == null
              && !cidr.contains ownSettings.loopback4Pool "${address.ipv4}/32"
            ) "${name}/ipv4=${address.ipv4} outside loopback4Pool=${ownSettings.loopback4Pool}; run: clan vars generate ${name} --generator ${node4Generator} --regenerate"
            ++ lib.optional (
              memberSettings.ipv6
              == null
              && !cidr.contains "${ulaBase}:0::/64" "${address.ipv6}/128"
            ) "${name}/ipv6=${address.ipv6} outside ${ulaBase}:0::/64; run: clan vars generate ${name} --generator ${node6Generator} --regenerate"
        )
        memberNames
        ++ lib.concatMap (
          adjacency:
            lib.optional (!cidr.contains ownSettings.transfer4Pool adjacency.prefixes.ipv4) "${adjacency.key}/transfer4=${adjacency.prefixes.ipv4} outside transfer4Pool=${ownSettings.transfer4Pool}; run: clan vars generate <newer-machine> --generator ${adjacency.transfer4Generator} --regenerate"
            ++ lib.optional (!cidr.contains "${ulaBase}:1::/64" adjacency.prefixes.ipv6) "${adjacency.key}/transfer6=${adjacency.prefixes.ipv6} outside ${ulaBase}:1::/64; run: clan vars generate <newer-machine> --generator ${adjacency.transfer6Generator} --regenerate"
        )
        adjacencies;
    loopbackName = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" instanceName)}";
    frrConfig = frr.mkConfig {
      routerId = ownAddress.ipv4;
      sourceAddresses = ownAddress;
      localAsn = ownAsn;
      inherit (ownSettings) maximumPaths;
      inherit adjacencies border;
      networks = localRoutes.hosts ++ ownFabricOrigin ++ serviceAggregates machine.name;
      extraConfig = lib.concatMapStringsSep "\n" (
        facts:
          frr.mkCilium {
            localAsn = ownAsn;
            sourceAddresses = ownAddress;
            cluster = facts;
            routes = ciliumRoutes machine.name facts;
          }
      ) (builtins.filter (facts: facts.members ? ${machine.name}) clusterList);
    };
    ownSpines =
      if ownRole == "leaf"
      then attachedSpines roles machine.name
      else [];
    invalidSpines = builtins.filter (name: roleFor roles name != "spine") ownSettings.spines;
    unreachables = builtins.filter (
      link: link.endpoint == null && endpointOf machine.name == null
    ) (adjacencies ++ transits);
    collidingMachines = selector:
      builtins.filter (
        name: name != machine.name && selector name == selector machine.name
      )
      memberNames;
    ipv4CollisionMachines = collidingMachines (name: (addressOf name).ipv4);
    ipv6CollisionMachines = collidingMachines (name: (addressOf name).ipv6);
    asnCollisionMachines = collidingMachines asnOf;
    transfer4CollisionPairs = builtins.filter (
      pair: pair.first.prefixes.ipv4 == pair.second.prefixes.ipv4
    ) (pairs adjacencies);
    transfer6CollisionPairs = builtins.filter (
      pair: pair.first.prefixes.ipv6 == pair.second.prefixes.ipv6
    ) (pairs adjacencies);
    portCollisionPairs = builtins.filter (
      pair: pair.first.port == pair.second.port
    ) (pairs wireguardLinks);
    interfaceNames = map (adjacency: adjacency.name) adjacencies;
    linkNames = map (link: link.name) wireguardLinks;
    listenPorts = map (link: link.port) wireguardLinks;
    addressFamilyMismatches = builtins.filter (adjacency: adjacency.addressFamilyMismatch) adjacencies;
    hostnameEndpoints = builtins.filter (adjacency: adjacency.hostnameEndpoint) adjacencies;
    portOverrideConflicts = builtins.filter (adjacency: adjacency.portOverrideConflict) adjacencies;
    timerOverrideConflicts = builtins.filter (adjacency: adjacency.timerOverrideConflict) adjacencies;
    inherit (ownSettings) border;

    # D58/D72: routed-fabric is the native transport — every adjacency
    # WireGuard interface is a datapath interface keyed by its Linux
    # name. The stable loopback is also exported on every node and is the
    # uniform directRoutingDevice in the cluster-wide Cilium ConfigMap.
    # D77: a transit tunnel is a datapath interface too (Cilium serves
    # VIPs on it), marked `outside`: never a trusted source of cluster
    # traffic (the kube guard and reverse-path rules skip it).
    transportInterfaces =
      {
        ${loopbackName} = {
          mtu = fabric.adjacencyMtu (underlayMtuOf machine.name);
        };
      }
      // lib.listToAttrs (
        map (adjacency: {
          inherit (adjacency) name;
          value = {
            inherit (adjacency) mtu;
          };
        })
        adjacencies
      )
      // lib.listToAttrs (
        map (transit: {
          inherit (transit) name;
          value = {
            inherit (transit) mtu;
            outside = true;
          };
        })
        transits
      );
    directRoutingDevice = loopbackName;
  in {
    exports = mkExports {
      peer.hosts = [
        {plain = ownAddress.ipv4;}
        {plain = ownAddress.ipv6;}
      ];
      node_transport = {
        schemaVersion = 1;
        inherit (ownAddress) ipv4 ipv6;
        inherit (ownSettings) port;
        service = "routed-fabric";
        instance = instanceName;
        asn = ownAsn;
        interfaces = transportInterfaces;
        # DP-S1: a source in the fabric's pools is true on a fabric link
        # only
        insideRanges = fabricPools."4" ++ fabricPools."6";
        # DP-F21: a cluster may admit a `client` or `admin` leaf as a
        # Service source
        inherit (ownSettings) access;
        inherit directRoutingDevice;
        endpoint = endpointString (endpointOf machine.name) ownSettings.port;
        native.routeExchange = "local-router";
        internalLoadBalancer = true;
        nodePort = true;
      };
      routed_fabric = {
        schemaVersion = 1;
        asn = ownAsn;
        inherit (ownAddress) ipv4 ipv6;
        inherit (ownSettings) access;
        topology = ownRole;
        border = {
          enabled = border != null;
          ownedPrefixes =
            if border != null
            then border.ownedPrefixes
            else [];
        };
        loopback = loopbackName;
        adjacencies = lib.listToAttrs (
          map (adjacency: {
            name = adjacency.remoteName;
            value = {
              inherit
                (adjacency)
                allowedIPs
                endpoint
                mtu
                name
                port
                prefixes
                timerProfile
                ;
              inherit (adjacency.local) ipv4 ipv6;
            };
          })
          adjacencies
        );
        transit = lib.listToAttrs (
          map (transit: {
            name = transit.remoteName;
            value = {
              inherit (transit) name port mtu;
              owner = transit.isOwner;
            };
          })
          transits
        );
      };
    };

    nixosModule = {
      config,
      pkgs,
      ...
    }: let
      # D77 (design §3.9): every WireGuard link (an adjacency or a
      # transit tunnel) has a key pair per end and a preshared key. The
      # key generator has the same name on both ends, in each machine's
      # own store; the preshared key is shared by the two ends only. A
      # link's keys rotate alone: regenerate, deploy both ends.
      privateKeyOf = link: "!include ${config.clan.core.vars.generators.${link.keyGenerator}.files.privatekey.path}";
      presharedKeyOf = link: "!include ${config.clan.core.vars.generators.${link.pskGenerator}.files.psk.path}";
      publicKeyOf = link:
        lib.trim (
          clanLib.getPublicValue {
            generator = link.keyGenerator;
            machine = link.remoteName;
            file = "publickey";
            flake = config.clan.core.settings.directory;
            default = throw "routed-fabric/${instanceName}: missing public key of '${link.remoteName}' for ${link.key} (${link.keyGenerator}); run: clan vars generate ${link.remoteName} --generator ${link.keyGenerator}";
          }
        );
      # The netif link hardening (N47) on every WireGuard link of the
      # fabric: no redirect, no source route, no router advertisement
      linkSysctl = {
        ipv4 = baseline.everyLink4;
        ipv6 = baseline.everyLink6 // {accept_ra = 0;};
      };
      portScript = ''
        python3 - <<'PY'
        import os
        import secrets
        from pathlib import Path

        out = Path(os.environ["out"])
        start = ${toString ownSettings.portRange.start}
        end = ${toString ownSettings.portRange.end}
        if start > end:
            raise ValueError("portRange.start must not exceed portRange.end")
        port = start + secrets.randbelow(end - start + 1)
        (out / "port").write_text(f"{port}\n")
        PY
      '';
      # The shared secret of one link's two ends
      pskGenerator = {
        share = true;
        files.psk = {
          owner = "root";
          group = "root";
          mode = "0400";
          restartUnits = ["ifstate.service"];
        };
        runtimeInputs = [pkgs.wireguard-tools];
        script = ''
          wg genpsk > "$out"/psk
        '';
      };
      # A WireGuard key pair: the private key is deployed, the public one
      # is read by the other end at evaluation
      keyPairGenerator = {
        files.privatekey = {
          owner = "root";
          group = "root";
          mode = "0400";
          restartUnits = ["ifstate.service"];
        };
        files.publickey = {
          secret = false;
          deploy = false;
        };
        runtimeInputs = [pkgs.wireguard-tools];
        script = ''
          wg genkey > "$out"/privatekey
          wg pubkey < "$out"/privatekey > "$out"/publickey
        '';
      };
      ifstateInterfaces =
        {
          ${loopbackName} = {
            addresses = [
              "${ownAddress.ipv4}/32"
              "${ownAddress.ipv6}/128"
            ];
            link = {
              kind = "dummy";
              state = "up";
              mtu = transportInterfaces.${loopbackName}.mtu;
            };
          };
        }
        // lib.listToAttrs (
          map (adjacency: {
            inherit (adjacency) name;
            value = {
              addresses = [
                {
                  address = "${adjacency.local.ipv4}/31";
                  scope = "link";
                }
                # No scope here: the kernel derives an IPv6 address's
                # scope from the address and ignores a declared one, so
                # IfState would see a mismatch and delete and re-add the
                # address on every apply, under the BGP session.
                "${adjacency.local.ipv6}/127"
                "${adjacency.linkLocal}/64"
              ];
              link = {
                kind = "wireguard";
                state = "up";
                inherit (adjacency) mtu;
              };
              # D75 (design §3.8): a fabric link takes no redirect, no
              # source route and no router advertisement. The netif
              # baseline (N47) on the link itself, so IfState restores
              # it on every apply. No `rp_filter`: the design does not
              # lean on it (I11), and a value set here does not hold.
              sysctl = linkSysctl;
              wireguard = {
                private_key = privateKeyOf adjacency;
                listen_port = adjacency.port;
                peers.${publicKeyOf adjacency} =
                  {
                    allowedips = adjacency.allowedIPs;
                    preshared_key = presharedKeyOf adjacency;
                    persistent_keepalive_interval = 25;
                  }
                  // lib.optionalAttrs (adjacency.endpoint != null) {
                    inherit (adjacency) endpoint;
                  };
              };
            };
          })
          adjacencies
        )
        # D77 (design §3.4): a transit tunnel has no address, no BGP
        # and no transfer prefix: it is a link outside the fabric
        // lib.listToAttrs (
          map (transit: {
            inherit (transit) name;
            value = {
              link = {
                kind = "wireguard";
                state = "up";
                inherit (transit) mtu;
              };
              sysctl = linkSysctl;
              wireguard = {
                private_key = privateKeyOf transit;
                listen_port = transit.port;
                peers.${publicKeyOf transit} =
                  {
                    allowedips = transit.allowedIPs;
                    preshared_key = presharedKeyOf transit;
                    persistent_keepalive_interval = 25;
                  }
                  // lib.optionalAttrs (transit.endpoint != null) {
                    inherit (transit) endpoint;
                  };
              };
            };
          })
          transits
        );
      # D75 (I8): the fabric's pools are unreachable until BGP or a
      # link says otherwise. A /32 or a /31 is more specific and wins;
      # when it is withdrawn the packet gets "No route to host" at once
      # and never follows the default route. The guard's `egress` chain
      # is the second layer, and the only one for a bogus more-specific
      # route.
      # DP-F3: an aggregate for every prefix of the contract, not only
      # the pools. BGP's routes are more specific or have a lower
      # metric, and so is the connected route of an origin's owner and a
      # node's own pod block.
      unreachableRoutes =
        map (prefix: {
          to = prefix;
          type = "unreachable";
          preference = 4294967000;
        })
        contractCidrs;
      # D77: the owner's replies from an owned prefix leave by the
      # tunnel (a policy table whose default is the tunnel, no `via`);
      # the upstream end routes the owner's prefixes into the tunnel.
      ifstateRoutes =
        unreachableRoutes
        ++ lib.concatMap (transit: [
          {
            to = "0.0.0.0/0";
            dev = transit.name;
            inherit (transit) table;
          }
          {
            to = "::/0";
            dev = transit.name;
            inherit (transit) table;
          }
        ])
        returnTransits
        ++ lib.concatMap (
          transit:
            map (prefix: {
              to = prefix;
              dev = transit.name;
            })
            transit.owned
        )
        upstreamTransits;
      ifstateRules =
        lib.concatMap (
          transit:
            map (prefix: {
              from = prefix;
              inherit (transit) table priority;
            })
            transit.owned
        )
        returnTransits;
      netifPolicyLinks = lib.concatMap (
        instance:
          builtins.filter (link: (link.routingPolicy.table or null) != null) (
            builtins.attrValues instance.links
          )
      ) (builtins.attrValues config.clan.networkFacts.netif);
      netifPolicyTables = map (link: link.routingPolicy.table) netifPolicyLinks;
      netifRulePriorities =
        lib.concatMap (
          link:
            (lib.genList (i: link.routingPolicy.priority + i) (lib.length link.routingPolicy.from))
            ++ (lib.genList (i: link.routingPolicy.priority + 50 + i) (lib.length link.routingPolicy.to))
        )
        netifPolicyLinks;
      returnTables = map (transit: transit.table) returnTransits;
      returnRulePriorities = map (transit: transit.priority) returnTransits;
      upstreamPeers =
        if border != null
        then border.upstreamPeers
        else [];
      ownedPrefixes =
        if border != null
        then border.ownedPrefixes
        else [];
      prefixLength = prefix: lib.toInt (lib.last (lib.splitString "/" prefix));
      shortOwnedPrefixes =
        builtins.filter (
          prefix:
            prefixLength prefix
            < (
              if isV6 prefix
              then 16
              else 8
            )
        )
        ownedPrefixes;
      clusterAddressCidrs =
        lib.concatMap (facts: [
          facts.network.podCIDRv4
          facts.network.podCIDRv6
          facts.network.serviceCIDRv4
          facts.network.serviceCIDRv6
        ])
        clusterList;
      ownedOverlaps =
        lib.concatMap (
          prefix:
            map (other: "${prefix} overlaps ${other}") (
              builtins.filter (cidr.overlap prefix) (fabricPools."4" ++ fabricPools."6" ++ clusterAddressCidrs)
            )
        )
        ownedPrefixes;
      badAcceptedPrefixes = builtins.filter (entry: let
        parts = lib.splitString " " entry;
      in
        builtins.match "[0-9a-fA-F:./]+( (ge|le) [0-9]+){0,2}" entry
        == null
        || !(ip.isCidr (builtins.head parts))) (lib.concatMap (peer: peer.acceptedPrefixes) upstreamPeers);
      upstream4 = map (peer: peer.address) (
        builtins.filter (peer: ip.isIpv4 peer.address) upstreamPeers
      );
      upstream6 = map (peer: peer.address) (
        builtins.filter (peer: ip.isIpv6 peer.address) upstreamPeers
      );
      # DP-K24 (specs/host-services.md §4): what this machine offers to
      # a cluster's pods, when it is a member and no node of it. One row
      # per endpoint: the cluster's pod CIDRs, the port, on the fabric
      # links only. (On a node the kube service renders the row.)
      hostServiceRules = lib.concatMapStrings (
        hostService:
          lib.concatStrings (
            lib.mapAttrsToList (
              _: endpoint: let
                pods = lib.concatMap (facts: [facts.network.podCIDRv4 facts.network.podCIDRv6]) (
                  builtins.filter (facts: lib.elem facts.name endpoint.fromClusters && !(facts.members ? ${machine.name})) clusterList
                );
                rule = family: ranges:
                  lib.optionalString (ranges != [] && interfaceNames != []) ''
                    iifname ${quoted interfaceNames} ${family} saddr { ${lib.concatStringsSep ", " ranges} } ${endpoint.protocol} dport ${toString endpoint.port} accept
                  '';
              in
                rule "ip" (builtins.filter (range: range != null && !(isV6 range)) pods) + rule "ip6" (builtins.filter (range: range != null && isV6 range) pods)
            )
            hostService.endpoints
          )
      ) (hostServicesOf machine.name);
      upstreamFirewallRules =
        lib.optionalString (upstream4 != []) ''
          ip saddr { ${lib.concatStringsSep ", " upstream4} } tcp dport 179 accept
          ip saddr { ${lib.concatStringsSep ", " upstream4} } udp dport { 3784, 4784 } accept
        ''
        + lib.optionalString (upstream6 != []) ''
          ip6 saddr { ${lib.concatStringsSep ", " upstream6} } tcp dport 179 accept
          ip6 saddr { ${lib.concatStringsSep ", " upstream6} } udp dport { 3784, 4784 } accept
        '';
      otherWireguardPorts =
        lib.mapAttrsToList (name: interface: {
          inherit name;
          port = interface.wireguard.listen_port;
        }) (
          lib.filterAttrs (
            name: interface:
              !(builtins.elem name linkNames)
              && (interface.link.kind or null) == "wireguard"
              && (interface.wireguard.listen_port or null) != null
          )
          (config.networking.ifstate.settings.interfaces or {})
        );
      externalPortCollisions =
        lib.concatMap (
          link:
            map (other: {
              adjacency = link;
              inherit other;
            }) (
              builtins.filter (other: other.port == link.port) otherWireguardPorts
            )
        )
        wireguardLinks;
      reservedPortRanges =
        map (
          entry: let
            parts = lib.splitString "-" entry;
          in {
            start = builtins.fromJSON (builtins.head parts);
            end = builtins.fromJSON (builtins.elemAt parts (lib.length parts - 1));
          }
        )
        config.clanServices.networking.reservedPorts;
      portRangeConflicts =
        builtins.filter (
          range:
            ownSettings.portRange.start <= range.end && range.start <= ownSettings.portRange.end
        ) (
          reservedPortRanges
          ++ lib.optional (isKubernetes machine.name) {
            start = 30000;
            end = 32767;
          }
        );
      ownPoolKey = "routed-fabric/${instanceName}";
      foreignPools = lib.concatMap (
        owner: map (pool: pool // {inherit owner;}) config.clan.networkFacts.allocationPools.${owner}
      ) (builtins.attrNames (removeAttrs config.clan.networkFacts.allocationPools [ownPoolKey]));
      explicitAddressOverlaps =
        lib.concatMap (
          claim: let
            otherPools = builtins.filter (pool: pool.name != claim.ownPool) allocationPools;
            candidates =
              map (pool: pool // {owner = ownPoolKey;}) otherPools
              ++ foreignPools
              ++ map (prefix: {
                name = "underlay/cluster";
                cidr = prefix;
                owner = "member underlay/cluster";
              })
              externalCidrs;
          in
            map (pool: "${claim.setting}=${claim.cidr} overlaps ${pool.owner}/${pool.name}=${pool.cidr}") (
              builtins.filter (pool: cidr.overlap claim.cidr pool.cidr) candidates
            )
        ) (
          lib.optional (ownSettings.ipv4 != null) {
            setting = "ipv4";
            cidr = "${ownAddress.ipv4}/32";
            ownPool = "loopback4Pool";
          }
          ++ lib.optional (ownSettings.ipv6 != null) {
            setting = "ipv6";
            cidr = "${ownAddress.ipv6}/128";
            ownPool =
              if ownSettings.loopback6Pool != null
              then "loopback6Pool"
              else "loopback6";
          }
        );
      # Mode scoping (N4): rendered only in the instance's modes.
      modeActive = modeScope.active config ownSettings.modes;

      # D73: the guard. One table, the same shape on every member.
      # Stateless (a flow whose two directions use different spines
      # passes) and in its own table, so it only ever drops: what the
      # NixOS firewall and other services accept or refuse stays theirs.
      #   ingress  addresses, before conntrack, input and forward alike:
      #            a fabric link carries only its contract (sources the
      #            peer may announce, destinations it is sent routes
      #            for); a link outside the fabric neither carries a
      #            fabric source nor reaches a fabric address;
      #   forward  topology: a packet that uses a fabric link is
      #            forwarded only between fabric links (a spine), pod
      #            links and links their owner declared inside;
      #   egress   a fabric destination never leaves by another link.
      # A transit tunnel (D77) is a link outside the fabric: it is in no
      # list of the guard, so the rules above class it as outside. Three
      # rules are its own: on the owner it reaches owned prefixes only;
      # on the upstream end our own sources never enter it; on both
      # ends TCP's MSS is clamped to it.
      isV6 = lib.hasInfix ":";
      v4Of = builtins.filter (prefix: !(isV6 prefix));
      v6Of = builtins.filter isV6;
      # F: the fabric's own addresses, its pools (A5: a pinned
      # loopback lies in its pool)
      fabricAddresses = fabricPools;
      quoted = names: "{ ${lib.concatMapStringsSep ", " (name: ''"${name}"'') names} }";
      nftSet = name: family: elements: ''
        set ${name} {
          type ${
          if family == "4"
          then "ipv4_addr"
          else "ipv6_addr"
        }; flags interval; auto-merge;
          ${lib.optionalString (elements != []) "elements = { ${lib.concatStringsSep ", " elements} }"}
        }
      '';
      contractLinks = adjacencies;
      localLinks = ["lo" loopbackName "cilium*" "lxc*"];
      podLinks = ["cilium*" "lxc*"];
      declaredInside = config.clan.networkFacts.fabricInside;
      guard = adjacencies != [];
      # D75 (probe P6): FRR's session with the local Cilium agent is on
      # the loopback, and its client is cilium-agent (root). Another
      # local user must not open BGP there.
      ciliumNeighbor = lib.any (facts: facts.members ? ${machine.name}) clusterList;
      ownerTunnels = map (transit: transit.name) ownerTransits;
      upstreamTunnels = map (transit: transit.name) upstreamTransits;
      # What the upstream end never lets into a tunnel as a source: the
      # fabric's addresses, everything any member may originate or
      # consume (pods, Services, VIPs), and the owners' prefixes. Cilium
      # maps a source address to an identity (design §9 A9).
      ours = lib.unique (
        fabricAddresses."4"
        ++ fabricAddresses."6"
        ++ spineTransitCidrs
        ++ lib.concatMap (transit: transit.owned) upstreamTransits
      );
      # DP-F22 (T17, T18): the drain. `on`: BGP graceful-shutdown (every
      # FRR peer lowers the preference of our routes with no rule of its
      # own), three seconds for the peers to move, then the BFD profiles
      # admin down, so a peer does not take FRR's stop for a failure.
      # `off` undoes both; a restart of FRR does so as well.
      fabricDrain = pkgs.writeShellApplication {
        name = "fabric-drain";
        runtimeInputs = [pkgs.frr pkgs.coreutils pkgs.gnugrep pkgs.util-linux];
        text = ''
          asn=${toString ownAsn}
          bfd() { vtysh -c 'configure terminal' -c 'bfd' -c 'profile site' -c "$1" -c 'exit' -c 'profile wan' -c "$1"; }
          case "''${1:-status}" in
            on)
              vtysh -c 'configure terminal' -c "router bgp $asn" -c 'bgp graceful-shutdown'
              sleep 3
              bfd 'shutdown'
              logger -t fabric-drain drained
              ;;
            off)
              vtysh -c 'configure terminal' -c "router bgp $asn" -c 'no bgp graceful-shutdown'
              bfd 'no shutdown'
              logger -t fabric-drain undrained
              ;;
            status)
              if vtysh -c 'show running-config' | grep 'bgp graceful-shutdown' >/dev/null; then
                echo drained
              else
                echo serving
              fi
              ;;
            *)
              echo "usage: fabric-drain on|off|status" >&2
              exit 2
              ;;
          esac
        '';
      };
      guardTable = ''
        ${nftSet "fabric4" "4" fabricAddresses."4"}
        ${nftSet "fabric6" "6" fabricAddresses."6"}
        ${nftSet "contract4" "4" (v4Of contractCidrs)}
        ${nftSet "contract6" "6" (v6Of contractCidrs)}
        ${lib.concatMapStrings (adjacency: ''
            ${nftSet "src4_${adjacency.name}" "4" (v4Of adjacency.sources)}
            ${nftSet "src6_${adjacency.name}" "6" (v6Of adjacency.sources)}
            ${nftSet "dst4_${adjacency.name}" "4" (v4Of adjacency.destinations)}
            ${nftSet "dst6_${adjacency.name}" "6" (v6Of adjacency.destinations)}
            chain link_${adjacency.name} {
              ip saddr != @src4_${adjacency.name} counter drop comment "${adjacency.remoteName}: source outside its contract"
              ip6 saddr != @src6_${adjacency.name} counter drop comment "${adjacency.remoteName}: source outside its contract"
              ip daddr != @dst4_${adjacency.name} counter drop comment "${adjacency.remoteName}: destination outside its contract"
              ip6 daddr != @dst6_${adjacency.name} counter drop comment "${adjacency.remoteName}: destination outside its contract"
              ${lib.optionalString (ownRole == "spine") ''fib daddr oifname ${quoted interfaceNames} notrack comment "relayed: no state"''}
              accept
            }
          '')
          contractLinks}
        ${lib.optionalString (ownerTunnels != []) ''
          ${nftSet "owned4" "4" (v4Of ownedPrefixes)}
          ${nftSet "owned6" "6" (v6Of ownedPrefixes)}
        ''}
        ${lib.optionalString (upstreamTunnels != []) ''
          ${nftSet "ours4" "4" (v4Of ours)}
          ${nftSet "ours6" "6" (v6Of ours)}
        ''}
        chain ingress {
          type filter hook prerouting priority raw; policy accept;
          ${lib.optionalString (contractLinks != []) ''
          iifname vmap { ${lib.concatMapStringsSep ", " (adjacency: ''"${adjacency.name}" : goto link_${adjacency.name}'') contractLinks} }
        ''}
          iifname ${quoted localLinks} accept
          ${lib.optionalString (ownerTunnels != []) ''
          iifname ${quoted ownerTunnels} ip daddr != @owned4 counter drop comment "transit: outside reaches ownedPrefixes only"
          iifname ${quoted ownerTunnels} ip6 daddr != @owned6 counter drop comment "transit: outside reaches ownedPrefixes only"
        ''}
          ip saddr @fabric4 counter drop comment "fabric source from outside the fabric"
          ip6 saddr @fabric6 counter drop comment "fabric source from outside the fabric"
          ${lib.optionalString (declaredInside != []) "iifname ${quoted declaredInside} accept"}
          ip daddr @fabric4 counter drop comment "outside to a fabric address"
          ip6 daddr @fabric6 counter drop comment "outside to a fabric address"
        }
        chain forward {
          type filter hook forward priority filter - 5; policy accept;
          ${lib.optionalString (upstreamTunnels != []) ''
          oifname ${quoted upstreamTunnels} ip saddr @ours4 counter drop comment "transit: our own source from outside"
          oifname ${quoted upstreamTunnels} ip6 saddr @ours6 counter drop comment "transit: our own source from outside"
        ''}
          ${lib.optionalString (interfaceNames != []) ''
          iifname ${quoted interfaceNames} goto from_fabric
          oifname ${quoted interfaceNames} goto into_fabric
        ''}
        }
        chain from_fabric {
          ${lib.optionalString (ownRole == "spine") "oifname ${quoted interfaceNames} accept"}
          oifname ${quoted (podLinks ++ declaredInside)} accept
          counter drop comment "from the fabric to a link outside it"
        }
        chain into_fabric {
          iifname ${quoted (podLinks ++ declaredInside)} accept
          counter drop comment "from outside into a fabric link"
        }
        chain egress {
          type filter hook postrouting priority filter; policy accept;
          oifname ${quoted (interfaceNames ++ localLinks ++ declaredInside)} accept
          ip daddr @contract4 counter drop comment "fabric destination on a link outside the fabric"
          ip6 daddr @contract6 counter drop comment "fabric destination on a link outside the fabric"
        }
        ${lib.optionalString (transits != []) ''
          chain clamp {
            type filter hook forward priority mangle; policy accept;
            oifname ${quoted transitNames} tcp flags syn tcp option maxseg size set rt mtu
            iifname ${quoted transitNames} tcp flags syn tcp option maxseg size set rt mtu
          }
        ''}
        ${lib.optionalString ciliumNeighbor ''
          chain local_out {
            type filter hook output priority filter; policy accept;
            oifname "lo" tcp dport 179 meta skuid != 0 counter reject comment "BGP on the loopback is for root"
          }
        ''}
      '';
    in {
      imports = [
        ../../lib/kube-cluster/network-facts.nix
        ../../lib/modes.nix
      ];

      config = modeScope.scope modeActive {
        warnings =
          lib.optional (ownDhcp4 && privatePools != []) "routed-fabric/${instanceName}: ${lib.concatStringsSep ", " privatePools} lies in a private or shared IPv4 range and '${machine.name}' takes its underlay address by DHCP: a LAN in that range would have its hosts dropped as fabric sources; the default pools are in 198.18.0.0/15"
          # H5: nothing originates ownedPrefixes; without an upstream
          # session nobody announces them either
          ++ lib.optional (border != null && border.ownedPrefixes != [] && border.upstreamPeers == []) "routed-fabric/${instanceName}: '${machine.name}' owns ${lib.concatStringsSep ", " border.ownedPrefixes} and has no upstream session: nothing announces them, so the route to them (to the upstream end of its transit tunnels) is the operator's";

        assertions =
          modeScope.assertions {
            service = "routed-fabric";
            inherit instanceName config;
            machineName = machine.name;
            inherit (ownSettings) modes;
            everyMode =
              if ownRole == "spine"
              then "a spine"
              else if border != null
              then "a border"
              else null;
          }
          ++ [
            {
              assertion = ownRole == "spine" || ownSpines != [];
              message = "routed-fabric/${instanceName}: leaf '${machine.name}' must attach to at least one spine-role machine";
            }
            {
              assertion = invalidSpines == [];
              message = "routed-fabric/${instanceName}: invalid or non-spine references on '${machine.name}': ${lib.concatStringsSep ", " invalidSpines}";
            }
            {
              assertion = ownRole != "spine" || ownSettings.spines == [];
              message = "routed-fabric/${instanceName}: spine '${machine.name}' must not declare settings.spines (spine pairs and leaf attachments are derived)";
            }
            {
              assertion = unreachables == [];
              message = "routed-fabric/${instanceName}: each adjacency needs at least one reachable endpoint; missing ${
                lib.concatMapStringsSep ", " (adjacency: adjacency.key) unreachables
              }";
            }
            {
              assertion = ipv4CollisionMachines == [];
              message = "routed-fabric/${instanceName}: loopback IPv4 ${ownAddress.ipv4} collides on owners ${machine.name}, ${
                lib.concatStringsSep ", " ipv4CollisionMachines
              }; regenerate the newer machine: clan vars generate <newer-machine> --generator ${node4Generator} --regenerate";
            }
            {
              assertion = ipv6CollisionMachines == [];
              message = "routed-fabric/${instanceName}: loopback IPv6 ${ownAddress.ipv6} collides on owners ${machine.name}, ${
                lib.concatStringsSep ", " ipv6CollisionMachines
              }; regenerate the newer machine: clan vars generate <newer-machine> --generator ${node6Generator} --regenerate";
            }
            {
              assertion = asnCollisionMachines == [];
              message = "routed-fabric/${instanceName}: ASN ${toString ownAsn} collides on owners ${machine.name}, ${
                lib.concatStringsSep ", " asnCollisionMachines
              }; regenerate the newer machine: clan vars generate <newer-machine> --generator ${asnGenerator} --regenerate";
            }
            {
              assertion = allocationMembershipErrors == [];
              message = "routed-fabric/${instanceName}: allocated values escaped their pools: ${
                lib.concatStringsSep "; " allocationMembershipErrors
              }";
            }
            {
              assertion = poolRecordDrift == [];
              message = lib.concatStringsSep "\n" poolRecordDrift;
            }
            {
              assertion = cidr.validV4Pool ownSettings.loopback4Pool && cidr.validV4Pool ownSettings.transfer4Pool;
              message = "routed-fabric/${instanceName}: loopback4Pool and transfer4Pool must be canonical IPv4 CIDRs with host bits clear and at least four addresses";
            }
            {
              assertion = unequalPoolMembers == [];
              message = "routed-fabric/${instanceName}: allocation settings differ on ${
                lib.concatStringsSep ", " unequalPoolMembers
              }; set loopback4Pool, transfer4Pool, and portRange identically on every member";
            }
            {
              assertion = internalPoolOverlaps == [];
              message = "routed-fabric/${instanceName}: allocation pools overlap (${
                lib.concatMapStringsSep "; " (
                  pair: "${pair.first.name}=${pair.first.cidr} with ${pair.second.name}=${pair.second.cidr}"
                )
                internalPoolOverlaps
              }); set loopback4Pool and transfer4Pool to disjoint member-uniform values";
            }
            {
              assertion = externalPoolOverlaps == [];
              message = "routed-fabric/${instanceName}: allocation pools overlap underlay or cluster CIDRs (${
                lib.concatMapStringsSep "; " (
                  overlap: "${overlap.pool.name}=${overlap.pool.cidr} with ${overlap.prefix}"
                )
                externalPoolOverlaps
              }); move the conflicting prefix or set loopback4Pool/transfer4Pool away from it; a deliberate ULA renumber requires: clan vars generate ${machine.name} --generator ${ulaGenerator} --regenerate";
            }
            {
              assertion = ownSettings.portRange.start <= ownSettings.portRange.end;
              message = "routed-fabric/${instanceName}: portRange.start must not exceed portRange.end; set an inclusive range such as 10000–29999 on every member";
            }
            {
              assertion = portRangeConflicts == [];
              message = "routed-fabric/${instanceName}: portRange ${toString ownSettings.portRange.start}-${toString ownSettings.portRange.end} overlaps reserved or Kubernetes NodePort ranges; set a disjoint member-uniform portRange";
            }
            {
              assertion = explicitAddressOverlaps == [];
              message = "routed-fabric/${instanceName}: explicit addresses overlap foreign pools or member underlay/cluster CIDRs: ${
                lib.concatStringsSep "; " explicitAddressOverlaps
              }; choose addresses outside those prefixes";
            }
            {
              assertion = portCollisionPairs == [] && externalPortCollisions == [];
              message = "routed-fabric/${instanceName}: ${
                lib.concatStringsSep "; " (
                  map (
                    pair: "adjacency port ${toString pair.first.port} collides on owners ${pair.first.key} and ${pair.second.key}; regenerate the newer machine: clan vars generate <newer-machine> --generator ${pair.first.portGenerator} --regenerate"
                  )
                  portCollisionPairs
                  ++ map (
                    collision: "adjacency ${collision.adjacency.key} port ${toString collision.adjacency.port} collides with WireGuard interface ${collision.other.name}; regenerate the newer machine: clan vars generate <newer-machine> --generator ${collision.adjacency.portGenerator} --regenerate"
                  )
                  externalPortCollisions
                )
              }";
            }
            {
              assertion = transfer4CollisionPairs == [];
              message = "routed-fabric/${instanceName}: ${
                lib.concatStringsSep "; " (
                  map (
                    pair: "transfer4 ${pair.first.prefixes.ipv4} collides on owners ${pair.first.key} and ${pair.second.key}; regenerate the newer machine: clan vars generate <newer-machine> --generator ${pair.first.transfer4Generator} --regenerate"
                  )
                  transfer4CollisionPairs
                )
              }";
            }
            {
              assertion = transfer6CollisionPairs == [];
              message = "routed-fabric/${instanceName}: ${
                lib.concatStringsSep "; " (
                  map (
                    pair: "transfer6 ${pair.first.prefixes.ipv6} collides on owners ${pair.first.key} and ${pair.second.key}; regenerate the newer machine: clan vars generate <newer-machine> --generator ${pair.first.transfer6Generator} --regenerate"
                  )
                  transfer6CollisionPairs
                )
              }";
            }
            {
              # D77 (A6): tunnels join the adjacencies' name checks
              assertion =
                lib.length (lib.unique linkNames)
                == lib.length linkNames
                && lib.all (name: lib.stringLength name <= 15) linkNames;
              message = "routed-fabric/${instanceName}: adjacency or transit tunnel interface names collide or exceed 15 characters";
            }
            {
              assertion =
                lib.all (
                  link: link.mtu >= 1280 && link.mtu <= link.underlayMtu - 80
                )
                (adjacencies ++ transits);
              message = "routed-fabric/${instanceName}: derived WireGuard MTU violates the dual-stack underlay budget";
            }
            {
              # D77 (A1): a border needs a way in: an upstream session or
              # a transit tunnel
              assertion = border == null || (border.ownedPrefixes != [] && (border.upstreamPeers != [] || border.transit != {}));
              message = "routed-fabric/${instanceName}: border requires ownedPrefixes and at least one of upstreamPeers or transit";
            }
            {
              # D75 (A3): a default route split in halves is no better
              assertion = shortOwnedPrefixes == [];
              message = "routed-fabric/${instanceName}: border.ownedPrefixes must not be shorter than /8 (IPv4) or /16 (IPv6): ${lib.concatStringsSep ", " shortOwnedPrefixes}";
            }
            {
              # D75 (A4)
              assertion = ownedOverlaps == [];
              message = "routed-fabric/${instanceName}: border.ownedPrefixes overlap the fabric's own addresses or a cluster's pod or Service CIDRs: ${lib.concatStringsSep ", " ownedOverlaps}";
            }
            {
              # D75 (A5): F holds the pools only, so a pin outside its pool
              # would be a fabric address the guard does not know
              assertion = pinnedOutsidePool == [];
              message = "routed-fabric/${instanceName}: pinned loopbacks must lie in their pool: ${lib.concatStringsSep "; " pinnedOutsidePool}";
            }
            {
              # D75 (R-A9): the entry goes verbatim into frr.conf
              assertion = badAcceptedPrefixes == [];
              message = "routed-fabric/${instanceName}: border.upstreamPeers.*.acceptedPrefixes entries must be a prefix optionally followed by `ge N` and/or `le N`: ${lib.concatMapStringsSep ", " builtins.toJSON badAcceptedPrefixes}";
            }
            (let
              targetHost = config.clan.core.networking.targetHost or null;
              captures = underlayCaptures (
                if targetHost == null
                then null
                else ip.targetHostAddress targetHost
              );
            in {
              # DP-F9, DP-E3
              assertion = captures == [];
              message = "routed-fabric/${instanceName}: a prefix the fabric carries (a fabric origin, a LoadBalancer block, a pod or Service CIDR) must not hold a member's endpoint, the underlay network it is on, or this machine's deploy target: ${lib.concatStringsSep "; " captures}. It would win over the connected route and pull the tunnels or the deploy into the fabric";
            })
            {
              # D77 (fabric origin)
              assertion = badFabricOrigin == [] && fabricOriginOverlaps == [];
              message = "routed-fabric/${instanceName}: fabric_origin prefixes of '${machine.name}' must be CIDRs outside the fabric's own addresses, every cluster's pod and Service CIDRs and the other members' fabric origins: ${lib.concatStringsSep ", " (badFabricOrigin ++ fabricOriginOverlaps)}";
            }
            {
              # D77 (A2): the upstream end is another member, and a tunnel
              # has one owner
              assertion = badTransitKeys == [] && mutualTransits == [];
              message = "routed-fabric/${instanceName}: border.transit on '${machine.name}' must name other members of the instance, and no member may name this one back: ${
                lib.concatStringsSep ", " (
                  map (name: "${name} (not another member)") badTransitKeys
                  ++ map (name: "${name} (declares a tunnel to ${machine.name} too)") mutualTransits
                )
              }";
            }
            {
              assertion = lib.all (table: !(lib.elem table ip.reservedPolicyTables)) returnTables;
              message = "routed-fabric/${instanceName}: transit return tables must never use reserved kernel/Cilium tables {0,200,201,253,254,255,2004,2005}";
            }
            {
              # D77 (A6)
              assertion =
                lib.length (lib.unique returnTables)
                == lib.length returnTables
                && lib.all (table: !(lib.elem table netifPolicyTables)) returnTables;
              message = "routed-fabric/${instanceName}: transit return tables must be unique and must not collide with same-host netif routingPolicy tables (${lib.concatStringsSep ", " (map toString netifPolicyTables)}); set border.transit.<upstream>.table on one colliding tunnel or move the netif table";
            }
            {
              assertion =
                lib.all (priority: priority >= 0 && priority < 32766) returnRulePriorities
                && lib.length (lib.unique returnRulePriorities) == lib.length returnRulePriorities
                && lib.intersectLists returnRulePriorities netifRulePriorities == [];
              message = "routed-fabric/${instanceName}: transit return rule priorities must be below 32766 and unique across transit tunnels and same-host netif rules; set border.transit.<upstream>.priority on one colliding tunnel or move the netif rule";
            }
            {
              assertion = addressFamilyMismatches == [];
              message = "routed-fabric/${instanceName}: adjacency endpoints must share an address family when both are IP literals; mismatched ${
                lib.concatMapStringsSep ", " (adjacency: adjacency.key) addressFamilyMismatches
              }";
            }
            {
              # R4: IfState resolves a WireGuard endpoint name once, at
              # apply, drops the endpoint when DNS fails then, and never
              # resolves it again
              assertion = hostnameEndpoints == [];
              message = "routed-fabric/${instanceName}: adjacency endpoints must be IP literals; ${
                lib.concatMapStringsSep ", " (adjacency: adjacency.key) hostnameEndpoints
              } uses a hostname. IfState resolves a WireGuard endpoint name once, when it applies, drops the endpoint when DNS fails at that moment, and never resolves it again, so after a power cut or a DNS outage the adjacency stays down until someone reapplies. Give the side with a fixed address its IP literal; a side whose address changes (dynamic DNS) sets endpoint = null and dials out to the fixed side.";
            }
            {
              assertion = portOverrideConflicts == [];
              message = "routed-fabric/${instanceName}: both ends of an adjacency listen on one port; adjacencies.<remote>.port differs on the two ends of ${
                lib.concatMapStringsSep ", " (adjacency: adjacency.key) portOverrideConflicts
              }: set it on one end, or the same value on both";
            }
            {
              assertion = timerOverrideConflicts == [];
              message = "routed-fabric/${instanceName}: both sides of an adjacency must select the same timerProfile; conflicting ${
                lib.concatMapStringsSep ", " (adjacency: adjacency.key) timerOverrideConflicts
              }";
            }
          ];

        clan = {
          core.vars.generators =
            {
              ${ulaGenerator} = {
                share = true;
                files.ula48 = {
                  secret = false;
                  deploy = false;
                };
                runtimeInputs = [pkgs.python3];
                script = ''
                  python3 - <<'PY'
                  import os
                  import secrets
                  from pathlib import Path

                  out = Path(os.environ["out"])
                  ula = f"fd{secrets.randbits(40):010x}"
                  (out / "ula48").write_text(f"{ula[:4]}:{ula[4:8]}:{ula[8:12]}::/48\n")
                  PY
                '';
              };
              ${loopback4PoolGenerator} = {
                share = true;
                files.pool = {
                  secret = false;
                  deploy = false;
                };
                validation.pool = ownSettings.loopback4Pool;
                runtimeInputs = [pkgs.python3];
                script = ''
                  python3 - <<'PY'
                  import os
                  from pathlib import Path

                  out = Path(os.environ["out"])
                  (out / "pool").write_text("${ownSettings.loopback4Pool}\n")
                  PY
                '';
              };
              ${transfer4PoolGenerator} = {
                share = true;
                files.pool = {
                  secret = false;
                  deploy = false;
                };
                validation.pool = ownSettings.transfer4Pool;
                runtimeInputs = [pkgs.python3];
                script = ''
                  python3 - <<'PY'
                  import os
                  from pathlib import Path

                  out = Path(os.environ["out"])
                  (out / "pool").write_text("${ownSettings.transfer4Pool}\n")
                  PY
                '';
              };
              ${node4Generator} = {
                dependencies = [loopback4PoolGenerator];
                files.ipv4 = {
                  secret = false;
                  deploy = false;
                };
                runtimeInputs = [pkgs.python3];
                script = ''
                  python3 - <<'PY'
                  import ipaddress
                  import os
                  import secrets
                  from pathlib import Path

                  inputs = Path(os.environ["in"])
                  out = Path(os.environ["out"])
                  pool = ipaddress.IPv4Network((inputs / "${loopback4PoolGenerator}" / "pool").read_text().strip())
                  if pool.num_addresses < 4:
                      raise ValueError("loopback4Pool must contain at least four addresses")
                  ipv4 = pool.network_address + 1 + secrets.randbelow(pool.num_addresses - 2)
                  (out / "ipv4").write_text(f"{ipv4}\n")
                  PY
                '';
              };
              ${node6Generator} = {
                dependencies = [ulaGenerator];
                files.ipv6 = {
                  secret = false;
                  deploy = false;
                };
                runtimeInputs = [pkgs.python3];
                script = ''
                  python3 - <<'PY'
                  import ipaddress
                  import os
                  import secrets
                  from pathlib import Path

                  inputs = Path(os.environ["in"])
                  out = Path(os.environ["out"])
                  ula = ipaddress.IPv6Network((inputs / "${ulaGenerator}" / "ula48").read_text().strip())
                  loopback6 = ipaddress.IPv6Network((int(ula.network_address), 64))
                  ipv6 = loopback6.network_address + secrets.randbits(64)
                  (out / "ipv6").write_text(f"{ipv6}\n")
                  PY
                '';
              };
              ${asnGenerator} = {
                files.asn = {
                  secret = false;
                  deploy = false;
                };
                runtimeInputs = [pkgs.python3];
                script = ''
                  python3 - <<'PY'
                  import os
                  import secrets
                  from pathlib import Path

                  out = Path(os.environ["out"])
                  asn = 4200000000 + secrets.randbelow(4294967294 - 4200000000 + 1)
                  (out / "asn").write_text(f"{asn}\n")
                  PY
                '';
              };
            }
            // lib.listToAttrs (
              lib.concatMap (
                remoteName: [
                  {
                    name = adjacencyPortGeneratorName remoteName;
                    value = {
                      share = true;
                      files.port = {
                        secret = false;
                        deploy = false;
                      };
                      validation = {
                        portStart = toString ownSettings.portRange.start;
                        portEnd = toString ownSettings.portRange.end;
                      };
                      runtimeInputs = [pkgs.python3];
                      script = portScript;
                    };
                  }
                  {
                    name = adjacencyTransfer4GeneratorName remoteName;
                    value = {
                      share = true;
                      dependencies = [transfer4PoolGenerator];
                      files.transfer4 = {
                        secret = false;
                        deploy = false;
                      };
                      runtimeInputs = [pkgs.python3];
                      script = ''
                        python3 - <<'PY'
                        import ipaddress
                        import os
                        import secrets
                        from pathlib import Path

                        inputs = Path(os.environ["in"])
                        out = Path(os.environ["out"])
                        pool = ipaddress.IPv4Network((inputs / "${transfer4PoolGenerator}" / "pool").read_text().strip())
                        if pool.num_addresses < 4:
                            raise ValueError("transfer4Pool must contain at least two /31 prefixes")
                        transfer4 = ipaddress.IPv4Network((int(pool.network_address) + 2 * secrets.randbelow(pool.num_addresses // 2), 31))
                        (out / "transfer4").write_text(f"{transfer4.with_prefixlen}\n")
                        PY
                      '';
                    };
                  }
                  {
                    name = adjacencyTransfer6GeneratorName remoteName;
                    value = {
                      share = true;
                      dependencies = [ulaGenerator];
                      files.transfer6 = {
                        secret = false;
                        deploy = false;
                      };
                      runtimeInputs = [pkgs.python3];
                      script = ''
                        python3 - <<'PY'
                        import ipaddress
                        import os
                        import secrets
                        from pathlib import Path

                        inputs = Path(os.environ["in"])
                        out = Path(os.environ["out"])
                        ula = ipaddress.IPv6Network((inputs / "${ulaGenerator}" / "ula48").read_text().strip())
                        transfer6_pool = ipaddress.IPv6Network((int(ula.network_address) + (1 << 64), 64))
                        transfer6 = ipaddress.IPv6Network((int(transfer6_pool.network_address) + 2 * secrets.randbelow(1 << 63), 127))
                        (out / "transfer6").write_text(f"{transfer6.with_prefixlen}\n")
                        PY
                      '';
                    };
                  }
                  {
                    name = adjacencyKeyGeneratorName remoteName;
                    value = keyPairGenerator;
                  }
                  {
                    name = adjacencyPskGeneratorName remoteName;
                    value = pskGenerator;
                  }
                ]
              )
              peerNames
            )
            # D77: per tunnel, a shared public port, a key pair per end
            # and a preshared key
            // lib.listToAttrs (
              lib.concatMap (transit: [
                {
                  name = transit.portGenerator;
                  value = {
                    share = true;
                    files.port = {
                      secret = false;
                      deploy = false;
                    };
                    validation = {
                      portStart = toString ownSettings.portRange.start;
                      portEnd = toString ownSettings.portRange.end;
                    };
                    runtimeInputs = [pkgs.python3];
                    script = portScript;
                  };
                }
                {
                  name = transit.keyGenerator;
                  value = keyPairGenerator;
                }
                {
                  name = transit.pskGenerator;
                  value = pskGenerator;
                }
              ])
              transits
            );
          _networkFacts = {
            schemaVersion = 1;
            forwarding = lib.mkIf forwarding true;
            # O7: forwarding over the fabric's links (and a transit link)
            # is judged by the guard table `inet routed-fabric-<instance>`;
            # a CLAT host leaves these links to it
            forwardLinks = linkNames;
            node.name = machine.name;
            allocationPools."routed-fabric/${instanceName}" = allocationPools;
            fabric.${instanceName} = {
              topology = ownRole;
              inherit (ownSettings) access;
              inherit forwarding;
              asn = ownAsn;
              inherit (ownAddress) ipv4 ipv6;
              loopback = loopbackName;
              border = {
                enabled = border != null;
                ownedPrefixes =
                  if border != null
                  then border.ownedPrefixes
                  else [];
                upstreamPeers =
                  if border != null
                  then border.upstreamPeers
                  else [];
                ndpInterfaces =
                  if border != null
                  then border.ndpInterfaces
                  else [];
              };
              adjacencies = lib.listToAttrs (
                map (adjacency: {
                  name = adjacency.remoteName;
                  value = {
                    interface = adjacency.name;
                    remote = adjacency.remoteName;
                    inherit (adjacency) generator keyGenerator pskGenerator;
                    inherit (adjacency.local) ipv4 ipv6;
                    prefix4 = adjacency.prefixes.ipv4;
                    prefix6 = adjacency.prefixes.ipv6;
                    inherit
                      (adjacency)
                      port
                      mtu
                      endpoint
                      allowedIPs
                      destinations
                      sources
                      timerProfile
                      ;
                  };
                })
                adjacencies
              );
              transit = lib.listToAttrs (
                map (transit: {
                  name = transit.remoteName;
                  value = {
                    interface = transit.name;
                    remote = transit.remoteName;
                    owner = transit.isOwner;
                    generator = [transit.portGenerator];
                    inherit (transit) keyGenerator pskGenerator;
                    inherit (transit) port mtu endpoint allowedIPs owned;
                    table =
                      if transit.isOwner && transit.return
                      then transit.table
                      else null;
                    priority =
                      if transit.isOwner && transit.return
                      then transit.priority
                      else null;
                  };
                })
                transits
              );
            };
            graphs.fabric =
              map (adjacency: {
                from = machine.name;
                to = adjacency.remoteName;
                kind = "adjacency";
              })
              adjacencies
              ++ map (transit: {
                from = machine.name;
                to = transit.remoteName;
                kind = "transit";
              })
              transits;
          };
        };

        environment.systemPackages =
          [
            pkgs.frr
            pkgs.wireguard-tools
          ]
          ++ lib.optional (adjacencies != []) fabricDrain;
        # D75 (F20, H16): Linux answers ARP for any local address on any
        # link, so the fabric loopback would answer on the underlay.
        # With these a link answers only for its own addresses. netif's
        # baseline sets the same values (design-netif step 8, O6).
        boot.kernel.sysctl = {
          "net.ipv4.conf.all.arp_ignore" = lib.mkDefault 1;
          "net.ipv4.conf.all.arp_announce" = lib.mkDefault 2;
        };
        # The shared guards (lib/guards). The forward table (DP-H1): a
        # spine relays between fabric links; a leaf relays nothing between
        # them whatever its tables say (DP-F2). A declared inside link
        # and the fabric forward to each other on any member. The end
        # of a transit tunnel forwards between the tunnel and any link:
        # the guard table judges the sources and destinations. The guard
        # table is verified (DP-H3): while it is missing the machine is
        # locked down and nftables is reloaded.
        clanServices.guards = {
          enable = true;
          tables = lib.optional guard "inet routed-fabric-${instanceName}";
          forward = {
            groups =
              {
                fabric = interfaceNames;
                # links whose owner declared them inside the fabric (a
                # router's fabric zone, a translator's link): their hosts
                # cross the fabric through this member
                inside = declaredInside;
              }
              // lib.optionalAttrs (transitNames != []) {
                transit = transitNames;
                any = ["*"];
              };
            allow =
              lib.optional (ownRole == "spine") {
                from = "fabric";
                to = "fabric";
              }
              ++ [
                {
                  from = "inside";
                  to = "fabric";
                }
                {
                  from = "fabric";
                  to = "inside";
                }
              ]
              ++ lib.optionals (transitNames != []) [
                {
                  from = "any";
                  to = "transit";
                }
                {
                  from = "transit";
                  to = "any";
                }
              ];
          };
        };
        networking = {
          ifstate.settings = {
            interfaces = ifstateInterfaces;
            routing = {
              routes = ifstateRoutes;
              rules = ifstateRules;
            };
            sysctl_conf = lib.mkIf forwarding ''
              net.ipv4.ip_forward = 1
              net.ipv6.conf.all.forwarding = 1
            '';
          };
          nftables.enable = true;
          nftables.tables."routed-fabric-${instanceName}" = lib.mkIf guard {
            family = "inet";
            content = guardTable;
          };
          firewall = {
            allowedUDPPorts = lib.optionals ownSettings.firewall.openPort listenPorts;
            # D73 (I9): BGP and BFD of a link answer that link's peer
            # address only, sent to this end's address on the link. BFD
            # is single hop (port 3784, TTL 255). No `ttl-security` on
            # the session: on FRR 10.7.1 it turns the neighbor's BFD
            # session into a multihop one (port 4784, any TTL), probe
            # `probe-fabric-session`.
            extraInputRules =
              upstreamFirewallRules
              + hostServiceRules
              + lib.concatMapStrings (adjacency: ''
                iifname "${adjacency.name}" ip saddr ${adjacency.remote.ipv4} ip daddr ${adjacency.local.ipv4} tcp dport 179 accept
                iifname "${adjacency.name}" ip saddr ${adjacency.remote.ipv4} ip daddr ${adjacency.local.ipv4} udp dport 3784 ip ttl 255 accept
                iifname "${adjacency.name}" ip6 saddr ${adjacency.remote.ipv6} ip6 daddr ${adjacency.local.ipv6} tcp dport 179 accept
                iifname "${adjacency.name}" ip6 saddr ${adjacency.remote.ipv6} ip6 daddr ${adjacency.local.ipv6} udp dport 3784 ip6 hoplimit 255 accept
              '')
              adjacencies;
            # D77 (I11): the guard and the tunnel's WireGuard ACL judge a
            # transit tunnel's sources, not a reverse-path lookup: the
            # owner takes any source from it, and the replies leave by
            # a policy table the strict check does not model
            # DP-F11: a fabric link is judged by its source sets (the
            # guard and the WireGuard ACL), never by a reverse-path
            # lookup: with one best path a strict check drops the other
            # spine's traffic.
            extraReversePathFilterRules =
              lib.concatMapStrings (name: ''
                iifname "${name}" accept
              '')
              (interfaceNames ++ transitNames);
            # rendered only when another service filters forwarding (a
            # NAT64 gateway on a spine): transit between fabric links
            extraForwardRules = lib.optionalString (forwarding && interfaceNames != []) ''
              iifname ${quoted interfaceNames} oifname ${quoted interfaceNames} accept comment "routed-fabric transit"
            '';
          };
        };
        services.frr = {
          bgpd.enable = true;
          bfdd.enable = true;
          # specs/gateway.md §16.3 point 2: zebra leaves its routes in
          # the kernel when it stops and sweeps what nobody claimed
          # again 120 s after it is back
          zebra.extraOptions = [
            "-r"
            "-K120"
          ];
          config = frrConfig;
        };
        # D73 (I14): FRR does not start while the guard table is missing.
        # The check waits (80 s) instead of failing at once: the unit has
        # `Restart=always` with a start limit of 3 in 180 s, and three
        # quick failures would leave FRR down for good, also after the
        # guard is back. A waiting start is retried forever and starts
        # by itself as soon as the table loads. Not `requires`: a restart
        # of nftables.service must not restart FRR.
        systemd.services = {
          frr = {
            after = ["ifstate.service" "nftables.service"];
            # DP-F18: the nixpkgs unit allows three starts in three
            # minutes; a fourth restart in that time left FRR down until
            # `reset-failed` (probe K8). No start limit: FRR is always
            # retried.
            startLimitIntervalSec = lib.mkForce 0;
            serviceConfig.ExecStartPre = lib.mkIf guard (lib.mkBefore [
              (pkgs.writeShellScript "routed-fabric-${instanceName}-guard-present" ''
                for _ in $(${pkgs.coreutils}/bin/seq 1 40); do
                  ${pkgs.nftables}/bin/nft list table inet routed-fabric-${instanceName} >/dev/null 2>&1 && exit 0
                  ${pkgs.coreutils}/bin/sleep 2
                done
                echo "routed-fabric/${instanceName}: the guard table inet routed-fabric-${instanceName} is missing; FRR stays down" >&2
                exit 1
              '')
            ]);
          };

          # DP-F22: a planned restart or reboot moves traffic away first.
          # The unit starts after FRR and is part of it, so it stops
          # BEFORE FRR on a restart, a stop and a shutdown, and its stop
          # is the drain (`fabric-drain on`). A reload of FRR (a deploy)
          # does not touch it. FRR comes back clean: the drain lives in
          # the running configuration only. FRR wants it: a stop of FRR
          # stops it, and the next start of FRR must start it again, or
          # the restart after that one would not drain.
          fabric-drain = lib.mkIf (adjacencies != []) {
            description = "Move fabric traffic away before FRR stops (DP-F22)";
            wantedBy = ["multi-user.target" "frr.service"];
            after = ["frr.service"];
            partOf = ["frr.service"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${pkgs.coreutils}/bin/true";
              ExecStop = "${lib.getExe fabricDrain} on";
              TimeoutStopSec = 30;
            };
          };

          # DP-F18: a fabric link that goes down and up loses its IPv6
          # addresses, the link-local too, and its IPv6 session then
          # stays down for good (probe K5). This puts that ONE link's
          # addresses back when the link comes up; no other link and no
          # session is touched (probe W: all sessions back after 5.6 s).
          "routed-fabric-${instanceName}-relink" = lib.mkIf (adjacencies != []) {
            description = "Put a fabric link's addresses back when the link comes up (DP-F18)";
            wantedBy = ["multi-user.target"];
            after = ["ifstate.service"];
            path = [pkgs.iproute2 pkgs.coreutils];
            serviceConfig = {
              Restart = "always";
              RestartSec = 2;
            };
            unitConfig.StartLimitIntervalSec = 0;
            script = ''
              relink() {
                case "$1" in
                ${lib.concatMapStrings (adjacency: ''
                  ${adjacency.name})
                    ip -4 addr replace ${adjacency.local.ipv4}/31 dev ${adjacency.name} scope link
                    ip -6 addr replace ${adjacency.local.ipv6}/127 dev ${adjacency.name} nodad
                    ip -6 addr replace ${adjacency.linkLocal}/64 dev ${adjacency.name} nodad
                    echo "$1 came up: its addresses are back"
                    ;;
                '')
                adjacencies}
                esac
              }
              ip -o monitor link | while read -r _ name flags _; do
                case "$flags" in
                  *LOWER_UP*) relink "''${name%%:*}" || true ;;
                esac
              done
            '';
          };
        };
        services.ndppd = lib.mkIf (border != null && border.ndpInterfaces != []) {
          enable = true;
          proxies = lib.listToAttrs (
            map (interface: {
              name = interface;
              value.rules = lib.listToAttrs (
                map (prefix: {
                  name = prefix;
                  value.method = "static";
                }) (builtins.filter (lib.hasInfix ":") border.ownedPrefixes)
              );
            })
            border.ndpInterfaces
          );
        };
      };
    };
  };
in {
  _class = "clan.service";
  manifest = {
    name = "routed-fabric";
    description = "Routed spine/leaf WireGuard, eBGP/BFD, and Zebra fabric with orthogonal access and border policy";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = [
        "peer"
        "netif"
        "kube_cluster"
        "fabric_origin"
        "host_service"
      ];
      out = [
        "networking"
        "peer"
        "node_transport"
        "routed_fabric"
      ];
    };
  };

  roles.leaf = {
    description = "Non-transit fabric participant attached to one or more derived spines";
    interface = roleInterface;
    inherit perInstance;
  };
  roles.spine = {
    description = "Forwarding and readvertising fabric spine with next-hop-self";
    interface = roleInterface;
    inherit perInstance;
  };

  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = _: let
      memberships = lib.concatMap (
        instanceName: let
          instance = instances.${instanceName};
        in
          lib.optional (
            instance.roles ? leaf && instance.roles.leaf.machines ? ${machine.name}
          ) "${instanceName}:leaf"
          ++ lib.optional (
            instance.roles ? spine && instance.roles.spine.machines ? ${machine.name}
          ) "${instanceName}:spine"
      ) (builtins.attrNames instances);
    in {
      imports = [
        (import ../../lib/ifstate.nix {inherit ifstateOverlay;})
        ../../lib/frr-check.nix
        # the forward table and the guard verifier
        ../../lib/guards
      ];

      assertions = [
        {
          assertion = lib.length memberships <= 1;
          message = "routed-fabric: machine '${machine.name}' must hold exactly one topology role in at most one instance; got ${lib.concatStringsSep ", " memberships}";
        }
      ];
    };
  };
}
