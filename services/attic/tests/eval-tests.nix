# nix-unit for the attic service (specs/attic.md): what each role
# renders, the vars, and the refusals.
{
  module,
  clanLib,
  lib,
  ...
}: let
  machines = lib.genAttrs ["builder" "pc" "laptop" "other"] (_: {nixpkgs.hostPlatform = "x86_64-linux";});

  instances = {
    cache = {
      module = {
        name = "attic";
        input = "self";
      };
      roles = {
        server.machines.builder.settings.url = "http://builder.tail.example.org:8080";
        client.machines = {
          pc = {};
          laptop.settings.caches = ["public"];
        };
      };
    };
  };

  fleetOf = inventoryInstances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit machines;
      modules.attic = module;
      inventory.instances = inventoryInstances;
    }).config.nixosConfigurations;
  fleet = fleetOf instances;
  cfg = name: fleet.${name}.config;
  gens = name: (cfg name).clan.core.vars.generators;

  failed = config: map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  variant = patch: fleetOf (lib.recursiveUpdate instances patch);
in {
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) (map cfg ["builder" "pc" "laptop"]);

  # the tailnet only (specs/attic.md §3)
  test_serverListensOnTheTailnetOnly = {
    expr = {
      inherit ((cfg "builder").services.atticd.settings) listen api-endpoint;
      tailnet = (cfg "builder").networking.firewall.interfaces.tailscale0.allowedTCPPorts;
      everywhere = lib.elem 8080 (cfg "builder").networking.firewall.allowedTCPPorts;
    };
    expected = {
      listen = "[::]:8080";
      api-endpoint = "http://builder.tail.example.org:8080/";
      tailnet = [8080];
      everywhere = false;
    };
  };

  # clan types validation values as scalars; `clan vars generate` reads
  # them, flake checks do not. A token's settings change → new tokens.
  test_tokensValidationIsScalar = {
    expr = lib.all builtins.isString (lib.attrValues (gens "builder").attic-cache-tokens.validation);
    expected = true;
  };

  test_serverVars = {
    expr = let
      g = gens "builder";
    in {
      server = lib.attrNames g.attic-cache-server.files;
      rs256Deployed = g.attic-cache-server.files.rs256.deploy;
      tokens = lib.mapAttrs (_: f: f.deploy) g.attic-cache-tokens.files;
      tokenDeps = g.attic-cache-tokens.dependencies;
      keys = map (c: g."attic-cache-${c}-key".files."key.pub".secret) ["public" "private"];
      mints = lib.hasInfix "--push private" g.attic-cache-tokens.script;
    };
    expected = {
      server = ["env" "rs256"];
      rs256Deployed = false;
      tokens = {
        ci-private = false;
        ci-public = false;
        pull-private = false;
      };
      tokenDeps = ["attic-cache-server"];
      keys = [false false];
      mints = true;
    };
  };

  test_cachesUnitImportsTheVarKeys = {
    expr = let
      s = (cfg "builder").systemd.services.attic-cache-caches.script;
    in {
      keypair = lib.hasInfix "Keypair" s;
      both = lib.hasInfix "cache-config/public" s && lib.hasInfix "cache-config/private" s;
    };
    expected = {
      keypair = true;
      both = true;
    };
  };

  # A locked database at boot is retried, a lasting error still ends failed.
  test_cachesUnitRetries = {
    expr = let
      u = (cfg "builder").systemd.services.attic-cache-caches;
    in {
      inherit (u.serviceConfig) Restart RestartSec;
      inherit (u) startLimitBurst startLimitIntervalSec;
    };
    expected = {
      Restart = "on-failure";
      RestartSec = "10s";
      startLimitBurst = 20;
      startLimitIntervalSec = 1800;
    };
  };

  test_clientPullsEveryCacheWithToken = {
    expr = {
      inherit ((cfg "pc").nix.settings) substituters netrc-file fallback;
      pull = (gens "pc") ? attic-cache-pull;
      share = (gens "pc").attic-cache-pull.share;
    };
    expected = {
      substituters = ["http://builder.tail.example.org:8080/private" "http://builder.tail.example.org:8080/public" "https://cache.nixos.org/"];
      netrc-file = "/run/attic-cache/netrc";
      fallback = true;
      pull = true;
      share = true;
    };
  };

  test_publicOnlyClientNeedsNoToken = {
    expr = {
      inherit ((cfg "laptop").nix.settings) substituters;
      netrc = (cfg "laptop").nix.settings ? netrc-file;
      pull = (gens "laptop") ? attic-cache-pull;
    };
    expected = {
      substituters = ["http://builder.tail.example.org:8080/public" "https://cache.nixos.org/"];
      netrc = false;
      pull = false;
    };
  };

  test_tokenFileReplacesTheVar = {
    expr = let
      c = (variant {cache.roles.client.machines.pc.settings.tokenFile = "/run/keys/attic";}).pc.config;
    in {
      pull = c.clan.core.vars.generators ? attic-cache-pull;
      netrc = lib.hasInfix "/run/keys/attic" c.systemd.services.attic-cache-netrc.script;
    };
    expected = {
      pull = false;
      netrc = true;
    };
  };

  # a dev cache (D127): only the machines that push to it read it; the
  # server's own client mints its token, the others share a prompted var
  test_devCachePushers = let
    dev = variant {
      cache.roles = {
        server.machines.builder.settings.caches = {
          public.public = true;
          private.public = false;
          dev = {
            public = false;
            everyClient = false;
          };
        };
        client.machines = {
          builder.settings.push = "dev";
          pc.settings.push = "dev";
        };
      };
    };
    b = dev.builder.config;
    p = dev.pc.config;
  in {
    expr = {
      pcSubs = p.nix.settings.substituters;
      laptopSubs = dev.laptop.config.nix.settings.substituters;
      pcVar = p.clan.core.vars.generators.attic-cache-push.share;
      pcNoPull = !(p.clan.core.vars.generators ? attic-cache-pull);
      # the netrc and watch-store read the push var (no secrets backend
      # here: every secret path is /no-such-path)
      pcNetrc = p.systemd.services.attic-cache-netrc.unitConfig.ConditionPathExists == p.systemd.services.attic-cache-watch-store.unitConfig.ConditionPathExists;
      pcWatch = lib.hasInfix "watch-store cache:dev" p.systemd.services.attic-cache-watch-store.script;
      builderSelf = b.clan.core.vars.generators.attic-cache-self-token.dependencies;
      builderNoPrompt = !(b.clan.core.vars.generators ? attic-cache-push);
      builderScopes = lib.hasInfix "--pull private --pull public --pull dev --push dev" b.clan.core.vars.generators.attic-cache-self-token.script;
      noTokenOnArgv = !(lib.hasInfix "attic login" p.systemd.services.attic-cache-watch-store.script);
      waitsForServer = lib.hasInfix "curl -s -o /dev/null --max-time 3 http://builder.tail.example.org:8080/" p.systemd.services.attic-cache-watch-store.script;
    };
    expected = {
      pcSubs = ["http://builder.tail.example.org:8080/private" "http://builder.tail.example.org:8080/public" "http://builder.tail.example.org:8080/dev" "https://cache.nixos.org/"];
      laptopSubs = ["http://builder.tail.example.org:8080/public" "https://cache.nixos.org/"];
      pcVar = true;
      pcNoPull = true;
      pcNetrc = true;
      pcWatch = true;
      builderSelf = ["attic-cache-server"];
      builderNoPrompt = true;
      builderScopes = true;
      noTokenOnArgv = true;
      waitsForServer = true;
    };
  };

  test_refusesPushToEveryClientCache = {
    expr =
      lib.any (lib.hasInfix "a cache every client reads") (failed
        (variant {cache.roles.client.machines.pc.settings.push = "public";}).pc.config);
    expected = true;
  };

  test_refusesUnknownCache = {
    expr =
      lib.any (lib.hasInfix "names a cache the server does not have") (failed
        (variant {cache.roles.client.machines.laptop.settings.caches = ["nope"];}).laptop.config);
    expected = true;
  };

  test_refusesTwoServersOnOneMachine = {
    expr = lib.any (lib.hasInfix "one atticd per machine") (failed
      (fleetOf (instances
        // {
          second = {
            module = {
              name = "attic";
              input = "self";
            };
            roles.server.machines.builder.settings.url = "http://builder.tail.example.org:8081";
          };
        })).builder.config);
    expected = true;
  };
}
