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
            # the push front knows the cluster by its pods' addresses
            network = {
              podCIDRv4 = "10.42.0.0/16";
              podCIDRv6 = "fd00:42::/56";
            };
            # alpha is the server
            members = lib.genAttrs (builtins.attrNames roles.default.machines) (name: {server = name == "alpha";});
          };
        };
        # a node is a machine whose pods' logs are read
        nixosModule.services.k3s.enable = true;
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
  # D295: what is kept, and the dashboards, whose ids are what links name
  test_dashboards = let
    boards = import ../dashboards.nix {inherit lib;};
    of = hasClusters: boards {inherit hasClusters;};
    inherit (base.mon.services) prometheus grafana;
  in {
    expr = {
      without = builtins.attrNames (of false);
      uids = map (board: board.uid) (builtins.attrValues (of true));
      panels = lib.all (board: let
        ids = map (panel: panel.id) board.panels;
      in
        ids != [] && lib.unique ids == ids) (builtins.attrValues (of true));
      home = lib.hasSuffix "/overview.json" grafana.settings.dashboards.default_home_dashboard_path;
      kept = [prometheus.retentionTime (lib.elem "--storage.tsdb.retention.size=5GB" prometheus.extraFlags)];
      onceOnly = map (job: job.job_name) (builtins.filter (job: (job.metric_relabel_configs or null) != null && job.metric_relabel_configs != []) prometheus.scrapeConfigs);
    };
    expected = {
      without = ["network" "overview" "servers"];
      uids = ["clan-cilium" "clan-etcd" "clan-kubernetes" "clan-network" "clan-overview" "clan-servers"];
      panels = true;
      home = true;
      kept = ["7d" true];
      onceOnly = ["k3s-kubelet" "k3s-apiserver"];
    };
  };
  # D297: writes only, from the targets only, and no login needed because
  # Loki answers nobody but this machine
  test_logs = let
    inventory = logs:
      lib.recursiveUpdate baseInventory {
        instances.monitoring.roles = {
          server.machines.mon.settings =
            {inherit logs;}
            // {
              tailnetAddress = {
                ipv4 = "10.90.0.1";
                ipv6 = "fd00:90::1";
              };
            };
          target.machines.plain = {};
        };
      };
    on = configsOf (inventory {enable = true;});
    off = configsOf (inventory {});
    fabric = configsOf (lib.recursiveUpdate baseInventory {instances.monitoring.roles.server.machines.mon.settings.logs.enable = true;});
    of = role: (builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "monitoring" && scope.roleName == role) (mkEvaled (inventory {enable = true;})).config.exports))).tailnet;
    outputs = config: map (output: "${output.match} ${output.host}:${toString output.port}") config.services.fluent-bit.settings.pipeline.outputs;
    loki = on.mon.services.loki.configuration;
    inherit (on.mon.services.nginx.virtualHosts.monitoring-logs) listen locations;
  in {
    expr = {
      off = map (config: config.services.loki.enable || config.services.fluent-bit.enable) (builtins.attrValues off);
      listen = [loki.server.http_listen_address (map (entry: "${entry.addr}:${toString entry.port}") listen)];
      ways = builtins.attrNames locations;
      kept = [loki.limits_config.retention_period loki.limits_config.reject_old_samples_max_age loki.limits_config.ingestion_rate_mb];
      grant = lib.filter (grant: grant.src == ["tag:monitoring-target"]) (of "server").grants;
      senders = lib.hasInfix "ip saddr @senders4 accept" on.mon.networking.nftables.tables.monitoring-monitoring-logs.content;
      # by tag, and the server its own address
      node = outputs on.alpha;
      server = outputs on.mon;
      files = on.plain.systemd.services.fluent-bit.serviceConfig.EnvironmentFile;
      may = map (config: config.systemd.services.fluent-bit.serviceConfig.AmbientCapabilities) [on.mon on.alpha];
      guarded = lib.hasInfix "2020 } counter drop" on.plain.networking.nftables.tables.monitoring-monitoring.content;
      plugins = map (config: map (plugin: plugin.pname) config.services.grafana.declarativePlugins) [on.mon off.mon];
      reader = map (source: source.name) on.mon.services.grafana.provision.datasources.settings.datasources;
      needsTailnet = lib.any (item: !item.assertion && lib.hasInfix "`logs.enable` needs `tailnetAddress`" item.message) fabric.mon.assertions;
    };
    expected = {
      off = map (_: false) (builtins.attrNames off);
      listen = ["127.0.0.1" ["10.90.0.1:3101"]];
      ways = ["/" "= /loki/api/v1/push"];
      kept = ["72h" "72h" 0.25];
      grant = [
        {
          src = ["tag:monitoring-target"];
          dst = ["tag:monitoring-server"];
          ip = ["tcp:3101"];
        }
      ];
      senders = true;
      node = ["journal \${LOGS_HOST}:3101" "pods \${LOGS_HOST}:3101"];
      server = ["journal 10.90.0.1:3101"];
      files = ["/run/monitoring-monitoring/address.env" "/run/monitoring-monitoring/address.env.logs"];
      may = [[] ["CAP_DAC_READ_SEARCH"]];
      guarded = true;
      plugins = [["prometheus" "loki"] ["prometheus"]];
      reader = ["Prometheus" "Loki"];
      needsTailnet = true;
    };
  };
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

  # Both families: the listeners answer on the IPv6 fabric address too.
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
      exporter = ["--web.listen-address=[fd00:77::1]:9100" "--collector.textfile.directory=/run/clan-metrics"];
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
        # its fabric address
        tag = null;
        hostPorts = [2381 9962 9963 9964 9965];
        kubeMetrics = true;
      };
      # R13: the push front, never Prometheus's port
      endpoint = {
        port = 9201;
        address = null;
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

  # R13 (specs/host-services.md §9.6): the push front. nginx knows the
  # cluster by the pod's address and passes `POST /api/v1/write` only, on
  # its own port; the cluster's vmagent sets the cluster label, caps the
  # series and writes to Prometheus.
  test_pushFront = let
    nginx = base.mon.services.nginx;
    host = nginx.virtualHosts.monitoring-push;
    agent = base.mon.systemd.services.monitoring-push-k3s.serviceConfig.ExecStart;
    has = needle: lib.hasInfix needle agent;
  in {
    expr = {
      listen = map (entry: "${entry.addr}:${toString entry.port}") host.listen;
      geo = map (needle: lib.hasInfix needle nginx.appendHttpConfig) ["10.42.0.0/16 127.0.0.1:9301;" "fd00:42::/56 127.0.0.1:9301;" ''default "";''];
      write = map (needle: lib.hasInfix needle host.locations."= /api/v1/write".extraConfig) ["return 403;" "limit_except POST" "client_max_body_size 16m;" "proxy_pass http://$monitoring_push;"];
      everythingElse = host.locations."/".return;
      agent = map has ["-httpListenAddr=127.0.0.1:9301" "-remoteWrite.url=http://192.168.77.3:9090/api/v1/write" "-remoteWrite.maxHourlySeries=100000" "-remoteWrite.maxDailySeries=100000" "-remoteWrite.relabelConfig="];
    };
    expected = {
      listen = ["192.168.77.3:9201" "[fd00:77::3]:9201"];
      geo = [true true true];
      write = [true true true true];
      everythingElse = "403";
      agent = [true true true true true];
    };
  };

  # R33 (§9.7): the minimal alert rules and the one webhook receiver
  test_alerts = let
    am = config: config.services.prometheus.alertmanager.configuration;
    hooked = (with' {instances.monitoring.roles.server.machines.mon.settings.alertmanager.webhook.urlFile = "/run/secrets/hook";}).mon;
  in {
    expr = {
      rules = lib.length base.mon.services.prometheus.ruleFiles;
      off = (with' {instances.monitoring.roles.server.machines.mon.settings.defaultRules = false;}).mon.services.prometheus.ruleFiles;
      receiver = (am base.mon).receivers;
      webhook = (builtins.head (am hooked).receivers).webhook_configs;
      both =
        failedAssertion
        (with' {
          instances.monitoring.roles.server.machines.mon.settings.alertmanager.webhook = {
            url = "http://a";
            urlFile = "/b";
          };
        }).mon "not both";
    };
    expected = {
      rules = 1;
      off = [];
      receiver = [{name = "owner";}];
      webhook = [{url_file = "/run/secrets/hook";}];
      both = true;
    };
  };

  # R33 (E9): the WireGuard exporter and Grafana bind one address; their
  # IPv6 listener is a socket proxy on the fabric loopback. The probe's
  # file is read by the node exporter.
  test_bothFamilies = {
    expr = {
      wireguard = base.alpha.systemd.sockets.monitoring-wireguard-v6.listenStreams;
      grafana = base.mon.systemd.sockets.monitoring-grafana-v6.listenStreams;
      textfile = lib.elem "--collector.textfile.directory=/run/clan-metrics" base.alpha.services.prometheus.exporters.node.extraFlags;
      probe = base.alpha.systemd.timers.monitoring-clan-probe.timerConfig.OnUnitActiveSec;
    };
    expected = {
      wireguard = ["[fd00:77::1]:9586"];
      grafana = ["[fd00:77::3]:3000"];
      textfile = true;
      probe = "30s";
    };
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

  # D284: over the tailnet the server finds its targets by tag, binds its
  # declared address, and the policy names what it reads. No fabric: `plain`
  # holds no role of it.
  test_tailnet = let
    inventory = lib.recursiveUpdate baseInventory {
      instances.monitoring.roles = {
        server.machines.mon.settings.tailnetAddress = {
          ipv4 = "10.90.0.1";
          ipv6 = "fd00:90::1";
        };
        target.machines.plain = {};
      };
    };
    machines = configsOf inventory;
    of = role: (builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "monitoring" && scope.roleName == role) (mkEvaled inventory).config.exports))).tailnet;
    jobs = machines.mon.services.prometheus.scrapeConfigs;
    etcd = lib.findFirst (job: job.job_name == "k3s-etcd") null jobs;
    ours = config: lib.filter (item: !item.assertion && lib.hasInfix "monitoring/" item.message) config.assertions;
  in {
    expr = {
      jobs = lib.sort builtins.lessThan (map (job: job.job_name) jobs);
      static = lib.any (job: job.static_configs or null != null && job.static_configs or [] != []) jobs;
      etcd = {
        inherit ((builtins.head etcd.file_sd_configs)) files;
        port = (builtins.head etcd.relabel_configs).replacement;
      };
      listen = machines.mon.services.prometheus.listenAddress;
      # D291: netif leaves the link of the declared address alone
      # D292: they never give up
      limits = map (name: machines.mon.systemd.services.${name}.unitConfig.StartLimitIntervalSec) ["prometheus" "alertmanager"];
      owned = machines.mon.clanServices.networking.owners.monitoring-monitoring.interfaces;
      # a start of tailscaled takes the announced addresses away
      announceFollows = lib.elem "tailscaled.service" machines.mon.systemd.services.monitoring-announce.partOf;
      queries = lib.mapAttrs (_: query: query.tags) machines.mon.clanServices.tailnetPeers.queries;
      serverTags = (of "server").tags;
      targetTags = (of "target").tags;
      inherit (of "server") routes grants;
      exporter = machines.plain.services.prometheus.exporters.node.listenAddress;
      wireguard = machines.plain.services.prometheus.exporters.wireguard.enable;
      failed = map (item: item.message) (ours machines.mon ++ ours machines.plain);
    };
    expected = {
      jobs = ["frr" "k3s-apiserver" "k3s-cadvisor" "k3s-cilium-agent" "k3s-cilium-envoy" "k3s-cilium-operator" "k3s-etcd" "k3s-hubble" "k3s-kubelet" "k3s-kubelet-probes" "k3s-kubelet-resource" "node" "systemd"];
      static = false;
      etcd = {
        files = ["/run/monitoring-monitoring/k3s-servers.json"];
        port = "$1:2381";
      };
      listen = "10.90.0.1";
      limits = [0 0];
      owned = ["^monitoring0"];
      announceFollows = true;
      queries = {
        monitoring-monitoring-targets = ["tag:monitoring-target"];
        monitoring-monitoring-k3s-nodes = ["tag:k3s-server" "tag:k3s-worker"];
        monitoring-monitoring-k3s-servers = ["tag:k3s-server"];
        # it is a target too
        monitoring-monitoring-server = ["tag:monitoring-server"];
      };
      serverTags = ["tag:monitoring-server"];
      targetTags = ["tag:monitoring-target"];
      routes = {
        "10.90.0.1/32" = ["tag:monitoring-server"];
        "fd00:90::1/128" = ["tag:monitoring-server"];
      };
      grants = [
        {
          src = ["tag:monitoring-server"];
          dst = ["tag:monitoring-target"];
          ip = ["tcp:9342" "tcp:9100" "tcp:9558"];
        }
        {
          src = ["tag:monitoring-server"];
          dst = ["tag:k3s-server" "tag:k3s-worker"];
          ip = ["tcp:9962" "tcp:9964" "tcp:9963" "tcp:9965" "tcp:10250"];
        }
        {
          src = ["tag:monitoring-server"];
          dst = ["tag:k3s-server"];
          ip = ["tcp:2381" "tcp:6443"];
        }
        {
          src = ["10.42.0.0/16" "fd00:42::/56"];
          dst = ["10.90.0.1/32" "fd00:90::1/128"];
          ip = ["tcp:9201"];
        }
      ];
      exporter = "\${TAILNET_IPV4}";
      wireguard = false;
      failed = [];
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

  # D301: Grafana by name on the declared address, which only the tailnet
  # reaches; the certificate comes by DNS-01 and asks no resolver of ours.
  test_grafanaHttps = let
    of = settings: machine:
      (configsOf (lib.recursiveUpdate baseInventory {
        instances.monitoring.roles.server.machines.mon.settings =
          {
            tailnetAddress = {
              ipv4 = "10.90.0.1";
              ipv6 = "fd00:90::1";
            };
          }
          // settings;
        machines = {};
      })).${
        machine
      };
    https.grafana.https = {
      hostname = "grafana.tail.test";
      roles.nobody-knows = "Admin";
    };
    config = of https "mon";
    plain = of {} "mon";
    host = config.services.nginx.virtualHosts.monitoring-monitoring-grafana;
    cert = config.security.acme.certs."grafana.tail.test";
  in {
    expr = {
      listen = map (entry: "${entry.addr}:${toString entry.port}") host.listen;
      inherit (cert) dnsProvider dnsResolver group;
      prompts = lib.attrNames config.clan.core.vars.generators.monitoring-monitoring-acme-dns.prompts;
      # an `ingress` beside it takes the whole port at dstnat - 10
      beforeIngress = lib.hasInfix "hook prerouting priority dstnat - 20;" config.networking.nftables.tables.monitoring-monitoring-grafana.content;
      # nobody but nginx opens it: the header is believed there
      socket = {inherit (config.services.grafana.settings.server) protocol socket_mode;};
      portV6 = config.systemd.sockets ? monitoring-grafana-v6;
      plainV6 = plain.systemd.sockets ? monitoring-grafana-v6;
      unknown = failedAssertion config "unknown: nobody-knows";
      opened = lib.elem 443 config.networking.firewall.allowedTCPPorts || lib.elem 3443 config.networking.firewall.allowedTCPPorts;
      without = {
        certs = lib.attrNames plain.security.acme.certs;
        dns = plain.clan.core.vars.generators ? monitoring-monitoring-acme-dns;
        host = plain.services.nginx.virtualHosts ? monitoring-monitoring-grafana;
      };
      terms = failedAssertion config "set security.acme.acceptTerms = true";
      half = failedAssertion (of {grafana.https = https.grafana.https // {certFile = "/c";};} "mon") "together";
    };
    expected = {
      listen = ["10.90.0.1:3443" "[fd00:90::1]:3443"];
      dnsProvider = "cloudflare";
      dnsResolver = "1.1.1.1:53";
      group = "nginx";
      beforeIngress = true;
      prompts = ["environment"];
      socket = {
        protocol = "socket";
        socket_mode = "0660";
      };
      portV6 = false;
      plainV6 = true;
      unknown = true;
      opened = false;
      without = {
        certs = [];
        dns = false;
        host = false;
      };
      terms = true;
      half = true;
    };
  };
}
