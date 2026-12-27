# What Traefik reads (specs/ingress.md §6.1, §7): the static
# configuration and the files of the file provider. Pure functions of one
# instance on one machine; default.nix does the systemd and nftables
# side.
#
# No port here is public: Traefik listens on ports of the instance's own
# and nftables redirects the public address and port to them (§5.2).
{lib}: let
  inherit (import ../../lib/ingress-identity.nix) hostPriority;
  isV6 = lib.hasInfix ":";
  hostPort = address: port:
    if isV6 address
    then "[${address}]:${toString port}"
    else "${address}:${toString port}";
  # `*.example.com` as the pattern of one label
  wildcardPattern = name: "^[^.]+\\.${lib.escapeRegex (lib.removePrefix "*." name)}$";
  isWildcard = lib.hasPrefix "*.";
  hostRule = name:
    if isWildcard name
    then "HostRegexp(`${wildcardPattern name}`)"
    else "Host(`${name}`)";
  sniRule = name:
    if isWildcard name
    then "HostSNIRegexp(`${wildcardPattern name}`)"
    else "HostSNI(`${name}`)";
  # Traefik ranks routers by the length of their rule, which knows
  # nothing of names: an exact name first, then the longest path. And a
  # site of the machine comes before every route of a cluster.
  priority = name: path:
    hostPriority
    + (
      if isWildcard name
      then 1000
      else 100000
    )
    + builtins.stringLength path;
  # The client is the packet's source, never a header, but behind a
  # trusted proxy: there it is the address the proxy appended, the last.
  clientOf = proxied: lib.optionalAttrs proxied {depth = 1;};
  # One IPv6 client has a whole /64.
  perClient = proxied: {sourceCriterion.ipStrategy = {ipv6Subnet = 64;} // clientOf proxied;};
in {
  # The instance's own ports.
  ports = {
    base,
    extra ? [],
  }:
    {
      web = base;
      websecure = base + 443;
      ping = base + 90;
      metrics = base + 91;
      api = base + 92;
    }
    // lib.listToAttrs (lib.imap0 (i: name: lib.nameValuePair name (base + 500 + i)) (lib.sort builtins.lessThan extra));

  static = {
    ownPorts,
    entryPoints,
    timeouts,
    # null, or whether machines elsewhere scrape
    metrics,
    acme,
    dashboard,
    http3,
    stateDir,
    logDir,
    configDir,
    # the providers of a cluster, by their names in Traefik
    kubernetes ? {},
    # middlewares of the public entry point, ahead of every router's own
    first ? [],
    # whose forwarded headers are believed
    proxies ? [],
    # the module of CrowdSec's plugin; null: not loaded
    plugin ? null,
    # another instance here hands connections over, by loopback, and says
    # whose they are (D215)
    handedOver ? false,
    # another machine asks for its health (D219)
    askedFromElsewhere ? false,
    # port 80 redirects by the router of `challengeOpen` (D229)
    httpChallenge ? false,
  }: let
    believed = lib.optionalAttrs (proxies != []) {forwardedHeaders.trustedIPs = proxies;};
    # To many backends `X_Forwarded_For` and `X-Forwarded-For` are one
    # variable, and Traefik only guards the second.
    aliasHeadersStrategy = "delete";
    transport.respondingTimeouts = {
      readTimeout = "${toString timeouts.read}s";
      writeTimeout = "${toString timeouts.write}s";
      idleTimeout = "${toString timeouts.idle}s";
    };
  in
    {
      entryPoints =
        {
          web =
            {
              inherit transport;
              address = ":${toString ownPorts.web}";
              http =
                {inherit aliasHeadersStrategy;}
                // lib.optionalAttrs (!httpChallenge) {
                  redirections.entryPoint = {
                    # the public port, not the instance's own
                    to = ":443";
                    scheme = "https";
                    permanent = true;
                  };
                };
            }
            // believed;
          websecure =
            {
              address = ":${toString ownPorts.websecure}";
              inherit transport;
              asDefault = true;
              http =
                {
                  inherit aliasHeadersStrategy;
                  # A router without `tls` would be served in plain text on
                  # port 443, past `clientAuth` too.
                  tls = {};
                }
                // lib.optionalAttrs (first != []) {middlewares = map (m: "${m}@file") first;};
            }
            // believed
            # from anybody else the PROXY header is read and not believed
            // lib.optionalAttrs handedOver {proxyProtocol.trustedIPs = ["127.0.0.1/32"];}
            // lib.optionalAttrs http3 {http3.advertisedPort = 443;};
          ping.address = "${lib.optionalString (!askedFromElsewhere) "127.0.0.1"}:${toString ownPorts.ping}";
        }
        // lib.optionalAttrs (metrics != null) {
          metrics.address = "${lib.optionalString (!metrics.elsewhere) "127.0.0.1"}:${toString ownPorts.metrics}";
        }
        // lib.mapAttrs (name: point:
          {
            address = ":${toString ownPorts.${name}}/${point.protocol}";
          }
          // lib.optionalAttrs (point.protocol == "udp") {udp.timeout = "${toString point.idle}s";})
        entryPoints;
      # No call home.
      global = {
        checkNewVersion = false;
        sendAnonymousUsage = false;
      };
      ping.entryPoint = "ping";
      # Not watched: a deploy changes the links and sends SIGHUP.
      providers =
        {
          file = {
            directory = configDir;
            watch = false;
          };
        }
        // kubernetes;
      accessLog = {
        filePath = "${logDir}/access.log";
        format = "json";
      };
      log.level = "INFO";
    }
    // lib.optionalAttrs (plugin != null) {
      experimental.localPlugins.crowdsec.moduleName = plugin;
    }
    // lib.optionalAttrs (metrics != null) {
      metrics.prometheus = {
        entryPoint = "metrics";
        addEntryPointsLabels = true;
        addServicesLabels = true;
        addRoutersLabels = false;
      };
    }
    # No `insecure` port: only the router of `dashboard` reaches it.
    // lib.optionalAttrs dashboard {
      api = {
        dashboard = true;
        debug = false;
        insecure = false;
      };
    }
    // lib.optionalAttrs (acme != null) {
      certificatesResolvers.acme.acme =
        {
          inherit (acme) email;
          caServer = acme.server;
          storage = "${stateDir}/acme.json";
        }
        // (
          if acme.challenge == "dns"
          then {dnsChallenge.provider = acme.dnsProvider;}
          else {tlsChallenge = {};}
        );
    };

  # One backend: an endpoint and the addresses its servers are dialled at.
  # `tlsOf hostname` is the router's `tls`.
  backend = {
    name,
    endpoint,
    servers,
    tlsOf,
    # middlewares of every site, first
    always ? [],
  }: let
    id = "backend-${name}";
    service.loadBalancer.servers = map (s: {address = hostPort s.address s.port;}) servers;
    # Every change of the configuration, also each try for a certificate
    # over port 443, starts the checks over with all servers up. The
    # first check comes after one interval.
    checked = {
      interval = "2s";
      timeout = "3s";
    };
    # A TCP router with its service.
    tcp = routers: let
      proxied = endpoint.proxyProtocol != null;
    in {
      tcp =
        {
          inherit routers;
          services.${id}.loadBalancer =
            service.loadBalancer
            // lib.optionalAttrs proxied {serversTransport = id;}
            # With a choice, a dead server gets no connection. The check
            # connects and says nothing. Alone, a check gains nothing.
            // lib.optionalAttrs (builtins.length servers > 1) {healthCheck = checked;};
        }
        // lib.optionalAttrs proxied {serversTransports.${id}.proxyProtocol.version = endpoint.proxyProtocol;};
    };
    http = {
      routers = lib.listToAttrs (lib.imap0 (i: hostname:
          lib.nameValuePair "${id}-${toString i}" ({
              rule = hostRule hostname + lib.optionalString (endpoint.path != "/") " && PathPrefix(`${endpoint.path}`)";
              priority = priority hostname endpoint.path;
              entryPoints = ["websecure"];
              service = id;
              tls = tlsOf hostname;
            }
            // lib.optionalAttrs (always ++ endpoint.middlewares != []) {
              middlewares = map (m: "${m}@file") (always ++ endpoint.middlewares);
            }))
        endpoint.hostnames);
      services.${id}.loadBalancer =
        {servers = map (s: {url = "${endpoint.protocol}://${hostPort s.address s.port}";}) servers;}
        // lib.optionalAttrs (endpoint.healthPath != null) {
          healthCheck = {
            path = endpoint.healthPath;
            inherit (checked) interval timeout;
          };
        }
        # The backend's certificate is checked, for the site's name.
        // lib.optionalAttrs (endpoint.protocol == "https") {serversTransport = id;};
    };
  in
    if endpoint.protocol == "udp"
    then {
      udp = {
        routers.${id} = {
          entryPoints = [endpoint.entryPoint];
          service = id;
        };
        services.${id} = service;
      };
    }
    else if endpoint.protocol == "tcp"
    then
      tcp {
        ${id} = {
          entryPoints = [endpoint.entryPoint];
          rule = "HostSNI(`*`)";
          service = id;
        };
      }
    else if endpoint.tls == "passthrough"
    then
      tcp (lib.listToAttrs (lib.imap0 (i: hostname:
          lib.nameValuePair "${id}-${toString i}" {
            entryPoints = ["websecure"];
            rule = sniRule hostname;
            # by its length alone a pattern would win over an exact name
            priority = priority hostname "/";
            service = id;
            tls.passthrough = true;
          })
        endpoint.hostnames))
    else {
      http =
        http
        // lib.optionalAttrs (endpoint.protocol == "https") {
          serversTransports.${id}.serverName = builtins.head endpoint.hostnames;
        };
    };

  # Port 80 where the cluster's certificates may be ordered over HTTP: a
  # new name has none yet, so the issuer cannot follow a redirect to
  # HTTPS (D229). One path is left to the cluster's routes. The rule is
  # the instance's and outranks every route of the cluster, so no route
  # serves anything else in plain text.
  challengeOpen.http = {
    routers.instance-https = {
      rule = "!PathPrefix(`/.well-known/acme-challenge/`)";
      priority = 2 * hostPriority;
      entryPoints = ["web"];
      middlewares = ["instance-https@file"];
      service = "noop@internal";
    };
    middlewares.instance-https.redirectScheme = {
      scheme = "https";
      # the public port, not the instance's own
      port = "443";
      permanent = true;
    };
  };

  # The dashboard: the sources, then a limit (each password costs a
  # bcrypt), then the login.
  dashboard = {
    hostname,
    login,
    sources,
    tls,
    always ? [],
    proxied ? false,
  }: {
    http = {
      routers.dashboard = {
        rule = hostRule hostname;
        priority = priority hostname "/";
        entryPoints = ["websecure"];
        service = "api@internal";
        inherit tls;
        middlewares = map (m: "${m}@file") always ++ lib.optional (sources != []) "dashboard-sources@file" ++ ["dashboard-limit@file" "${login}@file"];
      };
      middlewares =
        {
          dashboard-limit.rateLimit =
            perClient proxied
            // {
              average = 10;
              burst = 50;
            };
        }
        // lib.optionalAttrs (sources != []) {
          dashboard-sources.ipAllowList =
            {sourceRange = sources;}
            // lib.optionalAttrs proxied {ipStrategy = clientOf true;};
        };
    };
  };

  # `limits.rate`: one bucket per client, over every site of the instance.
  rateLimit = proxied: rate: perClient proxied // {inherit (rate) average burst period;};

  # A CDN passes on what its client wrote in the forwarded headers it does
  # not set itself, and Traefik believes the CDN. An empty value removes
  # the header; a backend then has `Host`, and the client in
  # `X-Forwarded-For`.
  forwardedOnly.headers.customRequestHeaders = lib.genAttrs [
    "X-Forwarded-Host"
    "X-Forwarded-Method"
    "X-Forwarded-Port"
    "X-Forwarded-Prefix"
    "X-Forwarded-Scheme"
    "X-Forwarded-Tls-Client-Cert"
    "X-Forwarded-Tls-Client-Cert-Info"
    "X-Forwarded-Uri"
    "X-Real-Ip"
    "X-Scheme"
  ] (_: "");

  # CrowdSec's bans in Traefik, from the Local API's stream of decisions.
  bans = {
    host,
    keyFile,
    proxies,
  }: {
    plugin.crowdsec = {
      enabled = true;
      logLevel = "INFO";
      crowdsecMode = "stream";
      crowdsecLapiScheme = "http";
      crowdsecLapiHost = hostPort (toString host) 17990;
      crowdsecLapiKeyFile = keyFile;
      updateIntervalSeconds = 5;
      # The Local API away: keep the bans, and serve everybody else.
      updateMaxFailure = -1;
      # The first list comes before the first request, or this many
      # seconds of waiting for it.
      streamStartupBlock = true;
      httpTimeoutSeconds = 3;
      metricsUpdateIntervalSeconds = 0;
      # none: a plugin with an empty list believes everybody
      forwardedHeadersTrustedIps =
        if proxies == []
        then ["127.0.0.1/32"]
        else proxies;
    };
  };

  # Certificates from files, and the rule for every TLS name: a name the
  # instance does not serve gets no certificate and no answer. With a
  # client CA (PEM text) also a client without a certificate of it.
  tls = clientCa: certificates: {
    tls =
      {
        options.default =
          {
            minVersion = "VersionTLS12";
            sniStrict = true;
          }
          // lib.optionalAttrs (clientCa != null) {
            clientAuth = {
              # the text itself, so no file can be missing
              caFiles = [clientCa];
              clientAuthType = "RequireAndVerifyClientCert";
            };
          };
      }
      // lib.optionalAttrs (certificates != []) {inherit certificates;};
  };
}
