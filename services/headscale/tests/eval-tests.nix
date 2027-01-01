# nix-unit for the headscale service (specs/headscale.md): what each role
# renders, the generated policy, the guards pairs and the refusals.
{
  module,
  clanLib,
  lib,
  exportInterfaces,
  ingressModule,
  ...
}: let
  machines =
    lib.genAttrs ["hs" "laptop" "outside"] (_: {nixpkgs.hostPlatform = "x86_64-linux";})
    // {
      # routed-fabric defines the `fabric` group on a real member
      router = {
        nixpkgs.hostPlatform = "x86_64-linux";
        clanServices.guards.forward.groups.fabric = ["fab0"];
      };
    };

  server = {
    serverUrl = "https://hs.infra.example.org";
    baseDomain = "tail.infra.example.org";
  };

  instances = {
    tailnet = {
      module = {
        name = "headscale";
        input = "self";
      };
      roles = {
        server.machines.hs.settings = server // {users = ["home"];};
        client.machines = {
          router.settings = {
            advertiseRoutes = ["fd00:100::/56" "10.0.0.0/16"];
            forwardTo = ["fabric"];
          };
          laptop.settings.acceptRoutes = true;
          # the server joins its own tailnet, tagged
          hs.settings.tags = ["tag:cache"];
        };
      };
    };
    # client-only: another clan's server
    away = {
      module = {
        name = "headscale";
        input = "self";
      };
      roles.client.machines.outside.settings = {
        loginServer = "https://hs.elsewhere.example.org";
        authKeyFile = "/run/keys/ts";
      };
    };
  };

  fleetWith = machines: inventoryInstances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces;
      inherit machines;
      modules = {
        cluster-stub = ./cluster-stub.nix;
        headscale = module;
        ingress = ingressModule;
      };
      inventory.instances = inventoryInstances;
    }).config.nixosConfigurations;
  # the clan's exports (D147), by machine
  exportsOf = inventoryInstances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces;
      inherit machines;
      modules = {
        cluster-stub = ./cluster-stub.nix;
        headscale = module;
        ingress = ingressModule;
      };
      inventory.instances = inventoryInstances;
    }).config.exports;
  peerOf = exports: instance: machine:
    lib.attrValues (lib.mapAttrs (_: value: value.peer or null) (clanLib.selectExports
      (scope: scope.serviceName == "headscale" && scope.instanceName == instance && scope.machineName == machine)
      exports));
  networkOf = exports: instance:
    lib.attrValues (lib.mapAttrs (_: value: value.networking or null) (clanLib.selectExports
      (scope: scope.serviceName == "headscale" && scope.instanceName == instance && scope.machineName == "")
      exports));
  fleetOf = fleetWith machines;
  fleet = fleetOf instances;
  cfg = name: fleet.${name}.config;
  hsSettings = (cfg "hs").services.headscale.settings;
  policy = builtins.fromJSON (cfg "hs").environment.etc."headscale/tailnet-policy.json".text;

  failed = config: map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  # the fleet with one instance's settings patched
  variant = patch: fleetOf (lib.recursiveUpdate instances patch);
  # Headscale behind an `ingress` instance on `entry`
  behind = entry: settings:
    variant {
      tailnet.roles.server.machines.hs.settings =
        lib.recursiveUpdate {
          tls = {
            mode = "ingress";
            ingress.instance = "front";
          };
        }
        settings;
      front = {
        module = {
          name = "ingress";
          input = "self";
        };
        roles.entry.machines.${entry}.settings.acme.email = "admin@example.org";
      };
    };
  # the fleet with machine configuration patched
  machineVariant = patch: fleetWith (lib.recursiveUpdate machines patch) instances;
in {
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map cfg ["hs" "router" "laptop" "outside"]);

  test_serverServesTlsItself = {
    expr = {
      inherit (hsSettings) listen_addr;
      inherit (hsSettings.tls.acme) hostname challenge_type;
      nginx = (cfg "hs").services.nginx.enable;
      tcp = lib.elem 443 (cfg "hs").networking.firewall.allowedTCPPorts;
      stun = lib.elem 3478 (cfg "hs").networking.firewall.allowedUDPPorts;
    };
    expected = {
      listen_addr = "[::]:443";
      hostname = "hs.infra.example.org";
      challenge_type = "TLS-ALPN-01";
      nginx = false;
      tcp = true;
      stun = true;
    };
  };

  # nginx mode (D128): Headscale on loopback, nginx serves the host on
  # 80 and 443 with an ACME certificate, the limit stays on 443
  test_nginxMode = {
    expr = let
      c =
        (fleetWith (lib.recursiveUpdate machines {
            hs.security.acme = {
              acceptTerms = true;
              defaults.email = "admin@example.org";
            };
          }) (lib.recursiveUpdate instances {
            tailnet.roles.server.machines.hs.settings.tls.mode = "nginx";
          })).hs.config;
      s = c.services.headscale.settings;
      vhost = c.services.nginx.virtualHosts."hs.infra.example.org";
      root = vhost.locations."/";
    in {
      inherit (s) listen_addr trusted_proxies;
      inherit (vhost) enableACME forceSSL;
      inherit (root) proxyPass proxyWebsockets recommendedProxySettings;
      nginx = c.services.nginx.enable;
      noBuffering = lib.hasInfix "proxy_buffering off;" root.extraConfig;
      # defaults: no ACME, no certificate (Headscale serves plain HTTP)
      tls = [s.tls.acme.hostname s.tls.cert_path];
      ports = lib.sort (a: b: a < b) c.networking.firewall.allowedTCPPorts;
      limit443 = lib.hasInfix "iptables -I nixos-fw -p tcp --dport 443 -m conntrack --ctstate NEW -m hashlimit" c.networking.firewall.extraCommands;
      noCapability = !(lib.elem "CAP_NET_BIND_SERVICE" (c.systemd.services.headscale.serviceConfig.AmbientCapabilities or []));
      assertions = lib.filter (lib.hasPrefix "headscale/") (failed c);
    };
    expected = {
      listen_addr = "127.0.0.1:8085";
      trusted_proxies = ["127.0.0.1/32" "::1/128"];
      enableACME = true;
      forceSSL = true;
      proxyPass = "http://127.0.0.1:8085";
      proxyWebsockets = true;
      recommendedProxySettings = true;
      nginx = true;
      noBuffering = true;
      tls = ["" ""];
      ports = [80 443];
      limit443 = true;
      noCapability = true;
      assertions = [];
    };
  };

  # ingress mode (D212), the entry on Headscale's own machine: loopback,
  # no port and no limit of its own, and the endpoint the entry serves
  test_ingressMode = {
    expr = let
      c = (behind "hs" {}).hs.config;
      s = c.services.headscale.settings;
      route = builtins.fromJSON c.environment.etc."ingress/front/backend-headscale-tailnet.yaml".source.text;
    in {
      inherit (s) listen_addr trusted_proxies;
      tls = [s.tls.acme.hostname s.tls.cert_path];
      open = lib.elem 443 c.networking.firewall.allowedTCPPorts;
      stun = lib.elem 3478 c.networking.firewall.allowedUDPPorts;
      limit443 = lib.hasInfix "--dport 443" c.networking.firewall.extraCommands;
      # one address for both: Headscale's own relay region is right
      ownRegion = s.derp.server.add_region_to_map;
      servers = lib.concatMap (service: service.loadBalancer.servers) (lib.attrValues route.http.services);
      assertions = lib.filter (lib.hasPrefix "headscale/") (failed c);
    };
    expected = {
      listen_addr = "127.0.0.1:8085";
      trusted_proxies = ["127.0.0.1/32" "::1/128"];
      tls = ["" ""];
      open = false;
      stun = true;
      limit443 = false;
      ownRegion = true;
      servers = [{url = "http://127.0.0.1:8085";}];
      assertions = [];
    };
  };

  # the entry on another machine: its address must be known, and STUN
  # needs an address of this one
  test_ingressApartRefusals = {
    expr = let
      messages = failed (behind "outside" {}).hs.config;
    in {
      address = lib.any (lib.hasInfix "no address of the entry machines outside is known") messages;
      stun = lib.any (lib.hasInfix "a proxy cannot carry STUN") messages;
      withoutRelay = lib.any (lib.hasInfix "a proxy cannot carry STUN") (failed (behind "outside" {derp.enable = false;}).hs.config);
    };
    expected = {
      address = true;
      stun = true;
      withoutRelay = false;
    };
  };
  test_ingressRefusals = {
    expr = let
      has = text: settings: lib.any (lib.hasInfix text) (failed (behind "hs" settings).hs.config);
    in {
      none = has "exactly one of tls.ingress.instance and tls.ingress.tag" {tls.ingress.instance = null;};
      both = has "exactly one of tls.ingress.instance and tls.ingress.tag" {tls.ingress.tag = "public";};
      port = has "is served on 443" {port = 8443;};
    };
    expected = {
      none = true;
      both = true;
      port = true;
    };
  };

  test_refusesNginxWithoutAcmeTerms = {
    expr = lib.any (lib.hasInfix "set security.acme.acceptTerms = true and security.acme.defaults.email") (failed
      (variant {
        tailnet.roles.server.machines.hs.settings.tls.mode = "nginx";
      }).hs.config);
    expected = true;
  };

  test_refusesNginxOffPort443 = {
    expr = lib.any (lib.hasInfix "serves on 443") (failed
      (variant {
        tailnet.roles.server.machines.hs.settings = {
          tls.mode = "nginx";
          port = 8443;
        };
      }).hs.config);
    expected = true;
  };

  test_portBelow1024BindsWithCapability = {
    expr = lib.elem "CAP_NET_BIND_SERVICE" (cfg "hs").systemd.services.headscale.serviceConfig.AmbientCapabilities;
    expected = true;
  };

  test_dns = {
    expr = {
      inherit (hsSettings.dns) magic_dns base_domain override_local_dns;
    };
    expected = {
      magic_dns = true;
      base_domain = "tail.infra.example.org";
      override_local_dns = true;
    };
  };

  test_connLimit = {
    expr = let
      fw = (cfg "hs").networking.firewall.extraCommands;
    in {
      tcp4 = lib.hasInfix "iptables -I nixos-fw -p tcp --dport 443 -m conntrack --ctstate NEW -m hashlimit" fw;
      tcp6 = lib.hasInfix "--hashlimit-srcmask 64 --hashlimit-above 30/min --hashlimit-burst 60 -j DROP" fw;
      stun = lib.hasInfix "-p udp --dport 3478 -m hashlimit" fw;
      off = !(lib.hasInfix "hashlimit" (variant {tailnet.roles.server.machines.hs.settings.connLimit.enable = false;}).hs.config.networking.firewall.extraCommands);
    };
    expected = {
      tcp4 = true;
      tcp6 = true;
      stun = true;
      off = true;
    };
  };

  # nftables: an own table that runs before the NixOS firewall's input
  test_connLimitNftables = {
    expr = let
      c = (machineVariant {hs.networking.nftables.enable = true;}).hs.config;
      t = c.networking.nftables.tables.headscale-tailnet;
    in {
      inherit (t) family;
      hook = lib.hasInfix "type filter hook input priority filter - 10; policy accept;" t.content;
      tcp6 = lib.hasInfix "tcp dport 443 ct state new meta nfproto ipv6 update @t6 { ip6 saddr & ffff:ffff:ffff:ffff:: limit rate over 30/minute burst 60 packets } counter drop" t.content;
      stun4 = lib.hasInfix "udp dport 3478 meta nfproto ipv4 update @s4 { ip saddr limit rate over 20/second burst 100 packets } counter drop" t.content;
      noIptables = !(lib.hasInfix "hashlimit" c.networking.firewall.extraCommands);
      noWarning = c.warnings == [];
    };
    expected = {
      family = "inet";
      hook = true;
      tcp6 = true;
      stun4 = true;
      noIptables = true;
      noWarning = true;
    };
  };

  # what the clan's services ask of the tailnet (D266): their tags are on
  # their machines, reach what the grants name, and nobody owns them
  test_exportedPolicy = let
    fleet = fleetWith (machines // {worker.nixpkgs.hostPlatform = "x86_64-linux";}) (lib.recursiveUpdate instances {
      prod = {
        module = {
          name = "cluster-stub";
          input = "self";
        };
        roles = {
          server.machines.hs = {};
          worker.machines = {
            worker = {};
            laptop = {};
          };
        };
      };
      tailnet.roles.client.machines.worker = {};
    });
    p = builtins.fromJSON fleet.hs.config.environment.etc."headscale/tailnet-policy.json".text;
    vars = name: lib.filterAttrs (n: _: lib.hasPrefix "headscale-" n) fleet.${name}.config.clan.core.vars.generators;
    command = lib.findFirst (package: lib.getName package == "headscale-tailnet-key") null fleet.hs.config.environment.systemPackages;
  in {
    expr = {
      inherit (p) grants;
      full = (lib.head p.acls).src;
      owners = lib.getAttrs ["tag:prod-server" "tag:prod-worker" "tag:cache"] p.tagOwners;
      route = p.autoApprovers.routes."10.42.0.0/16";
      routerKeeps = p.autoApprovers.routes."fd00:100::/56";
      # a tagged machine has a key of its own, the others share one
      worker = lib.mapAttrs (_: g: g.share) (vars "worker");
      router = lib.mapAttrs (_: g: g.share) (vars "router");
      server = lib.hasInfix "auth keys create tag:cache,tag:prod-server --expiry 1h" fleet.hs.config.systemd.services.headscale-tailnet-self-key.script;
      command = map (text: lib.hasInfix text command.text) ["worker) tags=tag:prod-worker ;;" "laptop) tags=tag:prod-worker ;;" "router)"];
    };
    expected = {
      grants = [
        {
          src = ["tag:prod-worker"];
          dst = ["tag:prod-server"];
          ip = ["tcp:6443"];
        }
      ];
      full = ["tailnet@" "home@" "tag:cache"];
      owners = {
        "tag:prod-server" = [];
        "tag:prod-worker" = [];
        "tag:cache" = ["tailnet@"];
      };
      route = ["tag:prod-worker"];
      routerKeeps = ["tailnet@" "tag:cache"];
      worker.headscale-tailnet-machine-authkey = false;
      router.headscale-tailnet-authkey = true;
      server = true;
      command = [true true false];
    };
  };

  # a power cut takes back nothing (D269)
  test_durable = {
    expr = {
      log = hsSettings.database.sqlite.write_ahead_log;
      keys = lib.any (lib.hasInfix "sync -f /var/lib/headscale") (cfg "hs").systemd.services.headscale.serviceConfig.ExecStartPost;
    };
    expected = {
      log = false;
      keys = true;
    };
  };

  test_mtu = {
    expr = {
      default = (cfg "laptop").systemd.services.tailscaled.environment.TS_DEBUG_MTU;
      set = (variant {tailnet.roles.client.machines.laptop.settings.mtu = 1280;}).laptop.config.systemd.services.tailscaled.environment.TS_DEBUG_MTU;
      queue = lib.hasInfix "KERNEL==\"tailscale0\", ATTR{tx_queue_len}=\"10000\"" (cfg "laptop").services.udev.extraRules;
    };
    expected = {
      default = "1360";
      set = "1280";
      queue = true;
    };
  };

  # relays (D267): each is a region of its own beside Headscale's
  test_relays = let
    with' = relays: variant {tailnet.roles.relay.machines = relays;};
    relay = region: {
      settings = {
        hostname = "relay-${toString region}.example.org";
        inherit region;
      };
    };
    two = with' {
      laptop = relay 900;
      router = relay 901;
    };
    has = text: config: lib.any (lib.hasInfix text) (failed config);
    s = two.hs.config.services.headscale.settings.derp;
  in {
    expr = {
      # Headscale's own relay runs only while there is no other
      own = map (derp: derp.server.enabled) [hsSettings.derp s];
      stunPort = map (config: lib.elem 3478 config.networking.firewall.allowedUDPPorts) [(cfg "hs") two.hs.config];
      inMap = s.server.add_region_to_map;
      files = lib.length s.paths;
      alone = hsSettings.derp.paths;
      verified = [
        (lib.hasInfix "-verify-client-url=http://127.0.0.1:17995/" two.laptop.config.systemd.services.headscale-tailnet-relay.serviceConfig.ExecStart)
        (lib.hasSuffix " 17995 https://hs.infra.example.org/verify" two.laptop.config.systemd.services.headscale-tailnet-relay-admission.serviceConfig.ExecStart)
      ];
      ports = lib.elem 443 two.laptop.config.networking.firewall.allowedTCPPorts && lib.elem 3478 two.laptop.config.networking.firewall.allowedUDPPorts;
      clean = lib.filter (lib.hasPrefix "headscale/") (failed two.hs.config ++ failed two.laptop.config);
      sameRegion =
        has "have the same `region`"
        (with' {
          laptop = relay 900;
          router = relay 900;
        }).hs.config;
      onServer = has "a relay is another machine" (with' {hs = relay 900;}).hs.config;
      portWithAcme = has "is checked on port 443" (with' {laptop = lib.recursiveUpdate (relay 900) {settings.port = 8443;};}).laptop.config;
    };
    expected = {
      own = [true false];
      stunPort = [true false];
      inMap = false;
      files = 1;
      alone = [];
      verified = [true true];
      ports = true;
      clean = [];
      sameRegion = true;
      onServer = true;
      portWithAcme = true;
    };
  };

  # a relay on chosen addresses (D270): one process per family, linked
  test_relayListen = let
    with' = listen:
      variant {
        tailnet.roles.relay.machines.laptop.settings = {
          hostname = "relay.example.org";
          region = 900;
          inherit listen;
        };
      };
    units = fleet: lib.filterAttrs (n: _: lib.hasPrefix "headscale-tailnet-relay" n) fleet.laptop.config.systemd.services;
    both = with' {
      ipv4 = "192.0.2.10";
      ipv6 = "2001:db8::10";
    };
    one = with' {ipv4 = "192.0.2.10";};
    start = fleet: name: (units fleet).${name}.serviceConfig.ExecStart;
  in {
    expr = {
      all = lib.attrNames (units (with' {}));
      both = lib.attrNames (units both);
      one = lib.attrNames (units one);
      v4 = lib.hasInfix "-a=192.0.2.10:443 " (start both "headscale-tailnet-relay-ipv4") && lib.hasInfix "-mesh-with=relay.example.org:443/2001:db8::10" (start both "headscale-tailnet-relay-ipv4");
      v6 = lib.hasInfix "-a=[2001:db8::10]:443 " (start both "headscale-tailnet-relay-ipv6") && lib.hasInfix "-mesh-with=relay.example.org:443/192.0.2.10" (start both "headscale-tailnet-relay-ipv6");
      oneMesh = lib.hasInfix "mesh" (start one "headscale-tailnet-relay-ipv4");
    };
    expected = {
      all = ["headscale-tailnet-relay" "headscale-tailnet-relay-admission"];
      both = ["headscale-tailnet-relay-admission" "headscale-tailnet-relay-ipv4" "headscale-tailnet-relay-ipv6"];
      one = ["headscale-tailnet-relay-admission" "headscale-tailnet-relay-ipv4"];
      v4 = true;
      v6 = true;
      oneMesh = false;
    };
  };

  # D265: any backup provider of clan-core finds the server's state, and
  # a machine that only joins has none
  test_clanState = {
    expr = {
      inherit ((cfg "hs").clan.core.state.headscale) folders;
      client = (cfg "laptop").clan.core.state ? headscale;
      jobs = lib.attrNames (cfg "hs").services.borgbackup.jobs;
    };
    expected = {
      folders = ["/var/lib/headscale-backup"];
      client = false;
      jobs = [];
    };
  };

  test_ephemeralTimeout = {
    expr = hsSettings.node.ephemeral.inactivity_timeout;
    expected = "30m";
  };

  # another fleet's machines: their tag reaches its list only, even when a
  # client of the instance carries it
  test_policyRestrictedTag = {
    expr = let
      p =
        builtins.fromJSON
        (variant {
          tailnet.roles = {
            server.machines.hs.settings.restrictedTags."tag:infra-test".reach = ["tag:cache:8080"];
            client.machines.laptop.settings.tags = ["tag:infra-test"];
          };
        }).hs.config.environment.etc."headscale/tailnet-policy.json".text;
    in {
      inherit (p) acls tagOwners;
    };
    expected = {
      acls = [
        {
          action = "accept";
          src = ["tailnet@" "home@" "tag:cache"];
          dst = ["*:*"];
        }
        {
          action = "accept";
          src = ["tag:ci"];
          dst = ["tag:cache:8080"];
        }
        {
          action = "accept";
          src = ["tag:infra-test"];
          dst = ["tag:cache:8080"];
        }
      ];
      tagOwners = {
        "tag:cache" = ["tailnet@"];
        "tag:ci" = ["tailnet@"];
        "tag:infra-test" = ["tailnet@"];
      };
    };
  };

  # a headless client: no tray, no operator rule, no GRO unit
  test_clientHeadlessDefaults = {
    expr = {
      tray = (cfg "laptop").systemd.user.services ? tailscale-systray;
      sudo = lib.any (r: lib.any (x: lib.hasInfix "--operator=" x.command) r.commands) (cfg "laptop").security.sudo.extraRules;
      gro = (cfg "laptop").systemd.services ? tailscale-gro-forwarding;
      routerGro = (cfg "router").systemd.services ? tailscale-gro-forwarding;
      trusted = lib.elem "tailscale0" (cfg "laptop").networking.firewall.trustedInterfaces;
      rpf = (cfg "laptop").networking.firewall.checkReversePath;
      retry = (cfg "laptop").systemd.services.tailscaled-autoconnect.serviceConfig.Restart;
      limit = (cfg "laptop").systemd.services.tailscaled.unitConfig.StartLimitIntervalSec;
    };
    expected = {
      tray = false;
      sudo = false;
      gro = false;
      routerGro = true;
      trusted = false;
      rpf = "loose";
      retry = "on-failure";
      limit = 0;
    };
  };

  # a desktop: the tray in every session, each normal user may make
  # itself the operator and nothing else
  test_clientDesktopTrayAndOperator = let
    c =
      (machineVariant {
        laptop = {
          services.graphical-desktop.enable = true;
          users.users = {
            alice.isNormalUser = true;
            bob.isNormalUser = true;
          };
        };
      }).laptop.config;
    unit = c.systemd.user.services.tailscale-systray;
    ts = lib.getExe' c.services.tailscale.package "tailscale";
  in {
    expr = {
      wanted = unit.wantedBy;
      pre = unit.serviceConfig.ExecStartPre;
      start = unit.serviceConfig.ExecStart;
      rules = map (r: {
        inherit (r) users;
        commands = map (x: x.command) r.commands;
      }) (lib.filter (r: lib.any (x: lib.hasInfix "--operator=" x.command) r.commands) c.security.sudo.extraRules);
    };
    expected = {
      wanted = ["graphical-session.target"];
      pre = "-/run/wrappers/bin/sudo -n ${ts} set --operator=%u";
      start = "${ts} systray";
      rules = map (u: {
        users = [u];
        commands = ["${ts} set --operator=${u}"];
      }) ["alice" "bob"];
    };
  };

  test_clientTrustInterface = {
    expr = lib.elem "tailscale0" (variant {tailnet.roles.client.machines.laptop.settings.trustInterface = true;}).laptop.config.networking.firewall.trustedInterfaces;
    expected = true;
  };

  test_splitDns = {
    expr = (variant {tailnet.roles.server.machines.hs.settings.overrideLocalDns = false;}).hs.config.services.headscale.settings.dns.override_local_dns;
    expected = false;
  };

  test_policyApprovesInstanceRoutesForInstanceUser = {
    expr = policy.autoApprovers.routes;
    expected = {
      "fd00:100::/56" = ["tailnet@" "tag:cache"];
      "10.0.0.0/16" = ["tailnet@" "tag:cache"];
    };
  };

  # CI nodes reach the cache port and nothing else; users and tagged
  # clients reach every node (specs/headscale.md §5)
  test_policyCiTagReachesCacheOnly = {
    expr = {
      inherit (policy) acls tagOwners;
    };
    expected = {
      acls = [
        {
          action = "accept";
          src = ["tailnet@" "home@" "tag:cache"];
          dst = ["*:*"];
        }
        {
          action = "accept";
          src = ["tag:ci"];
          dst = ["tag:cache:8080"];
        }
      ];
      tagOwners = {
        "tag:cache" = ["tailnet@"];
        "tag:ci" = ["tailnet@"];
      };
    };
  };

  test_policyWithoutCi = {
    expr = let
      p =
        builtins.fromJSON
        (variant {
          tailnet.roles.server.machines.hs.settings.ci.enable = false;
        }).hs.config.environment.etc."headscale/tailnet-policy.json".text;
    in {
      acls = map (a: a.src) p.acls;
      inherit (p) tagOwners;
    };
    expected = {
      acls = [["tailnet@" "home@" "tag:cache"]];
      tagOwners."tag:cache" = ["tailnet@"];
    };
  };

  # the server's own client needs no var: a key it makes at boot
  test_serverJoinsWithOwnKey = {
    expr = {
      key = (cfg "hs").services.tailscale.authKeyFile;
      generator = (cfg "hs").clan.core.vars.generators ? headscale-tailnet-authkey;
      tags = lib.hasInfix "headscale auth keys create tag:cache --expiry 1h" (cfg "hs").systemd.services.headscale-tailnet-self-key.script;
      order = lib.elem "headscale-tailnet-self-key.service" (cfg "hs").systemd.services.tailscaled-autoconnect.after;
      up = lib.any (lib.hasPrefix "--advertise-tags") (cfg "hs").services.tailscale.extraUpFlags;
    };
    expected = {
      key = "/run/headscale-tailnet/self-authkey";
      generator = false;
      tags = true;
      order = true;
      up = false;
    };
  };

  test_usersIncludeInstanceAndExtra = {
    expr = lib.hasInfix "for user in tailnet home" (cfg "hs").systemd.services.headscale-tailnet-users.script;
    expected = true;
  };

  test_noPublicRelaysByDefault = {
    expr = hsSettings.derp.urls;
    expected = [];
  };

  test_routerFlagsAndRouting = {
    expr = {
      inherit ((cfg "router").services.tailscale) useRoutingFeatures extraUpFlags;
      set = (cfg "router").services.tailscale.extraSetFlags;
    };
    expected = {
      useRoutingFeatures = "server";
      extraUpFlags = ["--login-server=https://hs.infra.example.org" "--hostname=router" "--advertise-routes=fd00:100::/56,10.0.0.0/16" "--accept-routes=false" "--accept-dns=true"];
      set = ["--advertise-routes=fd00:100::/56,10.0.0.0/16" "--accept-routes=false" "--accept-dns=true"];
    };
  };

  test_routerForwardsIntoNamedGroupsOnly = {
    expr = (cfg "router").clanServices.guards.forward.allow;
    expected = [
      {
        from = "tailscale";
        to = "fabric";
      }
    ];
  };

  test_plainClientHasNoGuards = {
    expr = {
      guards = (cfg "laptop").clanServices.guards.enable;
      routing = (cfg "laptop").services.tailscale.useRoutingFeatures;
    };
    expected = {
      guards = false;
      routing = "client";
    };
  };

  test_clientKeyIsSharedPromptedVar = {
    expr = let
      g = (cfg "laptop").clan.core.vars.generators.headscale-tailnet-authkey;
    in {
      inherit (g) share;
      inherit (g.prompts.authkey) type persist;
    };
    expected = {
      share = true;
      type = "hidden";
      persist = true;
    };
  };

  test_clientOnlyUsesLoginServerAndOwnKeyFile = {
    expr = {
      up = (cfg "outside").services.tailscale.extraUpFlags;
      key = (cfg "outside").services.tailscale.authKeyFile;
      generator = (cfg "outside").clan.core.vars.generators ? headscale-away-authkey;
    };
    expected = {
      up = ["--login-server=https://hs.elsewhere.example.org" "--hostname=outside" "--advertise-routes=" "--accept-routes=false" "--accept-dns=true"];
      key = "/run/keys/ts";
      generator = false;
    };
  };

  # no key file, no interactive login (specs/headscale.md §4)
  test_autoconnectNeedsTheKeyFile = {
    expr = (cfg "outside").systemd.services.tailscaled-autoconnect.unitConfig.ConditionPathExists;
    expected = "/run/keys/ts";
  };

  test_refusesBaseDomainAboveServer = {
    expr = lib.any (lib.hasInfix "must not be the server's host") (failed
      (variant {
        tailnet.roles.server.machines.hs.settings.baseDomain = "infra.example.org";
      }).hs.config);
    expected = true;
  };

  test_refusesForwardToWithoutRoutes = {
    expr = lib.any (lib.hasInfix "forwardTo without advertiseRoutes") (failed
      (variant {
        tailnet.roles.client.machines.laptop.settings.forwardTo = ["fabric"];
      }).laptop.config);
    expected = true;
  };

  test_refusesClientWithoutServer = {
    expr = lib.any (lib.hasInfix "no server in the instance and no loginServer") (failed
      (variant {
        away.roles.client.machines.outside.settings.loginServer = null;
      }).outside.config);
    expected = true;
  };

  # D147: the tailnet is a clan network above `internet` (2000), and a
  # machine's peer address is its MagicDNS name
  test_clanNetworkExports = {
    expr = let
      exports = exportsOf instances;
      peer = builtins.head (peerOf exports "tailnet" "laptop");
    in {
      inherit ((builtins.head (networkOf exports "tailnet"))) priority;
      inherit ((builtins.head (networkOf exports "tailnet"))) module;
      inherit (peer) hosts port user;
      server = (builtins.head (peerOf exports "tailnet" "hs")).hosts;
    };
    expected = {
      priority = 2500;
      module = "clan_lib.network.direct";
      hosts = [{plain = "laptop.tail.infra.example.org";}];
      port = 22;
      user = null;
      server = [{plain = "hs.tail.infra.example.org";}];
    };
  };

  # a client-only instance knows no MagicDNS domain: no peer, unless the
  # client names it; a client may also stay out of the network
  test_clanNetworkPeerNeedsADomain = {
    expr = let
      peers = exports: instance: machine: map (p: p.hosts) (lib.filter (p: p != null) (peerOf exports instance machine));
    in {
      clientOnly = peers (exportsOf instances) "away" "outside";
      named = peers (exportsOf (lib.recursiveUpdate instances {
        away.roles.client.machines.outside.settings.clanNetwork = {
          domain = "tail.elsewhere.example.org";
          user = "deploy";
          port = 2222;
        };
      })) "away" "outside";
      optedOut = peers (exportsOf (lib.recursiveUpdate instances {
        tailnet.roles.client.machines.laptop.settings.clanNetwork.enable = false;
      })) "tailnet" "laptop";
    };
    expected = {
      clientOnly = [];
      named = [[{plain = "outside.tail.elsewhere.example.org";}]];
      optedOut = [];
    };
  };

  test_refusesFilesWithoutCert = {
    expr = lib.any (lib.hasInfix "needs tls.certFile") (failed
      (variant {
        tailnet.roles.server.machines.hs.settings.tls.mode = "files";
      }).hs.config);
    expected = true;
  };

  # D301: with `people` nobody reaches everything but who may, a tagged
  # client reaches the machines, and the services' own rows stay. Without
  # it the policy is the one it was (test_policyCiTagReachesCacheOnly).
  test_people = let
    people = {
      super-admin = {
        users = ["ann"];
        reach = ["*"];
      };
      developer = {
        users = ["dan"];
        reach = ["machines:22" "tag:web:443"];
      };
      later = {};
    };
    with' = server: client:
      (fleetWith machines {
        tailnet = {
          inherit (instances.tailnet) module;
          roles = {
            server.machines.hs.settings = lib.recursiveUpdate (removeAttrs instances.tailnet.roles.server.machines.hs.settings ["users"] // {inherit people;}) server;
            client.machines = {
              hs.settings.tags = ["tag:cache"];
              laptop.settings = client;
            };
          };
        };
      }).hs.config;
    laptop =
      (fleetWith machines {
        tailnet = {
          inherit (instances.tailnet) module;
          roles = {
            server.machines.hs.settings = server // {inherit people;};
            client.machines.laptop.settings.user = "ann";
          };
        };
      }).laptop.config;
    config = with' {} {user = "ann";};
    p = builtins.fromJSON config.environment.etc."headscale/tailnet-policy.json".text;
    refused = text: server: client: lib.any (lib.hasInfix text) (failed (with' server client));
  in {
    expr = {
      inherit (p) acls groups tagOwners;
      served = p ? tests;
      users = lib.hasInfix "for user in tailnet dan ann; do" config.systemd.services.headscale-tailnet-users.script;
      checked = lib.any (check: lib.getName check == "headscale-tailnet-people") config.system.checks;
      unchecked = lib.any (check: lib.getName check == "headscale-tailnet-people") (cfg "hs").system.checks;
      key = lib.mapAttrs (_: g: g.share) (lib.filterAttrs (n: _: lib.hasPrefix "headscale-" n) laptop.clan.core.vars.generators);
      clean = lib.filter (lib.hasPrefix "headscale/") (failed config);
      lonely = refused "reaches nothing: laptop" {} {};
      nobody = refused "names nobody of `people`: eve" {} {user = "eve";};
      users' = refused "the users home reach nothing" {users = ["home"];} {user = "ann";};
      policy = refused "set one of them" {policy = {};} {user = "ann";};
      owner = refused "no person" {people.later.users = ["tailnet"];} {user = "ann";};
    };
    expected = {
      acls = [
        {
          action = "accept";
          src = ["group:developer"];
          dst = ["tag:cache:22" "tag:web:443"];
        }
        {
          action = "accept";
          src = ["group:super-admin"];
          dst = ["*:*"];
        }
        {
          action = "accept";
          src = ["tag:cache"];
          dst = ["tag:cache:*"];
        }
        {
          action = "accept";
          src = ["tag:ci"];
          dst = ["tag:cache:8080"];
        }
      ];
      groups = {
        "group:developer" = ["dan@"];
        "group:later" = [];
        "group:super-admin" = ["ann@"];
      };
      tagOwners = {
        "tag:cache" = ["tailnet@"];
        "tag:ci" = ["tailnet@"];
        "tag:web" = ["tailnet@"];
      };
      served = false;
      users = true;
      checked = true;
      unchecked = false;
      key.headscale-tailnet-machine-authkey = false;
      clean = [];
      lonely = true;
      nobody = true;
      users' = true;
      policy = true;
      owner = true;
    };
  };

  # D301: names found at run time take the fixed records with them, for
  # Headscale has one place for records
  test_names = let
    with' = names: (variant {tailnet.roles.server.machines.hs.settings = {inherit names;};}).hs.config;
    config = with' {api = ["hs"];};
    refused = text: names: lib.any (lib.hasInfix text) (failed (with' names));
  in {
    expr = {
      dns = lib.getAttrs ["extra_records_path"] config.services.headscale.settings.dns;
      fixed = lib.elem (config.services.headscale.settings.dns.extra_records or null) [null []];
      without = lib.elem (hsSettings.dns.extra_records_path or null) [null ""];
      unit = config.systemd.services ? headscale-tailnet-names;
      unitWithout = (cfg "hs").systemd.services ? headscale-tailnet-names;
      clean = lib.filter (lib.hasPrefix "headscale/") (failed config);
      untagged = refused "no client with a tag" {api = ["laptop"];};
      own = refused "a machine's own name" {laptop = ["hs"];};
    };
    expected = {
      dns.extra_records_path = "/var/lib/headscale/tailnet-records.json";
      fixed = true;
      without = true;
      unit = true;
      unitWithout = false;
      clean = [];
      untagged = true;
      own = true;
    };
  };
}
