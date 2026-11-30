# netif-v6only (specs/netif.md N45, U13; specs/gateway.md G4, G23, §10.6).
#
#   static  ── vlan 1 ── provider ── vlan 2 ── server4 (IPv4 only)
#   slaac   ── vlan 3 ──────┘
#
# `static` is a cloud machine as a provider hands it out: one /64, the
# gateway fe80::1, no router advertisement, no DHCP. `slaac` learns its
# address and default route from router advertisements. Both use the
# provider's DNS64 and NAT64 (G4) and run a CLAT (G23) for IPv4 literals.
#
# The suite pins, for both machines, after boot, after an IfState apply
# and after a reboot:
#   - N45: netif brings a machine with no IPv4 on its NIC online: an
#     IPv6 default route, IPv6 nameservers only, the guard content with
#     a link-local gateway, nothing failed, an apply changes nothing.
#   - G4: a name with only an A record is reached through DNS64 and
#     NAT64 (ping, 2 MB down and up).
#   - G23: an IPv4 literal is reached through the CLAT (the same), and
#     what the path MTU is through both translators.
# The CLAT address of `static` is routed to it by the provider; the one
# of `slaac` is answered for by proxy NDP, because nobody routes a
# second address to a machine on an advertised /64.
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  base = import ../../../ifstate.nix {inherit ifstateOverlay;};
  echo = import ./echo.nix;
  pool = "2001:db8:64:0:64::/96";
  dns = "2001:db8:64::53";

  # `udp-echo ADDRESS SIZE`: one datagram to port 7 that must come back
  # whole. The kernel may fragment it (no DF).
  udpEcho = pkgs:
    pkgs.writers.writePython3Bin "udp-echo" {} ''
      import socket
      import sys

      address, size = sys.argv[1], int(sys.argv[2])
      family = socket.AF_INET6 if ":" in address else socket.AF_INET
      sock = socket.socket(family, socket.SOCK_DGRAM)
      if family == socket.AF_INET:
          # IP_MTU_DISCOVER = IP_PMTUDISC_DONT
          sock.setsockopt(socket.IPPROTO_IP, 10, 0)
      sock.settimeout(3)
      sock.sendto(b"x" * size, (address, 7))
      got = sock.recv(65535)
      assert len(got) == size, f"sent {size} bytes, got {len(got)}"
      print(f"{size} bytes echoed")
    '';
  udpServer = pkgs:
    pkgs.writers.writePython3 "udp-echo-server" {} ''
      import socket

      sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
      sock.bind(("0.0.0.0", 7))
      while True:
          data, peer = sock.recvfrom(65535)
          sock.sendto(data, peer)
    '';

  clatAddress = {
    static = "2001:db8:aa::c1a7";
    slaac = "2001:db8:bb::c1a7";
  };

  # probe2 GW-2: the SERVICE's CLAT module (lib/gateway/clat.nix) with
  # the prototype option `provider`, in place of the fixture CLAT.
  machine = {
    address,
    proxy,
  }: {pkgs, ...}: {
    imports = [../../default.nix];
    virtualisation = {
      cores = 1;
      memorySize = 1024;
    };
    services.openssh.enable = true;
    environment.systemPackages = [
      pkgs.curl
      pkgs.dig
      pkgs.jq
      pkgs.tcpdump
      pkgs.ndisc6
      pkgs.python3
      (udpEcho pkgs)
    ];
    environment.etc."probe2/clat-follow.py".source = ../../clat-follow.py;
    clanServices.gateway.clat = {
      enable = true;
      inherit address;
      pool6 = pool;
      provider = true;
      proxyNdp = lib.optional proxy "eth1";
    };
  };
in {
  name = "probe-clat-provider";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        static = {};
        slaac = {};
        provider = {};
        server4 = {};
      };
      instances.uplink = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines = {
          static.settings.links.uplink = {
            interface = "eth1";
            static.ipv6 = ["2001:db8:aa::1/64"];
            gateway.ipv6 = "fe80::1";
            nameservers = [dns];
            ra = false;
          };
          slaac.settings.links.uplink = {
            interface = "eth1";
            # address and default from the provider's advertisement (N48)
            ra = true;
            nameservers = [dns];
          };
        };
      };
    };
  };

  nodes = {
    static = {
      imports = [
        (machine {
          address = clatAddress.static;
          proxy = false;
        })
      ];
      virtualisation.vlans = [1];
    };
    slaac = {
      imports = [
        (machine {
          address = clatAddress.slaac;
          proxy = true;
        })
      ];
      virtualisation.vlans = [3];
    };

    provider = {
      imports = [
        (import ./nat64-gateway.nix {
          inherit base pool;
          allow = "{ 2001:db8:aa::/64, 2001:db8:bb::/64 }";
          inside = ["fe80::1/64"];
          outside = ["198.51.100.1/24"];
          routes = [
            {
              to = "2001:db8:aa::/64";
              dev = "eth1";
            }
            # the cloud routes the machine's CLAT address to the machine
            {
              to = "${clatAddress.static}/128";
              via = "2001:db8:aa::1";
            }
          ];
          corefile = ''
            . {
              bind ${dns}
              hosts {
                198.51.100.80 web.test
                192.0.0.170 ipv4only.arpa
                192.0.0.171 ipv4only.arpa
              }
              dns64 {
                prefix ${pool}
              }
              errors
            }
          '';
        })
      ];
      virtualisation.vlans = lib.mkForce [
        1
        2
        3
      ];
      networking.ifstate.settings.interfaces = {
        eth3 = {
          addresses = ["2001:db8:bb::1/64"];
          link = {
            kind = "physical";
            state = "up";
          };
        };
        dns0 = {
          addresses = ["${dns}/128"];
          link = {
            kind = "dummy";
            state = "up";
          };
        };
      };
      services.radvd = {
        enable = true;
        config = ''
          interface eth3 {
            AdvSendAdvert on;
            prefix 2001:db8:bb::/64 { };
            nat64prefix ${pool} { };
          };
        '';
      };
    };

    server4 = {pkgs, ...}: {
      imports = [base];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
        vlans = [2];
      };
      networking = {
        firewall.enable = false;
        ifstate.settings.interfaces.eth1 = {
          addresses = ["198.51.100.80/24"];
          link = {
            kind = "physical";
            state = "up";
          };
        };
      };
      systemd.services = {
        echo = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${echo pkgs [80]}";
        };
        udp-echo = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = udpServer pkgs;
        };
      };
    };
  };

  testScript = ''
    ${import ../../../../tests/suite-lib.nix}
    ${import ../../../../tests/ifstate-noop.nix}
    import json

    DNS = "${dns}"
    SERVER4 = "198.51.100.80"
    # web.test has only an A record: what DNS64 makes of it
    MAPPED = "2001:db8:64:0:64:0:c633:6450"
    # the server sees the gateway's public IPv4 address on both paths
    SEEN = "::ffff:198.51.100.1"
    PREFIX = {"static": "2001:db8:aa::1/", "slaac": "2001:db8:bb:"}
    CLAT = ${builtins.toJSON clatAddress}
    BY_NAME = "-6 http://web.test"
    LITERAL = f"http://{SERVER4}"


    def jool_stats(machine, command):
        lines = machine.succeed(f"{command} stats display").splitlines()
        pairs = (line.rpartition(":") for line in lines if ":" in line)
        return {key.strip(): int(value) for key, _, value in pairs if value.strip().isdigit()}


    def clat_translated(machine):
        return jool_stats(machine, "ip netns exec clat jool_siit -i clat").get("JSTAT_SUCCESS", 0)


    def nameservers(machine, path):
        return machine.succeed(f"awk '$1 == \"nameserver\" {{print $2}}' {path}").split()


    def two_megabytes(machine, tag, target):
        """2 MB down and up; the bound is far above the 0.06 s sample of
        specs/gateway.md §10.1."""
        size, seconds = machine.succeed(
            f"curl -sS --max-time 30 -o /dev/null -w '%{{size_download}} %{{time_total}}' {target}/big"
        ).split()
        assert size == "2000000", f"{tag}: downloaded {size} bytes from {target}"
        assert float(seconds) < 10, f"{tag}: 2 MB down took {seconds} s"
        got, sent = machine.succeed(
            f"head -c 2000000 /dev/zero | curl -sS --max-time 30 -H 'Expect:' --data-binary @- -w ' %{{time_total}}' {target}/"
        ).split()
        assert got == "2000000", f"{tag}: the server received {got} bytes through {target}"
        assert float(sent) < 10, f"{tag}: 2 MB up took {sent} s"
        print(f"FINDING {tag}: 2 MB through {target}: down {seconds} s, up {sent} s")


    def assert_online(machine, tag):
        """N45: no IPv4 on the NIC, and netif is content."""
        name = machine.name
        machine.wait_until_succeeds(f"ip -6 -o addr show dev eth1 scope global | grep '{PREFIX[name]}' >/dev/null", timeout=120)
        machine.wait_until_succeeds("systemctl is-active clat.service >/dev/null", timeout=120)
        machine.wait_until_succeeds("ip -6 route show default | grep 'dev eth1' >/dev/null", timeout=60)
        observe(f"{tag}: addresses and routes", machine, "ip -br addr; echo v4:; ip -4 route; echo v6:; ip -6 route | grep -v '^fe80'")
        assert machine.succeed("ip -4 -o addr show dev eth1").strip() == "", f"{tag}: an IPv4 address on the NIC"
        ipv4 = sorted(
            (link["ifname"], info["local"])
            for link in json.loads(machine.succeed("ip -j -4 addr show"))
            for info in link["addr_info"]
        )
        assert ipv4 == [("clat0", "192.0.0.1"), ("lo", "127.0.0.1")], f"{tag}: IPv4 addresses {ipv4}"
        default4 = " ".join(machine.succeed("ip -4 route show default").split())
        assert default4 == "default via 192.0.0.2 dev clat0 mtu 1480", f"{tag}: IPv4 default route: {default4}"
        default6 = json.loads(machine.succeed("ip -j -6 route show default"))
        assert len(default6) == 1, f"{tag}: IPv6 default routes {default6}"
        route = default6[0]
        assert route["dev"] == "eth1" and route["metric"] == 100, f"{tag}: {route}"
        if name == "static":
            assert route["gateway"] == "fe80::1" and route.get("protocol") != "ra", f"{tag}: {route}"
        else:
            assert route["gateway"].startswith("fe80::") and route.get("protocol") == "ra", f"{tag}: {route}"
        # the guard accepts a link-local gateway, and nothing failed
        machine.wait_until_succeeds("grep '\"outcome\": \"committed\"' /run/netif/guard/status.json >/dev/null", timeout=120)
        failed = machine.succeed("systemctl --failed --no-legend --plain").strip()
        assert failed == "", f"{tag}: failed units: {failed}"
        # DNS: IPv6 nameservers only
        machine.wait_until_succeeds(f"grep '{DNS}' /run/systemd/resolve/resolv.conf >/dev/null", timeout=60)
        uplink = nameservers(machine, "/run/systemd/resolve/resolv.conf")
        assert uplink == [DNS], f"{tag}: nameservers {uplink}"
        stub = nameservers(machine, "/etc/resolv.conf")
        print(f"FINDING {tag}: /etc/resolv.conf names {stub}, systemd-resolved asks {uplink}")
        assert all(":" in server or server.startswith("127.") for server in stub), f"{tag}: an IPv4 nameserver: {stub}"
        # after a boot the first query can meet a nameserver that the
        # machine cannot reach yet
        machine.wait_until_succeeds(f"dig +short AAAA web.test | grep '{MAPPED}' >/dev/null", timeout=60)
        observe(f"{tag}: systemd-resolved and its fallback servers", machine, "journalctl -b --no-pager -u systemd-resolved.service | grep -i 'fallback\\|degraded' | tail -n 3")
        assert machine.succeed("dig +short AAAA web.test").split() == [MAPPED], f"{tag}: DNS64"
        assert machine.succeed("dig +short A web.test").split() == [SERVER4], f"{tag}: the A record"
        assert MAPPED in machine.succeed("getent ahosts web.test"), f"{tag}: getent"


    def assert_reaches_ipv4(machine, tag):
        """G4: a name through DNS64 and NAT64. G23: a literal through the CLAT."""
        before = clat_translated(machine)
        machine.wait_until_succeeds(f"curl -sS --max-time 5 {BY_NAME}/ >/dev/null", timeout=60)
        assert machine.succeed(f"curl -sS --max-time 10 {BY_NAME}/").strip() == SEEN, f"{tag}: by name"
        machine.succeed("ping -6 -c2 -W2 web.test >/dev/null")
        two_megabytes(machine, tag, BY_NAME)
        # the name leads to the mapped IPv6 address, not into the CLAT
        # (the CLAT's counters are no proof: systemd-resolved may try
        # its IPv4 fallback servers through it in the background)
        remote = machine.succeed(f"curl -sS --max-time 10 -o /dev/null -w '%{{remote_ip}}' {BY_NAME}/").strip()
        assert remote == MAPPED, f"{tag}: the name led to {remote}"

        machine.wait_until_succeeds(f"curl -sS --max-time 5 {LITERAL}/ >/dev/null", timeout=60)
        assert machine.succeed(f"curl -sS --max-time 10 {LITERAL}/").strip() == SEEN, f"{tag}: literal"
        machine.succeed(f"ping -c2 -W2 {SERVER4} >/dev/null")
        two_megabytes(machine, tag, LITERAL)
        # a program that picks the A record itself is served by the CLAT
        assert machine.succeed("curl -4 -sS --max-time 10 http://web.test/").strip() == SEEN, f"{tag}: the A record"
        moved = clat_translated(machine) - before
        print(f"FINDING {tag}: the CLAT translated {moved} packets")
        assert moved > 0, f"{tag}: the literal did not go through the CLAT"


    hosts = [static, slaac]

    with state_dump_on_failure(
        [static, slaac, provider, server4],
        extra=[
            "ip netns exec clat jool_siit -i clat stats display",
            "ip netns exec nat64 jool -i default stats display",
            "ip -6 neigh show proxy",
            "nft list table inet clat",
            "systemctl status clat.service --no-pager",
        ],
    ):
        start_all()
        for machine in [provider, server4, static, slaac]:
            machine.wait_for_unit("multi-user.target", timeout=300)
        provider.wait_for_unit("jool-netns.service", timeout=60)
        provider.wait_for_unit("coredns.service", timeout=60)

        with subtest("probe2 GW-2: the service's CLAT against a provider's NAT64 prefix, no beacon, no follower"):
            print_versions(static, ["kernel", "ifstate", "jool"])
            for machine in hosts:
                name = machine.name
                print(f"FINDING GW2 {name}: the CLAT units: " + machine.execute("systemctl list-units --all --no-legend --plain 'clat*' | tr -s ' ' | tr '\n' '|'; systemctl --failed --no-legend --plain")[1].strip())
                print(f"FINDING GW2 {name}: the CLAT's pool6 and mapping: " + machine.execute("ip netns exec clat jool_siit -i clat global display | grep pool6; ip netns exec clat jool_siit -i clat eamt display --csv --no-headers")[1].strip().replace("\n", " | "))
                print(f"FINDING GW2 {name}: the service's table: " + machine.execute("nft list table inet clat | grep -E 'elements|comment' | tr -s ' ' | tr '\n' '|'")[1].strip())
                for label, step in [("N45 online", lambda: assert_online(machine, name)), ("G4, G23 a name through DNS64 and NAT64, a literal through the CLAT, 2 MB each way", lambda: assert_reaches_ipv4(machine, name))]:
                    try:
                        step()
                        print(f"FINDING GW2 {name}: {label}: PASS")
                    except Exception as error:
                        print(f"FINDING GW2 {name}: {label}: FAIL {str(error)[:600]!r}")
                for size in [1232, 1233]:
                    print(f"FINDING GW2 {name}: ping -M do -s {size} through the CLAT: rc={machine.execute(f'ping -M do -c2 -W2 -s {size} {SERVER4}')[0]}")
                for size in [1200, 1452, 4000]:
                    print(f"FINDING GW2 {name}: UDP echo of {size} bytes through the CLAT: rc={machine.execute(f'udp-echo {SERVER4} {size}')[0]}")
                # what the service's rules do here that the fixture has not
                before = machine.succeed("nft list table inet clat | grep -E 'comment' | grep -o 'packets [0-9]* .*comment \"[a-z-]*\"' | tr '\n' '|'")
                provider.execute(f"ping -c2 -W1 {CLAT[name]}")
                after = machine.succeed("nft list table inet clat | grep -E 'comment' | grep -o 'packets [0-9]* .*comment \"[a-z-]*\"' | tr '\n' '|'")
                print(f"FINDING GW2 {name}: the provider pings the CLAT address from its own address (not pool6): counters before {before} after {after}; guard: " + machine.succeed("ip netns exec clat nft list table inet guard | grep -o 'packets [0-9]* .*comment \"[a-z-]*\"' | tr '\n' '|'"))

        with subtest("probe2 GW-2: discovery of the provider's prefix (RFC 7050 by DNS64, PREF64 in the advertisement)"):
            for machine in hosts:
                name = machine.name
                status, out = machine.execute(f"dig +short AAAA ipv4only.arpa @{DNS}")
                named = [machine.execute(f"python3 /etc/probe2/clat-follow.py prefix {answer}")[1].strip() for answer in out.split()]
                print(f"FINDING GW2 {name}: RFC 7050: `ipv4only.arpa` from the provider's DNS64: rc={status} {out.split()}; the service's own `clat-follow prefix` makes of it: {named}; the CLAT runs on ${pool}")
            status, out = slaac.execute("rdisc6 -1 -w 3000 eth1 2>&1")
            print(f"FINDING GW2 slaac: PREF64: rdisc6 shows: rc={status} " + out.strip().replace("\n", " | "))
            slaac.execute("rm -f /tmp/ra; (timeout 6 tcpdump -vvni eth1 -c 1 'icmp6 and ip6[40] == 134' > /tmp/ra 2>/dev/null &) ; sleep 1; rdisc6 -1 -w 2000 eth1 >/dev/null 2>&1; sleep 3")
            print("FINDING GW2 slaac: PREF64: the advertisement on the wire: " + slaac.execute("cat /tmp/ra")[1].strip().replace("\n", " | "))
            print("FINDING GW2 slaac: kernel: " + slaac.execute("uname -r; ip -6 route show | grep -i 64 | head -n 5")[1].strip().replace("\n", " | "))

        for machine in hosts:
            with subtest(f"probe2 GW-2: {machine.name}: an IfState apply changes nothing; a reboot keeps IPv4"):
                name = machine.name
                for label, step in [
                    ("an IfState reapply is a no-op", lambda: assert_ifstate_noop(machine)),
                    ("IPv4 after the apply", lambda: assert_reaches_ipv4(machine, name)),
                ]:
                    try:
                        step()
                        print(f"FINDING GW2 {name}: {label}: PASS")
                    except Exception as error:
                        print(f"FINDING GW2 {name}: {label}: FAIL {str(error)[:600]!r}")
                machine.shutdown()
                machine.start()
                machine.wait_for_unit("multi-user.target", timeout=300)
                for label, step in [("online after a reboot", lambda: assert_online(machine, name)), ("IPv4 after a reboot", lambda: assert_reaches_ipv4(machine, name))]:
                    try:
                        step()
                        print(f"FINDING GW2 {name}: {label}: PASS")
                    except Exception as error:
                        print(f"FINDING GW2 {name}: {label}: FAIL {str(error)[:600]!r}")

        print("PROBE_CLAT_PROVIDER_OK")
  '';
}
