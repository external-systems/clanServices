# nix-unit for the mdmesh service (specs/mdmesh.md): what each placement
# of the entry renders, and the refusals.
{
  module,
  clanLib,
  lib,
  exportInterfaces,
  ingress,
  netif,
  ...
}: let
  names = ["apps" "gate"];
  fleet = {
    entries ? ["apps"],
    settings ? {},
    front ? {},
    withSite ? true,
    more ? {},
  }:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces;
      machines = lib.genAttrs names (_: {nixpkgs.hostPlatform = "x86_64-linux";});
      modules = {
        mdmesh = module;
        inherit ingress netif;
        lan-network = lib.modules.importApply ../../../tests/lan-network.nix {inherit clanLib;};
      };
      inventory.instances =
        lib.mapAttrs (_: i: {
          module = {
            name = i.service;
            input = "self";
          };
          inherit (i) roles;
        }) ({
            front = {
              service = "ingress";
              roles = {
                entry.machines = lib.genAttrs entries (_: {
                  settings =
                    lib.recursiveUpdate {
                      acme.email = "admin@example.com";
                      limits.timeouts.read = 1800;
                    }
                    front;
                });
              };
            };
            demo = {
              service = "mdmesh";
              roles.server.machines.apps.settings =
                lib.recursiveUpdate {
                  hostname = "mdm.example.com";
                  ingress.instance = "front";
                }
                settings;
            };
          }
          // lib.optionalAttrs withSite {
            lan = {
              service = "netif";
              roles.default.machines = lib.listToAttrs (lib.imap1 (n: name:
                  lib.nameValuePair name {
                    settings.links.lan = {
                      interface = "eth1";
                      static.ipv4 = ["192.0.2.${toString n}/24"];
                      static.ipv6 = ["2001:db8:1::${toString n}/64"];
                      ra = false;
                    };
                  })
                names);
            };
            home = {
              service = "lan-network";
              roles.host = {
                settings = {
                  link = "lan";
                };
                machines = lib.genAttrs names (_: {});
              };
            };
          }
          // more);
    }).config.nixosConfigurations;
  failed = config: map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  refuses = text: args: machine: {
    expr = lib.any (lib.hasInfix text) (failed (fleet args).${machine}.config);
    expected = true;
  };
  webOf = config: let
    web = config.virtualisation.oci-containers.containers.mdmesh-web;
  in {
    inherit (web) ports;
    trusted = web.environment.EDGE_TRUSTED_PROXIES;
  };
in {
  test_entryOnTheSameMachine = {
    expr = let
      c = (fleet {}).apps.config;
      route = builtins.fromJSON c.environment.etc."ingress/front/backend-mdmesh-demo.yaml".source.text;
    in
      webOf c
      // {
        servers = lib.concatMap (s: s.loadBalancer.servers) (lib.attrValues route.http.services);
        password = c.clan.core.vars.generators.mdmesh-demo.files.admin-password.deploy;
        noFileServer = c.systemd.services ? mdmesh-apks;
        # netif leaves the containers' bridge alone
        bridgeClaimed = lib.elem "^mdmesh0" c.networking.ifstate.settings.parameters.ignore.ifname;
        problems = lib.filter (lib.hasPrefix "mdmesh") (failed c);
      };
    expected = {
      ports = ["127.0.0.1:8090:8080"];
      trusted = "host";
      servers = [{url = "http://127.0.0.1:8090";}];
      password = false;
      noFileServer = false;
      bridgeClaimed = true;
      problems = [];
    };
  };

  test_entryOnAnotherMachine = {
    expr = let
      f = fleet {
        entries = ["gate"];
        settings.apks.directory = "/etc/mdmesh/apks";
      };
      c = f.apps.config;
    in
      webOf c
      // {
        fileServer = c.systemd.services ? mdmesh-apks;
        routes = builtins.filter (lib.hasPrefix "ingress/front/backend-") (builtins.attrNames f.gate.config.environment.etc);
        problems = lib.filter (lib.hasPrefix "mdmesh") (failed c);
      };
    expected = {
      ports = ["0.0.0.0:8090:8080"];
      trusted = "192.0.2.2,2001:db8:1::2";
      fileServer = true;
      routes = ["ingress/front/backend-mdmesh-demo-apks.yaml" "ingress/front/backend-mdmesh-demo.yaml"];
      problems = [];
    };
  };

  # The console behind a middleware, the devices' paths not
  test_consoleMiddlewares = {
    expr = let
      c =
        (fleet {
          front.middlewares.home.ipAllowList.sourceRange = ["192.0.2.0/24"];
          settings = {
            apks.directory = "/etc/mdmesh/apks";
            console.middlewares = ["home"];
          };
        }).apps.config;
      files = lib.filterAttrs (name: _: lib.hasPrefix "ingress/front/backend-" name) c.environment.etc;
      routers = lib.concatMap (f: lib.attrValues (builtins.fromJSON f.source.text).http.routers) (lib.attrValues files);
    in {
      routes = lib.listToAttrs (map (r: lib.nameValuePair r.rule (r.middlewares or [])) routers);
      problems = lib.filter (m: lib.hasPrefix "mdmesh" m || lib.hasPrefix "ingress" m) (failed c);
    };
    expected = {
      routes = {
        "Host(`mdm.example.com`)" = ["home@file"];
        "Host(`mdm.example.com`) && PathPrefix(`/agent/ws/`)" = [];
        "Host(`mdm.example.com`) && PathPrefix(`/apks/`)" = [];
        "Host(`mdm.example.com`) && PathPrefix(`/files/`)" = [];
        "Host(`mdm.example.com`) && PathPrefix(`/rest/public/agent/`)" = [];
        "Host(`mdm.example.com`) && PathPrefix(`/update/agent.apk`)" = [];
      };
      problems = [];
    };
  };
  test_refusesAnUnknownMiddleware = refuses "names the middleware 'nobody'" {settings.console.middlewares = ["nobody"];} "apps";

  # MDMesh's edge believes this machine or others, not both
  test_refusesBothPlacements = refuses "MDMesh's edge cannot believe both" {entries = names;} "apps";
  test_refusesAnUnknownEntryAddress =
    refuses "no address of the entry machines gate is known" {
      entries = ["gate"];
      withSite = false;
    } "apps";
  test_refusesNoInstance = refuses "exactly one of ingress.instance and ingress.tag" {settings.ingress.instance = null;} "apps";
  test_refusesAShortReadTimeout = refuses "ingress/front" {front.limits.timeouts.read = 60;} "apps";
  test_refusesTwoOnOneMachine = refuses "one per machine" {
    more.second = {
      service = "mdmesh";
      roles.server.machines.apps.settings = {
        hostname = "two.example.com";
        ingress.instance = "front";
      };
    };
  } "apps";
}
