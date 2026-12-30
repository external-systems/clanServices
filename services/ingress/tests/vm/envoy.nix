# Envoy in a pod on the host network, with the access log Envoy Gateway
# writes by default, and a container beside it that writes other lines.
let
  # of the host: a pod there shares its ports
  port = 18088;

  envoyConfig = builtins.toJSON {
    static_resources.listeners = [
      {
        name = "web";
        address.socket_address = {
          address = "::";
          port_value = port;
          ipv4_compat = true;
        };
        filter_chains = [
          {
            filters = [
              {
                name = "envoy.filters.network.http_connection_manager";
                typed_config = {
                  "@type" = "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
                  stat_prefix = "web";
                  use_remote_address = true;
                  access_log = [
                    {
                      name = "envoy.access_loggers.file";
                      typed_config = {
                        "@type" = "type.googleapis.com/envoy.extensions.access_loggers.file.v3.FileAccessLog";
                        path = "/dev/stdout";
                        # Envoy Gateway's own (v1.9, `internal/xds/translator/accesslog.go`)
                        log_format.json_format = {
                          start_time = "%START_TIME%";
                          method = "%REQ(:METHOD)%";
                          x-envoy-origin-path = "%REQ(X-ENVOY-ORIGINAL-PATH?:PATH)%";
                          protocol = "%PROTOCOL%";
                          response_code = "%RESPONSE_CODE%";
                          response_flags = "%RESPONSE_FLAGS%";
                          duration = "%DURATION%";
                          x-forwarded-for = "%REQ(X-FORWARDED-FOR)%";
                          user-agent = "%REQ(USER-AGENT)%";
                          ":authority" = "%REQ(:AUTHORITY)%";
                          downstream_local_address = "%DOWNSTREAM_LOCAL_ADDRESS%";
                          downstream_remote_address = "%DOWNSTREAM_REMOTE_ADDRESS%";
                        };
                      };
                    }
                  ];
                  http_filters = [
                    {
                      name = "envoy.filters.http.router";
                      typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router";
                    }
                  ];
                  route_config = {
                    name = "web";
                    virtual_hosts = [
                      {
                        name = "web";
                        domains = ["*"];
                        routes = [
                          {
                            match.path = "/";
                            direct_response.status = 200;
                          }
                          {
                            match.prefix = "/";
                            direct_response.status = 404;
                          }
                        ];
                      }
                    ];
                  };
                };
              }
            ];
          }
        ];
      }
    ];
  };

  image = pkgs:
    pkgs.dockerTools.buildImage {
      name = "envoy";
      tag = "test";
      copyToRoot = [pkgs.envoy-bin pkgs.busybox pkgs.dockerTools.fakeNss];
      extraCommands = "mkdir -m 1777 tmp";
    };
  workload = builtins.toJSON {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = {
      name = "envoy";
      namespace = "gateway";
    };
    spec = {
      selector.matchLabels.app = "envoy";
      # one port of the host: the old pod goes first
      strategy.type = "Recreate";
      template = {
        metadata.labels = {
          app = "envoy";
          component = "proxy";
        };
        spec = {
          hostNetwork = true;
          terminationGracePeriodSeconds = 1;
          tolerations = [{operator = "Exists";}];
          containers = [
            {
              name = "envoy";
              image = "envoy:test";
              imagePullPolicy = "Never";
              # Cilium's Envoy is on the host network too: two would fight
              # for one hot restart socket
              command = ["/bin/envoy" "--disable-hot-restart" "--config-yaml" envoyConfig "--concurrency" "1" "--log-level" "warning"];
              readinessProbe = {
                periodSeconds = 1;
                tcpSocket.port = port;
              };
            }
            # beside a proxy other containers write too: lines that are no
            # request, one of them JSON
            {
              name = "manager";
              image = "envoy:test";
              imagePullPolicy = "Never";
              command = ["/bin/sh" "-c" ''while true; do echo 'plain text'; echo '{"level":"info","msg":"ready"}'; sleep 1; done''];
            }
          ];
        };
      };
    };
  };
in {
  inherit port workload;
  # what every node that runs it needs
  node = {pkgs, ...}: {
    services.k3s.images = [(image pkgs)];
    networking.firewall.allowedTCPPorts = [port];
    environment.etc."workload.json".text = workload;
  };
}
