# The clan's logs (D297): Loki beside Prometheus, and Fluent Bit on every
# target. The way in is a front that takes writes only, from the machines
# with the target's tag; Loki itself has no login and answers on loopback.
{
  lib,
  instanceName,
  settings,
}: let
  loki = 3100;
  table = "monitoring-${instanceName}-logs";
  push = "/loki/api/v1/push";
in {
  # what a machine's Fluent Bit serves about itself, as an exporter
  metrics = {
    port = 2020;
    path = "/api/v2/metrics/prometheus";
  };
  lokiAddress = "127.0.0.1:${toString loki}";
  inherit table;

  server = {
    own,
    tailnetLink,
    tailnetRange,
    findTargets,
  }: {
    services = {
      loki = {
        enable = true;
        configuration = {
          auth_enabled = false;
          analytics.reporting_enabled = false;
          server = {
            http_listen_address = "127.0.0.1";
            http_listen_port = loki;
            grpc_listen_address = "127.0.0.1";
            grpc_listen_port = 9095;
            log_level = "warn";
          };
          common = {
            instance_addr = "127.0.0.1";
            path_prefix = "/var/lib/loki";
            replication_factor = 1;
            ring.kvstore.store = "inmemory";
            storage.filesystem = {
              chunks_directory = "/var/lib/loki/chunks";
              rules_directory = "/var/lib/loki/rules";
            };
          };
          schema_config.configs = [
            {
              from = "2026-01-01";
              store = "tsdb";
              object_store = "filesystem";
              schema = "v13";
              index = {
                prefix = "index_";
                period = "24h";
              };
            }
          ];
          compactor = {
            working_directory = "/var/lib/loki/compactor";
            retention_enabled = true;
            delete_request_store = "filesystem";
          };
          # Loki has no limit for the disk. The rate is one: what comes in
          # during the retention is all there can be.
          limits_config = {
            retention_period = settings.retention;
            reject_old_samples = true;
            reject_old_samples_max_age = settings.retention;
            ingestion_rate_mb = settings.rate / 1024.0;
            ingestion_burst_size_mb = 16;
            # one unit that runs wild leaves room for the others
            per_stream_rate_limit = "${toString (settings.rate / 2)}KB";
            per_stream_rate_limit_burst = "8MB";
            max_global_streams_per_user = 5000;
            allow_structured_metadata = true;
            discover_service_name = [];
            volume_enabled = true;
          };
        };
      };
      nginx = {
        enable = true;
        virtualHosts.monitoring-logs = {
          listen = [
            {
              addr = own.ipv4;
              inherit (settings) port;
            }
          ];
          locations = {
            "= ${push}".extraConfig = ''
              limit_except POST {
                deny all;
              }
              client_max_body_size 16m;
              proxy_pass http://127.0.0.1:${toString loki};
            '';
            "/".return = "403";
          };
        };
      };
    };
    systemd.services = {
      loki = {
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig = {
          RestartSec = 5;
          # never at the cost of Prometheus
          MemoryMax = "1G";
        };
      };
      # a load makes the table anew, with an empty set
      nftables.serviceConfig = {
        ExecStartPost = lib.mkAfter ["-${findTargets}"];
        ExecReload = lib.mkAfter ["${findTargets}"];
      };
    };
    networking = {
      nftables = {
        enable = true;
        tables.${table} = {
          family = "inet";
          content = ''
            set senders4 { type ipv4_addr; flags dynamic; }
            set senders6 { type ipv6_addr; flags dynamic; }
            chain prerouting {
              type nat hook prerouting priority dstnat; policy accept;
              iifname "${tailnetLink}" fib daddr type local tcp dport ${toString settings.port} dnat ip to ${own.ipv4}
            }
            chain input {
              type filter hook input priority filter - 10; policy accept;
              iifname "lo" accept
              tcp dport ${toString settings.port} iifname "${tailnetLink}" ip saddr @senders4 accept
              tcp dport ${toString settings.port} counter drop
            }
          '';
        };
      };
      firewall.extraInputRules = ''
        iifname "${tailnetLink}" ip saddr ${tailnetRange} tcp dport ${toString settings.port} accept
      '';
    };
  };

  # `host`: where the front is, or null: found by tag, in `environment`
  sender = {
    pkgs,
    host,
    environment,
    readsPods,
  }: let
    state = "/var/lib/fluent-bit";
    output = job: labels: metadata: {
      name = "loki";
      match = job;
      host =
        if host == null
        then "\${LOGS_HOST}"
        else host;
      inherit (settings) port;
      labels = "job=${job}";
      label_keys = lib.concatMapStringsSep "," (name: "\$${name}") labels;
      structured_metadata = lib.concatMapStringsSep "," (name: "${name}=\$${name}") metadata;
      remove_keys = lib.concatStringsSep "," (labels ++ metadata);
      # the text alone is left: no JSON around it
      drop_single_key = "raw";
      # the server is away: kept on disk, the oldest go first
      retry_limit = "no_limits";
      "storage.total_limit_size" = "256M";
    };
    shape = job: {
      name = "lua";
      match = job;
      script = "${./logs.lua}";
      call = job;
    };
  in {
    services.fluent-bit = {
      enable = true;
      settings = {
        service = {
          flush = 2;
          log_level = "warn";
          http_server = "on";
          http_listen = "\${TAILNET_IPV4}";
          http_port = 2020;
          "storage.path" = "${state}/buffer";
        };
        pipeline = {
          inputs =
            [
              {
                name = "systemd";
                tag = "journal";
                db = "${state}/journal.db";
                # the first start sends no old journal; every later one goes
                # on where the last stopped
                read_from_tail = "on";
                "storage.type" = "filesystem";
              }
            ]
            ++ lib.optional readsPods {
              name = "tail";
              tag = "pods";
              path = "/var/log/pods/*/*/*.log";
              path_key = "file";
              db = "${state}/pods.db";
              "multiline.parser" = "cri";
              read_from_head = "on";
              skip_long_lines = "on";
              refresh_interval = 5;
              "storage.type" = "filesystem";
            };
          filters = map shape (["journal"] ++ lib.optional readsPods "pods");
          outputs =
            [(output "journal" ["machine" "unit"] ["level" "program"])]
            ++ lib.optional readsPods (output "pods" ["machine" "namespace" "container"] ["pod"]);
        };
      };
    };
    systemd.services.fluent-bit = {
      after = ["tailnet-peers.service"];
      path = [pkgs.coreutils];
      # until the machine has its address and the server's
      startLimitIntervalSec = 0;
      serviceConfig = {
        EnvironmentFile = [environment] ++ lib.optional (host == null) "${environment}.logs";
        RestartSec = 5;
        StateDirectory = "fluent-bit";
        MemoryMax = "256M";
        # root's files under /var/log/pods, and none of the secrets
        AmbientCapabilities = lib.optional readsPods "CAP_DAC_READ_SEARCH";
        CapabilityBoundingSet =
          if readsPods
          then ["CAP_DAC_READ_SEARCH"]
          else [""];
        InaccessiblePaths = map (path: "-${path}") ["/run/secrets" "/run/secrets.d" "/etc/secrets" "/var/lib/sops-nix" "/etc/rancher" "/var/lib/rancher" "/etc/ssh" "/var/lib/tailscale"];
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
      };
    };
  };
}
