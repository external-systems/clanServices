# odoo-single: the entry and both series on one machine, and the life of a
# database (specs/odoo.md §7; D316).
#
#   box     `ingress` and the instances `erp` (20) and `shop` (19)
#   client  a browser
{lib, ...}: let
  common = import ./common.nix {inherit lib;};
  own = {
    box = "192.168.1.1";
    client = "192.168.1.2";
  };
  instance = name: settings: {
    module.name = "odoo";
    module.input = "self";
    roles.server.machines.box.settings =
      {
        hostname = common.hosts.${name};
        ingress.instance = "front";
      }
      // settings;
  };
in {
  name = "odoo-single";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.box = {imports = [common.entryVars common.odooVars];};
    inventory = {
      machines = {
        box = {};
        client = {};
      };
      instances = {
        front = {
          module.name = "ingress";
          module.input = "self";
          roles.entry.machines.box.settings.certificates.default = "var";
        };
        erp = instance "erp" {neutralize = true;};
        shop = instance "shop" {
          version = "19";
          port = 8071;
          modules = ["contacts"];
        };
      };
    };
  };

  nodes = {
    box = {pkgs, ...}: {
      environment.systemPackages = [pkgs.curl pkgs.jq];
      virtualisation = {
        cores = 4;
        memorySize = 6144;
        diskSize = 8192;
      };
    };
    client = {
      imports = [common.client];
      networking.hosts.${own.box} = lib.attrValues common.hosts;
    };
  };

  testScript =
    "import json\n"
    + common.script "client"
    + ''
      HERE = "${own.client}"


      def sql(name, query):
          return box.succeed(f"runuser -u odoo-{name} -- psql -qtA -d odoo-{name} -c \"{query}\"").strip()


      def journal_of(name, lines=40):
          return box.execute(f"journalctl -b -u odoo-{name} -o cat --no-pager | tail -n {lines}")[1]


      start_all()
      with subtest("both sites answer"):
          with state_dump_on_failure([box], ["journalctl -b -u odoo-erp -u odoo-shop --no-pager | tail -n 60"]):
              took = {host: serves(host) for host in [ERP, SHOP]}
          signed = [act(HERE, ERP, "login", "admin", ERP_PASSWORD)["user"], act(HERE, SHOP, "login", "admin", SHOP_PASSWORD)["user"]]
          fact("OS01 entry and two instances on one machine", signed == ["admin", "admin"], f"{signed}, seconds: {took}")
          act(HERE, ERP, "create", "kept-in-erp")
          act(HERE, SHOP, "create", "kept-in-shop")

      with subtest("the ports are on loopback"):
          ports = [8069, 8070, 8071, 8072]
          outside = [port for port in ports if client.execute(f"curl -s -m 4 -o /dev/null http://${own.box}:{port}/")[0] == 0]
          inside = [port for port in ports if box.execute(f"curl -s -m 10 -o /dev/null http://127.0.0.1:{port}/")[0] == 0]
          own_address = [port for port in ports if box.execute(f"curl -s -m 4 -o /dev/null http://${own.box}:{port}/")[0] == 0]
          verdict("OS02 nobody reaches them but this machine, and only on loopback", not outside and not own_address, f"{outside} {own_address}")
          control("OS02 there all four answer", inside == ports, str(inside))

      with subtest("the instances do not read one another"):
          tried = {
              "files": box.execute("runuser -u odoo-shop -- ls /var/lib/odoo-erp 2>&1"),
              "configuration": box.execute("runuser -u odoo-shop -- cat /run/odoo-erp/odoo.cfg 2>&1"),
              "database": box.execute("runuser -u odoo-shop -- psql -d odoo-erp -qtA -c 'SELECT count(*) FROM res_users' 2>&1"),
          }
          verdict("OS03 one instance's user reads neither files, configuration nor records of the other", all(code != 0 for code, _ in tried.values()), str(list(tried)))
          allowed = [box.execute("runuser -u odoo-erp -- ls /var/lib/odoo-erp")[0], box.execute("runuser -u odoo-erp -- test -r /run/odoo-erp/odoo.cfg")[0], box.execute("runuser -u odoo-erp -- psql -d odoo-erp -qtA -c 'SELECT count(*) FROM res_users'")[0]]
          control("OS03 its own user does", allowed == [0, 0, 0], str(allowed))

      with subtest("neutralized, and links of its own name"):
          base_url = {name: sql(name, "SELECT value FROM ir_config_parameter WHERE key = 'web.base.url'") for name in ["erp", "shop"]}
          fact("OS04 links begin with the site's name", base_url == {"erp": f"https://{ERP}", "shop": f"https://{SHOP}"}, str(base_url))
          flags = {name: sql(name, "SELECT count(*) FROM ir_config_parameter WHERE key = 'database.is_neutralized'") for name in ["erp", "shop"]}
          fact("OS05 only the one that asks for it is neutralized", flags == {"erp": "1", "shop": "0"}, str(flags))

      with subtest("a password changed in Odoo stays"):
          box.succeed("runuser -u odoo-erp -- psql -qtA -d odoo-erp -c \"UPDATE res_users SET password = 'by-hand' WHERE login = 'admin'\"")
          box.succeed("systemctl restart odoo-erp.service", timeout=600)
          serves(ERP)
          verdict("OS06 the password of the clan var does not come back at a restart", act(HERE, ERP, "login", "admin", ERP_PASSWORD)["user"] is None, "refused")
          control("OS06 the one set in Odoo signs in", act(HERE, ERP, "login", "admin", "by-hand")["user"] == "admin", "admin")

      with subtest("a backup and a restore, as the clan's backup services do them"):
          box.succeed("pre-backup-odoo-erp >&2", timeout=300)
          box.succeed("rm -rf /tmp/files && cp -a /var/lib/odoo-erp /tmp/files")
          act(HERE, ERP, "create", "after-the-backup")
          control("OS07 before the restore the later contact is there", act(HERE, ERP, "find", "after-the-backup") == 1, "1")
          box.succeed("systemctl stop odoo-erp.service && find /var/lib/odoo-erp -mindepth 1 -delete && cp -a /tmp/files/. /var/lib/odoo-erp/")
          box.succeed("post-restore-odoo-erp >&2", timeout=600)
          serves(ERP)
          act(HERE, ERP, "login", "admin", "by-hand")
          seen = {name: act(HERE, ERP, "find", name) for name in ["kept-in-erp", "after-the-backup"]}
          fact("OS08 a restore brings back what was saved", seen["kept-in-erp"] == 1, str(seen))
          verdict("OS07 and nothing later", seen["after-the-backup"] == 0, str(seen))

      with subtest("a worker that dies, and the whole server"):
          box.succeed("systemctl kill --signal=KILL --kill-whom=main odoo-erp.service")
          took = serves(ERP)
          fact("OS09 a killed server comes back by itself", box.succeed("systemctl show -P NRestarts odoo-erp.service").strip() == "1", f"after {took} s")

      # what the start compares is what it wrote after the last one: each of
      # these makes the two differ, as a deploy does
      def restart_shop(change):
          box.succeed(f"systemctl stop odoo-shop.service; {change}", timeout=300)
          box.succeed("systemctl reset-failed odoo-shop.service 2>/dev/null; systemctl start odoo-shop.service", timeout=900)
          return serves(SHOP)

      with subtest("an app added later"):
          state = "SELECT state FROM ir_module_module WHERE name = 'contacts'"
          first = sql("shop", state)
          box.succeed("systemctl stop odoo-shop.service")
          sql("shop", "UPDATE ir_module_module SET state = 'uninstalled' WHERE name = 'contacts'")
          before = sql("shop", state)
          took = restart_shop(": > /var/lib/odoo-shop/.modules")
          after = sql("shop", state)
          act(HERE, SHOP, "login", "admin", SHOP_PASSWORD)
          kept = act(HERE, SHOP, "find", "kept-in-shop")
          fact("OS10 it is installed, and the data stays", (first, before, after, kept) == ("installed", "uninstalled", "installed", 1), f"{first} {before} {after} {kept}, after {took} s")

      with subtest("another build of the same series"):
          took = restart_shop("printf %s /nix/store/an-older-build > /var/lib/odoo-shop/.package")
          said = "updating every module" in journal_of("shop", 400)
          kept = act(HERE, SHOP, "find", "kept-in-shop")
          fact("OS15 every module is updated, and the data stays", said and kept == 1, f"{said} {kept}, after {took} s")

      with subtest("another series"):
          version = sql("shop", "SELECT latest_version FROM ir_module_module WHERE name = 'base'")
          box.succeed("systemctl stop odoo-shop.service")
          sql("shop", "UPDATE ir_module_module SET latest_version = '18.0.1.3' WHERE name = 'base'")
          box.execute("systemctl start odoo-shop.service", timeout=120)
          refused = "cannot change its series here" in journal_of("shop", 200)
          code, _ = client.execute(f"curl -sf --max-time 10 https://{SHOP}/web/health")
          people = sql("shop", "SELECT count(*) FROM res_partner WHERE name = 'kept-in-shop'")
          verdict("OS11 the server refuses a database of another series and changes nothing", refused and code != 0 and people == "1", f"curl {code}, {people}")
          served = client.execute(f"curl -sf --max-time 10 https://{ERP}/web/health")[0]
          fact("OS12 the other instance goes on", served == 0, str(served))
          box.succeed("systemctl stop odoo-shop.service")
          sql("shop", f"UPDATE ir_module_module SET latest_version = '{version}' WHERE name = 'base'")
          restart_shop("true")
          control("OS11 with its own series it serves the same data", act(HERE, SHOP, "find", "kept-in-shop") == 1, version)

      with subtest("starting over"):
          box.fail("odoo-erp-reset")
          asked = act(HERE, ERP, "find", "kept-in-erp")
          box.succeed("odoo-erp-reset --yes >&2", timeout=900)
          serves(ERP)
          again = act(HERE, ERP, "login", "admin", ERP_PASSWORD)["user"]
          gone = act(HERE, ERP, "find", "kept-in-erp")
          fact("OS13 a reset gives a new database with the clan var's password, and asks first", (asked, again, gone) == (1, "admin", 0), f"{asked} {again} {gone}")
          fact("OS14 the other instance keeps its own", act(HERE, SHOP, "find", "kept-in-shop") == 1, "1")

      hostile_finish()
      print("ODOO_SINGLE_OK")
    '';
}
