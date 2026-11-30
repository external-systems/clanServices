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

  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces inventory;
      machines = machineConfigs;
      modules = {
        router = module;
        netif = netifModule;
      };
    };
  router = inventory: (mkEvaled inventory).config.nixosConfigurations.router.config;
  # probe2 X-2: a machine with sshd, its port and a deploy address
  routerWith = extra: inventory:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces inventory;
      machines.router = {imports = [machineConfigs.router extra];};
      modules = {
        router = module;
        netif = netifModule;
      };
    }).config.nixosConfigurations.router.config;
  base = router baseInventory;
  cfg = base.clanServices.gateway.router;
  table = base.networking.nftables.tables.router.content;
  failedAssertion = config: needle:
    lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  with' = patch: router (lib.recursiveUpdate baseInventory patch);
in {
  # probe2 X-2: which deploy lockouts an assertion names
  probe_x2 = let
    sshd = ports: {
      services.openssh = {
        enable = true;
        inherit ports;
      };
    };
    onHome = {
      instances.lan.roles.default.machines.router.settings = {
        targetHost = true;
        links.home.endpoint = true;
      };
    };
    explicit = address: {
      instances.lan.roles.default.machines.router.settings = {
        targetHost = true;
        endpoint = address;
      };
    };
    report = config: {
      inherit (config.clan.core.networking) targetHost;
      inherit (config.services.openssh) ports;
      inherit (config.clanServices.gateway.router) offered;
      failed = map (item: builtins.substring 0 160 item.message) (lib.filter (item: !item.assertion) config.assertions);
    };
    case = extra: patch: report (routerWith extra (lib.recursiveUpdate baseInventory patch));
  in {
    expr = {
      a_control_port22_homeSsh = case (sshd [22]) onHome;
      b_port2222_homeSsh = case (sshd [2222]) onHome;
      c_port22_homeNoSsh = case (sshd [22]) (lib.recursiveUpdate onHome {instances.edge.roles.router.machines.router.settings.zones.home.ssh = false;});
      d_explicitEndpoint_mgmtNoSsh = case (sshd [22]) (lib.recursiveUpdate (explicit "192.168.99.1") {instances.edge.roles.router.machines.router.settings.zones.mgmt.ssh = false;});
      e_explicitEndpoint_mgmtSsh = case (sshd [22]) (explicit "192.168.99.1");
      f_endpointNotARouterAddress_noWanPort = case (sshd [22]) (explicit "203.0.113.9");
    };
    expected = null;
  };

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
        # the networks of the zone link's static addresses (§17, G14)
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
      hostPorts = [true];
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
  # O7 (specs/design-gateway.md §3.5): the router's links are forward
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
  # specs/gateway.md §16.3 item 14: a zone is one /64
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
  # G31 (design §3.9 f point 2): no boot marker and no `systemd-run`; a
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
  # Round G11 (specs/gateway.md §17)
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
  # G29 (design §3.9 a): one value renders both firewalls. For every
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
  # G29 (design §3.9 e): ICMP by type; an echo flood meets its rate ahead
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
