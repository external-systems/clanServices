# The `attic` clan service (specs/attic.md, D122): a Nix binary cache
# (attic) that only the tailnet reaches, and the machines that pull
# from it. The server listens on the Tailscale link alone; CI runners
# join the tailnet with the headscale service's CI tag, which reaches the
# cache port and nothing else (D121).
#
# Every key is a clan var: the server's token secret, one signing key per
# cache (imported into attic, so clients pin it at evaluation), and the
# tokens the owner hands to CI and to the clients.
{clanLib, ...}: let
  hostOf = url: let
    m = builtins.match "https?://([^/:]+).*" url;
  in
    if m == null
    then null
    else builtins.head m;
  serverGen = instanceName: "attic-${instanceName}-server";
  tokensGen = instanceName: "attic-${instanceName}-tokens";
  keyGen = instanceName: cache: "attic-${instanceName}-${cache}-key";
  pullGen = instanceName: "attic-${instanceName}-pull";
  # `atticadm make-token` reads the token secret from the environment;
  # the database and storage it never opens
  tokenConfig = pkgs:
    pkgs.writeText "atticadm.toml" ''
      [database]
      url = "sqlite:///nonexistent?mode=ro"
      [storage]
      type = "local"
      path = "/nonexistent"
      [chunking]
      nar-size-threshold = 65536
      min-size = 16384
      avg-size = 65536
      max-size = 262144
    '';
in {
  _class = "clan.service";
  manifest = {
    name = "attic";
    description = "A Nix binary cache (attic) behind the tailnet: one server, clients that pull, tokens for CI";
    readme = builtins.readFile ./README.md;
    categories = ["System"];
    constraints.roles.server.maxMachines = 1;
  };

  roles.server = {
    description = "Runs atticd, its caches and their signing keys, on the Tailscale link only";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        url = mkOption {
          type = types.strMatching "https?://[^/]+";
          example = "http://euc-hel-0.tail.example.org:8080";
          description = "The URL clients and CI reach the server at, over the tailnet (its MagicDNS name and `port`; no trailing slash).";
        };
        port = mkOption {
          type = types.port;
          default = 8080;
          description = "Port atticd listens on. The headscale service's CI tag reaches 8080 by default.";
        };
        interface = mkOption {
          type = types.str;
          default = "tailscale0";
          description = "The only link the port opens on.";
        };
        retention = mkOption {
          type = types.str;
          default = "30 days";
          description = "Garbage collection: an object nobody pushed or pulled for this long is deleted.";
        };
        caches = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              public = mkOption {
                type = types.bool;
                description = "Pull without a token. Only the tailnet reaches the server either way.";
              };
              priority = mkOption {
                type = types.int;
                default = 41;
                description = "Substituter priority (lower wins; cache.nixos.org is 40).";
              };
              upstreamKeyNames = mkOption {
                type = types.listOf types.str;
                default = ["cache.nixos.org-1"];
                description = "Paths signed by these keys are not pushed: they come from upstream.";
              };
            };
          });
          default = {
            public.public = true;
            private.public = false;
          };
          description = "The caches. `public`: builds of public repositories. `private`: builds of private ones.";
        };
        tokens = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              pull = mkOption {
                type = types.listOf types.str;
                default = [];
                description = "Caches (patterns) the token may pull from.";
              };
              push = mkOption {
                type = types.listOf types.str;
                default = [];
                description = "Caches (patterns) the token may push to.";
              };
              validity = mkOption {
                type = types.str;
                default = "1y";
                description = "How long the token is valid. A change regenerates every token.";
              };
            };
          });
          default = {
            ci-public = {
              pull = ["public"];
              push = ["public"];
            };
            ci-private = {
              pull = ["public" "private"];
              push = ["private"];
            };
            pull-private.pull = ["public" "private"];
          };
          description = "Tokens minted from the server's secret into the clan var attic-<instance>-tokens (never deployed): the owner hands them to CI and to the clients' pull var.";
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      ...
    }: {
      nixosModule = {
        config,
        lib,
        pkgs,
        ...
      }: let
        inherit (config.clan.core.vars) generators;
        port = toString settings.port;
        local = "http://127.0.0.1:${port}";
        cachesUnit = "attic-${instanceName}-caches";
        atticadm = "${pkgs.attic-server}/bin/atticadm -f ${tokenConfig pkgs}";
        cacheJson = c:
          builtins.toJSON {
            is_public = c.public;
            store_dir = "/nix/store";
            inherit (c) priority;
            upstream_cache_key_names = c.upstreamKeyNames;
          };
        tokenArgs = t:
          lib.escapeShellArgs (lib.concatMap (c: ["--pull" c]) t.pull ++ lib.concatMap (c: ["--push" c]) t.push);
      in {
        services.atticd = {
          enable = true;
          environmentFile = generators.${serverGen instanceName}.files.env.path;
          settings = {
            listen = "[::]:${port}";
            api-endpoint = "${settings.url}/";
            garbage-collection = {
              interval = "12 hours";
              default-retention-period = settings.retention;
            };
          };
        };

        # the tailnet only: no other link opens the port
        networking.firewall.interfaces.${settings.interface}.allowedTCPPorts = [settings.port];

        clan.core.vars.generators =
          {
            ${serverGen instanceName} = {
              files = {
                env.restartUnits = ["atticd.service"];
                # the token generator reads it; the server needs `env` only
                rs256.deploy = false;
              };
              runtimeInputs = [pkgs.openssl pkgs.coreutils];
              script = ''
                openssl genrsa -traditional 4096 2>/dev/null | base64 -w0 > "$out"/rs256
                printf 'ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=%s\n' "$(cat "$out"/rs256)" > "$out"/env
              '';
            };

            ${tokensGen instanceName} = {
              dependencies = [(serverGen instanceName)];
              # operator-only: handed to CI and to the clients' pull var
              files = lib.mapAttrs (_: _: {deploy = false;}) settings.tokens;
              # clan wants scalar values here: one JSON string per token.
              validation = lib.mapAttrs (_: builtins.toJSON) settings.tokens;
              runtimeInputs = [pkgs.coreutils];
              script = ''
                ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=$(cat "$in"/${serverGen instanceName}/rs256)
                export ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64
                ${lib.concatStrings (lib.mapAttrsToList (name: t: ''
                    ${atticadm} make-token --sub ${lib.escapeShellArg "${instanceName}-${name}"} --validity ${lib.escapeShellArg t.validity} ${tokenArgs t} > "$out"/${name}
                  '')
                  settings.tokens)}
              '';
            };
          }
          // lib.mapAttrs' (cache: _:
            lib.nameValuePair (keyGen instanceName cache) {
              files = {
                key.restartUnits = ["${cachesUnit}.service"];
                "key.pub".secret = false;
              };
              runtimeInputs = [pkgs.nix];
              script = ''
                nix-store --generate-binary-cache-key ${instanceName}-${cache}-1 "$out"/key "$out"/key.pub
              '';
            })
          settings.caches;

        # The caches as declared, each with its var's signing key: created
        # when missing, configured again at every start.
        systemd.services.${cachesUnit} = {
          description = "attic ${instanceName}: the declared caches and their keys";
          wantedBy = ["multi-user.target"];
          after = ["atticd.service"];
          requires = ["atticd.service"];
          path = [pkgs.curl pkgs.jq];
          restartTriggers = [(builtins.toJSON settings.caches)];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            EnvironmentFile = generators.${serverGen instanceName}.files.env.path;
          };
          script = ''
            for _ in $(seq 60); do curl -s -o /dev/null ${local}/ && break; sleep 1; done
            token=$(${atticadm} make-token --sub ${instanceName}-caches --validity 10m \
              --pull '*' --create-cache '*' --configure-cache '*' --configure-cache-retention '*')
            api() { curl -sS -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "$@"; }
            ${lib.concatStrings (lib.mapAttrsToList (name: c: ''
                body=$(jq -nc --rawfile k ${generators.${keyGen instanceName name}.files.key.path} --argjson c ${lib.escapeShellArg (cacheJson c)} '$c + {keypair: {Keypair: ($k | rtrimstr("\n"))}}')
                code=$(api -o /dev/null -w '%{http_code}' ${local}/_api/v1/cache-config/${name})
                if [ "$code" = 200 ]; then
                  api -f -X PATCH -d "$body" ${local}/_api/v1/cache-config/${name} >/dev/null
                else
                  api -f -X POST -d "$body" ${local}/_api/v1/cache-config/${name} >/dev/null
                fi
                api -f -X PATCH -d '{"retention_period": "Global"}' ${local}/_api/v1/cache-config/${name} >/dev/null
              '')
              settings.caches)}
          '';
        };

        environment.systemPackages = [pkgs.attic-client];
      };
    };
  };

  roles.client = {
    description = "Pulls from the instance's caches over the tailnet";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        caches = mkOption {
          type = types.nullOr (types.listOf types.str);
          default = null;
          description = "Caches to pull from. null: every cache of the server.";
        };
        tokenFile = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "File holding a pull token for the private caches. null: the instance's shared clan var attic-<instance>-pull (prompted once; fill it from the server's attic-<instance>-tokens/pull-private). Unused when every chosen cache is public.";
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      roles,
      ...
    }: {
      nixosModule = {
        config,
        lib,
        ...
      }: let
        serverName = lib.head (lib.attrNames (roles.server.machines or {}));
        server = (roles.server.machines.${serverName} or {settings = {};}).settings;
        caches =
          if settings.caches != null
          then settings.caches
          else lib.attrNames (server.caches or {});
        private = lib.filter (c: !(server.caches.${c}.public or false)) caches;
        tokenFile =
          if settings.tokenFile != null
          then settings.tokenFile
          else config.clan.core.vars.generators.${pullGen instanceName}.files.token.path;
        keys = lib.filter (k: k != null) (map (c:
          clanLib.getPublicValue {
            flake = config.clan.core.settings.directory;
            machine = serverName;
            generator = keyGen instanceName c;
            file = "key.pub";
            default = null;
          })
        caches);
        netrc = "/run/attic-${instanceName}/netrc";
      in {
        assertions = [
          {
            assertion = roles.server.machines or {} != {};
            message = "attic/${instanceName}: client '${machine.name}' has no server in the instance";
          }
          {
            assertion = lib.all (c: server.caches or {} ? ${c}) caches;
            message = "attic/${instanceName}: client '${machine.name}' names a cache the server does not have";
          }
        ];

        nix.settings =
          {
            substituters = map (c: "${server.url}/${c}") caches;
            trusted-public-keys = map lib.trim keys;
            # off the tailnet the cache is gone: give up fast, build instead
            connect-timeout = lib.mkDefault 5;
            fallback = lib.mkDefault true;
          }
          // lib.optionalAttrs (private != []) {netrc-file = netrc;};

        clan.core.vars.generators.${pullGen instanceName} = lib.mkIf (private != [] && settings.tokenFile == null) {
          share = true;
          prompts.token = {
            description = "Pull token of the ${instanceName} caches (clan vars get <server> attic-${instanceName}-tokens/pull-private)";
            type = "hidden";
            persist = true;
          };
          files.token = {};
        };

        # nix reads the netrc at every download: no daemon restart
        systemd.services."attic-${instanceName}-netrc" = lib.mkIf (private != []) {
          description = "attic ${instanceName}: the pull token for nix";
          wantedBy = ["multi-user.target"];
          before = ["nix-daemon.service"];
          unitConfig.ConditionPathExists = tokenFile;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            RuntimeDirectory = "attic-${instanceName}";
            RuntimeDirectoryPreserve = true;
            UMask = "0077";
          };
          script = ''
            printf 'machine %s\npassword %s\n' ${lib.escapeShellArg (hostOf server.url)} "$(tr -d '\n' < ${tokenFile})" > ${netrc}
          '';
        };
      };
    };
  };

  # atticd and nix's netrc are machine-wide: one of each per machine
  perMachine = {
    machine,
    instances,
    ...
  }: {
    nixosModule = {lib, ...}: let
      holding = role: lib.attrNames (lib.filterAttrs (_: i: i.roles ? ${role} && i.roles.${role}.machines ? ${machine.name}) instances);
    in {
      assertions = [
        {
          assertion = lib.length (holding "server") <= 1;
          message = "attic: machine '${machine.name}' is the server of more than one instance (${lib.concatStringsSep ", " (holding "server")}); one atticd per machine";
        }
        {
          assertion = lib.length (holding "client") <= 1;
          message = "attic: machine '${machine.name}' is a client of more than one instance (${lib.concatStringsSep ", " (holding "client")}); one netrc per machine";
        }
      ];
    };
  };
}
