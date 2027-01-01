# The `headscale` clan service (specs/headscale.md, D102): a self-hosted
# Tailscale control server and its clients. Headscale terminates TLS
# itself (Let's Encrypt TLS-ALPN-01 or given files), or nginx does it
# (`tls.mode = "nginx"`, D128): Headscale on loopback, nginx on 80/443
# beside the machine's other sites; or an `ingress` instance does, on
# this machine or another (`tls.mode = "ingress"`, D212). A client
# may be a subnet router into guard groups it names (the fabric), so an
# admin reaches fabric-only services without SSH tunnels. A client-only
# instance logs in to a server of another clan (`loginServer`).
# The tailnet is also a clan network (D147): the clan CLI reaches a
# machine at its MagicDNS name before any other address.
{
  # Headscale 0.30's own NixOS module, with its package (org-pkgs)
  headscaleModule,
}: {
  clanLib,
  config,
  lib,
  ...
}: let
  # Tailscale's address ranges (N11): netif refuses declared ranges that
  # overlap them.
  defaultPrefixes = {
    v4 = "100.64.0.0/10";
    v6 = "fd7a:115c:a1e0::/48";
  };
  # What the clan's services ask of the tailnet (lib/tailnet-interface.nix).
  asked = exports: lib.filter (value: value != null) (map (value: value.tailnet or null) (lib.attrValues (clanLib.selectExports (_: true) exports)));
  askedTagsOf = exports: machineName:
    lib.unique (lib.concatMap (value: value.tailnet.tags or [])
      (lib.attrValues (clanLib.selectExports (scope: scope.machineName == machineName) exports)));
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
    description = "Self-hosted Tailscale: Headscale serving its own TLS (or behind the machine's nginx, or an `ingress` instance), Tailscale clients, subnet routers into guard groups";
    readme = builtins.readFile ./README.md;
    categories = ["Network"];
    constraints.roles.server.maxMachines = 1;
    exports = {
      inputs = ["ingress" "netif" "node_transport" "private_network" "tailnet"];
      out = ["networking" "peer" "ingress_backend" "private_network" "tailnet"];
    };
  };

  # D147: every instance is a clan network. The clan CLI (`clan ssh`,
  # `clan machines update`) tries networks by priority, highest first,
  # and takes the first whose peer answers on SSH: above clan-core's
  # `internet` (2000), so the tailnet wins wherever the operator is on
  # it. The module stays "direct": the kernel routes the tailnet.
  exports =
    lib.mapAttrs' (instanceName: _: {
      name = clanLib.buildScopeKey {
        inherit instanceName;
        serviceName = config.manifest.name;
      };
      value.networking.priority = 2500;
    })
    config.instances;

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
          description = "Port clients connect to (TLS, both families): Headscale itself, or nginx in `nginx` mode, where it must be 443.";
        };
        tls = {
          mode = mkOption {
            type = types.enum ["letsencrypt" "files" "nginx" "ingress"];
            default = "letsencrypt";
            description = "letsencrypt: Headscale's own ACME client, challenge TLS-ALPN-01 on `port` (reachable from the internet). files: `certFile` and `keyFile`. nginx: the machine's nginx serves `serverUrl`'s host on 80 and 443 with a certificate from NixOS's ACME client (HTTP-01; the consumer sets `security.acme.acceptTerms` and `defaults.email`) and proxies to Headscale on `127.0.0.1:backendPort`, so other sites share the ports (D128). ingress: an instance of the `ingress` clan service holds the hostname and its certificate, on this machine or another (`tls.ingress`; D212).";
          };
          backendPort = mkOption {
            type = types.port;
            default = 8085;
            description = "nginx, ingress: the port Headscale listens on (plain HTTP, for the proxy only; on loopback unless an entry machine is another machine). Not 8080 (attic) or 9090 (metrics).";
          };
          ingress = {
            instance = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "front";
              description = "ingress: the instance that fronts Headscale. Exactly one of `instance` and `tag`.";
            };
            tag = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "public";
              description = "ingress: a tag an instance carries, instead of its name.";
            };
            network = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "home";
              description = "ingress: The network an entry machine on another machine comes over, by the name of its instance: a `site`, a fabric, a VPN. Null: the one both are in.";
            };
            stun = {
              ipv4 = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "ingress on another machine: this machine's public IPv4 address, for STUN. A proxy cannot carry STUN: it tells a client the address the server sees (D196).";
              };
              ipv6 = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "The same, IPv6.";
              };
            };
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
        names = mkOption {
          type = types.attrsOf (types.nonEmptyListOf types.str);
          default = {};
          example = {kube-prod = ["node-0" "node-1" "node-2"];};
          description = "Names in `baseDomain` that stand for one of some machines, found at run time: `<name>.<baseDomain>` has the addresses of the first machine of the list that is connected to Headscale, and keeps them while that one is. The machines are tagged clients of the instance.";
        };
        users = mkOption {
          type = types.listOf (types.strMatching "[a-z][a-z0-9-]*");
          default = [];
          description = "Headscale users beside the instance's own (named like the instance), e.g. `home` for another clan's clients.";
        };
        people = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              users = mkOption {
                type = types.listOf (types.strMatching "[a-z][a-z0-9-]*");
                default = [];
                example = ["ann"];
                description = "Headscale users, made when they are missing. A person's devices join with a key of their user (`headscale auth keys create <user>`).";
              };
              reach = mkOption {
                type = types.listOf (types.strMatching "\\*|(machines|tag:[a-z0-9-]+):([0-9]+|\\*)");
                default = [];
                example = ["machines:22"];
                description = "What the group's devices reach: `*` is everything, the other people's devices too; `machines:<port>` every tagged machine of the instance; `tag:<name>:<port>` the machines with that tag. A service adds what it offers a group by its own setting (`network.people` of `k3s` and `rke2`).";
              };
            };
          });
          default = {};
          example = {
            super-admin = {
              users = ["ann"];
              reach = ["*"];
            };
            developer = {
              users = ["dan"];
              reach = ["machines:22"];
            };
          };
          description = "People in groups (`group:<name>` in the policy). Once set, the generated policy has no rule by which the instance's own users reach everything: a device reaches what its owner's groups name. A tagged machine never reaches a person's device by the instance's own rules. While the system builds, Headscale's own checker proves that a person without `*` reaches nobody else's device.";
        };
        derp = {
          enable = mkOption {
            type = types.nullOr types.bool;
            default = null;
            description = "Run Headscale's own DERP relay and STUN. null: only while the instance has no `relay`. A client that sits on this relay is out of reach for one that reboots while this machine is down.";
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
            description = "Per-source rate limits in the firewall (D124): new TCP connections to `port`, STUN packets to `derp.stunPort`. A source is one IPv4 address or one IPv6 /64. Traffic over the limit is dropped before Headscale sees it. Both firewalls: under nftables an own table whose input chain runs before the NixOS firewall's; under iptables rules at the top of nixos-fw. In `nginx` mode the TCP limit covers every site nginx serves on 443, not only Headscale (D128).";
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
            description = "The tag of CI nodes. Their pre-auth key carries it (`headscale auth keys create <tag>`).";
          };
          reach = mkOption {
            type = types.listOf (types.strMatching "tag:[a-z0-9-]+:([0-9]+|\\*)");
            default = ["tag:cache:8080"];
            description = "Policy destinations (`tag:<name>:<port>`) CI nodes may reach. Default: the attic service's port on nodes tagged `tag:cache`.";
          };
        };
        restrictedTags = mkOption {
          type = types.attrsOf (types.submodule {
            options.reach = mkOption {
              type = types.listOf (types.strMatching "tag:[a-z0-9-]+:([0-9]+|\\*)");
              default = [];
              description = "Policy destinations (`tag:<name>:<port>`) the tag's nodes may reach. The instance's users reach them either way.";
            };
          });
          default = {};
          example = {"tag:infra-test".reach = ["tag:cache:8080"];};
          description = "Tags for machines of other fleets (an infra clan's test machines): their nodes reach `reach` and nothing else, like the CI tag. The key carries the tag (`headscale auth keys create <tag>`); an ephemeral key (`--ephemeral`) makes the node leave after `ephemeralTimeout` offline.";
        };
        ephemeralTimeout = mkOption {
          type = types.strMatching "[0-9]+[smh]";
          default = "30m";
          description = "An ephemeral node (joined with an `--ephemeral` key) is deleted after this long offline. More than 65s.";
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
      exports,
      mkExports,
      ...
    }: let
      viaIngress = settings.tls.mode == "ingress";
      wanted = settings.tls.ingress;
      # The machines that front this server, and where they dial from.
      entry = import ../ingress/consumer.nix {inherit clanLib lib;} {inherit exports machine wanted;};
      otherEntries = lib.optionals viaIngress entry.others;
      inherit (entry) proxies;
    in {
      exports = mkExports (lib.optionalAttrs (settings.people != {}) {
          # for the services whose own gate admits a group
          tailnet.people = lib.mapAttrs (_: group: group.users) settings.people;
        }
        // lib.optionalAttrs viaIngress {
          ingress_backend = {
            opensPorts = true;
            endpoints."headscale-${instanceName}" = {
              hostnames = [(hostOf settings.serverUrl)];
              port = settings.tls.backendPort;
              healthPath = "/health";
              inherit (wanted) instance tag network;
            };
          };
        });
      nixosModule = {
        config,
        lib,
        pkgs,
        ...
      }: let
        host = hostOf settings.serverUrl;
        users = lib.unique ([instanceName] ++ settings.users);
        withPeople = settings.people != {};
        people = lib.unique (lib.concatMap (group: group.users) (lib.attrValues settings.people));
        # who reaches everything, by any of their groups
        superUsers = lib.unique (lib.concatMap (group: lib.optionals (lib.elem "*" group.reach) group.users) (lib.attrValues settings.people));
        # the tags of the inventory's machines
        machineTags = lib.unique (lib.concatLists (lib.attrValues taggedClients));
        reachOf = group:
          if lib.elem "*" group.reach
          then ["*:*"]
          else
            lib.unique (lib.concatMap (to:
                if lib.hasPrefix "machines:" to
                then map (tag: tag + lib.removePrefix "machines" to) machineTags
                else [to])
              group.reach);
        clients = lib.attrValues (roles.client.machines or {});
        routes = lib.unique (lib.concatMap (m: m.settings.advertiseRoutes or []) clients);
        # the tags of the instance's clients; a restricted tag (CI's
        # among them) never gets the full reach
        clientTags = lib.filter (t: t != settings.ci.tag && !(settings.restrictedTags ? ${t}) && !(lib.elem t exportedTags)) (lib.unique (lib.concatMap (m: m.settings.tags or []) clients));
        # tag:<name>:<port> -> tag:<name>
        reachTags = dsts: map (d: lib.concatStringsSep ":" (lib.take 2 (lib.splitString ":" d))) dsts;
        # Tags the clan's services gave their machines: each reaches what
        # the services' grants name, and nobody owns them, so no node can
        # take one.
        exported = asked exports;
        grants = lib.unique (map (grant: {inherit (grant) src dst ip;}) (lib.concatMap (value: value.grants) exported));
        exportedRoutes = lib.zipAttrsWith (_: lists: lib.unique (lib.concatLists lists)) (map (value: value.routes) exported);
        exportedTags = lib.unique (lib.concatMap (value:
            value.tags
            ++ lib.concatLists (lib.attrValues value.routes)
            ++ lib.filter (lib.hasPrefix "tag:") (lib.concatMap (grant: grant.src ++ grant.dst) value.grants))
          exported);
        # the CI tag and the restricted tags: each reaches its list only
        restricted =
          lib.optionalAttrs settings.ci.enable {${settings.ci.tag}.reach = settings.ci.reach;}
          // settings.restrictedTags;
        tags = lib.unique (clientTags
          ++ lib.concatLists (lib.mapAttrsToList (t: r: [t] ++ reachTags r.reach) restricted)
          ++ lib.concatMap (group: reachTags (lib.filter (lib.hasPrefix "tag:") group.reach)) (lib.attrValues settings.people));
        policy =
          if settings.policy != null
          then settings.policy
          else
            {
              acls =
                (
                  if withPeople
                  then
                    # D301: a person by their groups, a tagged client to
                    # the machines only
                    lib.mapAttrsToList (name: group: {
                      action = "accept";
                      src = ["group:${name}"];
                      dst = reachOf group;
                    }) (lib.filterAttrs (_: group: group.users != [] && reachOf group != []) settings.people)
                    ++ lib.optional (clientTags != []) {
                      action = "accept";
                      src = clientTags;
                      dst = map (tag: "${tag}:*") machineTags;
                    }
                  else [
                    {
                      # every node but CI's: users by name, tagged clients
                      # by tag (a tagged node belongs to no user)
                      action = "accept";
                      src = map (u: "${u}@") users ++ clientTags;
                      dst = ["*:*"];
                    }
                  ]
                )
                ++ lib.mapAttrsToList (t: r: {
                  action = "accept";
                  src = [t];
                  dst = r.reach;
                }) (lib.filterAttrs (_: r: r.reach != []) restricted);
              # A node keeps the last network map on its disk, so it comes
              # back from a reboot while Headscale is down (D268).
              nodeAttrs = [
                {
                  target = ["*"];
                  attr = ["cache-network-maps"];
                }
              ];
            }
            // lib.optionalAttrs withPeople {
              groups = lib.mapAttrs' (name: group: lib.nameValuePair "group:${name}" (map (user: "${user}@") group.users)) settings.people;
            }
            // lib.optionalAttrs (grants != []) {inherit grants;}
            // lib.optionalAttrs (tags != [] || exportedTags != []) {
              tagOwners = lib.genAttrs tags (_: ["${instanceName}@"]) // lib.genAttrs exportedTags (_: []);
            }
            // lib.optionalAttrs (routes != [] || exportedRoutes != {}) {
              autoApprovers.routes = lib.zipAttrsWith (_: lists: lib.unique (lib.concatLists lists)) [
                (lib.genAttrs routes (_: ["${instanceName}@"] ++ clientTags))
                exportedRoutes
              ];
            };
        taggedClients = lib.filterAttrs (_: own: own != []) (lib.mapAttrs (name: m: lib.unique ((m.settings.tags or []) ++ askedTagsOf exports name)) (roles.client.machines or {}));
        # in the store: `headscale check policy` runs while the system builds
        policyFile = pkgs.writeText "headscale-${instanceName}-policy.json" (builtins.toJSON policy);
        clientSettings = lib.mapAttrs (_: m: m.settings) (roles.client.machines or {});
        owners = lib.unique (lib.filter (user: user != null) (map (own: own.user or null) (lib.attrValues clientSettings)));
        lonely = lib.attrNames (lib.filterAttrs (name: own: !(taggedClients ? ${name}) && (own.user or null) == null) clientSettings);
        # The promises about people, run by Headscale's own checker while
        # the system builds. They are no part of the served policy: there a
        # user without a device yet would fail them.
        peopleTests = let
          devices = users: map (user: "${user}@:22") users;
          machines = port: map (tag: "${tag}:${port}") machineTags;
        in
          map (user:
            if lib.elem user superUsers
            then {
              src = "${user}@";
              accept = devices people ++ machines "22" ++ machines "443";
            }
            else let
              groups = lib.filter (group: lib.elem user group.users) (lib.attrValues settings.people);
            in {
              src = "${user}@";
              accept = map (lib.replaceStrings [":*"] [":22"]) (lib.concatMap reachOf groups);
              deny = devices (lib.remove user people);
            })
          people
          ++ map (tag: {
            src = tag;
            deny = devices people;
          }) (lib.unique (machineTags ++ lib.attrNames restricted));
        peopleCheck =
          pkgs.runCommand "headscale-${instanceName}-people" {
            nativeBuildInputs = [config.services.headscale.package];
            policy = builtins.toJSON (policy // {tests = lib.filter (test: (test.accept or []) ++ (test.deny or []) != []) peopleTests;});
            passAsFile = ["policy"];
          } ''
            headscale check policy "$policyPath" | tee $out
          '';
        # <name>.<baseDomain>: one machine of a list, found at run time
        recordsFile = "${stateDir}/${instanceName}-records.json";
        firstRecords = pkgs.writeText "headscale-${instanceName}-records.json" (builtins.toJSON settings.extraRecords);
        namesConfig = pkgs.writeText "headscale-${instanceName}-names.json" (builtins.toJSON {
          inherit headscale;
          file = recordsFile;
          records = settings.extraRecords;
          interval = 10;
          names =
            lib.mapAttrs' (name: machines:
              lib.nameValuePair "${name}.${settings.baseDomain}" (map (machine: {
                  name = machine;
                  tags = taggedClients.${machine} or [];
                })
                machines))
            settings.names;
        });
        viaNginx = settings.tls.mode == "nginx";
        behindProxy = viaNginx || viaIngress;
        # On another machine than its entry, STUN needs a name of its own
        # in the relay map: the region is written here, with one node for
        # the relay (through the proxy) and one for STUN (direct).
        relays = lib.mapAttrs (_: m: m.settings) (roles.relay.machines or {});
        # Off beside other relays: a node's saved map names the relay each
        # peer sits on, and this one goes down with Headscale (D268).
        ownRelay =
          if settings.derp.enable == null
          then relays == {}
          else settings.derp.enable;
        apart = otherEntries != [] && ownRelay;
        relayMap.Regions =
          lib.optionalAttrs apart {"999" = ownRegion;}
          // lib.mapAttrs' (name: relay:
            lib.nameValuePair (toString relay.region) {
              RegionID = relay.region;
              RegionCode = name;
              RegionName = name;
              Nodes = [
                ({
                    Name = "${toString relay.region}a";
                    RegionID = relay.region;
                    HostName = relay.hostname;
                    DERPPort = relay.port;
                    STUNPort = relay.stunPort;
                  }
                  # clients dial these and ask no DNS; "none" is no such family
                  // lib.optionalAttrs (relay.listen.ipv4 != null || relay.listen.ipv6 != null) {
                    IPv4 =
                      if relay.listen.ipv4 == null
                      then "none"
                      else relay.listen.ipv4;
                    IPv6 =
                      if relay.listen.ipv6 == null
                      then "none"
                      else relay.listen.ipv6;
                  })
              ];
            })
          relays;
        ownRegion = {
          RegionID = 999;
          RegionCode = instanceName;
          RegionName = "${instanceName} (Headscale)";
          Nodes = [
            {
              Name = "999-relay";
              RegionID = 999;
              HostName = host;
              DERPPort = 443;
              STUNPort = -1;
            }
            {
              Name = "999-stun";
              RegionID = 999;
              HostName = host;
              STUNOnly = true;
              STUNPort = settings.derp.stunPort;
              # "none": no lookup of the hostname, which is the proxy's
              IPv4 =
                if wanted.stun.ipv4 != null
                then wanted.stun.ipv4
                else "none";
              IPv6 =
                if wanted.stun.ipv6 != null
                then wanted.stun.ipv6
                else "none";
            }
          ];
        };
        listenPort =
          if behindProxy
          then settings.tls.backendPort
          else settings.port;
        lim = settings.connLimit;
        # One limit per protocol and family. A source is one IPv4 address
        # or one IPv6 /64.
        short = builtins.substring 0 6 (builtins.hashString "sha256" instanceName);
        limits =
          # behind `ingress` a source is the entry machine: no limit here
          lib.optionals (!viaIngress) [
            {
              id = "t";
              proto = "tcp";
              inherit (settings) port;
              newOnly = true;
              perUnit = lim.tcpPerMinute;
              unit = "minute";
              burst = lim.tcpBurst;
            }
          ]
          ++ lib.optional ownRelay {
            id = "s";
            proto = "udp";
            port = settings.derp.stunPort;
            newOnly = false;
            perUnit = lim.stunPerSecond;
            unit = "second";
            burst = lim.stunBurst;
          };
        families = [
          {
            v = "4";
            ipt = "iptables";
            mask = 32;
            nftType = "ipv4_addr";
            nftKey = "ip saddr";
          }
          {
            v = "6";
            ipt = "ip6tables";
            mask = 64;
            nftType = "ipv6_addr";
            nftKey = "ip6 saddr & ffff:ffff:ffff:ffff::";
          }
        ];
        each = f: lib.concatStrings (lib.concatMap (l: map (fam: f l fam) families) limits);
        # iptables: hashlimit names are per instance, at most 15 characters;
        # inserted at the top of nixos-fw, before the port accepts (the
        # chain is rebuilt on every firewall start)
        iptCommands = each (l: fam: ''
          ${fam.ipt} -I nixos-fw -p ${l.proto} --dport ${toString l.port} ${lib.optionalString l.newOnly "-m conntrack --ctstate NEW "}-m hashlimit --hashlimit-name hs${short}${l.id}${fam.v} --hashlimit-mode srcip --hashlimit-srcmask ${toString fam.mask} --hashlimit-above ${toString l.perUnit}/${builtins.substring 0 3 l.unit} --hashlimit-burst ${toString l.burst} -j DROP
        '');
        # nftables: the NixOS firewall's own extra rules come after its
        # port accepts, so the limits live in an own table whose input
        # chain runs first (a drop there is final). A source's entry
        # lives while it sends, plus `timeout`.
        nftTable = ''
          ${each (l: fam: ''
            set ${l.id}${fam.v} {
              type ${fam.nftType}
              size 65535
              flags dynamic,timeout
              timeout 5m
            }
          '')}
          chain input {
            type filter hook input priority filter - 10; policy accept;
          ${each (l: fam: ''
            ${l.proto} dport ${toString l.port} ${lib.optionalString l.newOnly "ct state new "}meta nfproto ipv${fam.v} update @${l.id}${fam.v} { ${fam.nftKey} limit rate over ${toString l.perUnit}/${l.unit} burst ${toString l.burst} packets } counter drop
          '')}
          }
        '';
        headscale = lib.getExe config.services.headscale.package;
        sqlite = lib.getExe pkgs.sqlite;
        stateDir = "/var/lib/headscale";
        backupDir = "/var/lib/headscale-backup";
        ephemeralSeconds = let
          m = builtins.match "([0-9]+)([smh])" settings.ephemeralTimeout;
        in
          lib.toInt (lib.head m)
          * {
            s = 1;
            m = 60;
            h = 3600;
          }.${
            lib.last m
          };
      in {
        imports = [headscaleModule];

        assertions = [
          {
            assertion = ephemeralSeconds > 65;
            message = "headscale/${instanceName}: ephemeralTimeout '${settings.ephemeralTimeout}' must be more than 65s (Headscale refuses to start)";
          }
          {
            assertion = settings.tls.mode != "files" || (settings.tls.certFile != null && settings.tls.keyFile != null);
            message = "headscale/${instanceName}: machine '${machine.name}': tls.mode = \"files\" needs tls.certFile and tls.keyFile";
          }
          {
            assertion = !withPeople || settings.policy == null;
            message = "headscale/${instanceName}: `policy` replaces the whole policy, `people` is a part of the generated one: set one of them";
          }
          {
            assertion = lib.all (name: builtins.match "[a-z][a-z0-9-]*" name != null) (lib.attrNames (settings.people // settings.names));
            message = "headscale/${instanceName}: a group of `people` and a name of `names` is small letters, digits and dashes";
          }
          {
            assertion = !withPeople || lib.subtractLists people settings.users == [];
            message = "headscale/${instanceName}: with `people` the users ${lib.concatStringsSep ", " (lib.subtractLists people settings.users)} reach nothing: put them in a group";
          }
          {
            assertion = !(lib.elem instanceName people);
            message = "headscale/${instanceName}: '${instanceName}' is the user that owns the tags, no person: give people users of their own";
          }
          {
            # it would be a device of the instance's user, which is in no group
            assertion = !withPeople || lonely == [];
            message = "headscale/${instanceName}: with `people` a machine without a tag and without `user` reaches nothing: ${lib.concatStringsSep ", " lonely}";
          }
          {
            assertion = !withPeople || lib.subtractLists people owners == [];
            message = "headscale/${instanceName}: `user` of a client names nobody of `people`: ${lib.concatStringsSep ", " (lib.subtractLists people owners)}";
          }
          {
            assertion = lib.all (machine: taggedClients ? ${machine}) (lib.concatLists (lib.attrValues settings.names));
            message = "headscale/${instanceName}: `names` lists a machine that is no client with a tag: a name is only believed with a tag";
          }
          {
            assertion = lib.intersectLists (lib.attrNames settings.names) (lib.attrNames (roles.client.machines or {})) == [];
            message = "headscale/${instanceName}: a name of `names` is a machine's own name";
          }
          {
            assertion = !viaNginx || settings.port == 443;
            message = "headscale/${instanceName}: machine '${machine.name}': tls.mode = \"nginx\" serves on 443; leave `port` at 443 (Headscale itself listens on tls.backendPort)";
          }
          {
            assertion = !viaNginx || (config.security.acme.acceptTerms && config.security.acme.defaults.email != null);
            message = "headscale/${instanceName}: machine '${machine.name}': tls.mode = \"nginx\" gets its certificate from Let's Encrypt: set security.acme.acceptTerms = true and security.acme.defaults.email on this machine";
          }
          {
            assertion = !behindProxy || settings.tls.backendPort != 9090;
            message = "headscale/${instanceName}: machine '${machine.name}': tls.backendPort ${toString settings.tls.backendPort} is Headscale's own metrics port; pick another";
          }
          {
            assertion = !viaIngress || settings.port == 443;
            message = "headscale/${instanceName}: machine '${machine.name}': tls.mode = \"ingress\" is served on 443; leave `port` at 443 (Headscale itself listens on tls.backendPort)";
          }
          {
            assertion = !viaIngress || (wanted.instance == null) != (wanted.tag == null);
            message = "headscale/${instanceName}: machine '${machine.name}': tls.mode = \"ingress\" needs exactly one of tls.ingress.instance and tls.ingress.tag";
          }
          {
            assertion = lib.allUnique (map (relay: relay.region) (lib.attrValues relays));
            message = "headscale/${instanceName}: two relays have the same `region`: each relay is a region of its own";
          }
          {
            assertion = otherEntries == [] || proxies != [];
            message = "headscale/${instanceName}: machine '${machine.name}': no address of the entry machines ${lib.concatStringsSep ", " otherEntries} is known, so their forwarded client addresses cannot be believed: put them in a `site` with this machine";
          }
          {
            assertion = otherEntries == [] || config.networking.nftables.enable;
            message = "headscale/${instanceName}: machine '${machine.name}': its entry is another machine: needs `networking.nftables.enable`";
          }
          {
            assertion = !apart || wanted.stun.ipv4 != null || wanted.stun.ipv6 != null;
            message = "headscale/${instanceName}: machine '${machine.name}': its entry is another machine, and a proxy cannot carry STUN: set tls.ingress.stun to this machine's public address, or derp.enable = false";
          }
          {
            assertion = host != settings.baseDomain && !(lib.hasSuffix ".${settings.baseDomain}" host);
            message = "headscale/${instanceName}: baseDomain '${settings.baseDomain}' must not be the server's host '${host}' or a parent of it (Headscale refuses to start)";
          }
        ];

        services.headscale = {
          enable = true;
          settings = lib.mkMerge [
            {
              server_url = settings.serverUrl;
              # Both families: "[::]" is a dual-stack socket on Linux.
              # Behind a proxy on this machine: loopback only.
              listen_addr =
                if behindProxy && otherEntries == []
                then "127.0.0.1:${toString listenPort}"
                else "[::]:${toString listenPort}";
              metrics_listen_addr = "127.0.0.1:9090";
              # A write is on the disk before it counts. With the log
              # (Headscale's default) a power cut takes back the last
              # writes: machines that had joined are strangers again.
              database.sqlite.write_ahead_log = false;
              prefixes = defaultPrefixes;
              policy = {
                mode = "file";
                path = "${policyFile}";
              };
              dns =
                {
                  magic_dns = true;
                  base_domain = settings.baseDomain;
                  override_local_dns = settings.overrideLocalDns;
                  nameservers.global = settings.nameservers;
                }
                # Headscale takes the one or the other
                // (
                  if settings.names == {}
                  then {extra_records = settings.extraRecords;}
                  else {extra_records_path = recordsFile;}
                );
              node.ephemeral.inactivity_timeout = settings.ephemeralTimeout;
              derp = {
                server = {
                  enabled = ownRelay;
                  region_id = 999;
                  region_code = instanceName;
                  region_name = "${instanceName} (Headscale)";
                  stun_listen_addr = "[::]:${toString settings.derp.stunPort}";
                };
                urls = lib.optional settings.derp.tailscaleRelays "https://controlplane.tailscale.com/derpmap/default";
              };
            }
            (lib.mkIf (settings.tls.mode == "letsencrypt") {
              tls.acme = {
                hostname = host;
                challenge_type = "TLS-ALPN-01";
              };
            })
            (lib.mkIf (settings.tls.mode == "files") {
              tls = {
                cert_path = settings.tls.certFile;
                key_path = settings.tls.keyFile;
              };
            })
            # The proxy terminates TLS; Headscale believes X-Forwarded-For
            # from it only (read from the right, so a client's own entry
            # never wins)
            (lib.mkIf behindProxy {
              trusted_proxies =
                ["127.0.0.1/32" "::1/128"]
                ++ map (address:
                  if lib.hasInfix ":" address
                  then "${address}/128"
                  else "${address}/32")
                proxies;
            })
            (lib.mkIf (relayMap.Regions != {}) {
              derp = {
                server.add_region_to_map = ownRelay && !apart;
                paths = ["${pkgs.writeText "headscale-${instanceName}-derp.json" (builtins.toJSON relayMap)}"];
              };
            })
          ];
        };

        # nginx mode (D128): one virtual host for serverUrl's host on the
        # machine's nginx, which other modules share. The control
        # protocol upgrades a POST to a websocket (Upgrade:
        # tailscale-control-protocol) and the DERP relay (/derp) is a
        # long-lived upgraded connection too: no buffering, an hour of
        # quiet allowed. Plain HTTP only redirects (and answers ACME's
        # HTTP-01), as Headscale's own TLS has no port 80 at all.
        services.nginx = lib.mkIf viaNginx {
          enable = true;
          virtualHosts.${host} = {
            enableACME = true;
            forceSSL = true;
            locations."/" = {
              proxyPass = "http://127.0.0.1:${toString listenPort}";
              proxyWebsockets = true;
              recommendedProxySettings = true;
              extraConfig = ''
                proxy_buffering off;
                proxy_read_timeout 3600s;
                proxy_send_timeout 3600s;
              '';
            };
          };
        };

        # The instance's users exist before anyone logs in.
        # Headscale writes its private key at the first start and does not
        # sync it: a power cut soon after leaves an empty file, and a
        # server that refuses to start.
        systemd.services.headscale.serviceConfig = {
          ExecStartPost = ["${lib.getExe' pkgs.coreutils "sync"} -f /var/lib/headscale"];
          # without the file it does not start
          ExecStartPre = lib.mkIf (settings.names != {}) [
            (pkgs.writeShellScript "headscale-${instanceName}-records" ''
              [ -s ${recordsFile} ] || cp --no-preserve=mode ${firstRecords} ${recordsFile}
            '')
          ];
        };
        system = {
          checks = lib.mkIf withPeople [peopleCheck];
          # Headscale's own check before a switch reads every file the
          # configuration names, and runs before anything new is started:
          # the file must be there. These checks run in the order of names.
          preSwitchChecks.clan-headscale-records = lib.mkIf (settings.names != {}) ''
            if [ -d ${stateDir} ] && [ ! -s ${recordsFile} ]; then
              ${lib.getExe' pkgs.coreutils "install"} -m 0644 -o headscale -g headscale ${firstRecords} ${recordsFile}
            fi
          '';
        };

        systemd.services."headscale-${instanceName}-names" = lib.mkIf (settings.names != {}) {
          description = "Names of the ${instanceName} tailnet that stand for one of some machines";
          wantedBy = ["multi-user.target"];
          after = ["headscale.service"];
          serviceConfig = {
            ExecStart = "${lib.getExe pkgs.python3} -I ${./names.py} ${namesConfig}";
            User = "headscale";
            Group = "headscale";
            Restart = "always";
            RestartSec = "5s";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            PrivateDevices = true;
            PrivateTmp = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            ReadWritePaths = [stateDir];
            RestrictAddressFamilies = ["AF_UNIX"];
          };
        };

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
            for user in ${lib.escapeShellArgs (lib.unique (users ++ people))}; do
              if ! ${headscale} users list -o json | jq -e --arg u "$user" 'any(.[]?; .name == $u)' >/dev/null; then
                ${headscale} users create "$user"
              fi
            done
          '';
        };

        # readable as text by the eval tests and by an admin
        environment.etc."headscale/${instanceName}-policy.json".text = builtins.toJSON policy;

        # The first key of a machine that carries tags: used once, and with
        # the tags of the inventory, so nobody types them.
        environment.systemPackages = lib.mkIf (taggedClients != {}) [
          (pkgs.writeShellApplication {
            name = "headscale-${instanceName}-key";
            runtimeInputs = [config.services.headscale.package];
            text = ''
              flags=(--expiry 168h)
              case "''${1:-}" in
              ${lib.concatStrings (lib.mapAttrsToList (name: own: ''
                  ${lib.escapeShellArg name}) tags=${lib.escapeShellArg (lib.concatStringsSep "," own)}${
                    # one machine each, forgotten when it is gone
                    lib.optionalString (roles.client.machines.${name}.settings.elastic or false) " flags=(--ephemeral --expiry 1h)"
                  } ;;
                '')
                taggedClients)}
              *)
                echo "usage: headscale-${instanceName}-key <machine>, for a client that carries tags" >&2
                exit 1
                ;;
              esac
              headscale auth keys create "$tags" "''${flags[@]}"
            '';
          })
        ];

        # What a backup must hold (R3-6): the database, with every node's
        # address, and the keys clients know this server by. A backup
        # service of the clan (clan-core's borgbackup) takes it; without
        # one nothing happens.
        clan.core.state.headscale = {
          folders = [backupDir];
          preBackupScript = ''
            export PATH=${lib.makeBinPath [pkgs.coreutils]}
            umask 077
            mkdir -p ${backupDir}
            ${sqlite} ${stateDir}/db.sqlite ".backup '${backupDir}/db.sqlite.tmp'"
            mv ${backupDir}/db.sqlite.tmp ${backupDir}/db.sqlite
            for key in noise_private.key derp_server_private.key; do
              if [ -e ${stateDir}/$key ]; then cp ${stateDir}/$key ${backupDir}/$key; fi
            done
          '';
          postRestoreScript = ''
            export PATH=${lib.makeBinPath [pkgs.coreutils config.systemd.package]}
            systemctl stop headscale.service
            rm -f ${stateDir}/db.sqlite-wal ${stateDir}/db.sqlite-shm
            for file in db.sqlite noise_private.key derp_server_private.key; do
              if [ -e ${backupDir}/$file ]; then
                install -m 0600 -o headscale -g headscale ${backupDir}/$file ${stateDir}/$file
              fi
            done
            systemctl start headscale.service headscale-${instanceName}-users.service
          '';
        };

        networking = lib.mkMerge [
          # behind `ingress` the port is the entry machines' only
          (lib.mkIf viaIngress (entry.firewall "headscale-${instanceName}" [settings.tls.backendPort]))
          {
            firewall = {
              allowedTCPPorts = lib.optional (!viaIngress) settings.port ++ lib.optional viaNginx 80;
              allowedUDPPorts = lib.optional ownRelay settings.derp.stunPort;
              extraCommands = lib.mkIf (lim.enable && !config.networking.nftables.enable) iptCommands;
            };
            nftables.tables."headscale-${instanceName}" = lib.mkIf (lim.enable && config.networking.nftables.enable) {
              family = "inet";
              content = nftTable;
            };
          }
        ];
      };
    };
  };

  roles.relay = {
    description = "Carries traffic between tailnet machines that find no direct path (DERP and STUN)";
    interface = {lib, ...}: let
      inherit (lib) mkOption types;
    in {
      options = {
        hostname = mkOption {
          type = types.strMatching "[a-z0-9.-]+";
          example = "relay-0.infra.example.org";
          description = "The name clients dial, with a certificate for it. Its DNS records point straight at this machine.";
        };
        region = mkOption {
          type = types.ints.between 900 998;
          example = 900;
          description = "The relay's number in the relay map, one of its own per relay. 999 is Headscale's own relay.";
        };
        port = mkOption {
          type = types.port;
          default = 443;
          description = "The relay's TCP port (TLS, both families).";
        };
        listen = {
          ipv4 = mkOption {
            type = types.nullOr (types.strMatching "[0-9.]+");
            default = null;
            example = "192.0.2.10";
            description = "The one IPv4 address of this machine the relay listens on, TLS and STUN. With `listen.ipv4` and `listen.ipv6` both null it listens on every address; with one of them it serves that family only. For a machine whose other addresses (a floating one) serve something else on the same port. The machine itself must hold the address.";
          };
          ipv6 = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f:]+");
            default = null;
            example = "2001:db8::10";
            description = "The one IPv6 address, like `listen.ipv4`.";
          };
        };
        stunPort = mkOption {
          type = types.port;
          default = 3478;
          description = "STUN port (UDP).";
        };
        admissionPort = mkOption {
          type = types.port;
          default = 17995;
          description = "TCP port on loopback where the relay asks who may use it. What answers there asks Headscale.";
        };
        tls = {
          mode = mkOption {
            type = types.enum ["letsencrypt" "files"];
            default = "letsencrypt";
            description = "letsencrypt: the relay's own ACME client, checked on `port`, which must be 443. files: `certFile` and `keyFile`.";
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
        files = settings.tls.mode == "files";
        servers = lib.attrValues (roles.server.machines or {});
        unit = "headscale-${instanceName}-relay";
        # derper listens on every address or on one. So one process per
        # address, and with two they forward to each other (a mesh): to the
        # clients they are one relay.
        bound = lib.filterAttrs (_: address: address != null) settings.listen;
        meshed = lib.length (lib.attrNames bound) == 2;
        processes =
          if bound == {}
          then {
            ${unit} = {
              address = "";
              key = "derper.key";
              other = null;
            };
          }
          else
            lib.mapAttrs' (family: address:
              lib.nameValuePair "${unit}-${family}" {
                address =
                  if family == "ipv6"
                  then "[${address}]"
                  else address;
                key = "derper-${family}.key";
                other =
                  if meshed
                  then lib.head (lib.attrValues (removeAttrs bound [family]))
                  else null;
              })
            bound;
      in {
        assertions = [
          {
            assertion = servers != [];
            message = "headscale/${instanceName}: relay '${machine.name}' has no server in the instance";
          }
          {
            assertion = files || settings.port == 443;
            message = "headscale/${instanceName}: relay '${machine.name}': tls.mode = \"letsencrypt\" is checked on port 443; leave `port` at 443 or give files";
          }
          {
            assertion = !files || (settings.tls.certFile != null && settings.tls.keyFile != null);
            message = "headscale/${instanceName}: relay '${machine.name}': tls.mode = \"files\" needs tls.certFile and tls.keyFile";
          }
          {
            assertion = !((roles.server.machines or {}) ? ${machine.name});
            message = "headscale/${instanceName}: '${machine.name}' is the server; a relay is another machine, so that it outlives this one";
          }
        ];

        systemd.services =
          {
            # derper reads "503" of a web front as a no (D296)
            "${unit}-admission" = {
              description = "Ask Headscale who may use the relay of ${instanceName}";
              wantedBy = ["multi-user.target"];
              environment.SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
              serviceConfig = {
                ExecStart = "${lib.getExe pkgs.python3} -I ${./relay_admission.py} ${toString settings.admissionPort} ${(lib.head servers).settings.serverUrl}/verify";
                DynamicUser = true;
                Restart = "always";
                RestartSec = "2s";
                CapabilityBoundingSet = "";
                LockPersonality = true;
                MemoryDenyWriteExecute = true;
                NoNewPrivileges = true;
                PrivateDevices = true;
                ProtectClock = true;
                ProtectControlGroups = true;
                ProtectHome = true;
                ProtectHostname = true;
                ProtectKernelLogs = true;
                ProtectKernelModules = true;
                ProtectKernelTunables = true;
                ProtectSystem = "strict";
                RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
                RestrictNamespaces = true;
                RestrictRealtime = true;
                SystemCallArchitectures = "native";
                SystemCallFilter = ["@system-service"];
              };
            };
          }
          // lib.mapAttrs (name: process: {
            description = "Tailscale relay (DERP and STUN) of ${instanceName}";
            wantedBy = ["multi-user.target"];
            wants = ["network-online.target"];
            after = ["network-online.target" "${unit}-admission.service"];
            # derper wants <hostname>.crt and .key in one directory
            preStart =
              lib.optionalString files ''
                install -m 0400 "$CREDENTIALS_DIRECTORY/cert" "$RUNTIME_DIRECTORY/${settings.hostname}.crt"
                install -m 0400 "$CREDENTIALS_DIRECTORY/key" "$RUNTIME_DIRECTORY/${settings.hostname}.key"
              ''
              # the secret of the two processes; the first one makes it
              + lib.optionalString meshed ''
                if [ ! -s "$STATE_DIRECTORY/mesh.key" ]; then
                  umask 077
                  od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' > "$STATE_DIRECTORY/mesh.key.$$"
                  sync "$STATE_DIRECTORY/mesh.key.$$"
                  ln "$STATE_DIRECTORY/mesh.key.$$" "$STATE_DIRECTORY/mesh.key" || true
                  rm "$STATE_DIRECTORY/mesh.key.$$"
                fi
              '';
            serviceConfig = {
              ExecStart = lib.concatStringsSep " " ([
                  (lib.getExe' pkgs.tailscale.derper "derper")
                  "-a=${process.address}:${toString settings.port}"
                  "-http-port=-1"
                  "-hostname=${settings.hostname}"
                  "-c=/var/lib/${unit}/${process.key}"
                  "-stun-port=${toString settings.stunPort}"
                  (
                    if files
                    then "-certmode=manual -certdir=/run/${name}"
                    else "-certmode=letsencrypt -certdir=/var/lib/${unit}/certs"
                  )
                  # only machines of this tailnet; while Headscale is down the
                  # relay lets everyone in, so that it is of use just then
                  "-verify-client-url=http://127.0.0.1:${toString settings.admissionPort}/"
                ]
                ++ lib.optionals (process.other != null) [
                  "-mesh-psk-file=/var/lib/${unit}/mesh.key"
                  "-mesh-with=${settings.hostname}:${toString settings.port}/${process.other}"
                ]);
              LoadCredential = lib.mkIf files ["cert:${settings.tls.certFile}" "key:${settings.tls.keyFile}"];
              DynamicUser = true;
              # one user for both processes: they share the mesh key, and the
              # certificates of the ACME client with its answers to challenges
              User = lib.substring 0 31 "relay-${instanceName}";
              StateDirectory = unit;
              StateDirectoryMode = "0700";
              RuntimeDirectory = name;
              RuntimeDirectoryMode = "0700";
              Restart = "always";
              RestartSec = "5s";
              AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
              CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
              LockPersonality = true;
              MemoryDenyWriteExecute = true;
              NoNewPrivileges = true;
              PrivateDevices = true;
              ProtectClock = true;
              ProtectControlGroups = true;
              ProtectHome = true;
              ProtectHostname = true;
              ProtectKernelLogs = true;
              ProtectKernelModules = true;
              ProtectKernelTunables = true;
              ProtectSystem = "strict";
              RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
              RestrictNamespaces = true;
              RestrictRealtime = true;
              SystemCallArchitectures = "native";
              SystemCallFilter = ["@system-service"];
            };
          })
          processes;

        networking.firewall = {
          allowedTCPPorts = [settings.port];
          allowedUDPPorts = [settings.stunPort];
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
          description = "File holding the pre-auth key. null: on the instance's server, a one-hour key the server makes itself at boot; on a machine that carries tags, its own clan var headscale-<instance>-machine-authkey, filled from `headscale-<instance>-key <machine>` on the server; elsewhere the instance's shared clan var headscale-<instance>-authkey (prompted once).";
        };
        elastic = mkOption {
          type = types.bool;
          default = false;
          description = "The machine is the image of elastic workers (the role `elastic` of `k3s`): its key and its name come from the provider at boot, and it is no peer of the clan network.";
        };
        mtu = mkOption {
          type = types.ints.between 1280 1420;
          default = 1360;
          description = "MTU of `tailscale0`; the same on every machine of a clan. 1420 is the most that fits a public path of 1500 bytes. 1280 is Tailscale's own value, for machines that roam through networks with a smaller path (a phone's hotspot, some hotels).";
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
        user = mkOption {
          type = types.nullOr (types.strMatching "[a-z][a-z0-9-]*");
          default = null;
          example = "ann";
          description = "The person whose device this machine is, one of the server's `people`. Its key is that user's, and it reaches what their groups reach. Never beside a tag.";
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
        trustInterface = mkOption {
          type = types.bool;
          default = false;
          description = "Open the firewall for everything arriving on tailscale0 (the policy still decides who reaches the node). false: only the ports a service opens on tailscale0.";
        };
        systray = mkOption {
          type = types.nullOr types.bool;
          default = null;
          description = "Run `tailscale systray` in every graphical session. null: when the machine has a graphical desktop (`services.graphical-desktop.enable`).";
        };
        operatorFollowsSession = mkOption {
          type = types.nullOr types.bool;
          default = null;
          description = "Whoever starts a graphical session becomes the Tailscale operator, so the tray connects and switches without sudo. tailscaled takes one operator: the last desktop user to log in holds it. Each normal user may run exactly `tailscale set --operator=<self>` through sudo without a password, nothing else. null: when the tray runs.";
        };
        groForwarding = mkOption {
          type = types.nullOr types.bool;
          default = null;
          description = "UDP GRO forwarding on the default-route link (Tailscale's throughput tuning for forwarding nodes), set at boot and again whenever a link comes up. null: on a subnet router (`advertiseRoutes`). Leave it off on a Cilium device (host-tuning refuses it there).";
        };
        clanNetwork = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Export this machine as a peer of the instance's clan network (D147): the clan CLI reaches it at its MagicDNS name, `<machine>.<domain>`, before any lower network and before `clan.core.networking.targetHost`.";
          };
          domain = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "tail.infra.example.org";
            description = "The MagicDNS domain of the tailnet. null: the instance's server's `baseDomain`; in a client-only instance, no peer is exported.";
          };
          user = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "SSH user the clan CLI connects as over the tailnet. null: root.";
          };
          port = mkOption {
            type = types.port;
            default = 22;
            description = "SSH port the clan CLI connects to over the tailnet.";
          };
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      mkExports,
      exports,
      roles,
      ...
    }: let
      # D147: the machine's MagicDNS name is its address on the clan
      # network. Known from the instance's server; a client-only instance
      # names the domain itself or exports no peer.
      peerServers = lib.attrValues (roles.server.machines or {});
      peerDomain =
        if settings.clanNetwork.domain != null
        then settings.clanNetwork.domain
        else if peerServers != []
        then (lib.head peerServers).settings.baseDomain
        else null;
    in {
      exports = mkExports ({
          # tailscaled gives the addresses at run time (specs/ingress.md §7.2)
          private_network = {
            interface = "tailscale0";
            inherit (settings) mtu;
            hostname =
              if peerDomain != null
              then "${machine.name}.${peerDomain}"
              else null;
          };
        }
        // lib.optionalAttrs (settings.clanNetwork.enable && !settings.elastic && peerDomain != null) {
          peer = {
            hosts = [{plain = "${machine.name}.${peerDomain}";}];
            inherit (settings.clanNetwork) port user;
          };
        });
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
        onServer = (roles.server.machines or {}) ? ${machine.name};
        selfKey = settings.authKeyFile == null && onServer;
        tags = lib.unique (settings.tags ++ askedTagsOf exports machine.name);
        keyVar =
          if tags != [] || settings.user != null
          then "headscale-${instanceName}-machine-authkey"
          else "headscale-${instanceName}-authkey";
        selfKeyFile = "/run/headscale-${instanceName}/self-authkey";
        authKeyFile =
          if settings.elastic
          then (import ../../lib/elastic {}).files.authKey
          else if settings.authKeyFile != null
          then settings.authKeyFile
          else if selfKey
          then selfKeyFile
          else config.clan.core.vars.generators.${keyVar}.files.authkey.path;
        tailscale = lib.getExe' config.services.tailscale.package "tailscale";
        systray =
          if settings.systray != null
          then settings.systray
          else config.services.graphical-desktop.enable;
        operator =
          if settings.operatorFollowsSession != null
          then settings.operatorFollowsSession
          else systray;
        gro =
          if settings.groForwarding != null
          then settings.groForwarding
          else router;
        humans = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser) config.users.users);
        groScript = pkgs.writeShellScript "tailscale-gro-forwarding" ''
          dev=$(${pkgs.iproute2}/bin/ip -o route get 192.0.2.1 2>/dev/null | ${pkgs.gawk}/bin/awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}')
          [ -n "$dev" ] || exit 0
          ${pkgs.ethtool}/bin/ethtool -K "$dev" rx-udp-gro-forwarding on rx-gro-list off || true
        '';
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
          {
            assertion = settings.user == null || tags == [];
            message = "headscale/${instanceName}: client '${machine.name}' has `user` and a tag (${lib.concatStringsSep ", " tags}): a tagged machine belongs to no person";
          }
        ];

        clan.core.vars.generators.${keyVar} = lib.mkIf (settings.authKeyFile == null && !onServer && !settings.elastic) {
          share = tags == [] && settings.user == null;
          prompts.authkey = {
            description =
              if settings.user != null
              then "Key of ${machine.name}, used once (on the server: headscale auth keys create ${settings.user} --expiry 1h)"
              else if tags == []
              then "Reusable pre-auth key of the ${instanceName} user (headscale auth keys create ${instanceName} --reusable)"
              else "Key of ${machine.name}, used once (on the server: headscale-${instanceName}-key ${machine.name})";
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
          extraUpFlags = (["--login-server=${toString loginServer}"] ++ lib.optional (!settings.elastic) "--hostname=${machine.name}") ++ setFlags;
          extraSetFlags = setFlags;
        };

        # No key, no login: without the file, nixpkgs' autoconnect falls
        # back to an interactive login and leaves a pending registration
        # on the server.
        systemd.services = {
          tailscaled = {
            environment.TS_DEBUG_MTU = toString settings.mtu;
            # The network of everything after it: it never gives up (D292)
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig.RestartSec = "2s";
          };
          tailscaled-autoconnect = {
            unitConfig = {
              ConditionPathExists = authKeyFile;
              # the server may be unreachable at boot: keep trying
              StartLimitIntervalSec = 0;
            };
            serviceConfig = {
              Restart = "on-failure";
              RestartSec = "5s";
            };
            after = lib.optional selfKey "headscale-${instanceName}-self-key.service";
            wants = lib.optional selfKey "headscale-${instanceName}-self-key.service";
          };
          # A single-use key valid one hour, of the node's tags (Headscale
          # takes tags from the key only) or else of the instance's user: made
          # at every boot, used only while the node is not logged in.
          "headscale-${instanceName}-self-key" = lib.mkIf selfKey {
            description = "Headscale ${instanceName}: the server's own pre-auth key";
            wantedBy = ["multi-user.target"];
            after = ["headscale-${instanceName}-users.service"];
            requires = ["headscale-${instanceName}-users.service"];
            before = ["tailscaled-autoconnect.service"];
            path = [config.services.headscale.package];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              RuntimeDirectory = "headscale-${instanceName}";
              RuntimeDirectoryPreserve = true;
              UMask = "0077";
            };
            script = ''
              headscale auth keys create ${
                lib.escapeShellArg (
                  if tags != []
                  then lib.concatStringsSep "," tags
                  else if settings.user != null
                  then settings.user
                  else instanceName
                )
              } --expiry 1h > ${selfKeyFile}.tmp
              mv ${selfKeyFile}.tmp ${selfKeyFile}
            '';
          };
        };

        systemd.services.tailscale-gro-forwarding = lib.mkIf gro {
          description = "UDP GRO forwarding on the default-route link (Tailscale)";
          wantedBy = ["multi-user.target"];
          wants = ["network-online.target"];
          after = ["network-online.target"];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = groScript;
          };
        };
        # again whenever a link comes up, from whichever manager runs
        networking.networkmanager = lib.mkIf config.networking.networkmanager.enable {
          unmanaged = ["tailscale0"];
          dispatcherScripts = lib.optional gro {
            type = "basic";
            source = pkgs.writeShellScript "50-tailscale-gro" ''
              [ "$2" = up ] || exit 0
              exec ${groScript}
            '';
          };
        };
        services.networkd-dispatcher = lib.mkIf (gro && config.systemd.network.enable) {
          enable = true;
          rules."50-tailscale-gro" = {
            onState = ["routable"];
            script = "#!${pkgs.runtimeShell}\nexec ${groScript}\n";
          };
        };

        # The driver's 500 packets overflow under one fast sender, which
        # gets no word of it.
        services.udev.extraRules = ''
          ACTION=="add", SUBSYSTEM=="net", KERNEL=="tailscale0", ATTR{tx_queue_len}="10000"
        '';

        networking.firewall = {
          trustedInterfaces = lib.mkIf settings.trustInterface ["tailscale0"];
          # replies from the tailnet come back on tailscale0 by policy
          # routing; strict reverse-path filtering drops them
          checkReversePath = lib.mkDefault "loose";
        };

        # The tray in every graphical session; with the operator rule the
        # session's user takes the operator first ("-": a user without the
        # rule still gets the tray).
        systemd.user.services.tailscale-systray = lib.mkIf systray {
          description = "Tailscale tray";
          after = ["graphical-session.target"];
          partOf = ["graphical-session.target"];
          wantedBy = ["graphical-session.target"];
          serviceConfig = {
            Restart = "on-failure";
            RestartSec = "5s";
            ExecStartPre = lib.mkIf operator "-/run/wrappers/bin/sudo -n ${tailscale} set --operator=%u";
            ExecStart = "${tailscale} systray";
          };
        };
        security.sudo.extraRules = lib.mkIf operator (map (user: {
            users = [user];
            commands = [
              {
                command = "${tailscale} set --operator=${user}";
                options = ["NOPASSWD"];
              }
            ];
          })
          humans);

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
