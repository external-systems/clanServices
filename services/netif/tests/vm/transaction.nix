# netif-transaction (specs/netif.md N51; specs/design-netif.md §3.2,
# §3.3, §9: P1, P2, P5, P8, P9): the one transaction with DHCP links. At
# boot it starts the clients and waits for the lease; a switch restarts
# only the client whose file changed; udev never names a unit; a missing
# NIC blocks nothing. Grown from the probe suite `netif-probe-tx`.
#
#   srv    DHCP servers (dnsmasq): VLAN 1 a plain /24 lease, VLAN 2 a
#          lease with a classless route, VLAN 3 a /32 lease whose router
#          is off-subnet (the usual cloud lease)
#   cloud  `wan-0`: found by MAC and renamed (P9), a `-` in its name
#          (P8), DHCPv4, owns the default. `side`: DHCPv4, no default.
#   lame   one DHCP link on VLAN 3 (P5) beside a declared NIC that is
#          missing from the first boot (N-A1)
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  cloudMac = "52:54:00:12:01:01";
in {
  name = "netif-transaction";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = lib.genAttrs ["cloud" "lame" "srv"] (_: {});
      instances.lan = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines = {
          cloud.settings.links = {
            "wan-0" = {
              match.mac = cloudMac;
              dhcp.ipv4 = true;
            };
            # DP-N8: a DHCP link with a table of its own and no main
            # default (a second WAN). The lease's router is that
            # table's default: netif's own hook installs it, no fixture.
            side = {
              interface = "eth2";
              dhcp.ipv4 = true;
              defaultRoute.ipv4 = false;
              routingPolicy = {
                table = 302;
                to = ["203.0.113.0/24"];
              };
            };
          };
          lame.settings.links.up = {
            interface = "eth1";
            dhcp.ipv4 = true;
          };
        };
      };
    };
  };

  nodes = {
    srv = {pkgs, ...}: let
      dnsmasq = name: args: {
        wantedBy = ["multi-user.target"];
        after = ["ifstate.service"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.dnsmasq} --keep-in-foreground --bind-interfaces --dhcp-leasefile=/run/${name}.leases --pid-file=/run/${name}.pid ${args}";
          Restart = "always";
          RestartSec = 1;
        };
      };
    in {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          inherit ifstateOverlay;
          addresses = ["10.1.0.1/24"];
          withBase = true;
        })
      ];
      virtualisation = {
        cores = 1;
        memorySize = 768;
        vlans = [1 2 3];
      };
      networking = {
        firewall.enable = false;
        ifstate.settings.interfaces = {
          eth2 = {
            addresses = ["10.2.0.1/24"];
            link = {
              kind = "physical";
              state = "up";
            };
          };
          eth3 = {
            addresses = ["10.3.0.1/24" "172.31.1.1/32"];
            link = {
              kind = "physical";
              state = "up";
            };
          };
        };
      };
      services.resolved.enable = lib.mkForce false;
      systemd.services = {
        dhcp-wan = dnsmasq "dhcp-wan" "--interface=eth1 --dhcp-range=10.1.0.100,10.1.0.150,255.255.255.0,10m --dhcp-option=3,10.1.0.1";
        dhcp-side = dnsmasq "dhcp-side" "--port=0 --interface=eth2 --dhcp-range=10.2.0.100,10.2.0.150,255.255.255.0,10m --dhcp-option-force=121,10.50.0.0/16,10.2.0.1";
        dhcp-cloud = dnsmasq "dhcp-cloud" "--port=0 --interface=eth3 --dhcp-range=10.3.0.100,10.3.0.150,255.255.255.0,10m --dhcp-option-force=1,255.255.255.255 --dhcp-option-force=3,172.31.1.1";
      };
    };
    cloud = {pkgs, ...}: {
      virtualisation = {
        cores = 1;
        memorySize = 1024;
        vlans = [1 2];
      };
      environment.systemPackages = [pkgs.jq];
      clanServices.netif.guard = {
        timeout = 20;
        targets = [
          {
            address = "10.1.0.1";
            port = 53;
          }
        ];
      };
      # P9: what udev says when IfState renames the link
      services.udev.extraRules = ''
        SUBSYSTEM=="net", RUN+="${pkgs.writeShellScript "udev-probe" ''
          echo "$1 kernel=$2 name=$3" >> /run/udev-probe.log
        ''} $env{ACTION} %k '$name'"
      '';
      specialisation = {
        # P2, N36: nothing of the network changes
        fw.configuration.networking.firewall.allowedTCPPorts = [8443];
        # S1: only the side link's dhcpcd file changes
        sideroutes.configuration.clanServices.netif.links.eth2.classlessRoutes = lib.mkForce true;
        # a DHCP link made static, with a gateway that does not exist
        staticbad.configuration = {
          clanServices.netif.links."wan-0" = {
            dhcp4 = lib.mkForce false;
            static4 = lib.mkForce ["10.9.9.2/24"];
            gateway4 = lib.mkForce "10.9.9.1";
            defaultSource4 = lib.mkForce "static";
          };
          networking.ifstate.settings = {
            interfaces."wan-0".addresses = lib.mkForce ["10.9.9.2/24"];
            routing.routes = lib.mkForce [
              {
                to = "0.0.0.0/0";
                via = "10.9.9.1";
                dev = "wan-0";
                preference = 100;
              }
            ];
          };
        };
        # a declared NIC that is not there
        ghost.configuration.networking.ifstate.settings.interfaces.ghost = {
          identify.perm_address = "02:de:ad:be:ef:00";
          link = {
            kind = "physical";
            state = "up";
          };
        };
      };
    };
    lame = {pkgs, ...}: {
      virtualisation = {
        cores = 1;
        memorySize = 1024;
        vlans = [3];
      };
      environment.systemPackages = [pkgs.jq];
      clanServices.netif.guard.timeout = 20;
      networking.ifstate.settings.interfaces.ghost = {
        identify.perm_address = "02:de:ad:be:ef:00";
        link = {
          kind = "physical";
          state = "up";
        };
      };
    };
  };

  testScript = ''
    import json


    WAN = "netif-dhcpcd@wan\\x2d0.service"
    SIDE = "netif-dhcpcd@eth2.service"


    def finding(key, detail):
        print(f"FINDING {key}: {detail}")


    def outcome(machine):
        return json.loads(machine.succeed("cat /run/netif/guard/status.json"))["outcome"]


    def switch(machine, name):
        system = "/run/booted-system" + (f"/specialisation/{name}" if name else "")
        return machine.execute(f"systemctl reset-failed ifstate.service; {system}/bin/switch-to-configuration test 2>&1")


    def stamp(machine, unit, prop="ActiveEnterTimestampMonotonic"):
        return machine.succeed(f"systemctl show -p {prop} --value '{unit}'").strip()


    srv.start()
    srv.wait_for_unit("dhcp-wan.service", timeout=180)
    srv.wait_for_unit("dhcp-side.service", timeout=60)
    srv.wait_for_unit("dhcp-cloud.service", timeout=60)
    cloud.start()
    lame.start()

    with state_dump_on_failure([cloud, lame], extra=["journalctl -b --no-pager -u ifstate.service -u 'netif-*' | tail -n 120", "netif-guard status", "cat /run/udev-probe.log"]):
        cloud.wait_for_unit("multi-user.target", timeout=300)

        with subtest("P1: at boot the transaction starts the DHCP client and waits for its lease"):
            print_versions(cloud, ["kernel", "ifstate", "dhcpcd"])
            finding("P1 journal of the transaction", cloud.succeed("journalctl -b --no-pager -u ifstate.service -o short-monotonic | grep -v ifstatecli | tail -n 12"))
            start = int(stamp(cloud, "ifstate.service", "ExecMainStartTimestampMonotonic"))
            end = int(stamp(cloud, "ifstate.service", "ExecMainExitTimestampMonotonic"))
            took = round((end - start) / 1e6, 1)
            finding("P1 seconds the transaction took at boot (apply, DHCP, verify)", took)
            with soft_checks("P1") as check:
                check(cloud.succeed("systemctl show -p Result --value ifstate.service").strip() == "success", "ifstate.service succeeded at boot")
                check(outcome(cloud) == "committed", "the boot is committed", outcome(cloud))
                cycles = cloud.succeed("journalctl -b --no-pager | grep -ci 'ordering cycle' || true").strip()
                check(cycles == "0", "no ordering cycle in the boot journal", cycles)
                check(cloud.execute("ip -4 route show default | grep 'via 10.1.0.1 dev wan-0 proto dhcp' >/dev/null")[0] == 0, "the DHCP default is there", cloud.succeed("ip -4 route show"))
                # DP-N8: the lease path of the second WAN, on the service alone
                table = cloud.succeed("ip -4 route show table 302").strip()
                check("default via 10.2.0.1 dev eth2 proto dhcp" in table, "the hook put the lease's router into the link's own table", table)
                via = cloud.succeed("ip -4 route get 203.0.113.9").strip()
                check("via 10.2.0.1 dev eth2 table 302" in via, "the declared range leaves by the second WAN", via)
                leases = json.loads(cloud.succeed("cat /run/netif/active/manifest.json"))["leases"]
                check(leases == [{"dev": "eth2", "family": 4}], "the guard judged the lease path", leases)
                # network.target follows the verified lease, not the timeout
                check(took < 20, "the transaction returned when the lease was proven, before its timeout", f"{took} s")
                check(int(stamp(cloud, "network.target")) >= end, "network.target came after the transaction")
            print("NETIF_TRANSACTION_BOOT_OK")

        with subtest("P8: a `-` in a link name: the reconcile escapes the unit name"):
            finding("P8 units", cloud.succeed("systemctl list-units --no-legend --plain 'netif-dhcpcd@*' | awk '{print $1, $3, $4}' | tr '\\n' ';'"))
            with soft_checks("P8") as check:
                check(cloud.execute(f"systemctl is-active '{WAN}'")[0] == 0, f"{WAN} is active")
                check(cloud.execute("pgrep -af 'dhcpcd.*/run/netif/active/dhcpcd/wan-0.conf wan-0' >/dev/null")[0] == 0, "the client reads the active bundle's file", cloud.succeed("pgrep -af dhcpcd || true"))
            print("NETIF_TRANSACTION_NAMES_OK")

        with subtest("P9: a link that comes back under its name gets its client again, with no IfState run"):
            finding("P9 udev events of the boot", cloud.succeed("grep -v 'kernel=lo\\|kernel=eth0' /run/udev-probe.log | tr '\\n' ';'"))
            invocation = stamp(cloud, "ifstate.service", "InvocationID")
            cloud.succeed(": > /run/udev-probe.log; ip link set wan-0 down && ip link set wan-0 name tmp0 && sleep 3")
            gone = cloud.execute(f"systemctl is-active '{WAN}'")[1].strip()
            cloud.succeed("ip link set tmp0 name wan-0 && ip link set wan-0 up")
            took = seconds_until(cloud, "ip -4 route show default | grep 'dev wan-0 proto dhcp'", limit=60)
            events = cloud.succeed("cat /run/udev-probe.log | tr '\\n' ';'")
            finding("P9 udev events of the rename", events)
            finding("P9 seconds until the lease is back after a rename to the declared name", took)
            with soft_checks("P9") as check:
                check(gone != "active", "the client stopped with the link's name (BindsTo)", gone)
                check("move kernel=wan-0 name=wan-0" in events, "udev reports the rename as `move` with the new name", events)
                check(took is not None, "the reconcile started the client after the rename")
                check(stamp(cloud, "ifstate.service", "InvocationID") == invocation, "no IfState apply ran for it")
            print("NETIF_TRANSACTION_RENAME_OK")

        with subtest("P2, N36, S1: a switch that changes nothing of the network re-proves it and restarts no client"):
            before = stamp(cloud, "ifstate.service", "InvocationID")
            wan, side = stamp(cloud, WAN), stamp(cloud, SIDE)
            status, out = switch(cloud, "fw")
            finding("P2 switch with only a firewall change", f"rc={status} outcome={outcome(cloud)}")
            with soft_checks("S1 nothing changed") as check:
                check(status == 0, "the switch succeeded", out[-600:])
                check(before != stamp(cloud, "ifstate.service", "InvocationID"), "switch-to-configuration ran the transaction")
                check(outcome(cloud) == "committed", "the network is proven again", outcome(cloud))
                check(wan == stamp(cloud, WAN) and side == stamp(cloud, SIDE), "no client was restarted")
            print("NETIF_TRANSACTION_NOCHANGE_OK")

        with subtest("S1: a switch that changes one client's file restarts that client only"):
            wan, side = stamp(cloud, WAN), stamp(cloud, SIDE)
            status, out = switch(cloud, "sideroutes")
            with soft_checks("S1 one file") as check:
                check(status == 0, "the switch succeeded", out[-600:])
                check(wan == stamp(cloud, WAN), "the wan-0 client kept running")
                check(side != stamp(cloud, SIDE), "the side client was restarted")
                took = seconds_until(cloud, "ip -4 route show dev eth2 | grep '10.50.0.0/16 via 10.2.0.1'", limit=60)
                check(took is not None, "the opt-in installs the classless route", cloud.succeed("ip -4 route show dev eth2"))
            print("NETIF_TRANSACTION_ONE_CLIENT_OK")

        with subtest("a DHCP link made static with a dead gateway is rolled back to DHCP (row 4)"):
            good = cloud.succeed("readlink /var/lib/netif/guard/default/good").strip()
            status, out = switch(cloud, "staticbad")
            print(out)
            assert status != 0, "the switch must report the failure"
            with soft_checks("DHCP made static") as check:
                check(outcome(cloud) == "rolled-back", "rolled back", outcome(cloud))
                took = seconds_until(cloud, "ip -4 route show default | grep 'via 10.1.0.1 dev wan-0 proto dhcp'", limit=30)
                check(took is not None, "the DHCP default is back")
                check(cloud.execute("ip -4 addr show dev wan-0 | grep 10.9.9.2 >/dev/null")[0] != 0, "the static address is gone")
                check(cloud.execute(f"systemctl is-active '{WAN}'")[0] == 0, "the client runs again")
                check(cloud.succeed("readlink /run/netif/active").strip() == good, "the active bundle is the last good one")
                check(cloud.succeed("readlink /var/lib/netif/guard/default/good").strip() == good, "the last good bundle is unchanged")
            print("NETIF_TRANSACTION_STATIC_ROLLBACK_OK")

        with subtest("N-A1 at a switch: a missing NIC stops nothing, and nothing is recorded (row 2)"):
            status, out = switch(cloud, "ghost")
            with soft_checks("missing NIC at a switch") as check:
                check(status != 0, "the switch reports the failure", out[-600:])
                check(outcome(cloud) == "unclean", "unclean", outcome(cloud))
                check(cloud.execute("journalctl -b --no-pager -u ifstate.service | grep 'declared physical links missing after IfState apply: ghost' >/dev/null")[0] == 0, "the journal names the NIC")
                check(cloud.execute("ip -4 route show default | grep 'dev wan-0 proto dhcp' >/dev/null")[0] == 0, "the DHCP default stays")
                check(cloud.succeed("readlink /var/lib/netif/guard/default/good").strip() == good, "nothing recorded")
            print("NETIF_TRANSACTION_MISSING_SWITCH_OK")

        with subtest("N-A1 at boot: a missing NIC does not stop DHCP on the other links"):
            lame.wait_for_unit("multi-user.target", timeout=300)
            lame.wait_until_succeeds("test $(systemctl show -p ExecMainExitTimestampMonotonic --value ifstate.service) != 0", timeout=120)
            finding("N-A1 ifstate.service at boot with a missing NIC", lame.succeed("jq -c . /run/netif/guard/status.json").strip())
            with soft_checks("missing NIC at boot") as check:
                check(lame.execute("ip -4 -o addr show dev eth1 | grep 'inet 10.3.0.1' >/dev/null")[0] == 0, "the DHCP link has its lease", lame.succeed("ip -4 -br addr show dev eth1"))
                check(lame.execute("systemctl is-active netif-dhcpcd@eth1.service")[0] == 0, "its client runs")
                check(outcome(lame) == "unclean", "unclean", outcome(lame))
                check(lame.execute("test -e /var/lib/netif/guard/default/good")[0] != 0, "nothing recorded")
            print("NETIF_TRANSACTION_MISSING_BOOT_OK")

        with subtest("P5: a /32 lease whose router is off-subnet, without option 121"):
            routes = lame.succeed("ip -4 route show").strip()
            finding("P5 routes", routes.replace("\n", "; "))
            with soft_checks("P5") as check:
                check("default via 172.31.1.1 dev eth1 proto dhcp" in routes, "the default via the off-subnet router", routes)
                check(lame.execute("ping -c 2 -W 2 172.31.1.1 >/dev/null")[0] == 0, "the router answers")
            print("NETIF_TRANSACTION_CLOUD_LEASE_OK")

    print("NETIF_TRANSACTION_OK")
  '';
}
