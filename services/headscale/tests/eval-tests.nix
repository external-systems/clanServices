# nix-unit for the headscale service (specs/headscale.md): what each role
# renders, the generated policy, the guards pairs and the refusals.
{
  module,
  clanLib,
  lib,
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

  fleetOf = inventoryInstances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit machines;
      modules.headscale = module;
      inventory.instances = inventoryInstances;
    }).config.nixosConfigurations;
  fleet = fleetOf instances;
  cfg = name: fleet.${name}.config;
  hsSettings = (cfg "hs").services.headscale.settings;
  policy = builtins.fromJSON (cfg "hs").environment.etc."headscale/tailnet-policy.json".text;

  failed = config: map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  # the fleet with one instance's settings patched
  variant = patch: fleetOf (lib.recursiveUpdate instances patch);
in {
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map cfg ["hs" "router" "laptop" "outside"]);

  test_serverServesTlsItself = {
    expr = {
      inherit (hsSettings) listen_addr tls_letsencrypt_hostname tls_letsencrypt_challenge_type;
      nginx = (cfg "hs").services.nginx.enable;
      tcp = lib.elem 443 (cfg "hs").networking.firewall.allowedTCPPorts;
      stun = lib.elem 3478 (cfg "hs").networking.firewall.allowedUDPPorts;
    };
    expected = {
      listen_addr = "[::]:443";
      tls_letsencrypt_hostname = "hs.infra.example.org";
      tls_letsencrypt_challenge_type = "TLS-ALPN-01";
      nginx = false;
      tcp = true;
      stun = true;
    };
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
      tags = lib.hasInfix "--tags tag:cache" (cfg "hs").systemd.services.headscale-tailnet-self-key.script;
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

  test_refusesFilesWithoutCert = {
    expr = lib.any (lib.hasInfix "needs tls.certFile") (failed
      (variant {
        tailnet.roles.server.machines.hs.settings.tls.mode = "files";
      }).hs.config);
    expected = true;
  };
}
