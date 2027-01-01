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
#           Cilium drift); on a router its CoreDNS and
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
# pushes travel over the fabric loopbacks only (§1 rule 1). Or the server
# sets `tailnetAddress` and they travel over the clan's tailnet
# (specs/tailnet-services.md §9b, D284): the targets and the clusters'
# nodes are found by tag, so an elastic worker is watched with no deploy.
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
  # The clan's tailnet (D284)
  tailnetLink = "tailscale0";
  tailnetRange = "100.64.0.0/10";
  # tailscaled's WireGuard is in its own process: no link to read
  tailnetExporters = removeAttrs exporters ["wireguard"];
  logsOf = instanceName: settings: import ./logs.nix {inherit lib instanceName settings;};
  tagsOf = instanceName: {
    server = "tag:${instanceName}-server";
    target = "tag:${instanceName}-target";
  };
  tailnetProgram = pkgs: name: settings: let
    program = pkgs.writers.writePython3 "monitoring-tailnet" {flakeIgnore = ["E501"];} (builtins.readFile ./tailnet.py);
  in
    pkgs.writeShellScript name "exec ${program} ${pkgs.writeText "${name}.json" (builtins.toJSON settings)}";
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
      out = ["host_service" "tailnet"];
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
        tailnetAddress = mkOption {
          type = types.nullOr (types.submodule {
            options = lib.genAttrs ["ipv4" "ipv6"] (family:
              mkOption {
                type = types.str;
                description = "The server's ${family} address, one that nothing else in the clan uses.";
              });
          });
          default = null;
          example = {
            ipv4 = "10.90.0.1";
            ipv6 = "fd00:90::1";
          };
          description = "Watch over the clan's tailnet: the server announces these two addresses there and binds its listeners to them, and finds the targets and the nodes of `clusters` by their tags. Pods push to `ipv4` or `ipv6`. Every machine of the instance is a client of the clan's `headscale`. null: over the `routed-fabric` loopbacks.";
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
          default = "7d";
          description = "How long Prometheus keeps samples.";
        };
        retentionSize = mkOption {
          type = types.nullOr types.str;
          default = "5GB";
          description = "The most disk space the samples may take: the oldest go first, before `retention` is over. Null: no limit.";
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
        grafana.dashboards = mkOption {
          type = types.bool;
          default = true;
          description = "Give Grafana this service's dashboards: an overview, the servers, the network and, with a watched cluster, Kubernetes, Cilium and etcd. They cannot be changed in Grafana: save a copy.";
        };
        grafana.https = {
          hostname = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "grafana.tail.infra.example.org";
            description = "Serve Grafana at https://<hostname>, on port 443 of this machine's tailnet addresses, and nowhere else: port 3000 closes. Who opens it is signed in by the owner of their device (`roles`). The name is `<name>.<baseDomain>` of the tailnet (`names` of the headscale server). On tailscale0, port 443 of this machine is then Grafana's, whatever else serves 443 on its other links. Null: port 3000, with Grafana's own login.";
          };
          roles = mkOption {
            type = types.attrsOf (types.enum ["Viewer" "Editor" "Admin"]);
            default = {};
            example = {
              super-admin = "Admin";
              developer = "Viewer";
            };
            description = "Groups of the headscale server's `people` and their role in Grafana. Who is in several has the highest. Everybody else, and every tagged machine, gets 403. The group must also reach port 443 of this machine (`reach`).";
          };
          certFile = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "The certificate chain (PEM), with `keyFile`. Null: a certificate from NixOS's ACME client by DNS-01, for a name of the tailnet answers nobody outside (the consumer sets `security.acme.acceptTerms` and `defaults.email`).";
          };
          keyFile = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "The private key (PEM) of `certFile`.";
          };
          dnsProvider = mkOption {
            type = types.str;
            default = "cloudflare";
            description = "ACME: the provider of the public zone, by lego's name. What it reads (for Cloudflare `CLOUDFLARE_DNS_API_TOKEN=...`, a token that may edit the DNS of that one zone) is asked for by `clan vars generate`.";
          };
          dnsResolver = mkOption {
            type = types.str;
            default = "1.1.1.1:53";
            description = "ACME: who is asked whether the record is there. Not this machine's own resolver: MagicDNS answers for the tailnet's domain and knows no public record in it.";
          };
        };
        logs = {
          enable = mkOption {
            type = types.bool;
            default = false;
            description = "Keep the targets' logs too: Loki on this machine, with Grafana as its reader, and Fluent Bit on every target, which sends the journal and, on a cluster's node, the pods' logs. Needs `tailnetAddress`. What a program writes to its log is then on this machine as well.";
          };
          retention = mkOption {
            type = types.strMatching "[0-9]+h";
            default = "72h";
            description = "How long Loki keeps a line, in hours, at least 24.";
          };
          rate = mkOption {
            type = types.ints.between 16 65536;
            default = 256;
            description = "KiB of text per second Loki takes from all machines together. It is the bound for the disk, as Loki has no other: 256 for 72 hours is 63 GiB of text, compressed about a tenth. Over it a sender waits and sends again.";
          };
          port = mkOption {
            type = types.port;
            default = 3101;
            description = "The port that takes the logs: writes only, from the targets only.";
          };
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
          description = "Load the minimal alert rules (specs/host-services.md §9.7): a target down, a BGP session down, a guard lockdown, a source filter missing, Cilium drift.";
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
      onTailnet = settings.tailnetAddress != null;
      own =
        if onTailnet
        then settings.tailnetAddress
        else transportOf exports machine.name;
      tags = tagsOf instanceName;
      logs = logsOf instanceName settings.logs;
      withLogs = settings.logs.enable;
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
      ownPrefixes = ["${own.ipv4}/32" "${own.ipv6}/128"];
      # the watched machines that are routers: their CoreDNS and CoreRAD
      # (G18)
      routers = builtins.filter (name: !onTailnet && builtins.any (value: (value.router or null) != null) (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == name && scope.serviceName == "router") exports))) targets;
    in {
      exports = mkExports {
        # who reaches whom on the tailnet; Headscale's policy refuses the rest
        tailnet = lib.mkIf onTailnet {
          tags = [tags.server];
          grants = let
            tcp = map (port: "tcp:${toString port}");
            nodeTags = cluster: ["tag:${cluster}-server" "tag:${cluster}-worker"];
          in
            [
              {
                src = [tags.server];
                dst = [tags.target];
                ip = tcp (builtins.attrValues tailnetExporters ++ lib.optional withLogs logs.metrics.port);
              }
            ]
            ++ lib.optional withLogs {
              src = [tags.target];
              dst = [tags.server];
              ip = tcp [settings.logs.port];
            }
            ++ lib.concatLists (lib.mapAttrsToList (cluster: facts: [
                {
                  src = [tags.server];
                  dst = nodeTags cluster;
                  ip = tcp (builtins.attrValues clusterPorts ++ lib.optional settings.kubeMetrics kubeletPort);
                }
                {
                  src = [tags.server];
                  dst = ["tag:${cluster}-server"];
                  ip = tcp ([etcdPort] ++ lib.optional settings.kubeMetrics facts.apiPort);
                }
              ])
              clusterFacts)
            ++ map (cluster: {
              src = cluster.sources;
              dst = ownPrefixes;
              ip = tcp [settings.push.port];
            })
            pushClusters;
          routes = lib.genAttrs ownPrefixes (_: [tags.server]);
        };
        host_service = {
          scrape = {
            inherit (settings) clusters kubeMetrics;
            tag =
              if onTailnet
              then tags.server
              else null;
            hostPorts = lib.sort builtins.lessThan (builtins.attrValues clusterPorts ++ [etcdPort]);
          };
          # R13: the push front, never Prometheus's port
          endpoints.remote-write = {
            address = settings.tailnetAddress;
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
        # D284: the machines of one group, found on the tailnet by tag; the
        # job adds its port
        found = group: "/run/monitoring-${instanceName}/${group}.json";
        foundJob = job: port: group: labels: {
          job_name = job;
          file_sd_configs = [
            {
              files = [(found group)];
              refresh_interval = "30s";
            }
          ];
          relabel_configs =
            [
              {
                source_labels = ["__address__"];
                regex = "(.+)";
                replacement = "$1:${toString port}";
                target_label = "__address__";
              }
            ]
            ++ lib.mapAttrsToList (label: value: {
              target_label = label;
              replacement = value;
            })
            labels;
        };
        groups =
          {targets = [tags.target];}
          // lib.concatMapAttrs (cluster: _: {
            "${cluster}-nodes" = ["tag:${cluster}-server" "tag:${cluster}-worker"];
            "${cluster}-servers" = ["tag:${cluster}-server"];
          })
          clusterFacts;
        queryOf = group: "monitoring-${instanceName}-${group}";
        findTargets = tailnetProgram pkgs "monitoring-${instanceName}-targets" {
          senders = lib.optionalAttrs withLogs {
            query = "/run/tailnet-peers/${queryOf "targets"}.json";
            inherit (logs) table;
            nft = lib.getExe pkgs.nftables;
          };
          server =
            lib.mapAttrsToList (group: groupTags: {
              query = "/run/tailnet-peers/${queryOf group}.json";
              file = found group;
              tags = groupTags;
            })
            groups;
        };
        # the server's own addresses: on a link of their own, announced
        # beside whatever else this machine announces
        addressLink = "monitoring0";
        addAddress = pkgs.writeShellApplication {
          name = "monitoring-address";
          runtimeInputs = [pkgs.iproute2];
          text = ''
            ip link show ${addressLink} >/dev/null 2>&1 || ip link add ${addressLink} type dummy
            ip address replace ${own.ipv4}/32 dev ${addressLink}
            ip address replace ${own.ipv6}/128 dev ${addressLink} nodad
            ip link set ${addressLink} up
          '';
        };
        announce = pkgs.writeShellApplication {
          name = "monitoring-announce";
          runtimeInputs = [config.services.tailscale.package pkgs.jq];
          text = ''
            routes=$(tailscale debug prefs | jq -er '((.AdvertiseRoutes // []) + ${builtins.toJSON ownPrefixes}) | unique | join(",")')
            # and the way back to the pods
            tailscale set --advertise-routes="$routes" --accept-routes
          '';
        };
        secrets = "monitoring-${instanceName}-grafana";
        # D301: Grafana's page by name, nginx on a port no other front has.
        # Grafana believes the name in a header, so it listens on a socket
        # that nginx alone may open: on loopback any user of this machine
        # could send that header.
        inherit (settings.grafana) https;
        withHttps = settings.grafana.enable && https.hostname != null;
        httpsPort = 3443;
        # what a machine of the tailnet dials, and who listens for it
        grafanaPort =
          if withHttps
          then {
            asked = 443;
            served = httpsPort;
          }
          else {
            asked = 3000;
            served = 3000;
          };
        withAcme = withHttps && https.certFile == null;
        grafanaSocket = "/run/grafana/grafana.sock";
        # the groups of the tailnet's own server, and the users of ours
        knownPeople = lib.foldl' (found: value: found // (value.tailnet.people or {})) {} (lib.attrValues (clanLib.selectExports (scope: scope.serviceName == "headscale") exports));
        # the last one written wins: the highest role
        roleOf = lib.foldl' (found: role:
          found
          // lib.genAttrs (lib.concatMap (group: knownPeople.${group} or []) (lib.attrNames (lib.filterAttrs (_: given: given == role) https.roles))) (_: role)) {} ["Viewer" "Editor" "Admin"];
        dnsSecret = "monitoring-${instanceName}-acme-dns";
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
                  # the operator is on two nodes, whichever they are
                  expr = "up{job!~\".+-cilium-operator\"} == 0";
                  "for" = "5m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.job }} on {{ $labels.instance }} is not answering";
                }
                {
                  alert = "CiliumOperatorDown";
                  expr = "sum by (cluster) (up{job=~\".+-cilium-operator\"}) == 0";
                  "for" = "5m";
                  labels.severity = "critical";
                  annotations.summary = "No Cilium operator of the cluster {{ $labels.cluster }} is answering";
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
                  # every candidate looks bad: the address stays (D247)
                  alert = "FloatingIpNoHolder";
                  expr = "sum by (floating_ip) (clan_floating_ip_holder) == 0";
                  "for" = "1m";
                  labels.severity = "critical";
                  annotations.summary = "No machine is fit to hold the floating address of {{ $labels.floating_ip }}: it stays where it is and will not fail over";
                }
                {
                  alert = "DiskAlmostFull";
                  expr = "node_filesystem_avail_bytes{fstype=~\"ext4|btrfs|xfs|zfs\"} / node_filesystem_size_bytes < 0.1";
                  "for" = "10m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.instance }}: less than a tenth of {{ $labels.mountpoint }} is free";
                }
                {
                  alert = "LogsLost";
                  expr = "sum by (instance) (increase(fluentbit_output_dropped_records_total[15m])) > 0 or sum by (instance) (increase(loki_discarded_samples_total[15m])) > 0";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }} lost log lines: the server was away for long, or more came than `logs.rate` allows";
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
        kubeVars = import ../../lib/kube-cluster/vars.nix {inherit lib;};
        kubeGenerator = kubeVars.metricsCertName instanceName;
        kubeFiles = cluster: config.clan.core.vars.generators.${kubeGenerator cluster}.files;
        tlsOf = cluster: {
          ca_file = (kubeFiles cluster)."server-ca.crt".path;
          cert_file = (kubeFiles cluster)."client.crt".path;
          key_file = (kubeFiles cluster)."client.key".path;
        };
        dashboards = pkgs.linkFarm "monitoring-dashboards" (
          lib.mapAttrs' (name: dashboard: lib.nameValuePair "${name}.json" (pkgs.writeText "${name}.json" (builtins.toJSON dashboard)))
          (import ./dashboards.nix {inherit lib;} {
            hasClusters = clusterFacts != {} && settings.kubeMetrics;
            hasLogs = withLogs;
          })
        );
        # K3s is one process: its kubelet answers with the metrics of the API
        # server too, and the API server with the kubelet's. The histograms
        # are the largest ones, and no rule or dashboard here reads them
        # (D295; two thirds of all series).
        without = names: {
          metric_relabel_configs = [
            {
              source_labels = ["__name__"];
              regex = lib.concatStringsSep "|" names;
              action = "drop";
            }
          ];
        };
        notTheKubelets = without ["(aggregator|apiextensions|apiserver|authentication|authorization|endpoint_slice|etcd|field_validation|lasso|node_authorizer|scheduler|watch|workqueue)_.+"];
        notTheApis = without [
          "(container|kubelet|prober|storage|volume)_.+"
          "kubernetes_feature_enabled"
          "(etcd_request_duration|apiserver_request_sli_duration|apiserver_watch_list_duration|apiserver_watch_cache_read_wait|workqueue_(queue|work)_duration|scheduler_plugin_execution_duration)_seconds_bucket"
          "apiserver_(request_body_size_bytes|response_sizes|watch_events_sizes)_bucket"
        ];
        clusterJobs = cluster: facts: let
          members = withFabric (builtins.attrNames facts.members);
          nodes =
            if onTailnet
            then "${cluster}-nodes"
            else members;
          serverNodes =
            if onTailnet
            then "${cluster}-servers"
            else builtins.filter (name: facts.members.${name}.server or false) members;
          labels = {inherit cluster;};
          job =
            if onTailnet
            then foundJob
            else staticJob;
        in
          lib.mapAttrsToList (name: port: job "${cluster}-${name}" port nodes labels) clusterPorts
          ++ [(job "${cluster}-etcd" etcdPort serverNodes labels)]
          ++ lib.optionals settings.kubeMetrics (
            lib.mapAttrsToList (name: path:
              job "${cluster}-${name}" kubeletPort nodes labels
              // {
                scheme = "https";
                metrics_path = path;
                tls_config = tlsOf cluster;
              }
              // lib.optionalAttrs (name == "kubelet") notTheKubelets)
            kubeletPaths
            ++ [
              (job "${cluster}-apiserver" facts.apiPort serverNodes labels
                // {
                  scheme = "https";
                  tls_config = tlsOf cluster;
                }
                // notTheApis)
            ]
          );
      in {
        imports = [../../lib/tailnet-peers ../../lib/ownership.nix];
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
                assertion = onTailnet || lib.all (name: transportOf exports name != null) targets;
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
                assertion = !withLogs || onTailnet;
                message = "monitoring/${instanceName}: `logs.enable` needs `tailnetAddress`: the senders find the server on the tailnet";
              }
              {
                assertion = https.hostname == null || (onTailnet && settings.grafana.enable);
                message = "monitoring/${instanceName}: `grafana.https` needs Grafana and `tailnetAddress`: the page is for the tailnet";
              }
              {
                assertion = !withHttps || (https.roles != {} && lib.all (group: knownPeople ? ${group}) (lib.attrNames https.roles));
                message = "monitoring/${instanceName}: `grafana.https.roles` names the groups of `people` (headscale) that may open Grafana, at least one; unknown: ${lib.concatStringsSep ", " (lib.filter (group: !(knownPeople ? ${group})) (lib.attrNames https.roles))}";
              }
              {
                assertion = !(roleOf ? admin);
                message = "monitoring/${instanceName}: a person is called 'admin', as Grafana's own account: they would be signed in as it";
              }
              {
                assertion = (https.certFile == null) == (https.keyFile == null);
                message = "monitoring/${instanceName}: set grafana.https.certFile and grafana.https.keyFile together";
              }
              {
                assertion = !withAcme || (config.security.acme.acceptTerms && config.security.acme.defaults.email != null);
                message = "monitoring/${instanceName}: grafana.https gets its certificate by ACME: set security.acme.acceptTerms = true and security.acme.defaults.email on this machine";
              }
              {
                assertion = settings.alertmanager.webhook.url == null || settings.alertmanager.webhook.urlFile == null;
                message = "monitoring/${instanceName}: set alertmanager.webhook.url or alertmanager.webhook.urlFile, not both";
              }
            ];
          }
          (lib.mkIf onTailnet {
            clanServices.tailnetPeers.queries =
              lib.mapAttrs' (group: groupTags:
                lib.nameValuePair (queryOf group) {
                  tags = groupTags;
                  details = true;
                  run = findTargets;
                  # a cluster on this machine never waits for its monitoring
                  required = false;
                })
              groups;
            # This service makes the link, not netif: IfState removes every
            # link nobody claims (D291)
            clanServices.networking.owners."monitoring-${instanceName}".interfaces = ["^${addressLink}"];
            systemd = {
              tmpfiles.rules = ["d /run/monitoring-${instanceName} 0755 root root -"];
              services = {
                monitoring-address = {
                  description = "The monitoring server's own addresses";
                  wantedBy = ["multi-user.target"];
                  before = ["prometheus.service" "loki.service" "alertmanager.service" "grafana.service" "nginx.service"];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    ExecStart = lib.getExe addAddress;
                  };
                };
                # the login and tailscaled-set both write the routes of the
                # configuration: after each of them, every time. They start
                # with tailscaled, and `partOf` follows restarts only
                monitoring-announce = {
                  description = "Announce the monitoring server's addresses on the tailnet";
                  wantedBy = ["multi-user.target"];
                  after = ["tailscaled.service" "tailscaled-autoconnect.service" "tailscaled-set.service" "monitoring-address.service"];
                  partOf = ["tailscaled.service" "tailscaled-autoconnect.service" "tailscaled-set.service"];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    ExecStart = lib.getExe announce;
                    Restart = "on-failure";
                    RestartSec = 5;
                  };
                };
              };
            };
            # Grafana at the machine's own name in the tailnet too: a machine
            # that accepts no routes knows no way to the declared address.
            # An `ingress` on the same machine redirects the whole port at
            # dstnat - 10, and the first NAT rule wins: go before it
            networking.nftables = lib.mkIf settings.grafana.enable {
              enable = true;
              tables."monitoring-${instanceName}-grafana" = {
                family = "inet";
                content = ''
                  chain prerouting {
                    type nat hook prerouting priority dstnat - 20; policy accept;
                    iifname "${tailnetLink}" fib daddr type local tcp dport ${toString grafanaPort.asked} dnat ip to ${own.ipv4}:${toString grafanaPort.served}
                    iifname "${tailnetLink}" fib daddr type local tcp dport ${toString grafanaPort.asked} dnat ip6 to [${own.ipv6}]:${toString grafanaPort.served}
                  }
                '';
              };
            };
            # The pods' pushes, and Grafana for whom the policy lets in: it
            # asks for a password. Prometheus and Alertmanager ask nobody,
            # so they answer on this machine only.
            networking.firewall.extraInputRules = lib.concatStrings (
              lib.concatMap (cluster:
                map (source: ''
                  iifname "${tailnetLink}" ${
                    if lib.hasInfix ":" source
                    then "ip6 saddr ${source} ip6 daddr ${own.ipv6}"
                    else "ip saddr ${source} ip daddr ${own.ipv4}"
                  } tcp dport ${toString settings.push.port} accept
                '')
                cluster.sources)
              pushClusters
              ++ lib.optional settings.grafana.enable ''
                iifname "${tailnetLink}" ip daddr ${own.ipv4} tcp dport ${toString grafanaPort.served} accept
                iifname "${tailnetLink}" ip6 daddr ${own.ipv6} tcp dport ${toString grafanaPort.served} accept
              ''
            );
          })
          (lib.mkIf (withLogs && onTailnet) (logs.server {inherit own tailnetLink tailnetRange findTargets;}))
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
              // lib.optionalAttrs withAcme {
                ${dnsSecret} = {
                  prompts.environment = {
                    description = "monitoring ${instanceName}: what the DNS provider '${https.dnsProvider}' reads for the certificate of ${https.hostname}, one NAME=value per line. A token for the one zone only";
                    type = "multiline-hidden";
                  };
                  files.environment = {};
                  script = ''cp "$prompts/environment" "$out/environment"'';
                };
              }
              // lib.optionalAttrs settings.kubeMetrics (lib.listToAttrs (map (cluster:
                  lib.nameValuePair (kubeGenerator cluster) (lib.recursiveUpdate
                    (kubeVars.mkMetricsCertGenerator {inherit pkgs instanceName cluster;}).${kubeGenerator cluster} {
                      # deployed files Prometheus reads at run time (the
                      # certificates too: no store path, one owner)
                      files = lib.genAttrs ["client.crt" "client.key" "server-ca.crt"] (_: {
                        owner = "prometheus";
                        restartUnits = ["prometheus.service"];
                      });
                    }))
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
              extraFlags = ["--web.enable-remote-write-receiver"] ++ lib.optional (settings.retentionSize != null) "--storage.tsdb.retention.size=${settings.retentionSize}" ++ listenV6 own settings.port;
              globalConfig.scrape_interval = settings.scrapeInterval;
              ruleFiles = lib.optional settings.defaultRules defaultRules ++ settings.ruleFiles;
              alertmanagers = lib.optional settings.alertmanager.enable {
                static_configs = [{targets = [(url own.ipv4 9093)];}];
              };
              # tier A: the targets' exporters and the clusters' host
              # ports; tier B: the kubelet and API metrics
              scrapeConfigs =
                (
                  if onTailnet
                  then lib.mapAttrsToList (job: port: foundJob job port "targets" {}) tailnetExporters
                  else lib.mapAttrsToList (job: port: staticJob job port (withFabric targets) {}) exporters
                )
                # G18: a router's CoreDNS and CoreRAD, which the target
                # role moves to the fabric loopback
                ++ lib.optionals (routers != []) (lib.mapAttrsToList (job: port: staticJob job port (withFabric routers) {}) routerPorts)
                ++ lib.optionals withLogs [
                  (foundJob "logs" logs.metrics.port "targets" {} // {metrics_path = logs.metrics.path;})
                  {
                    job_name = "loki";
                    static_configs = [
                      {
                        targets = [logs.lokiAddress];
                        labels.instance = machine.name;
                      }
                    ];
                  }
                ]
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
              # Grafana has no data source of its own any more: it fetches
              # twenty plugins from grafana.com at its first start, and
              # without them every panel is empty
              declarativePlugins = [pkgs.grafanaPlugins.prometheus] ++ lib.optional withLogs pkgs.grafanaPlugins.loki;
              settings = {
                # IPv6: a socket proxy on the fabric loopback (below)
                server =
                  if withHttps
                  then {
                    protocol = "socket";
                    socket = grafanaSocket;
                    socket_mode = "0660";
                    domain = https.hostname;
                    root_url = "https://${https.hostname}/";
                  }
                  else {
                    http_addr = own.ipv4;
                    http_port = 3000;
                  };
                # nginx says who it is, by the owner of the device
                "auth.proxy" = lib.mkIf withHttps {
                  enabled = true;
                  header_name = "X-Webauth-User";
                  header_property = "username";
                  auto_sign_up = true;
                  headers = "Name:X-Webauth-Name Role:X-Webauth-Role";
                };
                security = {
                  admin_password = "$__file{${config.clan.core.vars.generators.${secrets}.files.admin-password.path}}";
                  secret_key = "$__file{${config.clan.core.vars.generators.${secrets}.files.secret-key.path}}";
                };
                analytics.reporting_enabled = false;
                dashboards = lib.mkIf settings.grafana.dashboards {default_home_dashboard_path = "${dashboards}/overview.json";};
              };
              provision = {
                datasources.settings.datasources =
                  [
                    {
                      name = "Prometheus";
                      type = "prometheus";
                      url = "http://${url own.ipv4 settings.port}";
                      isDefault = true;
                    }
                  ]
                  ++ lib.optional withLogs {
                    name = "Loki";
                    type = "loki";
                    uid = "clan-logs";
                    url = "http://${logs.lokiAddress}";
                  };
                dashboards.settings.providers = lib.mkIf settings.grafana.dashboards [
                  {
                    name = "clan";
                    options.path = dashboards;
                    disableDeletion = true;
                    allowUiUpdates = false;
                  }
                ];
              };
            };

            # nginx may open Grafana's socket
            users.users = lib.mkIf withHttps {${config.services.nginx.user}.extraGroups = ["grafana"];};

            security.acme.certs = lib.mkIf withAcme {
              ${https.hostname} = {
                inherit (https) dnsProvider dnsResolver;
                environmentFile = config.clan.core.vars.generators.${dnsSecret}.files.environment.path;
                inherit (config.services.nginx) group;
                reloadServices = ["nginx.service"];
              };
            };

            # R13: the push front. nginx knows the cluster by the pod's
            # source address and passes `POST /api/v1/write` only; every
            # other method and path is refused, and so is a source of no
            # watched cluster.
            services.nginx = lib.mkMerge [
              (lib.mkIf withHttps {
                enable = true;
                virtualHosts."monitoring-${instanceName}-grafana" = {
                  serverName = https.hostname;
                  onlySSL = true;
                  listen = map (addr: {
                    inherit addr;
                    port = httpsPort;
                    ssl = true;
                  }) [own.ipv4 "[${own.ipv6}]"];
                  useACMEHost = lib.mkIf withAcme https.hostname;
                  sslCertificate = lib.mkIf (!withAcme) https.certFile;
                  sslCertificateKey = lib.mkIf (!withAcme) https.keyFile;
                  locations = {
                    # The helper compares it with what it cuts from the name
                    # of the device, and Headscale ends that with a dot.
                    # Not `tailscaleAuth.expectedTailnet`: NixOS sends that
                    # to the page, and the helper never sees it.
                    "/auth".extraConfig = ''
                      proxy_set_header Expected-Tailnet "${lib.concatStringsSep "." (lib.tail (lib.splitString "." https.hostname))}.";
                    '';
                    "/" = {
                      # known only once the helper has answered
                      proxyPass = "http://$monitoring_grafana_to";
                      proxyWebsockets = true;
                      recommendedProxySettings = true;
                      extraConfig = ''
                        proxy_set_header X-Webauth-Role $monitoring_grafana_role;
                      '';
                    };
                  };
                };
                tailscaleAuth = {
                  enable = true;
                  virtualHosts = ["monitoring-${instanceName}-grafana"];
                };
                appendHttpConfig = ''
                  map $auth_user $monitoring_grafana_role {
                    default "";
                  ${lib.concatStrings (lib.mapAttrsToList (user: role: "  ${user} ${role};\n") roleOf)}}
                  map $monitoring_grafana_role $monitoring_grafana_to {
                    default monitoring_grafana;
                    "" monitoring_grafana_nobody;
                  }
                  upstream monitoring_grafana {
                    server unix:${grafanaSocket};
                  }
                  upstream monitoring_grafana_nobody {
                    server unix:/run/nginx/monitoring-nobody.sock;
                  }
                  server {
                    listen unix:/run/nginx/monitoring-nobody.sock;
                    return 403 "no role in Grafana for this person\n";
                  }
                '';
              })
              (lib.mkIf (pushClusters != []) {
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
              })
            ];

            systemd.services = lib.mkMerge [
              {
                # the listeners wait for the fabric loopback; one that finds
                # its address missing tries again for good (D292)
                prometheus = {
                  after = ["ifstate.service"];
                  unitConfig.StartLimitIntervalSec = 0;
                  serviceConfig.RestartSec = 5;
                };
                alertmanager = lib.mkIf settings.alertmanager.enable {
                  after = ["ifstate.service"];
                  unitConfig.StartLimitIntervalSec = 0;
                  serviceConfig.RestartSec = 5;
                };
                grafana = lib.mkIf settings.grafana.enable {after = ["ifstate.service"];};
                nginx = lib.mkIf (pushClusters != [] || withLogs || withHttps) {
                  after = ["ifstate.service"];
                  startLimitIntervalSec = lib.mkForce 0;
                };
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
              (lib.mkIf (settings.grafana.enable && !withHttps && (own.ipv6 or null) != null) {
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
            systemd.sockets = lib.mkIf (settings.grafana.enable && !withHttps && (own.ipv6 or null) != null) {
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
      mkExports,
      ...
    }: let
      # D284: the server decides which network carries the scrapes
      onTailnet = lib.any (server: (server.settings.tailnetAddress or null) != null) (lib.attrValues (roles.server.machines or {}));
      tags = tagsOf instanceName;
      own =
        if onTailnet
        then null
        else transportOf exports machine.name;
      # the server's own setting decides whether logs are sent
      server = lib.findFirst (value: value.settings.logs.enable or false) null (lib.attrValues (roles.server.machines or {}));
      sends = onTailnet && server != null;
      logs = logsOf instanceName server.settings.logs;
      isServer = (roles.server.machines or {}) ? ${machine.name};
      listening = onTailnet || own != null;
      servers = builtins.filter (value: value != null) (map (transportOf exports) (builtins.attrNames (roles.server.machines or {})));
      links = lib.optionals (own != null) (builtins.attrNames (own.interfaces or {}));
      quoted = "{ ${lib.concatMapStringsSep ", " (name: ''"${name}"'') links} }";
    in {
      exports = mkExports {tailnet = lib.mkIf onTailnet {tags = [tags.target];};};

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
        # the deciders of this machine (`floating-ip`, D247): one that does
        # not run counts as no holder
        deciders = lib.filterAttrs (name: unit: lib.hasPrefix "floating-ip-" name && (unit.serviceConfig.RuntimeDirectory or null) == name) config.systemd.services;
        floatingIp = metric: help: ''
              echo "# HELP ${metric} ${help}"
              echo "# TYPE ${metric} gauge"
          ${lib.concatMapStringsSep "\n" (name: ''
            grep '^${metric}{' /run/${name}/metrics.prom 2>/dev/null || echo '${metric}{floating_ip="${lib.removePrefix "floating-ip-" name}"} 0'
          '') (builtins.attrNames deciders)}
        '';
        # §9.7: the clan state the alert rules read, as node exporter
        # text. Each value is an observation of the machine, never a
        # change: the lockdown table, the source filter's own check and
        # the `CILIUM DRIFT` lines the kube guards unit writes to the
        # journal.
        probe = pkgs.writeShellApplication {
          name = "monitoring-clan-probe";
          # bpftool: the source filter's own check reads the tcx order
          runtimeInputs = [pkgs.nftables pkgs.coreutils pkgs.gnugrep config.systemd.package] ++ lib.optional filterOn pkgs.bpftools;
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
              ${lib.optionalString (deciders != {}) (floatingIp "clan_floating_ip_healthy" "1 while this machine is fit to hold the floating address (DP-K22)."
                + floatingIp "clan_floating_ip_holder" "1 while this machine holds the lock of the floating address (DP-K22).")}
            } > "$out.tmp"
            mv "$out.tmp" "$out"
          '';
        };
        # the address the exporters bind, found at run time
        # the server reads IPv4: on the tailnet that is the only listener
        v6 = port: lib.optionals (!onTailnet) (listenV6 own port);
        address =
          if onTailnet
          then "\${TAILNET_IPV4}"
          else own.ipv4;
        environment = "/run/monitoring-${instanceName}/address.env";
        guarded = builtins.attrValues tailnetExporters ++ lib.optional sends logs.metrics.port;
        exporterUnits = map (name: "prometheus-${name}-exporter") (builtins.attrNames tailnetExporters);
        table = "monitoring-${instanceName}";
        query = "monitoring-${instanceName}-server";
        findServer = tailnetProgram pkgs "monitoring-${instanceName}-server" {
          target = {
            query = "/run/tailnet-peers/${query}.json";
            inherit environment table;
            units = map (unit: "${unit}.service") exporterUnits ++ lib.optional sends "fluent-bit.service";
            logs = sends && !isServer;
            nft = lib.getExe pkgs.nftables;
            systemctl = "${config.systemd.package}/bin/systemctl";
          };
        };
        frr = config.services.frr.bgpd.enable;
      in {
        imports = [../../lib/tailnet-peers];
        # explicit `config`: its second half depends on the options the
        # machine has (a router's)
        config = lib.mkMerge [
          {
            assertions = [
              {
                assertion = listening;
                message = "monitoring/${instanceName}: the target '${machine.name}' holds no routed-fabric role (specs/host-services.md §9.1)";
              }
            ];

            services.prometheus.exporters = lib.mkIf listening {
              node = {
                enable = true;
                listenAddress = address;
                port = exporters.node;
                # §9.7: the clan state probe's file
                extraFlags = v6 exporters.node ++ ["--collector.textfile.directory=${textfiles}"];
              };
              # FRR's BGP and BFD state, through its vty socket (group
              # frrvty). No ospfd runs: its collector would log an error at
              # every scrape.
              frr = {
                enable = true;
                # Every target answers, so a silent one is a fault. Without
                # FRR there is nothing to read, and no user of its own.
                disabledCollectors = lib.mkIf (onTailnet && !frr) ["bgp" "bfd" "route" "status"];
                user = lib.mkIf (onTailnet && !frr) "frr-exporter";
                group = lib.mkIf (onTailnet && !frr) "frr-exporter";
                listenAddress = address;
                port = exporters.frr;
                extraFlags = v6 exporters.frr ++ ["--no-collector.ospf"];
              };
              # one series set per WireGuard peer: the last handshake and the
              # bytes (labels: the peer's public key and allowed IPs). It
              # binds one address: its IPv6 listener is a socket proxy below.
              wireguard = lib.mkIf (!onTailnet) {
                enable = true;
                listenAddress = address;
                port = exporters.wireguard;
              };
              # services and timers only: every unit and state is about 2600
              # series (`[.]`, not `\.`: systemd reads escapes in ExecStart)
              systemd = {
                enable = true;
                listenAddress = address;
                port = exporters.systemd;
                extraFlags = v6 exporters.systemd ++ ["--systemd.collector.unit-include=.+[.](service|timer)"];
              };
            };
            systemd = lib.mkIf listening {
              tmpfiles.rules = ["d ${textfiles} 0755 root root -"];
              services =
                lib.genAttrs (map (name: "prometheus-${name}-exporter") (builtins.attrNames (
                  if onTailnet
                  then {}
                  else exporters
                ))) (_: {after = ["ifstate.service"];})
                // {
                  monitoring-clan-probe = {
                    description = "The clan state for the alert rules, as node exporter text (specs/host-services.md §9.7)";
                    serviceConfig = {
                      Type = "oneshot";
                      ExecStart = lib.getExe probe;
                    };
                  };
                }
                // lib.optionalAttrs (own != null && (own.ipv6 or null) != null) {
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
              sockets = lib.optionalAttrs (own != null && (own.ipv6 or null) != null) {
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
          # D284: the firewall lets the tailnet in, and this table only the
          # servers. Its sets are empty until the first answer.
          (lib.mkIf onTailnet {
            clanServices.tailnetPeers.queries.${query} = {
              tags = [tags.server];
              required = false;
              run = findServer;
            };
            networking = {
              nftables = {
                enable = true;
                tables.${table} = {
                  family = "inet";
                  content = ''
                    set servers4 { type ipv4_addr; flags dynamic; }
                    set servers6 { type ipv6_addr; flags dynamic; }
                    chain input {
                      type filter hook input priority filter - 10; policy accept;
                      iifname "lo" accept
                      iifname "${tailnetLink}" ip saddr @servers4 accept
                      iifname "${tailnetLink}" ip6 saddr @servers6 accept
                      tcp dport { ${lib.concatMapStringsSep ", " toString guarded} } counter drop
                    }
                  '';
                };
              };
              firewall.extraInputRules = ''
                iifname "${tailnetLink}" ip saddr ${tailnetRange} tcp dport { ${lib.concatMapStringsSep ", " toString guarded} } accept
              '';
            };
            systemd = {
              tmpfiles.rules = ["d /run/monitoring-${instanceName} 0755 root root -"];
              services =
                lib.genAttrs exporterUnits (_: {
                  after = ["tailnet-peers.service"];
                  # until the machine has its address
                  startLimitIntervalSec = 0;
                  serviceConfig = {
                    EnvironmentFile = environment;
                    RestartSec = 5;
                  };
                })
                // {
                  # a load makes the table anew, with empty sets
                  nftables.serviceConfig = {
                    ExecStartPost = lib.mkAfter ["-${findServer}"];
                    ExecReload = lib.mkAfter ["${findServer}"];
                  };
                };
            };
          })
          (lib.mkIf sends (logs.sender {
            inherit pkgs environment;
            host =
              if isServer
              then server.settings.tailnetAddress.ipv4
              else null;
            readsPods = config.services.k3s.enable || config.services.rke2.enable;
          }))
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
