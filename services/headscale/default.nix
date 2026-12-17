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
          description = "Resolvers handed to clients for everything outside MagicDNS (used when `overrideLocalDns`).";
        };
        overrideLocalDns = mkOption {
          type = types.bool;
          default = true;
          description = "true: clients send every query to `nameservers`. false: split DNS, only `baseDomain` goes to MagicDNS and the rest stays with the machine's own resolver (a LAN's DNS keeps working; D123).";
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
        connLimit = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Per-source rate limits in the firewall (D124): new TCP connections to `port`, STUN packets to `derp.stunPort`. A source is one IPv4 address or one IPv6 /64. Traffic over the limit is dropped before Headscale sees it. iptables firewall only (a warning under nftables).";
          };
          tcpPerMinute = mkOption {
            type = types.ints.positive;
            default = 30;
            description = "New TCP connections per minute per source (control, DERP and ACME all use `port`). Joined clients hold one long-lived connection.";
          };
          tcpBurst = mkOption {
            type = types.ints.positive;
            default = 60;
            description = "New TCP connections a source may open at once before the rate applies.";
          };
          stunPerSecond = mkOption {
            type = types.ints.positive;
            default = 20;
            description = "STUN packets per second per source.";
          };
          stunBurst = mkOption {
            type = types.ints.positive;
            default = 100;
            description = "STUN packets a source may send at once before the rate applies.";
          };
        };
        ci = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Offer a CI tag in the generated policy: nodes that join with a key tagged `ci.tag` (GitHub Actions runners) reach `ci.reach` and nothing else.";
          };
          tag = mkOption {
            type = types.strMatching "tag:[a-z0-9-]+";
            default = "tag:ci";
            description = "The tag of CI nodes. Their pre-auth key carries it (`headscale preauthkeys create --tags`).";
          };
          reach = mkOption {
            type = types.listOf (types.strMatching "tag:[a-z0-9-]+:([0-9]+|\\*)");
            default = ["tag:cache:8080"];
            description = "Policy destinations (`tag:<name>:<port>`) CI nodes may reach. Default: the attic service's port on nodes tagged `tag:cache`.";
          };
        };
        policy = mkOption {
          type = types.nullOr (types.attrsOf types.anything);
          default = null;
          description = "The whole Headscale policy (HuJSON as attrs). null: the generated one (specs/headscale.md §5): the instance's users and tagged clients reach every node, CI nodes reach `ci.reach` only, and routes the instance's clients advertise are approved for them.";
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
        host = hostOf settings.serverUrl;
        users = lib.unique ([instanceName] ++ settings.users);
        clients = lib.attrValues (roles.client.machines or {});
        routes = lib.unique (lib.concatMap (m: m.settings.advertiseRoutes or []) clients);
        # the tags of the instance's clients; the CI tag never gets the
        # full reach
        clientTags = lib.filter (t: t != settings.ci.tag) (lib.unique (lib.concatMap (m: m.settings.tags or []) clients));
        # tag:<name>:<port> -> tag:<name>
        reachTags = map (d: lib.concatStringsSep ":" (lib.take 2 (lib.splitString ":" d))) settings.ci.reach;
        tags = lib.unique (clientTags ++ lib.optionals settings.ci.enable ([settings.ci.tag] ++ reachTags));
        policy =
          if settings.policy != null
          then settings.policy
          else
            {
              acls =
                [
                  {
                    # every node but CI's: users by name, tagged clients
                    # by tag (a tagged node belongs to no user)
                    action = "accept";
                    src = map (u: "${u}@") users ++ clientTags;
                    dst = ["*:*"];
                  }
                ]
                ++ lib.optional (settings.ci.enable && settings.ci.reach != []) {
                  action = "accept";
                  src = [settings.ci.tag];
                  dst = settings.ci.reach;
                };
            }
            // lib.optionalAttrs (tags != []) {
              tagOwners = lib.genAttrs tags (_: ["${instanceName}@"]);
            }
            // lib.optionalAttrs (routes != []) {
              autoApprovers.routes = lib.genAttrs routes (_: ["${instanceName}@"] ++ clientTags);
            };
        policyFile = "/etc/headscale/${instanceName}-policy.json";
        lim = settings.connLimit;
        # hashlimit names: per instance, at most 15 characters
        iptRules =
          [
            {
              cmd = "iptables";
              proto = "tcp";
              inherit (settings) port;
              match = "-m conntrack --ctstate NEW ";
              name = "hs${builtins.substring 0 6 (builtins.hashString "sha256" instanceName)}t4";
              mask = 32;
              rate = "${toString lim.tcpPerMinute}/min";
              burst = lim.tcpBurst;
            }
            {
              cmd = "ip6tables";
              proto = "tcp";
              inherit (settings) port;
              match = "-m conntrack --ctstate NEW ";
              name = "hs${builtins.substring 0 6 (builtins.hashString "sha256" instanceName)}t6";
              mask = 64;
              rate = "${toString lim.tcpPerMinute}/min";
              burst = lim.tcpBurst;
            }
          ]
          ++ lib.optionals settings.derp.enable [
            {
              cmd = "iptables";
              proto = "udp";
              port = settings.derp.stunPort;
              match = "";
              name = "hs${builtins.substring 0 6 (builtins.hashString "sha256" instanceName)}s4";
              mask = 32;
              rate = "${toString lim.stunPerSecond}/sec";
              burst = lim.stunBurst;
            }
            {
              cmd = "ip6tables";
              proto = "udp";
              port = settings.derp.stunPort;
              match = "";
              name = "hs${builtins.substring 0 6 (builtins.hashString "sha256" instanceName)}s6";
              mask = 64;
              rate = "${toString lim.stunPerSecond}/sec";
              burst = lim.stunBurst;
            }
          ];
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
                override_local_dns = settings.overrideLocalDns;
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
          # iptables firewall: rules at the top of nixos-fw, before the
          # port accepts; the chain is rebuilt on every firewall start
          extraCommands = lib.mkIf (lim.enable && !config.networking.nftables.enable) (lib.concatStrings (map (r: ''
              ${r.cmd} -I nixos-fw -p ${r.proto} --dport ${toString r.port} ${r.match}-m hashlimit --hashlimit-name ${r.name} --hashlimit-mode srcip --hashlimit-srcmask ${toString r.mask} --hashlimit-above ${r.rate} --hashlimit-burst ${toString r.burst} -j DROP
            '')
            iptRules));
        };
        warnings = lib.optional (lim.enable && config.networking.nftables.enable) "headscale/${instanceName}: connLimit applies to the iptables firewall only; this machine uses nftables, so there are no per-source limits";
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
          description = "File holding the pre-auth key. null: on the instance's server, a one-hour key the server makes itself at boot; elsewhere the instance's shared clan var headscale-<instance>-authkey (prompted once).";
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
        tags = mkOption {
          type = types.listOf (types.strMatching "tag:[a-z0-9-]+");
          default = [];
          example = ["tag:cache"];
          description = "Tags the node carries. Headscale takes a node's tags from its pre-auth key only (it refuses `--advertise-tags` with a key): on the instance's server the key it makes carries them; elsewhere make the key with `--tags`. A tagged node belongs to no user; the generated policy lets the tags of the instance's clients reach every node.";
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
        pkgs,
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
        # The instance's server joins its own tailnet with a key it makes
        # itself: no var, no prompt, no key that waits for the server.
        onServer = roles.server.machines ? ${machine.name};
        selfKey = settings.authKeyFile == null && onServer;
        selfKeyFile = "/run/headscale-${instanceName}/self-authkey";
        authKeyFile =
          if settings.authKeyFile != null
          then settings.authKeyFile
          else if selfKey
          then selfKeyFile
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

        clan.core.vars.generators."headscale-${instanceName}-authkey" = lib.mkIf (settings.authKeyFile == null && !onServer) {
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
        systemd.services = {
          tailscaled-autoconnect = {
            unitConfig.ConditionPathExists = authKeyFile;
            after = lib.optional selfKey "headscale-${instanceName}-self-key.service";
            wants = lib.optional selfKey "headscale-${instanceName}-self-key.service";
          };
          # A single-use key of the instance's user, valid one hour, with
          # the node's tags (Headscale takes tags from the key only): made
          # at every boot, used only while the node is not logged in.
          "headscale-${instanceName}-self-key" = lib.mkIf selfKey {
            description = "Headscale ${instanceName}: the server's own pre-auth key";
            wantedBy = ["multi-user.target"];
            after = ["headscale-${instanceName}-users.service"];
            requires = ["headscale-${instanceName}-users.service"];
            before = ["tailscaled-autoconnect.service"];
            path = [pkgs.headscale pkgs.jq];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              RuntimeDirectory = "headscale-${instanceName}";
              RuntimeDirectoryPreserve = true;
              UMask = "0077";
            };
            script = ''
              uid=$(headscale users list -o json | jq -r --arg u ${lib.escapeShellArg instanceName} '.[] | select(.name == $u) | .id')
              headscale preauthkeys create --expiration 1h --user "$uid" ${lib.optionalString (settings.tags != []) "--tags ${lib.concatStringsSep "," settings.tags}"} -o json \
                | jq -r .key > ${selfKeyFile}.tmp
              mv ${selfKeyFile}.tmp ${selfKeyFile}
            '';
          };
        };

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
