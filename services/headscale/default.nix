# The `headscale` clan service (specs/headscale.md, D102): a self-hosted
# Tailscale control server and its clients. Headscale terminates TLS
# itself (Let's Encrypt TLS-ALPN-01 or given files), no proxy. A client
# may be a subnet router into guard groups it names (the fabric), so an
# admin reaches fabric-only services without SSH tunnels. A client-only
# instance logs in to a server of another clan (`loginServer`).
_: let
  # Tailscale's address ranges (N11): netif refuses declared ranges that
  # overlap them.
  defaultPrefixes = {
    v4 = "100.64.0.0/10";
    v6 = "fd7a:115c:a1e0::/48";
  };
  hostOf = url: let
    m = builtins.match "https?://([^/:]+).*" url;
  in
    if m == null
    then null
    else builtins.head m;
in {
  _class = "clan.service";
  manifest = {
    name = "headscale";
    description = "Self-hosted Tailscale: Headscale serving its own TLS, Tailscale clients, subnet routers into guard groups";
    readme = builtins.readFile ./README.md;
    categories = ["Network"];
    constraints.roles.server.maxMachines = 1;
  };

  roles.server = {
    description = "Runs Headscale (and its DERP relay) for the instance";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        serverUrl = mkOption {
          type = types.strMatching "https://[^/:]+(:[0-9]+)?";
          example = "https://hs.infra.example.org";
          description = "The URL clients log in to. Its host is the Let's Encrypt hostname in `letsencrypt` mode.";
        };
        port = mkOption {
          type = types.port;
          default = 443;
          description = "Port Headscale itself listens on (TLS, both families).";
        };
        tls = {
          mode = mkOption {
            type = types.enum ["letsencrypt" "files"];
            default = "letsencrypt";
            description = "letsencrypt: Headscale's own ACME client, challenge TLS-ALPN-01 on `port` (reachable from the internet). files: `certFile` and `keyFile`.";
          };
          certFile = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "files: the certificate chain (PEM).";
          };
          keyFile = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "files: the private key (PEM).";
          };
        };
        baseDomain = mkOption {
          type = types.str;
          example = "tail.infra.example.org";
          description = "MagicDNS domain: clients are <machine>.<baseDomain>. Must not be the server's host or a parent of it.";
        };
        nameservers = mkOption {
          type = types.listOf types.str;
          default = ["1.1.1.1" "1.0.0.1" "2606:4700:4700::1111" "2606:4700:4700::1001"];
          description = "Resolvers handed to clients for everything outside MagicDNS.";
        };
        extraRecords = mkOption {
          type = types.listOf (types.submodule {
            options = {
              name = mkOption {
                type = types.str;
                description = "Fully qualified name.";
              };
              type = mkOption {
                type = types.enum ["A" "AAAA"];
                description = "Record type.";
              };
              value = mkOption {
                type = types.str;
                description = "The address.";
              };
            };
          });
          default = [];
          example = [
            {
              name = "grafana.tail.infra.example.org";
              type = "AAAA";
              value = "fd00::1";
            }
          ];
          description = "MagicDNS records beside the nodes (a fabric-only service's address).";
        };
        users = mkOption {
          type = types.listOf (types.strMatching "[a-z][a-z0-9-]*");
          default = [];
          description = "Headscale users beside the instance's own (named like the instance), e.g. `home` for another clan's clients.";
        };
        derp = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Run Headscale's own DERP relay and STUN.";
          };
          stunPort = mkOption {
            type = types.port;
            default = 3478;
            description = "STUN port (UDP).";
          };
          tailscaleRelays = mkOption {
            type = types.bool;
            default = false;
            description = "Also offer Tailscale's public DERP relays (fetched from controlplane.tailscale.com).";
          };
        };
        policy = mkOption {
          type = types.nullOr (types.attrsOf types.anything);
          default = null;
          description = "The whole Headscale policy (HuJSON as attrs). null: every node reaches every node, and routes the instance's clients advertise are approved for nodes of the instance's user.";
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
        lib,
        pkgs,
        ...
      }: let
        host = hostOf settings.serverUrl;
        users = lib.unique ([instanceName] ++ settings.users);
        routes = lib.unique (lib.concatMap (m: m.settings.advertiseRoutes or []) (lib.attrValues (roles.client.machines or {})));
        policy =
          if settings.policy != null
          then settings.policy
          else
            {
              acls = [
                {
                  action = "accept";
                  src = ["*"];
                  dst = ["*:*"];
                }
              ];
            }
            // lib.optionalAttrs (routes != []) {
              autoApprovers.routes = lib.genAttrs routes (_: ["${instanceName}@"]);
            };
        policyFile = "/etc/headscale/${instanceName}-policy.json";
        headscale = "${pkgs.headscale}/bin/headscale";
      in {
        assertions = [
          {
            assertion = settings.tls.mode != "files" || (settings.tls.certFile != null && settings.tls.keyFile != null);
            message = "headscale/${instanceName}: machine '${machine.name}': tls.mode = \"files\" needs tls.certFile and tls.keyFile";
          }
          {
            assertion = host != settings.baseDomain && !(lib.hasSuffix ".${settings.baseDomain}" host);
            message = "headscale/${instanceName}: baseDomain '${settings.baseDomain}' must not be the server's host '${host}' or a parent of it (Headscale refuses to start)";
          }
        ];

        services.headscale = {
          enable = true;
          inherit (settings) port;
          settings = lib.mkMerge [
            {
              server_url = settings.serverUrl;
              # Both families: "[::]" is a dual-stack socket on Linux.
              listen_addr = lib.mkForce "[::]:${toString settings.port}";
              metrics_listen_addr = "127.0.0.1:9090";
              grpc_listen_addr = "127.0.0.1:50443";
              prefixes = defaultPrefixes;
              policy = {
                mode = "file";
                path = policyFile;
              };
              dns = {
                magic_dns = true;
                base_domain = settings.baseDomain;
                override_local_dns = true;
                nameservers.global = settings.nameservers;
                extra_records = settings.extraRecords;
              };
              derp = {
                server = {
                  enabled = settings.derp.enable;
                  region_id = 999;
                  region_code = instanceName;
                  region_name = "${instanceName} (Headscale)";
                  stun_listen_addr = "[::]:${toString settings.derp.stunPort}";
                };
                urls = lib.optional settings.derp.tailscaleRelays "https://controlplane.tailscale.com/derpmap/default";
              };
            }
            (lib.mkIf (settings.tls.mode == "letsencrypt") {
              tls_letsencrypt_hostname = host;
              tls_letsencrypt_challenge_type = "TLS-ALPN-01";
            })
            (lib.mkIf (settings.tls.mode == "files") {
              tls_cert_path = settings.tls.certFile;
              tls_key_path = settings.tls.keyFile;
            })
          ];
        };

        # The instance's users exist before anyone logs in.
        systemd.services."headscale-${instanceName}-users" = {
          description = "Headscale users of the ${instanceName} instance";
          wantedBy = ["multi-user.target"];
          after = ["headscale.service"];
          requires = ["headscale.service"];
          path = [pkgs.jq];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "headscale";
            Group = "headscale";
          };
          script = ''
            for _ in $(seq 60); do ${headscale} users list -o json >/dev/null 2>&1 && break; sleep 1; done
            for user in ${lib.escapeShellArgs users}; do
              if ! ${headscale} users list -o json | jq -e --arg u "$user" 'any(.[]?; .name == $u)' >/dev/null; then
                ${headscale} users create "$user"
              fi
            done
          '';
        };

        environment = {
          systemPackages = [pkgs.headscale];
          # readable as text by the eval tests; restart on change below
          etc."headscale/${instanceName}-policy.json".text = builtins.toJSON policy;
        };
        systemd.services.headscale.restartTriggers = [(builtins.toJSON policy)];

        networking.firewall = {
          allowedTCPPorts = [settings.port];
          allowedUDPPorts = lib.optional settings.derp.enable settings.derp.stunPort;
        };
      };
    };
  };

  roles.client = {
    description = "Runs Tailscale, logged in to the instance's server (or `loginServer`)";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        loginServer = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "https://hs.infra.example.org";
          description = "URL to log in to. null: the instance's server's serverUrl; required in a client-only instance.";
        };
        authKeyFile = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "File holding the pre-auth key. null: the instance's shared clan var headscale-<instance>-authkey (prompted once).";
        };
        advertiseRoutes = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["fd00:100::/56"];
          description = "Prefixes this machine routes into: a subnet router. The generated policy approves them for nodes of the instance's user.";
        };
        forwardTo = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["fabric"];
          description = "Guard groups (lib/guards) the routed traffic may enter: one forward pair tailscale -> group each. Nothing else is forwarded.";
        };
        acceptRoutes = mkOption {
          type = types.bool;
          default = false;
          description = "Use the subnet routes other nodes advertise.";
        };
        acceptDns = mkOption {
          type = types.bool;
          default = true;
          description = "Use MagicDNS (Tailscale manages the resolver).";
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
        servers = lib.attrValues (roles.server.machines or {});
        loginServer =
          if settings.loginServer != null
          then settings.loginServer
          else if servers != []
          then (lib.head servers).settings.serverUrl
          else null;
        router = settings.advertiseRoutes != [];
        routing =
          if router && settings.acceptRoutes
          then "both"
          else if router
          then "server"
          else if settings.acceptRoutes
          then "client"
          else "none";
        bool = b:
          if b
          then "true"
          else "false";
        setFlags = [
          "--advertise-routes=${lib.concatStringsSep "," settings.advertiseRoutes}"
          "--accept-routes=${bool settings.acceptRoutes}"
          "--accept-dns=${bool settings.acceptDns}"
        ];
        authKeyFile =
          if settings.authKeyFile != null
          then settings.authKeyFile
          else config.clan.core.vars.generators."headscale-${instanceName}-authkey".files.authkey.path;
      in {
        imports = [../../lib/guards];

        assertions = [
          {
            assertion = loginServer != null;
            message = "headscale/${instanceName}: client '${machine.name}' has no server in the instance and no loginServer";
          }
          {
            assertion = settings.forwardTo == [] || router;
            message = "headscale/${instanceName}: client '${machine.name}' sets forwardTo without advertiseRoutes (D102)";
          }
        ];

        clan.core.vars.generators."headscale-${instanceName}-authkey" = lib.mkIf (settings.authKeyFile == null) {
          share = true;
          prompts.authkey = {
            description = "Reusable pre-auth key of the ${instanceName} user (headscale preauthkeys create --reusable)";
            type = "hidden";
            persist = true;
          };
          files.authkey = {};
        };

        services.tailscale = {
          enable = true;
          openFirewall = true;
          useRoutingFeatures = routing;
          inherit authKeyFile;
          # `up` names every setting the service makes: once `set` has
          # applied one, an `up` that leaves it out is refused, and the
          # refusal prints the whole command, auth key included, into
          # the journal.
          extraUpFlags = ["--login-server=${toString loginServer}" "--hostname=${machine.name}"] ++ setFlags;
          extraSetFlags = setFlags;
        };

        # No key, no login: without the file, nixpkgs' autoconnect falls
        # back to an interactive login and leaves a pending registration
        # on the server.
        systemd.services.tailscaled-autoconnect.unitConfig.ConditionPathExists = authKeyFile;

        # A subnet router forwards from the Tailscale link into the named
        # groups only (specs/headscale.md §5); replies pass as established.
        clanServices.guards = lib.mkIf router {
          enable = true;
          forward.allow =
            map (to: {
              from = "tailscale";
              inherit to;
            })
            settings.forwardTo;
        };
      };
    };
  };

  # One Headscale and one tailscaled per machine.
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
          message = "headscale: machine '${machine.name}' is the server of more than one instance (${lib.concatStringsSep ", " (holding "server")}); one Headscale per machine";
        }
        {
          assertion = lib.length (holding "client") <= 1;
          message = "headscale: machine '${machine.name}' is a client of more than one instance (${lib.concatStringsSep ", " (holding "client")}); one tailscaled per machine";
        }
      ];
    };
  };
}
