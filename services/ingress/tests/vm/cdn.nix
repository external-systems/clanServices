# ingress-cdn: the client behind a CDN (specs/ingress.md §3.1, §9, §15
# step 10; D187, D194): whom the backend, the rate limit, the dashboard
# and CrowdSec take for the client, and where a ban acts.
#
#   gate    the entry machine, with two instances: `cdn`, reached through
#           the CDN, bans in Traefik; `direct`, bans in the firewall
#   edge    the CDN: nginx, which appends the client's address to
#           X-Forwarded-For and passes on every other header as it came
#   api     CrowdSec's Local API, and the backend (go-httpbin, which
#           answers with the headers it got)
#   client  many clients: every address below is one
#
# `office` may reach the instance `cdn` too, and is no proxy.
{lib, ...}: let
  number = {
    api = 1;
    client = 2;
    edge = 3;
    gate = 4;
  };
  address = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  address6 = lib.mapAttrs (_: n: "2001:db8:1::${toString n}") number;
  direct = "192.168.1.5";
  from = {
    reader = "192.168.1.50";
    scanner = "192.168.1.51";
    forger = "192.168.1.52";
    office = "192.168.1.53";
    hungry = "192.168.1.54";
    byHand = "192.168.1.55";
    late = "192.168.1.56";
    # two addresses of one /64, and one of the next
    six = "2001:db8:50::1";
    sixAgain = "2001:db8:50::beef";
    sixOther = "2001:db8:50:1::1";
  };
  hosts = ["app.site.test" "other.site.test" "traefik.site.test" "direct.site.test"];
  certs = pkgs:
    pkgs.runCommand "ingress-cdn-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=site.test' \
        -addext "subjectAltName=${lib.concatMapStringsSep "," (h: "DNS:${h}") hosts}"
    '';
in {
  name = "ingress-cdn";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators = lib.listToAttrs (map (name:
          lib.nameValuePair "ingress-${
            if name == "direct.site.test"
            then "direct"
            else "cdn"
          }-certificate-${name}" {
            prompts = lib.mkForce {};
            script = lib.mkForce ''
              cp ${certs pkgs}/cert.pem "$out/certificate"
              cp ${certs pkgs}/key.pem "$out/key"
            '';
          })
        hosts);
    };
    inventory = {
      machines = lib.mapAttrs (_: _: {}) number;
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs ["api" "gate"] (name: {
            settings.links.lan = {
              interface = "eth1";
              static.ipv4 = ["${address.${name}}/24"] ++ lib.optional (name == "gate") "${direct}/24";
              static.ipv6 = ["${address6.${name}}/64"];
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
            machines = lib.genAttrs ["api" "gate"] (_: {});
          };
        };
        cdn = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              addresses = {
                ipv4 = [address.gate];
                ipv6 = [address6.gate];
              };
              sources = [address.edge address6.edge from.office];
              trustedProxies = [address.edge address6.edge];
              certificates.default = "var";
              dashboard = {
                enable = true;
                hostname = "traefik.site.test";
                sources = [from.reader];
              };
              limits.rate = {
                average = 10;
                burst = 40;
              };
              crowdsec = {
                localApi = "api";
                remediation = "plugin";
              };
            };
            backend.machines.api.settings.endpoints = {
              app = {
                hostnames = ["app.site.test"];
                port = 8091;
              };
              other = {
                hostnames = ["other.site.test"];
                port = 8091;
              };
            };
          };
        };
        direct = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              portBase = 19000;
              addresses.ipv4 = [direct];
              certificates.default = "var";
              crowdsec.localApi = "api";
            };
            backend.machines.api.settings.endpoints.direct = {
              hostnames = ["direct.site.test"];
              port = 8091;
            };
          };
        };
      };
    };
  };

  nodes = {
    api = {pkgs, ...}: {
      systemd.services.bin = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.go-httpbin} -host 0.0.0.0 -port 8091";
          Restart = "always";
          DynamicUser = true;
        };
      };
    };
    gate = {};
    edge = {
      networking = {
        firewall.enable = false;
        interfaces.eth1.ipv6 = {
          addresses = [
            {
              address = address6.edge;
              prefixLength = 64;
            }
          ];
          routes = [
            {
              address = "2001:db8:50::";
              prefixLength = 63;
            }
          ];
        };
      };
      # by IPv4 to the entry machine on port 80, by IPv6 on port 81
      services.nginx = {
        enable = true;
        commonHttpConfig = "underscores_in_headers on; ignore_invalid_headers off;";
        virtualHosts =
          lib.mapAttrs (_: v: {
            listen = map (addr: {
              inherit addr;
              inherit (v) port;
            }) ["0.0.0.0" "[::]"];
            serverName = "_";
            locations."/" = {
              proxyPass = "https://${v.to}";
              extraConfig = ''
                proxy_set_header Host $host;
                proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
                proxy_ssl_server_name on;
                proxy_ssl_name $host;
              '';
            };
          }) {
            four = {
              port = 80;
              to = address.gate;
            };
            six = {
              port = 81;
              to = "[${address6.gate}]";
            };
          };
      };
    };
    client = {pkgs, ...}: {
      environment.systemPackages = [pkgs.curl];
      networking.interfaces.eth1 = {
        ipv4.addresses =
          map (address: {
            inherit address;
            prefixLength = 24;
          })
          (builtins.filter (a: !(lib.hasInfix ":" a)) (builtins.attrValues from));
        ipv6.addresses =
          map (address: {
            inherit address;
            prefixLength = 64;
          })
          ([address6.client] ++ builtins.filter (lib.hasInfix ":") (builtins.attrValues from));
      };
    };
  };

  testScript = ''
    import json
    import time

    GATE, DIRECT, EDGE, EDGE6 = "${address.gate}", "${direct}", "${address.edge}", "${address6.edge}"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "${lib.toUpper name} = \"${value}\"") from)}
    PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]


    def through(source, port=80):
        """curl of one client to the CDN."""
        to = f"[{EDGE6}]" if ":" in source else EDGE
        return f"curl -s --max-time 6 --interface {source} --connect-to ::{to}:{port}"


    def status(source, host="app.site.test", port=80, args=""):
        return client.execute(f"{through(source, port)} {args} -o /dev/null -w '%{{http_code}}' http://{host}/get")[1].strip()


    def straight(source, host="app.site.test", to=GATE, args=""):
        return client.execute(f"curl -sk --max-time 4 --interface {source} --connect-to ::{to}:443 {args} -o /dev/null -w '%{{http_code}}' https://{host}/get")[1].strip()


    def headers(command):
        """What the backend got."""
        got = json.loads(client.succeed(command))["headers"]
        return {name.lower(): ", ".join(value) for name, value in got.items()}


    def scan(source, args="", host="app.site.test"):
        urls = " ".join(f"-o /dev/null 'http://{host}/{p}'" for p in PATHS)
        client.execute(f"{through(source)} {args} {urls}")


    def wait_status(source, wanted, seconds=60, **how):
        """Seconds until a client gets an answer; None: never."""
        start = time.monotonic()
        while time.monotonic() - start < seconds:
            if status(source, **how) == wanted:
                return round(time.monotonic() - start, 1)
            time.sleep(1)
        return None


    def decisions():
        return gate.succeed("ingress-cscli decisions list -o json")


    start_all()
    api.wait_for_unit("ingress-crowdsec.service")
    for unit in ["ingress-cdn", "ingress-direct", "ingress-crowdsec", "ingress-bouncer"]:
        gate.wait_for_unit(f"{unit}.service")
    gate.succeed("ip -6 route replace 2001:db8:50::/63 dev eth1")
    edge.wait_for_unit("nginx.service")
    for command in [f"{through(READER)} -f http://app.site.test/get", f"{through(SIX, 81)} -f http://app.site.test/get", f"curl -skf --interface {READER} --connect-to ::{DIRECT}:443 https://direct.site.test/get"]:
        client.wait_until_succeeds(command, timeout=90)

    with subtest("who the client is"):
        plain = headers(f"{through(READER)} http://app.site.test/headers")
        fact("IX01 the backend gets the client's address, then the CDN's", plain.get("x-forwarded-for") == f"{READER}, {EDGE}", str({k: v for k, v in plain.items() if k.startswith("x-")}))
        forged = " ".join(f"-H '{name}: {value}'" for name, value in {
            "X-Forwarded-For": "203.0.113.9",
            "X-Real-Ip": "203.0.113.9",
            "X-Forwarded-Host": "evil.test",
            "X-Forwarded-Prefix": "/evil",
            "X-Forwarded-Uri": "/evil",
            "X_Forwarded_For": "203.0.113.9",
            "X.Forwarded.For": "203.0.113.9",
            "X_Real_Ip": "203.0.113.9",
            "X-Own": "kept",
        }.items())
        lied = headers(f"{through(READER)} {forged} http://app.site.test/headers")
        left = {name: value for name, value in lied.items() if name != "x-forwarded-for" and ("203.0.113.9" in value or "evil" in value)}
        verdict("IX02 what a client writes into the forwarded headers does not reach the backend, but in front of its own address", left == {} and lied.get("x-forwarded-for") == f"203.0.113.9, {READER}, {EDGE}", f"{left}, {lied.get('x-forwarded-for')}")
        control("IX02 another header of the client does", lied.get("x-own") == "kept", str(lied.get("x-own")))
        near = headers(f"curl -sk --interface {OFFICE} --connect-to ::{GATE}:443 {forged} https://app.site.test/headers")
        verdict("IX03 who is admitted and no proxy cannot name a client", near.get("x-forwarded-for") == OFFICE, str(near.get("x-forwarded-for")))
        control("IX03 the CDN can", READER in plain.get("x-forwarded-for", ""), "as above")

    with subtest("a scan behind the CDN"):
        before = [status(SCANNER), status(SCANNER, port=81), straight(SCANNER, "direct.site.test", DIRECT)]
        fact("IX04 before it, everybody is served", set(before) == {"200"}, str(before))
        scan(SCANNER)
        took = wait_status(SCANNER, "403")
        fact("IX05 the scanner is banned in Traefik", took is not None, f"after {took} s")
        ways = {
            "the site": status(SCANNER),
            "another site": status(SCANNER, "other.site.test"),
            "the dashboard": status(SCANNER, "traefik.site.test"),
            "by IPv6 to the entry machine": status(SCANNER, port=81),
            "in another client's name": status(SCANNER, args=f"-H 'X-Forwarded-For: {READER}'"),
        }
        verdict("IX06 it gets nothing of the instance", set(ways.values()) == {"403"}, str(ways))
        others = {"the site": status(READER), "another site": status(READER, "other.site.test"), "the dashboard": status(READER, "traefik.site.test"), "by IPv6": status(READER, port=81)}
        control("IX06 another client behind the same CDN is served", others == {"the site": "200", "another site": "200", "the dashboard": "401", "by IPv6": "200"}, str(others))
        time.sleep(6)
        firewall = straight(SCANNER, "direct.site.test", DIRECT)
        fact("IX07 the same ban closes the other instance, in the firewall", firewall == "000", firewall)

    with subtest("nobody can have another banned"):
        scan(FORGER, f"-H 'X-Forwarded-For: {READER}' -H 'X-Real-Ip: {READER}'")
        took = wait_status(FORGER, "403")
        verdict("IX08 a scan in another client's name bans nobody else", status(READER) == "200" and f'"{READER}"' not in decisions(), "the named one is served")
        control("IX08 it bans the one who sent it", took is not None, f"after {took} s")
        urls = " ".join(f"-o /dev/null 'https://app.site.test/{p}'" for p in PATHS)
        for _ in range(2):
            edge.execute(f"curl -sk --max-time 20 --connect-to ::{GATE}:443 {urls}")
        time.sleep(15)
        verdict("IX09 the CDN itself is never banned", f'"{EDGE}"' not in decisions() and status(READER) == "200", "it scanned twice")
        control("IX09 the bans of the others are in the same list", all(f'"{a}"' in decisions() for a in [SCANNER, FORGER]), "both listed")

    with subtest("an IPv6 client is its /64"):
        seen = [status(s) for s in [SIX, SIXAGAIN, SIXOTHER]]
        fact("IX10 before it, all are served", set(seen) == {"200"}, str(seen))
        scan(SIX)
        took = wait_status(SIX, "403")
        again, other = status(SIXAGAIN), status(SIXOTHER)
        verdict("IX11 a new address of the same /64 does not get around a ban", took is not None and again == "403", f"banned after {took} s, then {again}")
        control("IX11 another /64 is served", other == "200", other)

    with subtest("limits are per client, not per CDN"):
        many = client.execute(f"{through(HUNGRY)} -Z --parallel-max 40 -o /dev/null -w '%{{http_code}}\\n' 'http://app.site.test/get?n=[1-120]'")[1].split()
        other = status(READER)
        verdict("IX12 a client over the rate limit gets 429", many.count("429") >= 40, str({code: many.count(code) for code in set(many)}))
        control("IX12 another behind the same CDN is served meanwhile", other == "200", other)
        inside, outside = status(READER, "traefik.site.test"), status(LATE, "traefik.site.test")
        verdict("IX13 the dashboard's sources are clients: another one is refused before the password", outside == "403", outside)
        control("IX13 the one of the list is asked for the password", inside == "401", inside)

    with subtest("bans by hand"):
        gate.succeed(f"ingress-cscli decisions add --ip {BYHAND} --duration 1h --reason test")
        took = wait_status(BYHAND, "403", 30)
        gate.succeed(f"ingress-cscli decisions delete --ip {BYHAND}")
        left = wait_status(BYHAND, "200", 30)
        fact("IX14 a ban by hand acts, and lifting it", took is not None and left is not None, f"after {took} s, gone after {left} s")

    with subtest("Traefik reads its files again"):
        gate.succeed("systemctl reload ingress-cdn.service")
        seen = []
        for _ in range(10):
            seen.append(status(SCANNER))
            time.sleep(0.5)
        fact("IX15 the ban holds through a reload", set(seen) == {"403"}, str(sorted(set(seen))))

    with subtest("the Local API is away"):
        api.succeed("systemctl stop ingress-crowdsec")
        time.sleep(20)
        held, served = status(SCANNER), status(READER)
        verdict("IX16 the bans hold while it is away", held == "403", held)
        control("IX16 everybody else is served", served == "200", served)
        gate.succeed("systemctl restart ingress-cdn.service")
        start = wait_status(READER, "200", 40)
        api.succeed("systemctl start ingress-crowdsec")
        back = wait_status(SCANNER, "403", 60)
        fact("IX17 Traefik starts without it, serves, and has every ban when it is back", start is not None and back is not None, f"serves after {start} s; the ban after {back} s")

    hostile_finish()
    print("INGRESS_CDN_OK")
  '';
}
