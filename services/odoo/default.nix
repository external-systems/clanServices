# The `odoo` clan service (specs/odoo.md, D316): one Odoo per clan
# instance, behind an `ingress` instance. A machine may run several.
#
#   odoo-<instance>          the server: HTTP on `port`, the websocket
#                            process on `port` + 1; its start creates or
#                            updates the database first
#   odoo-<instance>-metrics  a timer, on a target of `monitoring`
#   odoo-<instance>-reset    a command: starts over
#
# User, PostgreSQL role and database have the unit's name (peer
# authentication on the socket: no database password).
{
  clanLib,
  # system -> { "19" = package; "20" = package; }
  packagesFor,
}: {lib, ...}: let
  metricsDirectory = import ../../lib/clan-metrics.nix;
in {
  _class = "clan.service";
  manifest = {
    name = "odoo";
    description = "Odoo behind an `ingress` instance: one database and one server per instance, any number of instances on a machine";
    categories = ["Office"];
    readme = builtins.readFile ./README.md;
    constraints.roles.server.maxMachines = 1;
    exports = {
      inputs = ["ingress" "netif" "node_transport" "private_network"];
      out = ["ingress_backend" "tailnet"];
    };
  };

  roles.server = {
    description = "Runs Odoo with its PostgreSQL database and asks an `ingress` instance to front it";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        hostname = mkOption {
          type = types.strMatching "[a-z0-9.-]+";
          example = "erp.example.com";
          description = "The site's name. Odoo builds the links of its mails and reports from it.";
        };
        ingress = {
          instance = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "front";
            description = "The `ingress` instance that fronts it. Exactly one of `instance` and `tag`.";
          };
          tag = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "public";
            description = "A tag an `ingress` instance carries, instead of its name.";
          };
          network = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "tailnet";
            description = "The network an entry machine on another machine comes over, by the name of its instance. Null: the one both are in, which is the clan's tailnet.";
          };
        };
        middlewares = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["office"];
          description = "Middlewares of the `ingress` instance (`middlewares.<name>`) in front of the whole site, in this order. Empty: anyone reaches the sign-in page.";
        };
        uploadSeconds = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
          example = 600;
          description = "How long one upload may take. The `ingress` instance must allow it: `limits.timeouts.read`, an evaluation error otherwise. Null: what the instance allows, 60 by default.";
        };
        version = mkOption {
          type = types.enum ["19" "20"];
          default = "20";
          description = "The Odoo series. A database stays in its series: with another one the server refuses to start and changes nothing. Updates within a series come with this repo's packages, and the next start updates every module.";
        };
        port = mkOption {
          type = types.ints.between 1024 65534;
          default = 8069;
          example = 8071;
          description = "Odoo's HTTP port; the websocket process takes the one above. Each instance of a machine needs two of its own. On loopback, or on every address when the entry is another machine (open for that machine only).";
        };
        modules = mkOption {
          type = types.listOf (types.strMatching "[a-z0-9_]+");
          default = [];
          example = ["sale_management" "crm" "l10n_us"];
          description = "Apps, by Odoo's module names, installed at the first start, or at the next one when added later. Removing one here uninstalls nothing.";
        };
        demoData = mkOption {
          type = types.bool;
          default = false;
          description = "Load Odoo's demo data when the database is created. It brings users with known passwords (`demo`): for tests only.";
        };
        language = mkOption {
          type = types.nullOr (types.strMatching "[a-z]{2,3}(_[A-Z0-9]+)?(@[a-z]+)?");
          default = null;
          example = "de_DE";
          description = "A language loaded when the database is created, beside English.";
        };
        neutralize = mkOption {
          type = types.bool;
          default = false;
          description = "For tests: turn off what reaches the outside (mail servers, payment providers, scheduled actions) when the database is created and after new `modules`. Odoo shows a banner.";
        };
        workers = mkOption {
          type = types.ints.positive;
          default = 2;
          description = "HTTP worker processes.";
        };
        memoryMax = mkOption {
          type = types.nullOr types.str;
          default = "4G";
          description = "The most memory the whole instance may take (systemd's `MemoryMax`). Over it the instance is killed and starts again, and the machine lives. Null: no limit.";
        };
        limits = {
          memorySoft = mkOption {
            type = types.ints.positive;
            default = 1536;
            description = "MiB a worker may take; over it, it is replaced after its request.";
          };
          memoryHard = mkOption {
            type = types.ints.positive;
            default = 2048;
            description = "MiB a worker may take; over it, it is killed at once.";
          };
          timeCpu = mkOption {
            type = types.ints.positive;
            default = 600;
            description = "Processor seconds one request may take.";
          };
          timeReal = mkOption {
            type = types.ints.positive;
            default = 1200;
            description = "Seconds one request may take.";
          };
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      roles,
      exports,
      mkExports,
      ...
    }: let
      unit = "odoo-${instanceName}";
      websocketPort = settings.port + 1;
      entry = import ../ingress/consumer.nix {inherit clanLib lib;} {
        inherit exports machine;
        wanted = settings.ingress;
      };
      ports = [settings.port websocketPort];
      tagged = entry.tagged unit ports;
    in {
      exports = mkExports {
        tailnet = tagged.exported;
        ingress_backend = {
          opensPorts = true;
          byTag = true;
          endpoints = let
            site = {
              hostnames = [settings.hostname];
              inherit (settings) middlewares;
              inherit (settings.ingress) instance tag network;
            };
          in {
            ${unit} =
              site
              // {
                inherit (settings) port;
                healthPath = "/web/health";
                readTimeout = settings.uploadSeconds;
                # Odoo shows the page again; a right password is a redirect
                failedLogin = {
                  path = "/web/login";
                  status = 200;
                };
              };
            "${unit}-websocket" =
              site
              // {
                path = "/websocket";
                port = websocketPort;
              };
          };
        };
      };

      nixosModule = {
        config,
        pkgs,
        ...
      }: let
        package = (packagesFor pkgs.stdenv.hostPlatform.system).${settings.version};
        odoo = lib.getExe' package "odoo";
        series = "${settings.version}.0";
        postgresql = config.services.postgresql.package;
        stateDir = "/var/lib/${unit}";
        runtimeConfig = "/run/${unit}/odoo.cfg";
        baseUrl = "https://${settings.hostname}";
        inherit (config.clan.core.vars.generators.${unit}) files;
        modules = lib.sort builtins.lessThan (lib.unique settings.modules);
        packageKey = builtins.unsafeDiscardStringContext "${package}";

        storeConfig = (pkgs.formats.ini {}).generate "${unit}.cfg" {
          options = {
            inherit (settings) workers;
            data_dir = stateDir;
            http_interface =
              if entry.others == []
              then "127.0.0.1"
              else "::";
            http_port = settings.port;
            gevent_port = websocketPort;
            db_user = unit;
            db_name = unit;
            dbfilter = "^${unit}$";
            # no database manager, by page or by RPC
            list_db = false;
            # the client's address and HTTPS, as the entry machine says
            proxy_mode = true;
            limit_memory_soft = settings.limits.memorySoft * 1024 * 1024;
            limit_memory_hard = settings.limits.memoryHard * 1024 * 1024;
            limit_time_cpu = settings.limits.timeCpu;
            limit_time_real = settings.limits.timeReal;
            max_cron_threads = 1;
            # the entry machine has the access log, and asks for the
            # health page every 2 s
            log_handler = ":INFO,werkzeug:WARNING";
          };
        };

        setBaseUrl = pkgs.writeText "${unit}-base-url.py" ''
          params = env["ir.config_parameter"].sudo()
          # Odoo 20 has a method per type
          if hasattr(params, "set_str"):
              params.set_str("web.base.url", "${baseUrl}")
              params.set_bool("web.base.url.freeze", True)
          else:
              params.set_param("web.base.url", "${baseUrl}")
              params.set_param("web.base.url.freeze", "True")
          env.cr.commit()
        '';

        # Every step may be cut off and runs again at the next start: its
        # marker is written last.
        prepare = pkgs.writeShellApplication {
          name = "${unit}-prepare";
          runtimeInputs = [pkgs.coreutils postgresql];
          text = ''
            marker() { cat "${stateDir}/.$1" 2>/dev/null || true; }
            mark() { printf '%s' "$2" > "${stateDir}/.$1"; }
            sql() { psql -v ON_ERROR_STOP=1 -qtA -d ${unit} "$@"; }
            neutralize() {
              ${
              if settings.neutralize
              then ''
                echo "neutralizing: nothing reaches the outside"
                ${odoo} neutralize --database=${unit}
              ''
              else ":"
            }
            }

            # Nothing asks for the master password: no database manager. A
            # random one, because Odoo's own default is known to everybody.
            umask 077
            {
              cat ${storeConfig}
              echo "admin_passwd = $(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
            } > ${runtimeConfig}

            found=""
            if [ "$(sql -c "SELECT to_regclass('ir_module_module') IS NOT NULL")" = t ]; then
              found=$(sql -c "SELECT latest_version FROM ir_module_module WHERE name = 'base'")
            fi
            if [ -n "$found" ] && [ "$(cut -d. -f1-2 <<< "$found")" != "${series}" ]; then
              echo "the database is of Odoo $(cut -d. -f1-2 <<< "$found") and \`version\` is ${settings.version}: a database cannot change its series here. Nothing was changed. Set \`version\` back, or start over with ${unit}-reset." >&2
              exit 1
            fi

            if [ "$(marker initialized)" != yes ]; then
              echo "creating the database: ${lib.concatStringsSep "," (["base"] ++ modules)}"
              ${odoo} --init=${lib.concatStringsSep "," (["base"] ++ modules)} --database=${unit} --stop-after-init ${lib.optionalString settings.demoData "--with-demo"} ${lib.optionalString (settings.language != null) "--load-language=${settings.language}"}
              neutralize
              mark package ${lib.escapeShellArg packageKey}
              mark modules ${lib.escapeShellArg (toString modules)}
              mark initialized yes
            fi
            if [ "$(marker package)" != ${lib.escapeShellArg packageKey} ]; then
              echo "another build of Odoo: updating every module"
              ${odoo} --update=all --database=${unit} --stop-after-init
              mark package ${lib.escapeShellArg packageKey}
            fi
            if [ "$(marker modules)" != ${lib.escapeShellArg (toString modules)} ]; then
              ${
              if modules == []
              then ":"
              else ''
                echo "installing: ${toString modules}"
                ${odoo} --init=${lib.concatStringsSep "," modules} --database=${unit} --stop-after-init
                neutralize
              ''
            }
              mark modules ${lib.escapeShellArg (toString modules)}
            fi

            # Only when the var is another one: a password changed in Odoo
            # stays.
            want=$(sha256sum < "$CREDENTIALS_DIRECTORY/admin-hash" | cut -d' ' -f1)
            if [ "$(marker admin)" != "$want" ]; then
              echo "setting the password of admin"
              # on stdin, never argv; the hash has no quote in it
              {
                printf "\\\\set hash '%s'\n" "$(cat "$CREDENTIALS_DIRECTORY/admin-hash")"
                echo "UPDATE res_users SET password = :'hash' WHERE id = (SELECT res_id FROM ir_model_data WHERE module = 'base' AND name = 'user_admin');"
              } | sql
              mark admin "$want"
            fi
            if [ "$(marker base-url)" != ${baseUrl} ]; then
              echo "links begin with ${baseUrl}"
              ${odoo} shell --database=${unit} --no-http < ${setBaseUrl}
              mark base-url ${baseUrl}
            fi
          '';
        };

        reset = pkgs.writeShellApplication {
          name = "${unit}-reset";
          runtimeInputs = [pkgs.systemd pkgs.util-linux pkgs.findutils postgresql];
          text = ''
            if [ "''${1:-}" != --yes ]; then
              echo "usage: ${unit}-reset --yes   deletes every record, user and file of ${baseUrl}" >&2
              exit 2
            fi
            systemctl stop ${unit}.service
            runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -d postgres \
              -c 'DROP DATABASE IF EXISTS "${unit}" WITH (FORCE)' \
              -c ${lib.escapeShellArg "CREATE DATABASE \"${unit}\" ${lib.concatStringsSep " " (lib.mapAttrsToList (name: value: "${name} = '${value}'") databaseOptions)}"}
            find ${stateDir} -mindepth 1 -delete
            systemctl reset-failed ${unit}.service 2>/dev/null || true
            systemctl start ${unit}.service
            echo "fresh Odoo at ${baseUrl}: user admin, the password of the clan var ${unit}/admin-password"
          '';
        };
        # as Odoo makes one
        databaseOptions = {
          OWNER = unit;
          TEMPLATE = "template0";
          ENCODING = "UTF8";
          LC_COLLATE = "C";
        };

        # The node exporter of a `monitoring` target reads them: no port.
        watched = config.services.prometheus.exporters.node.enable && lib.elem "--collector.textfile.directory=${metricsDirectory}" config.services.prometheus.exporters.node.extraFlags;
        metrics = pkgs.writeShellApplication {
          name = "${unit}-metrics";
          runtimeInputs = [pkgs.coreutils pkgs.curl pkgs.systemd postgresql];
          text = ''
            put() {
              # name, type, help, value, more labels
              if [[ ! "$4" =~ ^[0-9.]+$ ]]; then return 0; fi
              printf '# HELP %s %s\n# TYPE %s %s\n%s{odoo="${instanceName}"%s} %s\n' "$1" "$3" "$1" "$2" "$1" "''${5:-}" "$4"
            }
            sql() { PGCONNECT_TIMEOUT=5 psql -qtA -d ${unit} -c "SET statement_timeout = '5s'" -c "$1" 2>/dev/null || true; }
            property() { systemctl show -P "$1" ${unit}.service; }
            up=0
            if took=$(curl -sf --max-time 10 -o /dev/null -w '%{time_total}' http://127.0.0.1:${toString settings.port}/web/health) && [ "$(sql 'SELECT 1')" = 1 ]; then up=1; else took=; fi
            {
              put clan_odoo_up gauge "1 while Odoo and its database answer." "$up"
              put clan_odoo_info gauge "The Odoo series." 1 ',version="${settings.version}"'
              put clan_odoo_health_seconds gauge "How long the health page took." "$took"
              put clan_odoo_database_bytes gauge "Size of the database." "$(sql 'SELECT pg_database_size(current_database())')"
              put clan_odoo_files_bytes gauge "Size of the stored files." "$(du -sb ${stateDir} 2>/dev/null | cut -f1)"
              put clan_odoo_users gauge "Active internal users." "$(sql 'SELECT count(*) FROM res_users WHERE active AND NOT share')"
              put clan_odoo_failing_jobs gauge "Scheduled actions whose last runs failed." "$(sql 'SELECT count(*) FROM ir_cron WHERE active AND failure_count > 0')"
              put clan_odoo_memory_bytes gauge "Memory of the instance." "$(property MemoryCurrent)"
              put clan_odoo_restarts_total counter "Restarts after a crash since the last deliberate start." "$(property NRestarts)"
              put clan_odoo_probe_timestamp_seconds gauge "When these were read." "$(date +%s)"
            } > "$RUNTIME_DIRECTORY/metrics"
          '';
        };

        sandbox = {
          CapabilityBoundingSet = "";
          LockPersonality = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectSystem = "strict";
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK"];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          UMask = "0077";
        };
      in {
        imports = [tagged.module];

        assertions =
          map (problem: {
            inherit (problem) assertion;
            message = "odoo/${instanceName}: machine '${machine.name}': ${problem.message}";
          }) [
            {
              assertion = builtins.match "[a-z][a-z0-9-]{0,25}" instanceName != null;
              message = "the instance's name is also a user's and a database's: at most 26 of a-z, 0-9 and -, a letter first";
            }
            {
              assertion = builtins.length (builtins.attrNames (roles.server.machines or {})) == 1;
              message = "an instance is one database on one machine: make an instance for each";
            }
            {
              assertion = (settings.ingress.instance == null) != (settings.ingress.tag == null);
              message = "needs exactly one of ingress.instance and ingress.tag";
            }
            {
              assertion = entry.others == [] || config.networking.nftables.enable;
              message = "its entry is another machine: needs `networking.nftables.enable`";
            }
            {
              assertion = settings.limits.memorySoft <= settings.limits.memoryHard;
              message = "`limits.memorySoft` is over `limits.memoryHard`";
            }
          ];

        clan.core = {
          vars.generators.${unit} = {
            files = {
              admin-hash.restartUnits = ["${unit}.service"];
              # for people: `clan vars get`
              admin-password.deploy = false;
            };
            runtimeInputs = [pkgs.coreutils pkgs.openssl pkgs.python3];
            script = ''
              openssl rand -hex 12 | tr -d '\n' > "$out/admin-password"
              # as Odoo stores it (passlib's pbkdf2_sha512)
              python3 - "$out" <<'EOF'
              import base64, hashlib, os, sys

              out = sys.argv[1]
              rounds = 600000
              salt = os.urandom(16)
              with open(f"{out}/admin-password", "rb") as file:
                  digest = hashlib.pbkdf2_hmac("sha512", file.read(), salt, rounds)
              text = lambda data: base64.b64encode(data).decode().rstrip("=").replace("+", ".")
              with open(f"{out}/admin-hash", "w") as file:
                  file.write("$".join(["", "pbkdf2-sha512", str(rounds), text(salt), text(digest)]))
              EOF
            '';
          };
          # the database's dump and the files are one state
          state.${unit}.folders = [stateDir];
          postgresql = {
            enable = true;
            users.${unit} = {};
            databases.${unit} = {
              create.options = databaseOptions;
              restore.stopOnRestore = ["${unit}.service"] ++ lib.optional watched "${unit}-metrics.timer";
            };
          };
        };

        users = {
          groups.${unit} = {};
          users.${unit} = {
            isSystemUser = true;
            group = unit;
            home = stateDir;
          };
        };

        environment.systemPackages = [reset];

        networking = entry.firewall unit ports;

        systemd = {
          services =
            {
              ${unit} = {
                description = "Odoo ${instanceName} (${baseUrl})";
                wantedBy = ["multi-user.target"];
                after = ["network.target" "postgresql.target"];
                requires = ["postgresql.target"];
                path = [postgresql];
                environment = {
                  ODOO_RC = runtimeConfig;
                  HOME = stateDir;
                };
                # one that cannot start stops trying
                startLimitIntervalSec = 900;
                startLimitBurst = 4;
                serviceConfig =
                  sandbox
                  // {
                    ExecStartPre = lib.getExe prepare;
                    ExecStart = odoo;
                    Restart = "on-failure";
                    RestartSec = 10;
                    User = unit;
                    Group = unit;
                    StateDirectory = unit;
                    StateDirectoryMode = "0700";
                    RuntimeDirectory = unit;
                    RuntimeDirectoryMode = "0700";
                    LoadCredential = ["admin-hash:${files.admin-hash.path}"];
                    MemoryMax = lib.mkIf (settings.memoryMax != null) settings.memoryMax;
                    # a database with many apps takes its time
                    TimeoutStartSec = "60min";
                  };
              };
            }
            // lib.optionalAttrs watched {
              "${unit}-metrics" = {
                description = "Odoo ${instanceName}: metrics for the node exporter";
                serviceConfig =
                  sandbox
                  // {
                    Type = "oneshot";
                    User = unit;
                    Group = unit;
                    RuntimeDirectory = "${unit}-metrics";
                    ExecStart = lib.getExe metrics;
                    # the directory is root's
                    ExecStartPost = "+${pkgs.writeShellScript "${unit}-metrics-publish" ''
                      set -eu
                      ${pkgs.coreutils}/bin/install -m 0644 "$RUNTIME_DIRECTORY/metrics" ${metricsDirectory}/${unit}.prom.new
                      ${pkgs.coreutils}/bin/mv ${metricsDirectory}/${unit}.prom.new ${metricsDirectory}/${unit}.prom
                    ''}";
                    ReadWritePaths = [metricsDirectory];
                  };
              };
            };
          timers = lib.optionalAttrs watched {
            "${unit}-metrics" = {
              wantedBy = ["timers.target"];
              timerConfig = {
                OnBootSec = "30s";
                OnUnitActiveSec = "30s";
              };
            };
          };
        };
      };
    };
  };

  # What one instance cannot see: the others of the machine.
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = let
      here = lib.filterAttrs (_: i: (i.roles.server.machines or {}) ? ${machine.name}) instances;
      taken = lib.concatLists (lib.mapAttrsToList (_: i: let
          inherit (i.roles.server.machines.${machine.name}.settings) port;
        in [port (port + 1)])
        here);
      twice = lib.unique (builtins.filter (port: lib.count (other: other == port) taken > 1) taken);
    in {
      assertions = [
        {
          assertion = twice == [];
          message = "odoo: machine '${machine.name}': the instances ${lib.concatStringsSep ", " (builtins.attrNames here)} share the port ${lib.concatMapStringsSep ", " toString twice}: each takes `port` and the one above it";
        }
      ];
    };
  };
}
