# ingress-cluster-logs: a scan of a proxy in a cluster is a ban on the
# cluster's server, which runs no CrowdSec engine (specs/ingress.md §9.1;
# D249, D253).
#
#   provider   a cloud: a public and a private network, the internet
#   alpha      a k3s server: Envoy in a pod, the role `bouncer`
#   watch      no node: the role `reader`, and the Local API
#   client     the internet, at several addresses
#
# Envoy writes the JSON log Envoy Gateway writes by default. It is on the
# host network: how a client's address reaches a pod is `edge`'s matter
# (`k3s-native-edge-local-first`), what is shown here is the way from the
# log to the firewall.
{lib, ...}: let
  cloud = import ./cloud.nix {
    inherit lib;
    nodes.alpha = 11;
    entries.watch = 21;
  };
  inherit (cloud) public4 public6 client4 client6 names;
  from = {
    scanner = "192.0.2.51";
    forger = "192.0.2.52";
    named = "192.0.2.53";
    never = "192.0.2.54";
    rolled = "192.0.2.55";
    outage = "192.0.2.56";
    again = "192.0.2.57";
  };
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
  name = "ingress-cluster-logs";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      meta.domain = "test.clan";
      machines = lib.genAttrs (names ++ ["client" "provider"]) (_: {});
      instances = {
        inherit (cloud.instances) net cloud;
        prod = {
          module.name = "k3s";
          module.input = "self";
          roles.server = {
            settings = {
              network.site = "cloud";
              cilium.id = 1;
            };
            machines.alpha.settings.clusterInit = true;
          };
        };
        guard = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            reader.machines.watch.settings = {
              cluster = "prod";
              proxies.web = {
                namespace = "gateway";
                selector = "component=proxy";
              };
              never = [from.never];
            };
            bouncer.machines.alpha.settings.localApi = "watch";
          };
        };
      };
    };
  };

  nodes = {
    alpha = {pkgs, ...}: {
      services = {
        k3s.images = [(image pkgs)];
        openssh.enable = true;
      };
      networking.firewall.allowedTCPPorts = [port];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl];
        etc."workload.json".text = workload;
      };
    };
    watch = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      environment.systemPackages = [pkgs.curl];
    };
    inherit (cloud) provider client;
  };

  testScript = ''
    import time

    PUBLIC, PUBLIC6 = "${public4.alpha}", "${public6.alpha}"
    C4, C6 = "${client4}", "${client6}"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "${lib.toUpper name} = \"${value}\"") from)}
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"
    PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]


    def at(source):
        return f"[{PUBLIC6}]" if ":" in source else PUBLIC


    def status(source):
        """The HTTP status one client gets, or 000."""
        return client.execute(f"curl -s --max-time 4 --interface {source} -o /dev/null -w '%{{http_code}}' http://{at(source)}:${toString port}/")[1].strip()


    def scan(source, args=""):
        urls = " ".join(f"-o /dev/null http://{at(source)}:${toString port}/{p}" for p in PATHS)
        client.execute(f"curl -s --max-time 20 --interface {source} {args} {urls}")


    def banned(address):
        family = "6" if ":" in address else "4"
        return alpha.execute(f"nft get element inet ingress-bans banned{family} '{{ {address} }}'")[0] == 0


    def wait_ban(address, timeout=45):
        """Seconds until a ban is in the server's firewall; None: never."""
        start = time.monotonic()
        while time.monotonic() - start < timeout:
            if banned(address):
                return round(time.monotonic() - start, 1)
            time.sleep(1)
        return None


    def api(path):
        """What the reader's own token gets from the cluster's API."""
        return watch.execute(
            "curl -sk --max-time 5 -o /dev/null -w '%{http_code}'"
            + ' -H "Authorization: Bearer $(cat /run/credentials/ingress-crowdsec.service/logs-guard-token)"'
            + f" 'https://127.0.0.1:17992{path}'"
        )[1].strip()


    start_all()
    for machine in [provider, client]:
        machine.wait_for_unit("stand-in-net.service")
    for address in [SCANNER, FORGER, NAMED, NEVER, ROLLED, OUTAGE, AGAIN]:
        client.succeed(f"ip addr add {address}/24 dev eth1")

    with subtest("the reader starts before its cluster"):
        watch.wait_for_unit("ingress-crowdsec.service")
        fact("IY01 the engine runs while no API server answers", watch.execute("systemctl is-active ingress-crowdsec.service")[0] == 0, "")

    alpha.wait_until_succeeds(f"{KUBECTL} get node alpha | grep ' Ready'", timeout=600)
    alpha.wait_until_succeeds(f"{KUBECTL} get rolebinding -n gateway clan-logs-guard", timeout=300)
    # the cluster's default (`baseline`) refuses a pod on the host network
    alpha.succeed(f"{KUBECTL} label namespace gateway pod-security.kubernetes.io/enforce=privileged")
    alpha.succeed(f"{KUBECTL} apply -f /etc/workload.json")
    if alpha.execute(f"{KUBECTL} rollout status -n gateway deployment/envoy --timeout=180s")[0] != 0:
        print(alpha.execute(f"{KUBECTL} logs -n gateway deployment/envoy -c envoy --tail=20 2>&1; {KUBECTL} describe pod -n gateway | tail -30; ss -ltnp")[1])
        raise Exception("Envoy did not start")
    alpha.wait_for_unit("ingress-bouncer.service")
    client.wait_until_succeeds(f"curl -sf --max-time 4 http://{PUBLIC}:${toString port}/", timeout=60)
    # its own firewall's, and the server's
    watch.wait_until_succeeds("test $(ingress-cscli bouncers list -o json | grep -c '\"last_pull\": \"2') = 2", timeout=60)
    watch.wait_until_succeeds("curl -s http://127.0.0.1:17991/metrics | grep -q 'envoy'", timeout=90)

    with subtest("a scan in the cluster's proxy is a ban on its server"):
        seen = {s: status(s) for s in [C4, SCANNER, C6]}
        control("IY02 before it, everybody is served", set(seen.values()) == {"200"}, str(seen))
        scan(SCANNER)
        took = wait_ban(SCANNER)
        fact("IY03 the server drops the scanner, with no engine of its own", took is not None and alpha.execute("systemctl cat ingress-crowdsec.service")[0] != 0, f"after {took} s")
        verdict("IY04 the scanner is refused", status(SCANNER) == "000", "")
        control("IY04 nobody else is", status(C4) == "200", "")
        scan(C6)
        took = wait_ban("2001:db8:c::")
        fact("IY05 an IPv6 client is banned as its /64", took is not None and status(C6) == "000", f"after {took} s")

    with subtest("nobody can have another banned"):
        forged = '{"downstream_remote_address":"' + NAMED + ':1","method":"GET"}'
        scan(FORGER, f"-H 'X-Forwarded-For: {NAMED}' -A '{forged}'")
        took = wait_ban(FORGER)
        verdict("IY06 a scan in another client's name bans nobody else", not banned(NAMED) and status(NAMED) == "200", "the named one is served")
        control("IY06 it bans the one who sent it", took is not None, f"after {took} s")
        scan(NEVER)
        time.sleep(15)
        fact("IY07 an address of `never` is not banned", not banned(NEVER) and status(NEVER) == "200", "served after a scan")

    with subtest("what a thief of the token gets"):
        pods = api("/api/v1/namespaces/gateway/pods")
        fact("IY08 the token reads the proxy's pods", pods == "200", pods)
        no = {p: api(p) for p in ["/api/v1/namespaces/gateway/secrets", "/api/v1/namespaces/gateway/configmaps", "/api/v1/namespaces/kube-system/pods", "/api/v1/pods", "/api/v1/nodes"]}
        verdict("IY09 and nothing else", set(no.values()) == {"403"}, str(no))
        control("IY09 the same request with a right is answered", pods == "200", pods)
        asked = "curl -sk --max-time 4 -o /dev/null https://{}:6443/"
        outside = client.execute(asked.format(PUBLIC))[0]
        verdict("IY10 the API's port stays closed to the internet", outside != 0, f"curl exit {outside}")
        inside = watch.execute(asked.format("${cloud.private4.alpha}"))[0]
        control("IY10 it is open to the reader", inside == 0, f"curl exit {inside}")
        logins = watch.succeed("ingress-cscli machines list -o json")
        verdict("IY11 the server has no login at the Local API: it can ban nobody", "alpha" not in logins, "")
        control("IY11 the list shows who has one", "watch" in logins, "")

    with subtest("a new pod"):
        alpha.succeed(f"{KUBECTL} rollout restart -n gateway deployment/envoy && {KUBECTL} rollout status -n gateway deployment/envoy --timeout=120s")
        client.wait_until_succeeds(f"curl -sf --max-time 4 http://{PUBLIC}:${toString port}/", timeout=60)
        time.sleep(5)
        scan(ROLLED)
        took = wait_ban(ROLLED)
        fact("IY12 the log of a new pod is read with no deploy", took is not None, f"after {took} s")

    with subtest("the API server is away"):
        alpha.succeed("systemctl stop k3s.service")
        time.sleep(20)
        verdict("IY13 the bans hold", status(SCANNER) == "000", "")
        control("IY13 everybody else is served", status(C4) == "200", "")
        alpha.succeed("systemctl start k3s.service")
        alpha.wait_until_succeeds(f"{KUBECTL} get --raw=/readyz", timeout=180)
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n gateway deployment/envoy --timeout=10s", timeout=120)
        tries, took = 0, None
        while took is None and tries < 6:
            tries += 1
            scan(OUTAGE)
            took = wait_ban(OUTAGE, timeout=15)
        fact("IY14 it is read again by itself", took is not None, f"at scan {tries}, after {took} s")

    with subtest("the Local API is away"):
        watch.succeed("systemctl stop ingress-crowdsec.service")
        time.sleep(10)
        verdict("IY15 the bans hold while the reader is away", status(SCANNER) == "000", "")
        control("IY15 everybody else is served", status(C4) == "200", "")
        watch.succeed("systemctl start ingress-crowdsec.service")
        time.sleep(10)
        scan(AGAIN)
        took = wait_ban(AGAIN, timeout=60)
        fact("IY16 when it is back, a scan is a ban again", took is not None and status(SCANNER) == "000", f"after {took} s")
        size = {m.name: m.succeed("ps -o rss= -C " + p + " | sort -n | tail -1").strip() for m, p in [(watch, "crowdsec"), (alpha, "cs-firewall-bou")]}
        print(f"FINDING memory in KiB: {size}")

    hostile_finish()
    print("INGRESS_CLUSTER_LOGS_OK")
  '';
}
