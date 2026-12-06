{
  module,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  machineConfigs = lib.genAttrs ["mon" "alpha" "beta" "plain"] (_: {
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
            interfaces.rf0 = {};
          };
        };
        nixosModule = {};
      };
    };
  };
  # stand-in for a kube service: only exports the cluster's members
  cluster = {
    _class = "clan.service";
    manifest = {
      name = "cluster";
      description = "A test cluster";
      readme = "A test service: exports kube_cluster and renders nothing.";
      exports.out = ["kube_cluster"];
    };
    roles.default = {
      description = "A cluster member";
      perInstance = {
        instanceName,
        roles,
        mkExports,
        ...
      }: {
        exports = mkExports {
          kube_cluster = {
            name = instanceName;
            members = lib.genAttrs (builtins.attrNames roles.default.machines) (_: {});
          };
        };
        nixosModule = {};
      };
    };
  };
  baseInventory.instances = {
    # beta is a node of the watched cluster and no target; plain is a
    # node outside the fabric
    k3s = {
      module.name = "cluster";
      module.input = "self";
      roles.default.machines = {
        alpha = {};
        beta = {};
        plain = {};
      };
    };
    mesh = {
      module.name = "transport";
      module.input = "self";
      roles.default.machines = {
        mon.settings.index = 3;
        alpha.settings.index = 1;
        beta.settings.index = 2;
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
        inherit transport cluster;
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

  # The server reads every host port it opened: the node exporter on
  # every target and every node of a watched cluster, Cilium's 9962 on
  # every node (a node outside the fabric is skipped).
  test_scrape = let
    jobs = lib.listToAttrs (map (job: lib.nameValuePair job.job_name (map (entry: builtins.head entry.targets) job.static_configs)) base.mon.services.prometheus.scrapeConfigs);
  in {
    expr = jobs;
    expected = {
      node = ["192.168.77.1:9100" "192.168.77.3:9100" "192.168.77.2:9100"];
      host-9962 = ["192.168.77.1:9962" "192.168.77.2:9962"];
    };
  };

  # Both families: pods of an IPv6-only cluster push over IPv6.
  test_listenersV6 = {
    expr = {
      prometheus = lib.elem "--web.listen-address=[fd00:77::3]:9090" base.mon.services.prometheus.extraFlags;
      alertmanager = base.mon.services.prometheus.alertmanager.extraFlags;
      exporter = base.alpha.services.prometheus.exporters.node.extraFlags;
    };
    expected = {
      prometheus = true;
      alertmanager = ["--web.listen-address=[fd00:77::3]:9093"];
      exporter = ["--web.listen-address=[fd00:77::1]:9100"];
    };
  };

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
        {
          targets = ["192.168.77.2:9100"];
          instance = "beta";
        }
      ];
    };
  };

  # The server exports what it needs and writes no policy: the host
  # ports of the clusters' nodes, the endpoint for their pods.
  test_export = {
    expr = {
      inherit (exported.host_service) scrape;
      endpoint = exported.host_service.endpoints.remote-write;
    };
    expected = {
      scrape = {
        clusters = ["k3s"];
        hostPorts = [9100 9962];
      };
      endpoint = {
        port = 9090;
        protocol = "tcp";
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
      twoServers =
        failedAssertion
        (with' {
          instances.second = {
            module.name = "monitoring";
            module.input = "self";
            roles.server.machines.mon = {};
          };
        }).mon "more than one monitoring instance";
      oneServer = failedAssertion base.mon "more than one monitoring instance";
    };
    expected = {
      target = true;
      server = true;
      clean = false;
      twoServers = true;
      oneServer = false;
    };
  };
}
