# ingress-crowdsec: bans over two entry machines with one Local API
# (specs/ingress.md §9; D187, D195).
#
#   api     no entry machine: CrowdSec's Local API, and the backend of
#           both (go-httpbin)
#   one,    the entry machines of the instances `one` and `two`, each with
#   two     an engine and a firewall bouncer
#   client  many clients: every address below is one. Also a stand-in for
#           CrowdSec's Central API (api.crowdsec.net), off at first
#
# No machine has a way to the internet: the rules are in the closure.
{lib, ...}: let
  number = {
    api = 1;
    client = 2;
    one = 3;
    two = 4;
  };
  address = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  address6 = lib.mapAttrs (_: n: "2001:db8:1::${toString n}") number;
  from = {
    reader = "192.168.1.50";
    scanner = "192.168.1.51";
    forger = "192.168.1.52";
    never = "192.168.1.53";
    away = "192.168.1.54";
    rotated = "192.168.1.55";
    byHand = "192.168.1.56";
    after = "192.168.1.57";
    site = "192.168.1.58";
    # on the community blocklist, with `never`
    listed = "192.168.1.59";
    second = "192.168.1.60";
    third = "192.168.1.61";
    guesser = "192.168.1.62";
    # a public address the location database knows
    located = "8.8.8.8";
    # two addresses of one /64, and one of the next
    six = "2001:db8:50::1";
    sixAgain = "2001:db8:50::beef";
    sixOther = "2001:db8:50:1::1";
  };
  host = "app.site.test";
  certs = pkgs:
    pkgs.runCommand "ingress-crowdsec-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=${host}' \
        -addext "subjectAltName=DNS:${host}"
    '';
  entries = ["one" "two"];
  centralCerts = pkgs:
    pkgs.runCommand "ingress-crowdsec-central-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=api.crowdsec.net' \
        -addext "subjectAltName=DNS:api.crowdsec.net"
    '';
  # The four calls of the real one the engine makes, and a log of all.
  central = pkgs:
    pkgs.writeText "central.py" ''
      import base64, datetime, http.server, json, ssl

      def part(value):
          return base64.urlsafe_b64encode(json.dumps(value).encode()).decode().rstrip("=")

      class Central(http.server.BaseHTTPRequestHandler):
          def answer(self):
              body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
              with open("/tmp/central.log", "a") as log:
                  log.write(f"{self.command} {self.path} {body}\n")
              path, status, reply = self.path.split("?")[0], 200, {"message": "OK"}
              if path == "/v3/watchers/login":
                  end = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)
                  token = ".".join([part({"alg": "HS256", "typ": "JWT"}), part({"exp": int(end.timestamp()), "id": "test"}), "c2ln"])
                  reply = {"code": 200, "expire": end.strftime("%Y-%m-%dT%H:%M:%SZ"), "token": token}
              elif path == "/v3/decisions/stream":
                  decisions = [{"duration": "24h", "value": ip} for ip in ["${from.listed}", "${from.never}"]]
                  reply = {"new": [{"scenario": "crowdsecurity/community-blocklist", "scope": "Ip", "decisions": decisions}], "deleted": [], "links": {"blocklists": []}}
              data = json.dumps(reply).encode()
              self.send_response(status)
              self.send_header("Content-Type", "application/json")
              self.send_header("Content-Length", str(len(data)))
              self.end_headers()
              self.wfile.write(data)

          do_GET = do_POST = do_PUT = do_DELETE = answer

      server = http.server.ThreadingHTTPServer(("", 443), Central)
      context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
      context.load_cert_chain("${centralCerts pkgs}/cert.pem", "${centralCerts pkgs}/key.pem")
      server.socket = context.wrap_socket(server.socket, server_side=True)
      server.serve_forever()
    '';
in {
  name = "ingress-crowdsec";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines = lib.genAttrs entries (name: {pkgs, ...}: {
      clan.core.vars.generators."ingress-${name}-certificate-${host}" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/cert.pem "$out/certificate"
          cp ${certs pkgs}/key.pem "$out/key"
        '';
      };
    });
    inventory = {
      machines = lib.mapAttrs (_: _: {}) number;
      instances =
        {
          lan = {
            module.name = "netif";
            module.input = "self";
            roles.default.machines = lib.genAttrs (["api"] ++ entries) (name: {
              settings.links.lan = {
                interface = "eth1";
                static.ipv4 = ["${address.${name}}/24"];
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
              machines = lib.genAttrs (["api"] ++ entries) (_: {});
            };
          };
        }
        # one instance per machine (D256), with the same site
        // lib.genAttrs entries (name: {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry = {
              settings = {
                certificates.default = "var";
                entryPoints.raw = {
                  port = 7000;
                  protocol = "tcp";
                };
                crowdsec = {
                  localApi = "api";
                  never = [from.never];
                  neverFor.${host} = [from.site];
                  location.enable = true;
                  community = {
                    enable = true;
                    share = true;
                  };
                };
              };
              # SSH on one of the two (D285)
              machines.${name}.settings.crowdsec.ssh.enable = name == "two";
            };
            backend.machines.api.settings.endpoints = {
              app = {
                hostnames = [host];
                port = 8091;
              };
              raw = {
                protocol = "tcp";
                entryPoint = "raw";
                port = 8091;
              };
            };
          };
        });
    };
  };

  nodes =
    {
      api = {pkgs, ...}: {
        security.pki.certificateFiles = ["${centralCerts pkgs}/cert.pem"];
        networking.hosts.${address.client} = ["api.crowdsec.net"];
        systemd.services.bin = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = "${lib.getExe pkgs.go-httpbin} -host 0.0.0.0 -port 8091";
            Restart = "always";
            DynamicUser = true;
          };
        };
      };
      client = {pkgs, ...}: {
        security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
        environment.systemPackages = [pkgs.curlHTTP3 pkgs.netcat];
        # started by the test
        systemd.services.central.serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${central pkgs}";
        networking.firewall.allowedTCPPorts = [443];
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
            (["2001:db8:1::2"] ++ builtins.filter (lib.hasInfix ":") (builtins.attrValues from));
        };
      };
    }
    // lib.genAttrs entries (_: {pkgs, ...}: {
      services.openssh.enable = true;
      environment.systemPackages = [pkgs.curl];
    });

  testScript = ''
    import json
    import time

    ONE, TWO, API = "${address.one}", "${address.two}", "${address.api}"
    ONE6 = "${address6.one}"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "${lib.toUpper name} = \"${value}\"") from)}
    PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]


    def at(target):
        """curl's pin of the site to one entry machine."""
        shown = f"[{target}]" if ":" in target else target
        return " ".join(f"--resolve ${host}:{port}:{shown}" for port in [80, 443])


    def status(source, target, path="/get", args=""):
        """The HTTP status one client gets, or 000."""
        return client.execute(f"curl -s --max-time 4 --interface {source} {at(target)} {args} -o /dev/null -w '%{{http_code}}' 'https://${host}{path}'")[1].strip()


    def scan(source, target, args=""):
        """What a scanner does: files nobody should serve."""
        urls = " ".join(f"-o /dev/null 'https://${host}/{p}'" for p in PATHS)
        client.execute(f"curl -s --max-time 20 --interface {source} {at(target)} {args} {urls}")


    def banned(machine, address):
        family = "6" if ":" in address else "4"
        return machine.execute(f"nft get element inet ingress-bans banned{family} '{{ {address} }}'")[0] == 0


    def wait_ban(machine, address, there=True, timeout=45):
        """Seconds until a ban is in a machine's firewall (or gone); None: never."""
        start = time.monotonic()
        while time.monotonic() - start < timeout:
            if banned(machine, address) == there:
                return round(time.monotonic() - start, 1)
            time.sleep(1)
        return None


    start_all()
    api.wait_for_unit("ingress-crowdsec.service")
    for machine in [one, two]:
        for unit in [f"ingress-{machine.name}", "ingress-crowdsec", "ingress-bans", "ingress-bouncer", "sshd"]:
            machine.wait_for_unit(f"{unit}.service")
    for target in [ONE, TWO]:
        client.wait_until_succeeds(f"curl -sf --max-time 5 {at(target)} https://${host}/get", timeout=90)
    for machine in [one, two]:
        machine.succeed("ip -6 route replace 2001:db8:50::/63 dev eth1")
        machine.succeed("ip route replace ${from.located}/32 dev eth1")
    api.wait_until_succeeds("test $(ingress-cscli bouncers list -o json | grep -c '\"last_pull\": \"2') = 2", timeout=60)

    with subtest("a scan is seen, and banned on both machines"):
        seen = [status(s, t) for s in [SCANNER, READER] for t in [ONE, TWO]]
        fact("IC01 before it, everybody is served", set(seen) == {"200"}, str(seen))
        scan(SCANNER, ONE)
        here, there = wait_ban(one, SCANNER), wait_ban(two, SCANNER)
        fact("IC02 the scanner of one machine is banned on both", here is not None and there is not None, f"after {here} s, on the other {there} s later")
        ways = {
            "https": status(SCANNER, ONE),
            "https, the other machine": status(SCANNER, TWO),
            "http": client.execute(f"curl -s --max-time 4 --interface {SCANNER} -o /dev/null -w '%{{http_code}}' http://{ONE}/")[1].strip(),
            "http/3": status(SCANNER, ONE, args="--http3-only"),
            "layer 4": client.execute(f"curl -s --max-time 4 --interface {SCANNER} -o /dev/null -w '%{{http_code}}' http://{ONE}:7000/get")[1].strip(),
        }
        verdict("IC03 a banned client reaches nothing, on any path", set(ways.values()) == {"000"}, str(ways))
        others = {
            "https": status(READER, ONE),
            "https, the other machine": status(READER, TWO),
            "http": client.execute(f"curl -s --max-time 4 --interface {READER} -o /dev/null -w '%{{http_code}}' http://{ONE}/")[1].strip(),
            "http/3": status(READER, ONE, args="--http3-only"),
            "layer 4": client.execute(f"curl -s --max-time 4 --interface {READER} -o /dev/null -w '%{{http_code}}' http://{ONE}:7000/get")[1].strip(),
        }
        control("IC03 another client reaches all of them", "000" not in others.values(), str(others))
        shell = client.execute(f"sleep 2 | nc -s {SCANNER} -w 3 {ONE} 22")[1]
        fact("IC04 a ban never closes sshd", "SSH-2.0" in shell, shell.strip())

    with subtest("an IPv6 client is its /64"):
        seen = [status(s, ONE6) for s in [SIX, SIXAGAIN, SIXOTHER]]
        fact("IC05 before it, all are served", set(seen) == {"200"}, str(seen))
        scan(SIX, ONE6)
        took = wait_ban(one, "2001:db8:50::")
        same, other = status(SIXAGAIN, ONE6), status(SIXOTHER, ONE6)
        verdict("IC06 a new address of the same /64 does not get around a ban", took is not None and same == "000", f"banned after {took} s, then {same}")
        control("IC06 another /64 is served", other == "200", other)

    with subtest("nobody can have another banned"):
        scan(FORGER, ONE, f"-H 'X-Forwarded-For: {READER}' -H 'X-Real-Ip: {READER}' -H 'Forwarded: for={READER}'")
        took = wait_ban(one, FORGER)
        verdict("IC07 a scan in another client's name bans nobody else", not banned(one, READER) and status(READER, ONE) == "200", "the named one is served")
        control("IC07 it bans the one who sent it", took is not None, f"after {took} s")
        scan(NEVER, ONE)
        scan(NEVER, ONE)
        time.sleep(12)
        fact("IC08 an address of `never` is not banned", not banned(one, NEVER) and status(NEVER, ONE) == "200", "served after two scans")

    with subtest("an address that one site never counts"):
        scan(SITE, ONE)
        scan(SITE, ONE)
        time.sleep(12)
        fact("IC17 its scans of that site do not ban it", not banned(one, SITE) and status(SITE, ONE) == "200", "served after two scans")
        # the same address, asking for a site the list does not name
        scan(SITE, ONE, "-H 'Host: other.site.test'")
        took = wait_ban(one, SITE)
        fact("IC18 a scan of another site does", took is not None, f"after {took} s")

    with subtest("where an address is"):
        scan(LOCATED, ONE)
        took = wait_ban(one, LOCATED)
        alert = one.succeed(f"ingress-cscli alerts list --ip {LOCATED} -o json")
        fact("IC19 the alert names the country and the network", took is not None and '"cn":"US"' in alert.replace(" ", "") and "google" in alert.lower(), alert[:400])
        errors = one.execute("journalctl -u ingress-crowdsec -o cat | grep -i mmdb")[1].strip()
        fact("IC20 the engine opens its location database", errors == "", errors[:200] or "no complaint")

    with subtest("who may talk to the Local API"):
        outside = client.execute(f"curl -s --max-time 4 -o /dev/null http://{API}:17990/v1/decisions")[0]
        inside = one.execute(f"curl -s --max-time 4 -o /dev/null -w '%{{http_code}}' http://{API}:17990/v1/decisions")[1].strip()
        verdict("IC09 only the entry machines reach it, and not without a key", outside != 0 and inside in ["401", "403"], f"outside: curl exit {outside}; an entry machine with no key: {inside}")
        control("IC09 an entry machine with its credentials reads the bans", SCANNER in one.succeed("ingress-cscli decisions list -o json"), "listed")

    with subtest("a deploy of the firewall"):
        one.succeed(
            "rm -f /tmp/gone /tmp/stop; (while [ ! -e /tmp/stop ]; do nft get element inet ingress-bans banned4 '{ "
            + SCANNER
            + " }' >/dev/null 2>/tmp/said || echo missed $(cat /tmp/said) >> /tmp/gone; echo look >> /tmp/looks; done) >/dev/null 2>&1 &"
        )
        one.succeed("systemctl reload nftables && sleep 1 && systemctl restart nftables && sleep 1 && systemctl reload ingress-bans && sleep 1; touch /tmp/stop")
        looks = int(one.succeed("wc -l < /tmp/looks").strip())
        gone = one.execute("wc -l < /tmp/gone 2>/dev/null || echo 0")[1].strip()
        verdict("IC10 the ban holds through a reload and a restart of the firewall", gone == "0" and status(SCANNER, ONE) == "000", f"missing in {gone} of {looks} looks" + (": " + one.execute("sort /tmp/gone | uniq -c")[1].strip() if gone != "0" else ""))
        control("IC10 the look tells a banned address from another", looks > 20 and banned(one, SCANNER) and not banned(one, READER), f"{looks} looks")

    with subtest("bans by hand, from any entry machine"):
        two.succeed(f"ingress-cscli decisions add --ip {BYHAND} --duration 1h --reason test")
        took = wait_ban(one, BYHAND, timeout=20)
        two.succeed(f"ingress-cscli decisions delete --ip {BYHAND}")
        left = wait_ban(one, BYHAND, there=False, timeout=20)
        fact("IC11 a ban made on one machine acts on the other, and so does lifting it", took is not None and left is not None and status(BYHAND, ONE) == "200", f"there after {took} s, gone after {left} s")

    with subtest("the log is rotated"):
        one.succeed("mv /var/log/ingress/one/access.log /var/log/ingress/one/access.log.1 && systemctl kill --signal=USR1 --kill-whom=main ingress-one.service && sleep 3")
        scan(ROTATED, ONE)
        took = wait_ban(one, ROTATED)
        fact("IC12 the engine reads the new log after a rotation", took is not None, f"after {took} s")

    with subtest("the Local API is away"):
        api.succeed("systemctl stop ingress-crowdsec")
        scan(AWAY, ONE)
        time.sleep(20)
        states = [machine.succeed("systemctl is-active ingress-bouncer").strip() for machine in [one, two]]
        verdict("IC13 the bans hold while it is away", {status(SCANNER, t) for t in [ONE, TWO]} == {"000"}, str(states))
        control("IC13 everybody else is served", {status(READER, t) for t in [ONE, TWO]} == {"200"}, "200 twice")
        api.succeed("systemctl start ingress-crowdsec")
        one.wait_until_succeeds("ingress-cscli decisions list -o json >/dev/null", timeout=60)
        scan(AFTER, ONE)
        here, there = wait_ban(one, AFTER, timeout=90), wait_ban(two, AFTER, timeout=30)
        fact("IC14 when it is back, a scan is a ban on both again", here is not None and there is not None, f"after {here} s and {there} s; the scan it missed: {'banned' if banned(one, AWAY) else 'not banned'}")
        fact("IC15 the bans made before it went are still there", banned(one, SCANNER) and banned(two, SCANNER), "both machines")

    with subtest("a machine starts while the Local API is away"):
        api.succeed("systemctl stop ingress-crowdsec")
        two.succeed("systemctl restart ingress-crowdsec ingress-bouncer --no-block; sleep 8")
        serving = status(READER, TWO)
        api.succeed("systemctl start ingress-crowdsec")
        took = wait_ban(two, SCANNER, timeout=60)
        fact("IC16 it serves without it, and fetches every ban when it is back", serving == "200" and took is not None, f"served {serving}, the ban after {took} s")

    with subtest("the community blocklist"):
        login = "/run/ingress-crowdsec/central.yaml"
        without = api.succeed(f"stat -c %s {login}").strip()
        served = [status(LISTED, t) for t in [ONE, TWO]]
        fact("IC21 with the Central API away the engine runs, and every test above passed so", without == "0" and set(served) == {"200"}, f"login of {without} bytes, {served}")
        client.succeed("systemctl start central")
        client.wait_until_succeeds("nc -z ${address.client} 443", timeout=20)
        api.succeed("systemctl start ingress-crowdsec-community.service")
        took = [wait_ban(machine, LISTED, timeout=90) for machine in [one, two]]
        shut = [status(LISTED, t) for t in [ONE, TWO]]
        verdict("IC22 when it is back the engine joins it, and a listed address reaches nothing on either machine", None not in took and set(shut) == {"000"}, f"after {took} s: {shut}")
        spared = [status(s, t) for s in [READER, NEVER] for t in [ONE, TWO]]
        control("IC22 an address not listed is served, and one of `never` that is", set(spared) == {"200"}, str(spared))
        # the engine sends within 17 s
        scan("${from.second}", ONE)
        scan(NEVER, ONE)
        two.succeed(f"ingress-cscli decisions add --ip {BYHAND} --duration 1h --reason test")
        caught = wait_ban(one, "${from.second}")
        time.sleep(25)


        def sent():
            """Every report that reached the stand-in."""
            lines = client.succeed("grep '^POST /v3/signals' /tmp/central.log || true").splitlines()
            return [signal for line in lines for signal in json.loads(line.split(" ", 2)[2])]


        reports = sent()
        about = {report["source"]["value"] for report in reports}
        genuine = [r for r in reports if r["scenario_trust"] == "certified" and len(r["scenario_hash"]) == 64 and r["scenario_version"] not in ["", "?"]]
        fact("IC23 a scan is reported as a genuine rule's: its published hash and version", caught is not None and "${from.second}" in about and len(genuine) == len(reports), str([(r["scenario"], r["scenario_version"], r["scenario_trust"]) for r in reports])[:400])
        verdict("IC25 no report names a ban by hand or an address of `never`, and none says what was asked", not about & {BYHAND, NEVER} and not any(r.get("context") for r in reports) and "htpasswd" not in json.dumps(reports), str(about))
        control("IC25 the reports are there to look at", len(reports) > 0, f"{len(reports)} reports with {sorted(reports[0]) if reports else []}")
        two.succeed(f"ingress-cscli decisions delete --ip {BYHAND}")

        # the same engine with `share` off
        api.succeed(
            "conf=$(systemctl show ingress-crowdsec -p ExecStart --value | grep -oE '/nix/store/[^ ]*ingress-crowdsec.yaml' | head -1); "
            "sed 's/\"sharing\":true/\"sharing\":false/' $conf > /etc/quiet.yaml && ! cmp -s $conf /etc/quiet.yaml && chmod 644 /etc/quiet.yaml && "
            "start=$(systemctl show ingress-crowdsec -p ExecStart --value | sed -E 's/.*argv\\[\\]=([^;]*) ;.*/\\1/') && mkdir -p /run/systemd/system/ingress-crowdsec.service.d && "
            "printf '[Service]\\nExecStart=\\nExecStart=%s\\n' \"$(echo $start | sed s,$conf,/etc/quiet.yaml,)\" > /run/systemd/system/ingress-crowdsec.service.d/quiet.conf && "
            "systemctl daemon-reload && systemctl restart ingress-crowdsec && systemctl show ingress-crowdsec -p ExecStart | grep quiet"
        )
        before = len(sent())
        one.wait_until_succeeds("ingress-cscli decisions list -o json >/dev/null", timeout=60)
        scan("${from.third}", ONE)
        caught = wait_ban(one, "${from.third}", timeout=90)
        time.sleep(25)
        said = client.succeed("cat /tmp/central.log")
        verdict("IC26 with `share` off no address of an attacker is sent", len(sent()) == before and "${from.third}" not in said, f"{before} reports before, {len(sent())} after")
        control("IC26 it was banned meanwhile", caught is not None, f"after {caught} s")
        api.succeed("rm -r /run/systemd/system/ingress-crowdsec.service.d && systemctl daemon-reload")

        client.succeed("systemctl stop central")
        api.succeed("systemctl restart ingress-crowdsec")
        kept = [status(LISTED, t) for t in [ONE, TWO]]
        two.succeed(f"ingress-cscli decisions add --ip {BYHAND} --duration 1h --reason test")
        fact("IC24 a start without it again keeps the list, and new bans act", set(kept) == {"000"} and wait_ban(one, BYHAND, timeout=30) is not None, str(kept))

    with subtest("SSH, on the machine that asks for it"):
        for n in range(12):
            client.execute(f"timeout 10 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o BatchMode=yes -b {GUESSER} guess{n}@{TWO} true")
        here, there = wait_ban(two, GUESSER), wait_ban(one, GUESSER)
        fact("IC27 guesses at sshd as one service are a ban on both machines", here is not None and there is not None and {status(GUESSER, t) for t in [ONE, TWO]} == {"000"}, f"after {here} s, on the other {there} s later")
        ports = [client.execute(f"nc -z -w 3 -s {GUESSER} {t} 22")[0] == 0 for t in [ONE, TWO]]
        fact("IC28 it closes sshd only where the option is on", ports == [True, False], f"reaches port 22 of the one without it, of the one with it: {ports}")

    hostile_finish()
    print("INGRESS_CROWDSEC_OK")
  '';
}
