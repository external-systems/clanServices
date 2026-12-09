# The edge of a LAN (specs/gateway.md G8, G11, G12, G14, G15, G20, G22):
# zones with default deny between them, NAT44 to one WAN, DHCPv4 per
# zone (kea), router advertisements (corerad) from the delegated prefix,
# one resolver address per zone (CoreDNS), and the prefix hook that
# follows a change of the delegated prefix.
#
# Set by services/router. Every link, address and the delegation itself
# are netif's (invariant 1): the service resolves zone names into links
# and addresses and sets this module. One router per machine: the units,
# tables and runtime files have fixed names.
#
# Ownership by link (specs/gateway.md G25): the router's table judges a
# packet only when it enters or leaves through a router link (the WAN
# or a zone's link). Every other link of the machine (a fabric's
# WireGuard links, Cilium's links, a VPN) is "unzoned": the machine's
# own firewall (the NixOS one, which other services fill) judges it, so
# a router can also be a Kubernetes node. The NixOS firewall stays on;
# on a router link a packet must pass both.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.clanServices.gateway.router;
  c = import ../kube-cluster/cidr.nix {inherit lib;};
  quoted = (import ../nft.nix {inherit lib;}).nameSet;
  lanZones = lib.filterAttrs (_: zone: zone.interfaces != []) cfg.zones;
  lanLinks = lib.concatMap (zone: zone.interfaces) (builtins.attrValues lanZones);
  zonesOf = names: lib.concatMap (name: cfg.zones.${name}.interfaces) names;
  wan = quoted [cfg.wan];
  lans = quoted lanLinks;
  # the links the router judges
  mine = quoted ([cfg.wan] ++ lanLinks);
  ports = list: "{ ${lib.concatMapStringsSep ", " toString list} }";
  # What the machine opens to everyone (other services' declarations):
  # a zone with `hostPorts` may reach it; the WAN never does.
  fw = config.networking.firewall;
  ranges = map (range: "${toString range.from}-${toString range.to}");
  hostTcp = map toString fw.allowedTCPPorts ++ ranges fw.allowedTCPPortRanges;
  hostUdp = map toString fw.allowedUDPPorts ++ ranges fw.allowedUDPPortRanges;
  hostPortLinks = lib.concatMap (zone: zone.interfaces) (lib.filter (zone: zone.hostPorts) (builtins.attrValues lanZones));
  hostPortRules = lib.optionalString (hostPortLinks != []) (
    lib.optionalString (hostTcp != []) ''
      iifname ${quoted hostPortLinks} tcp dport { ${lib.concatStringsSep ", " hostTcp} } accept comment "host ports"
    ''
    + lib.optionalString (hostUdp != []) ''
      iifname ${quoted hostPortLinks} udp dport { ${lib.concatStringsSep ", " hostUdp} } accept comment "host ports"
    ''
  );
  # What the router itself offers on each of its links: the one value
  # both firewalls render from (specs/gateway.md G29 a). A
  # port here is accepted by the router's table and opened in the NixOS
  # firewall on that link; a packet must pass both (G25).
  zoneOf = link: lib.findFirst (zone: lib.elem link zone.interfaces) null (builtins.attrValues lanZones);
  # DP-G7: a zone's `ssh` opens the ports sshd really listens on, not 22
  sshPorts = lib.optionals config.services.openssh.enable config.services.openssh.ports;
  # the deploy links that do not offer every sshd port
  lockedOut = lib.filter (link: !(lib.all (port: lib.elem port (offered.${link}.tcp or [])) sshPorts)) cfg.deployLinks;
  # DP-S2: a host of a zone sends only with a source that is routed
  # back to its zone's link. The kernel's routes are the truth: the
  # zone's static prefixes, its delegated /64, a routed subnet behind
  # it. A forged pod, fabric or other-zone address has its route
  # elsewhere. Exempt: the unspecified address (a DHCPv4 discover,
  # duplicate address detection). In prerouting raw, ahead of the
  # connection tracking; the delegated prefix's own egress check (the
  # hook's netdev table, G22) runs before it and answers with an error.
  zoneSourceRules = lib.optionalString (lanLinks != []) ''
    iifname ${lans} ip saddr 0.0.0.0 udp sport 68 udp dport 67 accept
    iifname ${lans} ip6 saddr :: accept
    iifname ${lans} fib saddr . iif oif missing counter drop comment "zone spoofed source"
  '';
  offered =
    lib.genAttrs lanLinks (link: let
      zone = zoneOf link;
      dns = zone.dns.ipv4 != null || zone.dns.ipv6 != null;
    in {
      tcp = lib.optional dns 53 ++ lib.optionals zone.ssh sshPorts;
      udp = lib.optional dns 53 ++ lib.optional (zone.dhcp4 != null) 67;
    })
    // {
      ${cfg.wan} = {inherit (cfg.wanPorts) tcp udp;};
    };
  # DNS on a zone link is offered on the zone's own address only
  # (`dnsRules`); every other port by link.
  offeredRules = lib.concatStrings (lib.mapAttrsToList (link: offer: let
    rule = proto: list: let
      plain = lib.filter (port: link == cfg.wan || port != 53) list;
    in
      lib.optionalString (plain != []) ''
        iifname "${link}" ${proto} dport ${ports plain} accept comment "offered on ${link}"
      '';
  in
    rule "tcp" offer.tcp + rule "udp" offer.udp)
  offered);
  # Flows between a fabric zone and the unzoned side (specs/gateway.md
  # G25, G32; `router-kube`). A zone with `fabric = true` exchanges
  # flows with the unzoned links in both directions; every other zone
  # reaches only the WAN and the zones it names.
  # - The accept for packets from the zone is stateless and ahead of the
  #   connection tracking rules: Cilium sends a local pod's own packets
  #   straight out of the zone's link, past netfilter, so for a flow a
  #   pod opened conntrack sees the answers only and calls them invalid.
  # - Towards the machine's own pods (Cilium's links) the zone's host
  #   keeps its address: Cilium sees `world`, and its clusterwide policy
  #   lets it reach only pods labelled `clan.lol/outside=allow` (SPEC.md
  #   H21). The answer leaves past netfilter, as above.
  # - Towards every other unzoned link (a fabric's WireGuard links: pods
  #   and members on other machines) the host keeps its address too:
  #   the router service publishes the fabric zones' networks as this
  #   member's fabric origin (SPEC.md D77), routed-fabric carries them
  #   as this machine's own sources and routes them back here. A pod on
  #   another node sees `world` as well (H21). Nothing is translated.
  fabricZones = builtins.attrNames (lib.filterAttrs (_: zone: zone.fabric) lanZones);
  fabricLinks = quoted (zonesOf fabricZones);
  fabricNames = lib.concatStringsSep ", " fabricZones;
  fabricIn = lib.optionalString (fabricZones != []) ''
    iifname ${fabricLinks} oifname != ${mine} accept comment "fabric zone to unzoned: ${fabricNames}"
  '';
  unzonedRules =
    ''
      iifname != ${mine} oifname ${wan} accept comment "unzoned: internet"
    ''
    + lib.optionalString (fabricZones != []) ''
      iifname != ${mine} oifname ${fabricLinks} accept comment "unzoned to fabric zone: ${fabricNames}"
    '';
  # zones with a delegated /64: the hook advertises them
  advertised = lib.filterAttrs (_: zone: zone.subnet != null) lanZones;
  # The hook also runs for the service /64 alone (G-A8): it routes and
  # opens the service prefix even when no zone takes a delegated /64.
  hookWanted = advertised != {} || cfg.servicePrefix.subnet != null;

  # specs/gateway.md §5.2: a packet from the WAN never has a source
  # that is the router's own (a zone's static prefixes, the stable
  # service /64; the delegated prefix is the hook's), a loopback or a
  # multicast address. The machine-wide reverse path filter is off (the
  # hook's tables answer a wrong LAN source with an error), so this is
  # the WAN's own check.
  ownPrefixes = family:
    lib.sort builtins.lessThan (lib.filter (prefix: lib.hasInfix ":" prefix == (family == "ipv6")) (
      lib.concatMap (zone: zone.prefixes) (builtins.attrValues lanZones)
      ++ lib.optional (cfg.servicePrefix.stable != null) cfg.servicePrefix.stable
    ));
  spoofed = {
    ipv4 = ["127.0.0.0/8" "224.0.0.0/4" "240.0.0.0/4"] ++ ownPrefixes "ipv4";
    ipv6 = ["::1" "ff00::/8"] ++ ownPrefixes "ipv6";
  };

  # DP-G8: the zones' static IPv6 prefixes, each with its link
  zoneTable = 250;
  zonePrefixes6 = lib.concatMap (zone:
    map (prefix: {
      inherit prefix;
      link = builtins.head zone.interfaces;
    }) (lib.filter (lib.hasInfix ":") zone.prefixes)) (builtins.attrValues lanZones);

  # G44: the zones' static global IPv6 prefixes. They are the router's
  # own (the WAN spoof drop above), and their hosts reach the WAN with
  # them: the hook's egress checks allow them beside the delegation.
  staticGlobal = lib.filter (prefix: let
    inside = builtins.tryEval (c.contains "2000::/3" prefix);
  in
    inside.success && inside.value) (lib.concatMap (zone: lib.filter (lib.hasInfix ":") zone.prefixes) (builtins.attrValues lanZones));
  # G44, DP-K7: on a router that is a kube node, the node's own IPv6 pod
  # CIDRs (the kube services' network facts). The hook keeps them off
  # the delegated /64 of every zone without `fabric = true`.
  # DP-K7 (G44): the priority of the hook's prohibit rules; IfState
  # leaves it alone (the ownership registry below)
  prefixRulePriority = 80;
  podCIDRs = lib.unique (lib.filter (cidr: cidr != null) (lib.mapAttrsToList (_: cluster: cluster.podCIDRv6) (config.clan.networkFacts.clusters or {})));

  # G18: where CoreDNS and CoreRAD serve their metrics
  metricsAt = port:
    if lib.hasInfix ":" cfg.metricsAddress
    then "[${cfg.metricsAddress}]:${toString port}"
    else "${cfg.metricsAddress}:${toString port}";

  # G13: a zone's DHCPv4 subnet id comes from its name, so a new zone
  # renumbers no other zone's leases
  subnetId = name: lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" name)) + 1;

  hookConfig = pkgs.writeText "router-prefix.json" (builtins.toJSON {
    pd = "/run/netif/pd/${cfg.wan}";
    zones = lib.listToAttrs (lib.concatMap (zone:
      map (link: {
        name = link;
        value = {
          inherit (zone) subnet fabric;
          dns = zone.dns.ipv6;
        };
      })
      zone.interfaces) (builtins.attrValues advertised));
    service = {
      inherit (cfg.servicePrefix) subnet stable;
    };
    inherit lans;
    inherit wan;
    inherit (cfg) domain pref64;
    # a delegation never overlaps what the router holds statically (G30)
    own = ownPrefixes "ipv6";
    # G44: the zones' static global prefixes reach the WAN beside the
    # delegation
    static = staticGlobal;
    # G44, DP-K7: the node's own pods, when the router is a kube node
    pods = podCIDRs;
    # G18: CoreRAD's metrics listener
    metrics = metricsAt 9430;
  });
  hook = pkgs.writers.writePython3 "router-prefix" {flakeIgnore = ["E501"];} (builtins.readFile ./router-prefix.py);

  expose =
    lib.concatMapStrings (entry: ''
      ip6 daddr ${entry.address} meta l4proto ${entry.protocol} th dport { ${lib.concatMapStringsSep ", " toString entry.ports} } accept comment "service pinhole"
    '')
    cfg.servicePrefix.expose;

  zoneRules = lib.concatStrings (lib.mapAttrsToList (name: zone: let
    links = quoted zone.interfaces;
  in
    lib.optionalString zone.internet ''
      iifname ${links} oifname ${wan} accept comment "zone ${name}: internet"
    ''
    + lib.optionalString (zone.allowTo != []) ''
      iifname ${links} oifname ${quoted (zonesOf zone.allowTo)} accept comment "zone ${name}: ${lib.concatStringsSep ", " zone.allowTo}"
    '')
  lanZones);

  dnsRules = lib.concatStrings (lib.mapAttrsToList (name: zone: let
    links = quoted zone.interfaces;
  in
    lib.optionalString (zone.dns.ipv4 != null) ''
      iifname ${links} ip daddr ${zone.dns.ipv4} meta l4proto { tcp, udp } th dport 53 accept comment "DNS, zone ${name}"
    ''
    + lib.optionalString (zone.dns.ipv6 != null) ''
      iifname ${links} ip6 daddr ${zone.dns.ipv6} meta l4proto { tcp, udp } th dport 53 accept comment "DNS, zone ${name}"
    '')
  lanZones);

  dhcpZones = lib.filterAttrs (_: zone: zone.dhcp4 != null) lanZones;
  outsideStable = map (entry: entry.address) (lib.filter (entry: let
    inside = builtins.tryEval (c.contains cfg.servicePrefix.stable "${entry.address}/128");
  in
    cfg.servicePrefix.stable == null || !(inside.success && inside.value))
  cfg.servicePrefix.expose);
  # G10: no address, no resolver
  binds = lib.concatMap (zone: lib.filter (address: address != null) [zone.dns.ipv4 zone.dns.ipv6]) (builtins.attrValues lanZones);
  corefile = lib.concatStringsSep "\n" (
    [
      ". {"
      "  bind ${lib.concatStringsSep " " binds}"
    ]
    ++ lib.optionals (cfg.dns.records != {}) (
      ["  hosts {"]
      ++ lib.mapAttrsToList (name: address: "    ${address} ${name}") cfg.dns.records
      ++ [
        "    fallthrough"
        "  }"
      ]
    )
    ++ lib.optionals (cfg.dns.blocklist != null) [
      "  hosts ${cfg.dns.blocklist} {"
      "    fallthrough"
      "  }"
    ]
    ++ [
      "  forward . ${lib.concatStringsSep " " cfg.dns.upstream}${lib.optionalString (cfg.dns.forwardOptions != []) " {"}"
    ]
    ++ map (line: "    ${line}") cfg.dns.forwardOptions
    ++ lib.optional (cfg.dns.forwardOptions != []) "  }"
    ++ [
      "  prometheus ${metricsAt 9153}"
      "  cache 30"
      "  errors"
      "}"
      ""
    ]
  );
in {
  options.clanServices.gateway.router = {
    enable = lib.mkEnableOption "the router of specs/gateway.md G8";
    wan = mkOption {
      type = types.str;
      description = "The WAN link (the netif link of the `wan` zone) that carries the delegation.";
    };
    zones = mkOption {
      description = "LAN zones, resolved to links and addresses.";
      type = types.attrsOf (types.submodule {
        options = {
          interfaces = mkOption {type = types.listOf types.str;};
          internet = mkOption {type = types.bool;};
          allowTo = mkOption {type = types.listOf types.str;};
          subnet = mkOption {
            type = types.nullOr types.int;
            description = "The subnet id of the delegated prefix on this zone (netif N16), null for none.";
          };
          dns = {
            ipv4 = mkOption {type = types.nullOr types.str;};
            ipv6 = mkOption {type = types.nullOr types.str;};
          };
          dhcp4 = mkOption {
            type = types.nullOr (types.submodule {
              options = {
                subnet = mkOption {type = types.str;};
                router = mkOption {type = types.str;};
                pool = mkOption {type = types.str;};
              };
            });
          };
          ssh = mkOption {type = types.bool;};
          prefixes = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "The networks of the zone link's static addresses, IPv4 and IPv6. The WAN never brings a source inside them.";
          };
          hostPorts = mkOption {
            type = types.bool;
            default = false;
            description = "The zone may reach the ports the machine opens to everyone (`networking.firewall.allowedTCPPorts` and the like): what other services on the machine declared.";
          };
          fabric = mkOption {
            type = types.bool;
            default = false;
            description = "The zone exchanges flows with the unzoned links (a fabric's, a cluster's pods), in both directions, and its links are declared inside the fabric (`clan.networkFacts.fabricInside`, SPEC.md D73, G32).";
          };
        };
      });
    };
    offered = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          tcp = mkOption {type = types.listOf types.port;};
          udp = mkOption {type = types.listOf types.port;};
        };
      });
      readOnly = true;
      internal = true;
      default = offered;
      description = "The ports the router itself offers per link: the one value its table and the NixOS firewall render from (G29).";
    };
    metricsAddress = mkOption {
      type = types.str;
      default = "::1";
      description = "The address CoreDNS (port 9153) and CoreRAD (port 9430) serve their metrics on (G18). The monitoring service's target role sets the fabric loopback; never a zone or the WAN address.";
    };
    files = mkOption {
      type = types.attrsOf types.package;
      internal = true;
      readOnly = true;
      default = {hook = hookConfig;};
      description = "The rendered files of the router (the prefix hook's settings), for the eval tests.";
    };
    deployLinks = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "The router links the machine is deployed over (the service resolves them from the deploy address or `deployZone`). Each must offer every sshd port, or the build fails (DP-G7).";
    };
    wanDhcp6 = mkOption {
      type = types.bool;
      default = false;
      description = "The WAN link gets its address by DHCPv6: it then takes no prefix from a router advertisement (DP-G8).";
    };
    wanRa = mkOption {
      type = types.bool;
      default = false;
      description = "The WAN link accepts router advertisements: the zones' static IPv6 prefixes are then looked up ahead of `main` (DP-G8).";
    };
    wanPorts = {
      tcp = mkOption {
        type = types.listOf types.port;
        default = [];
        description = "TCP ports of the router itself that the WAN may reach. Empty: none (invariant 3).";
      };
      udp = mkOption {
        type = types.listOf types.port;
        default = [];
        description = "UDP ports of the router itself that the WAN may reach.";
      };
    };
    domain = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The DNS search domain advertised (DNSSL).";
    };
    pref64 = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A NAT64 prefix advertised (PREF64). Part of IPv6-mostly (G9, frozen): off by default.";
    };
    dns = {
      upstream = mkOption {type = types.listOf types.str;};
      forwardOptions = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Lines of the `forward` block, such as `tls_servername`.";
      };
      blocklist = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "A hosts file of blocked names (G14).";
      };
      records = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Static records: name to address.";
      };
    };
    servicePrefix = {
      subnet = mkOption {
        type = types.nullOr types.int;
        default = null;
      };
      stable = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      expose = mkOption {
        type = types.listOf (types.submodule {
          options = {
            address = mkOption {type = types.str;};
            protocol = mkOption {type = types.enum ["tcp" "udp"];};
            ports = mkOption {type = types.listOf types.port;};
          };
        });
        default = [];
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      lib.mapAttrsToList (name: zone: {
        assertion = lib.all (other: cfg.zones ? ${other}) zone.allowTo;
        message = "router: zone '${name}' may reach unknown zones (allowTo = ${toString zone.allowTo})";
      })
      cfg.zones
      ++ [
        {
          # G25: on a router link a packet must pass both firewalls; a
          # disabled NixOS firewall would also void every other
          # service's rules on the machine
          assertion = config.networking.firewall.enable;
          message = "router: networking.firewall.enable must stay true: the router's table judges its own links only, the NixOS firewall judges the rest of the machine (specs/gateway.md G25)";
        }
        {
          # DP-G7: a router cannot lock out its own deploy path
          assertion = lockedOut == [];
          message = "router: the machine is deployed over ${lib.concatStringsSep ", " lockedOut} and the router does not offer sshd there (port ${lib.concatMapStringsSep ", " toString sshPorts}): the next deploy would time out. Set `ssh = true` on that zone, or name the port in `wanPorts.tcp` when deploys arrive over the WAN (specs/gateway.md, DP-G7)";
        }
        {
          assertion = (cfg.servicePrefix.subnet == null) == (cfg.servicePrefix.stable == null);
          message = "router: servicePrefix needs both 'subnet' and 'stable', or neither (specs/gateway.md G20)";
        }
        {
          # specs/gateway.md §5.2: a pinhole is into the stable /64
          assertion = outsideStable == [];
          message = "router: servicePrefix.expose address(es) ${toString outsideStable} are not inside servicePrefix.stable (${toString cfg.servicePrefix.stable}); the WAN reaches the service /64 only (specs/gateway.md G20)";
        }
        {
          assertion = lib.length (lib.unique (map subnetId (builtins.attrNames dhcpZones))) == lib.length (builtins.attrNames dhcpZones);
          message = "router: two zones' names give the same DHCPv4 subnet id; rename one (specs/gateway.md §5.4)";
        }
      ];

    clan._networkFacts = {
      forwarding = true;
      # D73 (specs/gateway.md H3): a zone reaches a fabric's addresses
      # through this machine only when the owner says so; routed-fabric's
      # guard reads the fact
      fabricInside = zonesOf fabricZones;
      # O7: the router's own table judges forwarding on its links (a
      # router that is also a CLAT host)
      forwardLinks = lanLinks ++ [cfg.wan];
    };
    # The shared guards (lib/guards). The forward table (DP-H1): the
    # router forwards between its zones and its WAN, and between a
    # `fabric = true` zone and the links that are not the router's (a
    # fabric's, a cluster's pods); `inet router` judges each flow. The
    # router's table is verified (DP-H3).
    clanServices.guards = {
      enable = true;
      tables = ["inet router"];
      forward = {
        groups =
          {
            zones = lanLinks;
            wan = [cfg.wan];
          }
          // lib.optionalAttrs (fabricZones != []) {
            fabricZones = zonesOf fabricZones;
            any = ["*"];
          };
        allow =
          [
            {
              from = "zones";
              to = "zones";
            }
            {
              from = "zones";
              to = "wan";
            }
            {
              from = "wan";
              to = "zones";
            }
          ]
          ++ lib.optionals (fabricZones != []) [
            {
              from = "fabricZones";
              to = "any";
            }
            {
              from = "any";
              to = "fabricZones";
            }
          ];
      };
    };
    # DP-S2 on a router that is a kube node: a fabric zone's link is a
    # Cilium device there (DP-K23), and the source filter ahead of Cilium
    # denies every inside source on it. The zone's own networks are an
    # inside source (its fabric origin, D77): at home on their own link.
    clanServices.guards.sourceFilter.allow = lib.listToAttrs (lib.concatMap (name:
      map (link: {
        name = link;
        value = cfg.zones.${name}.prefixes;
      })
      cfg.zones.${name}.interfaces)
    fabricZones);
    boot.kernel.sysctl = {
      "net.ipv4.conf.all.forwarding" = 1;
      "net.ipv6.conf.all.forwarding" = 1;
      # CoreDNS binds each zone's address before DAD has finished
      "net.ipv6.ip_nonlocal_bind" = 1;
    };
    # DP-G8: a forged router advertisement on the WAN must not move a
    # zone's addresses to the WAN. A WAN with a DHCPv6 address needs no
    # prefix from an advertisement: it takes none, and makes no address
    # from one. Every WAN that listens to advertisements: the zones'
    # static IPv6 prefixes are looked up in a table of their own ahead
    # of `main`, so a more specific on-link prefix on the WAN changes no
    # zone route. (A delegated /64 exists only on a DHCPv6 WAN.)
    networking.ifstate.settings = {
      interfaces.${cfg.wan}.sysctl.ipv6 = lib.mkIf cfg.wanDhcp6 {
        accept_ra_pinfo = lib.mkForce 0;
        autoconf = lib.mkForce 0;
      };
      routing = lib.mkIf (cfg.wanRa && zonePrefixes6 != []) {
        rules =
          lib.imap0 (index: entry: {
            to = entry.prefix;
            table = zoneTable;
            priority = 90 + index;
          })
          zonePrefixes6;
        routes =
          map (entry: {
            to = entry.prefix;
            dev = entry.link;
            table = zoneTable;
          })
          zonePrefixes6;
      };
    };
    environment.systemPackages = [
      pkgs.conntrack-tools
      pkgs.dig
    ];

    networking = {
      # The router's own table is the firewall of its links: default
      # deny between zones, nothing inbound from the WAN (invariants 2,
      # 3). The NixOS firewall stays on for the rest of the machine
      # (G25); here it gets what the router's table accepts on a router
      # link, because a packet must pass both.
      firewall = {
        # a WAN is scanned all day
        logRefusedConnections = lib.mkDefault false;
        # The prefix hook's tables answer a wrong source with an error
        # at once (G22); a reverse path filter would drop it in silence.
        checkReversePath = lib.mkDefault false;
        # an empty set `{ }` is no valid nft (G-A7)
        extraReversePathFilterRules = lib.optionalString (lanLinks != []) "iifname ${lans} accept";
        # G29: the same value as the router table's `offered on` rules
        interfaces =
          lib.mapAttrs (_: offer: {
            allowedTCPPorts = offer.tcp;
            allowedUDPPorts = offer.udp;
          })
          offered;
        # only rendered when another service filters forwarding there
        extraForwardRules = ''
          iifname ${mine} accept
          oifname ${mine} accept
        '';
      };
      nftables = {
        enable = true;
        tables.router = {
          family = "inet";
          content = ''
            chain postrouting {
              type nat hook postrouting priority srcnat;
              oifname ${wan} meta nfproto ipv4 masquerade
            }
            chain wan {
              type filter hook prerouting priority raw;
              iifname ${wan} ip saddr { ${lib.concatStringsSep ", " spoofed.ipv4} } counter drop comment "WAN spoofed source"
              iifname ${wan} ip6 saddr { ${lib.concatStringsSep ", " spoofed.ipv6} } counter drop comment "WAN spoofed source"
              ${zoneSourceRules}
            }
            chain input {
              type filter hook input priority filter; policy drop;
              iifname != ${mine} accept comment "not a router link: the machine's firewall decides"
              # Echo requests at a rate, ahead of the connection tracking:
              # the requests of one flood are one tracked flow, so a limit
              # behind `established` never applies (G29, probe R20). One
              # bucket for all router links.
              icmp type echo-request limit rate over 20/second burst 40 packets counter drop comment "input echo over the rate"
              icmpv6 type echo-request limit rate over 20/second burst 40 packets counter drop comment "input echo over the rate"
              ct state established,related accept
              # RFC 4890: errors, neighbour and router discovery, MLD, echo
              # requests. No redirect, no timestamp, no other type.
              icmp type { destination-unreachable, time-exceeded, parameter-problem, echo-request } accept
              icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, echo-request, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit, mld-listener-query, mld-listener-report, mld-listener-done, mld2-listener-report } accept
              meta l4proto { icmp, ipv6-icmp } counter drop comment "input icmp dropped"
              iifname ${wan} udp dport { 68, 546 } accept
              ${offeredRules}
              ${hostPortRules}
              ${dnsRules}
              counter comment "input dropped"
            }
            chain forward {
              type filter hook forward priority filter; policy drop;
              iifname != ${mine} oifname != ${mine} accept comment "no router link: not the router's"
              ${fabricIn}
              ct state established,related accept
              ct state invalid counter drop comment "forward invalid"
              ${zoneRules}
              ${unzonedRules}
              ${expose}
              counter comment "forward dropped"
            }
          '';
        };
      };
    };

    services = {
      kea.dhcp4 = lib.mkIf (dhcpZones != {}) {
        enable = true;
        settings = {
          interfaces-config = {
            interfaces = lib.concatMap (zone: zone.interfaces) (builtins.attrValues dhcpZones);
            service-sockets-max-retries = 30;
            service-sockets-retry-wait-time = 1000;
          };
          lease-database = {
            type = "memfile";
            persist = true;
            name = "/var/lib/kea/dhcp4.leases";
          };
          subnet4 = map (name: let
            zone = dhcpZones.${name};
          in {
            id = subnetId name;
            inherit (zone.dhcp4) subnet;
            interface = builtins.head zone.interfaces;
            pools = [{inherit (zone.dhcp4) pool;}];
            option-data =
              [
                {
                  name = "routers";
                  data = zone.dhcp4.router;
                }
              ]
              ++ lib.optional (zone.dns.ipv4 != null) {
                name = "domain-name-servers";
                data = zone.dns.ipv4;
              }
              ++ lib.optional (cfg.domain != null) {
                name = "domain-search";
                data = cfg.domain;
              };
          }) (builtins.attrNames dhcpZones);
        };
      };
      # G22: corerad's configuration is the hook's runtime file
      corerad = lib.mkIf (advertised != {}) {
        enable = true;
        configFile = "/run/router/corerad.toml";
      };
      # G14: one resolver address per zone, the blocklist, static records
      coredns = lib.mkIf (binds != []) {
        enable = true;
        config = corefile;
      };
    };

    # DP-K7 (G44): the hook's rules are its own; a reapply keeps them
    clanServices.networking.owners.router-prefix = lib.mkIf (hookWanted && podCIDRs != []) {
      rulePriorities = [prefixRulePriority];
    };

    systemd = {
      tmpfiles.rules = [
        "d /run/router 0755 root root -"
        "d /var/lib/router 0755 root root -"
      ];
      paths.router-prefix = lib.mkIf hookWanted {
        wantedBy = ["multi-user.target"];
        pathConfig.PathChanged = "/run/netif/pd/${cfg.wan}";
      };
      # G31: no PD file in the first 120 s of uptime is "no answer yet";
      # the hook keeps the prefix on disk then. This run after the window
      # believes an absent file: no delegation.
      timers.router-prefix-recheck = lib.mkIf hookWanted {
        description = "Router prefix hook, once after the boot window (specs/gateway.md G31)";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "125s";
          Unit = "router-prefix.service";
        };
      };
      services = {
        # I22: the links come up behind loaded tables. It holds already
        # through network-pre.target (probe P5); stated here, since a
        # router link without its table would forward unfiltered.
        ifstate.after = ["nftables.service"];
        coredns = lib.mkIf (binds != []) {after = ["ifstate.service"];};
        # G14: the hook's tables go when the hook goes (a removed router,
        # or no zone with a delegated /64). Not restarted on a change:
        # its stop would drop the live tables until the next change of
        # the delegation.
        router-prefix-tables = lib.mkIf hookWanted {
          description = "Router prefix hook tables: removed when the hook is (specs/gateway.md §5.5)";
          wantedBy = ["multi-user.target"];
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.coreutils}/bin/true";
            # `-`: a table that is not there is no failure
            ExecStop = [
              "-${lib.getExe pkgs.nftables} delete table inet router_svc"
              "-${lib.getExe pkgs.nftables} delete table netdev router_src"
              # DP-K7: the hook's prohibit rules (G44)
              "-${pkgs.bash}/bin/sh -c 'while ${pkgs.iproute2}/bin/ip -6 rule del pref ${toString prefixRulePriority} 2>/dev/null; do :; done'"
            ];
          };
        };
        corerad = lib.mkIf (advertised != {}) {
          after = [
            "ifstate.service"
            "router-prefix.service"
          ];
          wants = ["router-prefix.service"];
          # The hook restarts corerad once per change; with the default
          # limit the sixth restart within 10 s leaves it down.
          unitConfig.StartLimitIntervalSec = 0;
        };
        router-prefix = lib.mkIf hookWanted {
          description = "Router prefix hook (specs/gateway.md G22)";
          wantedBy = ["multi-user.target"];
          # after IfState: the hook's netdev chain names the LAN links
          after = [
            "nftables.service"
            "systemd-tmpfiles-setup.service"
            "ifstate.service"
          ];
          path = [
            pkgs.nftables
            pkgs.iproute2
            config.systemd.package
          ];
          # every change of the file must get its run
          unitConfig.StartLimitIntervalSec = 0;
          # G7: a run that failed (a LAN link not there yet) is tried
          # again; each table loads on its own
          # G30 (G-A5): root for nft and `systemctl` (AF_UNIX), little
          # else. It reads a file the WAN's DHCPv6 server decides.
          serviceConfig =
            (import ./sandbox.nix)
            // {
              ReadWritePaths = [
                "/run/router"
                "/var/lib/router"
              ];
              CapabilityBoundingSet = ["CAP_NET_ADMIN"];
              RestrictAddressFamilies = [
                "AF_UNIX"
                "AF_NETLINK"
              ];
              IPAddressDeny = "any";
              Type = "oneshot";
              ExecStart = "${hook} ${hookConfig}";
              Restart = "on-failure";
              RestartSec = 10;
            };
        };
      };
    };
  };
}
