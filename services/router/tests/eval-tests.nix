{
  module,
  netifModule,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  machineConfigs = {
    router = {
      nixpkgs.hostPlatform = "x86_64-linux";
      # DP-G7: a zone's `ssh` opens the ports sshd listens on
      services.openssh.enable = true;
      # what another service on the machine opens to everyone (a
      # fabric's WireGuard port): `hostPorts` zones may reach it
      networking.firewall.allowedUDPPorts = [51900];
    };
  };

  baseInventory = {
    instances = {
      wan = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines.router.settings.links.wan = {
          # the IPv6 default comes from the ISP's advertisement (netif N48)
          ra = true;
          interface = "enp1s0";
          zone = "wan";
          dhcp = {
            ipv4 = true;
            ipv6 = true;
            prefixDelegation = {
              enable = true;
              hint = 60;
              assign = [
                {
                  instance = "lan";
                  link = "home";
                  subnet = 1;
                }
                {
                  instance = "lan";
                  link = "servers";
                  subnet = 2;
                }
              ];
            };
          };
        };
      };
      lan = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines.router.settings.links = {
          home = {
            interface = "enp2s0";
            zone = "home";
            static = {
              ipv4 = ["192.168.10.1/24"];
              ipv6 = ["fd00:10:1::1/64"];
            };
            ra = false;
          };
          servers = {
            interface = "enp3s0";
            zone = "servers";
            static = {
              ipv4 = ["192.168.20.1/24"];
              ipv6 = ["fd00:10:2::1/64"];
            };
            ra = false;
          };
          mgmt = {
            interface = "enp4s0";
            zone = "mgmt";
            static.ipv4 = ["192.168.99.1/24"];
            ra = false;
          };
        };
      };
      edge = {
        module.name = "router";
        module.input = "self";
        roles.router.machines.router.settings = {
          zones = {
            home.allowTo = ["servers"];
            servers.dhcp = false;
            mgmt.internet = false;
          };
          domain = "home.test";
          servicePrefix = {
            subnet = 15;
            stable = "fd00:10:5::/64";
            expose = [
              {
                address = "fd00:10:5::80";
                protocol = "tcp";
                ports = [80 443];
              }
            ];
          };
        };
      };
    };
  };

  mkEvaled = mkEvaledWith {};
  # `extra`: more NixOS configuration of the router machine
  mkEvaledWith = extra: inventory:
    clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces inventory;
      machines.router.imports = [machineConfigs.router extra];
      modules = {
        router = module;
        netif = netifModule;
      };
    };
  router = inventory: (mkEvaled inventory).config.nixosConfigurations.router.config;
  base = router baseInventory;
  cfg = base.clanServices.gateway.router;
  table = base.networking.nftables.tables.router.content;
  failedAssertion = config: needle:
    lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  with' = patch: router (lib.recursiveUpdate baseInventory patch);
in {
  # One whole configuration evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [base];

  # Zones resolve from netif: links, the router's addresses, the subnet
  # id of the delegation, the DHCPv4 pool (upper half).
  test_zonesFromNetif = {
    expr = {
      inherit (cfg) wan;
      home = cfg.zones.home;
      servers = {inherit (cfg.zones.servers) subnet dhcp4 dns;};
      mgmt = {inherit (cfg.zones.mgmt) subnet dns internet;};
    };
    expected = {
      wan = "enp1s0";
      home = {
        interfaces = ["enp2s0"];
        internet = true;
        allowTo = ["servers"];
        ssh = true;
        hostPorts = false;
        fabric = false;
        # the networks of the zone link's static addresses (§5.2)
        prefixes = ["192.168.10.0/24" "fd00:10:1::/64"];
        subnet = 1;
        dns = {
          ipv4 = "192.168.10.1";
          ipv6 = "fd00:10:1::1";
        };
        dhcp4 = {
          subnet = "192.168.10.0/24";
          router = "192.168.10.1";
          pool = "192.168.10.128 - 192.168.10.254";
        };
      };
      servers = {
        subnet = 2;
        dhcp4 = null;
        dns = {
          ipv4 = "192.168.20.1";
          ipv6 = "fd00:10:2::1";
        };
      };
      mgmt = {
        subnet = null;
        dns = {
          ipv4 = "192.168.99.1";
          ipv6 = null;
        };
        internet = false;
      };
    };
  };
  # G11: default deny; each allowed flow is one rule; G20's pinhole.
  test_forwardRules = {
    expr = {
      homeInternet = lib.hasInfix ''iifname { "enp2s0" } oifname { "enp1s0" } accept comment "zone home: internet"'' table;
      homeServers = lib.hasInfix ''iifname { "enp2s0" } oifname { "enp3s0" } accept comment "zone home: servers"'' table;
      mgmtInternet = lib.hasInfix ''zone mgmt: internet'' table;
      serversHome = lib.hasInfix ''zone servers: home'' table;
      pinhole = lib.hasInfix ''ip6 daddr fd00:10:5::80 meta l4proto tcp th dport { 80, 443 } accept'' table;
      dropPolicy = lib.hasInfix "type filter hook forward priority filter; policy drop;" table;
      nat = lib.hasInfix ''oifname { "enp1s0" } meta nfproto ipv4 masquerade'' table;
      firewall = base.networking.firewall.enable;
    };
    expected = {
      homeInternet = true;
      homeServers = true;
      mgmtInternet = false;
      serversHome = false;
      pinhole = true;
      dropPolicy = true;
      nat = true;
      firewall = true;
    };
  };
  # G25: the router's table judges its own links only; the NixOS
  # firewall stays on for the rest of the machine and gets, on a router
  # link, what the router accepts.
  test_ownLinksOnly = {
    expr = {
      input = lib.hasInfix ''iifname != { "enp1s0", "enp2s0", "enp4s0", "enp3s0" } accept comment "not a router link: the machine's firewall decides"'' table;
      forward = lib.hasInfix ''iifname != { "enp1s0", "enp2s0", "enp4s0", "enp3s0" } oifname != { "enp1s0", "enp2s0", "enp4s0", "enp3s0" } accept comment "no router link: not the router's"'' table;
      loopback = lib.hasInfix ''iifname "lo" accept'' table;
      unzonedInternet = lib.hasInfix ''oifname { "enp1s0" } accept comment "unzoned: internet"'' table;
      unzonedOther = lib.hasInfix "to unzoned" table || lib.hasInfix "unzoned to fabric zone" table;
      wanPort = lib.hasInfix "offered on enp1s0" table;
      hostPorts = lib.hasInfix "host ports" table;
      inherit (base.networking.firewall.interfaces) enp2s0 enp3s0;
      rpfilter = base.networking.firewall.checkReversePath;
    };
    expected = {
      input = true;
      forward = true;
      loopback = false;
      unzonedInternet = true;
      unzonedOther = false;
      wanPort = false;
      hostPorts = false;
      # home: the resolver, SSH (G29: the zone's `ssh` reaches both
      # firewalls) and DHCPv4; servers: the resolver and SSH
      enp2s0 = {
        allowedTCPPortRanges = [];
        allowedTCPPorts = [22 53];
        allowedUDPPortRanges = [];
        allowedUDPPorts = [53 67];
      };
      enp3s0 = {
        allowedTCPPortRanges = [];
        allowedTCPPorts = [22 53];
        allowedUDPPortRanges = [];
        allowedUDPPorts = [53];
      };
      rpfilter = false;
    };
  };
  # G25, G32: a router that is a node: the WAN port of the fabric, a
  # zone of cluster nodes that reaches the machine's open ports, a zone
  # that reaches the cluster (`fabric = true`).
  test_node = let
    node = with' {
      instances.edge.roles.router.machines.router.settings = {
        wanPorts.udp = [51820];
        zones = {
          servers.hostPorts = true;
          home.fabric = true;
        };
      };
    };
    nodeTable = node.networking.nftables.tables.router.content;
    mine = ''{ "enp1s0", "enp2s0", "enp4s0", "enp3s0" }'';
  in {
    expr = {
      wanPort = lib.hasInfix ''iifname "enp1s0" udp dport { 51820 } accept comment "offered on enp1s0"'' nodeTable;
      # one rule: the zone's link, every UDP port the machine opens
      hostPorts = map (line: lib.hasInfix ''iifname { "enp3s0" } udp dport {'' line && lib.hasInfix "51900" line) (
        lib.filter (lib.hasInfix "host ports") (lib.splitString "\n" nodeTable)
      );
      # both directions, and the way in ahead of connection tracking
      zoneIn = lib.hasInfix ''iifname { "enp2s0" } oifname != ${mine} accept comment "fabric zone to unzoned: home"'' nodeTable;
      # nothing is translated: the zone's networks are this member's
      # fabric origin (SPEC.md D77, round 73), so the host keeps its
      # address on every path and Cilium sees `world` (SPEC.md H21)
      untranslated = !(lib.hasInfix "comment \"fabric zone to unzoned\"" nodeTable);
      zoneOut = lib.hasInfix ''iifname != ${mine} oifname { "enp2s0" } accept comment "unzoned to fabric zone: home"'' nodeTable;
      beforeTracking = let
        at = needle: lib.stringLength (builtins.head (lib.splitString needle nodeTable));
      in
        at "fabric zone to unzoned: home" < at "ct state invalid";
      inside = node.clan.networkFacts.fabricInside;
    };
    expected = {
      wanPort = true;
      # two lines: TCP (sshd's port, which NixOS opens to everyone) and
      # UDP (the fabric's WireGuard port)
      hostPorts = [false true];
      zoneIn = true;
      untranslated = true;
      zoneOut = true;
      beforeTracking = true;
      inside = ["enp2s0"];
    };
  };
  # G32, SPEC.md D77 (round 73): the static networks of the fabric
  # zones are the machine's fabric origin; no fabric zone, no export
  test_fabricOrigin = {
    expr = let
      origins = inventory:
        map (value: value.fabric_origin.prefixes) (
          builtins.filter (value: (value.fabric_origin or null) != null) (
            builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "router") (mkEvaled inventory).config.exports)
          )
        );
    in {
      withZone = origins (lib.recursiveUpdate baseInventory {
        instances.edge.roles.router.machines.router.settings.zones.home.fabric = true;
      });
      without = origins baseInventory;
    };
    expected = {
      withZone = [["192.168.10.0/24" "fd00:10:1::/64"]];
      without = [];
    };
  };
  test_export = {
    expr = let
      evaled = mkEvaled baseInventory;
    in
      map (value: {inherit (value.router) wanZone zones;}) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "router") evaled.config.exports));
    expected = [
      {
        wanZone = "wan";
        zones = ["home" "mgmt" "servers"];
      }
    ];
  };
  # D73 (specs/gateway.md H3): a zone's hosts reach a fabric through
  # this machine only with `fabric = true`; routed-fabric's guard reads
  # the fact
  test_fabricZoneFact = {
    expr = {
      default = base.clan.networkFacts.fabricInside;
      home = (with' {instances.edge.roles.router.machines.router.settings.zones.home.fabric = true;}).clan.networkFacts.fabricInside;
    };
    expected = {
      default = [];
      home = ["enp2s0"];
    };
  };
  # O7 (specs/gateway.md): the router's links are forward
  # links, judged by its own table, on a router that is a CLAT host too
  test_forwardLinks = {
    expr = lib.sort lib.lessThan base.clan.networkFacts.forwardLinks;
    expected = ["enp1s0" "enp2s0" "enp3s0" "enp4s0"];
  };
  # G32: no zone with `fabric = true`: no flow between a zone and the
  # unzoned links in either direction, no translation, nothing inside
  test_fabricDefaultOff = {
    expr = {
      rules = lib.hasInfix "fabric zone" base.networking.nftables.tables.router.content;
      inside = base.clan.networkFacts.fabricInside;
    };
    expected = {
      rules = false;
      inside = [];
    };
  };
  # a zone is one /64 (specs/gateway.md §5)
  test_zoneNotA64 = {
    expr = failedAssertion (with' {
      instances.wan.roles.default.machines.router.settings.links.wan.dhcp.prefixDelegation.assign = [
        {
          instance = "lan";
          link = "home";
          subnet = 1;
          length = 62;
        }
      ];
    }) "a zone is one /64";
    expected = true;
  };
  test_twoLinksInAZone = {
    expr = failedAssertion (with' {instances.lan.roles.default.machines.router.settings.links.mgmt.zone = "home";}) "have more than one netif link";
    expected = true;
  };
  test_zoneAcceptsRa = {
    expr = failedAssertion (with' {instances.lan.roles.default.machines.router.settings.links.home.ra = true;}) "accept router advertisements";
    expected = true;
  };
  test_routerInThePool = {
    expr = failedAssertion (with' {instances.lan.roles.default.machines.router.settings.links.home.static.ipv4 = ["192.168.10.254/24"];}) "is in the upper half of the subnet";
    expected = true;
  };
  # G14: a resolver per zone, port 53 only from that zone
  test_dns = {
    expr = {
      bind = lib.hasInfix "bind 192.168.10.1 fd00:10:1::1 192.168.99.1 192.168.20.1 fd00:10:2::1" base.services.coredns.config;
      tls = lib.hasInfix "tls_servername cloudflare-dns.com" base.services.coredns.config;
      homeDns = lib.hasInfix ''iifname { "enp2s0" } ip6 daddr fd00:10:1::1 meta l4proto { tcp, udp } th dport 53 accept'' table;
    };
    expected = {
      bind = true;
      tls = true;
      homeDns = true;
    };
  };
  test_dhcp = {
    expr = map (subnet: {inherit (subnet) subnet interface pools;}) base.services.kea.dhcp4.settings.subnet4;
    expected = [
      {
        subnet = "192.168.10.0/24";
        interface = "enp2s0";
        pools = [{pool = "192.168.10.128 - 192.168.10.254";}];
      }
      {
        subnet = "192.168.99.0/24";
        interface = "enp4s0";
        pools = [{pool = "192.168.99.128 - 192.168.99.254";}];
      }
    ];
  };
  # G22: the hook and corerad's runtime file
  test_hook = {
    expr = {
      path = base.systemd.paths.router-prefix.pathConfig.PathChanged;
      corerad = base.services.corerad.configFile;
      startLimit = base.systemd.services.corerad.unitConfig.StartLimitIntervalSec;
    };
    expected = {
      path = "/run/netif/pd/enp1s0";
      corerad = "/run/router/corerad.toml";
      startLimit = 0;
    };
  };
  # G44 (review 2026-12-08, E4, E5): the hook gets the zones' static
  # global IPv6 prefixes (a ULA is no such prefix), whether each
  # advertised zone is a fabric zone, and the node's own IPv6 pod CIDRs
  test_hookStaticAndPods = let
    eval =
      (mkEvaledWith {clan._networkFacts.clusters.home.podCIDRv6 = "fd00:42::/104";} (lib.recursiveUpdate baseInventory {
        instances = {
          lan.roles.default.machines.router.settings.links.servers.static.ipv6 = ["fd00:10:2::1/64" "2001:db8:77::1/64"];
          edge.roles.router.machines.router.settings.zones.home.fabric = true;
        };
      })).config.nixosConfigurations.router.config;
    hook = config: builtins.fromJSON config.clanServices.gateway.router.files.hook.text;
  in {
    expr = {
      inherit (hook eval) static pods;
      fabric = lib.mapAttrs (_: zone: zone.fabric) (hook eval).zones;
      plain = {inherit (hook base) static pods;};
      # DP-K7: IfState leaves the hook's prohibit rules alone
      owned = eval.clanServices.networking.owners.router-prefix.rulePriorities;
      plainOwned = base.clanServices.networking.owners ? router-prefix;
      clean = lib.all (item: item.assertion || !(lib.hasPrefix "router" item.message)) eval.assertions;
    };
    expected = {
      static = ["2001:db8:77::/64"];
      pods = ["fd00:42::/104"];
      fabric = {
        enp2s0 = true;
        enp3s0 = false;
      };
      plain = {
        static = [];
        pods = [];
      };
      owned = [80];
      plainOwned = false;
      clean = true;
    };
  };
  # G31 (specs/routed-fabric.md f point 2): no boot marker and no `systemd-run`; a
  # static timer runs the hook once after the boot window
  test_hookRecheckTimer = {
    expr = {
      inherit (base.systemd.timers.router-prefix-recheck) wantedBy;
      inherit (base.systemd.timers.router-prefix-recheck.timerConfig) OnBootSec Unit;
    };
    expected = {
      wantedBy = ["timers.target"];
      OnBootSec = "125s";
      Unit = "router-prefix.service";
    };
  };
  # G30 (G-A5): the hook reads a file the WAN's DHCPv6 server decides; it
  # runs in a sandbox with the one capability nft needs.
  test_hookSandboxed = {
    expr = {
      inherit (base.systemd.services.router-prefix.serviceConfig) ProtectSystem NoNewPrivileges CapabilityBoundingSet RestrictAddressFamilies IPAddressDeny ReadWritePaths;
    };
    expected = {
      ProtectSystem = "strict";
      NoNewPrivileges = true;
      CapabilityBoundingSet = ["CAP_NET_ADMIN"];
      RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK"];
      IPAddressDeny = "any";
      ReadWritePaths = ["/run/router" "/var/lib/router"];
    };
  };
  test_unknownZone = {
    expr = failedAssertion (with' {instances.edge.roles.router.machines.router.settings.zones.iot = {};}) "no netif link in zone(s) iot";
    expected = true;
  };
  test_unknownAllowTo = {
    expr = failedAssertion (with' {instances.edge.roles.router.machines.router.settings.zones.mgmt.allowTo = ["guest"];}) "zone 'mgmt' may reach unknown zones";
    expected = true;
  };
  # Round G11
  # G7: the prefix hook tries again, and loads its two tables apart
  test_hookRetries = {
    expr = {
      inherit (base.systemd.services.router-prefix.serviceConfig) Restart RestartSec;
    };
    expected = {
      Restart = "on-failure";
      RestartSec = 10;
    };
  };
  # G10: a router without a resolver address renders no CoreDNS
  # G29 (specs/routed-fabric.md a): one value renders both firewalls. For every
  # router link the NixOS firewall opens exactly the offered ports, and
  # the router's table accepts each of them on that link (DNS on the
  # zone's address, every other port by an `offered on` rule).
  test_bothFirewallsAgree = let
    agree = config: let
      t = config.networking.nftables.tables.router.content;
      fw = config.networking.firewall.interfaces;
      inherit (config.clanServices.gateway.router) offered;
      accepted = link: proto: port:
        (port == 53 && lib.hasInfix ''iifname { "${link}" } ip daddr'' t)
        || lib.any (line: lib.hasInfix ''iifname "${link}" ${proto} dport {'' line && lib.hasInfix " ${toString port}" line) (lib.splitString "\n" t);
    in
      lib.mapAttrs (link: offer: {
        nixos = let
          sorted = lib.sort builtins.lessThan;
          # netif opens the DHCPv6 client port on the WAN (I13)
          netif = lib.optional (link == config.clanServices.gateway.router.wan) 546;
        in
          sorted fw.${link}.allowedTCPPorts == sorted offer.tcp && sorted (lib.subtractLists netif fw.${link}.allowedUDPPorts) == sorted offer.udp;
        table = lib.all (accepted link "tcp") offer.tcp && lib.all (accepted link "udp") offer.udp;
      })
      offered;
    ssh = with' {instances.edge.roles.router.machines.router.settings.zones.servers.ssh = true;};
  in {
    expr = {
      base = agree base;
      ssh = (agree ssh).enp3s0;
      sshPorts = ssh.clanServices.gateway.router.offered.enp3s0.tcp;
    };
    expected = {
      base =
        lib.mapAttrs (_: _: {
          nixos = true;
          table = true;
        })
        cfg.offered;
      ssh = {
        nixos = true;
        table = true;
      };
      sshPorts = [53 22];
    };
  };
  # DP-G7, Q5: a router cannot lock out its own deploy path. A zone's
  # `ssh` opens sshd's real ports; the link that holds the deploy
  # address must offer them; an address the build cannot find needs
  # `deployZone`.
  test_deployPath = let
    case = extra: patch: let
      config = (mkEvaledWith extra (lib.recursiveUpdate baseInventory patch)).config.nixosConfigurations.router.config;
    in {
      links = config.clanServices.gateway.router.deployLinks;
      tcp = config.clanServices.gateway.router.offered.enp2s0.tcp;
      lockedOut = failedAssertion config "does not offer sshd";
      unknown = failedAssertion config "deployZone";
    };
    home = {clan.core.networking.targetHost = "root@192.168.10.1";};
    named = {clan.core.networking.targetHost = "root@router.example.net";};
    zone = name: {instances.edge.roles.router.machines.router.settings.deployZone = name;};
    homeSsh = value: {instances.edge.roles.router.machines.router.settings.zones.home.ssh = value;};
  in {
    expr = {
      # no declared deploy address: nothing is judged
      undeclared = case {} {};
      control = case home {};
      otherPort = case (home // {services.openssh.ports = [2222];}) {};
      closed = case home (homeSsh false);
      name = case named {};
      nameWithZone = case named (zone "home");
      overWan = case named (zone "wan");
      overWanOpen = case named (lib.recursiveUpdate (zone "wan") {instances.edge.roles.router.machines.router.settings.wanPorts.tcp = [22];});
      unzoned = case named (zone "unzoned");
    };
    expected = let
      fine = {
        links = [];
        tcp = [53 22];
        lockedOut = false;
        unknown = false;
      };
    in {
      undeclared = fine;
      control = fine // {links = ["enp2s0"];};
      otherPort =
        fine
        // {
          links = ["enp2s0"];
          tcp = [53 2222];
        };
      closed =
        fine
        // {
          links = ["enp2s0"];
          tcp = [53];
          lockedOut = true;
        };
      name = fine // {unknown = true;};
      nameWithZone = fine // {links = ["enp2s0"];};
      overWan =
        fine
        // {
          links = ["enp1s0"];
          lockedOut = true;
        };
      overWanOpen = fine // {links = ["enp1s0"];};
      unzoned = fine;
    };
  };
  # DP-S2, DP-G8, DP-K23, DP-K7: a zone host's source is routed back to
  # its zone; a DHCPv6 WAN takes no prefix from an advertisement; the
  # zones' static IPv6 prefixes are looked up ahead of `main` on a WAN
  # that listens to advertisements; the export names the fabric zones
  # and the ranges pods must not reach.
  test_zoneSourceAndWanAdvertisements = let
    fabric = (mkEvaled (lib.recursiveUpdate baseInventory {instances.edge.roles.router.machines.router.settings.zones.home.fabric = true;})).config;
    exported = builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "router" && scope.machineName == "router") fabric.exports));
  in {
    expr = {
      sourceCheck = lib.hasInfix ''fib saddr . iif oif missing counter drop comment "zone spoofed source"'' table;
      wan = {inherit (cfg) wanDhcp6 wanRa;};
      pinfo = base.networking.ifstate.settings.interfaces.enp1s0.sysctl.ipv6.accept_ra_pinfo;
      rules = map (rule: rule.to) (lib.filter (rule: (rule.table or null) == 250) base.networking.ifstate.settings.routing.rules);
      inherit (exported.router) fabricZones offLimits;
      allow = fabric.nixosConfigurations.router.config.clanServices.guards.sourceFilter.allow;
    };
    expected = {
      sourceCheck = true;
      wan = {
        wanDhcp6 = true;
        wanRa = true;
      };
      pinfo = 0;
      rules = ["fd00:10:1::/64" "fd00:10:2::/64"];
      fabricZones = ["home"];
      # the zones that are no part of the fabric
      offLimits = ["192.168.99.0/24" "192.168.20.0/24" "fd00:10:2::/64"];
      # a fabric zone's own networks are at home on its link
      allow.enp2s0 = ["192.168.10.0/24" "fd00:10:1::/64"];
    };
  };
  # `wanPorts` reaches both firewalls (G-A3: it reached the table only).
  test_wanPortsBothFirewalls = let
    open = with' {instances.edge.roles.router.machines.router.settings.wanPorts.tcp = [8443];};
  in {
    expr = {
      nixos = open.networking.firewall.interfaces.enp1s0.allowedTCPPorts;
      table = lib.hasInfix ''iifname "enp1s0" tcp dport { 8443 } accept comment "offered on enp1s0"'' open.networking.nftables.tables.router.content;
    };
    expected = {
      nixos = [8443];
      table = true;
    };
  };
  # G29 (specs/routed-fabric.md e): ICMP by type; an echo flood meets its rate ahead
  # of the connection tracking; no redirects (the netif baseline, N47).
  test_icmpAndRedirects = let
    at = needle: lib.stringLength (builtins.head (lib.splitString needle table));
  in {
    expr = {
      limitFirst = at "input echo over the rate" < at "ct state established,related accept";
      anyIcmp = lib.hasInfix "meta l4proto { icmp, ipv6-icmp } accept" table;
      dropped = lib.hasInfix ''meta l4proto { icmp, ipv6-icmp } counter drop comment "input icmp dropped"'' table;
      redirects = map (key: base.boot.kernel.sysctl.${key}) [
        "net.ipv4.conf.all.accept_redirects"
        "net.ipv4.conf.default.accept_redirects"
        "net.ipv4.conf.all.secure_redirects"
        "net.ipv4.conf.all.send_redirects"
        "net.ipv6.conf.all.accept_redirects"
        "net.ipv6.conf.default.accept_redirects"
      ];
      # I22: links come up behind loaded tables
      ifstateAfter = lib.elem "nftables.service" base.systemd.services.ifstate.after;
    };
    expected = {
      limitFirst = true;
      anyIcmp = false;
      dropped = true;
      redirects = [0 0 0 0 0 0];
      ifstateAfter = true;
    };
  };
  # G-A8: the service /64 alone runs the hook.
  test_serviceWithoutAdvertisedZone = let
    alone = with' {
      # netif assigns no delegated /64 to a zone
      instances.wan.roles.default.machines.router.settings.links.wan.dhcp.prefixDelegation.assign = lib.mkForce [];
    };
  in {
    expr = {
      hook = alone.systemd.services ? router-prefix;
      path = alone.systemd.paths ? router-prefix;
      corerad = alone.services.corerad.enable;
      service = alone.clanServices.gateway.router.servicePrefix.subnet != null;
    };
    expected = {
      hook = true;
      path = true;
      corerad = false;
      service = true;
    };
  };
  # I23 (G29): a router without a zone fails at evaluation.
  test_noZones = let
    alone = with' {
      instances.edge.roles.router.machines.router.settings = {
        zones = lib.mkForce {};
        servicePrefix = lib.mkForce {};
      };
    };
  in {
    expr = {
      coredns = alone.services.coredns.enable;
      noZone = failedAssertion alone "has no LAN zone";
    };
    expected = {
      coredns = false;
      noZone = true;
    };
  };
  # G13: a zone's DHCPv4 subnet id comes from its name: a new zone
  # renumbers no other
  test_keaStableIds = let
    ids = config: lib.listToAttrs (map (subnet: lib.nameValuePair subnet.interface subnet.id) config.services.kea.dhcp4.settings.subnet4);
    before = ids base;
    after = ids (with' {
      instances.lan.roles.default.machines.router.settings.links.aaa = {
        interface = "enp5s0";
        zone = "aaa";
        static.ipv4 = ["192.168.5.1/24"];
        ra = false;
      };
      instances.edge.roles.router.machines.router.settings.zones.aaa = {};
    });
  in {
    expr = {
      kept = lib.all (link: after.${link} == before.${link}) (builtins.attrNames before);
      distinct = lib.length (lib.unique (builtins.attrValues after)) == lib.length (builtins.attrValues after);
      added = after ? enp5s0;
    };
    expected = {
      kept = true;
      distinct = true;
      added = true;
    };
  };
  # G14: a pinhole outside the stable /64 is refused
  test_exposeOutsideStable = {
    expr = failedAssertion (with' {
      instances.edge.roles.router.machines.router.settings.servicePrefix.expose = [
        {
          address = "fd00:10:6::80";
          protocol = "tcp";
          ports = [80];
        }
      ];
    }) "not inside servicePrefix.stable";
    expected = true;
  };
  # G14: the hook's tables go with the hook
  test_hookTablesRemoved = {
    expr = let
      unit = base.systemd.services.router-prefix-tables;
    in {
      inherit (unit.serviceConfig) Type RemainAfterExit;
      stop = lib.hasInfix "delete table inet router_svc" (toString unit.serviceConfig.ExecStop) && lib.hasInfix "delete table netdev router_src" (toString unit.serviceConfig.ExecStop);
    };
    expected = {
      Type = "oneshot";
      RemainAfterExit = true;
      stop = true;
    };
  };
  # G14: the WAN never brings a source that is the router's own, a
  # loopback or a multicast address
  test_wanSpoofedSource = {
    expr = {
      v4 = lib.hasInfix ''iifname { "enp1s0" } ip saddr { 127.0.0.0/8, 224.0.0.0/4, 240.0.0.0/4, 192.168.10.0/24, 192.168.20.0/24, 192.168.99.0/24 } counter drop comment "WAN spoofed source"'' table;
      v6 = lib.hasInfix ''iifname { "enp1s0" } ip6 saddr { ::1, ff00::/8, fd00:10:1::/64, fd00:10:2::/64, fd00:10:5::/64 } counter drop comment "WAN spoofed source"'' table;
    };
    expected = {
      v4 = true;
      v6 = true;
    };
  };
  test_serviceSubnetOnALink = {
    expr = failedAssertion (with' {instances.edge.roles.router.machines.router.settings.servicePrefix.subnet = 2;}) "servicePrefix.subnet 2 is also assigned";
    expected = true;
  };
}
