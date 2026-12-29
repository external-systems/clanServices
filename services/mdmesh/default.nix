# The `mdmesh` clan service (specs/mdmesh.md, D212): MDMesh
# (github.com/MDMesh-app/MDMesh, an Android device manager) for tests
# and demos, behind an `ingress` instance. Upstream's signed images in
# its "behind your own proxy" mode (docker-compose.yml +
# docker-compose.proxy.yml): one container per compose service on one
# network, under the names upstream's edge and server expect.
#
#   mdmesh-postgres    alias postgres    volume mdmesh-pgdata
#   mdmesh-server      alias server      the API (Tomcat), volume mdmesh-data
#   mdmesh-supervisor  alias supervisor  the mirror of the agent's APK
#   mdmesh-web                           MDMesh's own edge, the one published port
#
# Left out on purpose: the supervisor's one-click updates (no container
# socket; an update is a new image here), Cloudflare Tunnel, SMTP.
{clanLib, ...}: let
  containers = ["postgres" "server" "supervisor" "web"];
  volumes = ["mdmesh-pgdata" "mdmesh-data" "mdmesh-caddy-data" "mdmesh-caddy-config" "mdmesh-backups"];
  bridge = "mdmesh0";
  # What the agent of 0.6 calls (its AgentClient and WakeSocket) and
  # downloads. Read them again at every update of the images.
  devicePaths = {
    api = "/rest/public/agent/";
    wake = "/agent/ws/";
    files = "/files/";
    agent = "/update/agent.apk";
  };
in {
  _class = "clan.service";
  manifest = {
    name = "mdmesh";
    description = "MDMesh, an Android device manager, for tests and demos: upstream's containers behind an `ingress` instance, no backups";
    categories = ["System"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["ingress" "netif" "node_transport" "private_network"];
      out = ["ingress_backend"];
    };
  };

  roles.server = {
    description = "Runs MDMesh's containers and asks an `ingress` instance to front them";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        hostname = mkOption {
          type = types.strMatching "[a-z0-9.-]+";
          example = "mdm.example.com";
          description = "The console's and the device API's name. Enrolled devices keep it: a change breaks them.";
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
            example = "home";
            description = "The network an entry machine on another machine comes over, by the name of its instance: a `site`, a fabric, a VPN. Null: the one both are in.";
          };
        };
        console.middlewares = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["home"];
          description = "Middlewares of the `ingress` instance (`middlewares.<name>`) in front of the console, its sign-in and the whole admin API. What enrolled devices need passes none of them: their API and wake socket, the hosted files, the agent's APK, and `apks.directory`. Empty: the console is as public as the rest.";
        };
        port = mkOption {
          type = types.port;
          default = 8090;
          description = "The published port of MDMesh's edge: on loopback, or on every address when the entry is another machine (open for that machine only).";
        };
        uploadSeconds = mkOption {
          type = types.ints.positive;
          default = 1800;
          description = "How long one upload (an APK, up to 500 MB) may take. The `ingress` instance must allow it: `limits.timeouts.read`, an evaluation error otherwise.";
        };
        apks = {
          directory = mkOption {
            type = types.nullOr (types.strMatching "/.+");
            default = null;
            example = "/etc/mdmesh/apks";
            description = "A directory on the machine whose files are served at `https://<hostname>/apks/<file>`, for the console's \"Use a link\". Anyone who knows a name can download it; there is no listing. Null: off.";
          };
          port = mkOption {
            type = types.port;
            default = 8091;
            description = "The port of the server of `apks.directory`, open like `port`.";
          };
        };
        version = mkOption {
          type = types.str;
          default = "0.6.5";
          description = "The release the images are. The seed's SQL is of the same release and pinned in the service: change it with `images` by an update of the service.";
        };
        images = mkOption {
          type = types.attrsOf types.str;
          default = {
            postgres = "docker.io/library/postgres:18.7-trixie@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328";
            server = "ghcr.io/mdmesh-app/mdmesh-server:0.6.5@sha256:e70960411dcb7f375da3215dbeef7d5ebf5cbc4e2153c94c35e014d6c3aa1d43";
            supervisor = "ghcr.io/mdmesh-app/mdmesh-supervisor:0.6.5@sha256:aeaccd448c04336223b20241dba8fa52a14aeb37699048bd1174196f2436223c";
            web = "ghcr.io/mdmesh-app/mdmesh-web:0.6.5@sha256:db7b71dcaab0d6dcc99fae604af6f6ce4d32094f849ffaebc497c573f267a7f2";
          };
          description = "The image of each part, by digest.";
        };
        javaOptions = mkOption {
          type = types.str;
          default = "";
          example = "-Xmx1g";
          description = "Extra JVM options of the server.";
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      exports,
      mkExports,
      ...
    }: {
      exports = mkExports {
        ingress_backend = {
          opensPorts = true;
          endpoints = let
            site = {
              hostnames = [settings.hostname];
              inherit (settings) port;
              inherit (settings.ingress) instance tag network;
              healthPath = "/healthz";
            };
          in
            {
              "mdmesh-${instanceName}" =
                site
                // {
                  inherit (settings.console) middlewares;
                  readTimeout = settings.uploadSeconds;
                };
            }
            # The device's side stays open. Named one by one: a path nobody
            # thought of is the console's, and closed.
            // (
              if settings.console.middlewares == []
              then {}
              else
                builtins.listToAttrs (map (name: {
                  name = "mdmesh-${instanceName}-device-${name}";
                  value = site // {path = devicePaths.${name};};
                }) (builtins.attrNames devicePaths))
            )
            // (
              if settings.apks.directory == null
              then {}
              else {
                "mdmesh-${instanceName}-apks" = {
                  hostnames = [settings.hostname];
                  path = "/apks/";
                  inherit (settings.apks) port;
                  inherit (settings.ingress) instance tag network;
                };
              }
            );
        };
      };

      nixosModule = {
        config,
        lib,
        pkgs,
        ...
      }: let
        entry = import ../ingress/consumer.nix {inherit clanLib lib;} {
          inherit exports machine;
          wanted = settings.ingress;
        };
        apart = entry.others != [];
        serveApks = settings.apks.directory != null;
        listen =
          if apart
          then "0.0.0.0"
          else "127.0.0.1";
        baseUrl = "https://${settings.hostname}";
        inherit (config.virtualisation.oci-containers) backend;
        docker = backend == "docker";
        cli = lib.getExe (
          if docker
          then config.virtualisation.docker.package
          else config.virtualisation.podman.package
        );
        generator = "mdmesh-${instanceName}";
        inherit (config.clan.core.vars.generators.${generator}) files;
        unitOf = name: config.virtualisation.oci-containers.containers."mdmesh-${name}".serviceName;
        units = map (name: "${unitOf name}.service") containers;

        # Upstream's setup.sh seeds a new database with these.
        sqlOf = file: hash:
          pkgs.fetchurl {
            url = "https://raw.githubusercontent.com/MDMesh-app/MDMesh/v0.6.5/install/sql/${file}";
            inherit hash;
          };
        init = sqlOf "hmdm_init.en.sql" "sha256-aNg/PMc7pliCi06FeVEbsnqj63Jrf5HGmC3tLSEy6mU=";
        postSeed = sqlOf "post_seed.sql" "sha256-6lWy2fP8tqXeWVH/7SoJ9L2zKpYqUB0dRqsog2/dD6w=";

        common = alias: {
          networks = ["mdmesh"];
          extraOptions =
            lib.optional (alias != null) "--network-alias=${alias}"
            # podman copies the host's /etc/hosts, where a machine named
            # `server` would hide the alias
            ++ lib.optional (!docker) "--no-hosts";
        };

        network = pkgs.writeShellApplication {
          name = "mdmesh-network";
          text = ''
            ${cli} network inspect mdmesh >/dev/null 2>&1 || ${cli} network create ${
              if docker
              then "--opt com.docker.network.bridge.name=${bridge}"
              else "--interface-name ${bridge}"
            } mdmesh
          '';
        };

        seed = pkgs.writeShellApplication {
          name = "mdmesh-seed";
          runtimeInputs = [pkgs.coreutils pkgs.gnused pkgs.openssl];
          text = ''
            psql() { ${cli} exec -i mdmesh-postgres psql -U mdmesh -d mdmesh -v ON_ERROR_STOP=1 -qAt "$@"; }

            # The server writes this file when its own start is over.
            for _ in $(seq 600); do
              ${cli} exec mdmesh-server test -s /opt/mdmesh/initialized.txt 2>/dev/null && break
              sleep 1
            done
            result=$(${cli} exec mdmesh-server cat /opt/mdmesh/initialized.txt 2>/dev/null || true)
            if [ "$result" != OK ]; then
              echo "the server did not start: initialized.txt says: ''${result:-nothing}" >&2
              exit 1
            fi

            # Only the seed writes the settings row.
            state=$(psql -c "SELECT (SELECT count(*) FROM settings)||'/'||(SELECT count(*) FROM devices)" | tr -d '[:space:]')
            case "$state" in
              0/0)
                echo "new database: seeding settings and admin"
                sed 's/_ADMIN_EMAIL_/admin@${settings.hostname}/g' ${init} | psql --single-transaction
                # On stdin, never argv. Both are hex: plain quotes are safe.
                {
                  printf "\\\\set h '%s'\n\\\\set t '%s'\n" "$(cat ${files.admin-hash.path})" "$(openssl rand -hex 16)"
                  echo "UPDATE users SET password=:'h', passwordreset=true, passwordresettoken=:'t' WHERE login='admin';"
                } | psql
                ;;
              0/*)
                echo "the database has devices but no settings row: not seeding (mdmesh-reset starts over)" >&2
                exit 1
                ;;
              *) echo "database already seeded" ;;
            esac
            psql < ${postSeed}
          '';
        };

        reset = pkgs.writeShellApplication {
          name = "mdmesh-reset";
          runtimeInputs = [pkgs.systemd];
          text = ''
            if [ "''${1:-}" != --yes ]; then
              echo "usage: mdmesh-reset --yes   deletes every MDMesh device, user and file on this machine" >&2
              exit 2
            fi
            systemctl stop mdmesh-seed.service ${lib.concatStringsSep " " units}
            ${cli} volume rm -f ${lib.concatStringsSep " " volumes}
            systemctl start ${lib.concatStringsSep " " units} mdmesh-seed.service
            echo "fresh MDMesh at ${baseUrl}: user admin, the password of the clan var ${generator}/admin-password"
          '';
        };

        apkServer = pkgs.writeText "mdmesh-apks.Caddyfile" ''
          {
            admin off
            auto_https off
            persist_config off
          }
          http://:${toString settings.apks.port} {
            bind ${listen}
            handle_path /apks/* {
              root * ${settings.apks.directory}
              @apk path *.apk
              header @apk Content-Type application/vnd.android.package-archive
              # a new build keeps its file name
              header Cache-Control no-cache
              file_server
            }
            handle {
              respond 404
            }
          }
        '';
      in {
        imports = [../../lib/ownership.nix];

        # Podman makes this bridge, not netif: a reapply would delete it.
        clanServices.networking.owners.mdmesh.interfaces = ["^${bridge}"];

        assertions = [
          {
            assertion = (settings.ingress.instance == null) != (settings.ingress.tag == null);
            message = "mdmesh/${instanceName}: machine '${machine.name}': needs exactly one of ingress.instance and ingress.tag";
          }
          {
            assertion = lib.all (name: settings.images ? ${name}) containers;
            message = "mdmesh/${instanceName}: machine '${machine.name}': `images` needs one for each of ${lib.concatStringsSep ", " containers}";
          }
          {
            # MDMesh's edge believes one kind of proxy: this machine, or
            # addresses elsewhere
            assertion = !(apart && lib.elem machine.name entry.entryMachines);
            message = "mdmesh/${instanceName}: machine '${machine.name}': it is an entry machine of its own `ingress` instance beside others (${lib.concatStringsSep ", " entry.others}); MDMesh's edge cannot believe both: front it from this machine alone, or from the others alone";
          }
          {
            assertion = !apart || config.networking.nftables.enable;
            message = "mdmesh/${instanceName}: machine '${machine.name}': its entry is another machine: needs `networking.nftables.enable`";
          }
          {
            assertion = !apart || entry.proxies != [];
            message = "mdmesh/${instanceName}: machine '${machine.name}': no address of the entry machines ${lib.concatStringsSep ", " entry.others} is known, so their forwarded client addresses cannot be believed: put them in a `site` with this machine";
          }
        ];

        clan.core.vars.generators.${generator} = {
          files = {
            environment = {};
            admin-hash = {};
            # for people: `clan vars get`; MDMesh asks for a new one at
            # the first login
            admin-password.deploy = false;
          };
          runtimeInputs = [pkgs.coreutils pkgs.openssl];
          script = ''
            db="$(openssl rand -hex 24)"
            printf 'DB_PASSWORD=%s\nPOSTGRES_PASSWORD=%s\nHASH_SECRET=%s\n' \
              "$db" "$db" "$(openssl rand -hex 24)" > "$out/environment"
            password="$(openssl rand -hex 12)"
            printf %s "$password" > "$out/admin-password"
            # as MDMesh stores it: sha1(upper(md5(password)) + its salt)
            md5="$(printf %s "$password" | md5sum | cut -d' ' -f1 | tr a-f A-F)"
            printf %s%s "$md5" 5YdSYHyg2U | sha1sum | cut -d' ' -f1 | tr -d '\n' > "$out/admin-hash"
          '';
        };

        environment.systemPackages = [reset];

        # The containers' names are answered on the bridge.
        networking = lib.mkMerge [
          (entry.firewall "mdmesh-${instanceName}" ([settings.port] ++ lib.optional serveApks settings.apks.port))
          {
            firewall.interfaces.${bridge} = {
              allowedUDPPorts = [53];
              allowedTCPPorts = [53];
            };
          }
        ];

        virtualisation.oci-containers.containers = {
          mdmesh-postgres =
            common "postgres"
            // {
              image = settings.images.postgres;
              environment = {
                POSTGRES_DB = "mdmesh";
                POSTGRES_USER = "mdmesh";
              };
              environmentFiles = [files.environment.path];
              volumes = ["mdmesh-pgdata:/var/lib/postgresql"];
            };
          mdmesh-server =
            common "server"
            // {
              image = settings.images.server;
              dependsOn = ["mdmesh-postgres"];
              environment = {
                DB_HOST = "postgres";
                DB_PORT = "5432";
                DB_NAME = "mdmesh";
                DB_USER = "mdmesh";
                BASE_URL = baseUrl;
                SECURE_ENROLLMENT = "0";
                LEGACY_DEVICE_API = "0";
                JAVA_OPTS = settings.javaOptions;
              };
              environmentFiles = [files.environment.path];
              volumes = ["mdmesh-data:/opt/mdmesh"];
            };
          mdmesh-supervisor =
            common "supervisor"
            // {
              image = settings.images.supervisor;
              environment = {
                GITHUB_REPO = "MDMesh-app/MDMesh";
                UPDATE_CHANNEL = "stable";
                CURRENT_VERSION = settings.version;
                APPLY_SUPPORTED = "0";
                AUTO_UPDATE = "0";
              };
              volumes = ["mdmesh-backups:/backups"];
            };
          mdmesh-web =
            common null
            // {
              image = settings.images.web;
              dependsOn = ["mdmesh-server" "mdmesh-supervisor"];
              ports = ["${listen}:${toString settings.port}:8080"];
              environment = {
                MDMESH_EXPOSURE = "proxy";
                SITE_ADDRESS = ":8080";
                BASE_URL = baseUrl;
                # `host`: a proxy on this machine
                EDGE_TRUSTED_PROXIES =
                  if apart
                  then lib.concatStringsSep "," entry.proxies
                  else "host";
                TRUSTED_PROXIES = "";
                MDMESH_ORIGIN_TLS = "0";
                EDGE_BIND = "${listen}:${toString settings.port}";
                COMPOSE_PROFILES = "";
                EDGE_ACCESS_LOG = "0";
              };
              volumes = [
                "mdmesh-caddy-data:/data"
                "mdmesh-caddy-config:/config"
              ];
            };
        };

        systemd.services = lib.mkMerge [
          (lib.genAttrs (map unitOf containers) (_: {
            requires = ["mdmesh-network.service"];
            after = ["mdmesh-network.service"];
          }))
          {
            # Started means ready: the server's first start needs it.
            ${unitOf "postgres"}.postStart = ''
              for _ in $(seq 120); do
                ${cli} exec mdmesh-postgres pg_isready -U mdmesh -d mdmesh >/dev/null 2>&1 && exit 0
                sleep 1
              done
              echo "postgres did not get ready" >&2
              exit 1
            '';
            mdmesh-network = {
              description = "MDMesh: the containers' network";
              requires = lib.optional docker "docker.service";
              after = ["network-online.target"] ++ lib.optional docker "docker.service";
              wants = ["network-online.target"];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = lib.getExe network;
              };
            };
            mdmesh-seed = {
              description = "MDMesh: seed a new database, run the repairs";
              wantedBy = ["multi-user.target"];
              requires = map (name: "${unitOf name}.service") ["server" "postgres"];
              after = map (name: "${unitOf name}.service") ["server" "postgres"];
              partOf = ["${unitOf "server"}.service"];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = lib.getExe seed;
                TimeoutStartSec = "15min";
              };
            };
          }
          (lib.mkIf serveApks {
            mdmesh-apks = {
              description = "MDMesh: the files of ${settings.apks.directory} at /apks/";
              wantedBy = ["multi-user.target"];
              after = ["network.target"];
              environment.XDG_DATA_HOME = "/tmp";
              serviceConfig = {
                ExecStart = "${lib.getExe pkgs.caddy} run --adapter caddyfile --config ${apkServer}";
                DynamicUser = true;
                Restart = "on-failure";
                CapabilityBoundingSet = "";
                NoNewPrivileges = true;
                PrivateDevices = true;
                PrivateTmp = true;
                ProtectHome = true;
                ProtectSystem = "strict";
              };
            };
          })
        ];
      };
    };
  };

  # The containers, the network and the bridge have fixed names, as
  # upstream's edge expects.
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = {lib, ...}: let
      here = builtins.attrNames (lib.filterAttrs (_: i: i.roles.server.machines or {} ? ${machine.name}) instances);
    in {
      assertions = [
        {
          assertion = builtins.length here <= 1;
          message = "mdmesh: machine '${machine.name}' has the instances ${lib.concatStringsSep ", " here}: one per machine";
        }
      ];
    };
  };
}
