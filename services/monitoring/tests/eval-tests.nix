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
            # alpha is the server
            members = lib.genAttrs (builtins.attrNames roles.default.machines) (name: {server = name == "alpha";});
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

  # D97: tier A, the targets' exporters and every node's Cilium and
  # Hubble ports, etcd on a server; tier B, the kubelet's metrics on
  # every node and the API server on a server, over TLS. A node outside
  # the fabric is skipped.
  test_scrape = let
    jobs = lib.listToAttrs (map (job: lib.nameValuePair job.job_name (map (entry: builtins.head entry.targets) job.static_configs)) base.mon.services.prometheus.scrapeConfigs);
    byName = lib.listToAttrs (map (job: lib.nameValuePair job.job_name job) base.mon.services.prometheus.scrapeConfigs);
  in {
    expr = {
      inherit jobs;
      cadvisor = {
        inherit (byName.k3s-cadvisor) scheme metrics_path;
        tls = builtins.attrNames (lib.filterAttrs (_: value: value != null && value != false) byName.k3s-cadvisor.tls_config);
      };
      apiserver = byName.k3s-apiserver.scheme;
      label = (builtins.head byName.k3s-hubble.static_configs).labels;
    };
    expected = {
      jobs = {
        node = ["192.168.77.1:9100" "192.168.77.3:9100"];
        frr = ["192.168.77.1:9342" "192.168.77.3:9342"];
        wireguard = ["192.168.77.1:9586" "192.168.77.3:9586"];
        systemd = ["192.168.77.1:9558" "192.168.77.3:9558"];
        k3s-cilium-agent = ["192.168.77.1:9962" "192.168.77.2:9962"];
        k3s-cilium-operator = ["192.168.77.1:9963" "192.168.77.2:9963"];
        k3s-cilium-envoy = ["192.168.77.1:9964" "192.168.77.2:9964"];
        k3s-hubble = ["192.168.77.1:9965" "192.168.77.2:9965"];
        k3s-etcd = ["192.168.77.1:2381"];
        k3s-kubelet = ["192.168.77.1:10250" "192.168.77.2:10250"];
        k3s-cadvisor = ["192.168.77.1:10250" "192.168.77.2:10250"];
        k3s-kubelet-resource = ["192.168.77.1:10250" "192.168.77.2:10250"];
        k3s-kubelet-probes = ["192.168.77.1:10250" "192.168.77.2:10250"];
        k3s-apiserver = ["192.168.77.1:6443"];
      };
      cadvisor = {
        scheme = "https";
        metrics_path = "/metrics/cadvisor";
        tls = ["ca_file" "cert_file" "key_file"];
      };
      apiserver = "https";
      label = {
        instance = "alpha";
        cluster = "k3s";
      };
    };
  };

  # D97: tier B's client certificate comes from the cluster's client CA
  # (the shared kube PKI); off, the server holds no cluster credential.
  test_kubeMetricsCredential = {
    expr = {
      on = base.mon.clan.core.vars.generators.monitoring-monitoring-kube-k3s.dependencies;
      off = (with' {instances.monitoring.roles.server.machines.mon.settings.kubeMetrics = false;}).mon.clan.core.vars.generators ? monitoring-monitoring-kube-k3s;
      offJobs = lib.any (job: lib.hasPrefix "k3s-kubelet" job.job_name) (with' {instances.monitoring.roles.server.machines.mon.settings.kubeMetrics = false;}).mon.services.prometheus.scrapeConfigs;
    };
    expected = {
      on = ["kube-pki-k3s"];
      off = false;
      offJobs = false;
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
      # one Alertmanager: no cluster port
      alertmanager = ["--web.listen-address=[fd00:77::3]:9093" "--cluster.listen-address="];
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
        (lib.findFirst (job: job.job_name == "node") null base.mon.services.prometheus.scrapeConfigs).static_configs;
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
        hostPorts = [2381 9962 9963 9964 9965];
        kubeMetrics = true;
      };
      endpoint = {
        port = 9090;
        protocol = "tcp";
        fromClusters = ["k3s"];
      };
    };
  };

  # A target opens its exporters to the servers only, on the fabric
  # links only (never a link outside the fabric).
  test_targetRow = {
    expr = base.alpha.networking.firewall.extraInputRules;
    expected = ''
      iifname { "rf0" } ip saddr 192.168.77.3 tcp dport { 9342, 9100, 9558, 9586 } accept
      iifname { "rf0" } ip6 saddr fd00:77::3 tcp dport { 9342, 9100, 9558, 9586 } accept
    '';
  };

  # D97: the target's exporters bind the fabric loopback; FRR's skips
  # OSPF, systemd's reads services and timers only.
  test_targetExporters = let
    e = base.alpha.services.prometheus.exporters;
  in {
    expr = {
      listen = map (name: "${e.${name}.listenAddress}:${toString e.${name}.port}") ["node" "frr" "wireguard" "systemd"];
      ospf = lib.elem "--no-collector.ospf" e.frr.extraFlags;
      units = lib.elem "--systemd.collector.unit-include=.+[.](service|timer)" e.systemd.extraFlags;
    };
    expected = {
      listen = ["192.168.77.1:9100" "192.168.77.1:9342" "192.168.77.1:9586" "192.168.77.1:9558"];
      ospf = true;
      units = true;
    };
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
      # D97: exactly one server per instance
      secondServer = failedAssertion (with' {instances.monitoring.roles.server.machines.alpha.settings.clusters = ["k3s"];}).mon "exactly one server";
      unknownCluster = failedAssertion (with' {instances.monitoring.roles.server.machines.mon.settings.clusters = ["k3s" "nope"];}).mon "these clusters export no facts: nope";
    };
    expected = {
      target = true;
      server = true;
      clean = false;
      twoServers = true;
      oneServer = false;
      secondServer = true;
      unknownCluster = true;
    };
  };
}
