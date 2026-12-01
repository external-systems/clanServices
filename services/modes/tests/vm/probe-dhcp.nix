# netif-probe-dhcp: THROWAWAY probe suite of the repo-wide review, part 2
# (NETIF-3, NETIF-8, NETIF-10). FINDING lines only. Round 3 adds probe H
# (the sysctl baseline and ARP on NetworkManager links).
#
#   srv   VLAN 1 the real gateway 192.168.1.1; VLAN 2 a rogue DHCP server
#         (options 121, 33, 249, 26, 6); VLAN 3 rogue router
#         advertisements; VLAN 4 a DHCP server with a rogue mask; VLAN 5
#         an honest DHCP server; VLAN 6 the declared link 10.9.0.0/24
#   nm    NetworkManager mode: uplink (static), side (DHCPv4, no
#         default), ral (`ra = true`, no default)
#   ifs   IfState mode: the same three links (the control), `masked`
#         (DHCPv4, no default; VLAN 4), `inner` 10.9.0.2/24 (VLAN 6)
#   wan2  IfState mode: uplink without a gateway, `wanb` a DHCPv4 link
#         with its own table and no main default (the lease path, N21)
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  three = last: {
    uplink = {
      interface = "eth1";
      static = {
        ipv4 = ["192.168.1.${toString last}/24"];
        ipv6 = ["2001:db8:1::${toString last}/64"];
      };
      gateway = {
        ipv4 = "192.168.1.1";
        ipv6 = "2001:db8:1::1";
      };
    };
    side = {
      interface = "eth2";
      dhcp.ipv4 = true;
      defaultRoute = {
        ipv4 = false;
        ipv6 = false;
      };
    };
    ral = {
      interface = "eth3";
      ra = true;
      defaultRoute.ipv6 = false;
    };
  };
in {
  name = "netif-probe-dhcp";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = lib.genAttrs ["srv" "nm" "ifs" "wan2"] (_: {});
      instances = {
        modes = {
          module.name = "modes";
          module.input = "self";
          roles.default.machines.nm.settings.modes.default.manager = "networkmanager";
        };
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            nm.settings.links = three 3;
            ifs.settings.links =
              three 2
              // {
                masked = {
                  interface = "eth4";
                  dhcp.ipv4 = true;
                  defaultRoute = {
                    ipv4 = false;
                    ipv6 = false;
                  };
                };
                inner = {
                  interface = "eth5";
                  static.ipv4 = ["10.9.0.2/24"];
                  defaultRoute.ipv6 = false;
                };
              };
            wan2.settings.links = {
              uplink = {
                interface = "eth1";
                static.ipv4 = ["192.168.1.4/24"];
              };
              wanb = {
                interface = "eth2";
                dhcp.ipv4 = true;
                defaultRoute.ipv4 = false;
                routingPolicy = {
                  table = 302;
                  from = ["10.5.0.0/24"];
                };
              };
            };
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
      phys = addresses: {
        inherit addresses;
        link = {
          kind = "physical";
          state = "up";
        };
      };
    in {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          inherit ifstateOverlay;
          addresses = ["192.168.1.1/24" "2001:db8:1::1/64"];
          withBase = true;
        })
      ];
      virtualisation = {
        cores = 2;
        memorySize = 1024;
        vlans = [1 2 3 4 5 6];
      };
      networking = {
        firewall.enable = false;
        ifstate.settings.interfaces = {
          eth2 = phys ["198.51.100.66/24"];
          eth3 = phys ["2001:db8:3::66/64"];
          eth4 = phys ["10.9.0.130/25"];
          eth5 = phys ["10.5.0.1/24"];
          eth6 = phys ["10.9.0.200/24"];
        };
      };
      boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;
      services.resolved.enable = lib.mkForce false;
      environment.systemPackages = [
        pkgs.dnsmasq
        pkgs.tcpdump
        (pkgs.python3.withPackages (ps: [ps.scapy]))
      ];
      systemd.services = {
        rogue-side = dnsmasq "rogue-side" (
          "--interface=eth2 --dhcp-range=198.51.100.100,198.51.100.150,255.255.255.0,10m"
          + " --dhcp-option-force=121,0.0.0.0/1,198.51.100.66,128.0.0.0/1,198.51.100.66,192.168.1.1/32,198.51.100.66,10.42.0.0/16,198.51.100.66"
          + " --dhcp-option-force=249,0.0.0.0/1,198.51.100.66,128.0.0.0/1,198.51.100.66"
          + " --dhcp-option-force=33,203.0.113.9,198.51.100.66"
          + " --dhcp-option-force=26,576 --dhcp-option-force=6,198.51.100.66 --address=/#/198.51.100.66"
        );
        dhcp-wanb = dnsmasq "dhcp-wanb" "--port=0 --interface=eth5 --dhcp-range=10.5.0.100,10.5.0.150,255.255.255.0,10m --dhcp-option=3,10.5.0.1";
      };
      services.radvd = {
        enable = true;
        config = ''
          interface eth3 {
            AdvSendAdvert on;
            AdvDefaultPreference high;
            MaxRtrAdvInterval 4;
            MinRtrAdvInterval 3;
            AdvLinkMTU 1280;
            AdvCurHopLimit 1;
            prefix 2001:db8:bad3::/64 {};
            route 2001:db8:f00d::/48 {};
            route 2001:db8:1::/65 {};
            RDNSS 2001:db8:3::66 {};
            nat64prefix 64:ff9b::/96 {};
          };
        '';
      };
      # started by the test
      systemd.services.radvd.wantedBy = lib.mkForce [];
      # probe I24 (2026-11-30): a raw RA sender, no scapy. Usage:
      # ra.py <iface> <cur-hop-limit> <router-lifetime> [pref64-prefix]
      environment.etc."probe/ra.py".text = ''
        import socket
        import struct
        import sys

        iface, hop, life = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
        pref64 = sys.argv[4] if len(sys.argv) > 4 else None
        index = socket.if_nametoindex(iface)
        sock = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_UNICAST_HOPS, 255)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, index)
        # type 134, code 0, checksum (kernel), cur hop limit, flags, router lifetime, reachable, retrans
        body = struct.pack("!BBHBBHII", 134, 0, 0, hop, 0, life, 0, 0)
        if pref64:
            # RFC 8781: type 38, length 2 (16 bytes), scaled lifetime 600 s (75 << 3) | PLC 0 (/96), 96 bits of prefix
            body += struct.pack("!BBH", 38, 2, (75 << 3) | 0) + socket.inet_pton(socket.AF_INET6, pref64)[:12]
        for _ in range(3):
            sock.sendto(body, ("ff02::1", 0, 0, index))
        print(f"sent 3 RAs on {iface}: hop limit {hop}, router lifetime {life}, pref64 {pref64}, {len(body)} bytes")
      '';
    };
    nm = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize = 1536;
        vlans = [1 2 3];
      };
      environment.systemPackages = [pkgs.jq pkgs.tcpdump];
      networking.networkmanager.unmanaged = ["interface-name:eth0"];
      # NETIF-6: the same mode name with another manager, and another
      # name with the same manager
      specialisation = {
        flip.configuration.clanServices.networking.modes = lib.mkForce {default.manager = "ifstate";};
        named.configuration.clanServices.networking = {
          modes = lib.mkForce {
            default.manager = "networkmanager";
            developer.manager = "networkmanager";
          };
          currentMode = "developer";
        };
      };
    };
    ifs = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize = 1024;
        vlans = [1 2 3 4 6];
      };
      environment.systemPackages = [pkgs.jq pkgs.tcpdump];
      clanServices.netif.guard.timeout = 10;
    };
    wan2 = {pkgs, ...}: {
      virtualisation = {
        cores = 1;
        memorySize = 1024;
        vlans = [1 5];
      };
      environment.systemPackages = [pkgs.jq];
      clanServices.netif.guard.timeout = 15;
    };
  };

  testScript = ''
    import json
    import time

    ${import ../../../../tests/suite-lib.nix}


    def finding(key, text):
        print(f"FINDING {key} {text}")


    def one(machine, cmd):
        """The output of a command on one line; never fails."""
        return " ; ".join(line.strip() for line in machine.execute(f"({cmd}) 2>&1")[1].strip().splitlines())


    def addr(machine, dev, flag="-4"):
        """The global addresses of a link, with their prefix lengths."""
        try:
            data = json.loads(machine.execute(f"ip -j {flag} addr show dev {dev}")[1] or "[]")
        except ValueError:
            return "?"
        return " ".join(f"{i['local']}/{i['prefixlen']}" for link in data for i in link.get("addr_info", []) if i.get("scope") == "global")


    def routes(machine, flag, dev):
        skip = ("local", "broadcast", "fe80", "ff00", "multicast", "anycast")
        lines = machine.execute(f"ip {flag} route show table all dev {dev}")[1].strip().splitlines()
        return " ; ".join(line.strip() for line in lines if not line.startswith(skip))


    def status_of(machine, field):
        try:
            return json.loads(machine.execute("cat /run/netif/guard/status.json")[1]).get(field)
        except ValueError:
            return "none"


    def lease_view(machine, tag):
        """What a rogue DHCPv4 lease on eth2 and a rogue RA on eth3 left."""
        finding(tag, f"eth2 address: {addr(machine, 'eth2')}")
        finding(tag, f"eth2 routes (all tables): {routes(machine, '-4', 'eth2')}")
        for target in ["203.0.113.9", "192.168.1.1", "10.42.0.9", "8.8.8.8", "200.1.1.1"]:
            finding(tag, f"route get {target}: {one(machine, f'ip route get {target} | head -n1')}")
        finding(tag, f"eth2 link mtu: {one(machine, 'cat /sys/class/net/eth2/mtu')}")
        finding(tag, f"DNS eth2: {one(machine, 'resolvectl dns eth2; resolvectl default-route eth2')}")
        finding(tag, f"query example.test: {one(machine, 'resolvectl query --legend=no example.test')}")
        finding(tag, f"eth3 global v6: {addr(machine, 'eth3', '-6')}")
        finding(tag, f"eth3 v6 routes: {routes(machine, '-6', 'eth3')}")
        finding(tag, f"route get 2001:db8:1::1 (the declared uplink gateway): {one(machine, 'ip -6 route get 2001:db8:1::1 | head -n1')}")
        finding(tag, f"v6 defaults: {one(machine, 'ip -6 route show default')}")
        finding(tag, f"eth3 v6 mtu / hop_limit: {one(machine, 'cat /proc/sys/net/ipv6/conf/eth3/mtu /proc/sys/net/ipv6/conf/eth3/hop_limit')}")
        finding(tag, f"DNS eth3: {one(machine, 'resolvectl dns eth3')}")


    start_all()
    srv.wait_for_unit("multi-user.target", timeout=300)
    for machine in [nm, ifs, wan2]:
        try:
            machine.wait_for_unit("multi-user.target", timeout=300)
        except Exception as error:
            finding("BOOT", f"{machine.name} did not reach multi-user.target: {error}")

    with subtest("probe I24: PREF64 and hop-limit attacks with a custom sender, both modes"):
        nm.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep 198.51.100.1 >/dev/null", timeout=120)
        for machine in [srv, nm, ifs]:
            direction = "out" if machine is srv else "in"
            machine.succeed(f"systemd-run --unit i24cap sh -c \"PATH=/run/current-system/sw/bin; timeout 10 tcpdump -l -p -n -vv -Q {direction} -i eth3 'icmp6 and ip6[40] == 134' > /tmp/i24.txt 2>&1\"")
        for machine in [nm, ifs]:
            finding("I24", f"{machine.name} before: hop_limit eth3/all={one(machine, 'cat /proc/sys/net/ipv6/conf/eth3/hop_limit /proc/sys/net/ipv6/conf/all/hop_limit')}; accept_ra_min_hop_limit eth3={one(machine, 'cat /proc/sys/net/ipv6/conf/eth3/accept_ra_min_hop_limit')}; accept_ra eth3={one(machine, 'cat /proc/sys/net/ipv6/conf/eth3/accept_ra')}")
        time.sleep(2)
        finding("I24", f"sender: {one(srv, 'python3 /etc/probe/ra.py eth3 1 0 64:ff9b::')}")
        time.sleep(9)
        finding("I24", f"CONTROL on the wire at the sender (-vv): {one(srv, 'cat /tmp/i24.txt')[:900]}")
        for machine in [nm, ifs]:
            seen = machine.execute("cat /tmp/i24.txt")[1]
            finding("I24", f"{machine.name}: RA arrived: {'router advertisement' in seen}; hop limit 1 shown: {'hop limit 1,' in seen}; option 38 shown: {'38' in seen or 'pref64' in seen.lower()}")
            finding("I24", f"{machine.name} after: hop_limit eth3/all={one(machine, 'cat /proc/sys/net/ipv6/conf/eth3/hop_limit /proc/sys/net/ipv6/conf/all/hop_limit')}")
            srv.execute(f"systemctl reset-failed i24hl-{machine.name} 2>/dev/null; rm -f /tmp/i24hl.txt")
            srv.succeed(f"systemd-run --unit i24hl-{machine.name} sh -c \"PATH=/run/current-system/sw/bin; timeout 6 tcpdump -l -p -n -v -Q in -i eth3 'icmp6 and ip6[40] == 128' > /tmp/i24hl.txt 2>&1 || true\"")
            time.sleep(1)
            srv_ll = srv.succeed("ip -6 -o addr show dev eth3 scope link | awk '{print $4}' | cut -d/ -f1").strip()
            machine.execute(f"ping -6 -c 2 -W 1 {srv_ll}%eth3")
            time.sleep(6)
            finding("I24", f"{machine.name}: hop limit of its echo requests to srv on eth3: {one(srv, 'grep -oE \"hlim [0-9]+\" /tmp/i24hl.txt | sort | uniq -c')}")
        finding("I24 NM", f"PREF64 taken? {one(nm, 'nmcli -f IP6 device show eth3 | grep -i -e pref -e nat64 -e clat; ip -br link | grep -i clat; journalctl -b -u NetworkManager --no-pager | grep -i -e pref64 -e clat | tail -n 3')}")
        finding("I24 NM", f"NetworkManager clat setting: {one(nm, 'nmcli -f ipv6.clat connection show netif-eth3 2>&1')}")
        finding("I24 IFSTATE", f"PREF64 taken? {one(ifs, 'ip -br link | grep -i clat; ip -6 route show table all | grep 64:ff9b; ls /run/netif 2>/dev/null')}")
        # the same attack on a link with ra = false (the uplink)
        finding("I24", f"sender on the uplink: {one(srv, 'python3 /etc/probe/ra.py eth1 1 0')}")
        time.sleep(3)
        for machine in [nm, ifs]:
            finding("I24", f"{machine.name} uplink (ra = false) after: hop_limit eth1={one(machine, 'cat /proc/sys/net/ipv6/conf/eth1/hop_limit')}; accept_ra eth1={one(machine, 'cat /proc/sys/net/ipv6/conf/eth1/accept_ra')}")

    with subtest("netif8: the hostile DHCP server and router advertisement, NetworkManager mode beside IfState mode"):
        print_versions(ifs, ["kernel", "ifstate", "dhcpcd"])
        finding("NETIF-8", f"nm: NetworkManager {one(nm, 'NetworkManager --version')}; mode {one(nm, 'cat /run/netif/mode')}; ifstate unit: {one(nm, 'systemctl is-active ifstate.service')}; connections: {one(nm, 'nmcli -t -f NAME,DEVICE,STATE connection show')}")
        print(nm.execute("cat /run/NetworkManager/system-connections/netif-eth2.nmconnection /run/NetworkManager/system-connections/netif-eth3.nmconnection 2>&1")[1])
        nm.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep 198.51.100.1 >/dev/null", timeout=120)
        ifs.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep 198.51.100.1 >/dev/null", timeout=120)
        # the advertisement: proof that it arrives on both
        for machine in [nm, ifs]:
            machine.succeed("systemd-run --unit ra-cap sh -c \"PATH=/run/current-system/sw/bin; timeout 12 tcpdump -l -p -n -v -Q in -i eth3 'icmp6 and ip6[40] == 134' > /tmp/ra-cap.txt 2>&1\"")
        time.sleep(2)
        srv.succeed("systemctl restart radvd")
        # one more advertisement with a PREF64 option (RFC 8781), by hand
        srv.execute(
            "python3 -c \"from scapy.all import *; import socket; "
            "pref = ICMPv6NDOptUnknown(type=38, len=2, data=bytes([0x07, 0x08]) + socket.inet_pton(socket.AF_INET6, '64:ff9b::')[:12]); "
            "send(IPv6(dst='ff02::1')/ICMPv6ND_RA(routerlifetime=0)/pref, iface='eth3', count=3, inter=1, verbose=0)\" 2>&1"
        )
        time.sleep(14)
        for machine in [nm, ifs]:
            seen = machine.execute("cat /tmp/ra-cap.txt")[1]
            finding("NETIF-8", f"CONTROL {machine.name}: the advertisement arrives on eth3: prefix={'2001:db8:bad3::/64' in seen} route-info={'2001:db8:f00d::/48' in seen} more-specific={'2001:db8:1::/65' in seen} rdnss={'rdnss' in seen} mtu={'mtu' in seen} pref64={'pref64' in seen or 'type 38' in seen or '64:ff9b' in seen}")
        lease_view(nm, "NETIF-8 NM")
        lease_view(ifs, "NETIF-8 IFSTATE(control)")
        finding("NETIF-8 NM", f"device eth3: {one(nm, 'nmcli -t device show eth3')}")
        finding("NETIF-8", f"radvd on srv: {one(srv, 'systemctl is-active radvd; journalctl -b -u radvd --no-pager | tail -n 3')}")
        finding("NETIF-8 NM", f"clat/nat64 links or routes: {one(nm, 'ip -br link | grep -i -e clat -e nat64; ip -6 route show table all | grep 64:ff9b; nmcli -f IP6 device show eth3 | grep -i -e pref -e nat64')}")
        finding("NETIF-8 NM", f"pref64/clat in the journal: {one(nm, 'journalctl -b -u NetworkManager --no-pager | grep -i -c -e pref64 -e clat -e nat64')}")
        finding("NETIF-8 NM", f"eth3 kernel RA keys: {one(nm, 'cd /proc/sys/net/ipv6/conf/eth3 && grep . accept_ra accept_ra_defrtr accept_ra_pinfo accept_ra_rt_info_max_plen accept_ra_mtu')}")
        # can the attacker pull the victim's traffic to the gateway?
        srv.succeed("systemd-run --unit hijack sh -c \"PATH=/run/current-system/sw/bin; timeout 8 tcpdump -l -p -n -Q in -i eth2 'icmp and dst host 192.168.1.1' > /tmp/hijack.txt 2>&1\"")
        time.sleep(2)
        nm.execute("ping -c 3 -W 1 192.168.1.1")
        time.sleep(7)
        finding("NETIF-8 NM", f"pings of the real gateway 192.168.1.1 that arrived on the ROGUE link: {one(srv, 'grep -c ICMP /tmp/hijack.txt')}")

    with subtest("netif8 fix probe: NetworkManager connection settings"):
        steps = [
            ("ipv4.ignore-auto-routes yes", "nmcli connection modify netif-eth2 ipv4.ignore-auto-routes yes"),
            ("ipv4.ignore-auto-dns yes", "nmcli connection modify netif-eth2 ipv4.ignore-auto-dns yes"),
            ("ethernet.mtu 1500", "nmcli connection modify netif-eth2 802-3-ethernet.mtu 1500"),
            ("ipv6.ignore-auto-routes yes", "nmcli connection modify netif-eth3 ipv6.ignore-auto-routes yes"),
            ("ipv6.ignore-auto-dns yes", "nmcli connection modify netif-eth3 ipv6.ignore-auto-dns yes"),
            ("ipv6.never-default yes", "nmcli connection modify netif-eth3 ipv6.never-default yes"),
            ("ipv6.mtu 1500", "nmcli connection modify netif-eth3 ipv6.mtu 1500"),
        ]
        for label, cmd in steps:
            code, out = nm.execute(cmd + " 2>&1")
            finding("NETIF-8 FIX", f"{label}: rc={code} {out.strip()}")
        finding("NETIF-8 FIX", f"up: {one(nm, 'nmcli connection up netif-eth2; nmcli connection up netif-eth3')}")
        nm.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep 198.51.100.1 >/dev/null", timeout=60)
        time.sleep(15)
        lease_view(nm, "NETIF-8 FIX NM")
        finding("NETIF-8 FIX NM", f"CONTROL the lease and the advertised prefix are still used: eth2={addr(nm, 'eth2')} eth3={addr(nm, 'eth3', '-6')} uplink gateway answers={nm.execute('ping -c1 -W2 192.168.1.1')[0] == 0}")
        srv.succeed("systemctl stop radvd")

    with subtest("probe I25: a hostile LAN in a NetworkManager mode, on a link that owns the DHCP default"):
        srv.succeed("systemctl restart radvd")
        nm.succeed("ip route del default via 192.168.1.1 dev eth1 || true")
        variants = [
            ("today's default-owning profile: never-default no, auto routes on", "ipv4.never-default no ipv4.ignore-auto-routes no ipv4.ignore-auto-dns no"),
            ("fix candidate: never-default no, ignore-auto-routes yes, ignore-auto-dns yes", "ipv4.never-default no ipv4.ignore-auto-routes yes ipv4.ignore-auto-dns yes"),
        ]
        for label, settings in variants:
            finding("I25", f"[{label}] modify: {one(nm, f'nmcli connection modify netif-eth2 {settings} && nmcli connection up netif-eth2')}")
            nm.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep 198.51.100.1 >/dev/null", timeout=60)
            time.sleep(8)
            finding("I25", f"[{label}] eth2 routes: {one(nm, 'ip -4 route show dev eth2')}")
            finding("I25", f"[{label}] defaults: {one(nm, 'ip -4 route show default')}")
            finding("I25", f"[{label}] route get 8.8.8.8 / 192.168.1.1 / 10.42.0.9: {one(nm, 'ip route get 8.8.8.8 | head -n1; ip route get 192.168.1.1 | head -n1; ip route get 10.42.0.9 | head -n1')}")
            finding("I25", f"[{label}] DNS: {one(nm, 'resolvectl dns eth2; resolvectl domain eth2')}")
        finding("I25", f"privacy addresses on the RA link: {one(nm, 'ip -6 -br addr show dev eth3')}; addr-gen-mode {one(nm, 'nmcli -g ipv6.addr-gen-mode,ipv6.ip6-privacy connection show netif-eth3')}")
        nm.succeed("ip route replace default via 192.168.1.1 dev eth1")
        srv.succeed("systemctl stop radvd")

    with subtest("probe N25: the dispatcher hook: settings refuse the lease's routes, the hook adds only its default"):
        hook = """#!/bin/sh
    PATH=/run/current-system/sw/bin:$PATH
    [ "$DEVICE_IFACE" = eth2 ] || exit 0
    env | grep -E '^(DHCP4_|IP4_|NM_DISPATCHER_ACTION|CONNECTION_ID)' > /run/n25-env-$2
    case "$2" in
      up|dhcp4-change)
        gw=$(echo "$DHCP4_ROUTERS" | cut -d' ' -f1)
        [ -n "$gw" ] || exit 0
        ip route replace default via "$gw" dev "$DEVICE_IFACE" proto dhcp metric 100 ;;
    esac
    """
        nm.succeed("mkdir -p /etc/NetworkManager/dispatcher.d; ls -ld /etc/NetworkManager/dispatcher.d; systemctl is-enabled NetworkManager-dispatcher.service || true")
        nm.succeed("cat > /etc/NetworkManager/dispatcher.d/50-netif-default <<'EOF'\n" + "\n".join(line[4:] if line.startswith("    ") else line for line in hook.splitlines()) + "\nEOF\nchmod 0755 /etc/NetworkManager/dispatcher.d/50-netif-default; chown root:root /etc/NetworkManager/dispatcher.d/50-netif-default")
        nm.succeed("ip route del default via 192.168.1.1 dev eth1 || true")
        srv.succeed("systemctl restart radvd")
        finding("N25", f"modify: {one(nm, 'nmcli connection modify netif-eth2 ipv4.never-default no ipv4.ignore-auto-routes yes ipv4.ignore-auto-dns yes && nmcli connection up netif-eth2')}")
        nm.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep 198.51.100.1 >/dev/null", timeout=60)
        time.sleep(8)
        finding("N25", f"dispatcher env (up): {one(nm, 'cat /run/n25-env-up 2>&1; ls /run/n25-env-* 2>&1')}")
        finding("N25", f"eth2 routes: {one(nm, 'ip -4 route show dev eth2')}")
        finding("N25", f"defaults: {one(nm, 'ip -4 route show default')}")
        finding("N25", f"route get 8.8.8.8 / 192.168.1.1 / 10.42.0.9: {one(nm, 'ip route get 8.8.8.8 | head -n1; ip route get 192.168.1.1 | head -n1; ip route get 10.42.0.9 | head -n1')}")
        finding("N25", f"DNS on eth2: {one(nm, 'resolvectl dns eth2; resolvectl domain eth2')}")
        finding("N25", f"MTU of eth2 (rogue option 26): {one(nm, 'cat /sys/class/net/eth2/mtu')}")
        finding("N25", f"second up (renew path): {one(nm, 'nmcli connection up netif-eth2 >/dev/null; sleep 6; ip -4 route show default')}")
        finding("N25", f"journal of the dispatcher: {one(nm, 'journalctl -u NetworkManager-dispatcher --no-pager -o cat | tail -n 6')}")
        finding("N25", f"down: {one(nm, 'nmcli connection down netif-eth2 >/dev/null; sleep 3; ip -4 route show default; ip -4 route show dev eth2')}")
        finding("N25", f"up again: {one(nm, 'nmcli connection up netif-eth2 >/dev/null; sleep 8; ip -4 route show default')}")
        finding("N25", f"NM RA sysctls on eth3 (accept_ra, min_hop_limit): {one(nm, 'sysctl net.ipv6.conf.eth3.accept_ra net.ipv6.conf.eth3.accept_ra_min_hop_limit')}")
        nm.succeed("rm -f /etc/NetworkManager/dispatcher.d/50-netif-default")
        nm.succeed("nmcli connection modify netif-eth2 ipv4.never-default yes; nmcli connection up netif-eth2 || true")
        nm.succeed("ip route replace default via 192.168.1.1 dev eth1")
        srv.succeed("systemctl stop radvd")

    with subtest("probe H (round 3): the netif sysctl baseline on NetworkManager links"):
        KEYS4 = ["accept_redirects", "secure_redirects", "send_redirects", "accept_source_route", "arp_ignore", "arp_announce", "rp_filter"]
        KEYS6 = ["accept_redirects", "accept_source_route", "accept_ra", "autoconf", "accept_ra_defrtr", "accept_ra_pinfo", "accept_ra_rt_info_max_plen", "accept_ra_mtu", "accept_ra_min_hop_limit"]

        def table(machine, links):
            out = {}
            for l in links:
                v4 = one(machine, " ; ".join(f"cat /proc/sys/net/ipv4/conf/{l}/{k}" for k in KEYS4))
                v6 = one(machine, " ; ".join(f"cat /proc/sys/net/ipv6/conf/{l}/{k}" for k in KEYS6))
                out[l] = {"v4 " + ",".join(KEYS4): v4, "v6 " + ",".join(KEYS6): v6}
            return out

        finding("H1", f"nm (NetworkManager) per-link values: {table(nm, ['eth1', 'eth2', 'eth3'])}")
        finding("H1", f"ifs (IfState) per-link values (control): {table(ifs, ['eth1', 'eth2', 'eth3'])}")
        finding("H1", f"nm default/all: {table(nm, ['default', 'all'])}")
        finding("H1", f"nm sysctl.d files with the baseline: {one(nm, 'grep -rhE \"arp_ignore|min_hop_limit|accept_redirects\" /etc/sysctl.d/ 2>/dev/null | head -n 8')}")

        def addr4(machine, dev):
            return machine.succeed(f"ip -4 -o addr show dev {dev} | awk '{{print $4}}' | cut -d/ -f1 | head -n1").strip()

        arp = (
            "import sys\n"
            "from scapy.all import ARP, Ether, srp, conf\n"
            "conf.verb = 0\n"
            "iface, target, src = sys.argv[1], sys.argv[2], sys.argv[3]\n"
            "ans, _ = srp(Ether(dst='ff:ff:ff:ff:ff:ff') / ARP(pdst=target, psrc=src), iface=iface, timeout=2, retry=1)\n"
            "print(len(ans), [r.hwsrc for _, r in ans])\n"
        )
        srv.succeed(f"cat > /tmp/arp.py <<'EOF'\n{arp}EOF")

        def arp_ask(target, label):
            return one(srv, f"python3 /tmp/arp.py eth1 {target} 192.168.1.1")

        nm_eth2, ifs_eth2 = addr4(nm, "eth2"), addr4(ifs, "eth2")
        finding("H2", f"addresses: nm eth2 {nm_eth2}, ifs eth2 {ifs_eth2}; nm eth1 mac {one(nm, 'cat /sys/class/net/eth1/address')}, ifs eth1 mac {one(ifs, 'cat /sys/class/net/eth1/address')}")
        finding("H2", f"ARP on VLAN 1 for nm's eth2 address (another link's; replies, macs): {arp_ask(nm_eth2, 'nm')}")
        finding("H2", f"ARP on VLAN 1 for ifs's eth2 address (control, IfState): {arp_ask(ifs_eth2, 'ifs')}")
        finding("H2", f"ARP on VLAN 1 for nm's eth1 address (its own: must answer): {arp_ask(addr4(nm, 'eth1'), 'nm')}")
        # fix candidate A: per-link keys in sysctl.d for the links netif knows, applied by systemd-sysctl (also on link add via udev)
        conf = "\n".join(
            [f"net.ipv4.conf.{l}.arp_ignore = 1\nnet.ipv4.conf.{l}.arp_announce = 2" for l in ["eth1", "eth2", "eth3"]]
            + [f"net.ipv6.conf.{l}.accept_ra_min_hop_limit = 64\nnet.ipv6.conf.{l}.accept_ra_rt_info_max_plen = 0\nnet.ipv6.conf.{l}.accept_ra_mtu = 0" for l in ["eth1", "eth2", "eth3"]]
        )
        nm.succeed(f"cat > /etc/sysctl.d/90-netif-links.conf <<'EOF'\n{conf}\nEOF")
        finding("H3", f"systemd-sysctl restart: {one(nm, 'systemctl restart systemd-sysctl && echo ok')}")
        finding("H3", f"nm values after systemd-sysctl: {table(nm, ['eth2', 'eth3'])}")
        finding("H3", f"nm values after NetworkManager reconnects eth2 and eth3: {one(nm, 'nmcli connection up netif-eth2 >/dev/null; nmcli connection up netif-eth3 >/dev/null; sleep 5; echo done')} {table(nm, ['eth2', 'eth3'])}")
        finding("H3", f"nm values after a NetworkManager restart: {one(nm, 'systemctl restart NetworkManager; sleep 10; echo done')} {table(nm, ['eth2', 'eth3'])}")
        nm.wait_until_succeeds("ip -4 -o addr show dev eth2 | grep -E 'inet ' >/dev/null", timeout=60)
        finding("H3", f"ARP on VLAN 1 for nm's eth2 address with the fix (must not answer): {arp_ask(addr4(nm, 'eth2'), 'nm')}")
        finding("H3", f"ARP on VLAN 1 for nm's eth1 address with the fix (must answer): {arp_ask(addr4(nm, 'eth1'), 'nm')}")
        finding("H3", f"controls: nm reaches the gateway {nm.execute('ping -c 2 -W 2 192.168.1.1')[0] == 0}; eth3 IPv6 (RA link) {one(nm, 'ip -6 -br addr show dev eth3')}")
        # hot plug: the same keys on a link that appears later (udev runs systemd-sysctl --prefix for the new link)
        nm.succeed("printf 'net.ipv4.conf.hp0.arp_ignore = 1\\n' >> /etc/sysctl.d/90-netif-links.conf; ip link add hp0 type dummy")
        time.sleep(3)
        finding("H4", f"a link added later (dummy hp0) gets its key through udev: arp_ignore={one(nm, 'cat /proc/sys/net/ipv4/conf/hp0/arp_ignore')}")
        nm.succeed("ip link del hp0; rm -f /etc/sysctl.d/90-netif-links.conf")

    with subtest("netif10: the mask of a lease is a route"):
        finding("NETIF-10", f"CONTROL before the lease: route get 10.9.0.200: {one(ifs, 'ip route get 10.9.0.200 | head -n1')}; ping={ifs.execute('ping -c1 -W2 10.9.0.200')[0] == 0}; route get 10.77.1.1: {one(ifs, 'ip route get 10.77.1.1 | head -n1')}")
        srv.succeed(
            "systemd-run --unit rogue-mask dnsmasq --keep-in-foreground --port=0 --interface=eth4 --bind-interfaces"
            " --dhcp-range=10.9.0.140,10.9.0.150,255.255.255.128,2m --dhcp-leasefile=/run/rogue-mask.leases --pid-file=/run/rogue-mask.pid"
        )
        took = seconds_until(ifs, "ip -4 -o addr show dev eth4 | grep 10.9.0.1 >/dev/null", limit=120)
        finding("NETIF-10", f"/25 inside the declared 10.9.0.0/24 (lease after {took} s): eth4 address: {addr(ifs, 'eth4')}; eth4 routes: {one(ifs, 'ip -4 route show dev eth4')}; route get 10.9.0.200: {one(ifs, 'ip route get 10.9.0.200 | head -n1')}; route get 10.9.0.20: {one(ifs, 'ip route get 10.9.0.20 | head -n1')}")
        code = ifs.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-10", f"the guard with that lease: rc={code} outcome={status_of(ifs, 'outcome')}")
        # fix probe A: a protected table for declared prefixes, ahead of main
        ifs.succeed("ip route add 10.9.0.0/24 dev eth5 table 250 && ip rule add to 10.9.0.0/24 lookup 250 priority 50")
        finding("NETIF-10 FIX-A", f"declared prefix in its own table ahead of main (rule priority 50): route get 10.9.0.200: {one(ifs, 'ip route get 10.9.0.200 | head -n1')}; ping={ifs.execute('ping -c1 -W2 10.9.0.200')[0] == 0}; lease still held: {addr(ifs, 'eth4')}")
        code = ifs.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-10 FIX-A", f"after an IfState apply (the rule and route are undeclared): rc={code} rule: {one(ifs, 'ip rule show priority 50')}; table 250: {one(ifs, 'ip route show table 250')}")
        ifs.execute("ip rule del priority 50; ip route flush table 250")
        # how dhcpcd reacts when its route or its address is taken away
        ifs.execute("ip route del 10.9.0.128/25 dev eth4")
        gone = one(ifs, "ip -4 route show dev eth4")
        time.sleep(10)
        after10 = one(ifs, "ip -4 route show dev eth4")
        took = seconds_until(ifs, "ip -4 route show dev eth4 | grep 10.9.0.128/25 >/dev/null", limit=100)
        finding("NETIF-10 FIX-B", f"the lease's subnet route deleted by hand: right after [{gone}]; 10 s later [{after10}]; back after {took} s (None = not within 100 s; renewal is at 60 s)")
        lease = addr(ifs, "eth4")
        ifs.execute(f"ip addr del {lease} dev eth4")
        took = seconds_until(ifs, "ip -4 -o addr show dev eth4 | grep 10.9.0.1 >/dev/null", limit=100)
        finding("NETIF-10 FIX-B", f"the lease address {lease} deleted by hand: back after {took} s; unit: {one(ifs, 'systemctl is-active netif-dhcpcd@eth4.service')}; journal: {one(ifs, 'journalctl -b -u netif-dhcpcd@eth4 --no-pager | tail -n 6')}")
        # the /8 mask
        srv.succeed("systemctl stop rogue-mask.service; rm -f /run/rogue-mask.leases")
        srv.succeed(
            "systemd-run --unit rogue-mask8 dnsmasq --keep-in-foreground --port=0 --interface=eth4 --bind-interfaces"
            " --dhcp-range=10.9.0.140,10.9.0.150,255.255.255.128,2m --dhcp-option-force=1,255.0.0.0 --dhcp-leasefile=/run/rogue-mask8.leases --pid-file=/run/rogue-mask8.pid"
        )
        ifs.succeed("systemctl restart netif-dhcpcd@eth4.service")
        took = seconds_until(ifs, "ip -4 -o addr show dev eth4 | grep 10.9.0.1 >/dev/null", limit=120)
        finding("NETIF-10", f"a /8 mask (lease after {took} s): eth4 address: {addr(ifs, 'eth4')}; eth4 routes: {one(ifs, 'ip -4 route show dev eth4')}; route get 10.77.1.1 (a private range the machine routes elsewhere): {one(ifs, 'ip route get 10.77.1.1 | head -n1')}; route get 10.9.0.200: {one(ifs, 'ip route get 10.9.0.200 | head -n1')}")
        # fix probe C: dhcpcd told to use a /32 whatever the server says
        ifs.succeed("systemctl stop netif-dhcpcd@eth4.service; sleep 1")
        ifs.succeed("(cat /run/netif/active/dhcpcd/eth4.conf; echo 'static subnet_mask=255.255.255.255') > /tmp/eth4-32.conf; cat /tmp/eth4-32.conf")
        ifs.succeed("systemd-run --unit probe-dhcpcd32 $(command -v dhcpcd) -B -f /tmp/eth4-32.conf eth4")
        took = seconds_until(ifs, "ip -4 -o addr show dev eth4 | grep 10.9.0.1 >/dev/null", limit=60)
        time.sleep(3)
        finding("NETIF-10 FIX-C", f"dhcpcd.conf 'static subnet_mask=255.255.255.255' with the /8 server (lease after {took} s): eth4 address: {addr(ifs, 'eth4')}; eth4 routes: {one(ifs, 'ip -4 route show dev eth4')}; route get 10.77.1.1: {one(ifs, 'ip route get 10.77.1.1 | head -n1')}; route get 10.9.0.200: {one(ifs, 'ip route get 10.9.0.200 | head -n1')}; journal: {one(ifs, 'journalctl -b -u probe-dhcpcd32 --no-pager | tail -n 8')}")
        finding("NETIF-10 FIX-C", f"CONTROL the server is still reachable over the /32 lease: ping 10.9.0.130 from eth4={ifs.execute('ping -c1 -W2 -I eth4 10.9.0.130')[0] == 0}")
        ifs.execute("systemctl stop probe-dhcpcd32.service")
        # fix probe D: netif's hook drops the lease's subnet route
        ifs.succeed("mkdir -p /var/lib/netif && touch /var/lib/netif/probe-mask && ip -4 addr flush dev eth4 && systemctl restart netif-dhcpcd@eth4.service")
        took = seconds_until(ifs, "ip -4 -o addr show dev eth4 | grep 10.9.0.1 >/dev/null", limit=60)
        time.sleep(3)
        finding("NETIF-10 FIX-D", f"the hook removes the subnet route, /8 server (lease after {took} s): eth4 address: {addr(ifs, 'eth4')}; eth4 routes: {one(ifs, 'ip -4 route show dev eth4')}; route get 10.77.1.1: {one(ifs, 'ip route get 10.77.1.1 | head -n1')}; route get 10.9.0.200: {one(ifs, 'ip route get 10.9.0.200 | head -n1')}")
        finding("NETIF-10 FIX-D", f"CONTROL the DHCP server answers over the host route: ping 10.9.0.130 -I eth4={ifs.execute('ping -c1 -W2 -I eth4 10.9.0.130')[0] == 0}")
        time.sleep(75)
        finding("NETIF-10 FIX-D", f"75 s later (past one renewal of the 120 s lease): eth4 address: {addr(ifs, 'eth4')}; eth4 routes: {one(ifs, 'ip -4 route show dev eth4')}; route get 10.77.1.1: {one(ifs, 'ip route get 10.77.1.1 | head -n1')}; renewals in the journal: {one(ifs, 'journalctl -b -u netif-dhcpcd@eth4 --no-pager | grep -c -e renew -e leased')}; unit: {one(ifs, 'systemctl is-active netif-dhcpcd@eth4.service')}")
        code = ifs.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-10 FIX-D", f"after an IfState apply: rc={code} eth4 routes: {one(ifs, 'ip -4 route show dev eth4')}")

    with subtest("netif3: the lease path with the service alone (N21)"):
        took = seconds_until(wan2, "ip -4 -o addr show dev eth2 | grep 10.5.0.1 >/dev/null", limit=120)
        finding("NETIF-3", f"lease on wanb after {took} s: {addr(wan2, 'eth2')}")
        finding("NETIF-3", f"manifest leases/defaults/gateways: {one(wan2, 'jq -c .leases,.defaults,.gateways /run/netif/active/manifest.json')}")
        finding("NETIF-3", f"dhcpcd file: {one(wan2, 'grep -e nogateway -e metric -e script /run/netif/active/dhcpcd/eth2.conf')}")
        finding("NETIF-3", f"every route of eth2, all tables: {routes(wan2, '-4', 'eth2')}; table 302: [{one(wan2, 'ip -4 route show table 302')}]; rules: {one(wan2, 'ip -4 rule')}")
        finding("NETIF-3", f"boot guard: outcome={status_of(wan2, 'outcome')} failed={status_of(wan2, 'failed')} unit={one(wan2, 'systemctl is-failed ifstate.service')}")
        code = wan2.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-3", f"a second run, the lease held: rc={code} outcome={status_of(wan2, 'outcome')} failed={status_of(wan2, 'failed')}")
        wan2.succeed("mkdir -p /var/lib/netif && touch /var/lib/netif/probe-hookenv && systemctl restart netif-dhcpcd@eth2.service")
        seconds_until(wan2, "ls /run/netif-dns/eth2.env.BOUND /run/netif-dns/eth2.env.REBOOT 2>/dev/null | grep env >/dev/null", limit=60)
        time.sleep(2)
        print("FINDING NETIF-3 hook environment (files): " + one(wan2, "ls /run/netif-dns/"))
        print("FINDING NETIF-3 hook environment dump:\n" + wan2.execute("for f in /run/netif-dns/eth2.env.*; do echo \"== $f\"; grep -v -E '^(PATH|PWD|SHLVL|_)=' $f; done")[1])
        wan2.succeed("touch /var/lib/netif/probe-n21 && systemctl restart netif-dhcpcd@eth2.service")
        took = seconds_until(wan2, "ip -4 route show table 302 | grep default >/dev/null", limit=60)
        leased = addr(wan2, "eth2").split("/")[0]
        finding("NETIF-3 FIX", f"the hook installs the table default (after {took} s): table 302: [{one(wan2, 'ip -4 route show table 302')}]; main defaults: [{one(wan2, 'ip -4 route show default')}]; route get 203.0.113.9 from the lease address: {one(wan2, f'ip route get 203.0.113.9 from {leased} | head -n1')}")
        code = wan2.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-3 FIX", f"the guard with the hook's route: rc={code} outcome={status_of(wan2, 'outcome')}; table 302 after the IfState apply: [{one(wan2, 'ip -4 route show table 302')}]")
        srv.succeed("systemctl stop dhcp-wanb.service; ip link set eth5 down")
        code = wan2.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-3 FIX", f"CONTROL the DHCP server's link down (the gateway silent): rc={code} outcome={status_of(wan2, 'outcome')}")
        srv.succeed("ip link set eth5 up; systemctl start dhcp-wanb.service")
        wan2.execute("systemctl stop netif-dhcpcd@eth2.service")
        time.sleep(2)
        finding("NETIF-3 FIX", f"the client stopped: table 302: [{one(wan2, 'ip -4 route show table 302')}]")

    with subtest("netif6: one manager per boot compares names"):
        finding("NETIF-6", f"booted: mode file={one(nm, 'cat /run/netif/mode')} NetworkManager={one(nm, 'systemctl is-active NetworkManager.service')} ifstate={one(nm, 'systemctl is-active ifstate.service')}")
        code, out = nm.execute("/run/booted-system/specialisation/named/bin/switch-to-configuration test 2>&1")
        finding("NETIF-6", f"switch to mode 'developer' with the SAME manager (NetworkManager): rc={code} said: {' '.join(out.split())[-400:]}")
        before = f"eth1=[{addr(nm, 'eth1')}] eth2=[{addr(nm, 'eth2')}]"
        code, out = nm.execute("/run/booted-system/specialisation/flip/bin/switch-to-configuration test 2>&1")
        time.sleep(5)
        finding("NETIF-6", f"switch to mode 'default' with ANOTHER manager (IfState), live: rc={code} said: {' '.join(out.split())[-600:]}")
        finding("NETIF-6", f"after it: mode file={one(nm, 'cat /run/netif/mode')} NetworkManager={one(nm, 'systemctl is-active NetworkManager.service')} ifstate.service result={one(nm, 'systemctl show -p Result --value ifstate.service')} guard={status_of(nm, 'outcome')} dhcpcd units={one(nm, 'systemctl list-units --no-legend --plain netif-dhcpcd@* | cut -c1-60')} addresses before {before} after eth1=[{addr(nm, 'eth1')}] eth2=[{addr(nm, 'eth2')}] NM processes={one(nm, 'pgrep -c NetworkManager')}")
        finding("NETIF-6", f"eth2 routes after the live manager change: {routes(nm, '-4', 'eth2')}; resolv: {one(nm, 'resolvectl dns eth2')}")

    print("NETIF_PROBE_DHCP_OK")
  '';
}
