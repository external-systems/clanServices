# Transit tunnels (SPEC.md D77, design-routed-fabric §3.4, owner
# decision O1). A transit tunnel is its own WireGuard link, outside the
# fabric, beside the fabric adjacency of the same two machines. It is
# declared on the owner only (`border.transit.cloud`); the upstream end,
# the keys, routes, rules and guard rules are derived.
#
#   isp    192.168.1.254  the outside; the client addresses are on its lo
#   cloud  spine, the UPSTREAM end (has the public path)
#   home   spine, the OWNER (border.ownedPrefixes); holds the public address
#   far    leaf on home; an owned address is routed past home to it
#
# T00..T08 are the verdicts of the probe `probe-transit-split` (round 61),
# now against the service's own rendering. Each verdict is soft: every
# one is printed and the suite fails at the end with the full list.
{
  lib,
  inputs,
  nodes,
  ...
}: let
  fleet = name: nodes.${name}.clan.networkFacts.fabric.fleet;
  adj = name: remote: (fleet name).adjacencies.${remote};
  members = {
    cloud = "192.168.1.2";
    home = "192.168.1.3";
    far = "192.168.1.4";
  };
  stable = lib.mapAttrs (name: _: {inherit (fleet name) ipv4 ipv6;}) members;
  owned4 = "198.51.100.0/24";
  owned6 = "2001:db8:100::/64";
  public = "198.51.100.10";
  public6 = "2001:db8:100::10";
  past = "198.51.100.20";
  client = "203.0.113.50";
  client6 = "2001:db8:50::1";
  tunnel = (fleet "home").transit.cloud;
in {
  name = "routed-fabric-transit";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines =
        lib.mapAttrs (_: _: {}) members
        // {
          isp = {};
        };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) members;
        };

        fleet = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings = {
              site = "lab";
              endpointSources = [
                {
                  service = "clan-core/internet";
                  instance = "underlay";
                }
              ];
            };
            leaf.settings.site = "lab";
            spine.machines = {
              cloud = {};
              # D77 (A1): a border with a transit tunnel needs no
              # upstream session
              home.settings.border = {
                ownedPrefixes = [owned4 owned6];
                # 1396 - 96: a tunnel MTU of 1300, below the fabric links'
                transit.cloud.underlayMtu = 1396;
              };
            };
            leaf.machines.far.settings.spines = ["home"];
          };
        };
      };
    };
  };

  nodes =
    lib.mapAttrs
    (_name: address: {pkgs, ...}: {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${address}/24" "2001:db8:1::${lib.last (lib.splitString "." address)}/64"];
          # every member's main default is the ISP on the underlay
          routes = [
            {
              to = "0.0.0.0/0";
              via = "192.168.1.254";
            }
            {
              to = "::/0";
              via = "2001:db8:1::254";
            }
          ];
        })
      ];
      environment.systemPackages = [
        pkgs.tcpdump
        pkgs.netcat-openbsd
        pkgs.socat
      ];
      virtualisation = {
        cores = 1;
        memorySize = 1536;
      };
    })
    members
    // {
      isp = {pkgs, ...}: {
        imports = [
          (import ../../../../tests/ifstate-vm.nix {
            ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
            addresses = ["192.168.1.254/24" "2001:db8:1::254/64"];
            withBase = true;
            # the operator's routes: the owned prefixes to the upstream end
            routes = [
              {
                to = owned4;
                via = "192.168.1.2";
              }
              {
                to = owned6;
                via = "2001:db8:1::2";
              }
            ];
          })
        ];
        networking.firewall.enable = false;
        environment.systemPackages = [
          pkgs.tcpdump
          pkgs.netcat-openbsd
          pkgs.socat
        ];
        virtualisation = {
          cores = 1;
          memorySize = 1024;
        };
      };
    };

  testScript = ''
    ${import ../../../../tests/suite-lib.nix}

    fabric = [cloud, home, far]
    stable = ${builtins.toJSON stable}
    home_far = "${(adj "home" "far").interface}"
    far_home = "${(adj "far" "home").interface}"
    far_on_home_link = "${(adj "far" "home").ipv4}"
    loopback = "${(fleet "home").loopback}"
    public, public6, past, client, client6 = "${public}", "${public6}", "${past}", "${client}", "${client6}"
    rt, rt_mtu = "${tunnel.interface}", ${toString tunnel.mtu}
    owned4, owned6 = "${owned4}", "${owned6}"
    guard = "inet routed-fabric-fleet"

    RESULTS = []


    def verdict(key, safe, detail=""):
        RESULTS.append((key, bool(safe), detail))
        print(f"HOSTILE {'SAFE' if safe else 'GAP '} {key}: {detail}")


    def capture(machine, unit, iface, direction, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -Q {direction} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit, flags="-n"):
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump {flags} -r /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def mss(lines):
        """The MSS option of the first captured segment; 0 when none was seen."""
        if not lines:
            return 0
        return int(lines[0].split("mss ")[1].split(",")[0].split("]")[0])


    with state_dump_on_failure(fabric, ["wg show", "vtysh -c 'show bgp summary'"]):
        start_all()
        isp.wait_for_unit("multi-user.target")
        isp.succeed(f"ip addr add {client}/32 dev lo; ip -6 addr add {client6}/128 dev lo")

        with subtest("fabric up; the transit tunnel is a second link between cloud and home"):
            for machine in fabric:
                machine.wait_for_unit("frr.service", timeout=180)
            for machine, sessions in [(cloud, 2), (home, 4), (far, 2)]:
                machine.wait_until_succeeds(
                    f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{sessions}$' >/dev/null",
                    timeout=240,
                )
            # the keys are clan vars: the tunnel comes up by itself
            home.wait_until_succeeds(f"test \"$(wg show {rt} latest-handshakes | awk '{{print $2}}')\" -gt 0", timeout=120)
            home.succeed(f"ip addr add {public}/32 dev {loopback}; ip -6 addr add {public6}/128 dev {loopback}")
            far.succeed(f"ip addr add {past}/32 dev lo")
            home.succeed(f"ip route replace {past}/32 via {far_on_home_link} dev {home_far}")
            for machine in [cloud, home]:
                observe(f"tunnel rendering on {machine.name}", machine, f"ip -d link show {rt} | head -n1; ip rule; ip -6 rule; ip route show table all dev {rt}; ip -6 route show table all dev {rt}; wg show {rt} allowed-ips")
            with soft_checks("rendering") as check:
                acl = {m.name: m.succeed(f"wg show {rt} allowed-ips").split(None, 1)[1].split() for m in [cloud, home]}
                check(sorted(acl["home"]) == ["0.0.0.0/0", "::/0"], "the owner's tunnel ACL is 0/0", acl["home"])
                check(sorted(acl["cloud"]) == sorted([owned4, owned6]), "the upstream end's tunnel ACL is the owned prefixes", acl["cloud"])
                check(cloud.succeed("sysctl -n net.ipv4.ip_forward").strip() == "1", "the upstream end forwards")
                check(rt not in home.succeed("vtysh -c 'show running-config'"), "no BGP on the tunnel")
                check(int(home.succeed(f"cat /sys/class/net/{rt}/mtu").strip()) == rt_mtu, "the tunnel MTU follows border.transit.<upstream>.underlayMtu", rt_mtu)
            fabric_acl = {m.name: m.succeed("wg show all allowed-ips | grep '^rf' || true") for m in [cloud, home]}
            zero = [name for name, text in fabric_acl.items() if "/0" in text]
            verdict("T08 the fabric link between the two transit ends has no 0/0 ACL", not zero, f"{fabric_acl}")

        with subtest("T00: the fabric's own traffic uses the fabric link, never the transit tunnel"):
            capture(cloud, "cap-t00", rt, "in", "icmp or icmp6")
            capture(home, "cap-t00", rt, "in", "icmp or icmp6")
            far.succeed(f"ping -c 3 -W 2 {stable['cloud']['ipv4']}")
            cloud.succeed(f"ping -6 -c 3 -W 2 {stable['far']['ipv6']}")
            home.succeed(f"ping -c 3 -W 2 {stable['cloud']['ipv4']}")
            on_tunnel = captured(cloud, "cap-t00") + captured(home, "cap-t00")
            verdict("T00 fabric traffic between the transit ends does not use the transit tunnel", not on_tunnel, f"{len(on_tunnel)} packets on {rt}")

        with subtest("T01: an outside client reaches the owner and the reply returns through the tunnel"):
            for label, flag, target, source in [("IPv4", "", public, client), ("IPv6", "-6", public6, client6)]:
                capture(home, "cap-t01-in", rt, "in", "icmp or icmp6")
                capture(home, "cap-t01-out", rt, "out", "icmp or icmp6")
                capture(home, "cap-t01-eth", "eth1", "out", f"(icmp or icmp6) and host {source}")
                capture(cloud, "cap-t01-rt", rt, "in", "icmp or icmp6")
                code, out = isp.execute(f"ping {flag} -c 3 -W 2 -I {source} {target} 2>&1")
                requests = len([line for line in captured(home, "cap-t01-in") if "echo request" in line])
                replies = len([line for line in captured(home, "cap-t01-out") if "echo reply" in line])
                underlay = len([line for line in captured(home, "cap-t01-eth") if "echo reply" in line])
                at_cloud = len([line for line in captured(cloud, "cap-t01-rt") if "echo reply" in line])
                print(f"FINDING return ({label}): ping rc={code}; home {rt} in requests={requests}, {rt} out replies={replies}, eth1 out replies={underlay}; cloud {rt} in replies={at_cloud}")
                verdict(f"T01 outside reaches an owned address on the owner; the reply returns through the tunnel ({label})", code == 0 and requests >= 3 and replies == requests and underlay == 0 and at_cloud >= 3, out.strip().splitlines()[-1] if out.strip() else "")

        with subtest("T02: outside cannot reach a fabric address through the upstream end"):
            isp.succeed(f"ip route add {stable['far']['ipv4']}/32 via 192.168.1.2")
            before = drops(cloud, guard, "outside to a fabric address")
            capture(home, "cap-t02", "any", "in", f"icmp and host {client}")
            code, _ = isp.execute(f"ping -c 3 -W 1 -I {client} {stable['far']['ipv4']}")
            seen = captured(home, "cap-t02")
            after = drops(cloud, guard, "outside to a fabric address")
            verdict("T02 outside traffic to a fabric address is refused on the upstream end", code != 0 and not seen and after >= before + 3, f"cloud dropped {after - before}; {len(seen)} packets reached home")

        with subtest("T03: a forged fabric source from outside does not enter the tunnel"):
            forged = stable["far"]["ipv4"]
            isp.succeed(f"ip addr add {forged}/32 dev lo")
            before = drops(cloud, guard, "fabric source from outside the fabric")
            capture(home, "cap-t03", rt, "in", "icmp")
            isp.execute(f"ping -c 3 -W 1 -I {forged} {public}")
            seen = [line for line in captured(home, "cap-t03") if "echo request" in line]
            after = drops(cloud, guard, "fabric source from outside the fabric")
            isp.succeed(f"ip addr del {forged}/32 dev lo")
            verdict("T03 a forged member source from outside is refused on the upstream end", not seen and after >= before + 3, f"cloud dropped {after - before}; {len(seen)} entered the tunnel")

        with subtest("T04: an owned source from outside does not enter the tunnel"):
            for label, flag, forged, target in [("IPv4", "", "198.51.100.77", public), ("IPv6", "-6", "2001:db8:100::77", public6)]:
                isp.succeed(f"ip addr add {forged} dev lo")
                before = drops(cloud, guard, "transit: our own source from outside")
                capture(home, "cap-t04", rt, "in", "icmp or icmp6")
                isp.execute(f"ping {flag} -c 3 -W 1 -I {forged} {target}")
                seen = [line for line in captured(home, "cap-t04") if "echo request" in line]
                after = drops(cloud, guard, "transit: our own source from outside")
                isp.succeed(f"ip addr del {forged} dev lo")
                verdict(f"T04 our own prefix as a source from outside is refused on the upstream end ({label})", not seen and after >= before + 3, f"cloud dropped {after - before}; {len(seen)} entered the tunnel")

        with subtest("T05: outside traffic ends on the owner"):
            before = drops(home, guard, "from outside into a fabric link")
            capture(far, "cap-t05", far_home, "in", f"icmp and host {client}")
            code, _ = isp.execute(f"ping -c 3 -W 1 -I {client} {past}")
            seen = [line for line in captured(far, "cap-t05") if "echo request" in line]
            after = drops(home, guard, "from outside into a fabric link")
            verdict("T05 an owned address past the owner is not reached from outside", code != 0 and not seen and after >= before + 3, f"home dropped {after - before}; {len(seen)} reached far")

        with subtest("T06: a rooted owner cannot send a source it does not own into the tunnel"):
            home.succeed(f"ip route add {client}/32 dev {rt}")
            errors_before = int(cloud.succeed(f"cat /sys/class/net/{rt}/statistics/rx_errors").strip())
            capture(isp, "cap-t06", "eth1", "in", f"icmp and src host {stable['home']['ipv4']}")
            home.execute(f"ping -c 3 -W 1 -I {stable['home']['ipv4']} {client}")
            seen = captured(isp, "cap-t06")
            errors_after = int(cloud.succeed(f"cat /sys/class/net/{rt}/statistics/rx_errors").strip())
            home.succeed(f"ip route del {client}/32 dev {rt}")
            verdict("T06 the upstream end's WireGuard refuses a source outside ownedPrefixes", not seen and errors_after >= errors_before + 3, f"cloud {rt} rx_errors +{errors_after - errors_before}; {len(seen)} left cloud")

        with subtest("T06b: the owner refuses a destination it does not own from the tunnel"):
            # what a rooted upstream end could send: widen its ACL, route another address into the tunnel
            other = "192.0.2.99"
            peer = cloud.succeed(f"wg show {rt} peers").strip()
            cloud.succeed(f"wg set {rt} peer {peer} allowed-ips {owned4},{owned6},{other}/32")
            cloud.succeed(f"ip route add {other}/32 dev {rt}")
            before = drops(home, guard, "transit: outside reaches ownedPrefixes only")
            cloud.execute(f"ping -c 3 -W 1 -I 192.168.1.2 {other}")
            after = drops(home, guard, "transit: outside reaches ownedPrefixes only")
            cloud.succeed(f"ip route del {other}/32 dev {rt}")
            cloud.succeed(f"wg set {rt} peer {peer} allowed-ips {owned4},{owned6}")
            verdict("T06b the tunnel delivers only owned destinations on the owner", after >= before + 3, f"home dropped {after - before}")

        with subtest("T07: the MSS of a TCP flow through the tunnel fits the tunnel"):
            home.succeed("nft insert rule inet nixos-fw input-allow tcp dport 8099 accept")
            home.succeed("systemd-run --unit=t07-listen $(command -v socat) TCP6-LISTEN:8099,fork,reuseaddr EXEC:true")
            home.wait_until_succeeds("ss -tln | grep ':8099 ' >/dev/null", timeout=30)
            for label, target, source, overhead in [("IPv4", public, client, 40), ("IPv6", public6, client6, 60)]:
                capture(home, "cap-t07-syn", rt, "in", "tcp port 8099 and tcp[tcpflags] & tcp-syn != 0" if label == "IPv4" else "ip6 and tcp port 8099")
                capture(isp, "cap-t07-synack", "eth1", "in", "tcp port 8099 and tcp[tcpflags] & tcp-syn != 0" if label == "IPv4" else "ip6 and tcp port 8099")
                code, _ = isp.execute(f"nc -z -w 3 -s {source} {target} 8099")
                syn = [line for line in captured(home, "cap-t07-syn", "-nv") if "mss" in line and "Flags [S]" in line]
                synack = [line for line in captured(isp, "cap-t07-synack", "-nv") if "mss" in line and "Flags [S.]" in line]
                syn_mss, synack_mss = mss(syn), mss(synack)
                print(f"FINDING mss ({label}): connect rc={code}; SYN arriving on the owner has mss {syn_mss}; SYN-ACK arriving at the client has mss {synack_mss}; tunnel mtu {rt_mtu}")
                verdict(f"T07 SYN and SYN-ACK carry an MSS that fits the tunnel ({label})", code == 0 and 0 < syn_mss <= rt_mtu - overhead and 0 < synack_mss <= rt_mtu - overhead, f"syn {syn_mss}, syn-ack {synack_mss}, limit {rt_mtu - overhead}")

        print("HOSTILE SUMMARY")
        for key, safe, detail in RESULTS:
            print(f"  {'SAFE' if safe else 'GAP '} {key}" + (f" [{detail}]" if not safe else ""))
        gaps = [key for key, safe, _ in RESULTS if not safe]
        assert not gaps, f"{len(gaps)} gap(s): {gaps}"
    print("ROUTED_FABRIC_TRANSIT_OK")
  '';
}
