# ingress-mtls: an instance as behind a CDN: `sources` in the firewall
# and a client certificate on every HTTPS site (specs/ingress.md §3.1,
# §6.4, §15 step 10; D194, D198, D205).
#
#   alpha     a k3s server
#   gate      the entry machine, with a site of its own
#   client    on the internet, with two addresses per family: one of
#             `sources`, and one that is not
#   provider  the cloud (cloud.nix)
#
# Three kinds of site ask for the certificate in three ways: the entry
# machine's own (Traefik's default TLS options), an IngressRoute (the
# same options, from another provider) and an HTTPRoute (the Gateway).
{lib, ...}: let
  cloud = import ./cloud.nix {
    inherit lib;
    nodes.alpha = 11;
    entries.gate = 21;
  };
  inherit (cloud) public4 public6 client4 client6 names;
  other4 = "192.0.2.66";
  other6 = "2001:db8:c::66";

  # The keys come from fixed text and the dates are fixed, so every build
  # is the same and the CA can be written here. For this test only.
  ca = ''
    -----BEGIN CERTIFICATE-----
    MIIBLzCB4qADAgECAgEBMAUGAytlcDAWMRQwEgYDVQQDDAtvcmlnaW4gcHVsbDAg
    Fw0yNTAxMDEwMDAwMDBaGA8yMDYwMDEwMTAwMDAwMFowFjEUMBIGA1UEAwwLb3Jp
    Z2luIHB1bGwwKjAFBgMrZXADIQBNm1mRDl+okq7noutjjkRKcKGJwiZ9dqI2wECS
    R9fTtaNTMFEwHQYDVR0OBBYEFLmIjDzEefptWWZ07xQq0f8BDB3JMB8GA1UdIwQY
    MBaAFLmIjDzEefptWWZ07xQq0f8BDB3JMA8GA1UdEwEB/wQFMAMBAf8wBQYDK2Vw
    A0EAl91dVSs5jmG8XWKSiF9fkq/tvyQz9BAxXa9QrAr4lqk0IArJaQbmVnxkUqLO
    Jerxjl6EtJErWTCuAj5CjuEeBg==
    -----END CERTIFICATE-----
  '';
  files = pkgs:
    pkgs.runCommand "ingress-mtls-files" {
      nativeBuildInputs = [pkgs.openssl pkgs.xxd];
      expected = pkgs.writeText "ca.crt" ca;
    } ''
      mkdir -p $out
      key() {
        { printf 302e020100300506032b657004220420; printf %s "ingress-mtls test $1" | sha256sum | cut -c1-64; } | tr -d '\n' | xxd -r -p | openssl pkey -inform DER -out $out/$1.key
      }
      dates="-not_before 20250101000000Z -not_after 20600101000000Z"
      authority() {
        key $1
        openssl req -x509 -new -key $out/$1.key -out $out/$1.crt -subj "/CN=$2" -set_serial 1 $dates
      }
      signed() {
        key $1
        openssl req -new -key $out/$1.key -subj "/CN=$3" -addext "subjectAltName=$4" -out $1.csr
        openssl x509 -req -in $1.csr -CA $out/$2.crt -CAkey $out/$2.key -set_serial 2 $dates -copy_extensions copy -out $out/$1.crt
      }
      authority ca "origin pull"
      authority stranger "origin pull"
      authority sites "sites"
      signed client ca "the zone" DNS:client.test
      signed forged stranger "the zone" DNS:client.test
      signed site sites "sites" "DNS:host.site.test,DNS:*.k8s.test,DNS:traefik.site.test"
      diff $expected $out/ca.crt
    '';

  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami];
      config.Entrypoint = ["/bin/whoami"];
    };

  object = apiVersion: kind: name: rest:
    {
      inherit apiVersion kind;
      metadata = {
        inherit name;
        namespace = "web";
      };
    }
    // rest;
  list = items:
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      inherit items;
    };
  httpRoute = name: hostname: listener:
    object "gateway.networking.k8s.io/v1" "HTTPRoute" name {
      spec = {
        parentRefs = [
          {
            name = "ingress-front";
            sectionName = listener;
          }
        ];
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
  ingressRoute = name: hostname: spec:
    object "traefik.io/v1alpha1" "IngressRoute" name {
      spec =
        {
          ingressClassName = "ingress-front";
          entryPoints = ["websecure"];
          routes = [
            {
              kind = "Rule";
              match = "Host(`${hostname}`)";
              services = [
                {
                  name = "app";
                  port = 8080;
                }
              ];
            }
          ];
        }
        // spec;
    };
  ingressRouteTcp = name: tls:
    object "traefik.io/v1alpha1" "IngressRouteTCP" name {
      spec = {
        ingressClassName = "ingress-front";
        entryPoints = ["websecure"];
        routes = [
          {
            match = "HostSNI(`tcp.k8s.test`)";
            services = [
              {
                name = "app";
                port = 8080;
              }
            ];
          }
        ];
        inherit tls;
      };
    };
  workload = list [
    (object "apps/v1" "Deployment" "app" {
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
    (object "v1" "Service" "app" {
      spec = {
        selector.app = "app";
        ports = [{port = 8080;}];
      };
    })
    (httpRoute "gw" "gw.k8s.test" "wild")
    (ingressRoute "crd" "crd.k8s.test" {tls.secretName = "wild-tls";})
    # what a mistake looks like: a route for plain HTTP, and one for port
    # 443 that asks for no TLS
    (httpRoute "plain" "plain.k8s.test" "http")
    (ingressRoute "plain-web" "plain-web.k8s.test" {entryPoints = ["web"];})
    (ingressRoute "plain-secure" "plain-secure.k8s.test" {})
  ];
  # admission: each is `kubectl apply --dry-run=server`
  refused = {
    "an IngressRoute with TLS options of its own" = ingressRoute "x" "x.k8s.test" {
      tls = {
        secretName = "wild-tls";
        options.name = "open";
      };
    };
    "an IngressRouteTCP that passes TLS through" = ingressRouteTcp "x" {passthrough = true;};
    "an IngressRouteTCP with TLS options of its own" = ingressRouteTcp "x" {options.name = "open";};
    "another CA under the same name" = object "v1" "ConfigMap" "ingress-front-client-ca" {data."ca.crt" = "somebody else's";};
  };
  taken = {
    "an IngressRoute" = ingressRoute "x" "x.k8s.test" {tls.secretName = "wild-tls";};
    "an IngressRouteTCP that Traefik ends" = ingressRouteTcp "x" {secretName = "wild-tls";};
    "a ConfigMap of the app" = object "v1" "ConfigMap" "app" {data."ca.crt" = "anything";};
  };
  # JSON patches of the one Gateway
  frontend = "/spec/tls/frontend";
  patches = {
    refused = {
      "without the client's CA" = [
        {
          op = "remove";
          path = "/spec/tls";
        }
      ];
      "with a fallback" = [
        {
          op = "add";
          path = "${frontend}/default/validation/mode";
          value = "AllowInsecureFallback";
        }
      ];
      "with another CA" = [
        {
          op = "replace";
          path = "${frontend}/default/validation/caCertificateRefs/0/name";
          value = "app";
        }
      ];
      "with an exception for its port" = [
        {
          op = "add";
          path = "${frontend}/perPort";
          value = [
            {
              port = 18443;
              tls = {};
            }
          ];
        }
      ];
    };
    taken."with an annotation" = [
      {
        op = "add";
        path = "/metadata/annotations";
        value.note = "x";
      }
    ];
  };
in {
  name = "ingress-mtls";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators."ingress-front-certificate-host.site.test" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${files pkgs}/site.crt $out/certificate
          cp ${files pkgs}/site.key $out/key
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
          roles.server.machines.alpha.settings = {
            clusterInit = true;
            network.site = "cloud";
            cilium.id = 1;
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
              # the pinned set too: the firewall has to take it; and two
              # entries that overlap
              sources = ["set:cloudflare" client4 "${client4}/32" "${client6}/128"];
              clientAuth = {
                mode = "require";
                inherit ca;
              };
              certificates.names."host.site.test" = "var";
              entryPoints.raw.port = 7000;
              gateway.listeners.wild = {
                hostname = "*.k8s.test";
                secret = "wild-tls";
              };
              # its rows are ingress-crowdsec's
              crowdsec.enable = false;
            };
            backend.machines.gate.settings.endpoints = {
              own = {
                hostnames = ["host.site.test"];
                port = 8090;
              };
              raw = {
                protocol = "tcp";
                entryPoint = "raw";
                port = 8090;
              };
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
        systemPackages = [pkgs.kubectl];
        etc = {
          "files".source = files pkgs;
          "workload.json".text = workload;
          "cases.json".text = builtins.toJSON {
            objects = {inherit refused taken;};
            inherit patches;
          };
        };
      };
    };
    gate = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      environment = {
        systemPackages = [pkgs.curl];
        etc.files.source = files pkgs;
      };
      systemd.services.own = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          DynamicUser = true;
          ExecStart = "${lib.getExe pkgs.whoami} --port 8090";
        };
      };
    };
    inherit (cloud) provider;
    client = {pkgs, ...}: {
      imports = [cloud.client];
      environment = {
        systemPackages = [pkgs.openssl];
        etc.files.source = files pkgs;
      };
      systemd.services.second-address = {
        wantedBy = ["multi-user.target"];
        after = ["stand-in-net.service"];
        requires = ["stand-in-net.service"];
        path = [pkgs.iproute2];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ip addr add ${other4}/24 dev eth1
          ip -6 addr add ${other6}/64 dev eth1 nodad preferred_lft 0
        '';
      };
    };
  };

  testScript = ''
    import json

    G4, G6 = "${public4.gate}", "${public6.gate}"
    ADMITTED = {G4: "${client4}", G6: "${client6}"}
    OTHER = {G4: "${other4}", G6: "${other6}"}
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"
    SITES = ["host.site.test", "crd.k8s.test", "gw.k8s.test"]
    WAYS = ["--http1.1", "--http2", "--http3-only"]


    def ask(name, cert="client", way="--http1.1", host=G4, source=None, url=None):
        """The status and curl's exit code of one request."""
        port = "80" if url and url.startswith("http:") and ":443" not in url else "443"
        at = f"[{host}]" if ":" in host else host
        mine = (source or ADMITTED)[host]
        identity = f"--cert /etc/files/{cert}.crt --key /etc/files/{cert}.key" if cert else ""
        code, out = client.execute(
            f"curl -s -o /dev/null --max-time 4 {way} --interface {mine} {identity} --cacert /etc/files/sites.crt"
            f" --resolve {name}:{port}:{at} -w '%{{http_code}}' '{url or f'https://{name}/'}'"
        )
        return f"{out.strip()}/{code}"


    def everywhere(**how):
        """Every site, by every version of HTTP, on both families."""
        return {f"{name} {way} {'v6' if ':' in host else 'v4'}": ask(name, way=way, host=host, **how) for name in SITES for way in WAYS for host in [G4, G6]}


    def refused_all(answers):
        return all(answer.startswith("000/") for answer in answers.values())


    def raw(source, host=G4):
        at = f"[{host}]" if ":" in host else host
        return client.execute(f"curl -s -o /dev/null --max-time 4 --interface {source[host]} -w '%{{http_code}}' http://{at}:7000/")[1].strip()


    def summary(answers):
        return str(sorted(set(answers.values())))


    def odd(answers, wanted):
        return {key: value for key, value in answers.items() if value != wanted}


    provider.start()
    client.start()
    alpha.start()
    gate.start()
    provider.wait_for_unit("stand-in-net.service")
    client.wait_for_unit("second-address.service")
    alpha.wait_for_unit("k3s.service", timeout=600)
    alpha.wait_until_succeeds("systemctl is-active k3s-prod-bootstrap-apply.service", timeout=900)
    gate.wait_for_unit("ingress-front.service")
    alpha.succeed(f"{KUBECTL} create secret tls -n web wild-tls --cert /etc/files/site.crt --key /etc/files/site.key")
    alpha.wait_until_succeeds(f"{KUBECTL} apply -f /etc/workload.json", timeout=120)
    alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n web deployment/app --timeout=5s", timeout=180)

    with subtest("with the certificate, from an admitted address"):
        for _ in range(60):
            if all(ask(name) == "200/0" for name in SITES):
                break
            client.sleep(1)
        good = everywhere()
        fact("IM01 the entry machine's site, an IngressRoute and an HTTPRoute, by HTTP/1.1, 2 and 3, on both families", odd(good, "200/0") == {}, f"{len(good)} ways, otherwise: {odd(good, '200/0')}")

    with subtest("without the right certificate"):
        none = everywhere(cert=None)
        verdict("IM02 no site answers a client without a certificate", refused_all(none), summary(none))
        control("IM02 the same requests with it", odd(good, "200/0") == {}, summary(good))
        forged = everywhere(cert="forged")
        verdict("IM03 nor one with a certificate of another CA of the same name", refused_all(forged), summary(forged))
        control("IM03 the same requests with the right one", odd(good, "200/0") == {}, summary(good))

    with subtest("from another address"):
        outside = everywhere(source=OTHER)
        outside |= {f"port 80 {host}": ask("gw.k8s.test", host=host, source=OTHER, url="http://gw.k8s.test/") for host in [G4, G6]}
        points = [raw(OTHER, host) for host in [G4, G6]]
        verdict("IM04 with the certificate and from an address outside `sources`: nothing, on any port", refused_all(outside) and set(points) == {"000"}, f"{summary(outside)}, port 7000: {points}")
        pings = [client.execute(f"ping -c1 -W3 -I {OTHER[host]} {host}")[0] for host in [G4, G6]]
        inside = [raw(ADMITTED, host) for host in [G4, G6]]
        control("IM04 that address reaches the machine, and port 7000 answers the other one", pings == [0, 0] and inside == ["200", "200"], f"ping {pings}, port 7000: {inside}")

    with subtest("in plain text"):
        plain = {
            "an HTTPRoute of the plain listener": ask("plain.k8s.test", cert=None, url="http://plain.k8s.test/"),
            "an IngressRoute of web": ask("plain-web.k8s.test", cert=None, url="http://plain-web.k8s.test/"),
        } | {f"{name} on port 443": ask(name, cert=None, url=f"http://{name}:443/") for name in ["plain-secure.k8s.test", *SITES]}
        plain |= {"an IngressRoute without tls, by TLS": ask("plain-secure.k8s.test", cert=None)}
        verdict("IM05 no site in plain text, on neither port", all(answer[:3] in ["000", "301", "308", "404", "400"] for answer in plain.values()), str(plain))
        secure = ask("plain-secure.k8s.test")
        control("IM05 the route without `tls` is there, and asks for the certificate", secure == "200/0", secure)

    with subtest("who writes in the namespace"):
        cases = json.loads(alpha.succeed("cat /etc/cases.json"))


        def dry(kind, cases):
            answers = {}
            for name, value in cases.items():
                alpha.succeed(f"cat > /tmp/case.json <<'EOF'\n{json.dumps(value)}\nEOF")
                command = "apply -f /tmp/case.json" if kind == "objects" else "patch gateway -n web ingress-front --type=json --patch-file /tmp/case.json"
                code, out = alpha.execute(f"{KUBECTL} {command} --dry-run=server 2>&1")
                answers[name] = "taken" if code == 0 else ("refused" if "clan-ingress-front-" in out and "denied" in out else out.strip()[:200])
            return answers


        bad = dry("objects", cases["objects"]["refused"]) | dry("patches", cases["patches"]["refused"])
        verdict("IM06 cannot take the certificate away", set(bad.values()) == {"refused"}, str({k: v for k, v in bad.items() if v != "refused"} or f"{len(bad)} refused"))
        fine = dry("objects", cases["objects"]["taken"]) | dry("patches", cases["patches"]["taken"])
        control("IM06 ordinary objects are taken", set(fine.values()) == {"taken"}, str({k: v for k, v in fine.items() if v != "taken"} or f"{len(fine)} taken"))

    with subtest("the CA is deleted"):
        alpha.succeed(f"{KUBECTL} delete configmap -n web ingress-front-client-ca")
        client.sleep(10)
        without = {name: ask(name, cert=None) for name in SITES}
        verdict("IM07 without its CA a Gateway is closed, not open", refused_all(without), str(without))
        host = ask("host.site.test")
        alpha.succeed("systemctl restart k3s-prod-bootstrap-apply.service")
        for _ in range(60):
            if ask("gw.k8s.test") == "200/0":
                break
            client.sleep(1)
        back = ask("gw.k8s.test")
        control("IM07 the entry machine's site did not notice, and the next apply brings the CA back", host == "200/0" and back == "200/0", f"{host}, {back}")

    with subtest("the entry machine itself"):
        own = gate.execute(f"curl -s -o /dev/null --max-time 5 --cert /etc/files/client.crt --key /etc/files/client.key --cacert /etc/files/sites.crt --resolve host.site.test:443:{G4} -w '%{{http_code}}' https://host.site.test/")[1]
        fact("IM08 reaches its public address, which is not in `sources`", own == "200", own)

    hostile_finish()
    print("INGRESS_MTLS_OK")
  '';
}
