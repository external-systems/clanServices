{
  module,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  machineConfigs = lib.genAttrs ["mon" "alpha" "plain"] (_: {
    nixpkgs.hostPlatform = "x86_64-linux";
  });
  # a stand-in for routed-fabric: it only exports the transport facts
  transport = {
    _class = "clan.service";
    manifest = {
      name = "transport";
      description = "A test transport";
      readme = "A test service: it exports node_transport and renders nothing.";
      exports.out = ["node_transport"];
    };
    roles.default = {
      description = "A fabric member";
      interface = {lib, ...}: {
        options.index = lib.mkOption {
          type = lib.types.int;
          description = "The member's number.";
        };
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports {
          node_transport = {
            schemaVersion = 1;
            ipv4 = "192.168.77.${toString settings.index}";
            ipv6 = "fd00:77::${toString settings.index}";
            asn = 4200000000 + settings.index;
            interfaces = {
              rf0 = {};
              rt0.outside = true;
            };
          };
        };
        nixosModule = {};
      };
    };
  };
  baseInventory.instances = {
    mesh = {
      module.name = "transport";
      module.input = "self";
      roles.default.machines = {
        mon.settings.index = 3;
        alpha.settings.index = 1;
      };
    };
    monitoring = {
      module.name = "monitoring";
      module.input = "self";
      roles.server.machines.mon.settings.clusters = ["k3s"];
      roles.target.machines = {
        mon = {};
        alpha = {};
      };
    };
  };
  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces inventory;
      machines = machineConfigs;
      modules = {
        inherit transport;
        monitoring = module;
      };
    };
  configsOf = inventory: lib.mapAttrs (_: machine: machine.config) (mkEvaled inventory).config.nixosConfigurations;
  base = configsOf baseInventory;
  with' = patch: configsOf (lib.recursiveUpdate baseInventory patch);
  failedAssertion = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  exported = builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "monitoring" && scope.machineName == "mon" && scope.roleName == "server") (mkEvaled baseInventory).config.exports));
in {
  # One whole configuration per role evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [base.mon base.alpha];

  # specs/host-services.md §9.1: every listener binds the fabric
  # loopback; Grafana's secrets are clan vars read from files.
  test_listeners = {
    expr = {
      prometheus = "${base.mon.services.prometheus.listenAddress}:${toString base.mon.services.prometheus.port}";
      receiver = lib.elem "--web.enable-remote-write-receiver" base.mon.services.prometheus.extraFlags;
      alertmanager = base.mon.services.prometheus.alertmanager.listenAddress;
      grafana = base.mon.services.grafana.settings.server.http_addr;
      password = lib.hasPrefix "$__file{" base.mon.services.grafana.settings.security.admin_password;
      exporter = base.alpha.services.prometheus.exporters.node.listenAddress;
      targets =
        map (entry: {
          inherit (entry) targets;
          inherit (entry.labels) instance;
        })
        (builtins.head base.mon.services.prometheus.scrapeConfigs).static_configs;
    };
    expected = {
      prometheus = "192.168.77.3:9090";
      receiver = true;
      alertmanager = "192.168.77.3";
      grafana = "192.168.77.3";
      password = true;
      exporter = "192.168.77.1";
      targets = [
        {
          targets = ["192.168.77.1:9100"];
          instance = "alpha";
        }
        {
          targets = ["192.168.77.3:9100"];
          instance = "mon";
        }
      ];
    };
  };

  # The server exports what it needs and writes no policy: the node
  # ports for the clusters' nodes, the endpoint for their pods.
  test_export = {
    expr = {
      inherit (exported.host_service) scrape;
      endpoint = exported.host_service.endpoints.remote-write;
    };
    expected = {
      scrape = {
        clusters = ["k3s"];
        nodePorts = [9100 9962];
        podPorts = [];
      };
      endpoint = {
        port = 9090;
        protocol = "tcp";
        kind = "host";
        fromClusters = ["k3s"];
      };
    };
  };

  # A target opens its exporter to the servers only, on the fabric
  # links only (never a link outside the fabric).
  test_targetRow = {
    expr = base.alpha.networking.firewall.extraInputRules;
    expected = ''
      iifname { "rf0" } ip saddr 192.168.77.3 tcp dport 9100 accept
      iifname { "rf0" } ip6 saddr fd00:77::3 tcp dport 9100 accept
    '';
  };

  # A machine outside the fabric is no target and no server.
  test_assertions = {
    expr = {
      target = failedAssertion (with' {instances.monitoring.roles.target.machines.plain = {};}).plain "holds no routed-fabric role";
      server = failedAssertion (with' {instances.monitoring.roles.target.machines.plain = {};}).mon "these targets hold no routed-fabric role: plain";
      clean = failedAssertion base.mon "monitoring/";
    };
    expected = {
      target = true;
      server = true;
      clean = false;
    };
  };
}
