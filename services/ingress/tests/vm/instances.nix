# ingress-instances: two instances on one machine that share nothing but
# the machine (specs/ingress.md §3, §6.1; D203).
#
#   gate    instance `open` (192.168.1.3): no rate limit, its metrics are
#           open to one scraper. Instance `strict` (192.168.1.13): a rate
#           limit, short timeouts, metrics on loopback. Both front the
#           same go-httpbin
#   client  several clients: a second IPv4 address, two IPv6 addresses
#           of one /64 and one of another
{lib, ...}: let
  address = {
    open = {
      v4 = "192.168.1.3";
      v6 = "2001:db8:1::3";
    };
    strict = {
      v4 = "192.168.1.13";
      v6 = "2001:db8:1::13";
    };
    client = {
      v4 = "192.168.1.1";
      second = "192.168.1.21";
      scraper = "192.168.1.31";
      v6 = "2001:db8:1::1";
      sameNet = "2001:db8:1::2";
      otherNet = "2001:db8:2::1";
    };
  };
  hosts = ["open.site.test" "strict.site.test"];
  certs = pkgs:
    pkgs.runCommand "ingress-instances-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=site.test' \
        -addext "subjectAltName=${lib.concatMapStringsSep "," (h: "DNS:${h}") hosts}"
    '';
in {
  name = "ingress-instances";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators = lib.genAttrs ["ingress-open-certificate-open.site.test" "ingress-strict-certificate-strict.site.test"] (_: {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/cert.pem "$out/certificate"
          cp ${certs pkgs}/key.pem "$out/key"
        '';
      });
    };
    inventory = {
      machines = {
        client = {};
        gate = {};
      };
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.gate.settings.links.lan = {
            interface = "eth1";
            static = {
              ipv4 = map (a: "${a.v4}/24") [address.open address.strict];
              ipv6 = map (a: "${a.v6}/64") [address.open address.strict];
            };
            ra = false;
          };
        };
        open = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              addresses = {
                ipv4 = [address.open.v4];
                ipv6 = [address.open.v6];
              };
              certificates.default = "var";
              metrics.sources = [address.client.scraper];
            };
            backend.machines.gate.settings.endpoints.open-bin = {
              hostnames = ["open.site.test"];
              port = 8091;
            };
          };
        };
        strict = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              addresses = {
                ipv4 = [address.strict.v4];
                ipv6 = [address.strict.v6];
              };
              portBase = 28000;
              certificates.default = "var";
              limits = {
                # slow to refill: the test counts what `burst` lets through
                rate = {
                  average = 1;
                  period = "10s";
                  burst = 20;
                };
                timeouts = {
                  write = 4;
                  idle = 6;
                };
              };
            };
            backend.machines.gate.settings.endpoints.strict-bin = {
              hostnames = ["strict.site.test"];
              port = 8091;
            };
          };
        };
      };
    };
  };

  nodes = {
    gate = {pkgs, ...}: {
      environment.systemPackages = [pkgs.curl];
      systemd.services.bin = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.go-httpbin} -host 127.0.0.1 -port 8091";
          Restart = "always";
          DynamicUser = true;
        };
      };
    };
    client = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.curl pkgs.openssl];
      networking = {
        hosts = {
          ${address.open.v4} = ["open.site.test"];
          ${address.open.v6} = ["open.site.test"];
          ${address.strict.v4} = ["strict.site.test"];
          ${address.strict.v6} = ["strict.site.test"];
        };
        interfaces.eth1 = {
          ipv4.addresses =
            map (address: {
              inherit address;
              prefixLength = 24;
            })
            [address.client.second address.client.scraper];
          ipv6.addresses =
            map (address: {
              inherit address;
              prefixLength = 64;
            })
            [address.client.v6 address.client.sameNet address.client.otherNet];
        };
      };
    };
  };

  testScript = ''
    from collections import Counter

    GATE = "${address.open.v4}"
    STRICT = "${address.strict.v4}"
    FIRST, SECOND, SCRAPER = "${address.client.v4}", "${address.client.second}", "${address.client.scraper}"
    V6, SAME_NET, OTHER_NET = "${address.client.v6}", "${address.client.sameNet}", "${address.client.otherNet}"


    def many(site, source, count=40):
        """The answers to `count` requests at once from one address."""
        out = client.succeed(f"curl -sZ --max-time 20 --interface {source} -o /dev/null -w '%{{http_code}}\\n' 'https://{site}.site.test/status/200?n=[1-{count}]'")
        return Counter(out.split())


    def one(site, source=FIRST):
        return client.execute(f"curl -s --max-time 10 --interface {source} -o /dev/null -w '%{{http_code}}' https://{site}.site.test/status/200")[1].strip()


    def quiet_for(site):
        """Seconds until a kept connection is closed after one answer; 15 is the end of the look."""
        return int(client.succeed(
            "s=$(date +%s); timeout 15 openssl s_client -quiet -connect " + site + ".site.test:443 -servername " + site + ".site.test "
            "< <(printf 'GET /status/200 HTTP/1.1\\r\\nHost: " + site + ".site.test\\r\\n\\r\\n'; sleep 20 2>/dev/null) >/dev/null 2>&1 || true; echo $(( $(date +%s) - s ))"
        ).strip())


    def pid(instance):
        return gate.succeed(f"systemctl show -p MainPID --value ingress-{instance}").strip()


    start_all()
    for unit in ["ingress-open", "ingress-strict", "bin"]:
        gate.wait_for_unit(f"{unit}.service")
    # each has its own process, so each has to be ready
    for site in ["open", "strict"]:
        client.wait_until_succeeds(f"curl -sf --max-time 5 https://{site}.site.test/get", timeout=90)

    with subtest("a rate limit is the instance's, and per client"):
        first = many("strict", FIRST)
        fact("II01 a client over the burst gets 429, its first requests are served", first["429"] >= 15 and 15 <= first["200"] <= 25, str(dict(first)))
        fact("II02 another client is served meanwhile", one("strict", SECOND) == "200" and one("strict") == "429", "second 200, first 429")
        free = many("open", FIRST)
        fact("II03 the other instance does not limit the same client", dict(free) == {"200": 40}, str(dict(free)))

    with subtest("an IPv6 client is its /64"):
        gate.succeed("ip -6 route add 2001:db8:2::/64 dev eth1")
        many("strict", V6)
        same, other = one("strict", SAME_NET), one("strict", OTHER_NET)
        fact("II04 a second address of the /64 is the same client, another /64 is not", (same, other) == ("429", "200"), f"same {same}, other {other}")

    with subtest("timeouts are the instance's"):
        drip = "/drip?duration=8&numbytes=8&delay=0"
        long = client.execute(f"curl -s --max-time 20 --interface {SCRAPER} https://open.site.test'{drip}' | wc -c")[1].strip()
        cut = client.execute(f"curl -s --max-time 20 --interface {SCRAPER} https://strict.site.test'{drip}' | wc -c")[1].strip()
        fact("II05 an answer longer than the write limit is cut in one instance and whole in the other", long == "8" and int(cut) < 8, f"open {long} of 8, strict {cut} of 8")
        kept, closed = quiet_for("open"), quiet_for("strict")
        fact("II06 a quiet connection is closed after the idle limit in one, kept in the other", kept >= 14 and 5 <= closed <= 9, f"open {kept} s, strict {closed} s")

    with subtest("metrics per instance"):
        def scrape(machine, target, args=""):
            return machine.execute(f"curl -s --max-time 4 {args} http://{target}/metrics")

        mine = scrape(client, f"{GATE}:18091", f"--interface {SCRAPER}")[1]
        strict = scrape(gate, "127.0.0.1:28091")[1]
        fact("II07 each instance counts its own services only", "open-bin" in mine and "strict-bin" not in mine and "strict-bin" in strict and "open-bin" not in strict, f"{len(mine)} and {len(strict)} bytes")
        refused = [scrape(client, f"{GATE}:18091", f"--interface {FIRST}")[0], scrape(client, f"{STRICT}:28091", f"--interface {SCRAPER}")[0]]
        verdict("II08 metrics are closed to others, and to everybody where no scraper is named", 0 not in refused, str(refused))
        control("II08 the named scraper reads them", "traefik_service_requests_total" in mine, "18091")

    with subtest("a bad file of one instance"):
        before = pid("open"), pid("strict")
        gate.succeed("printf 'http: [' > /etc/ingress/strict/zz-bad.yaml && systemctl reload ingress-strict")
        gate.wait_until_succeeds("journalctl -u ingress-strict | grep -i 'zz-bad' >/dev/null", timeout=15)
        both = one("open", SCRAPER), one("strict", SCRAPER)
        fact("II09 it keeps its last good routes, and the other never noticed", both == ("200", "200") and before == (pid("open"), pid("strict")), str(both))
        gate.succeed("rm /etc/ingress/strict/zz-bad.yaml && systemctl reload ingress-strict")

    with subtest("one instance dies"):
        gate.succeed("systemctl stop ingress-strict")
        alone, gone = one("open", SCRAPER), one("strict", SCRAPER)
        fact("II10 with one stopped the other serves", (alone, gone) == ("200", "000") and pid("open") == before[0], f"open {alone}, strict {gone}")
        gate.succeed("systemctl start ingress-strict && systemctl kill -s KILL ingress-strict")
        client.wait_until_succeeds(f"curl -sf --max-time 5 --interface {SCRAPER} https://strict.site.test/get", timeout=30)
        fact("II11 a killed one comes back by itself", pid("strict") != before[1] and pid("open") == before[0], "restarted")

    hostile_finish()
    print("INGRESS_INSTANCES_OK")
  '';
}
