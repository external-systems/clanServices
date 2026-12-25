# ingress-entry: one instance in front of a cluster and of a host
# service (specs/ingress.md §15 step 8; D186, D192, D193, D208, D210).
#
#   provider     a cloud: a public and a private network, a route per
#                node to its pod block, and the internet behind it. The
#                internet and the private network do not meet
#   alpha, beta  a k3s server and an agent on a site of kind `hcloud`
#   gate         the entry machine: a `host` of the site, no node
#   client       somewhere on the internet
#
# The gate starts first: it serves its host site with no cluster there.
{lib, ...}: let
  number = {
    alpha = 11;
    beta = 12;
    gate = 21;
  };
  names = builtins.attrNames number;
  nodeNames = ["alpha" "beta"];
  private4 = lib.mapAttrs (_: n: "10.0.0.${toString n}") number;
  public4 = lib.mapAttrs (_: n: "198.51.100.${toString n}") number;
  public6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::1") number;
  linkLocal = lib.mapAttrs (_: n: "fe80::${toString n}") number;
  # cilium.id 1, and block N for the node whose host part is N (D170)
  podBlock4 = lib.genAttrs nodeNames (name: "10.1.${toString number.${name}}.0/24");
  privateGateway = "10.0.0.1";
  publicGateway4 = "198.51.100.1";
  publicGateway6 = "fe80::1";
  client4 = "192.0.2.10";
  client6 = "2001:db8:c::10";
  mtu = 1450;

  certs = pkgs:
    pkgs.runCommand "ingress-entry-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      make() {
        openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
          -out $out/$1.crt -keyout $out/$1.key -subj "/CN=$1" -addext "subjectAltName=DNS:$2"
      }
      make host host.site.test
      make dash dash.site.test
      make wild '*.k8s.test'
      make free '*.free.test'
      make pasted '*.pasted.test'
      make own own.pass.test
      cat $out/*.crt > $out/all.pem
      # nobody trusts this one: a stranger's, for a host site's name.
      # Traefik takes the last in the order of all names, the CN first
      make zz z.free.test,DNS:host.site.test
    '';

  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami];
      config.Entrypoint = ["/bin/whoami"];
    };
  deployment = namespace: name: replicas: args: extra: {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = {inherit name namespace;};
    spec = {
      inherit replicas;
      selector.matchLabels.app = name;
      template = {
        metadata.labels.app = name;
        spec =
          {
            terminationGracePeriodSeconds = 1;
            tolerations = [{operator = "Exists";}];
            topologySpreadConstraints = [
              {
                maxSkew = 1;
                topologyKey = "kubernetes.io/hostname";
                whenUnsatisfiable = "DoNotSchedule";
                labelSelector.matchLabels.app = name;
                nodeTaintsPolicy = "Ignore";
              }
            ];
            containers = [
              ({
                  name = "whoami";
                  image = "whoami:test";
                  imagePullPolicy = "Never";
                  args = ["--port" "8080"] ++ args;
                }
                // lib.optionalAttrs (extra ? volumes) {
                  volumeMounts = [
                    {
                      name = "tls";
                      mountPath = "/tls";
                    }
                  ];
                })
            ];
          }
          // extra;
      };
    };
  };
  service = namespace: name: {
    apiVersion = "v1";
    kind = "Service";
    metadata = {inherit name namespace;};
    spec = {
      selector.app = name;
      ipFamilyPolicy = "RequireDualStack";
      ports = [{port = 8080;}];
    };
  };
  route = namespace: name: kind: sectionName: hostname: backend: {
    apiVersion = "gateway.networking.k8s.io/v1";
    inherit kind;
    metadata = {inherit name namespace;};
    spec = {
      parentRefs = [
        {
          name = "ingress-front";
          namespace = "web";
          inherit sectionName;
        }
      ];
      hostnames = [hostname];
      rules = [
        {
          backendRefs = [
            {
              name = backend;
              port = 8080;
            }
          ];
        }
      ];
    };
  };
  # A route in the instance's own namespace to a service of another
  # provider of Traefik's.
  foreign = name: service: let
    base = route "web" name "HTTPRoute" "wild" "${name}.k8s.test" service;
  in
    base
    // {
      spec =
        base.spec
        // {
          rules = [
            {
              backendRefs = [
                {
                  group = "traefik.io";
                  kind = "TraefikService";
                  name = service;
                }
              ];
            }
          ];
        };
    };
  traefikObject = kind: name: spec: {
    apiVersion = "traefik.io/v1alpha1";
    inherit kind;
    metadata = {
      inherit name;
      namespace = "web";
    };
    spec =
      lib.optionalAttrs (lib.hasPrefix "IngressRoute" kind) {ingressClassName = "ingress-front";}
      // spec;
  };
  toApp = [
    {
      name = "app";
      port = 8080;
    }
  ];
  ingressRoute = name: match: route: extra:
    traefikObject "IngressRoute" name ({
        entryPoints = ["websecure"];
        routes = [
          ({
              kind = "Rule";
              inherit match;
              services = toApp;
            }
            // route)
        ];
        tls.secretName = "wild-tls";
      }
      // extra);
  ingressRouteTcp = name: match: spec:
    traefikObject "IngressRouteTCP" name ({
        routes = [
          {
            inherit match;
            services = toApp;
          }
        ];
      }
      // spec);
  ingress = name: host: annotations: {
    apiVersion = "networking.k8s.io/v1";
    kind = "Ingress";
    metadata = {
      inherit name;
      namespace = "web";
      annotations = {"traefik.ingress.kubernetes.io/router.tls" = "true";} // annotations;
    };
    spec = {
      ingressClassName = "ingress-front";
      tls = [{secretName = "wild-tls";}];
      rules = [
        {
          inherit host;
          http.paths = [
            {
              path = "/";
              pathType = "Prefix";
              backend.service = {
                name = "app";
                port.number = 8080;
              };
            }
          ];
        }
      ];
    };
  };
  api = [
    {
      kind = "TraefikService";
      name = "api@internal";
    }
  ];
  passthrough.tls.passthrough = true;
  # A catch-all at the highest priority a cluster may ask for. Its own
  # name is under no listener: the Gateway's wildcard keeps its names
  # from a pattern (D206).
  greedy = ingressRoute "greedy" "HostRegexp(`.+`)" {priority = 999999999;} {tls.secretName = "free-tls";};

  # What the admission rules refuse, and beside each kind an object they
  # take: dry runs, by the cluster's admin.
  asked = {
    refused = {
      "a route at the host sites' priority" = ingressRoute "x" "Host(`x.k8s.test`)" {priority = 1000000000;} {};
      "a route for a host site's name" = ingressRoute "x" "Host(`x.k8s.test`) || Host(`HOST.site.test`)" {} {};
      "a rule in double quotes" = ingressRoute "x" "Host(\"\\x68ost.site.test\")" {} {};
      "a route to Traefik's API" = ingressRoute "x" "Host(`x.k8s.test`)" {services = api;} {};
      "a route on the metrics port" = ingressRoute "x" "Host(`x.k8s.test`)" {} {entryPoints = ["metrics"];};
      "a certificate from the entry machine's account" = ingressRoute "x" "Host(`x.k8s.test`)" {} {tls.certResolver = "acme";};
      "a TCP route for a host site's name" = ingressRouteTcp "x" "HostSNI(`host.site.test`)" ({entryPoints = ["websecure"];} // passthrough);
      "a TCP route for everything on 443" = ingressRouteTcp "x" "HostSNI(`*`)" ({entryPoints = ["websecure"];} // passthrough);
      "a TCP route for everything, with no entry point" = ingressRouteTcp "x" "HostSNI(`*`)" passthrough;
      "a TCP route for two names on 443" = ingressRouteTcp "x" "HostSNI(`x.k8s.test`) || HostSNI(`host.site.test`)" passthrough;
      "a UDP route with no entry point" = traefikObject "IngressRouteUDP" "x" {routes = [{services = toApp;}];};
      "a TraefikService of Traefik's API" = traefikObject "TraefikService" "x" {weighted.services = api;};
      "a mirror of Traefik's API" = traefikObject "TraefikService" "x" {
        mirroring = {
          name = "app";
          port = 8080;
          mirrors = [((builtins.head api) // {percent = 100;})];
        };
      };
      "an error page from Traefik's API" = traefikObject "Middleware" "x" {
        errors = {
          status = ["404"];
          query = "/api/rawdata";
          service = builtins.head api;
        };
      };
      "the default TLS options" = traefikObject "TLSOption" "default" {minVersion = "VersionTLS10";};
      "the default certificates" = traefikObject "TLSStore" "default" {defaultCertificate.secretName = "wild-tls";};
      "an HTTPRoute for a host site's name" = route "web" "x" "HTTPRoute" "wild" "host.site.test" "app";
      "a TLSRoute for a host site's name" = route "web" "x" "TLSRoute" "own" "host.site.test" "app";
      "a second Gateway of the class" = {
        apiVersion = "gateway.networking.k8s.io/v1";
        kind = "Gateway";
        metadata = {
          name = "x";
          namespace = "web";
        };
        spec = {
          gatewayClassName = "ingress-front";
          listeners = [
            {
              name = "x";
              port = 18443;
              protocol = "TLS";
              tls.mode = "Passthrough";
            }
          ];
        };
      };
      "an Ingress for a host site's name" = ingress "x" "host.site.test" {};
      "an Ingress at the host sites' priority" = ingress "x" "x.k8s.test" {"traefik.ingress.kubernetes.io/router.priority" = "1000000000";};
    };
    taken = {
      "an IngressRoute" = ingressRoute "x" "Host(`x.k8s.test`) && PathPrefix(`/a`)" {priority = 999999999;} {};
      "a TCP route for one name on 443" = ingressRouteTcp "x" "HostSNI(`x.k8s.test`)" passthrough;
      "a TraefikService" = traefikObject "TraefikService" "x" {weighted.services = toApp;};
      "a Middleware" = traefikObject "Middleware" "x" {
        errors = {
          status = ["404"];
          query = "/";
          service = builtins.head toApp;
        };
      };
      "named TLS options" = traefikObject "TLSOption" "strict" {minVersion = "VersionTLS13";};
      "an HTTPRoute" = route "web" "x" "HTTPRoute" "wild" "x.k8s.test" "app";
      "an Ingress" = ingress "x" "x.k8s.test" {"traefik.ingress.kubernetes.io/router.priority" = "5";};
    };
  };
  list = items:
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      inherit items;
    };
  workload = list [
    (deployment "web" "app" 2 [] {})
    (service "web" "app")
    (route "web" "app" "HTTPRoute" "wild" "app.k8s.test" "app")
    (deployment "web" "own" 1 ["--cert" "/tls/tls.crt" "--key" "/tls/tls.key"] {
      volumes = [
        {
          name = "tls";
          secret.secretName = "own-tls";
        }
      ];
    })
    (service "web" "own")
    (route "web" "own" "TLSRoute" "own" "own.pass.test" "own")
    (route "web" "pasted" "HTTPRoute" "pasted" "app.pasted.test" "app")
    # Traefik's own objects and an Ingress, with a middleware of the
    # instance (Nix) and one of the app's
    (traefikObject "Middleware" "own-mark" {headers.customRequestHeaders.X-Own = "app";})
    (traefikObject "Middleware" "stamped" {chain.middlewares = [{name = "stamp@file";}];})
    (ingressRoute "crd" "Host(`crd.k8s.test`)" {middlewares = [{name = "stamp@file";} {name = "own-mark";}];} {})
    (ingressRouteTcp "raw" "HostSNI(`*`)" {entryPoints = ["raw"];})
    (ingress "ing" "ing.k8s.test" {})
    (let
      base = route "web" "chained" "HTTPRoute" "wild" "chained.k8s.test" "app";
      rule = builtins.head base.spec.rules;
    in
      lib.recursiveUpdate base {
        spec.rules = [
          (rule
            // {
              filters = [
                {
                  type = "ExtensionRef";
                  extensionRef = {
                    group = "traefik.io";
                    kind = "Middleware";
                    name = "stamped";
                  };
                }
              ];
            })
        ];
      })
    # what a route may not name: Traefik's own API, which the dashboard's
    # login guards, and a service of the entry machine's file
    (foreign "api" "api@internal")
    (foreign "borrowed" "backend-host@file")
    # a namespace the instance does not read
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata.name = "other";
    }
    (deployment "other" "app" 2 [] {})
    (service "other" "app")
    (route "other" "app" "HTTPRoute" "wild" "stolen.k8s.test" "app")
  ];

  standIn = pkgs: script: {
    networking.firewall.enable = false;
    systemd.services.stand-in-net = {
      description = "The addresses of a stand-in machine";
      inherit script;
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];
      path = [pkgs.iproute2 pkgs.nftables pkgs.procps];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
    };
  };
  noManagementRoute = ''
    echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
    ip -6 route flush dev eth0 || true
    ip route flush dev eth0 || true
  '';
in {
  name = "ingress-entry";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators = lib.mapAttrs' (hostname: file:
        lib.nameValuePair "ingress-front-certificate-${hostname}" {
          prompts = lib.mkForce {};
          script = lib.mkForce ''
            cp ${certs pkgs}/${file}.crt "$out/certificate"
            cp ${certs pkgs}/${file}.key "$out/key"
          '';
        }) {
        "host.site.test" = "host";
        "dash.site.test" = "dash";
      };
    };
    machines.alpha = {pkgs, ...}: {
      clan.core.vars.generators = {
        "ingress-front-certificate-wildcard.pasted.test" = {
          prompts = lib.mkForce {};
          script = lib.mkForce ''
            cp ${certs pkgs}/pasted.crt "$out/certificate"
            cp ${certs pkgs}/pasted.key "$out/key"
          '';
        };
        "ingress-front-cluster-dns" = {
          prompts = lib.mkForce {};
          script = lib.mkForce ''printf not-a-real-token > "$out/token"'';
        };
      };
    };
    inventory = {
      meta.domain = "test.clan";
      machines = lib.genAttrs (names ++ ["client" "provider"]) (_: {});
      instances = {
        net = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs names (name: {
            settings.links = {
              public = {
                interface = "eth1";
                static = {
                  ipv4 = ["${public4.${name}}/32"];
                  ipv6 = ["${public6.${name}}/64" "${linkLocal.${name}}/64"];
                };
                gateway = {
                  ipv4 = publicGateway4;
                  ipv6 = publicGateway6;
                  onLink = true;
                };
                ra = false;
              };
              private = {
                interface = "eth2";
                static.ipv4 = ["${private4.${name}}/32"];
                inherit mtu;
                routes = [
                  {
                    destination = "10.0.0.0/8";
                    gateway = privateGateway;
                    onLink = true;
                  }
                ];
                ra = false;
              };
            };
          });
        };
        cloud = {
          module.name = "site";
          module.input = "self";
          roles = let
            settings = {
              kind = "hcloud";
              links = {
                node = "private";
                public = "public";
              };
              network4 = "10.0.0.0/8";
            };
          in {
            node = {
              inherit settings;
              machines = lib.genAttrs nodeNames (_: {});
            };
            host = {
              inherit settings;
              machines.gate = {};
            };
          };
        };
        prod = {
          module.name = "k3s";
          module.input = "self";
          roles = let
            settings = {
              network.site = "cloud";
              cilium.id = 1;
            };
          in {
            server = {
              inherit settings;
              machines.alpha.settings.clusterInit = true;
            };
            agent = {
              inherit settings;
              machines.beta = {};
            };
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              cluster = "prod";
              scope.namespaces = ["web"];
              addresses = {
                ipv4 = ["node"];
                ipv6 = ["node"];
              };
              certificates.default = "var";
              dashboard = {
                enable = true;
                hostname = "dash.site.test";
              };
              providers.ingress.enable = true;
              entryPoints.raw = {
                port = 9000;
                protocol = "tcp";
              };
              middlewares.stamp.headers.customRequestHeaders.X-Stamp = "nix";
              dnsTokenSecret = {};
              gateway.listeners = {
                pasted = {
                  hostname = "*.pasted.test";
                  certificate = "var";
                };
                wild = {
                  hostname = "*.k8s.test";
                  secret = "wild-tls";
                };
                own = {
                  hostname = "own.pass.test";
                  tls = "passthrough";
                };
              };
            };
            backend.machines.gate.settings.endpoints.host = {
              hostnames = ["host.site.test"];
              port = 8080;
            };
          };
        };
      };
    };
  };

  nodes = let
    node = {pkgs, ...}: {
      services.k3s.images = [(whoamiImage pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.jq pkgs.curl];
        etc = {
          certs.source = certs pkgs;
          "workload.json".text = workload;
          "greedy.json".text = builtins.toJSON greedy;
          "bogus.json".text = builtins.toJSON (ingressRoute "bogus" "Host(`z.free.test`)" {} {tls.secretName = "zz-tls";});
          "asked.json".text = builtins.toJSON asked;
        };
      };
    };
  in {
    alpha = node;
    beta = node;
    gate = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      environment.systemPackages = [pkgs.curl];
      systemd.services.host-site = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.whoami} --port 8080 --name host";
          DynamicUser = true;
        };
      };
    };
    provider = {pkgs, ...}:
      lib.recursiveUpdate (standIn pkgs ''
        ${noManagementRoute}
        for dev in eth1 eth2 eth3; do ip addr flush dev $dev; done
        ip link set eth2 mtu ${toString mtu}
        ip addr add ${publicGateway4}/32 dev eth1
        ip -6 addr add ${publicGateway6}/64 dev eth1 nodad
        ip addr add ${privateGateway}/32 dev eth2
        ip addr add 192.0.2.1/24 dev eth3
        # the flush took the link-local address, which neighbour discovery needs
        ip -6 addr add fe80::c1/64 dev eth3 nodad
        ip -6 addr add 2001:db8:c::1/64 dev eth3 nodad
        ${lib.concatMapStrings (name: ''
            ip route replace ${public4.${name}} dev eth1
            ip -6 route replace 2001:db8:${toString number.${name}}::/64 via ${linkLocal.${name}} dev eth1
            ip route replace ${private4.${name}} dev eth2
          '')
          names}
        ${lib.concatMapStrings (name: ''
            ip route replace ${podBlock4.${name}} via ${private4.${name}} dev eth2 onlink
          '')
          nodeNames}
        nft -f - <<'EOF'
        table inet provider {
          chain forward {
            type filter hook forward priority 0; policy accept;
            iifname "eth3" oifname "eth2" drop
            iifname "eth2" oifname "eth3" drop
            iifname "eth1" ip saddr 10.0.0.0/8 drop
          }
        }
        EOF
      '') {
        virtualisation.vlans = [1 2 3];
        boot.kernel.sysctl = {
          "net.ipv4.ip_forward" = 1;
          "net.ipv6.conf.all.forwarding" = 1;
          "net.ipv4.conf.all.rp_filter" = 0;
          "net.ipv4.conf.default.rp_filter" = 0;
          "net.ipv4.conf.all.send_redirects" = 0;
          "net.ipv4.conf.default.send_redirects" = 0;
        };
      };
    client = {pkgs, ...}:
      lib.recursiveUpdate (standIn pkgs ''
        ${noManagementRoute}
        ip addr flush dev eth1
        ip addr add ${client4}/24 dev eth1
        ip -6 addr add fe80::c10/64 dev eth1 nodad
        ip -6 addr add ${client6}/64 dev eth1 nodad
        ip route replace default via 192.0.2.1 dev eth1
        ip -6 route replace default via 2001:db8:c::1 dev eth1 metric 10
      '') {
        virtualisation.vlans = [3];
        environment = {
          systemPackages = [pkgs.curl];
          etc.certs.source = certs pkgs;
        };
      };
  };

  testScript = ''
    import json
    from collections import Counter

    G4, G6 = "${public4.gate}", "${public6.gate}"
    GATE, ALPHA = "${private4.gate}", "${private4.alpha}"
    C4, C6 = "${client4}", "${client6}"
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"


    def site(name, host=G4, path="/"):
        """The status and the body of one request."""
        at = f"[{host}]" if ":" in host else host
        out = client.execute(f"curl -s --max-time 5 --cacert /etc/certs/all.pem --resolve {name}:443:{at} -w '\\n%{{http_code}}' https://{name}{path}")[1]
        body, _, status = out.rpartition("\n")
        return status, body


    def field(body, name):
        return next((line.split(": ", 1)[1] for line in body.splitlines() if line.startswith(name + ": ")), "")


    def pods(namespace, app):
        items = json.loads(alpha.succeed(f"{KUBECTL} get pods -n {namespace} -l app={app} -o json"))["items"]
        return [p for p in items if "deletionTimestamp" not in p["metadata"]]


    def addresses(namespace, app):
        return [ip["ip"] for p in pods(namespace, app) for ip in p["status"]["podIPs"]]


    def reach(machine, address):
        at = f"[{address}]" if ":" in address else address
        return machine.execute(f"curl -s -o /dev/null --max-time 4 -w '%{{http_code}}' http://{at}:8080/")[1]


    def gateway():
        found = json.loads(alpha.succeed(f"{KUBECTL} get gateway -n web ingress-front -o json"))
        ready = {c["type"]: c["status"] for c in found.get("status", {}).get("conditions", [])}
        routes = {li["name"]: li["attachedRoutes"] for li in found.get("status", {}).get("listeners", [])}
        return ready.get("Programmed"), routes


    def api(path, verb="GET", data=""):
        """What the instance's own token gets from the API, from the entry machine."""
        body = f"-H 'Content-Type: application/json' -d '{data}'" if data else ""
        return gate.execute(
            "curl -sk -o /dev/null --max-time 5 -w '%{http_code}' -X " + verb + " " + body
            + ' -H "Authorization: Bearer $(cat /run/credentials/ingress-front.service/cluster-token)"'
            + f" 'https://127.0.0.1:18092{path}'"
        )[1]


    provider.start()
    client.start()
    gate.start()
    provider.wait_for_unit("stand-in-net.service")
    client.wait_for_unit("stand-in-net.service")
    gate.wait_for_unit("ingress-front.service")

    with subtest("no cluster yet"):
        client.wait_until_succeeds(f"curl -sf --max-time 5 --cacert /etc/certs/all.pem --resolve host.site.test:443:{G4} https://host.site.test/", timeout=60)
        fact("IE01 the host site is served while the cluster does not exist", site("host.site.test")[0] == "200", site("host.site.test")[0])

    alpha.start()
    beta.start()
    alpha.wait_for_unit("k3s.service", timeout=600)
    alpha.wait_until_succeeds("systemctl is-active k3s-prod-bootstrap-apply.service", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta --timeout=5s", timeout=900)
    for secret in ["wild", "own", "free", "zz"]:
        alpha.succeed(f"{KUBECTL} create secret tls -n web {secret}-tls --cert /etc/certs/{secret}.crt --key /etc/certs/{secret}.key")
    alpha.succeed(f"{KUBECTL} apply -f /etc/workload.json")
    for namespace, app in [("web", "app"), ("web", "own"), ("other", "app")]:
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n {namespace} deployment/{app} --timeout=5s", timeout=300)

    with subtest("a site of the cluster"):
        # Traefik learns the routes and the pods one by one
        ready = {p["metadata"]["name"] for p in pods("web", "app")}
        for _ in range(60):
            found = {field(site("app.k8s.test")[1], "Hostname") for _ in range(4)}
            if found == ready and site("own.pass.test")[0] == "200":
                break
            client.sleep(1)
        answers = [site("app.k8s.test", host) for host in [G4, G6] for _ in range(8)]
        seen = Counter(field(body, "Hostname") for _, body in answers)
        want = {p["metadata"]["name"] for p in pods("web", "app")}
        fact("IE02 served on both families, from the pods of both nodes", {s for s, _ in answers} == {"200"} and set(seen) == want, str(dict(seen)))
        told = field(answers[0][1], "X-Forwarded-For"), field(answers[-1][1], "X-Forwarded-For")
        fact("IE03 the pod learns the client's address", told == (C4, C6), str(told))
        own = site("own.pass.test")
        fact("IE04 TLS passed through to the pod that holds the certificate, beside HTTPS", own[0] == "200" and field(own[1], "Hostname").startswith("own-"), own[0])

    with subtest("the bundle and Traefik share the Gateway"):
        before = gateway()
        alpha.succeed("systemctl restart k3s-prod-bootstrap-apply.service")
        after = gateway()
        served = [site("app.k8s.test")[0] for _ in range(5)]
        fact("IE05 a new apply leaves Traefik's status, and the site up", before == after == ("True", {"http": 0, "wild": 4, "own": 1, "pasted": 1}) and set(served) == {"200"}, f"{before} {after} {served}")

    with subtest("the pod gate"):
        labelled, others = addresses("web", "app"), addresses("other", "app")
        inside = {a: reach(gate, a) for a in labelled}
        refused = {a: reach(gate, a) for a in others}
        verdict("IE06 the entry machine reaches no pod of a namespace it does not serve", set(refused.values()) == {"000"} and len(refused) == 4, str(refused))
        control("IE06 it reaches those of its own", set(inside.values()) == {"200"} and len(inside) == 4, str(inside))
        world = {a: reach(client, a) for a in labelled}
        verdict("IE07 the label opens a pod to the entry machine, not to the internet", set(world.values()) == {"000"}, str(world))
        control("IE07 the internet reaches the site", site("app.k8s.test", G6)[0] == "200", "on IPv6, as the pods were asked")

    with subtest("many requests"):
        lost = {}
        for host in [G4, G6]:
            lost[host] = [s for s in (site("app.k8s.test", host)[0] for _ in range(100)) if s != "200"]
        if any(lost.values()):
            for machine, command in [
                (client, "ip -6 neigh; ip -6 route get " + G6),
                (provider, "ip -6 neigh; ip neigh"),
                (gate, "ip -6 neigh; nft list table inet ingress-bans; tail -n 20 /var/log/ingress/front/access.log; journalctl -u ingress-front -n 20 --no-pager"),
            ]:
                print(machine.name, machine.execute(command)[1])
        fact("IE17 of a hundred requests on each family none is lost", not any(lost.values()), str(lost))

    with subtest("what a thief of the token gets"):
        allowed = {p: api(p) for p in ["/api/v1/namespaces/web/secrets", "/api/v1/namespaces/web/services", "/api/v1/namespaces", "/apis/gateway.networking.k8s.io/v1/namespaces/web/httproutes", "/apis/traefik.io/v1alpha1/namespaces/web/middlewares"]}
        control("IE08 the token reads what the instance needs", set(allowed.values()) == {"200"}, str(allowed))
        denied = {p: api(p) for p in ["/api/v1/secrets", "/api/v1/namespaces/other/secrets", "/api/v1/namespaces/kube-system/secrets", "/api/v1/namespaces/other/services", "/api/v1/namespaces/web/pods", "/apis/traefik.io/v1alpha1/ingressroutes", "/apis/networking.k8s.io/v1/namespaces/other/ingresses", "/api/v1/namespaces/web/secrets/wild-tls", "/apis/gateway.networking.k8s.io/v1/httproutes"]}
        verdict("IE08 it reads nothing else", set(denied.values()) == {"403"}, str(denied))
        writes = {
            "a ConfigMap": api("/api/v1/namespaces/web/configmaps", "POST", '{"metadata":{"name":"x"}}'),
            "a route": api("/apis/gateway.networking.k8s.io/v1/namespaces/web/httproutes/app", "DELETE"),
            "the Gateway": api("/apis/gateway.networking.k8s.io/v1/namespaces/web/gateways/ingress-front", "DELETE"),
            "a label": api("/api/v1/namespaces/other", "DELETE"),
        }
        verdict("IE09 it writes nothing", set(writes.values()) == {"403"}, str(writes))
        control("IE09 the route is still there", site("app.k8s.test")[0] == "200", "200")
        wrong = gate.execute("curl -sk -o /dev/null --max-time 5 -w '%{http_code}' -H 'Authorization: Bearer wrong' https://127.0.0.1:18092/api/v1/namespaces")[1]
        verdict("IE10 another token is nobody", wrong == "401", wrong)
        control("IE10 the instance's own is somebody", api("/api/v1/namespaces") == "200", "200")

    with subtest("the API's port"):
        outside = [client.execute(f"curl -sk -o /dev/null --max-time 4 -w '%{{http_code}}' https://{a}:6443/readyz")[1] for a in ["${public4.alpha}", "[${public6.alpha}]"]]
        verdict("IE11 the internet does not reach the API server", outside == ["000", "000"], str(outside))
        direct = gate.execute(f"curl -sk -o /dev/null --max-time 4 -w '%{{http_code}}' https://{ALPHA}:6443/readyz")[1]
        control("IE11 the entry machine does", direct in ["200", "401"], direct)

    with subtest("a route of another namespace"):
        stolen = site("stolen.k8s.test")
        verdict("IE12 a namespace the instance does not read gets no name on it", stolen[0] == "404", str(stolen[0]))
        control("IE12 one it reads does", site("app.k8s.test")[0] == "200", "200")

    with subtest("a route to what is not the cluster's"):
        guarded = site("dash.site.test", path="/api/rawdata")
        api_route = site("api.k8s.test", path="/api/rawdata")
        verdict("IE18 no route leads round the dashboard's login to Traefik's API", api_route[0] in ["404", "500", "503"], f"{api_route[0]}, {len(api_route[1])} bytes")
        control("IE18 the dashboard is on, and asks for the password", guarded[0] == "401", guarded[0])
        borrowed = site("borrowed.k8s.test")
        verdict("IE19 no route borrows a service of the entry machine", borrowed[0] in ["404", "500", "503"], borrowed[0])
        control("IE19 that service answers on its own name", site("host.site.test")[0] == "200", "200")

    with subtest("Traefik's own objects, and an Ingress"):
        crd, chained, ing = site("crd.k8s.test"), site("chained.k8s.test"), site("ing.k8s.test")
        fact("IE20 an IngressRoute with a middleware from Nix and one of the app's", (crd[0], field(crd[1], "X-Stamp"), field(crd[1], "X-Own")) == ("200", "nix", "app"), crd[0] + " " + field(crd[1], "X-Stamp") + " " + field(crd[1], "X-Own"))
        fact("IE21 an HTTPRoute with a middleware from Nix, through a chain object", (chained[0], field(chained[1], "X-Stamp")) == ("200", "nix"), chained[0] + " " + field(chained[1], "X-Stamp"))
        fact("IE22 a Kubernetes Ingress", ing[0] == "200", ing[0])
        raw = client.execute(f"curl -s --max-time 5 http://{G4}:9000/")[1]
        fact("IE23 an IngressRouteTCP on an entry point of its own", field(raw, "Hostname").startswith("app-"), field(raw, "Hostname"))

    with subtest("admission"):
        asked = json.loads(alpha.succeed("cat /etc/asked.json"))

        def ask(document):
            alpha.succeed(f"cat > /tmp/ask.json <<'EOF'\n{json.dumps(document)}\nEOF")
            status, out = alpha.execute(f"{KUBECTL} apply --dry-run=server -f /tmp/ask.json 2>&1")
            return "taken" if status == 0 else "refused by a rule" if "ValidatingAdmissionPolicy 'clan-ingress-front-" in out else out.strip()

        said = {what: ask(document) for what, document in asked["refused"].items()}
        passed = {what: answer for what, answer in said.items() if answer != "refused by a rule"}
        verdict("IE24 no object of the cluster takes what is the entry machine's", passed == {} and len(said) == 21, f"{len(said) - len(passed)} of {len(said)} refused; {passed}")
        said = {what: ask(document) for what, document in asked["taken"].items()}
        control("IE24 the ordinary ones are taken", set(said.values()) == {"taken"}, str(said))
        alpha.succeed(f"{KUBECTL} apply -f /etc/greedy.json")
        for _ in range(30):
            if site("any.free.test")[0] == "200":
                break
            client.sleep(1)
        anyones = site("any.free.test")[0]
        sites = field(site("host.site.test")[1], "Name"), site("dash.site.test")[0]
        verdict("IE25 a catch-all at the highest priority takes no site of the entry machine", sites == ("host", "401"), str(sites))
        control("IE25 it takes what is nobody's", anyones == "200", anyones)
        alpha.succeed(f"{KUBECTL} delete -f /etc/greedy.json")
        # until then it answers 421 for names of the Gateway's listeners
        for _ in range(30):
            if site("any.free.test")[0] != "200":
                break
            client.sleep(1)

    with subtest("Secrets from clan vars"):
        pasted = site("app.pasted.test")
        fact("IE26 a listener with the certificate of a clan var", pasted[0] == "200" and field(pasted[1], "Hostname").startswith("app-"), pasted[0])
        held = alpha.succeed(f"{KUBECTL} get secret -n cert-manager ingress-dns-token -o jsonpath='{{.data.token}}' | base64 -d")
        reads = api("/api/v1/namespaces/cert-manager/secrets")
        verdict("IE27 the DNS token stays in the cluster: the entry machine cannot read it", reads == "403", reads)
        control("IE27 cert-manager's Secret holds it", held == "not-a-real-token", str(len(held)) + " bytes")
        alpha.succeed(f"{KUBECTL} delete secret -n web ingress-front-pasted")
        alpha.succeed(f"{KUBECTL} create secret generic -n web left-over && {KUBECTL} label secret -n web left-over clan.lol/ingress-secrets=prod")
        alpha.succeed("systemctl restart k3s-prod-ingress-secrets.service")
        names = alpha.succeed(f"{KUBECTL} get secrets -n web -o jsonpath='{{.items[*].metadata.name}}'").split()
        fact("IE28 the unit brings its Secret back, takes away its own that nobody asks for, and leaves the others", "ingress-front-pasted" in names and "left-over" not in names and {"wild-tls", "own-tls"} <= set(names), str(names))

    with subtest("a stranger's certificate for a host site"):
        # A limit, not a goal: Traefik has one store of certificates for
        # all its providers (specs/ingress.md §6.6). When this fails,
        # Traefik has changed: read it again and update the spec.
        alpha.succeed(f"{KUBECTL} apply -f /etc/bogus.json")
        client.sleep(5)
        shown = client.execute(f"curl -sk --max-time 5 -o /dev/null -w '%{{certs}}' --resolve host.site.test:443:{G4} https://host.site.test/ | grep -m1 '^Subject:'")[1].strip()
        fact("IE29 KNOWN LIMIT a Secret with a host site's name can displace its certificate", "zz" in shown, shown)
        alpha.succeed(f"{KUBECTL} delete -f /etc/bogus.json")
        client.wait_until_succeeds(f"curl -sf --max-time 5 --cacert /etc/certs/all.pem --resolve host.site.test:443:{G4} https://host.site.test/", timeout=60)

    with subtest("new pods"):
        old = {p["metadata"]["name"] for p in pods("web", "app")}
        alpha.succeed(f"{KUBECTL} rollout restart -n web deployment/app")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n web deployment/app --timeout=5s", timeout=180)
        client.sleep(5)
        answers = [site("app.k8s.test") for _ in range(8)]
        names = {field(body, "Hostname") for _, body in answers}
        fact("IE13 Traefik follows the pods", {s for s, _ in answers} == {"200"} and len(names) == 2 and not names & old, f"{old} -> {names}")

    with subtest("the API server away"):
        alpha.succeed("systemctl stop k3s.service")
        gate.wait_until_fails("curl -sk --max-time 3 https://127.0.0.1:18092/readyz", timeout=60)
        served = [site(name)[0] for name in ["app.k8s.test", "host.site.test"] for _ in range(4)]
        fact("IE14 both kinds of site are served on", set(served) == {"200"}, str(served))
        gate.succeed("systemctl restart ingress-front.service")
        client.wait_until_succeeds(f"curl -sf --max-time 5 --cacert /etc/certs/all.pem --resolve host.site.test:443:{G4} https://host.site.test/", timeout=60)
        gone = site("app.k8s.test")[0]
        fact("IE15 started without the cluster, the host site needs none of it", site("host.site.test")[0] == "200" and gone != "200", f"the cluster's site: {gone}")
        alpha.succeed("systemctl start k3s.service")
        client.wait_until_succeeds(f"curl -sf --max-time 5 --cacert /etc/certs/all.pem --resolve app.k8s.test:443:{G4} https://app.k8s.test/", timeout=240)
        fact("IE16 back, the cluster's sites return by themselves", site("app.k8s.test")[0] == "200", "200")

    hostile_finish()
    print("INGRESS_ENTRY_OK")
  '';
}
