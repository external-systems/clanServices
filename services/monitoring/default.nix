# The `monitoring` clan service (specs/host-services.md §9): Prometheus,
# Alertmanager and Grafana on one machine, exporters on every machine to
# watch. The first consumer of the `host_service` export.
#
# Roles:
#   server  Prometheus (remote-write receiver on), Alertmanager, Grafana.
#           Exactly one per instance, no HA. Every listener binds the
#           machine's fabric loopback (both families; Grafana IPv4 only).
#           It exports what it needs: the host ports it reads on the
#           clusters' nodes (tier A), the kubelet and API metrics with a
#           metrics-only client certificate (tier B), and the endpoint
#           `remote-write` for the clusters' pods. It writes no policy in
#           a cluster.
#   target  the node, FRR, WireGuard and systemd exporters, on the
#           machine's fabric loopback.
#
# Every machine of the service holds a `routed-fabric` role: scrapes and
# pushes travel over the fabric loopbacks only (§1 rule 1).
#
# The rule (D97): what Nix deploys is scraped; what GitOps deploys on
# day 2 pushes (an agent in the cluster writes to the endpoint; the
# reference manifest is in the service's page).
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
  # Tier A, a target's exporters (D97): the server scrapes them, the
  # target opens them for the server only.
  exporters = {
    node = 9100;
    frr = 9342;
    wireguard = 9586;
    systemd = 9558;
  };
  # Tier A, the host ports of a cluster's nodes (D97): Cilium's agent,
  # operator, Envoy and Hubble metrics; etcd's metrics on a server. Each
  # is a row in the nodes' firewall for the server only.
  clusterPorts = {
    cilium-agent = 9962;
    cilium-operator = 9963;
    cilium-envoy = 9964;
    hubble = 9965;
  };
  etcdPort = 2381;
  # Tier B (D97): the kubelet's metrics paths on every node
  kubeletPaths = {
    kubelet = "/metrics";
    cadvisor = "/metrics/cadvisor";
    kubelet-resource = "/metrics/resource";
    kubelet-probes = "/metrics/probes";
  };
  kubeletPort = 10250;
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
    description = "Prometheus, Alertmanager and Grafana on one fabric member; exporters on every watched machine; the clusters' host ports and kubelet and API metrics scraped; pods push to it";
    categories = ["Monitoring"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = [
        "node_transport"
        # the nodes of the watched clusters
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
          description = "The cluster instances this server watches: it reads their nodes' metrics ports (tier A) and, with `kubeMetrics`, their kubelet and API metrics (tier B); their pods may push to it from namespaces labelled `clan.lol/to-remote-write=allow`.";
        };
        kubeMetrics = mkOption {
          type = types.bool;
          default = true;
          description = "Read the kubelet's metrics (`/metrics`, cAdvisor, resource, probes) on every node and the API server's `/metrics` on every server, with a client certificate of the cluster's client CA that may read metrics only (user `clan-monitoring`, a clan var). Off: the server holds no cluster credential.";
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
          description = "Run Alertmanager beside Prometheus (one instance: its cluster port is off).";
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
      servers = builtins.attrNames (roles.server.machines or {});
      targets = builtins.attrNames (roles.target.machines or {});
      # the watched clusters' facts (one kube_cluster export per member;
      # the first of each name)
      clusterFacts = let
        all = builtins.filter (value: (value.kube_cluster or null) != null && lib.elem (value.kube_cluster.name or null) settings.clusters) (
          builtins.attrValues (clanLib.selectExports (_: true) exports)
        );
      in
        lib.mapAttrs (_: builtins.head) (lib.groupBy (facts: facts.name) (map (value: value.kube_cluster) all));
      missingClusters = builtins.filter (name: !(clusterFacts ? ${name})) settings.clusters;
    in {
      exports = mkExports {
        host_service = {
          scrape = {
            inherit (settings) clusters kubeMetrics;
            hostPorts = lib.sort builtins.lessThan (builtins.attrValues clusterPorts ++ [etcdPort]);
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
        addressOf = name: (transportOf exports name).ipv4;
        staticJob = job: port: hosts: extraLabels: {
          job_name = job;
          static_configs =
            map (name: {
              targets = [(url (addressOf name) port)];
              labels = {instance = name;} // extraLabels;
            })
            hosts;
        };
        secrets = "monitoring-${instanceName}-grafana";
        # D97: one metrics-only client certificate per watched cluster,
        # from that cluster's client CA (the kube services' shared
        # `kube-pki-<cluster>` generator)
        kubeGenerator = cluster: "monitoring-${instanceName}-kube-${cluster}";
        kubeFiles = cluster: config.clan.core.vars.generators.${kubeGenerator cluster}.files;
        tlsOf = cluster: {
          ca_file = (kubeFiles cluster)."server-ca.crt".path;
          cert_file = (kubeFiles cluster)."client.crt".path;
          key_file = (kubeFiles cluster)."client.key".path;
        };
        clusterJobs = cluster: facts: let
          nodes = withFabric (builtins.attrNames facts.members);
          serverNodes = builtins.filter (name: facts.members.${name}.server or false) nodes;
          labels = {inherit cluster;};
        in
          lib.mapAttrsToList (job: port: staticJob "${cluster}-${job}" port nodes labels) clusterPorts
          ++ [(staticJob "${cluster}-etcd" etcdPort serverNodes labels)]
          ++ lib.optionals settings.kubeMetrics (
            lib.mapAttrsToList (job: path:
              staticJob "${cluster}-${job}" kubeletPort nodes labels
              // {
                scheme = "https";
                metrics_path = path;
                tls_config = tlsOf cluster;
              })
            kubeletPaths
            ++ [
              (staticJob "${cluster}-apiserver" facts.apiPort serverNodes labels
                // {
                  scheme = "https";
                  tls_config = tlsOf cluster;
                })
            ]
          );
      in {
        config = lib.mkMerge [
          {
            assertions = [
              {
                assertion = own != null;
                message = "monitoring/${instanceName}: the server '${machine.name}' holds no routed-fabric role. Its listeners bind the fabric loopback (specs/host-services.md §1 rule 1)";
              }
              {
                # D97: one server, no HA
                assertion = builtins.length servers == 1;
                message = "monitoring/${instanceName}: an instance has exactly one server; it has ${toString (builtins.length servers)} (${lib.concatStringsSep ", " servers})";
              }
              {
                assertion = lib.all (name: transportOf exports name != null) targets;
                message = "monitoring/${instanceName}: these targets hold no routed-fabric role: ${lib.concatStringsSep ", " (builtins.filter (name: transportOf exports name == null) targets)}. A machine outside the fabric is no target";
              }
              {
                assertion = missingClusters == [];
                message = "monitoring/${instanceName}: these clusters export no facts: ${lib.concatStringsSep ", " missingClusters}. Name a k3s or rke2 instance";
              }
            ];
          }
          (lib.mkIf (own != null) {
            clan.core.vars.generators =
              lib.optionalAttrs settings.grafana.enable {
                ${secrets} = {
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
              }
              // lib.optionalAttrs settings.kubeMetrics (lib.listToAttrs (map (cluster:
                lib.nameValuePair (kubeGenerator cluster) {
                  # shared: it depends on the cluster's shared PKI, which
                  # this machine does not define
                  share = true;
                  dependencies = ["kube-pki-${cluster}"];
                  # deployed files Prometheus reads at run time (the
                  # certificates too: no store path, one owner)
                  files = lib.genAttrs ["client.crt" "client.key" "server-ca.crt"] (_: {
                    owner = "prometheus";
                    restartUnits = ["prometheus.service"];
                  });
                  runtimeInputs = with pkgs; [openssl coreutils];
                  # 365 days: a credential off the cluster's nodes.
                  # Renew with `clan vars generate --regenerate
                  # --generator ${kubeGenerator cluster}` and a deploy.
                  script = ''
                    set -euo pipefail
                    WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
                    trap 'rm -rf "$WORK_DIR"' EXIT
                    cp "$in/kube-pki-${cluster}/server-ca.crt" "$out/server-ca.crt"
                    openssl ecparam -name prime256v1 -genkey -noout -out "$out/client.key"
                    openssl req -new -key "$out/client.key" \
                      -subj "/O=clan-monitoring/CN=clan-monitoring" \
                      -out "$WORK_DIR/client.csr"
                    printf 'keyUsage=digitalSignature\nextendedKeyUsage=clientAuth\n' > "$WORK_DIR/ext.cnf"
                    openssl x509 -req -sha256 -days 365 \
                      -in "$WORK_DIR/client.csr" \
                      -CA "$in/kube-pki-${cluster}/client-ca.crt" \
                      -CAkey "$in/kube-pki-${cluster}/client-ca.key" \
                      -set_serial "0x$(openssl rand -hex 16)" \
                      -extfile "$WORK_DIR/ext.cnf" \
                      -out "$out/client.crt"
                  '';
                })
              (builtins.attrNames clusterFacts)));

            services.prometheus = {
              enable = true;
              listenAddress = own.ipv4;
              inherit (settings) port;
              retentionTime = settings.retention;
              # the build checks the syntax only: tier B's certificate
              # files are clan vars, present at run time, not at build
              checkConfig = "syntax-only";
              extraFlags = ["--web.enable-remote-write-receiver"] ++ listenV6 own settings.port;
              globalConfig.scrape_interval = settings.scrapeInterval;
              inherit (settings) ruleFiles;
              alertmanagers = lib.optional settings.alertmanager.enable {
                static_configs = [{targets = [(url own.ipv4 9093)];}];
              };
              # tier A: the targets' exporters and the clusters' host
              # ports; tier B: the kubelet and API metrics
              scrapeConfigs =
                lib.mapAttrsToList (job: port: staticJob job port (withFabric targets) {}) exporters
                ++ lib.concatLists (lib.mapAttrsToList clusterJobs clusterFacts);
              alertmanager = lib.mkIf settings.alertmanager.enable {
                enable = true;
                listenAddress = own.ipv4;
                port = 9093;
                # one Alertmanager: no gossip port (9094 on every
                # address by default)
                extraFlags = listenV6 own 9093 ++ ["--cluster.listen-address="];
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
    description = "Runs the node, FRR, WireGuard and systemd exporters on its fabric loopback";
    # no options: the exporters' ports are fixed (`exporters`)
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
      ports = "{ ${lib.concatMapStringsSep ", " toString (builtins.attrValues exporters)} }";
    in {
      nixosModule = {
        assertions = [
          {
            assertion = own != null;
            message = "monitoring/${instanceName}: the target '${machine.name}' holds no routed-fabric role (specs/host-services.md §9.1)";
          }
        ];

        services.prometheus.exporters = lib.mkIf (own != null) {
          node = {
            enable = true;
            listenAddress = own.ipv4;
            port = exporters.node;
            extraFlags = listenV6 own exporters.node;
          };
          # FRR's BGP and BFD state, through its vty socket (group
          # frrvty). No ospfd runs: its collector would log an error at
          # every scrape.
          frr = {
            enable = true;
            listenAddress = own.ipv4;
            port = exporters.frr;
            extraFlags = listenV6 own exporters.frr ++ ["--no-collector.ospf"];
          };
          # one series set per WireGuard peer: the last handshake and the
          # bytes (labels: the peer's public key and allowed IPs)
          wireguard = {
            enable = true;
            listenAddress = own.ipv4;
            port = exporters.wireguard;
          };
          # services and timers only: every unit and state is about 2600
          # series (`[.]`, not `\.`: systemd reads escapes in ExecStart)
          systemd = {
            enable = true;
            listenAddress = own.ipv4;
            port = exporters.systemd;
            extraFlags = listenV6 own exporters.systemd ++ ["--systemd.collector.unit-include=.+[.](service|timer)"];
          };
        };
        systemd.services = lib.mkIf (own != null) (lib.genAttrs (map (name: "prometheus-${name}-exporter") (builtins.attrNames exporters)) (_: {after = ["ifstate.service"];}));

        # The exporters' ports, for the instance's server only, on the
        # fabric links only.
        networking.firewall.extraInputRules = lib.mkIf (own != null && links != []) (
          lib.concatMapStrings (server: ''
            iifname ${quoted} ip saddr ${server.ipv4} tcp dport ${ports} accept
            ${lib.optionalString ((server.ipv6 or null) != null) "iifname ${quoted} ip6 saddr ${server.ipv6} tcp dport ${ports} accept"}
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
      watching = builtins.filter (instanceName: (instances.${instanceName}.roles.target.machines or {}) ? ${machine.name}) (builtins.attrNames instances);
    in {
      assertions = [
        {
          assertion = builtins.length serving <= 1;
          message = "monitoring: machine '${machine.name}' is the server of more than one monitoring instance (${lib.concatStringsSep ", " serving}); Prometheus, Alertmanager and Grafana are one per machine";
        }
        {
          assertion = builtins.length watching <= 1;
          message = "monitoring: machine '${machine.name}' is a target of more than one monitoring instance (${lib.concatStringsSep ", " watching}); its exporters are one per machine";
        }
      ];
    };
  };
}
