# ingress-gitops: an instance with the scope `cluster` (specs/ingress.md
# §6.2; D221, D222). Everything after the bootstrap comes from the
# cluster's side, as GitOps does it: no deploy, no restart of Traefik.
#
#   certs     the inventory's one namespace: the Gateway and the
#             certificates. The token reads Secrets here only
#   tenant    joins by its label, with routes, a domain of its own and a
#             Secret nobody may read
#   stranger  does not join, until the test labels it
{lib, ...}: let
  cloud = import ./cloud.nix {
    inherit lib;
    nodes.alpha = 11;
    entries.gate = 21;
  };
  inherit (cloud) public4 public6 names;
  https = 18443;
  label = "clan.lol/ingress-front";

  certs = pkgs:
    pkgs.runCommand "ingress-gitops-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      make() {
        openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
          -out $out/$1.crt -keyout $out/$1.key -subj "/CN=$1" -addext "subjectAltName=DNS:$2"
      }
      make host host.site.test
      make new '*.new.test'
      make granted '*.granted.test'
      make own '*.own.test'
      cat $out/*.crt > $out/all.pem
    '';
  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami];
      config.Entrypoint = ["/bin/whoami"];
    };

  object = apiVersion: kind: namespace: name: rest:
    {
      inherit apiVersion kind;
      metadata = {inherit name;} // lib.optionalAttrs (namespace != null) {inherit namespace;};
    }
    // rest;
  gatewayApi = object "gateway.networking.k8s.io/v1";
  traefik = object "traefik.io/v1alpha1";
  space = name: labels:
    lib.recursiveUpdate (object "v1" "Namespace" null name {}) {metadata = {inherit labels;};};
  joined = {${label} = "allow";};
  app = namespace: [
    (object "apps/v1" "Deployment" namespace "app" {
      spec = {
        selector.matchLabels.app = "app";
        template = {
          metadata.labels.app = "app";
          spec = {
            terminationGracePeriodSeconds = 1;
            containers = [
              {
                name = "whoami";
                image = "whoami:test";
                imagePullPolicy = "Never";
                args = ["--port" "8080" "--name" namespace];
              }
            ];
          };
        };
      };
    })
    (object "v1" "Service" namespace "app" {
      spec = {
        selector.app = "app";
        ports = [{port = 8080;}];
      };
    })
  ];
  set = namespace: name: hostname: certificate: extra:
    gatewayApi "ListenerSet" namespace name {
      spec = {
        parentRef = {
          name = "ingress-front";
          namespace = "certs";
        };
        listeners = [
          ({
              name = "tls";
              port = https;
              protocol = "HTTPS";
              inherit hostname;
              tls.certificateRefs = [certificate];
              allowedRoutes.namespaces = {
                from = "Selector";
                selector.matchLabels = joined;
              };
            }
            // extra)
        ];
      };
    };
  route = namespace: name: parent: hostname:
    gatewayApi "HTTPRoute" namespace name {
      spec = {
        parentRefs = [({kind = "ListenerSet";} // parent)];
        hostnames = [hostname];
        rules = [
          {
            backendRefs = [
              {
                name = "app";
                port = 8080;
              }
            ];
          }
        ];
      };
    };
  toNew = {
    name = "new";
    namespace = "certs";
  };
  ingressRoute = namespace: name: match: extra:
    traefik "IngressRoute" namespace name {
      spec =
        {
          ingressClassName = "ingress-front";
          entryPoints = ["websecure"];
          routes = [
            {
              kind = "Rule";
              inherit match;
              services = [
                {
                  name = "app";
                  port = 8080;
                }
              ];
              middlewares = [{name = "stamp@file";}];
            }
          ];
          # the certificate comes from the listeners', by its name
          tls = {};
        }
        // extra;
    };
  gateway = namespace: name:
    gatewayApi "Gateway" namespace name {
      spec = {
        gatewayClassName = "ingress-front";
        listeners = [
          {
            name = "x";
            port = 18000;
            protocol = "HTTP";
          }
        ];
      };
    };
  api = {
    kind = "TraefikService";
    name = "api@internal";
  };
  from = value: {allowedRoutes.namespaces.from = value;};

  files = {
    # what a GitOps controller would apply, in three commits
    tenant =
      [(space "tenant" joined)]
      ++ app "tenant"
      ++ [
        (set "certs" "new" "*.new.test" {name = "new-tls";} {})
        (route "tenant" "app" toNew "app.new.test")
        (ingressRoute "tenant" "crd" "Host(`crd.new.test`)" {})
      ];
    domains = [
      # the tenant's own domain, its certificate lent by `certs`
      (gatewayApi "ReferenceGrant" "certs" "tenant" {
        spec = {
          from = [
            {
              group = "gateway.networking.k8s.io";
              kind = "ListenerSet";
              namespace = "tenant";
            }
          ];
          to = [
            {
              group = "";
              kind = "Secret";
              name = "granted-tls";
            }
          ];
        };
      })
      (set "tenant" "granted" "*.granted.test" {
        name = "granted-tls";
        namespace = "certs";
      } (from "Same"))
      (route "tenant" "granted" {name = "granted";} "app.granted.test")
      # a certificate the token may not read
      (set "tenant" "own" "*.own.test" {name = "own-tls";} (from "Same"))
      (route "tenant" "own" {name = "own";} "app.own.test")
    ];
    stranger =
      [(space "stranger" {})]
      ++ app "stranger"
      ++ [(route "stranger" "app" toNew "stranger.new.test")];
    joinedRoute = [(ingressRoute "stranger" "crd" "Host(`late.new.test`)" {})];
    asked = {
      refused = {
        "an IngressRoute of a namespace that did not join" = ingressRoute "stranger" "x" "Host(`x.new.test`)" {};
        "a TCP route of one" = traefik "IngressRouteTCP" "stranger" "x" {
          spec = {
            ingressClassName = "ingress-front";
            routes = [{match = "HostSNI(`x.new.test`)";}];
            tls.passthrough = true;
          };
        };
        "a Gateway of the class in one" = gateway "stranger" "ingress-front";
        "a second Gateway of the class" = gateway "tenant" "x";
        "a ListenerSet of one" = set "stranger" "x" "*.x.test" {name = "x";} (from "Same");
        "a TraefikService of Traefik's API, before its namespace joins" = traefik "TraefikService" "stranger" "x" {spec.weighted.services = [api];};
        "an HTTPRoute for a host site's name, before its namespace joins" = route "stranger" "x" toNew "host.site.test";
        "a ListenerSet for a host site's name" = set "tenant" "x" "host.site.test" {name = "x";} (from "Same");
        "a ListenerSet that passes a host site's name through" = set "tenant" "x" "*.site.test" {name = "x";} (from "Same"
          // {
            protocol = "TLS";
            tls.mode = "Passthrough";
          });
        "a ListenerSet that takes routes of every namespace" = set "tenant" "x" "*.x.test" {name = "x";} (from "All");
        "a ListenerSet that takes them by another label" = set "tenant" "x" "*.x.test" {name = "x";} {
          allowedRoutes.namespaces = {
            from = "Selector";
            selector.matchLabels.team = "x";
          };
        };
        "a ListenerSet on the public port" = set "tenant" "x" "*.x.test" {name = "x";} (from "Same" // {port = 443;});
      };
      taken = {
        "a ListenerSet" = set "tenant" "x" "*.x.test" {name = "x";} (from "Same");
        "an IngressRoute" = ingressRoute "tenant" "x" "Host(`x.new.test`)" {};
        "a route of somebody else's Gateway" = route "stranger" "x" {
          kind = "Gateway";
          name = "theirs";
        } "host.site.test";
        "an IngressRoute of another class" = ingressRoute "stranger" "x" "Host(`x.new.test`)" {ingressClassName = "theirs";};
      };
    };
  };
in {
  name = "ingress-gitops";

  clan = {
    directory = ./.;
    test.useContainers = false;
    # here and not in `nodes`: the framework makes the vars from the clan
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators."ingress-front-certificate-host.site.test" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/host.crt "$out/certificate"
          cp ${certs pkgs}/host.key "$out/key"
        '';
      };
    };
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
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              cluster = "prod";
              scope = {
                kind = "cluster";
                namespaces = ["certs"];
              };
              addresses = {
                ipv4 = ["node"];
                ipv6 = ["node"];
              };
              certificates.default = "var";
              gateway.statusAddress = "front.example.test";
              middlewares.stamp.headers.customRequestHeaders.X-Stamp = "nix";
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

  nodes = {
    alpha = {pkgs, ...}: {
      services.k3s.images = [(whoamiImage pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.jq pkgs.curl];
        etc =
          {certs.source = certs pkgs;}
          // lib.mapAttrs' (name: value:
            lib.nameValuePair "gitops/${name}.json" {
              text = builtins.toJSON (
                if builtins.isList value
                then {
                  apiVersion = "v1";
                  kind = "List";
                  items = value;
                }
                else value
              );
            })
          files;
      };
    };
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
    inherit (cloud) provider;
    client = {pkgs, ...}: {
      imports = [cloud.client];
      environment.etc.certs.source = certs pkgs;
    };
  };

  testScript = ''
    import json

    G4, G6 = "${public4.gate}", "${public6.gate}"
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"


    def site(name, host=G4):
        """The status and the body of one request, its certificate checked."""
        at = f"[{host}]" if ":" in host else host
        out = client.execute(f"curl -s --max-time 5 --cacert /etc/certs/all.pem --resolve {name}:443:{at} -w '\\n%{{http_code}}' https://{name}/")[1]
        body, _, status = out.rpartition("\n")
        return status, body


    def field(body, name):
        return next((line.split(": ", 1)[1] for line in body.splitlines() if line.startswith(name + ": ")), "")


    def until(name, status, seconds=60):
        for _ in range(seconds):
            if site(name)[0] == status:
                return True
            client.sleep(1)
        return False


    def apply(name):
        alpha.succeed(f"{KUBECTL} apply -f /etc/gitops/{name}.json")


    def reach(address):
        at = f"[{address}]" if ":" in address else address
        return gate.execute(f"curl -s -o /dev/null --max-time 4 -w '%{{http_code}}' http://{at}:8080/")[1]


    def pods(namespace):
        items = json.loads(alpha.succeed(f"{KUBECTL} get pods -n {namespace} -l app=app -o json"))["items"]
        return [ip["ip"] for p in items for ip in p["status"]["podIPs"]]


    def token(path):
        return gate.execute(
            "curl -sk -o /dev/null --max-time 5 -w '%{http_code}'"
            + ' -H "Authorization: Bearer $(cat /run/credentials/ingress-front.service/cluster-token)"'
            + f" 'https://127.0.0.1:18092{path}'"
        )[1]


    def run_id():
        return gate.succeed("systemctl show -P InvocationID ingress-front.service").strip()


    start_all()
    provider.wait_for_unit("stand-in-net.service")
    client.wait_for_unit("stand-in-net.service")
    gate.wait_for_unit("ingress-front.service")
    alpha.wait_for_unit("k3s.service", timeout=600)
    alpha.wait_until_succeeds("systemctl is-active k3s-prod-bootstrap-apply.service", timeout=900)
    alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha --timeout=5s", timeout=900)
    for name in ["new", "granted"]:
        alpha.succeed(f"{KUBECTL} create secret tls -n certs {name}-tls --cert /etc/certs/{name}.crt --key /etc/certs/{name}.key")
    first = run_id()

    with subtest("a namespace, a domain and routes with no deploy"):
        apply("tenant")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n tenant deployment/app --timeout=5s", timeout=300)
        until("app.new.test", "200")
        until("crd.new.test", "200")
        answers = [site("app.new.test", host) for host in [G4, G6]]
        fact("IO01 a domain of a ListenerSet, a route of a new namespace, both families", [(s, field(b, "Name")) for s, b in answers] == [("200", "tenant")] * 2, str(answers)[:300])
        named = json.loads(alpha.succeed(f"{KUBECTL} get gateway -n certs ingress-front -o json"))["status"].get("addresses")
        fact("IO13 the Gateway's status names the instance's hostname, for external-dns", named == [{"type": "Hostname", "value": "front.example.test"}], str(named))
        crd = site("crd.new.test")
        fact("IO02 an IngressRoute there, with the listener's certificate and a middleware from Nix", crd[0] == "200" and field(crd[1], "X-Stamp") == "nix", str(crd)[:300])
        fact("IO03 Traefik was not restarted", run_id() == first, first)

    with subtest("a domain a tenant declares"):
        alpha.succeed(f"{KUBECTL} create secret tls -n tenant own-tls --cert /etc/certs/own.crt --key /etc/certs/own.key")
        apply("domains")
        until("app.granted.test", "200")
        fact("IO04 its certificate lent to it by a ReferenceGrant", site("app.granted.test")[0] == "200", site("app.granted.test")[0])
        said = json.loads(alpha.succeed(f"{KUBECTL} get listenerset -n tenant own -o json")).get("status", {})
        verdict("IO05 a certificate in the tenant's own namespace is not read", site("app.own.test")[0] == "000" and "secret namespaces" in json.dumps(said), json.dumps(said)[:400])
        control("IO05 one in the named namespace is", site("app.new.test")[0] == "200", "app.new.test")

    with subtest("what the token reads"):
        gw = "/apis/gateway.networking.k8s.io/v1"
        allowed = {p: token(p) for p in ["/api/v1/namespaces/certs/secrets", "/api/v1/services", f"{gw}/httproutes", f"{gw}/listenersets"]}
        control("IO06 routes everywhere, Secrets of the named namespace", set(allowed.values()) == {"200"}, str(allowed))
        denied = {p: token(p) for p in ["/api/v1/secrets", "/api/v1/namespaces/tenant/secrets", "/api/v1/namespaces/kube-system/secrets", "/api/v1/namespaces/certs/secrets/new-tls", "/api/v1/pods"]}
        verdict("IO06 no other Secret", set(denied.values()) == {"403"}, str(denied))

    with subtest("a namespace that did not join"):
        apply("stranger")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n stranger deployment/app --timeout=5s", timeout=300)
        client.sleep(5)
        verdict("IO07 its route is not taken", site("stranger.new.test")[0] == "404", site("stranger.new.test")[0])
        control("IO07 one of a namespace that joined is", site("app.new.test")[0] == "200", "app.new.test")
        shut = {a: reach(a) for a in pods("stranger")}
        verdict("IO08 the entry machine reaches none of its pods", set(shut.values()) == {"000"}, str(shut))
        reached = {a: reach(a) for a in pods("tenant")}
        # the entry machine is no node of the site: it has no part in
        # the nodes' link for IPv6 (D232, D259)
        control("IO08 it reaches those of the other, by IPv4 alone", all((status == "200") == (":" not in a) for a, status in reached.items()), str(reached))

    with subtest("what the admission rules refuse"):
        asked = json.loads(alpha.succeed("cat /etc/gitops/asked.json"))


        def ask(document):
            alpha.succeed(f"cat > /tmp/ask.json <<'EOF'\n{json.dumps(document)}\nEOF")
            status, out = alpha.execute(f"{KUBECTL} apply --dry-run=server -f /tmp/ask.json 2>&1")
            return "taken" if status == 0 else ("refused" if "ValidatingAdmissionPolicy" in out else out.strip())


        said = {what: ask(document) for what, document in asked["refused"].items()}
        wrong = {what: answer for what, answer in said.items() if answer != "refused"}
        verdict("IO09 nothing of a stranger's, nothing that is the entry machine's", wrong == {} and len(said) == 12, f"{len(said) - len(wrong)} of {len(said)} refused; {wrong}")
        said = {what: ask(document) for what, document in asked["taken"].items()}
        control("IO09 the ordinary ones are taken", set(said.values()) == {"taken"}, str(said))

    with subtest("it joins by its label, and leaves by it"):
        alpha.succeed(f"{KUBECTL} label namespace stranger ${label}=allow")
        alpha.wait_until_succeeds(f"{KUBECTL} apply -f /etc/gitops/joinedRoute.json", timeout=30)
        until("stranger.new.test", "200")
        until("late.new.test", "200")
        fact("IO10 the label alone lets its routes and pods in", [site(n)[0] for n in ["stranger.new.test", "late.new.test"]] == ["200", "200"], str([site(n)[0] for n in ["stranger.new.test", "late.new.test"]]))
        alpha.succeed(f"{KUBECTL} label namespace stranger ${label}-")
        until("stranger.new.test", "404")
        # Cilium gives the pod its new identity some time after the label
        # went: 9 to more than 30 s measured, so the limit is 90 s
        served = 0
        while served < 90 and site("late.new.test")[0] == "200":
            served += 1
            client.sleep(1)
        print(f"INFO the pods stayed open for about {served} s")
        gone = {n: site(n)[0] for n in ["stranger.new.test", "late.new.test"]}
        verdict("IO11 without it nothing of the namespace is served", "200" not in gone.values(), str(gone))
        control("IO11 the others stay", site("app.new.test")[0] == "200" and field(site("host.site.test")[1], "Name") == "host", "app.new.test, host.site.test")
        fact("IO12 all of it in one run of Traefik", run_id() == first, first)

    hostile_finish()
    print("INGRESS_GITOPS_OK")
  '';
}
