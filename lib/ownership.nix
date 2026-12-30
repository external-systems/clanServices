# Ownership registry (specs/netif.md N6, N7, N11). Every kernel object
# on a machine has one owner: netif's renderer or one registry owner.
# Owners render into IfState `parameters.ignore` so a reapply never
# deletes or downs them. Presets switch on from the NixOS option that
# enables their daemon. Imported by the shared IfState base.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) types mkOption;
  cidr = import ./kube-cluster/cidr.nix {inherit lib;};
  cfg = config.clanServices.networking;
  ifstate = config.networking.ifstate.settings;

  owners = lib.filterAttrs (_: owner: owner.enable) cfg.owners;
  ownerList = lib.mapAttrsToList (name: owner: owner // {inherit name;}) owners;

  # IfState matches with Python re.match: anchored at the start only.
  # Owner regexes are POSIX ERE so the same test runs at eval time.
  regexMatches = regex: name: builtins.match "(${regex}).*" name != null;

  # --- claims rendered by netif and the other IfState writers ---
  declaredInterfaces = builtins.attrNames (ifstate.interfaces or {});
  declaredNetns = builtins.attrNames (ifstate.namespaces or {});
  declaredRoutes = ifstate.routing.routes or [];
  declaredRules = ifstate.routing.rules or [];
  declaredTables = lib.unique (
    lib.concatMap (object: lib.optional ((object.table or null) != null) object.table) (declaredRoutes ++ declaredRules)
  );
  declaredPriorities = lib.unique (
    lib.concatMap (rule: lib.optional ((rule.priority or null) != null) rule.priority) declaredRules
  );

  conflicts =
    lib.concatMap (
      owner:
        map (name: "interface '${name}' matches owner '${owner.name}'") (
          builtins.filter (name: lib.any (regex: regexMatches regex name) owner.interfaces) declaredInterfaces
        )
        ++ map (name: "netns '${name}' matches owner '${owner.name}'") (
          builtins.filter (name: lib.any (regex: regexMatches regex name) owner.netns) declaredNetns
        )
        ++ map (table: "table ${toString table} is owned by '${owner.name}'") (
          lib.intersectLists owner.tables declaredTables
        )
        ++ map (priority: "rule priority ${toString priority} is owned by '${owner.name}'") (
          lib.intersectLists owner.rulePriorities declaredPriorities
        )
    )
    ownerList;

  ownedAddresses = lib.concatMap (owner: owner.addresses) ownerList;
  ownedQdiscs = lib.unique (lib.concatMap (owner: owner.qdiscs) ownerList);
  ownedNeighbours = lib.unique (lib.concatMap (owner: owner.neighbours) ownerList);
  # IfState's default for links of which a reapply keeps a part
  keepOn = {
    links,
    clear_tc,
    clear_neighbours,
  }:
    lib.optional (links != []) {
      match = map (regex: {ifname = regex;}) links;
      clear_addresses = true;
      clear_altnames = true;
      clear_fdb = true;
      inherit clear_neighbours clear_tc;
      link = {
        state = "down";
        master = null;
      };
    };
  ifstateMode = config.clanServices.networking.mode.manager == "ifstate";
  nmOwners = lib.concatMap (owner: owner.interfaces) (builtins.filter (owner: owner.name != "iwd") ownerList);
  isPrefix' = regex: lib.hasPrefix "^" regex && builtins.match "[A-Za-z0-9_.-]+" (lib.removePrefix "^" regex) != null;
  nmUnmanaged = builtins.filter isPrefix' nmOwners;
  nmUnmanageable = builtins.filter (regex: !(isPrefix' regex)) nmOwners;

  # Invariant 4 (N5): iwd owns every Wi-Fi link, in every mode.
  wifiInterfaces = builtins.filter (regexMatches "^wl") declaredInterfaces;

  # A firewall rule for a link says that the link exists. One that nobody
  # declares or owns is another program's, and a reapply deletes it.
  unownedFirewallLinks = builtins.filter (
    name:
      name
      != "lo"
      && !(lib.elem name declaredInterfaces)
      && !(lib.any (owner: lib.any (regex: regexMatches regex name) owner.interfaces) ownerList)
  ) (builtins.attrNames config.networking.firewall.interfaces);

  # Daemons that create links, rules or namespaces IfState would remove,
  # with no preset yet (N6). Defining owners.<name> by hand accepts one.
  unownedDaemons = lib.filter (daemon: daemon.enabled && !(cfg.owners ? ${daemon.name})) [
    {
      name = "netbird";
      option = "services.netbird";
      enabled = (config.services.netbird.enable or false) || (config.services.netbird.clients or {}) != {};
    }
    {
      name = "cloudflare-warp";
      option = "services.cloudflare-warp.enable";
      enabled = config.services.cloudflare-warp.enable or false;
    }
    {
      name = "zerotierone";
      option = "services.zerotierone.enable";
      enabled = config.services.zerotierone.enable or false;
    }
    {
      name = "wireguard";
      option = "networking.wireguard.interfaces (scripted WireGuard; use routed-fabric)";
      enabled = (config.networking.wireguard.interfaces or {}) != {};
    }
    {
      name = "wg-quick";
      option = "networking.wg-quick.interfaces (scripted WireGuard; use routed-fabric)";
      enabled = (config.networking.wg-quick.interfaces or {}) != {};
    }
  ];

  # --- N11: Tailscale's CGNAT ranges against every declared range ---
  tailscaleRanges = [
    "100.64.0.0/10"
    "fd7a:115c:a1e0::/48"
  ];
  addressString = address:
    if builtins.isString address
    then address
    else address.address or null;
  isPrefix = value: builtins.isString value && builtins.match "[0-9a-fA-F:.]+/[0-9]+" value != null;
  notDefault = value: !(lib.hasSuffix "/0" value);
  facts = config.clan.networkFacts or {};
  clusterRanges = lib.concatMap (
    cluster:
      builtins.filter (value: value != null) [
        (cluster.podCIDRv4 or null)
        (cluster.podCIDRv6 or null)
        (cluster.serviceCIDRv4 or null)
        (cluster.serviceCIDRv6 or null)
      ]
  ) (builtins.attrValues (facts.clusters or {}));
  poolRanges = lib.concatMap (map (pool: pool.cidr)) (builtins.attrValues (facts.allocationPools or {}));
  declaredRanges =
    lib.concatMap (interface: map addressString (interface.addresses or [])) (builtins.attrValues (ifstate.interfaces or {}))
    ++ map (route: route.to or null) declaredRoutes
    ++ clusterRanges
    ++ poolRanges;
  cgnatOverlaps = lib.unique (
    lib.concatMap (
      range: lib.concatMap (tailnet: lib.optional (cidr.overlap range tailnet) "${range} overlaps ${tailnet}") tailscaleRanges
    ) (builtins.filter (value: isPrefix value && notDefault value) declaredRanges)
  );
  # --- N22: Docker's and Podman's default address pools ---
  dockerOn = config.virtualisation.docker.enable or false;
  podmanOn = config.virtualisation.podman.enable or false;
  dockerBip = config.virtualisation.docker.daemon.settings.bip or null;
  containerRanges =
    lib.optional dockerOn (
      if dockerBip != null
      then dockerBip
      else "172.17.0.0/16"
    )
    ++ map (pool: pool.base) (lib.optionals dockerOn (config.virtualisation.docker.daemon.settings.default-address-pools or []))
    ++ lib.optionals podmanOn (
      map (network: network.subnet) (
        config.virtualisation.podman.defaultNetwork.settings.subnets or [{subnet = "10.88.0.0/16";}]
      )
    );
  # specs/host-services.md §7.2, §7.3: on a machine of a cluster or a
  # fabric the runtimes' OWN next pools count too. Docker walks
  # 172.17.0.0/16 to 172.31.0.0/16 and then pieces of 192.168.0.0/16;
  # Podman takes 10.89.0.0/24 upward. Setting the pools ends the guess.
  protectedMachine = clusterRanges != [] || fabricMember;
  dockerPoolsSet = (config.virtualisation.docker.daemon.settings.default-address-pools or []) != [];
  podmanPoolsSet = (config.virtualisation.containers.containersConf.settings.network.default_subnet_pools or []) != [];
  runtimeWalk =
    lib.optionals (protectedMachine && dockerOn && !dockerPoolsSet) (
      map (second: "172.${toString second}.0.0/16") (lib.range 17 31) ++ ["192.168.0.0/16"]
    )
    ++ lib.optionals (protectedMachine && podmanOn && !podmanPoolsSet) ["10.89.0.0/16" "10.90.0.0/15" "10.92.0.0/14" "10.96.0.0/11" "10.128.0.0/9"];
  runtimeWalkOverlaps = lib.unique (
    lib.concatMap (
      range: lib.concatMap (pool: lib.optional (cidr.overlap range pool) "${range} overlaps ${pool}") runtimeWalk
    ) (builtins.filter (value: isPrefix value && notDefault value) declaredRanges)
  );
  # What no container network may sit on: checked again at run time,
  # for a network made by hand.
  protectedRanges = lib.unique (builtins.filter (value: isPrefix value && notDefault value) declaredRanges);
  networkCheck = pkgs.writers.writePython3 "clan-container-networks" {flakeIgnore = ["E501"];} ''
    import ipaddress
    import json
    import subprocess
    import sys

    with open(sys.argv[1], encoding="utf-8") as handle:
        protected = [ipaddress.ip_network(value, strict=False) for value in json.load(handle)]


    def run(command):
        try:
            return subprocess.run(command, shell=True, capture_output=True, text=True, timeout=30).stdout
        except (OSError, subprocess.TimeoutExpired):
            return ""


    networks = []
    for network in json.loads(run("command -v docker >/dev/null && docker network ls -q | xargs -r docker network inspect") or "[]"):
        for entry in (network.get("IPAM") or {}).get("Config") or []:
            if entry.get("Subnet"):
                networks.append(("docker", network.get("Name", "?"), entry["Subnet"]))
    for network in json.loads(run("command -v podman >/dev/null && podman network ls --format json") or "[]"):
        for entry in network.get("subnets") or []:
            if entry.get("subnet"):
                networks.append(("podman", network.get("name", "?"), entry["subnet"]))

    bad = []
    for runtime, name, subnet in networks:
        candidate = ipaddress.ip_network(subnet, strict=False)
        for range_ in protected:
            if candidate.version == range_.version and candidate.overlaps(range_):
                bad.append(f"{runtime} network {name} ({subnet}) overlaps {range_}")
    for line in bad:
        print(f"CONTAINER NETWORK OVERLAP: {line}", file=sys.stderr)
    sys.exit(1 if bad else 0)
  '';
  containerOverlaps = lib.unique (
    lib.concatMap (
      range: lib.concatMap (pool: lib.optional (cidr.overlap range pool) "${range} overlaps ${pool}") containerRanges
    ) (builtins.filter (value: isPrefix value && notDefault value) declaredRanges)
  );
  # Docker forwards IPv6 only when its daemon is configured for it.
  dockerIpv6 = dockerOn && (config.virtualisation.docker.daemon.settings.ipv6 or false);
  tailscaleFlags = (config.services.tailscale.extraUpFlags or []) ++ (config.services.tailscale.extraSetFlags or []);
  acceptsRoutes = lib.any (flag: flag == "--accept-routes" || flag == "--accept-routes=true") tailscaleFlags;
  fabricMember = (facts.fabric or {}) != {};

  owner = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether this owner's claims are rendered.";
      };
      interfaces = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["^tailscale"];
        description = "Interface-name regexes (POSIX ERE, matched from the start). Routes on these links are the owner's too.";
      };
      netns = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Named network namespace regexes.";
      };
      addresses = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["192.0.2.96/28"];
        description = "Address ranges (CIDR) whose addresses another program puts on links at run time, such as a floating IP moved by a failover controller. IfState leaves an address inside them alone on every link.";
      };
      qdiscs = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["^rf0$"];
        description = "Interface-name regexes (POSIX ERE, matched from the start) whose root qdisc and tc state the owner sets at run time, on links netif may declare. A reapply leaves their tc alone and still cleans the rest (N6).";
      };
      neighbours = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["^public$"];
        description = "Interface-name regexes (POSIX ERE, matched from the start) whose permanent neighbour entries the owner sets at run time, on links netif may declare. A reapply leaves them alone and still cleans the rest (D293).";
      };
      tables = mkOption {
        type = types.listOf types.ints.unsigned;
        default = [];
        description = "Routing tables: their routes and the rules that look them up.";
      };
      rulePriorities = mkOption {
        type = types.listOf types.ints.unsigned;
        default = [];
        description = "Policy-rule priorities.";
      };
      routes = mkOption {
        type = types.listOf (types.attrsOf types.anything);
        default = [];
        description = "Extra IfState route-ignore selectors.";
      };
      rules = mkOption {
        type = types.listOf (types.attrsOf types.anything);
        default = [];
        description = "Extra IfState rule-ignore selectors.";
      };
      sessionUnits = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["tailscaled.service"];
        description = "Units holding long-lived network sessions; they wait for network-online.target (N7).";
      };
    };
  };
in {
  key = "clanServices:lib/ownership.nix";

  imports = [
    ./kube-cluster/network-facts.nix
    ./modes.nix
  ];

  options.clanServices.networking.owners = mkOption {
    type = types.attrsOf owner;
    default = {};
    description = "Ownership registry (specs/netif.md N6): objects on this machine that belong to a daemon other than netif's renderer.";
  };

  config = {
    clanServices.networking.owners = {
      iwd = {
        enable = lib.mkDefault config.networking.wireless.iwd.enable;
        interfaces = ["^wl"];
      };
      tailscale = {
        enable = lib.mkDefault config.services.tailscale.enable;
        interfaces = ["^tailscale"];
        tables = [52];
        rulePriorities = [
          5210
          5230
          5250
          5270
        ];
        sessionUnits = ["tailscaled.service"];
      };
      cilium = {
        enable = lib.mkDefault ((config.services.k3s.enable or false) || (config.services.rke2.enable or false));
        interfaces = [
          "^cilium"
          "^lxc"
        ];
        # The CNI gives every pod a named network namespace. IfState
        # deletes named namespaces it does not know, and with them every
        # pod's network, on any reapply after the first pod started
        # (found by k3s-data-plane-netif).
        netns = ["^cni-"];
        tables = [200];
      };
      # Docker and rootful Podman (N22). Everything is named, so netif
      # does not depend on IfState's built-in list. Podman puts each
      # container in a named namespace, which IfState would delete.
      containers = {
        enable = lib.mkDefault (dockerOn || podmanOn);
        interfaces = [
          "^docker"
          "^br-"
          "^podman"
          "^veth"
        ];
        netns = ["^netns-"];
      };
      vm = {
        enable = lib.mkDefault ((config.virtualisation.libvirtd.enable or false) || (config.virtualisation.incus.enable or false));
        interfaces = [
          "^tap"
          "^vnet"
        ];
      };
    };

    assertions = [
      {
        assertion = conflicts == [];
        message = "clanServices: IfState declares objects the ownership registry gives to another owner (specs/netif.md N6): ${lib.concatStringsSep "; " conflicts}";
      }
      {
        assertion = ifstateMode || nmUnmanageable == [];
        message = "clanServices: mode '${config.clanServices.networking.mode.name}' uses NetworkManager, which takes interface-name globs, not regexes. These owner patterns are not a plain '^prefix': ${lib.concatStringsSep ", " nmUnmanageable}. Write them as '^prefix' (specs/netif.md N2, N6)";
      }
      {
        assertion = wifiInterfaces == [];
        message = "clanServices: Wi-Fi links belong to iwd, never IfState (specs/netif.md N5): ${lib.concatStringsSep ", " wifiInterfaces}";
      }
      {
        assertion = unownedDaemons == [];
        message = "clanServices: ${lib.concatMapStringsSep "; " (daemon: "${daemon.name} (${daemon.option})") unownedDaemons} has no ownership-registry preset; IfState would remove its objects. Declare clanServices.networking.owners.<name> for it (specs/netif.md N6)";
      }
      {
        assertion = !(ifstateMode && config.networking.ifstate.enable) || unownedFirewallLinks == [];
        message = "clanServices: networking.firewall.interfaces names links that IfState does not declare and nobody owns, so a reapply would remove them (specs/netif.md N6): ${lib.concatStringsSep ", " unownedFirewallLinks}. The module that creates such a link declares clanServices.networking.owners.<name>.interfaces";
      }
      {
        assertion = !(owners ? containers) || containerOverlaps == [];
        message = "clanServices: a declared range overlaps a container address pool (specs/netif.md N22): ${lib.concatStringsSep "; " containerOverlaps}. Move the pool ('virtualisation.docker.daemon.settings.bip', 'virtualisation.podman.defaultNetwork.settings.subnets') or the declared range";
      }
      {
        assertion = !(owners ? containers) || runtimeWalkOverlaps == [];
        message = "clanServices: on this machine of a cluster or a fabric a declared range lies where the container runtime takes its next networks from (specs/host-services.md §7.2): ${lib.concatStringsSep "; " (lib.take 4 runtimeWalkOverlaps)}. Set the runtime's pools outside every declared range: 'virtualisation.docker.daemon.settings.default-address-pools', 'virtualisation.containers.containersConf.settings.network.default_subnet_pools'";
      }
      {
        assertion = !(owners ? tailscale) || cgnatOverlaps == [];
        message = "clanServices: Tailscale's ranges overlap declared ranges (specs/netif.md N11): ${lib.concatStringsSep "; " cgnatOverlaps}";
      }
    ];

    # Docker turns IPv6 forwarding on when its daemon does IPv6; RA
    # handling depends on it (accept_ra 2 on a forwarding machine).
    clan._networkFacts.forwarding = lib.mkIf dockerIpv6 true;

    warnings = lib.optional (owners ? tailscale && acceptsRoutes && fabricMember) "clanServices: this fabric member accepts Tailscale subnet routes; Tailscale's rule 5270 sits before main, so an accepted route wins over a fabric route for the same prefix (specs/netif.md N11)";

    # iwd's settings follow the mode (N5, N18). In an IfState mode iwd
    # runs on its own: it configures the link, sends DNS to
    # systemd-resolved, and puts its default routes behind every wired
    # link (netif's at 100, a hot-plugged one at 200). In a
    # NetworkManager mode it is NetworkManager's Wi-Fi backend and must
    # leave addresses and routes to it.
    networking.wireless.iwd.settings = lib.mkIf config.networking.wireless.iwd.enable (
      if ifstateMode
      then {
        General.EnableNetworkConfiguration = true;
        Network = {
          NameResolvingService = "systemd";
          RoutePriorityOffset = 300;
        };
      }
      else {General.EnableNetworkConfiguration = false;}
    );

    # In a NetworkManager mode the same owners are marked unmanaged (N2).
    # iwd is the exception: NetworkManager drives it as its Wi-Fi backend.
    networking.networkmanager.unmanaged = lib.mkIf (!ifstateMode) (
      map (regex: "interface-name:${lib.removePrefix "^" regex}*") nmUnmanaged
    );

    # A qdisc or neighbour claim (N6, D293): IfState's built-in default
    # clears the tc state and the permanent neighbours of every link,
    # declared ones included, on each reapply. These links get the same
    # default with that part kept: Cilium's bandwidth manager puts fq on its
    # devices (full run of 2026-12-05), and FRR enters the next hop of an
    # IPv4 route over an IPv6 address as a neighbour. The first matching
    # default wins; the built-in one stays last for every other link.
    networking.ifstate.settings.parameters.defaults = lib.mkIf (ownedQdiscs ++ ownedNeighbours != []) (lib.concatMap keepOn [
      {
        links = lib.intersectLists ownedQdiscs ownedNeighbours;
        clear_tc = false;
        clear_neighbours = false;
      }
      {
        links = lib.subtractLists ownedNeighbours ownedQdiscs;
        clear_tc = false;
        clear_neighbours = true;
      }
      {
        links = lib.subtractLists ownedQdiscs ownedNeighbours;
        clear_tc = true;
        clear_neighbours = false;
      }
    ]);

    networking.ifstate.settings.parameters.ignore = {
      ifname = lib.concatMap (owner: owner.interfaces) ownerList;
      netns = lib.concatMap (owner: owner.netns) ownerList;
      ipaddr = lib.mkIf (ownedAddresses != []) ownedAddresses;
      routes =
        lib.concatMap (
          owner:
            map (regex: {dev = regex;}) owner.interfaces
            ++ map (table: {inherit table;}) owner.tables
            ++ owner.routes
        )
        ownerList;
      rules =
        lib.concatMap (
          owner:
            map (table: {inherit table;}) owner.tables
            ++ map (priority: {inherit priority;}) owner.rulePriorities
            ++ owner.rules
        )
        ownerList;
    };

    # specs/host-services.md §7.2: a container network made by hand is
    # invisible to evaluation. This unit fails, loudly, when one sits on
    # a range of the cluster, the fabric or a declared link.
    systemd.timers.clan-container-networks = lib.mkIf (protectedMachine && (dockerOn || podmanOn)) {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitInactiveSec = "5min";
      };
    };

    systemd.services = lib.mkMerge (
      [
        (lib.mkIf (protectedMachine && (dockerOn || podmanOn)) {
          clan-container-networks = {
            description = "No container network on a range of the cluster or the fabric";
            path = lib.optional dockerOn config.virtualisation.docker.package ++ lib.optional podmanOn config.virtualisation.podman.package ++ [pkgs.findutils];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${networkCheck} ${pkgs.writeText "clan-protected-ranges.json" (builtins.toJSON protectedRanges)}";
            };
          };
        })
        # Only where IfState runs: the cluster services import this
        # registry on their own, with or without the shared base.
        (lib.mkIf (ifstateMode && config.networking.ifstate.enable) {
          # N7: an IfState mode is online once IfState has converged.
          ifstate = {
            before = ["network-online.target"];
            wantedBy = ["network-online.target"];
          };
        })
      ]
      ++ map (
        unit: {
          ${lib.removeSuffix ".service" unit} = {
            after = ["network-online.target"];
            wants = ["network-online.target"];
          };
        }
      ) (lib.concatMap (owner: owner.sessionUnits) ownerList)
    );
  };
}
