# ingress-host: Traefik in front of host services, with no Kubernetes
# (specs/ingress.md §15 step 3; D208, D211 to D213).
#
#   gate    role `entry` of two instances:
#             public  192.168.1.3, 2001:db8:1::3: certificates over port
#                     80 (`http`) and one from a clan var
#             wild    192.168.1.13: a wildcard certificate by DNS
#           192.168.1.19 belongs to no instance. Its own backends:
#           go-httpbin (systemd), whoami (systemd, a container on
#           loopback, one that holds its own certificate)
#   back    role `backend`: whoami (systemd, and a container on its LAN
#           address)
#   client  a browser of the LAN; also the ACME issuer (Pebble) and the
#           DNS server (BIND) of the zones site.test and wild.test
#
# Backends: Traefik's whoami says who answered and what it was sent;
# go-httpbin answers slowly and with bodies.
{lib, ...}: let
  number = {
    back = 1;
    client = 2;
    gate = 3;
  };
  address =
    lib.mapAttrs (_: n: {
      v4 = "192.168.1.${toString n}";
      v6 = "2001:db8:1::${toString n}";
    }) (number
      // {
        wild = 13;
        nobody = 19;
        # two more addresses of the client
        admin = 66;
        busy = 67;
      });

  # A private CA, a certificate for the ACME directory, one for the name
  # that takes a clan var, one for the backend with its own TLS.
  certs = pkgs:
    pkgs.runCommand "ingress-host-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out; cd $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes -keyout ca.key -out ca.crt -subj '/CN=ingress-host CA'
      for name in issuer.site.test var.site.test pass.site.test; do
        openssl req -newkey rsa:2048 -nodes -keyout $name.key -out $name.csr -subj "/CN=$name"
        printf 'subjectAltName=DNS:%s' $name > ext
        openssl x509 -req -in $name.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 -extfile ext -out $name.crt
      done
    '';
  # whoami in a container, from nixpkgs: no registry
  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      config.Entrypoint = [(lib.getExe pkgs.whoami)];
    };
  container = pkgs: name: publish: {
    image = "whoami:test";
    imageFile = whoamiImage pkgs;
    cmd = ["--port" "80" "--name" name];
    ports = ["${publish}:80"];
  };
  # What the operator would type. In `clan.machines`: the framework makes
  # the vars from the clan, and does not see `nodes`.
  typed = {pkgs, ...}: let
    files = certs pkgs;
  in {
    clan.core.vars.generators = {
      "ingress-public-certificate-var.site.test" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${files}/var.site.test.crt "$out/certificate"
          cp ${files}/var.site.test.key "$out/key"
        '';
      };
      ingress-public-middleware-admins = {
        prompts = lib.mkForce {};
        runtimeInputs = [pkgs.openssl];
        script = lib.mkForce ''echo "admin:$(openssl passwd -apr1 right)" > "$out/value"'';
      };
      # the password the service would generate, known to the test
      ingress-public-login-admin.runtimeInputs = lib.mkForce [
        pkgs.coreutils
        pkgs.mkpasswd
        (pkgs.writeShellScriptBin "xkcdpass" "echo made-for-the-test")
      ];
      ingress-wild-dns = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''echo "DNSUPDATE_NAMESERVER=${address.client.v4}:53" > "$out/environment"'';
      };
    };
  };
  service = command: {
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      ExecStart = command;
      Restart = "always";
      DynamicUser = true;
    };
  };
in {
  name = "ingress-host";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.gate = typed;
    inventory = {
      machines = {
        gate = {};
        back = {};
        client = {};
      };
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs ["gate" "back"] (name: {
            settings.links.lan = {
              interface = "eth1";
              static = {
                ipv4 =
                  ["${address.${name}.v4}/24"]
                  ++ lib.optionals (name == "gate") ["${address.wild.v4}/24" "${address.nobody.v4}/24"];
                ipv6 = ["${address.${name}.v6}/64"];
              };
              ra = false;
            };
          });
        };
        home = {
          module.name = "site";
          module.input = "self";
          roles.host = {
            settings = {
              kind = "lan";
              links.node = "lan";
            };
            machines = lib.genAttrs ["gate" "back"] (_: {});
          };
        };

        public = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry = {
              machines.gate = {};
              settings = {
                addresses = {
                  ipv4 = [address.gate.v4];
                  ipv6 = [address.gate.v6];
                };
                acme = {
                  email = "admin@site.test";
                  server = "https://issuer.site.test:14000/dir";
                };
                certificates.names."var.site.test" = "var";
                middlewares = {
                  stamp.headers.customRequestHeaders.X-Stamp = "from-nix";
                  login.basicAuth.usersFile = "/run/credentials/ingress-public.service/admins";
                };
                middlewareSecrets = ["admins"];
                logins.staff = {
                  user = "staff";
                  prompt = true;
                };
                dashboard = {
                  enable = true;
                  hostname = "traefik.site.test";
                };
              };
            };
            backend.machines = {
              gate.settings.endpoints = {
                bin = {
                  hostnames = ["app.site.test"];
                  port = 8091;
                };
                # the same site, another service under a path
                files = {
                  hostnames = ["app.site.test"];
                  path = "/files/";
                  port = 8092;
                  middlewares = ["stamp"];
                };
                box = {
                  hostnames = ["box.site.test"];
                  port = 8093;
                };
                late = {
                  hostnames = ["late.site.test"];
                  port = 8092;
                };
                staff = {
                  hostnames = ["staff.site.test"];
                  port = 8092;
                  middlewares = ["staff"];
                };
                private = {
                  hostnames = ["var.site.test"];
                  port = 8092;
                  middlewares = ["login" "stamp"];
                };
                pass = {
                  hostnames = ["pass.site.test"];
                  port = 8094;
                  tls = "passthrough";
                };
                # one backend, two servers: here and on `back`
                pair = {
                  hostnames = ["pair.site.test"];
                  port = 8092;
                  healthPath = "/health";
                };
              };
              back.settings.endpoints = {
                pair = {
                  hostnames = ["pair.site.test"];
                  port = 8081;
                  healthPath = "/health";
                };
                far-box = {
                  hostnames = ["far.site.test"];
                  port = 8082;
                };
              };
            };
          };
        };

        wild = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry = {
              machines.gate = {};
              settings = {
                addresses.ipv4 = [address.wild.v4];
                hostFirewall.sshSources = [address.admin.v6];
                limits.connections = {
                  perSecond = 20;
                  burst = 40;
                };
                portBase = 20000;
                acme = {
                  email = "admin@wild.test";
                  server = "https://issuer.site.test:14000/dir";
                  challenge = "dns";
                  dnsProvider = "dnsupdate";
                };
                certificates.names."*.wild.test" = "acme";
              };
            };
            backend.machines.gate.settings.endpoints.anything = {
              hostnames = ["*.wild.test"];
              port = 8092;
            };
          };
        };
      };
    };
  };

  nodes = {
    gate = {pkgs, ...}: let
      files = certs pkgs;
    in {
      virtualisation = {
        memorySize = 1536;
        cores = 2;
        oci-containers = {
          backend = "docker";
          containers.box = container pkgs "box" "127.0.0.1:8093";
        };
      };
      networking = {
        nameservers = [address.client.v4];
        # as a machine whose own settings open it to everybody
        firewall.allowedUDPPorts = [5353];
      };
      services.openssh.enable = true;
      security.pki.certificateFiles = ["${files}/ca.crt"];
      environment.systemPackages = [pkgs.curl pkgs.netcat];
      systemd.services = {
        bin = service "${lib.getExe pkgs.go-httpbin} -host 127.0.0.1 -port 8091";
        who = service "${lib.getExe pkgs.whoami} --port 8092 --name near";
        own-tls = service "${lib.getExe pkgs.whoami} --port 8094 --name own-tls --cert ${files}/pass.site.test.crt --key ${files}/pass.site.test.key";
      };
      # a deploy that adds a site
      specialisation.more.configuration = {
        environment.etc."ingress/public/added.yaml".text = builtins.toJSON {
          http = {
            routers.added = {
              rule = "Host(`var.site.test`) && PathPrefix(`/added`)";
              # above the machine's own sites (`hostPriority`)
              priority = 1000200000;
              entryPoints = ["websecure"];
              service = "backend-private";
              tls = {};
            };
          };
        };
        systemd.services.ingress-public.reloadTriggers = ["added"];
      };
    };

    back = {pkgs, ...}: {
      virtualisation = {
        memorySize = 1280;
        oci-containers = {
          backend = "docker";
          containers.far = container pkgs "far" "${address.back.v4}:8082";
        };
      };
      environment.systemPackages = [pkgs.curl];
      systemd.services.who = service "${lib.getExe pkgs.whoami} --port 8081 --name far-pair";
    };

    client = {pkgs, ...}: let
      files = certs pkgs;
      zone = name: target: target6:
        pkgs.writeText "${name}.zone" ''
          $TTL 1
          @ IN SOA ns.${name}. admin.${name}. ( 1 60 60 60 1 )
          @ IN NS ns.${name}.
          ns IN A ${address.client.v4}
          issuer IN A ${address.client.v4}
          * IN A ${target}
          ; a site deployed before its DNS points at the entry machine
          late IN A ${address.client.v4}
          ${lib.optionalString (target6 != null) "* IN AAAA ${target6}"}
        '';
    in {
      networking = {
        nameservers = ["127.0.0.1"];
        firewall = {
          allowedTCPPorts = [53 14000];
          allowedUDPPorts = [53];
        };
      };
      security.pki.certificateFiles = ["${files}/ca.crt"];
      environment = {
        systemPackages = [pkgs.curlHTTP3 pkgs.dnsutils pkgs.openssl pkgs.netcat];
        etc."ingress-host/ca.crt".source = "${files}/ca.crt";
      };
      services.bind = {
        enable = true;
        # authoritative only; anyone may update a zone (RFC 2136), as the
        # DNS provider of the challenge
        configFile = pkgs.writeText "named.conf" ''
          options {
            directory "/run/named";
            pid-file "/run/named/named.pid";
            listen-on { any; };
            listen-on-v6 { any; };
            recursion no;
            dnssec-validation no;
          };
          ${lib.concatMapStrings (name: ''
            zone "${name}" {
              type master;
              file "/var/lib/zones/${name}.zone";
              allow-update { any; };
            };
          '') ["site.test" "wild.test"]}
        '';
      };
      systemd = {
        tmpfiles.rules = [
          "d /var/lib/zones 0755 named named - -"
          "C /var/lib/zones/site.test.zone 0644 named named - ${zone "site.test" address.gate.v4 address.gate.v6}"
          "C /var/lib/zones/wild.test.zone 0644 named named - ${zone "wild.test" address.wild.v4 null}"
        ];
        services = {
          bind = {
            after = ["systemd-tmpfiles-setup.service"];
            # the journal of the updated zones
            serviceConfig.ReadWritePaths = ["/var/lib/zones"];
          };
          pebble =
            lib.recursiveUpdate (service "${lib.getExe' pkgs.pebble "pebble"} -strict -dnsserver 127.0.0.1:53 -config ${pkgs.writeText "pebble.json" (builtins.toJSON {
              pebble = {
                listenAddress = "0.0.0.0:14000";
                managementListenAddress = "127.0.0.1:15000";
                certificate = "/run/credentials/pebble.service/crt";
                privateKey = "/run/credentials/pebble.service/key";
                httpPort = 80;
                tlsPort = 443;
              };
            })}") {
              environment = {
                PEBBLE_VA_NOSLEEP = "1";
                PEBBLE_WFE_NONCEREJECT = "0";
              };
              serviceConfig = {
                LoadCredential = ["crt:${files}/issuer.site.test.crt" "key:${files}/issuer.site.test.key"];
              };
            };
        };
      };
    };
  };

  testScript = ''
    import re

    V4 = "${address.gate.v4}"
    V6 = "${address.gate.v6}"
    WILD = "${address.wild.v4}"
    NOBODY = "${address.nobody.v4}"
    BACK = "${address.back.v4}"
    CLIENT = "${address.client.v4}"
    CURL = "curl -sS --max-time 10"

    # the issuer and the DNS first: Traefik orders at its start
    client.start()
    client.wait_for_unit("bind.service")
    client.wait_for_unit("pebble.service")
    client.wait_until_succeeds("dig +short app.site.test @127.0.0.1 | grep . >/dev/null", timeout=60)
    client.wait_until_succeeds("curl -sf --max-time 5 https://issuer.site.test:14000/dir", timeout=60)
    client.succeed("curl -sfk --max-time 5 https://127.0.0.1:15000/roots/0 > /tmp/roots.pem && cat /etc/ssl/certs/ca-certificates.crt >> /tmp/roots.pem")
    back.start()
    gate.start()
    back.wait_for_unit("docker-far.service")
    gate.wait_for_unit("docker-box.service")
    gate.wait_for_unit("ingress-public.service")
    gate.wait_for_unit("ingress-wild.service")


    def get(url, flags=""):
        """An HTTPS answer the client trusts, by name."""
        return client.succeed(f"{CURL} --cacert /tmp/roots.pem {flags} '{url}'")


    def status(url, flags="", machine=client):
        rc, out = machine.execute(f"{CURL} -o /dev/null -w '%{{http_code}}' --cacert /tmp/roots.pem {flags} '{url}' 2>/dev/null")
        return out.strip() if rc == 0 else f"rc={rc}"


    def name_of(body):
        found = re.search(r"^Name: (\S+)", body, re.M)
        return found.group(1) if found else body


    with subtest("certificates: over port 80, by DNS, from a clan var"):
        for host in ["app", "box", "pair", "far"]:
            client.wait_until_succeeds(f"{CURL} -o /dev/null --cacert /tmp/roots.pem https://{host}.site.test/", timeout=60)
        fact("IG01 four names got a certificate over port 80, with no DNS token", True, "app box pair far")
        client.wait_until_succeeds(f"{CURL} -o /dev/null --cacert /tmp/roots.pem https://one.wild.test/", timeout=60)
        names = client.succeed("openssl s_client -connect one.wild.test:443 -servername one.wild.test </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName")
        fact("IG02 one wildcard certificate by DNS serves two names", "DNS:*.wild.test" in names and status("https://two.wild.test/") == "200", names.strip())
        issuer = client.succeed("openssl s_client -connect var.site.test:443 -servername var.site.test </dev/null 2>/dev/null | openssl x509 -noout -issuer")
        fact("IG03 the certificate of a clan var is served", "ingress-host CA" in issuer, issuer.strip())
        verdict("IG04 a name no backend has gets no answer", status("https://other.site.test/", "-k").startswith("rc="), status("https://other.site.test/", "-k"))
        control("IG04 a name a backend has", status("https://app.site.test/get", "-k") == "200", "app.site.test")

    with subtest("each kind of backend answers"):
        fact("IG05 a systemd service on the entry machine", "app.site.test" in get("https://app.site.test/get"), "go-httpbin")
        near = name_of(get("https://box.site.test/"))
        fact("IG06 a container published on loopback", near == "box", near)
        far = name_of(get("https://far.site.test/"))
        fact("IG07 a container on another machine", far == "far", far)
        own = client.succeed(f"{CURL} --cacert /etc/ingress-host/ca.crt https://pass.site.test/")
        fact("IG08 a backend that holds its own certificate, passed through", name_of(own) == "own-tls", name_of(own))

    with subtest("one backend with two servers, and its health check"):
        seen = {name_of(get("https://pair.site.test/")) for _ in range(6)}
        fact("IG09 both servers of a backend answer", seen == {"near", "far-pair"}, str(seen))
        back.succeed("curl -sf -X POST -d 503 http://127.0.0.1:8081/health")
        client.wait_until_succeeds("for i in 1 2 3 4 5 6; do curl -s --max-time 5 --cacert /tmp/roots.pem https://pair.site.test/ | grep 'Name: near' >/dev/null || exit 1; done", timeout=40)
        fact("IG10 an unhealthy server gets no request", True, "near only")
        back.succeed("curl -s -X POST -d 200 http://127.0.0.1:8081/health")

    with subtest("paths and middlewares from Nix"):
        files = get("https://app.site.test/files/x")
        fact("IG11 the longer path of a site is another backend", name_of(files) == "near" and "GET /files/x" in files, name_of(files))
        fact("IG12 a middleware changes the request of its endpoint only", "X-Stamp: from-nix" in files and "X-Stamp" not in get("https://app.site.test/headers"), "stamp")
        verdict("IG13 the login middleware refuses", status("https://var.site.test/") == "401" and status("https://var.site.test/", "-u admin:wrong") == "401", "401")
        control("IG13 the right password, from a secret file", status("https://var.site.test/", "-u admin:right") == "200", "200")

    with subtest("logins the service makes, and the dashboard"):
        # the test framework answers a prompt with this text
        typed = "-u staff:mock-prompt-value-password"
        body = get("https://staff.site.test/", typed)
        verdict("IG24 a login made by the service refuses", status("https://staff.site.test/") == "401" and status("https://staff.site.test/", "-u staff:wrong") == "401", "401")
        control("IG24 the typed password, against its bcrypt hash", name_of(body) == "near", name_of(body))
        fact("IG25 the backend does not see the password", "Authorization" not in body, body)
        paths = ["/", "/dashboard/", "/api/rawdata", "/api/http/routers"]
        refused = {path: status(f"https://traefik.site.test{path}") for path in paths}
        verdict("IG26 the dashboard and its API refuse without the login", set(refused.values()) == {"401"}, str(refused))
        panel = [status(f"https://traefik.site.test{path}", "-u admin:made-for-the-test") for path in ["/dashboard/", "/api/rawdata"]]
        control("IG26 the generated password opens both", panel == ["200", "200"], str(panel))
        gate.succeed("cut -d: -f1 /run/credentials/ingress-public.service/login-admin | grep -x admin >/dev/null")
        kept = gate.execute("grep -rl . /run/secrets /run/secrets.d 2>/dev/null | grep -E 'login-[a-z]+/password'")[1].strip()
        fact("IG27 the machine holds the hash, not the password", kept == "", kept or "none")
        elsewhere = status("https://app.site.test/api/rawdata"), status("https://app.site.test/dashboard/")
        fact("IG28 no other site leads to the API", elsewhere == ("404", "404"), str(elsewhere))

    with subtest("HTTP versions, both families, the client's address"):
        versions = [client.succeed(f"{CURL} -o /dev/null -w '%{{http_version}}' --cacert /tmp/roots.pem {flag} https://app.site.test/get") for flag in ["--http1.1", "--http2", "--http3-only"]]
        fact("IG14 HTTP/1.1, 2 and 3", versions == ["1.1", "2", "3"], str(versions))
        redirect = client.succeed(f"{CURL} -o /dev/null -w '%{{http_code}} %{{redirect_url}}' http://app.site.test/get")
        fact("IG15 plain HTTP is sent to HTTPS, on the public port", redirect in ["301 https://app.site.test/get", "308 https://app.site.test/get"], redirect)
        four = get("https://box.site.test/", "-4 -H 'X-Forwarded-For: 203.0.113.9'")
        six = get("https://box.site.test/", "-6")
        verdict("IG16 a forged client address is not believed", "203.0.113.9" not in four, four)
        control("IG16 the real one is there", f"X-Forwarded-For: {CLIENT}" in four and "X-Forwarded-For: 2001:db8:1::2" in six, six)

    with subtest("only the instance's addresses and ports are open"):
        verdict("IG17 an address of no instance is closed", status("https://app.site.test/get", f"--connect-to ::{NOBODY}:").startswith("rc="), NOBODY)
        control("IG17 the instance's address", status("https://app.site.test/get", f"--connect-to ::{V4}:") == "200", V4)
        verdict("IG18 one instance does not serve the other's names", status("https://app.site.test/get", f"-k --connect-to ::{WILD}:").startswith("rc="), WILD)
        control("IG18 its own", status("https://one.wild.test/", f"--connect-to ::{WILD}:") == "200", WILD)
        own_ports = {port: client.execute(f"curl -s --max-time 3 http://{V4}:{port}/ping")[0] for port in [18000, 18443, 18090, 20443, 8092]}
        verdict("IG19 Traefik's own ports and a backend's are closed", 0 not in own_ports.values() and 52 not in own_ports.values(), str(own_ports))
        control("IG19 the health port answers on loopback", gate.succeed("curl -sf http://127.0.0.1:18090/ping").strip() == "OK", "OK")
        gate.succeed("cp /etc/ssl/certs/ca-certificates.crt /tmp/roots.pem")
        own = status("https://app.site.test/get", "-k", machine=gate)
        fact("IG20 the entry machine reaches its own sites", own == "200", own)

    with subtest("a backend's port is open to the entry machine only"):
        closed = {port: client.execute(f"curl -s --max-time 3 http://{BACK}:{port}/")[0] for port in [8081, 8082]}
        verdict("IG21 another machine reaches neither the service nor the container", 0 not in closed.values(), str(closed))
        control("IG21 the entry machine does", all(name_of(gate.succeed(f"curl -sf --max-time 5 http://{BACK}:{port}/")) == name for port, name in [(8081, "far-pair"), (8082, "far")]), "both")

    with subtest("a deploy that adds a site drops nothing"):
        before = gate.succeed("systemctl show -p MainPID --value ingress-public").strip()
        missing = status("https://var.site.test/added")
        client.succeed("(curl -s --max-time 60 -o /dev/null -w '%{http_code}' --cacert /tmp/roots.pem https://app.site.test/delay/10 > /tmp/long; touch /tmp/long.done) >/dev/null 2>&1 &")
        client.succeed("(while ! test -e /tmp/stop; do curl -s --max-time 5 -o /dev/null -w '%{http_code}\\n' --cacert /tmp/roots.pem https://box.site.test/ || echo lost; done > /tmp/loop; touch /tmp/loop.done) >/dev/null 2>&1 &")
        gate.succeed("/run/current-system/specialisation/more/bin/switch-to-configuration test >&2")
        client.wait_until_succeeds("curl -s --max-time 5 -o /dev/null -w '%{http_code}' --cacert /tmp/roots.pem https://var.site.test/added | grep 200 >/dev/null", timeout=30)
        client.succeed("touch /tmp/stop")
        client.wait_until_succeeds("test -e /tmp/loop.done -a -e /tmp/long.done", timeout=60)
        after = gate.succeed("systemctl show -p MainPID --value ingress-public").strip()
        answers = client.succeed("sort /tmp/loop | uniq -c").strip()
        long = client.succeed("cat /tmp/long")
        fact("IG22 a new site needs a reload: the same process, no request lost, an open one finishes", before == after and missing == "401" and re.fullmatch(r"\d+ 200", answers) is not None and long == "200", f"{answers} | long {long} | pid {before} {after}")

    with subtest("a name whose first order failed"):
        pid = gate.succeed("systemctl show -p MainPID --value ingress-public").strip()
        gate.succeed("journalctl -u ingress-public | grep 'Unable to obtain ACME' | grep late.site.test >/dev/null")
        # Traefik orders a missing name again whenever its configuration
        # changes, also by its own challenge: wait until it rests
        orders = "journalctl -u ingress-public | grep -c 'Obtaining bundled SAN certificate. domains=late.site.test'"
        gate.wait_until_succeeds(f"a=$({orders}); sleep 10; test $a = $({orders})", timeout=90)
        rested = gate.succeed(orders).strip()
        # each certificate that arrives orders the missing name once more,
        # its own failure does not (D258)
        certificates = int(gate.succeed("jq '.acme.Certificates | length' /var/lib/ingress-public/acme.json"))
        fact("IG33 a failed order starts no other", int(rested) <= certificates + 1, f"{rested} orders, {certificates} certificates")
        client.succeed("printf 'server 127.0.0.1\nupdate delete late.site.test A\nupdate add late.site.test 1 A ${address.gate.v4}\nsend\n' | nsupdate")
        # the control: a reload alone orders nothing, Traefik skips an
        # unchanged configuration
        gate.succeed("systemctl reload ingress-public")
        client.sleep(10)
        alone = status("https://late.site.test/", "-4")
        reloaded = gate.succeed(orders).strip()
        gate.succeed("systemctl start ingress-public-acme-retry")
        client.wait_until_succeeds("curl -4 -s --max-time 5 -o /dev/null --cacert /tmp/roots.pem https://late.site.test/", timeout=60)
        same = gate.succeed("systemctl show -p MainPID --value ingress-public").strip() == pid
        fact("IG29 the retry gets it after DNS is right, with no restart; a reload alone does not", alone.startswith("rc=") and rested == reloaded and same, f"reload alone: {alone}, orders {rested} {reloaded}")
        gate.succeed("systemctl start ingress-public-acme-retry && ! test -e /var/lib/ingress-public/retries")
        fact("IG29 with every name served the retry rests", True, "no counter")

    with subtest("the host's own ports"):
        client.succeed("ip addr add ${address.busy.v4}/24 dev eth1 && ip -6 addr add ${address.admin.v6}/64 dev eth1 nodad preferred_lft 0")
        answers = client.succeed("seq 150 | xargs -P150 -I@ curl -s -o /dev/null --cacert /tmp/roots.pem --connect-timeout 1 --max-time 5 --interface ${address.busy.v4} -w '%{http_code}\\n' https://one.wild.test/ || true").split()
        good = answers.count("200")
        verdict("IG30 one client gets so many connections and no more", 0 < good < 130, f"{good} of {len(answers)}")
        control("IG30 the others are not in its way", status("https://one.wild.test/", f"--interface {CLIENT}") == "200", CLIENT)
        # the private networks may always: the strangers come by IPv6
        ssh = {name: client.execute(f"nc -z -w2 -s {name} ${address.gate.v6} 22")[0] == 0 for name in ["${address.client.v6}", "${address.admin.v6}"]}
        verdict("IG31 SSH is shut but for its sources", not ssh["${address.client.v6}"], str(ssh))
        control("IG31 they reach it, and so does the private network", ssh["${address.admin.v6}"] and client.execute(f"nc -z -w2 {V4} 22")[0] == 0, str(ssh))
        client.succeed("echo from-outside | nc -6 -u -w1 ${address.gate.v6} 5353")
        rule = gate.succeed("nft list table inet ingress-host | grep mDNS").strip()
        verdict("IG32 mDNS from outside is dropped, whatever opened it", "packets 0 " not in rule, rule)
        # port 5353 is taken here: the listener has another one
        gate.succeed("nft delete table inet ingress-host && systemd-run --unit=mdns --setenv=PATH=/run/current-system/sw/bin sh -c 'nc -6 -u -l 5354 > /tmp/mdns' && nft add table ip6 open && nft 'add chain ip6 open pre { type nat hook prerouting priority -101; }' && nft add rule ip6 open pre udp dport 5353 redirect to :5354 && nft insert rule inet nixos-fw input udp dport 5354 accept && sleep 1 && systemctl is-active mdns")
        client.succeed("echo without-the-table | nc -6 -u -w1 ${address.gate.v6} 5353")
        control("IG32 without that table it comes in", "without-the-table" in gate.succeed("sleep 1; cat /tmp/mdns"), "")
        gate.succeed("nft delete table ip6 open")
        gate.succeed("systemctl restart nftables.service")

    with subtest("the log"):
        first = gate.succeed("cat /var/log/ingress/public/access.log | head -1")
        fact("IG23 one JSON access log per instance", first.startswith("{") and "ClientHost" in first, first[:200])

    hostile_finish()
    print("INGRESS_HOST_OK")
  '';
}
