# ingress-certs: certificates that cert-manager makes for an instance
# (specs/ingress.md §15 step 9; D210, D211).
#
#   alpha     a k3s server with cert-manager
#   gate      the entry machine, no node
#   client    on the internet: a browser, and also the ACME issuer
#             (Pebble) and the DNS server (BIND) of the zone k8s.test.
#             The zone takes records only with the token
#   provider  the cloud (cloud.nix)
#
# The token is a clan var that only alpha gets. Two issuers: ACME over
# DNS by the Gateway's annotation, and a private CA by a Certificate
# written by hand. A third orders over HTTP, for a tenant's name whose
# zone (shop.test) takes no record from anybody (D229).
{
  certManager,
  certManagerImages,
  # [{repo, tag, digest}]: the manifest names them by digest
  certManagerPins,
}: {lib, ...}: let
  cloud = import ./cloud.nix {
    inherit lib;
    nodes.alpha = 11;
    entries.gate = 21;
  };
  inherit (cloud) public4 public6 client4 names;
  # made up, for this test only
  token = "c3RhbmQtaW4tdG9rZW4tb2YtYS10ZXN0LW5vdC1hLXNlY3JldA==";

  files = pkgs:
    pkgs.runCommand "ingress-certs-files" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/acme.crt -keyout $out/acme.key -subj "/CN=acme.test" -addext "subjectAltName=DNS:acme.test"
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/ca.crt -keyout $out/ca.key -subj "/CN=private CA"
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
  list = items:
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      inherit items;
    };
  issuers = list [
    (object "cert-manager.io/v1" "ClusterIssuer" null "private" {spec.ca.secretName = "private-ca";})
    (object "cert-manager.io/v1" "ClusterIssuer" null "acme" {
      spec.acme = {
        server = "https://acme.test:14000/dir";
        # the test writes it: the file is made by a build
        caBundle = "ACME_CA";
        privateKeySecretRef.name = "acme-account";
        solvers = [
          {
            dns01.rfc2136 = {
              nameserver = "${client4}:53";
              tsigKeyName = "acme";
              tsigAlgorithm = "HMACSHA256";
              tsigSecretSecretRef = {
                name = "ingress-dns-token";
                key = "token";
              };
            };
          }
        ];
      };
    })
    (object "cert-manager.io/v1" "ClusterIssuer" null "acme-http" {
      spec.acme = {
        server = "https://acme.test:14000/dir";
        caBundle = "ACME_CA";
        privateKeySecretRef.name = "acme-http-account";
        solvers = [
          {
            http01.gatewayHTTPRoute = {
              parentRefs = [
                {
                  name = "ingress-front";
                  namespace = "web";
                  kind = "Gateway";
                  sectionName = "http";
                }
              ];
              # its default is NodePort, which the cluster refuses
              serviceType = "ClusterIP";
              podTemplate.spec.tolerations = [{operator = "Exists";}];
            };
          }
        ];
      };
    })
  ];
  toApp = {
    kind = "Rule";
    services = [
      {
        name = "app";
        port = 8080;
      }
    ];
  };
  workload = list [
    (object "apps/v1" "Deployment" "web" "app" {
      spec = {
        selector.matchLabels.app = "app";
        template = {
          metadata.labels.app = "app";
          spec = {
            tolerations = [{operator = "Exists";}];
            containers = [
              {
                name = "whoami";
                image = "whoami:test";
                imagePullPolicy = "Never";
                args = ["--port" "8080"];
              }
            ];
          };
        };
      };
    })
    (object "v1" "Service" "web" "app" {
      spec = {
        selector.app = "app";
        ports = [{port = 8080;}];
      };
    })
    (object "gateway.networking.k8s.io/v1" "HTTPRoute" "web" "app" {
      spec = {
        parentRefs = [
          {
            name = "ingress-front";
            sectionName = "wild";
          }
        ];
        hostnames = ["app.k8s.test"];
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
    })
    (object "cert-manager.io/v1" "Certificate" "web" "hand" {
      spec = {
        secretName = "hand-tls";
        dnsNames = ["hand.free.test"];
        issuerRef = {
          kind = "ClusterIssuer";
          name = "private";
        };
      };
    })
    (object "traefik.io/v1alpha1" "IngressRoute" "web" "hand" {
      spec = {
        ingressClassName = "ingress-front";
        entryPoints = ["websecure"];
        routes = [
          {
            kind = "Rule";
            match = "Host(`hand.free.test`)";
            services = [
              {
                name = "app";
                port = 8080;
              }
            ];
          }
        ];
        tls.secretName = "hand-tls";
      };
    })
    (object "cert-manager.io/v1" "Certificate" "web" "shop" {
      spec = {
        secretName = "shop-tls";
        dnsNames = ["shop.test"];
        issuerRef = {
          kind = "ClusterIssuer";
          name = "acme-http";
        };
      };
    })
    (object "traefik.io/v1alpha1" "IngressRoute" "web" "shop" {
      spec = {
        ingressClassName = "ingress-front";
        entryPoints = ["websecure"];
        routes = [(toApp // {match = "Host(`shop.test`)";})];
        tls.secretName = "shop-tls";
      };
    })
    # a site that would be served in plain text, at the highest priority
    # a route may have
    (object "traefik.io/v1alpha1" "IngressRoute" "web" "plain" {
      spec = {
        ingressClassName = "ingress-front";
        entryPoints = ["web"];
        routes = [
          (toApp
            // {
              match = "Host(`plain.test`)";
              priority = 999999999;
            })
        ];
      };
    })
  ];
in {
  name = "ingress-certs";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.alpha.clan.core.vars.generators."ingress-front-cluster-dns" = {
      prompts = lib.mkForce {};
      script = lib.mkForce ''printf %s ${token} > "$out/token"'';
    };
    inventory = {
      meta.domain = "test.clan";
      machines = lib.genAttrs (names ++ ["client" "provider"]) (_: {});
      instances = {
        inherit (cloud.instances) net cloud;
        prod = {
          module.name = "k3s";
          module.input = "self";
          roles.server.machines.alpha.settings = {
            clusterInit = true;
            network.site = "cloud";
            cilium.id = 1;
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles.entry.machines.gate.settings = {
            cluster = "prod";
            scope.namespaces = ["web"];
            addresses = {
              ipv4 = ["node"];
              ipv6 = ["node"];
            };
            dnsTokenSecret = {};
            gateway = {
              annotations."cert-manager.io/cluster-issuer" = "acme";
              listeners.wild = {
                hostname = "*.k8s.test";
                secret = "wild-tls";
              };
            };
          };
        };
      };
    };
  };

  nodes = {
    alpha = {pkgs, ...}: {
      services.k3s.images = [(whoamiImage pkgs) (certManagerImages pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl];
        etc = {
          "files".source = files pkgs;
          "cert-manager.yaml".source = certManager;
          "cert-manager-images.json".text = builtins.toJSON (map (image: ["${image.repo}:${image.tag}" "${image.repo}@${image.digest}"]) certManagerPins);
          "issuers.json".text = issuers;
          "workload.json".text = workload;
        };
      };
    };
    gate = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      environment.systemPackages = [pkgs.curl];
    };
    inherit (cloud) provider;
    client = {pkgs, ...}: {
      imports = [cloud.client];
      environment = {
        systemPackages = [pkgs.dnsutils pkgs.openssl];
        etc.files.source = files pkgs;
      };
      services.bind = {
        enable = true;
        configFile = pkgs.writeText "named.conf" ''
          key "acme" {
            algorithm hmac-sha256;
            secret "${token}";
          };
          options {
            directory "/run/named";
            pid-file "/run/named/named.pid";
            listen-on { any; };
            listen-on-v6 { any; };
            recursion no;
            dnssec-validation no;
          };
          zone "k8s.test" {
            type master;
            file "/var/lib/zones/k8s.test.zone";
            allow-update { key "acme"; };
          };
          zone "shop.test" {
            type master;
            file "/var/lib/zones/shop.test.zone";
          };
        '';
      };
      systemd = {
        tmpfiles.rules = [
          "d /var/lib/zones 0755 named named - -"
          "C /var/lib/zones/k8s.test.zone 0644 named named - ${pkgs.writeText "k8s.test.zone" ''
            $TTL 5
            @ IN SOA ns.k8s.test. admin.k8s.test. ( 1 5 5 60 5 )
            @ IN NS ns.k8s.test.
            ns IN A ${client4}
            * IN A ${public4.gate}
            * IN AAAA ${public6.gate}
          ''}"
          "C /var/lib/zones/shop.test.zone 0644 named named - ${pkgs.writeText "shop.test.zone" ''
            $TTL 5
            @ IN SOA ns.shop.test. admin.shop.test. ( 1 5 5 60 5 )
            @ IN NS ns.shop.test.
            @ IN A ${public4.gate}
            @ IN AAAA ${public6.gate}
            ns IN A ${client4}
          ''}"
        ];
        services = {
          bind = {
            after = ["systemd-tmpfiles-setup.service" "stand-in-net.service"];
            serviceConfig.ReadWritePaths = ["/var/lib/zones"];
          };
          pebble = {
            wantedBy = ["multi-user.target"];
            after = ["bind.service"];
            environment = {
              PEBBLE_VA_NOSLEEP = "1";
              PEBBLE_WFE_NONCEREJECT = "0";
            };
            serviceConfig = {
              DynamicUser = true;
              LoadCredential = ["crt:${files pkgs}/acme.crt" "key:${files pkgs}/acme.key"];
              ExecStart = "${lib.getExe' pkgs.pebble "pebble"} -strict -dnsserver 127.0.0.1:53 -config ${pkgs.writeText "pebble.json" (builtins.toJSON {
                pebble = {
                  listenAddress = "0.0.0.0:14000";
                  managementListenAddress = "127.0.0.1:15000";
                  certificate = "/run/credentials/pebble.service/crt";
                  privateKey = "/run/credentials/pebble.service/key";
                  httpPort = 80;
                  tlsPort = 443;
                };
              })}";
            };
          };
        };
      };
    };
  };

  testScript = ''
    import json

    G4, G6 = "${public4.gate}", "${public6.gate}"
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"


    def site(name, roots, host=G4):
        """The status of one request, the certificate checked against `roots`."""
        at = f"[{host}]" if ":" in host else host
        return client.execute(f"curl -s -o /dev/null --max-time 5 --cacert {roots} --resolve {name}:443:{at} -w '%{{http_code}}' https://{name}/")[1]


    def plain(name, path, host=G4):
        """The status and the redirect of one request on port 80."""
        at = f"[{host}]" if ":" in host else host
        return client.execute(f"curl -s -o /dev/null --max-time 5 --path-as-is --resolve {name}:80:{at} -w '%{{http_code}} %{{redirect_url}}' http://{name}{path}")[1].strip()


    def serial(name):
        """The certificate the entry machine shows for a name."""
        return client.execute(f"openssl s_client -connect {G4}:443 -servername {name} </dev/null 2>/dev/null | openssl x509 -noout -serial")[1].strip()


    def wait_site(name, roots, seconds=60):
        for _ in range(seconds):
            if site(name, roots) == "200":
                return True
            client.sleep(1)
        return False


    def ready(name):
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready -n web certificate/{name} --timeout=5s", timeout=240)


    def api(path):
        return gate.execute(
            "curl -sk -o /dev/null --max-time 5 -w '%{http_code}'"
            + ' -H "Authorization: Bearer $(cat /run/credentials/ingress-front.service/cluster-token)"'
            + f" 'https://127.0.0.1:18092{path}'"
        )[1]


    def explain():
        print(alpha.execute(f"{KUBECTL} get certificates,certificaterequests,orders,challenges -A -o wide; {KUBECTL} describe challenges,orders -A | tail -40; {KUBECTL} logs -n cert-manager deploy/cert-manager --tail=30")[1])


    provider.start()
    client.start()
    provider.wait_for_unit("stand-in-net.service")
    client.wait_for_unit("pebble.service")
    client.wait_until_succeeds("dig +short app.k8s.test @127.0.0.1 | grep . >/dev/null", timeout=60)
    client.wait_until_succeeds("curl -sfk --max-time 5 https://127.0.0.1:15000/roots/0 > /tmp/acme-root.pem", timeout=60)
    alpha.start()
    gate.start()
    alpha.wait_for_unit("k3s.service", timeout=600)
    alpha.wait_until_succeeds("systemctl is-active k3s-prod-bootstrap-apply.service", timeout=900)
    gate.wait_for_unit("ingress-front.service")

    with subtest("cert-manager"):
        # The token's Secret is there before anybody installs it.
        held = alpha.succeed(f"{KUBECTL} get secret -n cert-manager ingress-dns-token -o jsonpath='{{.data.token}}' | base64 -d | wc -c").strip()
        fact("IR01 the token waits for cert-manager, in its namespace", held == "${toString (builtins.stringLength token)}", held + " bytes")
        # A preloaded image has a tag only.
        for tag, digest in json.loads(alpha.succeed("cat /etc/cert-manager-images.json")):
            alpha.wait_until_succeeds(f"k3s ctr -n k8s.io images tag --force {tag} {digest}", timeout=120)
        alpha.succeed(f"{KUBECTL} apply --server-side -f /etc/cert-manager.yaml >/dev/null")
        patch = {"spec": {"template": {"spec": {"hostAliases": [{"ip": "${client4}", "hostnames": ["acme.test"]}, {"ip": G4, "hostnames": ["shop.test"]}]}}}}
        alpha.succeed(f"{KUBECTL} patch deployment -n cert-manager cert-manager --type=strategic -p '{json.dumps(patch)}'")
        arguments = [{"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": value} for value in ["--dns01-recursive-nameservers-only", "--dns01-recursive-nameservers=${client4}:53"]]
        alpha.succeed(f"{KUBECTL} patch deployment -n cert-manager cert-manager --type=json -p '{json.dumps(arguments)}'")
        for name in ["cert-manager", "cert-manager-webhook", "cert-manager-cainjector"]:
            alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n cert-manager deployment/{name} --timeout=5s", timeout=300)
        alpha.succeed(f"{KUBECTL} create secret tls -n cert-manager private-ca --cert /etc/files/ca.crt --key /etc/files/ca.key")
        alpha.succeed("sed \"s/ACME_CA/$(base64 -w0 /etc/files/acme.crt)/g\" /etc/issuers.json > /tmp/issuers.json")
        alpha.wait_until_succeeds(f"{KUBECTL} apply -f /tmp/issuers.json", timeout=120)
        alpha.succeed(f"{KUBECTL} apply -f /etc/workload.json")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n web deployment/app --timeout=5s", timeout=180)

    with subtest("certificates"):
        try:
            ready("wild-tls")
            ready("hand")
        except Exception:
            explain()
            raise
        wait_site("app.k8s.test", "/tmp/acme-root.pem")
        got = [site("app.k8s.test", "/tmp/acme-root.pem", host) for host in [G4, G6]]
        fact("IR02 the Gateway's annotation: a wildcard by ACME over DNS, served outside the cluster", got == ["200", "200"], str(got))
        wait_site("hand.free.test", "/etc/files/ca.crt")
        by_hand = site("hand.free.test", "/etc/files/ca.crt")
        fact("IR03 a Certificate written by hand, for an IngressRoute", by_hand == "200", by_hand)

    with subtest("a name whose zone nobody here may write"):
        try:
            ready("shop")
        except Exception:
            explain()
            print(client.execute(f"curl -si --max-time 5 --resolve shop.test:80:{G4} http://shop.test/.well-known/acme-challenge/x")[1])
            raise
        wait_site("shop.test", "/tmp/acme-root.pem")
        shop = [site("shop.test", "/tmp/acme-root.pem", host) for host in [G4, G6]]
        fact("IR08 a certificate by ACME over HTTP, for a name that had none", shop == ["200", "200"], str(shop))
        asked = [
            plain(name, path, host)
            for host in [G4, G6]
            for name, path in [("plain.test", "/"), ("plain.test", "/.well-known/acme-challenge/../../"), ("plain.test", "/.well-known/acme-challengers"), ("shop.test", "/"), ("nobody.test", "/")]
        ]
        verdict("IR09 port 80 redirects everything else, whatever a route asks for", all(a.startswith("301 https://") and ":" not in a[12:] for a in asked), str(asked))
        open80 = [plain("plain.test", "/.well-known/acme-challenge/x", host) for host in [G4, G6]]
        control("IR09 that route is live: the issuer's path reaches it", all(a.startswith("200") for a in open80), str(open80))

    with subtest("who may do what"):
        update = "printf 'server 127.0.0.1\\nzone k8s.test\\nupdate add _acme-challenge.k8s.test 5 TXT stranger\\nsend\\n' | nsupdate 2>&1"
        answer = client.execute(update)[1].strip()
        verdict("IR04 the zone takes no record without the token", "REFUSED" in answer or "NOTAUTH" in answer, answer)
        control("IR04 cert-manager wrote its records with it", got == ["200", "200"], "the wildcard was issued")
        reads = [api(f"/api/v1/namespaces/cert-manager/{kind}") for kind in ["secrets", "configmaps"]]
        verdict("IR05 the entry machine reads neither the token nor the issuers' keys", set(reads) == {"403"}, str(reads))
        own = api("/api/v1/namespaces/web/secrets")
        control("IR05 it reads the certificates it serves", own == "200", own)

    with subtest("a certificate made anew"):
        run = gate.succeed("systemctl show -P InvocationID ingress-front.service").strip()
        old = {name: serial(name) for name in ["app.k8s.test", "hand.free.test"]}
        alpha.succeed(f"{KUBECTL} delete secret -n web wild-tls hand-tls")
        lost = []
        for _ in range(120):
            new = {name: serial(name) for name in old}
            lost += [name for name, value in new.items() if not value]
            if all(new[name] and new[name] != old[name] for name in old):
                break
            client.sleep(1)
        same = gate.succeed("systemctl show -P InvocationID ingress-front.service").strip() == run
        now = [site("app.k8s.test", "/tmp/acme-root.pem"), site("hand.free.test", "/etc/files/ca.crt")]
        changed = all(new[name] and new[name] != old[name] for name in old)
        fact("IR06 both are made anew and served, and Traefik runs on", changed and same and now == ["200", "200"], f"{now}, the same process: {same}, handshakes with no certificate meanwhile: {len(lost)}")

    with subtest("the bundle again"):
        shown = serial("app.k8s.test")
        alpha.succeed("systemctl restart k3s-prod-bootstrap-apply.service k3s-prod-ingress-secrets.service")
        client.sleep(5)
        issuer = alpha.succeed(f"{KUBECTL} get gateway -n web ingress-front -o jsonpath='{{.metadata.annotations.cert-manager\\.io/cluster-issuer}}'")
        fact("IR07 a new apply leaves the annotation and the certificate", issuer == "acme" and serial("app.k8s.test") == shown and site("app.k8s.test", "/tmp/acme-root.pem") == "200", issuer)

    hostile_finish()
    print("INGRESS_CERTS_OK")
  '';
}
