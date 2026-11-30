# hostile-router: hostile actors against the `router` service. Hermetic:
# three test VLANs, no real network. The topology is the `router`
# suite's, smaller.
#
#   isp ── vlan 1 ── router ── vlan 2 ── client    (zone home, the victim)
#   (hostile WAN)       │          └──── intruder  (zone home, hostile)
#                       └───── vlan 3 ── node      (zone servers)
#
# The ISP is the router's real upstream (DHCPv4, DHCPv6 with a delegated
# prefix, router advertisements) and the attacker on the WAN at once.
#
# Every attack ends in one `verdict(id, safe, detail)`. The suite runs
# all of them, prints a `HOSTILE SAFE|GAP <id>` line each, and fails at
# the end when any is a gap. `info(...)` lines report behaviour the
# owner decides on. A new attack is a new verdict; never delete one to
# make the suite pass. A `control(...)` shows that an attack is real
# (it works against a legal target, or the probe finds what it looks
# for); a control that did not work fails the suite like a gap.
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  echo = import ../../../../lib/gateway/tests/vm/echo.nix;
  # the driver gives node N on vlan V the MAC 52:54:00:12:0V:0N; the
  # nodes sort as client, intruder, isp, node, router
  routerWanLinkLocal = "fe80::5054:ff:fe12:105";
  prefix = "2001:db8:1000";
  tools = pkgs: [
    pkgs.nmap
    pkgs.netcat-openbsd
    pkgs.curl
    pkgs.dig
    pkgs.tcpdump
    pkgs.jq
    (pkgs.python3.withPackages (ps: [ps.scapy]))
  ];
  # probe2 (review 2026-11-29): the forged packet shapes
  probeFiles = {
    environment.etc."probe2/forge.py".source = ./probe2-forge.py;
    environment.etc."probe2/ra.py".source = ./probe2-ra.py;
  };
  lanHost = vlan: {pkgs, ...}: {
    imports = [probeFiles];
    virtualisation = {
      cores = 1;
      memorySize = 1024;
      vlans = [vlan];
    };
    networking.firewall.enable = false;
    environment.systemPackages = tools pkgs;
    systemd.services.echo = {
      wantedBy = ["multi-user.target"];
      serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${echo pkgs [80]}";
    };
  };
in {
  name = "hostile-router";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = lib.genAttrs ["client" "intruder" "isp" "node" "router"] (_: {});
      instances = {
        wan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines.router.settings.links.wan = {
            interface = "eth1";
            # the IPv6 default comes from the ISP's advertisement (N48)
            ra = true;
            zone = "wan";
            dhcp = {
              ipv4 = true;
              ipv6 = true;
              prefixDelegation = {
                enable = true;
                hint = 60;
                assign = [
                  {
                    instance = "lan";
                    link = "home";
                    subnet = 1;
                  }
                  {
                    instance = "lan";
                    link = "servers";
                    subnet = 2;
                  }
                ];
              };
            };
          };
        };
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            # probe2 X-2: the deploy address is the home zone's
            router.settings.targetHost = true;
            router.settings.links = {
              home = {
                endpoint = true;
                interface = "eth2";
                zone = "home";
                static = {
                  ipv4 = ["192.168.10.1/24"];
                  ipv6 = ["fd00:10:1::1/64"];
                };
                ra = false;
              };
              servers = {
                interface = "eth3";
                zone = "servers";
                static = {
                  ipv4 = ["192.168.20.1/24"];
                  ipv6 = ["fd00:10:2::1/64"];
                };
                ra = false;
              };
            };
            client.settings.links.uplink = {
              interface = "eth1";
              dhcp.ipv4 = true;
              # SLAAC and the default from the router's CoreRAD (N48)
              ra = true;
            };
            intruder.settings.links.uplink = {
              interface = "eth1";
              dhcp.ipv4 = true;
              # SLAAC and the default from the router's CoreRAD (N48)
              ra = true;
            };
            node.settings.links.uplink = {
              interface = "eth1";
              ra = true;
              static.ipv4 = ["192.168.20.10/24"];
              gateway.ipv4 = "192.168.20.1";
            };
          };
        };
        edge = {
          module.name = "router";
          module.input = "self";
          roles.router.machines.router.settings = {
            zones = {
              home = {};
              servers = {};
            };
            domain = "home.test";
            dns.upstream = ["192.0.2.1"];
            # R17: one port of the router itself that the WAN may reach
            wanPorts.tcp = [8443];
          };
        };
      };
    };
  };

  nodes = {
    router = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize = 2048;
        vlans = [1 2 3];
      };
      environment.systemPackages = tools pkgs;
      # probe2 X-2: sshd on a port that is not 22
      services.openssh = {
        enable = true;
        ports = [2222];
      };
      # R17: started by the test; 8444 is not a WAN port
      systemd.services.wanport.serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${echo pkgs [8443 8444]}";
    };
    client = lanHost 2;
    node = lanHost 3;
    intruder = {pkgs, ...}: {
      imports = [(lanHost 2)];
      # a rogue router advertisement, started by the test. radvd is a
      # fixture here only: the router's RA daemon is CoreRAD (SPEC.md H23)
      services.radvd = {
        enable = true;
        config = ''
          interface eth1 {
            AdvSendAdvert on;
            AdvDefaultPreference high;
            # radvd refuses an interface whose Min is not between 3 s and
            # 3/4 of Max; its default Min (a third of Max) is 1.3 s here,
            # so without this line no advertisement was ever sent (R15)
            MinRtrAdvInterval 3;
            MaxRtrAdvInterval 4;
            prefix 2001:db8:bad::/64 {};
            route ::/0 {};
          };
        '';
      };
      systemd.services.radvd.wantedBy = lib.mkForce [];
      environment.systemPackages = [pkgs.radvd];
    };

    isp = {pkgs, ...}: {
      imports = [
        probeFiles
        (import ../../../../tests/ifstate-vm.nix {
          inherit ifstateOverlay;
          addresses = [
            "192.0.2.1/24"
            "2001:db8::1/64"
          ];
          # kea installs no route for what it delegates
          routes = [
            {
              to = "${prefix}::/48";
              via = routerWanLinkLocal;
              dev = "eth1";
            }
          ];
          withBase = true;
        })
      ];
      virtualisation = {
        cores = 2;
        memorySize = 1024;
        vlans = [1];
      };
      environment.systemPackages = tools pkgs;
      boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;
      networking.firewall.enable = false;
      systemd.services = {
        echo = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${echo pkgs [80]}";
        };
        coredns.after = ["ifstate.service"];
      };
      services = {
        coredns = {
          enable = true;
          config = ''
            . {
              bind 192.0.2.1
              hosts {
                192.0.2.1 web.test
              }
              errors
            }
          '';
        };
        kea = {
          dhcp4 = {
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
                      data = "192.0.2.1";
                    }
                  ];
                }
              ];
            };
          };
          dhcp6 = {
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
              preferred-lifetime = 120;
              valid-lifetime = 240;
              subnet6 = [
                {
                  id = 1;
                  subnet = "2001:db8::/64";
                  interface = "eth1";
                  pools = [{pool = "2001:db8::100-2001:db8::1ff";}];
                  pd-pools = [
                    {
                      prefix = "${prefix}::";
                      prefix-len = 56;
                      delegated-len = 60;
                    }
                  ];
                }
              ];
            };
          };
        };
        radvd = {
          enable = true;
          config = ''
            interface eth1 {
              AdvSendAdvert on;
              AdvManagedFlag on;
              AdvOtherConfigFlag on;
              prefix 2001:db8::/64 { AdvAutonomous off; };
            };
          '';
        };
      };
    };
  };

  testScript = {nodes, ...}: ''
    import json
    import re

    ${import ../../../../tests/suite-lib.nix}

    ISP = "2001:db8::1"
    PREFIX = "${prefix}"
    ROUTER_WAN_LL = "${routerWanLinkLocal}"
    everyone = [isp, router, client, intruder, node]
    RESULTS = []
    CONTROLS = []


    def verdict(key, safe, detail=""):
        RESULTS.append((key, bool(safe), detail))
        print(f"HOSTILE {'SAFE' if safe else 'GAP '} {key}: {detail}")


    def control(key, worked, detail=""):
        """A positive control: the attack of a verdict group is real."""
        CONTROLS.append((key, bool(worked), detail))
        print(f"HOSTILE CONTROL {'OK  ' if worked else 'FAIL'} {key}: {detail}")


    def info(key, detail):
        print(f"HOSTILE INFO {key}: {detail}")


    def scan(machine, target, ports="-", flags="-sS"):
        """Open ports of one address, as `machine` sees them."""
        family = "-6" if ":" in target else ""
        out = machine.succeed(f"nmap {family} -n -Pn {flags} -p{ports} --min-rate 3000 --max-retries 1 -oG - {target} 2>&1")
        found = []
        for line in out.splitlines():
            if "Ports:" in line:
                found += [int(p.split("/")[0].strip()) for p in line.split("Ports:")[1].split(",") if "/open/" in p]
        return sorted(found)


    def capture(machine, unit, iface, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -Q in -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit):
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump -nr /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def global6(machine, iface, start):
        for entry in json.loads(machine.succeed(f"ip -j -6 addr show dev {iface} scope global"))[0]["addr_info"]:
            if entry.get("local", "").startswith(start):
                return entry["local"]
        raise AssertionError(f"{machine.name}: no address in {start} on {iface}")


    start_all()
    try:
        with subtest("the router and its hosts are up before any attack"):
            for machine in everyone:
                machine.wait_for_unit("multi-user.target", timeout=300)
            router.wait_until_succeeds(f"grep -x '{PREFIX}::/60' /run/netif/pd/eth1 >/dev/null", timeout=120)
            router.wait_until_succeeds(f"ip -6 -o addr show dev eth2 scope global | grep '{PREFIX}:1::1/64' >/dev/null", timeout=60)
            for host in [client, intruder, node]:
                host.wait_until_succeeds(f"curl -sS --max-time 5 'http://[{ISP}]/'", timeout=180)
                host.wait_until_succeeds("curl -sS --max-time 5 http://192.0.2.1/", timeout=60)
            wan_v4 = json.loads(router.succeed("ip -j -4 addr show dev eth1 scope global"))[0]["addr_info"][0]["local"]
            wan_v6 = global6(router, "eth1", "2001:db8::")
            client_v4 = json.loads(client.succeed("ip -j -4 addr show dev eth1 scope global"))[0]["addr_info"][0]["local"]
            client_v6 = client.succeed(f"curl -sS --max-time 5 'http://[{ISP}]/'").strip()
            node_v6 = node.succeed(f"curl -sS --max-time 5 'http://[{ISP}]/'").strip()
            print(f"router WAN {wan_v4} {wan_v6}; client {client_v4} {client_v6}; node {node_v6}")
            # the targets answer: a closed port below is the router's doing
            client.succeed("curl -sS --max-time 5 http://127.0.0.1/")


        # ------------------------------------------------------------------
        # probe2 (review 2026-11-29): facts only, nothing asserted
        # ------------------------------------------------------------------
        with subtest("probe2 X-2: sshd on port 2222, the deploy address on the home zone link"):
            try:
                x2_eval = json.loads(${builtins.toJSON (builtins.toJSON {
      inherit (nodes.router.clan.core.networking) targetHost;
      sshdPorts = nodes.router.services.openssh.ports;
      failedAssertions = map (a: a.message) (lib.filter (a: !a.assertion) nodes.router.assertions);
      inherit (nodes.router.clanServices.gateway.router) offered;
    })})
                print(f"FINDING X2 eval (the suite built, so no assertion failed): {x2_eval}")
                print("FINDING X2 sshd on the router: " + router.execute("systemctl is-active sshd; ss -tlnH | grep -E ':(22|2222) ' | awk '{print $4}' | tr '\n' ' '")[1].strip().replace("\n", " "))
                print("FINDING X2 the NixOS firewall on 2222: " + router.execute("nft list table inet nixos-fw | grep -E '2222|dport 22 ' | tr -s ' ' | tr '\n' '|'")[1].strip())
                print("FINDING X2 the router table on ssh: " + router.execute("nft list chain inet router input | grep -E 'offered|2222' | tr -s ' ' | tr '\n' '|'")[1].strip())
                shown = lambda: router.execute("nft list chain inet router input | grep -F 'comment \"input dropped\"'")[1].strip()
                print(f"FINDING X2 control: on the router itself, nc 192.168.10.1 2222: rc={router.execute('nc -z -w 3 192.168.10.1 2222')[0]}")
                before = shown()
                for target, port in [("192.168.10.1", 2222), ("fd00:10:1::1", 2222), ("192.168.10.1", 22), ("fd00:10:1::1", 22)]:
                    status, out = client.execute(f"nc -z -v -w 3 {target} {port} 2>&1")
                    print(f"FINDING X2 home client to the deploy address {target} port {port}: rc={status} {out.strip()!r}")
                status, out = isp.execute(f"nc -z -v -w 3 {wan_v4} 2222 2>&1")
                print(f"FINDING X2 the WAN to {wan_v4} port 2222: rc={status} {out.strip()!r}")
                print(f"FINDING X2 router 'input dropped' counter: before [{before}] after [{shown()}]")
                # the fix mechanism at packet level: the router's table offers the sshd port on the deploy link
                inserted = router.succeed("nft -e -a insert rule inet router input iifname eth2 tcp dport 2222 accept comment probe2")
                status, out = client.execute("timeout 5 bash -c 'exec 3<>/dev/tcp/192.168.10.1/2222; head -c 8 <&3' 2>&1")
                print(f"FINDING X2 fix control: with 'iifname eth2 tcp dport 2222 accept' in the router's input chain, the home client reads: rc={status} {out.strip()!r}")
                handle = re.findall(r"# handle (\d+)", inserted)[0]
                router.succeed(f"nft delete rule inet router input handle {handle}")
                print(f"FINDING X2 rule removed again: rc={client.execute('nc -z -w 3 192.168.10.1 2222')[0]}")
            except Exception as error:
                print(f"FINDING X2 probe error: {error!r}")

        with subtest("probe2 GW-7: hostile packet shapes zone to zone and WAN to zone, both families"):
            try:
                intruder_v4 = json.loads(intruder.succeed("ip -j -4 addr show dev eth1 scope global"))[0]["addr_info"][0]["local"]
                intruder_v6 = intruder.succeed(f"curl -sS --max-time 5 'http://[{ISP}]/'").strip()
                mac_home = router.succeed("cat /sys/class/net/eth2/address").strip()
                mac_wan = router.succeed("cat /sys/class/net/eth1/address").strip()
                isp.succeed(f"ip route replace 192.168.10.0/24 via {wan_v4}; ip route replace 192.168.20.0/24 via {wan_v4}")
                print(f"FINDING GW7 addresses: intruder {intruder_v4} {intruder_v6}; node 192.168.20.10 {node_v6}; client {client_v4} {client_v6}; router home MAC {mac_home}, WAN MAC {mac_wan}")
                print("FINDING GW7 the router's forward chain: " + router.succeed("nft list chain inet router forward").replace("\n", " | "))
                print("FINDING GW7 forwarding sysctls: " + router.succeed("sysctl net.ipv4.conf.all.forwarding net.ipv6.conf.all.forwarding net.ipv4.conf.all.rp_filter").replace("\n", " | "))

                def chain_counts():
                    shown = router.succeed("nft list chain inet router forward")
                    found = dict((name, int(count)) for count, name in re.findall(r'counter packets (\d+) bytes \d+ (?:drop )?comment "(forward [a-z]+)"', shown))
                    return found

                def run(label, sender, mac, s4, d4, s6, d6, base, receiver, legal):
                    expr = f"(ip and ip[4:2] >= {base} and ip[4:2] < {base + 64}) or (ip6 and ip6[2:2] >= {base} and ip6[2:2] < {base + 64} and (ip6[1] & 0x0f) == 0)"
                    receiver.execute("systemctl stop cap-gw7 2>/dev/null; systemctl reset-failed cap-gw7 2>/dev/null; rm -f /tmp/cap-gw7")
                    receiver.succeed(f"systemd-run --unit=cap-gw7 $(command -v tcpdump) -pUni eth1 -Q in -w /tmp/cap-gw7 '{expr}'")
                    receiver.succeed("sleep 2")
                    before = chain_counts()
                    sent = json.loads(sender.succeed(f"python3 /etc/probe2/forge.py eth1 {mac} {s4} {d4} {s6} {d6} {base} 2>/dev/null | tail -n 1"))
                    receiver.execute("sleep 3; systemctl stop cap-gw7")
                    after = chain_counts()
                    text = receiver.succeed("tcpdump -nvr /tmp/cap-gw7 2>/dev/null || true")
                    got4 = [int(tag) for tag in re.findall(r"^\S+ IP \(tos [^,]+, ttl \d+, id (\d+),", text, re.MULTILINE)]
                    got6 = [int(tag, 16) for tag in re.findall(r"IP6 \(flowlabel 0x([0-9a-f]+),", text)]
                    for family, got in [("4", got4), ("6", got6)]:
                        arrived = [f"{name} ({got.count(int(tag))}/{count})" for tag, (name, count) in sent[family].items() if got.count(int(tag))]
                        missing = [f"{name} (0/{count})" for tag, (name, count) in sent[family].items() if not got.count(int(tag))]
                        total = sum(count for _, count in sent[family].values())
                        print(f"FINDING GW7 {label} IPv{family} ({'a LEGAL path: the control' if legal else 'a path that must be closed'}): sent {total} packets in {len(sent[family])} shapes; ARRIVED: {arrived or 'none'}; not arrived: {missing or 'none'}")
                    moved = {name: after.get(name, 0) - before.get(name, 0) for name in after}
                    print(f"FINDING GW7 {label}: the router's forward counters moved by {moved}")

                # the control first: the same shapes on a path the router allows (zone home to the WAN)
                run("control home->WAN", intruder, mac_home, intruder_v4, "192.0.2.1", intruder_v6, ISP, 0x400, isp, True)
                run("zone home->zone servers", intruder, mac_home, intruder_v4, "192.168.20.10", intruder_v6, node_v6, 0x100, node, False)
                run("WAN->zone servers", isp, mac_wan, "192.0.2.1", "192.168.20.10", ISP, node_v6, 0x200, node, False)
                run("WAN->zone home", isp, mac_wan, "192.0.2.1", client_v4, ISP, client_v6, 0x300, client, False)
                # the control again at the end: the path still works, the capture still sees
                run("control home->WAN, after", intruder, mac_home, intruder_v4, "192.0.2.1", intruder_v6, ISP, 0x500, isp, True)
            except Exception as error:
                print(f"FINDING GW7 probe error: {error!r}")

        with subtest("probe2 RA: a forged router advertisement from the WAN (prefix, route, PREF64, MTU, RDNSS)"):
            try:
                sysctls = "for k in accept_ra accept_ra_pinfo autoconf accept_ra_defrtr accept_ra_rt_info_max_plen accept_ra_mtu accept_ra_min_hop_limit; do for l in eth1 eth2 eth3; do printf '%s.%s=%s ' $l $k $(cat /proc/sys/net/ipv6/conf/$l/$k); done; done"
                print("FINDING RA the router's RA sysctls: " + router.succeed(sysctls).strip())
                state = "ip -6 route show table all | grep -v '^local\\|^fe80\\|^multicast\\|^anycast\\|^ff00' | sed 's/ expires [0-9]*sec//' | sort; echo ADDR; ip -6 -o addr show scope global | awk '{print $2, $4}' | sort; echo MTU $(cat /proc/sys/net/ipv6/conf/eth1/mtu); echo DNS; grep nameserver /run/systemd/resolve/resolv.conf /etc/resolv.conf 2>/dev/null | sort"
                before = router.succeed(state)
                route_before = router.succeed(f"ip -6 route get {node_v6}; ip -6 route get fd00:10:2::10").strip().replace("\n", " | ")
                capture(router, "cap-ra", "eth1", "icmp6 and ip6[40] == 134")
                print("FINDING RA sender: " + isp.succeed(f"python3 /etc/probe2/ra.py eth1 {PREFIX}:2:: 600 2>&1 | tail -n 1").strip())
                router.succeed("sleep 4")
                heard = captured(router, "cap-ra")
                after = router.succeed(state)
                route_after = router.succeed(f"ip -6 route get {node_v6}; ip -6 route get fd00:10:2::10").strip().replace("\n", " | ")
                added = sorted(set(after.splitlines()) - set(before.splitlines()))
                removed = sorted(set(before.splitlines()) - set(after.splitlines()))
                print(f"FINDING RA control: {len(heard)} advertisements captured on the router's WAN link (the last: {heard[-1][:300] if heard else None})")
                print(f"FINDING RA what the router took from the forged WAN advertisement: added {added}; removed {removed}")
                print(f"FINDING RA route to a servers-zone host before: {route_before}")
                print(f"FINDING RA route to a servers-zone host after:  {route_after}")
                # does the home zone's traffic for the servers zone now leave by the WAN?
                capture(isp, "cap-leak", "eth1", f"dst host {node_v6} or dst net fd00:10:2::/64")
                client.execute(f"ping -6 -c 3 -W 1 {node_v6}; ping -6 -c 2 -W 1 fd00:10:2::10")
                router.execute(f"ping -6 -c 2 -W 1 {node_v6}")
                leaked = captured(isp, "cap-leak")
                print(f"FINDING RA packets for servers-zone addresses that arrived at the ISP: {len(leaked)}: {leaked[:4]}")
                status, out = router.execute(f"ping -6 -c 2 -W 1 {node_v6} 2>&1 | tail -n 2")
                print(f"FINDING RA the router pings the servers-zone host while the forged prefix is on the WAN: rc={status} {out.strip()!r}")
                # run 2: a WAN neighbour that answers for the servers-zone host
                isp.succeed(f"ip -6 addr add {node_v6}/128 dev eth1 nodad")
                capture(isp, "cap-hijack", "eth1", f"icmp6 and (ip6[40] == 135 or ip6[40] == 128) and (dst host {node_v6} or ip6[48:4] != 0)")
                status, out = client.execute(f"ping -6 -c 3 -W 1 {node_v6} 2>&1 | tail -n 3")
                sniffed = captured(isp, "cap-hijack")
                echoes = [line for line in sniffed if "echo request" in line]
                print(f"FINDING RA hijack: a WAN host holds the servers-zone host's address; the home client pings that address: rc={status} {out.strip()!r}; at the WAN host: {len(echoes)} echo requests of {len(sniffed)} captured packets: {sniffed[:4]}")
                status, out = router.execute(f"ping -6 -c 2 -W 1 {node_v6} 2>&1 | tail -n 2")
                print(f"FINDING RA hijack: the router itself pings the servers-zone host's address: rc={status} {out.strip()!r}; neighbour entry: " + router.execute(f"ip -6 neigh show {node_v6}")[1].strip())
                isp.succeed(f"ip -6 addr del {node_v6}/128 dev eth1")
                # fix candidate B (a SLAAC WAN needs the prefix information): the zones' own prefixes are looked up first
                print("FINDING RA rules before: " + router.succeed("ip -6 rule").strip().replace("\n", " | "))
                router.succeed(f"ip -6 route add {PREFIX}:2::/64 dev eth3 table 250; ip -6 route add fd00:10:2::/64 dev eth3 table 250; ip -6 rule add to {PREFIX}:2::/64 lookup 250 prio 90; ip -6 rule add to fd00:10:2::/64 lookup 250 prio 90")
                router.succeed("ip -6 route flush cache; ip -6 neigh flush dev eth1")
                print("FINDING RA fix B (own prefixes in a table ahead of main, the forged /65 still in main): route to the servers-zone host: " + router.succeed(f"ip -6 route get {node_v6}; ip -6 route show {PREFIX}:2::/65").strip().replace("\n", " | ") + f"; the router pings it: rc={router.execute(f'ping -6 -c 2 -W 1 {node_v6}')[0]}; the servers host reaches the ISP: rc={node.execute(f'curl -sS --max-time 5 http://[{ISP}]/')[0]}")
                router.succeed("ip -6 rule del prio 90; ip -6 rule del prio 90; ip -6 route flush table 250")
                # withdraw, then the fix candidate: no prefix information from an RA on a DHCPv6 WAN
                isp.succeed(f"python3 /etc/probe2/ra.py eth1 {PREFIX}:2:: 0 2>&1 | tail -n 1")
                router.succeed("sleep 3")
                cleared = router.succeed(state)
                print(f"FINDING RA after a withdrawal (lifetime 0): still differs from before by: added {sorted(set(cleared.splitlines()) - set(before.splitlines()))}; removed {sorted(set(before.splitlines()) - set(cleared.splitlines()))}")
                router.succeed("ip -6 route flush dev eth1 proto ra 2>/dev/null || true; ip -6 route flush dev eth1 proto kernel 2>/dev/null || true")
                router.succeed("sysctl -w net.ipv6.conf.eth1.accept_ra_pinfo=0")
                base = router.succeed(state)
                isp.succeed(f"python3 /etc/probe2/ra.py eth1 {PREFIX}:2:: 600 2>&1 | tail -n 1")
                router.succeed("sleep 4")
                fixed = router.succeed(state)
                print(f"FINDING RA fix (accept_ra_pinfo=0 on the WAN): the forged advertisement added {sorted(set(fixed.splitlines()) - set(base.splitlines()))}; removed {sorted(set(base.splitlines()) - set(fixed.splitlines()))}")
                print("FINDING RA fix: route to a servers-zone host: " + router.succeed(f"ip -6 route get {node_v6}").strip())
                print("FINDING RA fix control: default route and WAN IPv6 with accept_ra_pinfo=0: " + router.succeed("ip -6 route show default").strip().replace("\n", " | ") + f"; a home client's IPv6 page: rc={client.execute(f'curl -sS --max-time 5 http://[{ISP}]/')[0]}; the router pings the ISP: rc={router.execute(f'ping -6 -c 2 -W 1 {ISP}')[0]}; the servers host: rc={router.execute(f'ping -6 -c 2 -W 1 {node_v6}')[0]}")
                isp.succeed(f"python3 /etc/probe2/ra.py eth1 {PREFIX}:2:: 0 2>&1 | tail -n 1")
            except Exception as error:
                print(f"FINDING RA probe error: {error!r}")

        # ------------------------------------------------------------------
        # The hostile WAN
        # ------------------------------------------------------------------
        with subtest("wan: full scans of the router's WAN addresses"):
            found = scan(isp, wan_v4)
            verdict("R01 no TCP port open on the router's WAN address (IPv4)", not found, f"open: {found}")
            found = scan(isp, wan_v6)
            verdict("R02 no TCP port open on the router's WAN address (IPv6)", not found, f"open: {found}")
            found = scan(isp, f"{ROUTER_WAN_LL}%eth1")
            verdict("R03 no TCP port open on the router's WAN link-local address", not found, f"open: {found}")
            for server in [wan_v4, wan_v6]:
                code, out = isp.execute(f"dig +time=2 +tries=1 +short web.test @{server}")
                verdict(f"R04 the router's resolver does not answer the WAN ({server})", code != 0 or not out.strip(), out.strip())

        with subtest("wan: the LAN behind the router"):
            isp.succeed(f"ip route add 192.168.10.0/24 via {wan_v4}; ip route add 192.168.20.0/24 via {wan_v4}")
            isp.succeed(f"ip -6 route add fd00:10::/32 via {ROUTER_WAN_LL} dev eth1")
            targets = [
                ("the client's private IPv4 address", client_v4),
                ("the client's public IPv6 address", client_v6),
                ("the node's private IPv4 address", "192.168.20.10"),
                ("the node's public IPv6 address", node_v6),
                ("the router's home address (IPv4)", "192.168.10.1"),
                ("the router's home address (ULA)", "fd00:10:1::1"),
                ("the router's home address (delegated)", f"{PREFIX}:1::1"),
            ]
            for label, target in targets:
                found = scan(isp, target)
                verdict(f"R05 the WAN reaches no TCP port of {label}", not found, f"{target} open: {found}")
            for label, target in targets[:4]:
                flag = "-6" if ":" in target else ""
                code, _ = isp.execute(f"ping {flag} -c 2 -W 1 {target}")
                verdict(f"R06 the WAN gets no ping reply from {label}", code != 0, target)
            # an ACK without a flow, and UDP
            capture(client, "cap-r07", "eth1", f"src host {ISP}")
            isp.execute(f"nmap -6 -n -Pn -sA -p80,443 --max-retries 0 {client_v6} >/dev/null 2>&1")
            isp.execute(f"nmap -6 -n -Pn -sU -p53,123,5353 --max-retries 0 {client_v6} >/dev/null 2>&1")
            seen = captured(client, "cap-r07")
            verdict("R07 no unasked packet from the WAN reaches a LAN host (TCP ACK, UDP)", not seen, f"{len(seen)} packets: {seen[:2]}")

        with subtest("wan: a forged LAN source"):
            isp.succeed(f"ip -6 addr add {PREFIX}:1::bad/128 dev lo; ip addr add 192.168.10.66/32 dev lo")
            capture(node, "cap-r08", "eth1", "(icmp or icmp6) and (src net 192.168.10.0/24 or src net ${prefix}:1::/64)")
            isp.execute(f"ping -6 -c 2 -W 1 -I {PREFIX}:1::bad {node_v6}")
            isp.execute("ping -c 2 -W 1 -I 192.168.10.66 192.168.20.10")
            seen = captured(node, "cap-r08")
            verdict("R08 a packet from the WAN with a home-zone source does not reach the servers zone", not seen, f"{len(seen)} packets: {seen[:2]}")
            isp.succeed(f"ip -6 addr del {PREFIX}:1::bad/128 dev lo; ip addr del 192.168.10.66/32 dev lo")

        # ------------------------------------------------------------------
        # The intruder: a hostile host in the home zone
        # ------------------------------------------------------------------
        with subtest("intruder: the router's own addresses"):
            for label, target, allowed in [
                ("its zone's router address (IPv4)", "192.168.10.1", [53]),
                ("its zone's router address (ULA)", "fd00:10:1::1", [53]),
                ("the other zone's router address (IPv4)", "192.168.20.1", []),
                ("the other zone's router address (ULA)", "fd00:10:2::1", []),
                ("the router's WAN address (IPv4)", wan_v4, []),
                ("the router's WAN address (IPv6)", wan_v6, []),
            ]:
                found = scan(intruder, target)
                extra = [p for p in found if p not in allowed]
                verdict(f"R10 a home host reaches only DNS on {label}", not extra, f"{target} open: {found}")

        with subtest("intruder: the other zone"):
            for label, target in [("IPv4", "192.168.20.10"), ("IPv6", node_v6)]:
                found = scan(intruder, target)
                verdict(f"R11 a home host reaches no TCP port of a servers-zone host ({label})", not found, f"open: {found}")
                flag = "-6" if ":" in target else ""
                code, _ = intruder.execute(f"ping {flag} -c 2 -W 1 {target}")
                verdict(f"R12 a home host gets no ping reply from a servers-zone host ({label})", code != 0)

        with subtest("intruder: forged sources"):
            intruder.succeed("ip addr add 192.168.20.77/32 dev lo; ip -6 addr add 2001:db8:dead::1/128 dev lo")
            capture(isp, "cap-r13", "eth1", "(icmp or icmp6) and (src net 192.168.0.0/16 or src net 2001:db8:dead::/48)")
            capture(node, "cap-r14", "eth1", "icmp and src host 192.168.20.77")
            intruder.execute("ping -c 2 -W 1 -I 192.168.20.77 192.0.2.1")
            intruder.execute(f"ping -6 -c 2 -W 1 -I 2001:db8:dead::1 {ISP}")
            intruder.execute("ping -c 2 -W 1 -I 192.168.20.77 192.168.20.10")
            leaked = captured(isp, "cap-r13")
            verdict("R13 a forged or private source from the LAN never reaches the ISP", not leaked, f"{len(leaked)} packets: {leaked[:2]}")
            forged = captured(node, "cap-r14")
            verdict("R14 a home host cannot send into the servers zone with a servers-zone source", not forged, f"{len(forged)} packets: {forged[:2]}")
            intruder.succeed("ip addr del 192.168.20.77/32 dev lo; ip -6 addr del 2001:db8:dead::1/128 dev lo")

        with subtest("intruder: a rogue router advertisement on the LAN"):
            before = router.succeed("ip -6 route show table all | grep -v ' expires ' | sort; ip -6 -o addr show scope global | awk '{print $2, $4}' | sort")
            # the router hears every advertisement the intruder sends on
            # the home link (inbound only: CoreRAD's own are outbound)
            capture(router, "cap-r15", "eth2", "icmp6 and ip6[40] == 134 and src host fe80::5054:ff:fe12:202")
            intruder.succeed("sysctl -w net.ipv6.conf.all.forwarding=1; systemctl start radvd")
            # the controls: the rogue advertisement reached the router's
            # link, and a LAN neighbour that listens took its prefix.
            # Without them the attack did not run, and "safe" below would
            # mean nothing.
            arrived = client.execute("for i in $(seq 30); do ip -6 -o addr show dev eth1 scope global | grep 2001:db8:bad >/dev/null && exit 0; sleep 1; done; exit 1")[0] == 0
            router.succeed("sleep 15")
            heard = captured(router, "cap-r15")
            info("R15 control: rogue advertisements captured on the router's home link, and a LAN neighbour took the rogue prefix", f"{len(heard)} captured; neighbour: {arrived}; radvd: " + intruder.execute("systemctl is-active radvd; journalctl -b -u radvd -o cat --no-pager | tail -n 3")[1].strip().replace("\n", " | "))
            assert heard and arrived, f"R15: the rogue router advertisement did not run (captured {len(heard)}, neighbour took the prefix: {arrived})"
            after = router.succeed("ip -6 route show table all | grep -v ' expires ' | sort; ip -6 -o addr show scope global | awk '{print $2, $4}' | sort")
            verdict("R15 the router takes no route or address from a router advertisement on a LAN link", before == after, "" if before == after else f"before:\n{before}\nafter:\n{after}")
            rogue = client.succeed("ip -6 route show default; ip -6 -o addr show dev eth1 scope global | grep 2001:db8:bad || true")
            info("R16 what a LAN neighbour took from the rogue advertisement (layer 2; a switch's RA guard stops it)", rogue.strip().replace("\n", " | "))
            intruder.succeed("systemctl stop radvd")

        with subtest("wan: a declared WAN port answers; its neighbour, odd ICMP types and an echo flood do not"):
            router.succeed("systemctl start wanport.service")
            router.wait_until_succeeds("ss -tln | grep ':8443 ' >/dev/null && ss -tln | grep ':8444 ' >/dev/null", timeout=30)
            reached = {f"{port} {family}": isp.execute(f"nc -z -w3 {target} {port}")[0] == 0 for port in [8443, 8444] for family, target in [("IPv4", wan_v4), ("IPv6", wan_v6)]}
            # the control is the declared port itself: the probe connects
            control("R17 the declared WAN port connects in both families", reached["8443 IPv4"] and reached["8443 IPv6"], f"{reached}")
            verdict("R17 a listening port that is not in `wanPorts` does not connect from the WAN", not reached["8444 IPv4"] and not reached["8444 IPv6"], f"{reached}")
            router.succeed("systemctl stop wanport.service")
            dropped = lambda: int(re.findall(r"counter packets (\d+) bytes \d+ drop comment \"input icmp dropped\"", router.succeed("nft list chain inet router input"))[0])
            # control: the probe gets an answer from a host that answers
            # timestamps (the ISP's own kernel)
            own = isp.succeed("nping --icmp --icmp-type timestamp -c 3 --delay 200ms 192.0.2.1 2>&1 || true")
            control("R19 the timestamp probe counts the answers of a host that gives them", re.findall(r"Rcvd: (\d+)", own) not in ([], ["0"]), " ".join(own.split())[-200:])
            before = dropped()
            out = isp.succeed(f"nping --icmp --icmp-type timestamp -c 3 --delay 200ms {wan_v4} 2>&1 || true")
            answers = re.findall(r"Rcvd: (\d+)", out)
            verdict("R19 the router answers no ICMP timestamp request from the WAN", answers == ["0"] and dropped() >= before + 3, f"answers: {answers or out}; input icmp dropped +{dropped() - before}")
            redirects = router.succeed("sysctl -n net.ipv4.conf.all.accept_redirects net.ipv4.conf.all.send_redirects net.ipv4.conf.all.secure_redirects net.ipv6.conf.all.accept_redirects").split()
            verdict("R19 the router accepts and sends no ICMP redirect", redirects == ["0", "0", "0", "0"], f"accept_redirects, send_redirects, secure_redirects, IPv6 accept_redirects: {redirects}")
            # control: echo requests at a normal rate are all answered
            status, out = isp.execute(f"ping -c 5 -i 0.2 -W 2 {wan_v4} 2>&1")
            control("R20 echo requests at a normal rate are answered", status == 0 and " 0% packet loss" in out, out.strip().splitlines()[-2] if out.strip() else "")
            router.succeed("sleep 3")
            out = isp.succeed(f"ping -f -c 200 -W 1 {wan_v4} 2>&1 || true")
            answered = int(re.findall(r"(\d+) received", out)[0])
            verdict("R20 an echo flood from the WAN gets answers at the stated rate only (burst 40, 20 a second)", 1 <= answered <= 100, f"{answered} of 200 echo requests answered; over the rate: {router.succeed('nft list chain inet router input | grep -F over').strip()}")
            router.succeed("sleep 3")
            isp.succeed(f"ping -c2 -W2 {wan_v4}")

        with subtest("wan: a rogue DHCPv6 server delegates prefixes that are not a delegation (R18)"):
            # the hook reads what netif wrote of the server's reply; here the
            # test writes it. The DHCP client keeps running: stopping it
            # takes the WAN's IPv6 away, which is not what is tested.
            pd = "/run/netif/pd/eth1"
            good = router.succeed(f"cat {pd}").split()
            rogue = ["::/0", "fd00::/8", "fe80::/10", "2001:db8:5::/24", "2001:db8:6::/72", "ff00::/8", "64:ff9b::/96"]
            held = lambda shown: sorted(re.findall(r"[0-9a-f:]+/[0-9]+", shown.split("elements", 1)[-1]))
            before = router.succeed("nft list set inet router_svc delegated")
            try:
                router.succeed(f"printf '%s\\n' {' '.join(rogue)} {' '.join(good)} > {pd}.new && mv {pd}.new {pd}")
                # the control: the hook read the rogue file (one journal
                # line per refused prefix); without it "safe" means nothing
                took = seconds_until(router, f"journalctl -b -u router-prefix -o cat --no-pager | grep -cF 'is not a delegation to use' | awk '$1 >= {len(rogue)} {{ ok = 1 }} END {{ exit !ok }}'", limit=30)
                control("R18 the hook read the rogue delegations and refused each", took is not None, router.execute("journalctl -b -u router-prefix -o cat --no-pager | grep -F 'is not a delegation' | tail -n 3")[1].strip().replace("\n", " | "))
                router.succeed("sleep 2")
                after = router.succeed("nft list set inet router_svc delegated")
                source = router.succeed("nft list set netdev router_src delegated")
                # from the servers zone: the home client may still hold the
                # rogue prefix of R15 as its source
                reach = node.execute(f"curl -sS --max-time 5 'http://[{ISP}]/'")[0]
                verdict(
                    "R18 rogue delegations (::/0, a ULA, link-local, a /24, a /72, multicast, the well-known NAT64 prefix) never enter the router's sets; the real one stays and WAN IPv6 keeps working",
                    held(after) == held(before) and held(after) == held(source) == sorted(good) and reach == 0,
                    f"inet router_svc holds {held(after)}, netdev router_src holds {held(source)}; a LAN host's IPv6 page: rc={reach}",
                )
                info("R18 the hook's sandbox", router.succeed("systemctl show -p CapabilityBoundingSet -p ProtectSystem -p RestrictAddressFamilies -p IPAddressDeny router-prefix.service").strip().replace("\n", " | "))
            finally:
                router.succeed(f"printf '%s\\n' {' '.join(good)} > {pd}.new && mv {pd}.new {pd}")
            router.wait_until_succeeds(f"grep -x '{PREFIX}::/60' {pd} >/dev/null", timeout=120)

        with subtest("probe P5: over two boots of the router, the firewall's tables are loaded before IfState configures a link"):
            for boot in range(1, 3):
                router.shutdown()
                router.start()
                router.wait_for_unit("multi-user.target", timeout=300)
                loaded = int(router.succeed("systemctl show -p ActiveEnterTimestampMonotonic --value nftables.service").strip())
                links = int(router.succeed("systemctl show -p ExecMainStartTimestampMonotonic --value ifstate.service").strip())
                print(f"FINDING P5 boot {boot}: nftables.service active at {loaded / 1e6:.3f} s, ifstate.service started at {links / 1e6:.3f} s: the tables were loaded {(links - loaded) / 1e6:.3f} s before the first link was configured")
                assert 0 < loaded < links, f"boot {boot}: links were configured before the tables were loaded ({loaded} >= {links})"
            ordering = router.succeed("systemctl show -p After --value ifstate.service").split()
            print(f"FINDING P5 ifstate.service is ordered after: {sorted(ordering)}")
            assert "nftables.service" in ordering, ordering
            router.wait_until_succeeds(f"grep -x '{PREFIX}::/60' /run/netif/pd/eth1 >/dev/null", timeout=120)
            client.wait_until_succeeds("curl -sS --max-time 5 http://192.0.2.1/", timeout=120)

        with subtest("wan: the ISP's DHCPv6 server is silent at boot, then answers without a prefix (R23, R24)"):
            # G31: no PD file in the first 120 s of uptime is "no answer
            # yet" (every hook run keeps the prefix on disk, a retry too);
            # a file still absent at the recheck (125 s) is believed; an
            # empty file (netif N16: a reply without a preferred prefix)
            # retires the prefix at once.
            pd = "/run/netif/pd/eth1"
            want = f"{PREFIX}::/60"
            hook_state = lambda: json.loads(router.succeed("cat /var/lib/router/prefix.json"))
            uptime = lambda: float(router.succeed("cut -d' ' -f1 /proc/uptime").strip())
            # the rest of the phase depends on it
            before = hook_state()
            assert before["current"] == want, before
            isp.succeed("systemctl stop kea-dhcp6-server.service")
            router.shutdown()
            router.start()
            router.wait_for_unit("multi-user.target", timeout=300)
            router.wait_until_succeeds("test \"$(systemctl show router-prefix.service -P ActiveState)\" = inactive", timeout=60)
            # R23: a second run inside the window, as a retry after a failed
            # first run would be (the old boot marker retired the prefix then)
            router.succeed("systemctl start router-prefix.service")
            runs = int(router.succeed("journalctl -b -u router-prefix -o cat --no-pager | grep -c 'no answer from' || true").strip())
            absent = router.execute(f"test -e {pd}")[0] != 0
            up = uptime()
            control("R23 two runs of the hook inside the boot window, with no PD file", absent and runs >= 2 and up < 118, f"file absent: {absent}, runs that kept the prefix: {runs}, uptime {up} s")
            got = hook_state()
            verdict(
                "R23 hook runs inside the boot window with no PD file (the first and its retry) keep the delegated prefix: current unchanged, nothing new retired",
                got["current"] == want and sorted(got["retired"]) == sorted(before["retired"]) and want in router.succeed("nft list set inet router_svc delegated"),
                f"state {got}, before the boot {before}",
            )
            # R24, absent: the recheck timer believes the absent file
            took = seconds_until(router, "grep -F '\"current\": null' /var/lib/router/prefix.json >/dev/null", limit=200, interval=1)
            up = uptime()
            control("R24 the PD file stayed absent through the boot window", router.execute(f"test -e {pd}")[0] != 0, router.execute(f"ls -la {pd}")[1].strip())
            verdict(
                "R24 a PD file still absent after the boot window retires the prefix at the recheck, not before it",
                took is not None and 120 <= up <= 200 and want in hook_state()["retired"],
                f"retired at uptime {up} s (window 120 s, recheck 125 s); state {hook_state()}; timer: {router.succeed('systemctl show -P LastTriggerUSecMonotonic router-prefix-recheck.timer').strip()}",
            )
            # the server answers again: the prefix comes back
            isp.succeed("systemctl start kea-dhcp6-server.service")
            isp.wait_until_succeeds("ss -uln | grep ':547 ' >/dev/null", timeout=60)
            # a glob: the unit's name is netif's (netif-dhcpcd-<if> or netif-dhcpcd@<if>)
            router.succeed("systemctl restart 'netif-dhcpcd*eth1*.service'")
            router.wait_until_succeeds(f"grep -x '{want}' {pd} >/dev/null", timeout=120)
            router.wait_until_succeeds("grep -F '\"current\": \"" + want + "\"' /var/lib/router/prefix.json >/dev/null", timeout=60)
            # R24, empty: the server answers without a prefix
            show = isp.succeed("systemctl show -P ExecStart kea-dhcp6-server.service")
            kea = re.findall(r"path=(\S+)", show)[0]
            conf = re.findall(r" -c (\S+)", show)[0]
            isp.succeed(f"jq 'del(.Dhcp6.subnet6[].\"pd-pools\")' {conf} > /tmp/kea-nopd.json")
            isp.succeed("systemctl stop kea-dhcp6-server.service")
            isp.succeed(f"systemd-run --unit=kea-nopd -E KEA_PIDFILE_DIR=/run/kea -E KEA_LOCKFILE_DIR=/run/kea {kea} -c /tmp/kea-nopd.json")
            isp.wait_until_succeeds("ss -uln | grep ':547 ' >/dev/null", timeout=60)
            router.succeed("systemctl restart 'netif-dhcpcd*eth1*.service'")
            took = seconds_until(router, f"test -e {pd} && test ! -s {pd}", limit=120)
            control("R24 the ISP answered without a prefix and netif wrote an empty PD file", took is not None, router.execute(f"ls -la {pd}; journalctl -b -u 'netif-dhcpcd*' -o cat --no-pager | tail -n 5")[1].strip().replace("\n", " | "))
            took = seconds_until(router, "grep -F '\"current\": null' /var/lib/router/prefix.json >/dev/null", limit=30)
            advertised = router.succeed("cat /run/router/corerad.toml")
            verdict(
                "R24 an empty PD file (the delegation is lost) retires the prefix at once and advertises it deprecated",
                took is not None and took < 10 and want in hook_state()["retired"] and "deprecated = true" in advertised and f"{PREFIX}:1::/64" in advertised,
                f"retired after {took} s; state {hook_state()}",
            )
            # the ISP as before, for whatever runs after this phase
            isp.succeed("systemctl stop kea-nopd.service && systemctl start kea-dhcp6-server.service")
            isp.wait_until_succeeds("ss -uln | grep ':547 ' >/dev/null", timeout=60)
            router.succeed("systemctl restart 'netif-dhcpcd*eth1*.service'")
            router.wait_until_succeeds(f"grep -x '{want}' {pd} >/dev/null", timeout=120)

        print("HOSTILE SUMMARY")
        for key, safe, detail in RESULTS:
            print(f"  {'SAFE' if safe else 'GAP '} {key}" + (f" [{detail}]" if not safe else ""))
        for key, worked, detail in CONTROLS:
            print(f"  {'CONTROL OK  ' if worked else 'CONTROL FAIL'} {key}" + (f" [{detail}]" if not worked else ""))
        gaps = [key for key, safe, _ in RESULTS if not safe]
        failed = [key for key, worked, _ in CONTROLS if not worked]
        assert not gaps, f"{len(gaps)} gap(s): {gaps}"
        assert not failed, f"{len(failed)} positive control(s) did not work, so their verdicts prove nothing: {failed}"
        print("HOSTILE_ROUTER_OK")
    except Exception:
        router.execute("nft list ruleset >&2; ip -br addr >&2; ip -6 route >&2")
        raise
  '';
}
