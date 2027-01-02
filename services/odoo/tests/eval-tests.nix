# nix-unit for the odoo service (specs/odoo.md): what each placement of
# the entry renders, several instances on a machine, and the refusals.
{
  clanLib,
  lib,
  modules,
  exportInterfaces,
  ...
}: let
  names = ["apps" "gate" "head"];
  odoo = machine: settings: {
    service = "odoo";
    roles.server.machines.${machine}.settings =
      lib.recursiveUpdate {
        hostname = "erp.example.com";
        ingress.instance = "front";
      }
      settings;
  };
  fleet = {
    entry ? "apps",
    settings ? {},
    front ? {},
    more ? {},
  }:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces modules;
      machines = lib.genAttrs names (_: {nixpkgs.hostPlatform = "x86_64-linux";});
      inventory.instances =
        lib.mapAttrs (_: i: {
          module = {
            name = i.service;
            input = "self";
          };
          inherit (i) roles;
        }) ({
            tailnet = {
              service = "headscale";
              roles = {
                server.machines.head.settings = {
                  serverUrl = "https://head.example.com";
                  baseDomain = "tail.example";
                };
                client.machines = lib.genAttrs ["apps" "gate"] (_: {});
              };
            };
            front = {
              service = "ingress";
              roles.entry.machines.${entry}.settings = lib.recursiveUpdate {acme.email = "admin@example.com";} front;
            };
            erp = odoo "apps" settings;
          }
          // more);
    }).config;
  configOf = args: machine: (fleet args).nixosConfigurations.${machine}.config;
  failed = config: map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  refuses = text: args: machine: {
    expr = lib.any (lib.hasInfix text) (failed (configOf args machine));
    expected = true;
  };
  own = config: lib.filter (m: lib.hasPrefix "odoo" m || lib.hasPrefix "ingress" m) (failed config);
  routesOf = config: lib.filterAttrs (name: _: lib.hasPrefix "ingress/front/backend-" name) config.environment.etc;
  serversOf = config: lib.mapAttrs' (name: f: lib.nameValuePair (lib.removePrefix "ingress/front/backend-" name) (lib.concatMap (s: map (server: server.url) s.loadBalancer.servers) (lib.attrValues (builtins.fromJSON f.source.text).http.services))) (routesOf config);
  tailnetOf = evaluated: service: machine:
    lib.concatMap (value: lib.optional ((value.tailnet or null) != null) {inherit (value.tailnet) tags grants;})
    (lib.attrValues (clanLib.selectExports (scope: scope.serviceName == service && scope.machineName == machine) evaluated.exports));
in {
  test_entryOnTheSameMachine = {
    expr = let
      evaluated = fleet {};
      c = evaluated.nixosConfigurations.apps.config;
    in {
      servers = serversOf c;
      password = c.clan.core.vars.generators.odoo-erp.files.admin-password.deploy;
      tags = tailnetOf evaluated "odoo" "apps";
      gate = c.networking.nftables.tables ? ingress-entries-odoo-erp;
      metrics = c.systemd.services ? odoo-erp-metrics;
      backup = [(lib.elem "/var/lib/odoo-erp" c.clan.core.state.odoo-erp.folders) (c.clan.core.postgresql.databases ? odoo-erp)];
      problems = own c;
    };
    expected = {
      servers = {
        "odoo-erp.yaml" = ["http://127.0.0.1:8069"];
        "odoo-erp-websocket.yaml" = ["http://127.0.0.1:8070"];
      };
      password = false;
      tags = [
        {
          tags = [];
          grants = [];
        }
      ];
      gate = false;
      metrics = false;
      backup = [true true];
      problems = [];
    };
  };

  # D315: nobody knows an address before the machines run
  test_entryOverTheTailnet = {
    expr = let
      evaluated = fleet {entry = "gate";};
      c = evaluated.nixosConfigurations.apps.config;
      gate = evaluated.nixosConfigurations.gate.config;
      table = c.networking.nftables.tables.ingress-entries-odoo-erp.content;
    in {
      servers = serversOf gate;
      backend = tailnetOf evaluated "odoo" "apps";
      entry = lib.any (t: lib.elem "tag:ingress-entry-front" t.tags) (tailnetOf evaluated "ingress" "gate");
      query = {inherit (c.clanServices.tailnetPeers.queries.ingress-entries-odoo-erp) tags required;};
      closed = map (text: lib.hasInfix text table) [
        ''iifname "tailscale0" tcp dport { 8069, 8070 } ip saddr != @entries4 counter drop''
        ''iifname "tailscale0" tcp dport { 8069, 8070 } ip6 saddr != @entries6 counter drop''
      ];
      problems = own c ++ own gate;
    };
    expected = {
      servers = {
        "odoo-erp.yaml" = ["http://apps.tail.example:8069"];
        "odoo-erp-websocket.yaml" = ["http://apps.tail.example:8070"];
      };
      backend = [
        {
          tags = ["tag:ingress-backend-apps"];
          grants = [
            {
              src = ["tag:ingress-entry-front"];
              dst = ["tag:ingress-backend-apps"];
              ip = ["tcp:8069" "tcp:8070"];
            }
          ];
        }
      ];
      entry = true;
      query = {
        tags = ["tag:ingress-entry-front"];
        required = false;
      };
      closed = [true true];
      problems = [];
    };
  };

  # 0 to n on a machine, each with its own everything
  test_twoOnOneMachine = {
    expr = let
      c =
        configOf {
          more.shop = odoo "apps" {
            hostname = "shop.example.com";
            version = "19";
            port = 8071;
          };
        }
        "apps";
    in {
      units = lib.filter (name: lib.hasPrefix "odoo-" name) (lib.attrNames c.systemd.services);
      databases = lib.filter (lib.hasPrefix "odoo-") (lib.attrNames c.clan.core.postgresql.databases);
      # a failed login of each site counts
      rules = lib.length (lib.attrNames (routesOf c));
      problems = own c;
    };
    expected = {
      units = ["odoo-erp" "odoo-shop"];
      databases = ["odoo-erp" "odoo-shop"];
      rules = 4;
      problems = [];
    };
  };

  test_onlyOnATargetOfMonitoring = {
    expr = let
      c =
        configOf {
          more.watch = {
            service = "monitoring";
            roles = {
              server.machines.gate = {};
              target.machines.apps = {};
            };
          };
        }
        "apps";
    in [(c.systemd.services ? odoo-erp-metrics) (c.systemd.timers ? odoo-erp-metrics)];
    expected = [true true];
  };

  test_refusesASharedPort = refuses "share the port 8070" {
    more.shop = odoo "apps" {
      hostname = "shop.example.com";
      port = 8070;
    };
  } "apps";
  test_refusesNoInstance = refuses "exactly one of ingress.instance and ingress.tag" {settings.ingress.instance = null;} "apps";
  test_refusesBothInstanceAndTag = refuses "exactly one of ingress.instance and ingress.tag" {settings.ingress.tag = "public";} "apps";
  test_refusesABadName = refuses "a letter first" {more."9shop" = odoo "apps" {port = 8071;};} "apps";
  test_refusesAnUnknownMiddleware = refuses "names the middleware 'nobody'" {settings.middlewares = ["nobody"];} "apps";
  test_refusesALongUpload = refuses "ingress/front" {settings.uploadSeconds = 600;} "apps";
  test_takesALongUploadTheEntryAllows = {
    expr = own (configOf {
      settings.uploadSeconds = 600;
      front.limits.timeouts.read = 600;
    } "apps");
    expected = [];
  };
}
