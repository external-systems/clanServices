# The Grafana dashboards (D295), made here and not taken from upstream: those
# name jobs and labels this service does not use, and some need an exporter
# that is not here. `{ <file name> = <dashboard>; }`, for `builtins.toJSON`.
#
# A panel is `{ title; unit; queries = { <legend> = <PromQL>; }; }`, and
# with `stat = true` one number. The VM suite asks Prometheus every query.
{lib}: let
  source = {
    type = "prometheus";
    uid = "\${source}";
  };
  # Loki, the data source of a panel with `loki = true` (D297)
  logs = {
    type = "loki";
    uid = "clan-logs";
  };
  # a drop-down of the values of one label
  choice = name: label: query: {
    inherit name label;
    type = "query";
    datasource = source;
    query = {
      inherit query;
      refId = name;
    };
    definition = query;
    refresh = 2;
    sort = 1;
    multi = true;
    includeAll = true;
    allValue = ".*";
    current = {
      text = "All";
      value = "$__all";
    };
  };
  machine = choice "machine" "Machine" "label_values(up{job=\"node\"}, instance)";
  node = choice "machine" "Node" "label_values(up{job=~\".+-kubelet\"}, instance)";
  cluster = choice "cluster" "Cluster" "label_values(up{job=~\".+-kubelet\"}, cluster)";

  panel = index: {
    title,
    queries,
    unit ? "short",
    stat ? false,
    # a stat: green up to it and red from it on, or the other way round
    badFrom ? null,
    goodFrom ? null,
    description ? "",
    max ? null,
    loki ? false,
    # the lines themselves, not a graph
    lines ? false,
    ...
  }: let
    from =
      if loki
      then logs
      else source;
  in {
    id = index + 1;
    inherit title description;
    type =
      if lines
      then "logs"
      else if stat
      then "stat"
      else "timeseries";
    datasource = from;
    targets = lib.imap0 (number: legend: {
      refId = lib.elemAt lib.upperChars number;
      datasource = from;
      expr = queries.${legend};
      legendFormat = legend;
      instant = stat;
      range = !stat;
    }) (builtins.attrNames queries);
    fieldConfig = {
      overrides = [];
      defaults =
        {
          inherit unit;
          min =
            if stat
            then null
            else 0;
          inherit max;
        }
        // (
          if stat
          then {
            color.mode = "thresholds";
            thresholds = {
              mode = "absolute";
              steps =
                if badFrom != null
                then [
                  {
                    color = "green";
                    value = null;
                  }
                  {
                    color = "red";
                    value = badFrom;
                  }
                ]
                else if goodFrom != null
                then [
                  {
                    color = "red";
                    value = null;
                  }
                  {
                    color = "green";
                    value = goodFrom;
                  }
                ]
                else [
                  {
                    color = "blue";
                    value = null;
                  }
                ];
            };
          }
          else {
            custom = {
              fillOpacity = 8;
              showPoints = "never";
            };
          }
        );
    };
    options =
      if lines
      then {
        showTime = true;
        wrapLogMessage = true;
        sortOrder = "Descending";
        enableLogDetails = true;
      }
      else if stat
      then {
        reduceOptions.calcs = ["lastNotNull"];
        colorMode = "background";
        graphMode = "none";
      }
      else {
        tooltip = {
          mode = "multi";
          sort = "desc";
        };
        legend = {
          displayMode = "list";
          placement = "bottom";
        };
      };
  };
  # numbers four in a row, graphs two in a row, in the order given
  place = panels: let
    stats = builtins.filter (p: p.stat or false) panels;
    graphs = builtins.filter (p: !(p.stat or false) && !(p.lines or false)) panels;
    texts = builtins.filter (p: p.lines or false) panels;
    below = 4 * ((builtins.length stats + 3) / 4);
  in
    lib.imap0 (i: p:
      panel i p
      // {
        gridPos = {
          h = 4;
          w = 6;
          x = 6 * lib.mod i 4;
          y = 4 * (i / 4);
        };
      })
    stats
    ++ lib.imap0 (i: p:
      panel (builtins.length stats + i) p
      // {
        gridPos = {
          h = 8;
          w = 12;
          x = 12 * lib.mod i 2;
          y = below + 8 * (i / 2);
        };
      })
    graphs
    # the lines take the whole width, below everything
    ++ lib.imap0 (i: p:
      panel (builtins.length stats + builtins.length graphs + i) p
      // {
        gridPos = {
          h = 14;
          w = 24;
          x = 0;
          y = below + 8 * ((builtins.length graphs + 1) / 2) + 14 * i;
        };
      })
    texts;
  dashboard = uid: title: variables: panels: {
    inherit title;
    uid = "clan-${uid}";
    tags = ["clan"];
    schemaVersion = 39;
    editable = false;
    refresh = "1m";
    time = {
      from = "now-6h";
      to = "now";
    };
    links = [
      {
        type = "dashboards";
        title = "Dashboards";
        tags = ["clan"];
        asDropdown = true;
        keepTime = true;
      }
    ];
    templating.list =
      [
        {
          name = "source";
          label = "Source";
          type = "datasource";
          query = "prometheus";
          hide = 2;
          current = {};
        }
      ]
      ++ variables;
    panels = place panels;
  };

  on = ''instance=~"$machine"'';
  sent = ''machine=~"$machine"'';
  search = {
    name = "search";
    label = "Search";
    type = "textbox";
    query = "";
    current = {
      text = "";
      value = "";
    };
  };
  of = ''cluster=~"$cluster"'';
  # K3s answers with every metric of its one process on the kubelet's port
  # and on the API's: a query names the job, or it counts twice
  kubelet = ''job=~".+-kubelet",${of}'';
  api = ''job=~".+-apiserver",${of}'';
  member = ''job=~".+-etcd",${of}'';
  # a pod's containers, without the sandbox and the sums above them
  pods = ''job=~".+-cadvisor",${of},container!="",container!="POD"'';
  cpu = ''1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle",${on}}[5m]))'';
  memory = "1 - node_memory_MemAvailable_bytes{${on}} / node_memory_MemTotal_bytes{${on}}";
  disk = ''1 - node_filesystem_avail_bytes{mountpoint="/",${on}} / node_filesystem_size_bytes{mountpoint="/",${on}}'';
  quantile = q: metric: labels: by: "histogram_quantile(${q}, sum by (le, ${by}) (rate(${metric}_bucket{${labels}}[5m])))";
in
  {
    hasClusters,
    hasLogs ? false,
  }:
    {
      overview = dashboard "overview" "Overview" [machine] [
        {
          title = "Targets down";
          stat = true;
          badFrom = 1;
          description = "A Cilium operator is on two nodes only, so its missing ones do not count.";
          queries.down = ''count(up{job!~".+-cilium-operator"} == 0) or vector(0)'';
        }
        {
          title = "Alerts firing";
          stat = true;
          badFrom = 1;
          queries.firing = ''count(ALERTS{alertstate="firing"}) or vector(0)'';
        }
        {
          title = "Failed units";
          stat = true;
          badFrom = 1;
          queries.failed = ''sum(systemd_unit_state{state="failed"}) or vector(0)'';
        }
        {
          title = "Machines up";
          stat = true;
          queries.up = ''sum(up{job="node"})'';
        }
        {
          title = "Processor";
          unit = "percentunit";
          max = 1;
          queries."{{instance}}" = cpu;
        }
        {
          title = "Memory";
          unit = "percentunit";
          max = 1;
          queries."{{instance}}" = memory;
        }
        {
          title = "Disk used, /";
          unit = "percentunit";
          max = 1;
          queries."{{instance}}" = disk;
        }
        {
          title = "Which alerts fire";
          queries."{{alertname}} {{instance}}" = ''ALERTS{alertstate="firing"} or vector(0)'';
        }
      ];
      servers = dashboard "servers" "Servers" [machine] [
        {
          title = "Processor";
          unit = "percentunit";
          max = 1;
          queries."{{instance}}" = cpu;
        }
        {
          title = "Load per processor, 5 minutes";
          queries."{{instance}}" = ''node_load5{${on}} / on (instance) count by (instance) (node_cpu_seconds_total{mode="idle",${on}})'';
        }
        {
          title = "Memory";
          unit = "percentunit";
          max = 1;
          queries."{{instance}}" = memory;
        }
        {
          title = "Disk used";
          unit = "percentunit";
          max = 1;
          queries."{{instance}} {{mountpoint}}" = ''1 - node_filesystem_avail_bytes{fstype!~"tmpfs|ramfs|overlay|efivarfs",${on}} / node_filesystem_size_bytes{fstype!~"tmpfs|ramfs|overlay|efivarfs",${on}}'';
        }
        {
          title = "Disk throughput";
          unit = "Bps";
          queries = {
            "{{instance}} read" = "sum by (instance) (rate(node_disk_read_bytes_total{${on}}[5m]))";
            "{{instance}} written" = "sum by (instance) (rate(node_disk_written_bytes_total{${on}}[5m]))";
          };
        }
        {
          title = "Waiting for the processor, memory or disk";
          unit = "percentunit";
          description = "Pressure: the share of time some process waited.";
          queries = {
            "{{instance}} processor" = "rate(node_pressure_cpu_waiting_seconds_total{${on}}[5m])";
            "{{instance}} memory" = "rate(node_pressure_memory_waiting_seconds_total{${on}}[5m])";
            "{{instance}} disk" = "rate(node_pressure_io_waiting_seconds_total{${on}}[5m])";
          };
        }
        {
          title = "Network received";
          unit = "Bps";
          queries."{{instance}} {{device}}" = ''rate(node_network_receive_bytes_total{device!~"lo|veth.*|lxc.*|cilium.*|pr[0-9]|pe[0io]|ip6tnl0",${on}}[5m])'';
        }
        {
          title = "Network sent";
          unit = "Bps";
          queries."{{instance}} {{device}}" = ''rate(node_network_transmit_bytes_total{device!~"lo|veth.*|lxc.*|cilium.*|pr[0-9]|pe[0io]|ip6tnl0",${on}}[5m])'';
        }
        {
          title = "Failed units";
          queries."{{instance}} {{name}}" = ''systemd_unit_state{state="failed",${on}} == 1 or vector(0)'';
        }
        {
          title = "Time since the start";
          unit = "s";
          queries."{{instance}}" = "time() - node_boot_time_seconds{${on}}";
        }
      ];
      network = dashboard "network" "Network" [machine] [
        {
          title = "BGP sessions up";
          stat = true;
          queries.up = "sum(frr_bgp_peer_state{${on}} == 1) or vector(0)";
        }
        {
          title = "BGP sessions down";
          stat = true;
          badFrom = 1;
          queries.down = "count(frr_bgp_peer_state{${on}} != 1) or vector(0)";
        }
        {
          title = "BFD sessions down";
          stat = true;
          badFrom = 1;
          queries.down = "count(frr_bfd_peer_state{${on}} != 1) or vector(0)";
        }
        {
          title = "Machines on the tailnet";
          stat = true;
          queries.up = ''count(node_network_info{device="tailscale0"}) or vector(0)'';
        }
        {
          title = "Who holds the public addresses";
          description = "One machine is at 1. Nobody holds them while no public service runs.";
          max = 1;
          queries."{{floating_ip}} {{instance}}" = "clan_floating_ip_holder{${on}} or vector(0)";
        }
        {
          title = "Tailnet traffic";
          unit = "Bps";
          queries = {
            "{{instance}} in" = ''rate(node_network_receive_bytes_total{device="tailscale0",${on}}[5m]) or vector(0)'';
            "{{instance}} out" = ''rate(node_network_transmit_bytes_total{device="tailscale0",${on}}[5m]) or vector(0)'';
          };
        }
        {
          title = "Routes heard over BGP";
          queries."{{instance}} from {{peer}} {{afi}}" = "frr_bgp_peer_prefixes_received_count_total{${on}} or vector(0)";
        }
        {
          title = "Dropped and broken packets";
          unit = "pps";
          queries."{{instance}} {{device}}" = ''rate(node_network_receive_drop_total{device!~"lo|veth.*|lxc.*",${on}}[5m]) + rate(node_network_receive_errs_total{device!~"lo|veth.*|lxc.*",${on}}[5m])'';
        }
      ];
    }
    // lib.optionalAttrs hasLogs {
      logs = dashboard "logs" "Logs" [machine search] [
        {
          title = "Lines by machine";
          unit = "cps";
          loki = true;
          queries."{{machine}}" = ''sum by (machine) (rate({job=~".+",${sent}}[$__auto]))'';
        }
        {
          title = "Errors by unit";
          unit = "cps";
          loki = true;
          queries."{{machine}} {{unit}}" = ''topk(10, sum by (machine, unit) (rate({job="journal",${sent}} | level=~"emerg|alert|crit|error" [$__auto])))'';
        }
        {
          title = "Taken from all machines";
          unit = "Bps";
          description = "`logs.rate` is the most; over it the machines wait.";
          queries.text = "sum(rate(loki_distributor_bytes_received_total[5m]))";
        }
        {
          title = "Lost lines";
          queries = {
            "{{instance}} sender" = "sum by (instance) (increase(fluentbit_output_dropped_records_total{${on}}[15m]))";
            # no counter before the first one
            "refused by the server" = "sum(increase(loki_discarded_samples_total[15m])) or vector(0)";
          };
        }
        {
          title = "Errors";
          loki = true;
          lines = true;
          queries.errors = ''{job="journal",${sent}} | level=~"emerg|alert|crit|error" |~ "(?i)$search"'';
        }
        {
          title = "Everything";
          loki = true;
          lines = true;
          queries.all = ''{job=~".+",${sent}} |~ "(?i)$search"'';
        }
      ];
    }
    // lib.optionalAttrs hasClusters {
      kubernetes = dashboard "kubernetes" "Kubernetes" [cluster node] [
        {
          title = "Nodes answering";
          stat = true;
          queries.nodes = ''sum(up{job=~".+-kubelet",${of}})'';
        }
        {
          title = "Pods running";
          stat = true;
          queries.pods = "sum(kubelet_running_pods{${kubelet}})";
        }
        {
          title = "API requests that fail";
          unit = "percentunit";
          stat = true;
          badFrom = 0.01;
          description = "Answers of the kind 5xx, of all, over 5 minutes.";
          queries.failed = ''(sum(rate(apiserver_request_total{code=~"5..",${api}}[5m])) or vector(0)) / sum(rate(apiserver_request_total{${api}}[5m]))'';
        }
        {
          title = "Containers restarted, 1 hour";
          stat = true;
          badFrom = 3;
          queries.restarts = "sum(changes(container_start_time_seconds{${pods}}[1h])) or vector(0)";
        }
        {
          title = "Processor by namespace";
          unit = "cores";
          queries."{{namespace}}" = "sum by (namespace) (rate(container_cpu_usage_seconds_total{${pods},${on}}[5m]))";
        }
        {
          title = "Memory by namespace";
          unit = "bytes";
          queries."{{namespace}}" = "sum by (namespace) (container_memory_working_set_bytes{${pods},${on}})";
        }
        {
          title = "Pods with the most processor time";
          unit = "cores";
          queries."{{namespace}}/{{pod}}" = "topk(10, sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{${pods},${on}}[5m])))";
        }
        {
          title = "Pods with the most memory";
          unit = "bytes";
          queries."{{namespace}}/{{pod}}" = "topk(10, sum by (namespace, pod) (container_memory_working_set_bytes{${pods},${on}}))";
        }
        {
          title = "API requests";
          unit = "reqps";
          queries."{{verb}} {{code}}" = "sum by (verb, code) (rate(apiserver_request_total{${api}}[5m]))";
        }
        {
          title = "API answer time, 99 of 100";
          unit = "s";
          description = "Without the long requests: WATCH and CONNECT.";
          queries."{{verb}}" = quantile "0.99" "apiserver_request_duration_seconds" ''verb!~"WATCH|CONNECT",${api}'' "verb";
        }
        {
          title = "Pods per node";
          queries."{{instance}}" = "kubelet_running_pods{${kubelet},${on}}";
        }
        {
          title = "Time to start a pod, 99 of 100";
          unit = "s";
          queries."{{instance}}" = quantile "0.99" "kubelet_pod_worker_duration_seconds" ''${kubelet},${on}'' "instance";
        }
      ];
      cilium = dashboard "cilium" "Cilium" [cluster node] [
        {
          title = "Agents answering";
          stat = true;
          queries.agents = ''sum(up{job=~".+-cilium-agent",${of}})'';
        }
        {
          title = "Nodes it cannot reach";
          stat = true;
          badFrom = 1;
          queries.unreachable = "sum(cilium_unreachable_nodes{${of}}) or vector(0)";
        }
        {
          title = "Failing controllers";
          stat = true;
          badFrom = 1;
          queries.failing = "sum(cilium_controllers_failing{${of}}) or vector(0)";
        }
        {
          title = "BGP sessions of Cilium";
          stat = true;
          queries.sessions = "sum(cilium_bgp_control_plane_session_state{${of}}) or vector(0)";
        }
        {
          title = "Dropped packets by reason";
          unit = "pps";
          queries."{{instance}} {{reason}}" = "sum by (instance, reason) (rate(cilium_drop_count_total{${of},${on}}[5m]))";
        }
        {
          title = "Forwarded packets";
          unit = "pps";
          queries."{{instance}} {{direction}}" = "sum by (instance, direction) (rate(cilium_forward_count_total{${of},${on}}[5m]))";
        }
        {
          title = "Flows by verdict";
          unit = "ops";
          queries."{{verdict}}" = "sum by (verdict) (rate(hubble_flows_processed_total{${of},${on}}[5m]))";
        }
        {
          title = "Flows dropped by policy or fault";
          unit = "ops";
          queries."{{reason}}" = "sum by (reason) (rate(hubble_drop_total{${of},${on}}[5m])) or vector(0)";
        }
        {
          title = "How full the eBPF maps are";
          unit = "percentunit";
          description = "The five fullest. A full map drops new connections.";
          max = 1;
          queries."{{instance}} {{map_name}}" = "topk(5, cilium_bpf_map_pressure{${of},${on}})";
        }
        {
          title = "Endpoints";
          queries."{{instance}} {{endpoint_state}}" = "cilium_endpoint_state{${of},${on}}";
        }
        {
          title = "Errors and warnings in the agents' logs";
          unit = "ops";
          queries."{{instance}} {{level}}" = "sum by (instance, level) (rate(cilium_errors_warnings_total{${of},${on}}[5m]))";
        }
        {
          title = "Memory of the agents";
          unit = "bytes";
          queries."{{instance}}" = ''container_memory_working_set_bytes{job=~".+-cadvisor",container="cilium-agent",${of},${on}}'';
        }
      ];
      etcd = dashboard "etcd" "etcd" [cluster node] [
        {
          title = "Members with a leader";
          stat = true;
          queries.members = "sum(etcd_server_has_leader{${member}})";
        }
        {
          title = "Leader changes, 1 hour";
          stat = true;
          badFrom = 3;
          queries.changes = "max(changes(etcd_server_leader_changes_seen_total{${member}}[1h])) or vector(0)";
        }
        {
          title = "Failed proposals, 1 hour";
          stat = true;
          badFrom = 5;
          queries.failed = "sum(increase(etcd_server_proposals_failed_total{${member}}[1h])) or vector(0)";
        }
        {
          title = "Largest database";
          unit = "bytes";
          stat = true;
          badFrom = 1610612736;
          description = "Red from 1.5 GiB: at 2 GiB etcd takes no more writes, unless its quota was raised.";
          queries.size = "max(etcd_mvcc_db_total_size_in_bytes{${member}})";
        }
        {
          title = "Write to the log on disk, 99 of 100";
          unit = "s";
          description = "Healthy below 10 ms.";
          queries."{{instance}}" = quantile "0.99" "etcd_disk_wal_fsync_duration_seconds" "${member},${on}" "instance";
        }
        {
          title = "Commit to the database, 99 of 100";
          unit = "s";
          description = "Healthy below 25 ms.";
          queries."{{instance}}" = quantile "0.99" "etcd_disk_backend_commit_duration_seconds" "${member},${on}" "instance";
        }
        {
          title = "Round trip between members, 99 of 100";
          unit = "s";
          queries."{{instance}}" = "${quantile "0.99" "etcd_network_peer_round_trip_time_seconds" "${member},${on}" "instance"} or vector(0)";
        }
        {
          title = "Database size";
          unit = "bytes";
          queries = {
            "{{instance}} on disk" = ''etcd_mvcc_db_total_size_in_bytes{${member},${on}}'';
            "{{instance}} in use" = ''etcd_mvcc_db_total_size_in_use_in_bytes{${member},${on}}'';
          };
        }
        {
          title = "Proposals";
          unit = "ops";
          queries."{{instance}} committed" = ''rate(etcd_server_proposals_committed_total{${member},${on}}[5m])'';
        }
        {
          title = "Proposals that wait";
          queries."{{instance}}" = ''etcd_server_proposals_pending{${member},${on}}'';
        }
      ];
    }
