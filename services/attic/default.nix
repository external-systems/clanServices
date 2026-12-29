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
  pushGen = instanceName: "attic-${instanceName}-push";
  selfGen = instanceName: "attic-${instanceName}-self-token";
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
                description = "Paths signed by these keys are not pushed: they come from upstream. A cache's key is named `<instance>-<cache>-1`.";
              };
              everyClient = mkOption {
                type = types.bool;
                default = true;
                description = "Clients that leave `caches` unset pull it. false: only clients that name it or push to it (a `dev` cache that CI never reads).";
              };
            };
          });
          default = {
            public.public = true;
            private.public = false;
          };
          example = {
            public.public = true;
            private.public = false;
            dev = {
              public = false;
              everyClient = false;
              upstreamKeyNames = ["cache.nixos.org-1" "cache-public-1" "cache-private-1"];
            };
          };
          description = "The caches. `public`: builds of public repositories. `private`: builds of private ones. A `dev` cache (D127): what dev machines build, pushed by their `attic watch-store`; no CI token reads it.";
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
        statisticsUnit = "attic-${instanceName}-statistics";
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
        # when missing, configured again at every start. At boot the
        # watch-store uploads can hold attic's SQLite database until its
        # 5 s lock timeout ("database is locked"): every step can run
        # again, so systemd retries. 20 tries fit the interval even when
        # each waits a minute for atticd: a lasting error ends as failed.
        systemd.services.${cachesUnit} = {
          description = "attic ${instanceName}: the declared caches and their keys";
          wantedBy = ["multi-user.target"];
          after = ["atticd.service"];
          requires = ["atticd.service"];
          path = [pkgs.curl pkgs.jq];
          restartTriggers = [(builtins.toJSON settings.caches)];
          startLimitIntervalSec = 1800;
          startLimitBurst = 20;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = "10s";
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

        # SQLite chooses an index by statistics that atticd never gathers.
        # Without them it finds a chunk by its state and not by its hash,
        # and reads every row for each chunk of an upload: 0.19 s each with
        # a million chunks, all requests in one queue. The limit keeps the
        # write lock to some 40 ms. atticd's connections see the result
        # when they are renewed, every half hour.
        systemd.services.${statisticsUnit} = {
          description = "attic ${instanceName}: statistics for the database's query plans";
          after = ["atticd.service"];
          # never without atticd: it creates the database
          requisite = ["atticd.service"];
          startAt = "daily";
          serviceConfig = {
            Type = "oneshot";
            # atticd's own user and directory
            DynamicUser = true;
            User = config.services.atticd.user;
            Group = config.services.atticd.group;
            StateDirectory = "atticd";
            ExecStart = "${lib.getExe pkgs.sqlite} -bail -cmd '.timeout 60000' /var/lib/atticd/server.db 'PRAGMA analysis_limit=1000; ANALYZE;'";
          };
        };
        systemd.timers.${statisticsUnit}.timerConfig = {
          Persistent = true;
          RandomizedDelaySec = "30min";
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
          description = "File holding a pull token for the private caches. null: the instance's shared clan var attic-<instance>-pull (prompted once; fill it from the server's attic-<instance>-tokens/pull-private). Unused when every chosen cache is public, or with `push`.";
        };
        push = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "dev";
          description = "A cache this machine pushes every new store path to (`attic watch-store`, D127): what it builds, and on a remote builder what it builds for others. Its token also pulls (it replaces `tokenFile`). Never a cache CI reads: CI would trust whatever a dev machine put there.";
        };
        pushTokenFile = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "File holding a token that pushes to `push` and pulls every private cache the machine reads. null: on the server, a token it mints itself (clan var attic-<instance>-self-token); elsewhere the instance's shared clan var attic-<instance>-push (prompted once; fill it from a server token such as attic-<instance>-tokens/dev).";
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
        pkgs,
        ...
      }: let
        serverName = lib.head (lib.attrNames (roles.server.machines or {}));
        server = (roles.server.machines.${serverName} or {settings = {};}).settings;
        caches = lib.unique (
          (
            if settings.caches != null
            then settings.caches
            else lib.attrNames (lib.filterAttrs (_: c: c.everyClient or true) (server.caches or {}))
          )
          ++ lib.optional pushing settings.push
        );
        private = lib.filter (c: !(server.caches.${c}.public or false)) caches;
        pushing = settings.push != null;
        onServer = roles.server.machines ? ${machine.name};
        # a pushing machine's token pulls too; on the server it mints its own
        selfToken = pushing && settings.pushTokenFile == null && onServer;
        pushTokenFile =
          if settings.pushTokenFile != null
          then settings.pushTokenFile
          else if selfToken
          then config.clan.core.vars.generators.${selfGen instanceName}.files.token.path
          else config.clan.core.vars.generators.${pushGen instanceName}.files.token.path;
        tokenFile =
          if pushing
          then pushTokenFile
          else if settings.tokenFile != null
          then settings.tokenFile
          else config.clan.core.vars.generators.${pullGen instanceName}.files.token.path;
        attic = "${pkgs.attic-client}/bin/attic";
        pushDir = "/run/attic-${instanceName}-push";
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
          {
            assertion = !pushing || !(server.caches.${settings.push}.everyClient or false);
            message = "attic/${instanceName}: client '${machine.name}' pushes to '${settings.push}', a cache every client reads; push only to a cache with everyClient = false (D127)";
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

        clan.core.vars.generators = {
          ${pullGen instanceName} = lib.mkIf (private != [] && settings.tokenFile == null && !pushing) {
            share = true;
            prompts.token = {
              description = "Pull token of the ${instanceName} caches (clan vars get <server> attic-${instanceName}-tokens/pull-private)";
              type = "hidden";
              persist = true;
            };
            files.token = {};
          };
          ${pushGen instanceName} = lib.mkIf (pushing && settings.pushTokenFile == null && !onServer) {
            share = true;
            prompts.token = {
              description = "Token of the ${instanceName} caches that pushes to ${settings.push} and pulls the private caches (clan vars get <server> attic-${instanceName}-tokens/<name>)";
              type = "hidden";
              persist = true;
            };
            files.token = {};
          };
          # the server's own client: a token from the server's secret,
          # exactly the caches it reads and the one it pushes to
          ${selfGen instanceName} = lib.mkIf selfToken {
            dependencies = [(serverGen instanceName)];
            files.token.restartUnits = ["attic-${instanceName}-netrc.service" "attic-${instanceName}-watch-store.service"];
            validation = {
              caches = lib.concatStringsSep "," caches;
              inherit (settings) push;
            };
            runtimeInputs = [pkgs.coreutils];
            script = ''
              ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=$(cat "$in"/${serverGen instanceName}/rs256)
              export ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64
              ${pkgs.attic-server}/bin/atticadm -f ${tokenConfig pkgs} make-token --sub ${lib.escapeShellArg "${instanceName}-${machine.name}"} --validity 10y \
                ${lib.escapeShellArgs (lib.concatMap (c: ["--pull" c]) caches ++ ["--push" settings.push])} > "$out"/token
            '';
          };
        };

        # Every new store path goes to the push cache as it appears.
        # attic skips paths signed by the cache's upstream keys and paths
        # the cache already holds. The token goes into the client's
        # config file, never on a command line.
        systemd.services."attic-${instanceName}-watch-store" = lib.mkIf pushing {
          description = "attic ${instanceName}: push new store paths to ${settings.push}";
          wantedBy = ["multi-user.target"];
          wants = ["network-online.target"];
          after = ["network-online.target" "nix-daemon.service" "tailscaled.service"];
          unitConfig = {
            ConditionPathExists = pushTokenFile;
            StartLimitIntervalSec = 0;
          };
          environment.XDG_CONFIG_HOME = pushDir;
          serviceConfig = {
            Restart = "always";
            RestartSec = "30s";
            RuntimeDirectory = "attic-${instanceName}-push";
            UMask = "0077";
            Nice = 10;
            IOSchedulingClass = "idle";
          };
          # Right after a first join (or at boot) the tailnet name does not
          # resolve yet: wait for the server instead of failing, so a
          # deploy does not see a failed unit. Still down after 2 min:
          # fail and let Restart retry.
          path = [pkgs.curl];
          script = ''
            for _ in $(seq 60); do
              curl -s -o /dev/null --max-time 3 ${lib.escapeShellArg server.url}/ && break
              sleep 2
            done
            mkdir -p ${pushDir}/attic
            printf 'default-server = "%s"\n[servers.%s]\nendpoint = "%s"\ntoken = "%s"\n' \
              ${lib.escapeShellArg instanceName} ${lib.escapeShellArg instanceName} ${lib.escapeShellArg server.url} "$(tr -d '\n' < ${pushTokenFile})" \
              > ${pushDir}/attic/config.toml
            exec ${attic} watch-store ${lib.escapeShellArg "${instanceName}:${settings.push}"}
          '';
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
