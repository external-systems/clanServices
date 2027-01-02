# odoo: two Odoo instances behind an `ingress` instance with CrowdSec, all
# over the clan's tailnet (specs/odoo.md §7; D315, D316).
#
#   head    Headscale
#   gate    `ingress`, role `entry`, with CrowdSec: both sites
#   apps    the Odoo instances `erp` (20) and `shop` (19); a target of
#           `monitoring`
#   mon     the monitoring server
#   other   the owner's own machine: in the tailnet, no role and no tag
#   client  the internet: many addresses, each a client; no tailnet
{lib, ...}: let
  common = import ./common.nix {inherit lib;};
  base = import ../../../../lib/kube-cluster/tests/vm/tailnet-base.nix {
    inherit lib;
    distro = "k3s";
    servers = [];
    workers = [];
    guests = ["apps" "gate" "mon" "other"];
    outsiders = ["client"];
  };
  # by the order of the names: apps, client, gate, head, mon, other
  underlay = {
    apps = "192.168.1.1";
    gate = "192.168.1.3";
  };
  from = {
    person = "192.168.1.50";
    clumsy = "192.168.1.51";
    guesser = "192.168.1.52";
    scanner = "192.168.1.53";
    program = "192.168.1.54";
    forger = "192.168.1.55";
    later = "192.168.1.56";
  };
  # beside Odoo, open to the whole tailnet: what the policy lets through
  open = 7777;
  own = {
    ipv4 = "192.168.90.1";
    ipv6 = "fd00:90::1";
  };
in {
  name = "odoo";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines = {
      gate = common.entryVars;
      apps = common.odooVars;
    };
    inventory = {
      inherit (base.clan.inventory) meta machines;
      instances = {
        inherit (base.clan.inventory.instances) tailnet;
        front = {
          module.name = "ingress";
          module.input = "self";
          roles.entry.machines.gate.settings = {
            tags = ["public"];
            certificates.default = "var";
          };
        };
        erp = {
          module.name = "odoo";
          module.input = "self";
          roles.server.machines.apps.settings = {
            hostname = common.hosts.erp;
            ingress.instance = "front";
          };
        };
        shop = {
          module.name = "odoo";
          module.input = "self";
          roles.server.machines.apps.settings = {
            hostname = common.hosts.shop;
            ingress.tag = "public";
            version = "19";
            port = 8071;
          };
        };
        monitoring = {
          module.name = "monitoring";
          module.input = "self";
          roles = {
            server.machines.mon.settings = {
              scrapeInterval = "5s";
              tailnetAddress = own;
            };
            target.machines.apps = {};
          };
        };
      };
    };
  };

  nodes = {
    inherit (base.nodes) head;
    gate = {pkgs, ...}: {
      imports = [base.nodes.gate];
      environment.systemPackages = [pkgs.curl];
      virtualisation = {
        cores = 2;
        memorySize = 2048;
      };
    };
    apps = {pkgs, ...}: {
      imports = [base.nodes.apps];
      environment.systemPackages = [pkgs.curl];
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [open];
      systemd.services.open = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.python3} -m http.server ${toString open} --bind :: --directory /var/empty";
          DynamicUser = true;
        };
      };
      virtualisation = {
        cores = 4;
        memorySize = 6144;
        diskSize = 8192;
      };
    };
    mon = {pkgs, ...}: {
      imports = [base.nodes.mon];
      environment.systemPackages = [pkgs.curl];
      virtualisation = {
        cores = 2;
        memorySize = 2048;
      };
    };
    other = {pkgs, ...}: {
      imports = [base.nodes.other];
      environment.systemPackages = [pkgs.curl];
    };
    client = {
      imports = [common.client];
      networking = {
        hosts.${underlay.gate} = lib.attrValues common.hosts;
        interfaces.eth1.ipv4.addresses = lib.mkAfter (map (address: {
          inherit address;
          prefixLength = 24;
        }) (lib.attrValues from));
      };
    };
  };

  testScript =
    base.script
    + common.script "client"
    + ''
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "${lib.toUpper name} = \"${value}\"") from)}
      PORTS = [8069, 8070, 8071, 8072]
      PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]
      WRONG = "not-the-password"


      def reached(machine, address, ports=PORTS):
          """The ports that take a connection."""
          return [port for port in ports if opens(machine, address, port)]


      def status(source, host, path="/web/login"):
          return client.execute(f"curl -s --max-time 8 --interface {source} -o /dev/null -w '%{{http_code}}' 'https://{host}{path}'")[1].strip()


      def banned(address):
          return gate.execute(f"nft get element inet ingress-bans banned4 '{{ {address} }}'")[0] == 0


      def wait_ban(address, limit=45):
          """Seconds until the ban is in the firewall; None: never."""
          started = time.monotonic()
          while time.monotonic() - started < limit:
              if banned(address):
                  return round(time.monotonic() - started, 1)
              time.sleep(1)
          return None


      def journal(pattern):
          return apps.execute(f"journalctl -b -u odoo-erp -u odoo-shop -o cat --no-pager | grep -F -- '{pattern}' | tail -n 3")[1].strip()


      def metric(expression):
          """What Prometheus answers: {instance of Odoo: value}."""
          answer = json.loads(mon.succeed(f"curl -s -G --data-urlencode 'query={expression}' http://${own.ipv4}:9090/api/v1/query"))
          return {sample["metric"].get("odoo"): float(sample["value"][1]) for sample in answer["data"]["result"]}


      def wait_metric(expression, wanted, limit=120):
          started = time.monotonic()
          while (seen := metric(expression)) != wanted and time.monotonic() - started < limit:
              time.sleep(3)
          return seen


      with subtest("the machines join the tailnet"):
          at = {}
          for name, machine in [("apps", apps), ("gate", gate), ("mon", mon)]:
              at[name] = join(machine, key_of(name))
          at["other"] = join(other, head.succeed("headscale auth keys create tailnet --expiry 1h").strip())
          gate.wait_for_unit("ingress-front.service")
          gate.wait_for_unit("ingress-bouncer.service")

      with subtest("both databases are made, and both sites answer through the entry machine"):
          with state_dump_on_failure([gate, apps], ["journalctl -b -u odoo-erp -u odoo-shop --no-pager | tail -n 60", "tailscale status"]):
              took = {host: serves(host) for host in [ERP, SHOP]}
          fact("OD01 two instances, 20 and 19, each at its own name with HTTPS", set(took) == {ERP, SHOP}, f"seconds: {took}")
          kept = apps.execute("find -L /run/secrets /etc/secrets -name admin-password 2>/dev/null")[1].strip()
          fact("OD02 the machine holds the hash of the admin's password, not the password", kept == "", kept or "none")

      with subtest("only the entry machine reaches Odoo's ports"):
          # the websocket process starts some seconds after the other
          for port in PORTS:
              apps.wait_for_open_port(port, timeout=120)
          from_gate = {address: reached(gate, address) for address in at["apps"]}
          control("OD03/OD04/OD05 the entry machine reaches all of them, over both families", all(found == PORTS for found in from_gate.values()), str(from_gate))
          beside = {address: reached(other, address, [${toString open}]) for address in at["apps"]}
          control("OD03 the policy lets the owner's machine through to this one", all(beside.values()), str(beside))
          from_other = {address: reached(other, address) for address in at["apps"]}
          verdict("OD03 the owner's own machine, which the policy lets reach all, does not", not any(from_other.values()), str(from_other))
          from_mon = {address: reached(mon, address) for address in at["apps"]}
          verdict("OD04 nor does a machine of the clan with another role", not any(from_mon.values()), str(from_mon))
          from_client = reached(client, "${underlay.apps}")
          verdict("OD05 nor does the underlay", not from_client, str(from_client))

      with subtest("signing in"):
          right = act(PERSON, ERP, "login", "admin", ERP_PASSWORD)
          shop = act(PERSON, SHOP, "login", "admin", SHOP_PASSWORD)
          control("OD06 each password of the clan vars signs in at its own site", right["user"] == "admin" and shop["user"] == "admin" and right["statuses"][0] in (302, 303), f"{right} {shop}")
          crossed = act(LATER, SHOP, "login", "admin", ERP_PASSWORD)
          verdict("OD06 the password of one instance is none at the other", crossed["user"] is None, str(crossed))
          fact("OD07 a contact made in one database", act(PERSON, ERP, "create", "only-in-erp") not in (None, False), "made")
          records = {host: act(PERSON, host, "find", "only-in-erp") for host in [ERP, SHOP]}
          fact("OD08 is in that one only", records == {ERP: 1, SHOP: 0}, str(records))
          opened = {host: act(PERSON, host, "socket") for host in [ERP, SHOP]}
          fact("OD09 the websocket opens through the entry machine and carries messages both ways", all(answer == {"status": 101, "pong": "still there"} for answer in opened.values()), str(opened))

      with subtest("the client's address"):
          act(FORGER, ERP, "login", "forged", WRONG, headers={"X-Forwarded-For": "203.0.113.9", "X-Real-Ip": "203.0.113.9", "Forwarded": "for=203.0.113.9"})
          line = journal("login:forged")
          verdict("OD10 a claimed address is not taken", "203.0.113.9" not in line, line)
          control("OD10 Odoo records where the request came from", FORGER in line, line)

      with subtest("the database manager is closed"):
          tried = {}
          for master in ["admin", ""]:
              for host, name in [(ERP, "odoo-erp"), (SHOP, "odoo-shop")]:
                  tried[(host, master)] = client.succeed(f"curl -s --max-time 30 --interface {PERSON} -o /tmp/dump -w '%{{http_code}} %{{content_type}}' -F master_pwd={master} -F name={name} -F backup_format=zip https://{host}/web/database/backup").strip()
          got = client.succeed("head -c 2 /tmp/dump")
          verdict("OD11 nobody downloads a database, with Odoo's default master password or none", got != "PK" and not any("octet-stream" in answer or "zip" in answer for answer in tried.values()), str(tried))
          pages = {host: client.succeed(f"curl -s --max-time 30 --interface {PERSON} https://{host}/web/database/manager") for host in [ERP, SHOP]}
          control("OD11 its page is there, and says it is disabled", all("disabled by the administrator" in page for page in pages.values()), "both")

      with subtest("the metrics reach the monitoring server"):
          up = wait_metric("clan_odoo_up", {"erp": 1.0, "shop": 1.0})
          fact("OD12 the monitoring server sees both instances up", up == {"erp": 1.0, "shop": 1.0}, str(up))
          names = ["clan_odoo_info", "clan_odoo_health_seconds", "clan_odoo_database_bytes", "clan_odoo_files_bytes", "clan_odoo_users", "clan_odoo_failing_jobs", "clan_odoo_memory_bytes", "clan_odoo_restarts_total", "clan_odoo_probe_timestamp_seconds"]
          values = {name: metric(name) for name in names}
          fact("OD13 every metric has a value for each", all(set(found) == {"erp", "shop"} for found in values.values()), str(values))
          apps.succeed("systemctl stop odoo-shop.service")
          down = wait_metric("clan_odoo_up", {"erp": 1.0, "shop": 0.0})
          fact("OD14 a stopped one is down, and the other is not", down == {"erp": 1.0, "shop": 0.0} and status(PERSON, ERP) == "200", str(down))
          pending = wait_metric('sum by (odoo) (ALERTS{alertname="OdooDown"})', {"shop": 1.0})
          fact("OD15 the alert for it is pending, for that one only", pending == {"shop": 1.0}, str(pending))
          apps.succeed("systemctl start --no-block odoo-shop.service")
          serves(SHOP)

      with subtest("guessing a password at the form"):
          few = act(CLUMSY, ERP, "login", "admin", WRONG, "4")
          guesses = act(GUESSER, ERP, "login", "admin", WRONG, "25")
          took = wait_ban(GUESSER)
          shut = [status(GUESSER, host) for host in [ERP, SHOP]]
          verdict("OD16 who keeps guessing is banned, from every site of the entry machine", took is not None and set(shut) == {"000"}, f"{guesses}; after {took} s: {shut}")
          fine = [status(source, ERP) for source in [PERSON, CLUMSY]]
          control("OD16 who was wrong four times is not, nor is anybody else", set(few["statuses"]) == {200} and not banned(CLUMSY) and set(fine) == {"200"}, f"{few} {fine}")
          reason = gate.succeed(f"ingress-cscli decisions list --ip {GUESSER} -o json")
          fact("OD17 the ban names the site", "failed-login-${common.hosts.erp}" in reason, reason[:300])
          often = act(PERSON, ERP, "login", "admin", ERP_PASSWORD, "15")
          time.sleep(15)
          fact("OD18 many right passwords are no guessing", set(often["statuses"]) <= {302, 303} and not banned(PERSON), str(often))

      with subtest("guessing a password as a program"):
          tries = 40
          act(PROGRAM, ERP, "rpc", "admin", WRONG, "odoo-erp", str(tries))
          said = apps.succeed(f"journalctl -b -u odoo-erp -o cat --no-pager | grep -F {PROGRAM}")
          # an ignored attempt is logged as a failed one too
          failed, ignored = said.count(f"Login failed for login:admin from {PROGRAM}"), said.count(f"Login attempt ignored for {PROGRAM}")
          # each of the two workers counts for itself: ten, and one more when
          # a minute has passed
          verdict("OD19 of many guesses Odoo looks at a few, and ignores the rest", failed == tries and ignored > 0 and failed - ignored <= 24, f"{failed} guesses: {failed - ignored} checked, {ignored} ignored")
          other_way = act(LATER, ERP, "rpc", "admin", ERP_PASSWORD, "odoo-erp")
          control("OD19 the same call from another address signs in", isinstance(other_way["uid"], int) and other_way["uid"] > 0, str(other_way))

      with subtest("a scanner"):
          urls = " ".join(f"-o /dev/null 'https://{ERP}/{path}'" for path in PATHS)
          client.execute(f"curl -s --max-time 30 --interface {SCANNER} {urls}")
          took = wait_ban(SCANNER)
          shut = [status(SCANNER, host) for host in [ERP, SHOP]]
          verdict("OD20 a scan of one site is a ban from both", took is not None and set(shut) == {"000"}, f"after {took} s: {shut}")
          fine = [status(PERSON, host) for host in [ERP, SHOP]]
          control("OD20 another client is served", set(fine) == {"200"}, str(fine))

      with subtest("the gate survives a deploy of the firewall and a reboot, and so does the data"):
          def judge(when):
              closed = {name: reached(machine, at["apps"][0]) for name, machine in [("other", other), ("mon", mon)]}
              verdict(f"OD21 after {when} the ports are still the entry machine's only", not any(closed.values()), str(closed))
              passed = [status(PERSON, host) for host in [ERP, SHOP]]
              control(f"OD21 after {when} the entry machine reaches them", set(passed) == {"200"}, str(passed))

          apps.succeed("systemctl reload nftables.service")
          judge("a reload")
          apps.succeed("systemctl restart nftables.service")
          judge("a restart")
          scan_before_stop(apps)
          apps.shutdown()
          apps.start()
          took = {host: serves(host, 600) for host in [ERP, SHOP]}
          judge("a reboot")
          act(PERSON, ERP, "login", "admin", ERP_PASSWORD)
          found = act(PERSON, ERP, "find", "only-in-erp")
          fact("OD22 a reboot keeps the data", found == 1, f"{found}; seconds: {took}")

      hostile_finish()
      print("ODOO_OK")
    '';
}
