# ingress-clusters: two clusters behind one entry machine (specs/ingress.md
# §3.3, §15 step 11; D208, D215).
#
#   provider  the cloud of `ingress-entry`
#   alpha     the only node of the cluster `prod`, in the site `cloud`
#   bravo     the only node of the cluster `test`, in the site `second`: a
#             site has one cluster, and both are on one private network
#   gate      the entry machine, a `host` of the site `cloud`:
#               `front`  the one public IPv4 address, a host site, no cluster
#               `one`    reads `prod`: an IPv6 address of its own, and
#                        behind `front` on IPv4
#               `two`    reads `test`, in the same way
#   client    somewhere on the internet
{lib, ...}: let
  second6 = "2001:db8:21::2";
  front6 = "2001:db8:21::3";
  cloud = import ./cloud.nix {
    inherit lib;
    nodes = {
      alpha = 11;
      bravo = 12;
    };
    entries.gate = 21;
    others.bravo = {
      site = "second";
      id = 2;
    };
    more6.gate = [second6 front6];
  };
  inherit (cloud) private4 public4 public6 client4 client6 names;
  scanner4 = "192.0.2.11";

  certs = pkgs:
    pkgs.runCommand "ingress-clusters-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      make() {
        openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
          -out $out/$1.crt -keyout $out/$1.key -subj "/CN=$1" -addext "subjectAltName=DNS:$2"
      }
      make host host.site.test
      make one '*.one.test'
      make two '*.two.test'
      # of the cluster `test`, under the other one's wildcard
      make guest guest.one.test
      make own own.pass.test
      cat $out/*.crt > $out/all.pem
    '';
  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami];
      config.Entrypoint = ["/bin/whoami"];
    };

  # one app per cluster, which says whose it is
  app = appIn "web";
  appIn = namespace: name: args: extra: [
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        inherit name namespace;
      };
      spec = {
        selector.matchLabels.app = name;
        template = {
          metadata.labels.app = name;
          spec =
            {
              terminationGracePeriodSeconds = 1;
              tolerations = [{operator = "Exists";}];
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
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        inherit name namespace;
      };
      spec = {
        selector.app = name;
        ipFamilyPolicy = "RequireDualStack";
        ports = [{port = 8080;}];
      };
    }
  ];
  route = instance: kind: sectionName: hostname: backend: {
    apiVersion = "gateway.networking.k8s.io/v1";
    inherit kind;
    metadata = {
      name = lib.replaceStrings ["."] ["-"] hostname;
      namespace = "web";
    };
    spec = {
      parentRefs = [
        {
          name = "ingress-${instance}";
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
  list = items:
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      inherit items;
    };
  # a namespace no instance reads
  closed =
    [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata.name = "other";
      }
    ]
    ++ appIn "other" "app" [] {};
  workloads = {
    alpha = list (closed
      ++ app "app" ["--name" "prod"] {}
      ++ [
        (route "one" "HTTPRoute" "wild" "app.one.test" "app")
        # asks for a name the instance of the other cluster has
        (route "one" "HTTPRoute" "http" "app.two.test" "app")
      ]);
    bravo = list (closed
      ++ app "app" ["--name" "test"] {}
      ++ app "own" ["--name" "own" "--cert" "/tls/tls.crt" "--key" "/tls/tls.key"] {
        volumes = [
          {
            name = "tls";
            secret.secretName = "own-tls";
          }
        ];
      }
      ++ [
        (route "two" "HTTPRoute" "wild" "app.two.test" "app")
        (route "two" "HTTPRoute" "guest" "guest.one.test" "app")
        (route "two" "TLSRoute" "own" "own.pass.test" "own")
      ]);
  };
in {
  name = "ingress-clusters";

  clan = {
    directory = ./.;
    test.useContainers = false;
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
      instances = let
        k3s = site: id: machine: {
          module.name = "k3s";
          module.input = "self";
          roles.server = {
            settings = {
              network = {inherit site;};
              cilium = {inherit id;};
            };
            machines.${machine}.settings.clusterInit = true;
          };
        };
        reads = cluster: portBase: address6: listeners: {
          module.name = "ingress";
          module.input = "self";
          roles.entry.machines.gate.settings = {
            inherit cluster portBase;
            scope.namespaces = ["web"];
            addresses.ipv6 = [address6];
            behind.instance = "front";
            http3.enable = false;
            gateway = {inherit listeners;};
          };
        };
      in {
        inherit (cloud.instances) net cloud second;
        prod = k3s "cloud" 1 "alpha";
        test = k3s "second" 2 "bravo";
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              addresses = {
                ipv4 = ["node"];
                ipv6 = [front6];
              };
              certificates.default = "var";
            };
            backend.machines.gate.settings.endpoints.host = {
              hostnames = ["host.site.test"];
              port = 8080;
            };
          };
        };
        one = reads "prod" 28000 public6.gate {
          wild = {
            hostname = "*.one.test";
            secret = "one-tls";
          };
        };
        two = reads "test" 38000 second6 {
          wild = {
            hostname = "*.two.test";
            secret = "two-tls";
          };
          guest = {
            hostname = "guest.one.test";
            secret = "guest-tls";
          };
          own = {
            hostname = "own.pass.test";
            tls = "passthrough";
          };
        };
      };
    };
  };

  nodes = let
    node = name: {pkgs, ...}: {
      services.k3s.images = [(whoamiImage pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.curl];
        etc = {
          certs.source = certs pkgs;
          "workload.json".text = workloads.${name};
        };
      };
    };
  in {
    alpha = node "alpha";
    bravo = node "bravo";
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
    client = {
      pkgs,
      lib,
      ...
    }: {
      imports = [cloud.client];
      environment.etc.certs.source = certs pkgs;
      systemd.services.stand-in-net.script = lib.mkAfter "ip addr add ${scanner4}/24 dev eth1";
    };
  };

  testScript = ''
    G4 = "${public4.gate}"
    FRONT6, ONE6, TWO6 = "${front6}", "${public6.gate}", "${second6}"
    C4, C6, SCANNER = "${client4}", "${client6}", "${scanner4}"
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"
    SITES = {"app.one.test": "prod", "app.two.test": "test", "guest.one.test": "test", "own.pass.test": "own", "host.site.test": "host"}
    PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]


    def site(name, at=G4, args="", sni=""):
        """The status of one request, whose app answered, and as whom it saw the client."""
        shown = f"[{at}]" if ":" in at else at
        out = client.execute(f"curl -s --max-time 5 --cacert /etc/certs/all.pem --connect-to ::{shown}:443 {args} -w '\\n%{{http_code}}' https://{sni or name}/")[1]
        body, _, status = out.rpartition("\n")
        fields = dict(line.split(": ", 1) for line in body.splitlines() if ": " in line)
        return status, fields.get("Name", ""), fields.get("X-Forwarded-For", "")


    def ready(name, at=G4, wanted=None, seconds=90):
        """Waits for a site; its last answer."""
        wanted = wanted or SITES[name]
        got = site(name, at)
        for _ in range(seconds):
            if got[1] == wanted:
                break
            client.sleep(1)
            got = site(name, at)
        return got


    def api(port, token, path="/api/v1/namespaces/web/secrets"):
        """What an instance's token gets at a cluster's API, from the entry machine."""
        return gate.execute(
            "curl -sk -o /dev/null --max-time 5 -w '%{http_code}'"
            + f' -H "Authorization: Bearer $(cat /run/credentials/ingress-{token}.service/cluster-token)"'
            + f" 'https://127.0.0.1:{port}{path}'"
        )[1]


    start_all()
    provider.wait_for_unit("stand-in-net.service")
    client.wait_for_unit("stand-in-net.service")
    for instance in ["front", "one", "two"]:
        gate.wait_for_unit(f"ingress-{instance}.service")
    for machine, cluster, secrets in [(alpha, "prod", ["one"]), (bravo, "test", ["two", "guest", "own"])]:
        machine.wait_for_unit("k3s.service", timeout=600)
        machine.wait_until_succeeds(f"systemctl is-active k3s-{cluster}-bootstrap-apply.service", timeout=900)
        machine.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node --all --timeout=5s", timeout=900)
        for secret in secrets:
            machine.succeed(f"{KUBECTL} create secret tls -n web {secret}-tls --cert /etc/certs/{secret}.crt --key /etc/certs/{secret}.key")
        machine.succeed(f"{KUBECTL} apply -f /etc/workload.json")
        for namespace in ["web", "other"]:
            machine.wait_until_succeeds(f"{KUBECTL} rollout status -n {namespace} deployment/app --timeout=5s", timeout=300)
    bravo.wait_until_succeeds(f"{KUBECTL} rollout status -n web deployment/own --timeout=5s", timeout=300)

    with subtest("an address per cluster"):
        one, two = ready("app.one.test", ONE6), ready("app.two.test", TWO6)
        fact("IK01 each cluster is served on its instance's own address, by its own pods", (one[:2], two[:2]) == (("200", "prod"), ("200", "test")), f"{one} {two}")
        crossed = {"app.two.test at one": site("app.two.test", ONE6), "app.one.test at two": site("app.one.test", TWO6), "host.site.test at one": site("host.site.test", ONE6)}
        verdict("IK02 an instance serves no name of another, though its cluster has a route for it", all(a[1] == "" for a in crossed.values()), str(crossed))
        control("IK02 the same names answer at their own", (two[0], ready("host.site.test", FRONT6)[1]) == ("200", "host"), "200, host")

    with subtest("from every address of the entry machine"):
        def reached(namespace):
            """The answers of each cluster's pod to each address the entry machine may send from."""
            got = {}
            for machine in [alpha, bravo]:
                for pod in machine.succeed(f"{KUBECTL} get pods -n {namespace} -l app=app -o jsonpath='{{.items[*].status.podIPs[*].ip}}'").split():
                    shown = f"[{pod}]" if ":" in pod else pod
                    for source in [ONE6, TWO6, FRONT6] if ":" in pod else ["${private4.gate}"]:
                        got[f"{source} to {machine.name}"] = gate.execute(f"curl -s -o /dev/null --max-time 3 --interface {source} -w '%{{http_code}}' http://{shown}:8080/")[1]
            return got

        inside, outside = reached("web"), reached("other")
        verdict("IK16 no address of the entry machine reaches a pod of a namespace it does not read", len(outside) == 8 and set(outside.values()) == {"000"}, str(outside))
        control("IK16 every one reaches the pods it serves, in both clusters", len(inside) == 8 and set(inside.values()) == {"200"}, str(inside))

    with subtest("two tokens"):
        own = {"one at prod": api(28092, "one"), "two at test": api(38092, "two")}
        swapped = {"two at prod": api(28092, "two"), "one at test": api(38092, "one")}
        verdict("IK03 the token of one cluster is nobody in the other", set(swapped.values()) == {"401"}, str(swapped))
        control("IK03 each reads its own", set(own.values()) == {"200"}, str(own))

    with subtest("one IPv4 address"):
        answers = {name: ready(name) for name in SITES}
        fact("IK04 every site of both clusters and of the machine at one address", all(a[0] == "200" and a[1] == SITES[name] for name, a in answers.items()), str({n: a[:2] for n, a in answers.items()}))
        plain = client.execute(f"curl -s --max-time 5 -o /dev/null -w '%{{http_code}} %{{redirect_url}}' --connect-to ::{G4}:80 http://app.two.test/x")[1]
        fact("IK05 port 80 of it sends every name to HTTPS", plain == "301 https://app.two.test/x" or plain == "308 https://app.two.test/x", plain)
        fact("IK06 an exact name goes before another cluster's wildcard", answers["guest.one.test"][1] == "test" and answers["app.one.test"][1] == "prod", str(answers["guest.one.test"][:2]))
        seen = {name: answers[name][2] for name in ["app.one.test", "app.two.test"]}
        fact("IK07 the pod learns the client's address through both", set(seen.values()) == {C4}, str(seen))
        on6 = site("app.one.test", FRONT6), site("app.one.test", ONE6)
        fact("IK08 on IPv6 too, by the front and without it", [a[1:] for a in on6] == [("prod", C6)] * 2, str(on6))

    with subtest("whose word on the client counts"):
        def forged(at, port=443):
            shown = f"[{at}]" if ":" in at else at
            out = client.execute(f"curl -s --max-time 5 --cacert /etc/certs/all.pem --haproxy-protocol --haproxy-clientip 203.0.113.9 --connect-to ::{shown}:{port} https://app.one.test/")[1]
            return next((line.split(": ", 1)[1] for line in out.splitlines() if line.startswith("X-Forwarded-For: ")), "")

        told = {"at the instance": forged(ONE6), "at the front": forged(G4)}
        verdict("IK09 a client's own PROXY header names nobody", not any("203.0.113.9" in v for v in told.values()), str(told))
        local = gate.execute("curl -sk --max-time 5 --haproxy-protocol --haproxy-clientip 203.0.113.9 --connect-to ::127.0.0.1:28443 https://app.one.test/")[1]
        control("IK09 the entry machine's own does, by loopback", "X-Forwarded-For: 203.0.113.9" in local, "203.0.113.9")
        closed = {f"{at}:{port}": client.execute(f"curl -sk --max-time 4 -o /dev/null --connect-to '::{at}:{port}' https://app.one.test/")[0] for at in [G4, f"[{ONE6}]"] for port in [28443, 38443, 28092, 28080]}
        verdict("IK10 the port the front hands over on is closed to the internet", 0 not in closed.values(), str(closed))
        control("IK10 it is open on the machine", "Name: prod" in local, "prod")

    with subtest("the name in TLS and the name in the request"):
        mixed = {
            "SNI one, Host two": site("app.two.test", sni="app.one.test", args="-H 'Host: app.two.test'"),
            "SNI two, Host one": site("app.one.test", sni="app.two.test", args="-H 'Host: app.one.test'"),
            "SNI one, Host of the machine": site("host.site.test", sni="app.one.test", args="-H 'Host: host.site.test'"),
        }
        verdict("IK11 a request for another instance's name inside a connection gets nothing", all(a[1] == "" for a in mixed.values()), str(mixed))
        same = site("app.one.test", args="-H 'Host: app.one.test'")
        control("IK11 with one name it is served", same[1] == "prod", str(same[:2]))

    with subtest("a scan through the front"):
        def scanned(name="app.two.test"):
            return client.execute(f"curl -s --max-time 4 --interface {SCANNER} --cacert /etc/certs/all.pem --connect-to ::{G4}:443 -o /dev/null -w '%{{http_code}}' https://{name}/")[1]

        before = scanned()
        urls = " ".join(f"-o /dev/null 'https://app.two.test/{p}'" for p in PATHS)
        # whoami answers 200 to everything: ask the name no route has
        client.execute(f"curl -s --max-time 20 --interface {SCANNER} --cacert /etc/certs/all.pem --connect-to ::{G4}:443 " + urls.replace("app.two.test", "none.two.test"))
        for _ in range(45):
            if scanned() == "000":
                break
            client.sleep(1)
        after = {name: scanned(name) for name in ["app.two.test", "app.one.test", "host.site.test"]}
        verdict("IK12 a scan of one cluster's site bans the client, not the front, at every site of the machine", set(after.values()) == {"000"}, str(after))
        control("IK12 it was served before, and others still are", before == "200" and {site(n)[0] for n in SITES} == {"200"}, before)

    with subtest("one cluster away"):
        expect_daemon_abort(r"Leader election lost, shutting down")
        expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
        alpha.succeed("systemctl stop k3s.service")
        gate.wait_until_fails("curl -sk --max-time 3 https://127.0.0.1:28092/readyz", timeout=60)
        gate.succeed("systemctl restart ingress-one.service")
        gone = site("app.one.test")[1]
        others = {n: site(n)[1] for n in SITES if n != "app.one.test"}
        fact("IK13 the other cluster and the machine's site do not notice", gone == "" and all(others[n] == SITES[n] for n in others), f"app.one.test: {gone!r}, {others}")
        alpha.succeed("systemctl start k3s.service")
        fact("IK14 back, its site returns by itself", ready("app.one.test", seconds=240)[1] == "prod", "prod")

    with subtest("the front away"):
        gate.succeed("systemctl stop ingress-front.service")
        down, own = site("app.one.test"), site("app.one.test", ONE6)
        gate.succeed("systemctl start ingress-front.service")
        back = ready("app.two.test")
        fact("IK15 the shared address is down with it, an instance's own is not, and it returns", down[0] == "000" and own[1] == "prod" and back[1] == "test", f"{down[0]}, {own[1]}, {back[1]}")

    hostile_finish()
    print("INGRESS_CLUSTERS_OK")
  '';
}
