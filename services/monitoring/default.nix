# The `monitoring` clan service (specs/host-services.md §9): Prometheus,
# Alertmanager and Grafana on one machine, node exporters on every
# machine to watch. The first consumer of the `host_service` export.
#
# Roles:
#   server  Prometheus (remote-write receiver on), Alertmanager, Grafana.
#           Every listener binds the machine's fabric loopback (both
#           families; Grafana IPv4 only). One server per machine. It
#           exports what it needs: the host ports it reads on the
#           clusters' nodes, and the endpoint `remote-write` for the
#           clusters' pods. It writes no policy in a cluster.
#   target  the node exporter, on the machine's fabric loopback.
#
# Every machine of the service holds a `routed-fabric` role: scrapes and
# pushes travel over the fabric loopbacks only (§1 rule 1).
#
# Push is the default path for pods: an agent in the cluster (day 2,
# GitOps-owned; the reference manifest is in the service's page) writes
# to the endpoint. The server holds no cluster credential.
{clanLib, ...}: {lib, ...}: let
  inherit (lib) mkOption types;
  transportOf = exports: name: let
    found = builtins.filter (value: (value.node_transport or null) != null && (value.node_transport.ipv4 or null) != null) (
      builtins.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports)
    );
  in
    if found == []
    then null
    else (builtins.head found).node_transport;
  # The node exporter's port: the server scrapes it, the target opens it,
  # and the server's `hostPorts` default carries it to the kube firewall.
  exporterPort = 9100;
  url = address: port:
    if lib.hasInfix ":" address
    then "[${address}]:${toString port}"
    else "${address}:${toString port}";
  # A second listener on the fabric loopback's IPv6 address: the
  # Prometheus tools take `--web.listen-address` more than once.
  listenV6 = own: port: lib.optional ((own.ipv6 or null) != null) "--web.listen-address=${url own.ipv6 port}";
in {
  _class = "clan.service";
  manifest = {
    name = "monitoring";
    description = "Prometheus, Alertmanager and Grafana on a fabric member; node exporters on every watched machine; pods push to it";
    categories = ["Monitoring"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = [
        "node_transport"
        # the nodes of the watched clusters (their `hostPorts`)
        "kube_cluster"
      ];
      out = ["host_service"];
    };
  };

  roles.server = {
    description = "Runs Prometheus, Alertmanager and Grafana on its fabric loopback";
    interface = {
      options = {
        clusters = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["k3s"];
          description = "The cluster instances this server watches: it reads their nodes' metrics ports, and their pods may push to it from namespaces labelled `clan.lol/to-remote-write=allow`.";
        };
        hostPorts = mkOption {
          type = types.listOf types.port;
          default = [exporterPort 9962];
          description = "The ports this server reads on every node of the clusters: the node exporter, the Cilium agent. Each is a row in the nodes' firewall for this server only.";
        };
        port = mkOption {
          type = types.port;
          default = 9090;
          description = "Prometheus's port: the query API and the remote-write endpoint.";
        };
        retention = mkOption {
          type = types.str;
          default = "15d";
          description = "How long Prometheus keeps samples.";
        };
        scrapeInterval = mkOption {
          type = types.str;
          default = "30s";
          description = "How often Prometheus reads its targets.";
        };
        grafana.enable = mkOption {
          type = types.bool;
          default = true;
          description = "Run Grafana beside Prometheus, with Prometheus as its data source. Its admin password and secret key are clan vars.";
        };
        alertmanager.enable = mkOption {
          type = types.bool;
          default = true;
          description = "Run Alertmanager beside Prometheus.";
        };
        ruleFiles = mkOption {
          type = types.listOf types.path;
          default = [];
          description = "Alert and recording rule files.";
        };
      };
    };

    perInstance = {
      instanceName,
      roles,
      settings,
      machine,
      exports,
      mkExports,
      ...
    }: let
      own = transportOf exports machine.name;
      targets = builtins.attrNames (roles.target.machines or {});
      # the members of the watched clusters (their kube_cluster export)
      clusterNodes = lib.unique (
        lib.concatMap (value: builtins.attrNames (value.kube_cluster.members or {})) (
          builtins.filter (value: (value.kube_cluster or null) != null && lib.elem (value.kube_cluster.name or null) settings.clusters) (
            builtins.attrValues (clanLib.selectExports (_: true) exports)
          )
        )
      );
    in {
      exports = mkExports {
        host_service = {
          scrape = {
            inherit (settings) clusters hostPorts;
          };
          endpoints.remote-write = {
            inherit (settings) port;
            fromClusters = settings.clusters;
          };
        };
      };

      nixosModule = {
        config,
        pkgs,
        ...
      }: let
        withFabric = builtins.filter (name: transportOf exports name != null);
        # the node exporter: every target, and every node of a watched
        # cluster when its port is among `hostPorts`
        exporterHosts = withFabric (lib.unique (targets ++ lib.optionals (lib.elem exporterPort settings.hostPorts) clusterNodes));
        jobOf = job: port: hosts: {
          job_name = job;
          static_configs =
            map (name: {
              targets = [(url (transportOf exports name).ipv4 port)];
              labels.instance = name;
            })
            hosts;
        };
        secrets = "monitoring-${instanceName}-grafana";
      in {
        config = lib.mkMerge [
          {
            assertions = [
              {
                assertion = own != null;
                message = "monitoring/${instanceName}: the server '${machine.name}' holds no routed-fabric role. Its listeners bind the fabric loopback (specs/host-services.md §1 rule 1)";
              }
              {
                assertion = lib.all (name: transportOf exports name != null) targets;
                message = "monitoring/${instanceName}: these targets hold no routed-fabric role: ${lib.concatStringsSep ", " (builtins.filter (name: transportOf exports name == null) targets)}. A machine outside the fabric is no target";
              }
            ];
          }
          (lib.mkIf (own != null) {
            clan.core.vars.generators.${secrets} = lib.mkIf settings.grafana.enable {
              files = {
                admin-password = {
                  owner = "grafana";
                  restartUnits = ["grafana.service"];
                };
                secret-key = {
                  owner = "grafana";
                  restartUnits = ["grafana.service"];
                };
              };
              runtimeInputs = [pkgs.openssl];
              script = ''
                openssl rand -base64 24 | tr -d '\n' > "$out"/admin-password
                openssl rand -hex 32 | tr -d '\n' > "$out"/secret-key
              '';
            };

            services.prometheus = {
              enable = true;
              listenAddress = own.ipv4;
              inherit (settings) port;
              retentionTime = settings.retention;
              extraFlags = ["--web.enable-remote-write-receiver"] ++ listenV6 own settings.port;
              globalConfig.scrape_interval = settings.scrapeInterval;
              inherit (settings) ruleFiles;
              alertmanagers = lib.optional settings.alertmanager.enable {
                static_configs = [{targets = [(url own.ipv4 9093)];}];
              };
              # the other host ports (Cilium's 9962 by default) on every
              # node of the watched clusters
              scrapeConfigs =
                [(jobOf "node" exporterPort exporterHosts)]
                ++ map (port: jobOf "host-${toString port}" port (withFabric clusterNodes)) (builtins.filter (port: port != exporterPort) settings.hostPorts);
              alertmanager = lib.mkIf settings.alertmanager.enable {
                enable = true;
                listenAddress = own.ipv4;
                port = 9093;
                extraFlags = listenV6 own 9093;
                # a receiver that sends nowhere: the owner adds the real ones
                configuration = lib.mkDefault {
                  route.receiver = "none";
                  receivers = [{name = "none";}];
                };
              };
            };

            services.grafana = lib.mkIf settings.grafana.enable {
              enable = true;
              settings = {
                server = {
                  http_addr = own.ipv4;
                  http_port = 3000;
                };
                security = {
                  admin_password = "$__file{${config.clan.core.vars.generators.${secrets}.files.admin-password.path}}";
                  secret_key = "$__file{${config.clan.core.vars.generators.${secrets}.files.secret-key.path}}";
                };
                analytics.reporting_enabled = false;
              };
              provision.datasources.settings.datasources = [
                {
                  name = "Prometheus";
                  type = "prometheus";
                  url = "http://${url own.ipv4 settings.port}";
                  isDefault = true;
                }
              ];
            };

            # the listeners wait for the fabric loopback
            systemd.services = {
              prometheus.after = ["ifstate.service"];
              alertmanager = lib.mkIf settings.alertmanager.enable {after = ["ifstate.service"];};
              grafana = lib.mkIf settings.grafana.enable {after = ["ifstate.service"];};
            };
          })
        ];
      };
    };
  };

  roles.target = {
    description = "Runs the node exporter on its fabric loopback";
    # no options: the exporter's port is fixed (`exporterPort`)
    interface = {};

    perInstance = {
      instanceName,
      roles,
      machine,
      exports,
      ...
    }: let
      own = transportOf exports machine.name;
      servers = builtins.filter (value: value != null) (map (transportOf exports) (builtins.attrNames (roles.server.machines or {})));
      links = lib.optionals (own != null) (builtins.attrNames (own.interfaces or {}));
      quoted = "{ ${lib.concatMapStringsSep ", " (name: ''"${name}"'') links} }";
    in {
      nixosModule = {
        assertions = [
          {
            assertion = own != null;
            message = "monitoring/${instanceName}: the target '${machine.name}' holds no routed-fabric role (specs/host-services.md §9.1)";
          }
        ];

        services.prometheus.exporters.node = lib.mkIf (own != null) {
          enable = true;
          listenAddress = own.ipv4;
          port = exporterPort;
          extraFlags = listenV6 own exporterPort;
        };
        systemd.services.prometheus-node-exporter.after = lib.mkIf (own != null) ["ifstate.service"];

        # The exporter's own port, for the instance's servers only, on
        # the fabric links only. On a node of a watched cluster the
        # kube service renders the same row from the server's export.
        networking.firewall.extraInputRules = lib.mkIf (own != null && links != []) (
          lib.concatMapStrings (server: ''
            iifname ${quoted} ip saddr ${server.ipv4} tcp dport ${toString exporterPort} accept
            ${lib.optionalString ((server.ipv6 or null) != null) "iifname ${quoted} ip6 saddr ${server.ipv6} tcp dport ${toString exporterPort} accept"}
          '')
          servers
        );
      };
    };
  };

  # The NixOS Prometheus, Alertmanager and Grafana are one per machine:
  # two instances with a server on one machine would merge into one.
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = _: let
      serving = builtins.filter (instanceName: (instances.${instanceName}.roles.server.machines or {}) ? ${machine.name}) (builtins.attrNames instances);
    in {
      assertions = [
        {
          assertion = builtins.length serving <= 1;
          message = "monitoring: machine '${machine.name}' is the server of more than one monitoring instance (${lib.concatStringsSep ", " serving}); Prometheus, Alertmanager and Grafana are one per machine";
        }
      ];
    };
  };
}
