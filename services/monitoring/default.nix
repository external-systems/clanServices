# The `monitoring` clan service (specs/host-services.md §9): Prometheus,
# Alertmanager and Grafana on one machine, exporters on every machine to
# watch. The first consumer of the `host_service` export.
#
# Roles:
#   server  Prometheus, Alertmanager, Grafana, and the push front.
#           Exactly one per instance, no HA. Every listener binds the
#           machine's fabric loopback, both families. It exports what it
#           needs: the host ports it reads on the clusters' nodes (tier
#           A), the kubelet and API metrics with a metrics-only client
#           certificate (tier B), and the endpoint `remote-write` for the
#           clusters' pods. It writes no policy in a cluster. A minimal
#           alert rule set ships with it (§9.7); one webhook receiver.
#   target  the node, FRR, WireGuard and systemd exporters, on the
#           machine's fabric loopback, and the clan state probe (guards,
#           Cilium drift, the NAT64 health); on a router its CoreDNS and
#           CoreRAD metrics move to the fabric loopback.
#
# The push front (specs/host-services.md §9.6, review 2026-12-08 R13):
# pods never reach Prometheus. They push to nginx on `push.port`, which
# takes `POST /api/v1/write` only, knows the cluster by the pod's own
# source address (DP-K24: the pod CIDRs), caps the body and the rate, and
# hands the write to that cluster's vmagent. The vmagent sets the
# `cluster` label (a pushed one is overwritten), caps the series, buffers
# through an outage of Prometheus, and writes to Prometheus's
# remote-write receiver. Prometheus's port is for Grafana and the owner.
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
  # The router's metrics (G18), on a target that is a router
  routerPorts = {
    coredns = 9153;
    corerad = 9430;
  };
  # the cluster's vmagent behind the push front, on loopback
  vmagentBase = 9300;
  # The clan state probe's file, read by the node exporter (§9.7)
  textfiles = "/run/clan-metrics";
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
        # the routers among the targets: their CoreDNS and CoreRAD (G18)
        "router"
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
          description = "Prometheus's port, on the fabric loopback: the query API for Grafana and the owner. No pod reaches it: pods push to `push.port`.";
        };
        push = {
          port = mkOption {
            type = types.port;
            default = 9201;
            description = "The push front's port, the endpoint `remote-write` of the clusters' pods: `POST /api/v1/write` only, nothing to read (specs/host-services.md §9.6).";
          };
          maxSeries = mkOption {
            type = types.ints.positive;
            default = 100000;
            description = "Series one cluster may push per hour and per day; the rest is dropped and counted (vmagent's series limits).";
          };
          maxBodySize = mkOption {
            type = types.strMatching "[0-9]+[km]?";
            default = "16m";
            description = "The largest write request the front takes (nginx `client_max_body_size`).";
          };
          rate = mkOption {
            type = types.ints.positive;
            default = 50;
            description = "Write requests per second one cluster may send (burst 4 x the rate); over it the front answers 503.";
          };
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
        alertmanager.webhook = {
          url = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "http://ntfy.internal/alerts";
            description = "The one receiver: Alertmanager posts every alert to this webhook. It is in the store; a URL that carries a secret belongs in `urlFile`.";
          };
          urlFile = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "/run/secrets/vars/alert-webhook/url";
            description = "A file on the server (a clan var) that holds the webhook's URL. Set `url` or `urlFile`, not both. Neither: the alerts show in Alertmanager and go nowhere.";
          };
        };
        defaultRules = mkOption {
          type = types.bool;
          default = true;
          description = "Load the minimal alert rules (specs/host-services.md §9.7): a target down, a BGP session down, a guard lockdown, a source filter missing, Cilium drift, a NAT64 gateway withdrawn.";
        };
        ruleFiles = mkOption {
          type = types.listOf types.path;
          default = [];
          description = "More alert and recording rule files.";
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
      # the push front's clusters, each with its vmagent's port and the
      # pod CIDRs it is known by (DP-K24: the server sees the pod's own
      # address)
      pushClusters = lib.imap0 (index: name: {
        inherit name;
        port = vmagentBase + 1 + index;
        sources = builtins.filter (cidr: cidr != null) [
          (clusterFacts.${name}.network.podCIDRv4 or null)
          (clusterFacts.${name}.network.podCIDRv6 or null)
        ];
      }) (lib.sort builtins.lessThan (builtins.filter (name: clusterFacts ? ${name}) settings.clusters));
      sourceless = map (cluster: cluster.name) (builtins.filter (cluster: cluster.sources == []) pushClusters);
      # the watched machines that are routers: their CoreDNS and CoreRAD
      # (G18)
      routers = builtins.filter (name: builtins.any (value: (value.router or null) != null) (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == name && scope.serviceName == "router") exports))) targets;
    in {
      exports = mkExports {
        host_service = {
          scrape = {
            inherit (settings) clusters kubeMetrics;
            hostPorts = lib.sort builtins.lessThan (builtins.attrValues clusterPorts ++ [etcdPort]);
          };
          # R13: the push front, never Prometheus's port
          endpoints.remote-write = {
            inherit (settings.push) port;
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
        # R13: the cluster label of everything one cluster pushes
        relabel = cluster:
          pkgs.writeText "monitoring-push-${cluster}-relabel.json" (builtins.toJSON [
            {
              target_label = "cluster";
              replacement = cluster;
            }
          ]);
        # R33, §9.7: the minimal alert rules. JSON is YAML.
        defaultRules = pkgs.writeText "monitoring-rules.json" (builtins.toJSON {
          groups = [
            {
              name = "clan";
              rules = [
                {
                  alert = "TargetDown";
                  expr = "up == 0";
                  "for" = "5m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.job }} on {{ $labels.instance }} is not answering";
                }
                {
                  # 0 = down; 2 = administratively down (a drained member)
                  alert = "BgpSessionDown";
                  expr = "frr_bgp_peer_state == 0";
                  "for" = "2m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.instance }}: BGP session with {{ $labels.peer }} is down";
                }
                {
                  alert = "GuardLockdown";
                  expr = "clan_guard_lockdown == 1";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.instance }} is in a guard lockdown: a guard table or the source filter is gone";
                }
                {
                  alert = "SourceFilterMissing";
                  expr = "clan_source_filter_attached == 0";
                  "for" = "1m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.instance }}: the source filter is not first on every link";
                }
                {
                  alert = "CiliumDrift";
                  expr = "clan_cilium_drift_reports > 0";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }} reported CILIUM DRIFT: a Cilium safety key differs from the cluster's copy";
                }
                {
                  alert = "Nat64Withdrawn";
                  expr = "clan_nat64_up == 0";
                  "for" = "5m";
                  labels.severity = "warning";
                  annotations.summary = "NAT64 gateway {{ $labels.instance }} has withdrawn its beacon";
                }
                {
                  alert = "ClanProbeStale";
                  expr = "time() - clan_probe_timestamp_seconds > 300";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }}: the clan state probe has not run for 5 minutes";
                }
              ];
            }
          ];
        });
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
              {
                # R13: the front knows a cluster by its pods' addresses
                assertion = sourceless == [];
                message = "monitoring/${instanceName}: the clusters ${lib.concatStringsSep ", " sourceless} export no pod CIDR; the push front knows a cluster by its pods' source address (specs/host-services.md §9.6)";
              }
              {
                assertion = settings.alertmanager.webhook.url == null || settings.alertmanager.webhook.urlFile == null;
                message = "monitoring/${instanceName}: set alertmanager.webhook.url or alertmanager.webhook.urlFile, not both";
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
              # the receiver takes the push front's writes (its vmagents,
              # on this machine); no pod reaches this port
              extraFlags = ["--web.enable-remote-write-receiver"] ++ listenV6 own settings.port;
              globalConfig.scrape_interval = settings.scrapeInterval;
              ruleFiles = lib.optional settings.defaultRules defaultRules ++ settings.ruleFiles;
              alertmanagers = lib.optional settings.alertmanager.enable {
                static_configs = [{targets = [(url own.ipv4 9093)];}];
              };
              # tier A: the targets' exporters and the clusters' host
              # ports; tier B: the kubelet and API metrics
              scrapeConfigs =
                lib.mapAttrsToList (job: port: staticJob job port (withFabric targets) {}) exporters
                # G18: a router's CoreDNS and CoreRAD, which the target
                # role moves to the fabric loopback
                ++ lib.optionals (routers != []) (lib.mapAttrsToList (job: port: staticJob job port (withFabric routers) {}) routerPorts)
                ++ lib.concatLists (lib.mapAttrsToList clusterJobs clusterFacts);
              alertmanager = lib.mkIf settings.alertmanager.enable {
                enable = true;
                listenAddress = own.ipv4;
                port = 9093;
                # one Alertmanager: no gossip port (9094 on every
                # address by default)
                extraFlags = listenV6 own 9093 ++ ["--cluster.listen-address="];
                # R33: one webhook receiver; without one the alerts stay
                # in Alertmanager. The owner may replace the whole file.
                configuration = lib.mkDefault {
                  route = {
                    receiver = "owner";
                    group_by = ["alertname" "instance"];
                  };
                  receivers = [
                    ({name = "owner";}
                      // lib.optionalAttrs (settings.alertmanager.webhook.url != null || settings.alertmanager.webhook.urlFile != null) {
                        webhook_configs = [
                          (
                            if settings.alertmanager.webhook.url != null
                            then {inherit (settings.alertmanager.webhook) url;}
                            else {url_file = settings.alertmanager.webhook.urlFile;}
                          )
                        ];
                      })
                  ];
                };
              };
            };

            services.grafana = lib.mkIf settings.grafana.enable {
              enable = true;
              settings = {
                # IPv6: a socket proxy on the fabric loopback (below)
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

            # R13: the push front. nginx knows the cluster by the pod's
            # source address and passes `POST /api/v1/write` only; every
            # other method and path is refused, and so is a source of no
            # watched cluster.
            services.nginx = lib.mkIf (pushClusters != []) {
              enable = true;
              appendHttpConfig = ''
                geo $monitoring_push {
                  default "";
                ${lib.concatMapStrings (cluster: lib.concatMapStrings (cidr: "  ${cidr} 127.0.0.1:${toString cluster.port};\n") cluster.sources) pushClusters}}
                limit_req_zone $monitoring_push zone=monitoring_push:1m rate=${toString settings.push.rate}r/s;
              '';
              virtualHosts.monitoring-push = {
                listen =
                  [
                    {
                      addr = own.ipv4;
                      inherit (settings.push) port;
                    }
                  ]
                  ++ lib.optional ((own.ipv6 or null) != null) {
                    addr = "[${own.ipv6}]";
                    inherit (settings.push) port;
                  };
                locations = {
                  "= /api/v1/write".extraConfig = ''
                    if ($monitoring_push = "") {
                      return 403;
                    }
                    limit_except POST {
                      deny all;
                    }
                    client_max_body_size ${settings.push.maxBodySize};
                    limit_req zone=monitoring_push burst=${toString (4 * settings.push.rate)} nodelay;
                    proxy_http_version 1.1;
                    proxy_pass http://$monitoring_push;
                  '';
                  "/".return = "403";
                };
              };
            };

            systemd.services = lib.mkMerge [
              {
                # the listeners wait for the fabric loopback
                prometheus.after = ["ifstate.service"];
                alertmanager = lib.mkIf settings.alertmanager.enable {after = ["ifstate.service"];};
                grafana = lib.mkIf settings.grafana.enable {after = ["ifstate.service"];};
                nginx = lib.mkIf (pushClusters != []) {after = ["ifstate.service"];};
              }
              # R13: one vmagent per cluster: the cluster label set (a
              # pushed one overwritten), the series capped, an outage of
              # Prometheus buffered on disk
              (lib.listToAttrs (map (cluster:
                lib.nameValuePair "monitoring-push-${cluster.name}" {
                  description = "The push front's writer for cluster ${cluster.name} (specs/host-services.md §9.6)";
                  wantedBy = ["multi-user.target"];
                  after = ["ifstate.service" "prometheus.service"];
                  serviceConfig = {
                    ExecStart = lib.concatStringsSep " " [
                      "${pkgs.victoriametrics}/bin/vmagent"
                      "-httpListenAddr=127.0.0.1:${toString cluster.port}"
                      "-remoteWrite.url=http://${url own.ipv4 settings.port}/api/v1/write"
                      "-remoteWrite.forcePromProto=true"
                      "-remoteWrite.relabelConfig=${relabel cluster.name}"
                      "-remoteWrite.maxHourlySeries=${toString settings.push.maxSeries}"
                      "-remoteWrite.maxDailySeries=${toString settings.push.maxSeries}"
                      "-remoteWrite.maxDiskUsagePerURL=1GB"
                      "-remoteWrite.tmpDataPath=/var/lib/monitoring-push-${cluster.name}"
                      "-loggerLevel=WARN"
                    ];
                    DynamicUser = true;
                    StateDirectory = "monitoring-push-${cluster.name}";
                    Restart = "always";
                    RestartSec = 5;
                    CapabilityBoundingSet = [""];
                    NoNewPrivileges = true;
                    ProtectSystem = "strict";
                    ProtectHome = true;
                    PrivateTmp = true;
                    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
                  };
                })
              pushClusters))
              (lib.mkIf (settings.grafana.enable && (own.ipv6 or null) != null) {
                # Grafana binds one address: its IPv6 listener is a
                # socket proxy on the fabric loopback
                monitoring-grafana-v6 = {
                  description = "Grafana on the fabric loopback's IPv6 address";
                  requires = ["monitoring-grafana-v6.socket"];
                  after = ["monitoring-grafana-v6.socket" "grafana.service"];
                  serviceConfig = {
                    ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${url own.ipv4 3000}";
                    DynamicUser = true;
                  };
                };
              })
            ];
            systemd.sockets = lib.mkIf (settings.grafana.enable && (own.ipv6 or null) != null) {
              monitoring-grafana-v6 = {
                wantedBy = ["sockets.target"];
                listenStreams = [(url own.ipv6 3000)];
                # the fabric loopback may come after the socket
                socketConfig.FreeBind = true;
              };
            };
          })
        ];
      };
    };
  };

  roles.target = {
    description = "Runs the node, FRR, WireGuard and systemd exporters and the clan state probe on its fabric loopback";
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
    in {
      nixosModule = {
        config,
        options,
        pkgs,
        ...
      }: let
        # G18: a router's CoreDNS and CoreRAD move to the fabric loopback
        isRouter = options ? clanServices.gateway.router.enable && config.clanServices.gateway.router.enable;
        ports = "{ ${lib.concatMapStringsSep ", " toString (builtins.attrValues exporters ++ lib.optionals isRouter (builtins.attrValues routerPorts))} }";
        guards = config.clanServices.guards or {enable = false;};
        filterOn = guards.enable && (guards.rendered.filter.links != [] || guards.rendered.filter.guard.links != []);
        # `clan-source-filter check` reads the links only
        filterConfig = pkgs.writeText "monitoring-source-filter.json" (builtins.toJSON (guards.rendered.filter or {}));
        # §9.7: the clan state the alert rules read, as node exporter
        # text. Each value is an observation of the machine, never a
        # change: the lockdown table, the source filter's own check, the
        # `CILIUM DRIFT` lines the kube guards unit writes to the journal,
        # and the NAT64 health check's state file.
        probe = pkgs.writeShellApplication {
          name = "monitoring-clan-probe";
          # bpftool: the source filter's own check reads the tcx order
          runtimeInputs = [pkgs.nftables pkgs.jq pkgs.coreutils pkgs.gnugrep config.systemd.package] ++ lib.optional filterOn pkgs.bpftools;
          text = ''
            out=${textfiles}/clan.prom
            {
              echo "# HELP clan_probe_timestamp_seconds When the clan state probe last ran."
              echo "# TYPE clan_probe_timestamp_seconds gauge"
              echo "clan_probe_timestamp_seconds $(date +%s)"
              echo "# HELP clan_guard_lockdown 1 while the guard verifier's lockdown table is loaded (DP-H3)."
              echo "# TYPE clan_guard_lockdown gauge"
              if nft list tables | grep -Fx 'table inet clan-lockdown' >/dev/null; then
                echo "clan_guard_lockdown 1"
              else
                echo "clan_guard_lockdown 0"
              fi
              ${lib.optionalString filterOn ''
              echo "# HELP clan_source_filter_attached 1 while the source filter is first on every link it guards (DP-S5)."
              echo "# TYPE clan_source_filter_attached gauge"
              if /run/current-system/sw/bin/clan-source-filter check ${filterConfig} >/dev/null 2>&1; then
                echo "clan_source_filter_attached 1"
              else
                echo "clan_source_filter_attached 0"
              fi
            ''}
              echo "# HELP clan_cilium_drift_reports CILIUM DRIFT lines in the journal of the last 15 minutes."
              echo "# TYPE clan_cilium_drift_reports gauge"
              echo "clan_cilium_drift_reports $(journalctl --since=-15min -o cat --no-pager -q | grep -cF 'CILIUM DRIFT' || true)"
              health=/run/nat64-gateway/health.json
              if [ -s "$health" ]; then
                echo "# HELP clan_nat64_up 1 while the NAT64 gateway's beacon is up (specs/gateway.md §3.5)."
                echo "# TYPE clan_nat64_up gauge"
                echo "# HELP clan_nat64_guard 1 while the translator namespace's guard is loaded."
                echo "# TYPE clan_nat64_guard gauge"
                echo "# HELP clan_nat64_pool4_held Ports pool4 holds, every protocol (Jool's BIB entries)."
                echo "# TYPE clan_nat64_pool4_held gauge"
                echo "# HELP clan_nat64_pool4_percent Ports held against the smallest protocol's ports: an upper bound for each protocol."
                echo "# TYPE clan_nat64_pool4_percent gauge"
                echo "# HELP clan_nat64_sessions Jool's sessions."
                echo "# TYPE clan_nat64_sessions gauge"
                jq -r '"clan_nat64_up \(if .state == "up" then 1 else 0 end)",
                  "clan_nat64_guard \(if .guard then 1 else 0 end)",
                  (.pool4 // {} | select(.held != null) | "clan_nat64_pool4_held \(.held)"),
                  (.pool4 // {} | select(.percent != null) | "clan_nat64_pool4_percent \(.percent)"),
                  (.pool4 // {} | select(.sessions != null) | "clan_nat64_sessions \(.sessions)")' "$health" || true
              fi
            } > "$out.tmp"
            mv "$out.tmp" "$out"
          '';
        };
      in {
        # explicit `config`: its second half depends on the options the
        # machine has (a router's)
        config = lib.mkMerge [
          {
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
                # §9.7: the clan state probe's file
                extraFlags = listenV6 own exporters.node ++ ["--collector.textfile.directory=${textfiles}"];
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
              # bytes (labels: the peer's public key and allowed IPs). It
              # binds one address: its IPv6 listener is a socket proxy below.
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
            systemd = lib.mkIf (own != null) {
              tmpfiles.rules = ["d ${textfiles} 0755 root root -"];
              services =
                lib.genAttrs (map (name: "prometheus-${name}-exporter") (builtins.attrNames exporters)) (_: {after = ["ifstate.service"];})
                // {
                  monitoring-clan-probe = {
                    description = "The clan state for the alert rules, as node exporter text (specs/host-services.md §9.7)";
                    serviceConfig = {
                      Type = "oneshot";
                      ExecStart = lib.getExe probe;
                    };
                  };
                }
                // lib.optionalAttrs ((own.ipv6 or null) != null) {
                  monitoring-wireguard-v6 = {
                    description = "The WireGuard exporter on the fabric loopback's IPv6 address";
                    requires = ["monitoring-wireguard-v6.socket"];
                    after = ["monitoring-wireguard-v6.socket" "prometheus-wireguard-exporter.service"];
                    serviceConfig = {
                      ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${url own.ipv4 exporters.wireguard}";
                      DynamicUser = true;
                    };
                  };
                };
              timers.monitoring-clan-probe = {
                wantedBy = ["timers.target"];
                timerConfig = {
                  OnBootSec = "30s";
                  OnUnitActiveSec = "30s";
                };
              };
              sockets = lib.optionalAttrs ((own.ipv6 or null) != null) {
                monitoring-wireguard-v6 = {
                  wantedBy = ["sockets.target"];
                  listenStreams = [(url own.ipv6 exporters.wireguard)];
                  socketConfig.FreeBind = true;
                };
              };
            };

            # The exporters' ports, for the instance's server only, on the
            # fabric links only.
            networking.firewall.extraInputRules = lib.mkIf (own != null && links != []) (
              lib.concatMapStrings (server: ''
                iifname ${quoted} ip saddr ${server.ipv4} tcp dport ${ports} accept
                ${lib.optionalString ((server.ipv6 or null) != null) "iifname ${quoted} ip6 saddr ${server.ipv6} tcp dport ${ports} accept"}
              '')
              servers
            );
          }
          # G18: on a router the metrics listeners bind the fabric
          # loopback (IPv4: the server scrapes IPv4)
          (lib.optionalAttrs (options ? clanServices.gateway.router.metricsAddress && own != null) {
            clanServices.gateway.router.metricsAddress = own.ipv4;
          })
        ];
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
