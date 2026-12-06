# netif-modes (specs/netif.md N2, N3, N4, N5, N18, N24; phases P2 and
# P4). One machine with two modes, a wired link and a Wi-Fi radio
# (tests/wifi-ap.nix), booted into each in turn:
#
#   default    NetworkManager: the wired link by DHCPv4 (static IPv6) from
#              a profile; a Wi-Fi network never seen before is joined
#              through NetworkManager (what the KDE applet and Steam do)
#   developer  IfState: the same link through netif's dhcpcd, plus a VLAN
#              that only an IfState mode can render, and a routed-fabric
#              leaf (WireGuard, FRR) towards the spine on gw (N4); iwd
#              joins the known Wi-Fi network by itself, roams between two
#              access points, and joins another unknown network with iwctl
#   default    NetworkManager again; it knows the network iwctl joined
#
# iwd owns Wi-Fi in both modes; netif renders its settings for the mode.
# Wired beats Wi-Fi in both families and in both modes; with the cable
# gone Wi-Fi carries the traffic with no reconfiguration.
#
# Modes are switched by rebooting. The test boots a mode the way the boot
# menu does: the kernel gets that mode's init.
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
in {
  name = "netif-modes";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines = {
        deck = {};
        gw = {};
      };
      instances = {
        modes = {
          module.name = "modes";
          module.input = "self";
          roles.default.machines.deck.settings.modes = {
            default.manager = "networkmanager";
            developer.manager = "ifstate";
          };
        };
        home = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.deck.settings.links.wired = {
            interface = "eth1";
            dhcp.ipv4 = true;
            # IPv6 is static: wired beats Wi-Fi in both families (N18)
            static.ipv6 = ["fd00:1::1/64"];
            gateway.ipv6 = "fd00:1::254";
            # a fabric member says how large its path is (N17)
            pathMtu = 1500;
          };
        };
        # gw's fabric endpoint: a literal underlay address
        underlay = {
          module.name = "internet";
          roles.default.machines.gw.settings.host = "192.0.2.1";
        };
        # The deck is a fabric leaf in its developer mode only (N4). It
        # has no endpoint of its own: a roaming machine dials out.
        fleet = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            # one LAN: the fast timers (the default between sites is `wan`)
            spine.settings.site = "lab";
            leaf.settings.site = "lab";
            spine.machines.gw.settings.endpointSources = [
              {
                service = "clan-core/internet";
                instance = "underlay";
              }
            ];
            leaf.machines.deck.settings.modes = ["developer"];
          };
        };
        lab = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.deck.settings = {
            modes = ["developer"];
            defaultRoute.ipv6 = false;
            links = {
              trunk.interface = "eth2";
              lab10 = {
                vlan = {
                  id = 10;
                  parent = "trunk";
                };
                static.ipv4 = ["10.10.10.2/24"];
              };
            };
          };
        };
      };
    };
  };

  nodes = {
    deck = {
      config,
      pkgs,
      ...
    }: {
      imports = [../../../../tests/wifi-ap.nix];
      virtualisation = {
        cores = 2;
        memorySize = 2048;
        vlans = [
          1
          2
        ];
      };
      environment.systemPackages = [pkgs.jq];
      # the test's own management NIC is nobody's link
      networking.networkmanager.unmanaged = ["interface-name:eth0"];
      # what a consumer does: something that belongs to one mode (N24)
      environment.etc."netif-mode".text = config.clanServices.networking.mode.name;
      services.openssh.enable = lib.mkIf (config.clanServices.networking.mode.name == "developer") true;
    };
    gw = {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          inherit ifstateOverlay;
          addresses = [
            "192.0.2.1/24"
            "fd00:1::254/64"
          ];
          withBase = true;
        })
      ];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
      networking.firewall.enable = false;
      services.kea.dhcp4 = {
        enable = true;
        settings = {
          interfaces-config = {
            interfaces = ["eth1"];
            service-sockets-max-retries = 30;
            service-sockets-retry-wait-time = 1000;
          };
          lease-database = {
            type = "memfile";
            persist = false;
          };
          valid-lifetime = 600;
          subnet4 = [
            {
              id = 1;
              subnet = "192.0.2.0/24";
              interface = "eth1";
              pools = [{pool = "192.0.2.100 - 192.0.2.150";}];
              option-data = [
                {
                  name = "routers";
                  data = "192.0.2.1";
                }
                {
                  name = "domain-name-servers";
                  data = "192.0.2.53";
                }
              ];
            }
          ];
        };
      };
    };
  };

  testScript = {nodes, ...}: let
    developer = "${nodes.deck.system.build.toplevel}/specialisation/developer";
    spine = nodes.gw.clan.networkFacts.fabric.fleet;
    leaf = nodes.deck.clan.networkFacts.fabric.fleet;
  in ''
    import json
    import os

    ${import ../../../../tests/ifstate-noop.nix}

    def boot(mode_init):
        """Boot the deck into one mode, as the boot menu does."""
        deck.shutdown()
        if mode_init:
            os.environ["QEMU_KERNEL_PARAMS"] = f"init={mode_init}"
        else:
            os.environ.pop("QEMU_KERNEL_PARAMS", None)
        deck.start()
        deck.wait_for_unit("multi-user.target", timeout=300)

    def radio():
        deck.wait_for_unit("ap-setup.service", timeout=120)
        deck.wait_for_unit("iwd.service", timeout=120)
        return deck.wait_until_succeeds("iw dev | grep -m1 -o 'wlan[0-9]*'", timeout=60).strip()

    def defaults(family, dev):
        routes = json.loads(deck.succeed(f"ip -j -{family} route show default dev {dev}"))
        return [r["metric"] for r in routes]

    def leaves_through(dev):
        for family, target in [(4, "198.51.100.7"), (6, "2001:db8::7")]:
            got = json.loads(deck.succeed(f"ip -j -{family} route get {target}"))[0]["dev"]
            assert got == dev, f"IPv{family} traffic leaves through {got}, expected {dev}"

    def on_wifi(wl, subnet, minimum):
        """Addresses, DNS and both defaults on the Wi-Fi link, behind the wired link."""
        deck.wait_until_succeeds(f"ip -4 -o addr show dev {wl} | grep -F '{subnet}' >/dev/null", timeout=120)
        deck.wait_until_succeeds(f"ip -4 route show default dev {wl} | grep via >/dev/null", timeout=60)
        v4 = defaults(4, wl)
        assert len(v4) == 1 and v4[0] >= minimum, f"IPv4 Wi-Fi default metric {v4}, expected at least {minimum}"
        assert defaults(4, "eth1") == [100], defaults(4, "eth1")

    def bssid(wl):
        return deck.succeed(f"iw dev {wl} link | awk '/Connected to/ {{print $3}}'").strip()

    def lease():
        deck.wait_until_succeeds("ip -4 -o addr show dev eth1 scope global | grep 192.0.2.1 >/dev/null", timeout=120)
        routes = json.loads(deck.succeed("ip -j -4 route show default dev eth1"))
        assert [(r["gateway"], r["metric"]) for r in routes] == [("192.0.2.1", 100)], routes
        deck.wait_until_succeeds("resolvectl dns eth1 | grep 192.0.2.53 >/dev/null", timeout=60)

    def network_manager_mode():
        assert deck.succeed("cat /etc/netif-mode").strip() == "default"
        deck.succeed("systemctl is-active NetworkManager.service")
        # exactly one manager: there is no IfState unit at all, and none of what runs beside it
        deck.fail("systemctl cat ifstate.service")
        deck.fail("systemctl is-active netif-dhcpcd@eth1.service")
        deck.fail("test -e /run/netif/guard")
        # the fabric belongs to the developer mode: no FRR, no tunnel, no fabric address (N4)
        deck.fail("systemctl cat frr.service")
        assert deck.succeed("ip -o link show type wireguard").strip() == "", "a fabric tunnel in the NetworkManager mode"
        deck.fail("ip -o addr | grep -F '${leaf.ipv4}' >/dev/null")
        deck.fail("test -e /etc/ifstate/ifstate.yaml")
        lease()
        deck.succeed("nmcli -t -f NAME,DEVICE connection show --active | grep '^netif-eth1:eth1$' >/dev/null")
        deck.succeed("nmcli -t -f DEVICE,STATE device | grep '^eth0:unmanaged$' >/dev/null")
        # netif's profile is the only one on its link; the other mode's NIC is left alone
        deck.fail("nmcli -t -f NAME connection show | grep '^Wired connection' >/dev/null")
        deck.succeed("nmcli -t -f DEVICE,STATE device | grep '^eth2:unmanaged$' >/dev/null")
        assert deck.succeed("nmcli -g connection.interface-name,ipv4.method connection show netif-eth1").split() == ["eth1", "auto"]
        # the VLAN belongs to the developer mode only
        deck.fail("ip link show eth2.10")
        deck.fail("systemctl is-active sshd.service")
        # iwd is the Wi-Fi backend in every mode (N5)
        deck.succeed("NetworkManager --print-config | grep 'wifi.backend=iwd' >/dev/null")
        deck.succeed("systemctl cat iwd.service >/dev/null")

    try:
        gw.start()
        gw.wait_for_unit("kea-dhcp4-server.service", timeout=120)
        deck.start()
        deck.wait_for_unit("multi-user.target", timeout=300)

        with subtest("the default mode runs NetworkManager and nothing of IfState (N2)"):
            network_manager_mode()
            print("NETIF_MODES_NETWORKMANAGER_OK")

        with subtest("I12: a switch into another mode's configuration is refused before anything is touched"):
            status, output = deck.execute("${developer}/bin/switch-to-configuration test 2>&1")
            print(f"FINDING I12 switch from mode default into mode developer: rc={status}: {output.strip()[-400:]}")
            with soft_checks("I12") as check:
                check(status != 0, "the live switch into another mode is refused", status)
                check("booted in mode 'default'" in output and "mode 'developer'" in output, "the message names both modes", output[-400:])
                check(deck.execute("systemctl is-active NetworkManager.service")[0] == 0, "NetworkManager still runs")
                check(deck.execute("systemctl cat ifstate.service")[0] != 0, "there is still no IfState unit")
            lease()
            print("NETIF_MODES_SWITCH_REFUSED_OK")

        with subtest("NetworkManager mode: iwd is the backend and leaves addresses to NetworkManager (N5)"):
            assert deck.succeed("cat /etc/netif-mode").strip() == "default"
            wl = radio()
            deck.succeed("NetworkManager --print-config | grep 'wifi.backend=iwd' >/dev/null")
            deck.succeed("grep -A2 '^\\[General\\]' /etc/iwd/main.conf | grep 'EnableNetworkConfiguration=false' >/dev/null")
            deck.wait_until_succeeds(f"nmcli -t -f DEVICE,TYPE device | grep '^{wl}:wifi$' >/dev/null", timeout=60)

        with subtest("NetworkManager mode: a network never seen before is joined; wired wins (N18)"):
            deck.wait_until_succeeds("nmcli device wifi rescan; nmcli -t -f SSID device wifi list | grep '^cafe$' >/dev/null", timeout=120)
            deck.succeed("nmcli device wifi connect cafe password cafe-secret")
            on_wifi(wl, "192.168.77.", 600)
            deck.wait_until_succeeds(f"ip -6 route show default dev {wl} | grep via >/dev/null", timeout=90)
            assert all(metric >= 600 for metric in defaults(6, wl)), defaults(6, wl)
            assert defaults(6, "eth1") == [100], defaults(6, "eth1")
            deck.wait_until_succeeds(f"resolvectl dns {wl} | grep -F 192.168.77.1 >/dev/null", timeout=60)
            deck.wait_until_succeeds(f"ping -c 1 -W 2 -I {wl} 192.168.77.1", timeout=60)
            leaves_through("eth1")
            deck.succeed("nmcli device disconnect eth1")
            leaves_through(wl)
            deck.succeed("nmcli connection up netif-eth1")
            deck.wait_until_succeeds("ip -4 route show default dev eth1 | grep via >/dev/null", timeout=60)
            leaves_through("eth1")
            # the known network lands in iwd's store, which both modes share
            deck.succeed("test -s /var/lib/iwd/cafe.psk")
            print("NETIF_WIFI_NETWORKMANAGER_OK")

        with subtest("rebooted into the developer mode: IfState, netif's dhcpcd, the scoped VLAN (N3, N4)"):
            boot("${developer}/init")
            assert deck.succeed("cat /etc/netif-mode").strip() == "developer"
            deck.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            deck.fail("systemctl is-active NetworkManager.service")
            deck.fail("systemctl cat NetworkManager.service")
            deck.succeed("systemctl is-active netif-dhcpcd@eth1.service")
            lease()
            deck.wait_until_succeeds("ip -4 addr show eth2.10 | grep '10.10.10.2/24' >/dev/null", timeout=60)
            deck.wait_until_succeeds("grep '\"outcome\": \"committed\"' /run/netif/guard/status.json >/dev/null", timeout=60)
            status = json.loads(deck.succeed("netif-status --json"))
            assert sorted(l["interface"] for l in status["links"]) == ["eth1", "eth2", "eth2.10"], status
            deck.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            deck.succeed("systemctl is-active sshd.service")
            with soft_checks("per-mode guard state and I12 the other way") as check:
                # the guard's last good network is this mode's own (N51, N52)
                check(deck.execute("test -L /var/lib/netif/guard/developer/good && test ! -e /var/lib/netif/guard/default")[0] == 0, "the last good network is per mode")
                # netif-status names the owner of every kernel link (N52)
                owners = {o["interface"]: o["owner"] for o in json.loads(deck.succeed("netif-status --json"))["owners"]}
                check(owners.get("eth1", "").startswith("netif/") and owners.get("eth2.10", "").startswith("netif/"), "netif-status names netif's links", owners)
                check(json.loads(deck.succeed("netif-status --json"))["guard"] == "committed", "netif-status shows the guard's verdict")
                status, output = deck.execute("${nodes.deck.system.build.toplevel}/bin/switch-to-configuration test 2>&1")
                check(status != 0 and "booted in mode 'developer'" in output, "a switch back to the default mode's configuration is refused", output[-400:])
                check(deck.execute("systemctl is-active NetworkManager.service")[0] != 0, "NetworkManager did not start")
            print("NETIF_MODES_IFSTATE_OK")

        with subtest("the developer mode is a fabric leaf: WireGuard, BGP and BFD to the spine (N4)"):
            deck.wait_for_unit("frr.service", timeout=180)
            deck.succeed("ip -br addr show ${leaf.loopback} | grep -F '${leaf.ipv4}/32' >/dev/null")
            for machine in [deck, gw]:
                machine.wait_until_succeeds(
                    "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^2$' >/dev/null",
                    timeout=240,
                )
            deck.wait_until_succeeds("vtysh -c 'show bfd peers brief' | grep -c ' up ' | grep '^2$' >/dev/null", timeout=120)
            # the leaf dials out from a DHCP address; both ends reach the other's fabric address
            deck.wait_until_succeeds("ping -c 2 -W 2 ${spine.ipv4}", timeout=120)
            deck.wait_until_succeeds("ping -6 -c 2 -W 2 ${spine.ipv6}", timeout=120)
            gw.wait_until_succeeds("ping -c 2 -W 2 ${leaf.ipv4}", timeout=120)
            gw.wait_until_succeeds("ping -6 -c 2 -W 2 ${leaf.ipv6}", timeout=120)
            # the fabric's links and routes are its own: netif proposes no change
            deck.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            print("NETIF_MODES_FABRIC_OK")

        with subtest("IfState mode: iwd joins the known network by itself; wired wins in both families (N5, N18)"):
            assert deck.succeed("cat /etc/netif-mode").strip() == "developer"
            deck.fail("systemctl cat NetworkManager.service")
            wl = radio()
            deck.succeed("grep 'EnableNetworkConfiguration=true' /etc/iwd/main.conf >/dev/null")
            deck.succeed("grep 'RoutePriorityOffset=300' /etc/iwd/main.conf >/dev/null")
            on_wifi(wl, "192.168.77.", 300)
            deck.wait_until_succeeds(f"ip -6 route show default dev {wl} | grep via >/dev/null", timeout=90)
            assert all(300 <= metric < 600 for metric in defaults(4, wl) + defaults(6, wl)), (defaults(4, wl), defaults(6, wl))
            assert defaults(6, "eth1") == [100], defaults(6, "eth1")
            deck.wait_until_succeeds(f"resolvectl dns {wl} | grep -F 192.168.77.1 >/dev/null", timeout=60)
            deck.wait_until_succeeds(f"ping -c 1 -W 2 -I {wl} 192.168.77.1", timeout=60)
            leaves_through("eth1")
            # IfState leaves the Wi-Fi link, its addresses and its routes alone
            deck.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            assert_ifstate_noop(deck)
            deck.succeed(f"ping -c 1 -W 2 -I {wl} 192.168.77.1")
            print("NETIF_WIFI_IFSTATE_OK")

        with subtest("IfState mode: roaming to the other access point of the same network"):
            first = bssid(wl)
            points = {
                deck.succeed(f"cat /run/ap-cafe-{name}.bssid").strip(): name for name in ["a", "b"]
            }
            assert first in points, (first, points)
            deck.succeed(f"kill $(cat /run/ap-cafe-{points[first]}.pid)")
            deck.wait_until_succeeds(
                f"iw dev {wl} link | grep 'Connected to' | grep -v -F '{first}' >/dev/null", timeout=180
            )
            assert bssid(wl) in points and bssid(wl) != first, (bssid(wl), points)
            on_wifi(wl, "192.168.77.", 300)
            deck.wait_until_succeeds(f"ping -c 1 -W 2 -I {wl} 192.168.77.1", timeout=60)
            leaves_through("eth1")
            print("NETIF_WIFI_ROAM_OK")

        with subtest("IfState mode: with the cable gone Wi-Fi carries both families"):
            deck.wait_until_succeeds(f"ip -6 route show default dev {wl} | grep via >/dev/null", timeout=90)
            deck.succeed("ip link set eth1 down")
            leaves_through(wl)
            deck.succeed("ip link set eth1 up")
            deck.wait_until_succeeds("ip -4 route show default dev eth1 | grep via >/dev/null", timeout=120)
            deck.succeed("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")
            deck.wait_until_succeeds("ip -4 route show default dev eth1 | grep via >/dev/null", timeout=60)
            deck.wait_until_succeeds("ip -6 route show default dev eth1 | grep via >/dev/null", timeout=60)
            leaves_through("eth1")
            print("NETIF_WIFI_FALLBACK_OK")

        with subtest("IfState mode: another unknown network is joined with iwctl (N5)"):
            deck.succeed(f"iwctl station {wl} scan || true")
            deck.wait_until_succeeds(f"iwctl station {wl} get-networks | grep friend >/dev/null", timeout=120)
            deck.succeed(f"iwctl --passphrase friend-secret station {wl} connect friend")
            on_wifi(wl, "192.168.78.", 300)
            deck.wait_until_succeeds(f"ping -c 1 -W 2 -I {wl} 192.168.78.1", timeout=60)
            deck.succeed("test -s /var/lib/iwd/friend.psk")
            print("NETIF_WIFI_ADHOC_OK")

        with subtest("back in the default mode: a fresh kernel state, NetworkManager again (N3)"):
            boot(None)
            network_manager_mode()
            # the spine keeps its side; the leaf is simply away
            gw.wait_until_fails(
                "vtysh -c 'show bgp neighbors' | grep 'BGP state = Established' >/dev/null",
                timeout=120,
            )
            gw.fail("ping -c 1 -W 2 ${leaf.ipv4}")
            print("NETIF_MODES_BACK_OK")

        with subtest("back in the NetworkManager mode: it knows the network iwctl joined (N5)"):
            assert deck.succeed("cat /etc/netif-mode").strip() == "default"
            wl = radio()
            deck.wait_until_succeeds("nmcli -t -f NAME connection show | grep '^friend$' >/dev/null", timeout=120)
            deck.succeed("nmcli -t -f NAME connection show | grep '^cafe$' >/dev/null")
            # one of the two known networks comes up with nobody asking
            deck.wait_until_succeeds(f"ip -4 -o addr show dev {wl} | grep -E '192\\.168\\.7[78]\\.' >/dev/null", timeout=180)
            leaves_through("eth1")
            print("NETIF_WIFI_SHARED_OK")
        print("NETIF_WIFI_OK")

        print("NETIF_MODES_OK")
    except Exception:
        for command in [
            "cat /etc/netif-mode >&2; ip -br link >&2; ip -br addr >&2; ip route >&2",
            "systemctl --failed --no-pager >&2",
            "nmcli device >&2; nmcli connection show >&2",
            "journalctl -b --no-pager | grep -E 'NetworkManager|ifstate|netif|dhcpcd' | tail -n 150 >&2",
            "wg show >&2; vtysh -c 'show bgp summary' >&2; vtysh -c 'show bfd peers brief' >&2",
        ]:
            deck.execute(command)
        for command in [
            "cat /etc/netif-mode >&2; ip -br link >&2; ip -br addr >&2; ip route >&2; ip -6 route >&2",
            "iw dev >&2; ip netns exec ap iw dev >&2; cat /etc/iwd/main.conf >&2; ls -la /var/lib/iwd >&2",
            "systemctl --failed --no-pager >&2; systemctl status ap-setup --no-pager >&2",
            "nmcli device >&2; nmcli connection show >&2; nmcli device wifi list >&2",
            "iwctl station list >&2; iwctl known-networks list >&2",
            "journalctl -b --no-pager | grep -E 'NetworkManager|ifstate|netif|iwd|hostapd|ap-setup' | tail -n 200 >&2",
        ]:
            deck.execute(command)
        raise
  '';
}
