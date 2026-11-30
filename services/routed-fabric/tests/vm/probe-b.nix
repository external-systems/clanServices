# THROWAWAY review probe (part 2, area fabric): transit and border items
# FAB-12, FAB-3, FAB-2, FAB-4. Topology of `routed-fabric-transit`, plus
# an upstream BGP session home <-> isp and two fabric origins inside the
# owned prefix (they stand in for VIP blocks inside ownedPrefixes).
# Prints FINDING lines; asserts nothing but the setup.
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
  farOrigin = "198.51.100.64/26";
  homeOrigin = "198.51.100.128/26";
  tunnel = (fleet "home").transit.cloud;
in {
  name = "probe-fabric-b";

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
              home.settings.border = {
                ownedPrefixes = [owned4 owned6];
                transit.cloud.underlayMtu = 1396;
                upstreamPeers = [
                  {
                    address = "192.168.1.254";
                    asn = 64999;
                  }
                ];
              };
            };
            leaf.machines.far.settings.spines = ["home"];
          };
        };

        origins = {
          module.name = "origin-fixture";
          module.input = "self";
          roles.default.machines = {
            far.settings.prefixes = [farOrigin];
            home.settings.prefixes = [homeOrigin];
          };
        };
      };
    };

    modules.origin-fixture = {
      _class = "clan.service";
      manifest = {
        name = "origin-fixture";
        description = "A network behind a member, carried by the fabric";
        readme = "Publishes fabric_origin for the probe.";
        exports.out = ["fabric_origin"];
      };
      roles.default = {
        description = "Publish the network";
        interface = {lib, ...}: {
          options.prefixes = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Networks to originate.";
          };
        };
        perInstance = {
          settings,
          mkExports,
          ...
        }: {
          exports = mkExports {fabric_origin.prefixes = settings.prefixes;};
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
        services.frr = {
          bgpd.enable = true;
          bfdd.enable = true;
          config = ''
            router bgp 64999
             bgp router-id 192.168.1.254
             no bgp ebgp-requires-policy
             no bgp default ipv4-unicast
             neighbor 192.168.1.3 remote-as external
             neighbor 192.168.1.3 bfd
             address-family ipv4 unicast
              neighbor 192.168.1.3 activate
             exit-address-family
          '';
        };
        environment.systemPackages = [
          pkgs.tcpdump
          pkgs.netcat-openbsd
        ];
        virtualisation = {
          cores = 1;
          memorySize = 1024;
        };
      };
    };

  testScript = ''
    import json
    import re

    ${import ../../../../tests/suite-lib.nix}

    fabric = [cloud, home, far]
    stable = ${builtins.toJSON stable}
    home_far = "${(adj "home" "far").interface}"
    home_cloud = "${(adj "home" "cloud").interface}"
    cloud_home = "${(adj "cloud" "home").interface}"
    loopback = "${(fleet "home").loopback}"
    rt = "${tunnel.interface}"
    rule_priority = ${toString tunnel.priority}
    owned4, owned6 = "${owned4}", "${owned6}"
    far_origin, home_origin = "${farOrigin}", "${homeOrigin}"
    public, public6 = "198.51.100.10", "2001:db8:100::10"
    vip_home, vip_far = "198.51.100.129", "198.51.100.65"
    client, client6 = "203.0.113.50", "2001:db8:50::1"
    guard = "inet routed-fabric-fleet"


    def fact(key, text):
        print(f"FINDING {key} {text}")


    def capture(machine, unit, iface, direction, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -Q {direction} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit, flags="-n"):
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump {flags} -r /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def last_line(out):
        lines = [line for line in out.strip().splitlines() if line.strip()]
        return lines[-2] if len(lines) >= 2 and "rtt" in lines[-1] else (lines[-1] if lines else "")


    def isp_bgp():
        return sorted(json.loads(isp.succeed("vtysh -c 'show bgp ipv4 unicast json'")).get("routes", {}).keys())


    start_all()
    isp.wait_for_unit("multi-user.target")
    isp.succeed(f"ip addr add {client}/32 dev lo; ip -6 addr add {client6}/128 dev lo")
    for machine in fabric:
        machine.wait_for_unit("frr.service", timeout=180)
    for machine, sessions in [(cloud, 2), (far, 2)]:
        machine.wait_until_succeeds(
            f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{sessions}$' >/dev/null",
            timeout=240,
        )
    home.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^5$' >/dev/null", timeout=240)
    home.wait_until_succeeds(f"test \"$(wg show {rt} latest-handshakes | awk '{{print $2}}')\" -gt 0", timeout=120)
    home.succeed(f"ip addr add {public}/32 dev {loopback}; ip -6 addr add {public6}/128 dev {loopback}")
    # the origins are real networks behind their members (FRR announces a `network` only with a route for it)
    home.succeed(f"ip link add z0 type dummy; ip link set z0 up; ip addr add {vip_home}/26 dev z0")
    far.succeed(f"ip link add z0 type dummy; ip link set z0 up; ip addr add {vip_far}/26 dev z0")
    announced = seconds_until(isp, f"vtysh -c 'show bgp ipv4 unicast json' | grep -F '{home_origin}'", limit=120)
    print(f"FINDING setup the border's own origin reached the upstream peer after {announced} s")
    cloud.wait_until_succeeds(f"ip route show {home_origin} | grep via >/dev/null", timeout=60)
    home.wait_until_succeeds(f"ip route show {far_origin} | grep via >/dev/null", timeout=60)
    observe("home routes and rules", home, f"ip route; ip rule; ip route show table all dev {rt}; vtysh -c 'show bgp ipv4 unicast'")
    observe("cloud routes", cloud, "ip route; ip rule")
    observe("isp routes", isp, "ip route; vtysh -c 'show bgp ipv4 unicast'")
    observe("home guard", home, f"nft list table {guard}")

    with subtest("FAB-12 a border spine announces a fabric-learned prefix upstream and drops its traffic"):
        try:
            routes = isp_bgp()
            fact("FAB-12", f"the upstream peer's BGP table from the border: {routes}; fabric-learned {far_origin} (far's, inside ownedPrefixes) announced: {far_origin in routes}; the border's own {home_origin} announced: {home_origin in routes}")
            path = isp.succeed(f"ip route get {vip_far}").strip()
            before = drops(home, guard, "from outside into a fabric link")
            capture(far, "cap-fab12", "any", "in", f"icmp and src host {client}")
            code, out = isp.execute(f"ping -c 3 -W 1 -I {client} {vip_far} 2>&1")
            seen = [line for line in captured(far, "cap-fab12") if "echo request" in line]
            after = drops(home, guard, "from outside into a fabric link")
            fact("FAB-12", f"upstream -> {vip_far} (on far, announced by the border): isp route [{' '.join(path.split())}]; ping rc={code} [{last_line(out)}]; home guard 'from outside into a fabric link' +{after - before}; {len(seen)} echo requests reached far")
            capture(home, "cap-c-eth", "eth1", "in", f"icmp and host {vip_home}")
            capture(home, "cap-c-out", "any", "out", f"icmp and host {vip_home}")
            cloud.execute("systemctl stop cap-c-rt 2>/dev/null; rm -f /tmp/cap-c-rt")
            cloud.succeed(f"systemd-run --unit=cap-c-rt $(command -v tcpdump) -pUni any -w /tmp/cap-c-rt 'icmp and host {vip_home}'")
            cloud.wait_until_succeeds("test -s /tmp/cap-c-rt", timeout=20)
            stat_before = cloud.succeed("nstat -az 2>/dev/null | grep -E 'IpInNoRoutes|IpInAddrErrors|IPReversePathFilter|IpOutNoRoutes|IpInDiscards|IpOutDiscards|IpForwDatagrams' || true")
            rules_before = cloud.succeed("nft list ruleset | grep -E 'counter packets [1-9]' | grep drop || true")
            capture(isp, "cap-c-isp", "eth1", "in", f"icmp and host {vip_home}")
            egress_before = drops(home, guard, "fabric destination on a link outside the fabric")
            code, out = isp.execute(f"ping -c 3 -W 1 -I {client} {vip_home} 2>&1")
            trace = {name: captured(machine, unit)[:2] for name, machine, unit in [("home eth1 in", home, "cap-c-eth"), ("home any out", home, "cap-c-out"), ("cloud any both", cloud, "cap-c-rt"), ("isp eth1 in", isp, "cap-c-isp")]}
            stat_after = cloud.succeed("nstat -az 2>/dev/null | grep -E 'IpInNoRoutes|IpInAddrErrors|IPReversePathFilter|IpOutNoRoutes|IpInDiscards|IpOutDiscards|IpForwDatagrams' || true")
            rules_after = cloud.succeed("nft list ruleset | grep -E 'counter packets [1-9]' | grep drop || true")
            cloud_route = " ".join(cloud.succeed(f"ip route get {client} from {vip_home} iif {rt} 2>&1 || true").split())
            print(f"FINDING FAB-12 CONTROL diagnosis on the upstream end: route of the reply [{cloud_route}]; nstat before [{' '.join(stat_before.split())}] after [{' '.join(stat_after.split())}]; drop rules before [{rules_before.strip()}] after [{rules_after.strip()}]; rp_filter {' '.join(cloud.succeed('sysctl net.ipv4.conf.all.rp_filter net.ipv4.conf.' + rt + '.rp_filter').split())}")
            back = " ".join(home.succeed(f"ip route get {client} from {vip_home} 2>&1 || true").split())
            rpf = home.succeed("nft list chain inet nixos-fw rpfilter | grep -c . || true").strip()
            fact("FAB-12", f"CONTROL upstream -> {vip_home} (on the border itself, announced the same way): ping rc={code} [{last_line(out)}]; trace {trace}; the owner's reply route [{back}]; rpfilter chain lines {rpf}; home egress drops +{drops(home, guard, 'fabric destination on a link outside the fabric') - egress_before}")
            home.succeed(f"ip rule add from {owned4} to {client}/32 lookup main priority 9000")
            code, out = isp.execute(f"ping -c 3 -W 1 -I {client} {vip_home} 2>&1")
            home.succeed(f"ip rule del from {owned4} to {client}/32 lookup main priority 9000")
            fact("FAB-12", f"CONTROL2 the same with the owner's reply forced to the main table (out the way it came in): ping rc={code} [{last_line(out)}]")
            cloud.succeed(f"sysctl -w net.ipv4.conf.{rt}.rp_filter=0")
            code, out = isp.execute(f"ping -c 3 -W 1 -I {client} {vip_home} 2>&1")
            held = cloud.succeed(f"sysctl -n net.ipv4.conf.{rt}.rp_filter").strip()
            fact("FAB-12", f"CONTROL3 kernel rp_filter = 0 on the upstream end's transit link (reads {held} after), reply through the tunnel as rendered: ping rc={code} [{last_line(out)}]")
            cloud.succeed(f"sysctl -w net.ipv4.conf.{rt}.rp_filter=2")
            # fix candidate: announce upstream only what the border originates (empty AS path)
            conf = home.succeed("vtysh -c 'show running-config'")
            found = re.search(r"neighbor 192\.168\.1\.254 route-map (\S+) out", conf)
            assert found is not None
            border_map = found.group(1)
            home.succeed("vtysh -c 'conf t' -c 'bgp as-path access-list rf_local seq 5 permit ^$' -c 'route-map " + border_map + " permit 10' -c 'match as-path rf_local'")
            home.succeed("vtysh -c 'clear bgp ipv4 unicast 192.168.1.254 soft out'; sleep 10")
            routes = isp_bgp()
            fact("FAB-12", f"FIX 'match as-path ^$' on the upstream export map: the upstream peer's table is now {routes}; fabric-learned {far_origin} announced: {far_origin in routes}; CONTROL the border's own {home_origin} still announced: {home_origin in routes}")
        except Exception as error:
            fact("FAB-12", f"PROBE-ERROR {error!r}")

    with subtest("FAB-3 an unused owned address loops between the owner and the upstream"):
        try:
            # the client address is on the ISP itself: let it take its own source back from the wire
            isp.succeed("sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv4.conf.all.accept_local=1 net.ipv4.conf.eth1.accept_local=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.eth1.rp_filter=0")
            cases = [("IPv4", "", "198.51.100.20", client, owned4, public), ("IPv6", "-6", "2001:db8:100::99", client6, owned6, public6)]
            for label, flag, unused, source, owned, live in cases:
                route = home.succeed(f"ip {flag} route get {unused} from {source} iif {rt} 2>&1 || true").strip()
                capture(home, "cap-fab3", rt, "in", f"dst host {unused}")
                code, out = isp.execute(f"ping {flag} -c 1 -W 3 -I {source} {unused} 2>&1")
                lines = captured(home, "cap-fab3", "-nv")
                ttls = [int(a or b) for a, b in re.findall(r"ttl (\d+)|hlim (\d+)", " ".join(lines))]
                fact("FAB-3", f"{label} one echo request to the unused owned address {unused}: home routes it [{' '.join(route.split())}]; copies arriving on the owner's tunnel: {len(ttls)}, TTLs {ttls[:6]}..{ttls[-3:]}; ping rc={code} [{' | '.join(out.strip().splitlines()[1:3])}]")
                home.succeed(f"ip {flag} route add unreachable {owned} metric 4294967000")
                capture(home, "cap-fab3", rt, "in", f"dst host {unused}")
                code, out = isp.execute(f"ping {flag} -c 1 -W 3 -I {source} {unused} 2>&1")
                lines = captured(home, "cap-fab3", "-nv")
                ttls = [int(a or b) for a, b in re.findall(r"ttl (\d+)|hlim (\d+)", " ".join(lines))]
                fact("FAB-3", f"{label} FIX unreachable {owned} metric 4294967000 on the owner: copies on the tunnel: {len(ttls)}, TTLs {ttls}; ping rc={code} [{' | '.join(out.strip().splitlines()[1:3])}]")
                code, out = isp.execute(f"ping {flag} -c 3 -W 2 -I {source} {live} 2>&1")
                fact("FAB-3", f"{label} CONTROL with the discard route a live owned address {live} still answers the outside: rc={code} [{last_line(out)}]")
                if not flag:
                    more = home.succeed(f"ip route get {vip_far}").strip()
                    fact("FAB-3", f"{label} CONTROL with the discard route the BGP more-specific still wins on the owner: [{' '.join(more.split())}]")
                home.succeed(f"ip {flag} route del unreachable {owned} metric 4294967000")
        except Exception as error:
            fact("FAB-3", f"PROBE-ERROR {error!r}")

    with subtest("FAB-2 outside traffic for a BGP-announced owned address at the upstream end"):
        try:
            isp.succeed(f"ip route replace {vip_home}/32 via 192.168.1.2")
            code, out = isp.execute(f"ping -c 3 -W 2 -I {client} {public} 2>&1")
            fact("FAB-2", f"CONTROL outside -> {public} (owned, on the owner, NOT announced in BGP) through the upstream end and the tunnel: rc={code} [{last_line(out)}]")
            route = cloud.succeed(f"ip route get {vip_home} from {client} iif eth1").strip()
            before = drops(cloud, guard, "from outside into a fabric link")
            capture(home, "cap-fab2", "any", "in", f"icmp and src host {client}")
            code, out = isp.execute(f"ping -c 3 -W 1 -I {client} {vip_home} 2>&1")
            seen = [line for line in captured(home, "cap-fab2") if "echo request" in line]
            after = drops(cloud, guard, "from outside into a fabric link")
            fact("FAB-2", f"outside -> {vip_home} (owned, on the owner, announced in BGP as {home_origin}): the upstream end routes it [{' '.join(route.split())}]; ping rc={code} [{last_line(out)}]; cloud guard 'from outside into a fabric link' +{after - before}; {len(seen)} echo requests reached the owner")
            # fix candidate: route by link class on the upstream end
            cloud.succeed(f"ip route add {owned4} dev {rt} table 777; ip rule add iif eth1 to {owned4} lookup 777 priority 9000")
            route = cloud.succeed(f"ip route get {vip_home} from {client} iif eth1").strip()
            capture(home, "cap-fab2-in", rt, "in", "icmp")
            capture(home, "cap-fab2-out", rt, "out", "icmp")
            code, out = isp.execute(f"ping -c 3 -W 2 -I {client} {vip_home} 2>&1")
            requests = len([line for line in captured(home, "cap-fab2-in") if "echo request" in line])
            replies = len([line for line in captured(home, "cap-fab2-out") if "echo reply" in line])
            fact("FAB-2", f"FIX on the upstream end 'ip rule iif eth1 to {owned4} lookup 777' (777: {owned4} dev {rt}): route [{' '.join(route.split())}]; ping rc={code} [{last_line(out)}]; owner tunnel in requests={requests}, tunnel out replies={replies}")
            # inside control: a fabric member still reaches the announced address by the fabric
            capture(cloud, "cap-fab2-m", rt, "in", "icmp")
            before = drops(cloud, guard, "outside to a fabric address")
            egress_before = drops(home, guard, "fabric destination on a link outside the fabric")
            back = " ".join(home.succeed(f"ip route get {stable['far']['ipv4']} from {vip_home} 2>&1 || true").split())
            code, out = far.execute(f"ping -c 3 -W 1 -I {stable['far']['ipv4']} {vip_home} 2>&1")
            leaked = captured(cloud, "cap-fab2-m")
            after = drops(cloud, guard, "outside to a fabric address")
            fact("FAB-2", f"NEW a fabric member (far, its fabric address) -> {vip_home} on the owner: ping rc={code} [{last_line(out)}]; the owner routes the reply [{back}]; owner guard 'fabric destination on a link outside the fabric' +{drops(home, guard, 'fabric destination on a link outside the fabric') - egress_before}; packets seen on cloud {rt}: {len(leaked)}; cloud guard 'outside to a fabric address' +{after - before}")
            code, out = cloud.execute(f"ping -c 3 -W 1 -I {stable['cloud']['ipv4']} {vip_home} 2>&1")
            fact("FAB-2", f"NEW the upstream end itself (its fabric address) -> {vip_home}: ping rc={code} [{last_line(out)}]")
            home.succeed(f"ip rule add from {owned4} to 198.18.0.0/15 lookup main priority {rule_priority - 1}")
            code, out = far.execute(f"ping -c 3 -W 1 -I {stable['far']['ipv4']} {vip_home} 2>&1")
            code_out, out_out = isp.execute(f"ping -c 3 -W 2 -I {client} {public} 2>&1")
            fact("FAB-2", f"NEW FIX on the owner 'ip rule from {owned4} to 198.18.0.0/15 lookup main' ahead of the return rule: far -> {vip_home} rc={code} [{last_line(out)}]; CONTROL outside -> {public} still returns by the tunnel: rc={code_out} [{last_line(out_out)}]")
            home.succeed(f"ip rule del from {owned4} to 198.18.0.0/15 lookup main priority {rule_priority - 1}")
            cloud.succeed(f"ip rule del iif eth1 to {owned4} lookup 777 priority 9000; ip route flush table 777")
            isp.succeed(f"ip route del {vip_home}/32 via 192.168.1.2")
        except Exception as error:
            fact("FAB-2", f"PROBE-ERROR {error!r}")

    with subtest("FAB-4 the owner end of a transit tunnel takes any source"):
        try:
            forged_cases = [
                ("far's fabric address", stable["far"]["ipv4"]),
                ("an address of far's fabric origin", "198.51.100.77"),
                ("an owned address", "198.51.100.200"),
                ("the owner's own underlay address", "192.168.1.3"),
            ]

            def attack(tag):
                for label, forged in forged_cases:
                    cloud.succeed(f"ip addr add {forged}/32 dev lo")
                    before = drops(home, guard, "fabric source from outside the fabric")
                    capture(home, "cap-fab4-in", rt, "in", f"icmp and src host {forged}")
                    capture(home, "cap-fab4-out", "any", "out", f"icmp and dst host {forged}")
                    cloud.execute(f"ping -c 3 -W 1 -I {forged} {public} 2>&1")
                    arrived = len([line for line in captured(home, "cap-fab4-in") if "echo request" in line])
                    answers = [line for line in captured(home, "cap-fab4-out") if "echo reply" in line]
                    after = drops(home, guard, "fabric source from outside the fabric")
                    cloud.succeed(f"ip addr del {forged}/32 dev lo")
                    fact("FAB-4", f"{tag} a rooted upstream end sends source {forged} ({label}) into the tunnel to {public}: {arrived} echo requests left the owner's WireGuard; guard 'fabric source from outside' +{after - before}; the owner ANSWERED {len(answers)} [{answers[:1]}]")
                code, out = isp.execute(f"ping -c 3 -W 2 -I {client} {public} 2>&1")
                fact("FAB-4", f"{tag} CONTROL a real outside source reaches {public} through the tunnel: rc={code} [{last_line(out)}]")

            attack("GAP")
            home.succeed(
                "nft 'insert rule inet routed-fabric-fleet ingress iifname \"" + rt + "\" ip saddr { 198.18.0.0/15, " + owned4 + ", 192.168.1.0/24 } counter drop comment \"probe-transit-source\"'"
            )
            attack("FIX(source set on the owner: never ours)")
            fact("FAB-4", f"FIX drops counted by the probe rule: {drops(home, guard, 'probe-transit-source')}")
        except Exception as error:
            fact("FAB-4", f"PROBE-ERROR {error!r}")

    print("PROBE_FABRIC_B_OK")
  '';
}
