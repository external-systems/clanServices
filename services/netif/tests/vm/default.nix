# netif (specs/netif.md P0, P3a, N26, N38, N41, N42, U2). Two machines
# in one boot:
#
#   edge-1  static links of every kind (bond, bridge, VLAN, policy table)
#           render through IfState; live changes, a generation switch and
#           the operator tools
#   edge    a physical link found by permanent MAC comes up under its
#           logical name, whatever the kernel called it; a NIC found by
#           its udev path (N26) is renamed by udev before IfState runs,
#           the way a cloud NIC is matched, whose MAC is not known up
#           front; a declared NIC that does not exist fails
#           ifstate.service loudly
#
# Node order (edge, edge-1) makes edge node 1: its MAC below is QEMU's.
_: let
  # QEMU's deterministic MAC for VLAN 1 on node 1 (edge).
  mac = "52:54:00:12:01:01";
  # A virtio NIC in a fixed PCI slot, like a cloud provider's second NIC.
  cloudSlot = "18"; # free on q35 (1a, 1d and 1f are the chipset's)
  cloudPath = "pci-0000:00:${cloudSlot}.0";
  cloudMac = "52:54:00:aa:bb:cc";
in {
  name = "netif";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines = {
        edge = {};
        edge-1 = {};
      };

      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.edge-1.settings = {
            endpoint = "edge-1";
            links.uplink = {
              interface = "eth1";
              mtu = 1400;
              static = {
                ipv4 = ["10.99.0.2/24"];
                ipv6 = ["fd00:99::2/64"];
              };
              endpoint = true;
              # the IPv6 default of this machine comes from an
              # advertisement: RAs are opt-in (N48)
              ra = true;
              # with a policy table the gateway is that table's default
              gateway.ipv4 = "10.99.0.1";
              routingPolicy = {
                table = 300;
                from = ["10.99.0.2/32"];
              };
            };
          };
        };

        dmz = {
          module.name = "netif";
          module.input = "self";
          # uplink accepts RAs; this segment never carries the IPv6 default (N21)
          roles.default.settings.defaultRoute.ipv6 = false;
          roles.default.machines.edge-1.settings.links = {
            nic0.interface = "eth2";
            nic1.interface = "eth3";
            agg0 = {
              bond.members = [
                "nic0"
                "nic1"
              ];
              static.ipv4 = ["10.20.0.1/24"];
            };
            virbr0 = {
              kind = "bridge";
              static.ipv4 = ["10.30.0.1/24"];
            };
            trunk.interface = "eth4";
            dmz10 = {
              vlan = {
                id = 10;
                parent = "trunk";
              };
              static = {
                ipv4 = ["10.10.10.1/24"];
                ipv6 = ["fd00:10::1/64"];
              };
              # the machine's main-table default (N18: metric 100)
              gateway.ipv4 = "10.10.10.254";
            };
          };
        };

        uplink = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.edge.settings.links.wan = {
            match.mac = mac;
            static.ipv4 = ["10.88.0.1/24"];
          };
        };
        private = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.edge.settings.links.cloud1 = {
            match.path = cloudPath;
            static.ipv4 = ["10.89.0.1/24"];
            defaultRoute.ipv6 = false;
            # published for tunnels, never set on the link (N17)
            pathMtu = 1460;
          };
        };
      };
    };
  };

  nodes = {
    edge = {
      virtualisation.qemu.options = [
        "-netdev user,id=cloud,restrict=on"
        "-device virtio-net-pci,netdev=cloud,addr=0x${cloudSlot},mac=${cloudMac}"
      ];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
      # A physical NIC that is not there: IfState 2.5.1 only warns, netif's
      # post-apply check must fail the unit.
      specialisation.missing.configuration.networking.ifstate.settings.interfaces.ghost = {
        identify.perm_address = "02:de:ad:be:ef:00";
        link = {
          kind = "physical";
          state = "up";
        };
      };
    };

    edge-1 = {
      lib,
      pkgs,
      ...
    }: {
      environment.systemPackages = [
        pkgs.yq
        pkgs.jq
      ];
      # The gateways of edge-1's links do not exist; the lockout
      # guard (N51) would rightly roll every apply back. netif-guard,
      # netif-transaction and netif-dhcp run with it on.
      clanServices.netif.guard.enable = false;
      # A second generation to switch to: another address on the uplink and
      # another metric. Switching must apply it live and switching back
      # must restore the first state.
      specialisation.moved.configuration = {
        clanServices.netif.routeMetric = 150;
        networking.ifstate.settings.interfaces.eth1.addresses = lib.mkForce [
          "10.99.0.30/24"
          "fd00:99::2/64"
        ];
      };
      virtualisation = {
        cores = 1;
        memorySize = 1536;
        vlans = [
          1
          2
          3
          4
        ];
      };
    };
  };
  testScript = ''
    import json

    ${import ../../../../tests/ifstate-noop.nix}
    try:
        start_all()
        with subtest("static links render through IfState"):
            edge_1.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
            edge_1.wait_until_succeeds("ip link show agg0 && ip link show virbr0 && ip link show eth4.10", timeout=120)
            edge_1.wait_until_succeeds(
                "ip addr show eth1 | grep '10.99.0.2/24' >/dev/null && "
                "ip addr show eth1 | grep 'fd00:99::2/64' >/dev/null && "
                "ip addr show agg0 | grep '10.20.0.1/24' >/dev/null && "
                "ip addr show virbr0 | grep '10.30.0.1/24' >/dev/null && "
                "ip addr show eth4.10 | grep '10.10.10.1/24' >/dev/null && "
                "ip addr show eth4.10 | grep 'fd00:10::1/64' >/dev/null && "
                "ip rule show | grep 'from 10.99.0.2 lookup 300' >/dev/null",
                timeout=120,
            )
            edge_1.succeed("ip addr show eth1 | grep '10.99.0.2/24' >/dev/null")
            edge_1.succeed("ip addr show eth1 | grep 'fd00:99::2/64' >/dev/null")
            edge_1.succeed("ip link show eth1 | grep 'mtu 1400' >/dev/null")
            edge_1.succeed("ip -d link show agg0 | grep 'bond' >/dev/null")
            edge_1.succeed("ip -d link show virbr0 | grep 'bridge' >/dev/null")
            edge_1.succeed("ip -d link show eth4.10 | grep 'vlan.*id 10' >/dev/null")
            edge_1.succeed("ip addr show agg0 | grep '10.20.0.1/24' >/dev/null")
            edge_1.succeed("ip addr show virbr0 | grep '10.30.0.1/24' >/dev/null")
            edge_1.succeed("ip addr show eth4.10 | grep '10.10.10.1/24' >/dev/null")
            edge_1.succeed("ip addr show eth4.10 | grep 'fd00:10::1/64' >/dev/null")
            edge_1.succeed("ip rule show | grep 'from 10.99.0.2 lookup 300' >/dev/null")
            edge_1.succeed("test -f /etc/ifstate/ifstate.yaml")
            assert_ifstate_noop(edge_1)
            edge_1.fail("systemctl is-active systemd-networkd.service")

        # Apply a changed address live: no reboot and no loss of the other links.
        with subtest("live address change without reboot"):
            edge_1.succeed("cp /etc/ifstate/ifstate.yaml /tmp/netif-live.yaml && chmod u+w /tmp/netif-live.yaml")
            edge_1.succeed("yq -y -i '.interfaces.eth1.addresses[0] = \"10.99.0.20/24\"' /tmp/netif-live.yaml")
            edge_1.succeed("ifstatecli --config /tmp/netif-live.yaml apply")
            edge_1.succeed("ip addr show eth1 | grep '10.99.0.20/24' >/dev/null")
            edge_1.fail("ip addr show eth1 | grep '10.99.0.2/24' >/dev/null")
            edge_1.succeed("ip addr show virbr0 | grep '10.30.0.1/24' >/dev/null")
            edge_1.succeed("ip addr show eth4.10 | grep '10.10.10.1/24' >/dev/null")
            edge_1.succeed("ifstatecli --config /tmp/netif-live.yaml check")
            edge_1.succeed("ifstatecli --config /etc/ifstate/ifstate.yaml apply")
            edge_1.succeed("ip addr show eth1 | grep '10.99.0.2/24' >/dev/null")
            assert_ifstate_noop(edge_1)
            print("NETIF_IFSTATE_LIVE_OK")
        with subtest("a generation switch reconfigures the links live (U2)"):
            def main_default():
                routes = json.loads(edge_1.succeed("ip -j -4 route show default"))
                return [(r["gateway"], r["dev"], r["metric"]) for r in routes]

            assert main_default() == [("10.10.10.254", "eth4.10", 100)], main_default()
            table = json.loads(edge_1.succeed("ip -j -4 route show table 300"))
            assert [(r["dst"], r["gateway"], r["dev"]) for r in table] == [("default", "10.99.0.1", "eth1")], table
            assert edge_1.succeed("cat /proc/sys/net/ipv6/conf/eth1/ra_defrtr_metric").strip() == "100"
            assert edge_1.succeed("cat /proc/sys/net/ipv6/conf/eth4.10/ra_defrtr_metric").strip() == "100"
            assert edge_1.succeed("cat /proc/sys/net/ipv6/conf/eth4.10/accept_ra_defrtr").strip() == "0"
            assert edge_1.succeed("cat /proc/sys/net/ipv6/conf/eth1/accept_ra_defrtr").strip() == "1"
            boot_id = edge_1.succeed("cat /proc/sys/kernel/random/boot_id")
            bond_index = edge_1.succeed("cat /sys/class/net/agg0/ifindex")

            edge_1.succeed("/run/booted-system/specialisation/moved/bin/switch-to-configuration test >&2")
            edge_1.wait_until_succeeds("ip addr show eth1 | grep '10.99.0.30/24' >/dev/null", timeout=60)
            edge_1.fail("ip addr show eth1 | grep '10.99.0.2/24' >/dev/null")
            edge_1.wait_until_succeeds("ip -4 route show default | grep 'metric 150' >/dev/null", timeout=30)
            assert main_default() == [("10.10.10.254", "eth4.10", 150)], main_default()
            assert edge_1.succeed("cat /proc/sys/net/ipv6/conf/eth1/ra_defrtr_metric").strip() == "150"
            # untouched links were not recreated, and nothing rebooted
            assert edge_1.succeed("cat /sys/class/net/agg0/ifindex") == bond_index
            assert edge_1.succeed("cat /proc/sys/kernel/random/boot_id") == boot_id
            assert_ifstate_noop(edge_1)

            edge_1.succeed("/run/booted-system/bin/switch-to-configuration test >&2")
            edge_1.wait_until_succeeds("ip addr show eth1 | grep '10.99.0.2/24' >/dev/null", timeout=60)
            edge_1.fail("ip addr show eth1 | grep '10.99.0.30/24' >/dev/null")
            assert main_default() == [("10.10.10.254", "eth4.10", 100)], main_default()
            assert_ifstate_noop(edge_1)
            print("NETIF_SWITCH_OK")
        with subtest("operator tools: status, preview and the drift watch (N38, N41, N42)"):
            status = json.loads(edge_1.succeed("netif-status --json"))
            uplink = [l for l in status["links"] if l["interface"] == "eth1"][0]
            assert (uplink["instance"], uplink["link"], uplink["state"]) == ("lan", "uplink", "UP"), uplink
            assert "trusted" not in uplink, uplink
            assert "10.99.0.2/24" in uplink["addresses"], uplink
            assert status["ifstate"]["result"] == "success", status
            assert status["defaultRoutes"]["ipv4"][0]["metric"] == 100, status
            table = edge_1.succeed("netif-status")
            print(table)
            assert "dmz/dmz10" in table and "eth4.10" in table and "TRUST" not in table, table

            edge_1.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            # another built system: the preview names what it would change
            preview = edge_1.execute("netif-preview /run/booted-system/specialisation/moved")
            assert preview[0] == 2 and "would change:" in preview[1], preview
            edge_1.succeed("ip addr show eth1 | grep '10.99.0.2/24' >/dev/null")

            edge_1.succeed("systemctl list-timers --all | grep netif-drift.timer >/dev/null")
            edge_1.succeed("systemctl start netif-drift.service")
            assert json.loads(edge_1.succeed("netif-status --json"))["drift"] == "none"
            # someone else changes the network: the watch fails and changes nothing
            edge_1.succeed("ip addr add 10.99.0.99/24 dev eth1")
            edge_1.fail("systemctl start netif-drift.service")
            edge_1.succeed("journalctl -u netif-drift.service --no-pager | grep 'the network differs from the configuration' >/dev/null")
            edge_1.succeed("ip addr show eth1 | grep '10.99.0.99/24' >/dev/null")
            assert json.loads(edge_1.succeed("netif-status --json"))["drift"] == "DRIFT"
            edge_1.succeed("systemctl restart ifstate.service")
            edge_1.fail("ip addr show eth1 | grep '10.99.0.99/24' >/dev/null")
            edge_1.succeed("systemctl start netif-drift.service")
            assert_ifstate_noop(edge_1)
            print("NETIF_TOOLS_OK")

        with subtest("NIC found by permanent MAC under its logical name"):
            # Result is "success" before a unit ever ran: wait for the exit.
            edge.wait_until_succeeds("test $(systemctl show -p ExecMainExitTimestampMonotonic --value ifstate.service) != 0", timeout=120)
            edge.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            edge.succeed("ip addr show wan | grep '10.88.0.1/24' >/dev/null")
            edge.succeed("test \"$(cat /sys/class/net/wan/address)\" = '${mac}'")
            edge.fail("ip link show eth1")
            edge.succeed("systemctl restart ifstate.service")
            edge.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            edge.succeed("ip addr show wan | grep '10.88.0.1/24' >/dev/null")
            assert_ifstate_noop(edge)
            print("NETIF_MATCH_MAC_OK")

        with subtest("NIC found by udev path under its logical name (N26)"):
            edge.succeed("udevadm info -q property /sys/class/net/cloud1 | grep -x 'ID_PATH=${cloudPath}' >/dev/null")
            edge.succeed("test \"$(cat /sys/class/net/cloud1/address)\" = '${cloudMac}'")
            edge.succeed("ip addr show cloud1 | grep '10.89.0.1/24' >/dev/null")
            edge.succeed("test -e /etc/systemd/network/10-netif-cloud1.link")
            # udev renamed it, not IfState: no identify in the rendered config
            edge.fail("grep -A6 '^  cloud1:' /etc/ifstate/ifstate.yaml | grep identify >/dev/null")
            edge.fail("ip link show eth2")
            edge.fail("systemctl is-active systemd-networkd.service")
            # the path MTU is a published fact; the link keeps its MTU
            edge.succeed("ip link show cloud1 | grep 'mtu 1500' >/dev/null")
            print("NETIF_MATCH_PATH_OK")

        with subtest("a missing NIC fails ifstate.service loudly"):
            edge.execute("/run/current-system/specialisation/missing/bin/switch-to-configuration test >&2")
            edge.fail("systemctl start ifstate.service")
            edge.succeed("systemctl is-failed ifstate.service")
            edge.succeed("journalctl -b -u ifstate.service --no-pager | grep 'declared physical links missing after IfState apply: ghost' >/dev/null")
            # The rest of the configuration still applied.
            edge.succeed("ip addr show wan | grep '10.88.0.1/24' >/dev/null")
            print("NETIF_MATCH_MISSING_LOUD_OK")

        with subtest("back to the parent configuration"):
            edge.execute("/run/booted-system/bin/switch-to-configuration test >&2")
            edge.succeed("systemctl reset-failed ifstate.service")
            edge.succeed("systemctl start ifstate.service")
            edge.succeed("test $(systemctl show -p Result --value ifstate.service) = success")

        print("NETIF_MATCH_OK")

        print("NETIF_OK")
    except Exception:
        for command in [
            "ip -br addr >&2",
            "ip -d link >&2",
            "ip rule >&2; ip route show table all >&2",
            "journalctl -u ifstate.service --no-pager -l | tail -n 120 >&2",
        ]:
            edge_1.execute(command)
        for command in [
            "ip -br link >&2; ip -br addr >&2",
            "cat /etc/ifstate/ifstate.yaml >&2",
            "journalctl -b -u ifstate.service --no-pager | tail -n 120 >&2",
        ]:
            edge.execute(command)
        raise
  '';
}
