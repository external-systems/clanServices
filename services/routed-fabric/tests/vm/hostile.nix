# hostile-fabric: a hostile actor against the routed fabric. Hermetic:
# four VMs on one test VLAN, no real network.
#
#   outsider  192.168.1.66, on the underlay LAN, holds no key
#   hub, hub2 spines
#   victim    leaf on both spines
#   rogue     leaf on both spines: a real member (valid keys, valid BGP
#             sessions) whose root user turns hostile
#
# Fail closed (DP-F12, DP-H3; round 1205 folded `routed-fabric-fail-closed`
# in): FRR does not run while the victim's guard table is missing, the
# victim then holds no BGP route and no session, a fabric address is
# unreachable with a LAN default route present, FRR keeps waiting with no
# start limit, and a victim that boots without its guard (a gated unit
# deletes it after nftables loaded it, once) is closed, gets the guard back
# from the verifier and starts FRR by itself.
#
# Every attack ends in one `verdict(id, safe, detail)`. The suite runs
# all of them, prints a `HOSTILE SAFE|GAP <id>` line each, and fails at
# the end when any is a gap. A new attack is a new verdict; never
# delete one to make the suite pass.
#
# Every group of verdicts has a positive control: `control(id, worked,
# detail)` shows that the attack is real (it works without the guard,
# with `guard_off`), or that its packets arrive, or that the same
# probe finds what it looks for on a legal target. A SAFE without a
# working control proves nothing, so a control that did not work fails
# the suite as a gap does.
#
# The design and the invariants: specs/routed-fabric.md
# (SPEC.md D73).
{
  lib,
  inputs,
  nodes,
  ...
}: let
  fleet = name: nodes.${name}.clan.networkFacts.fabric.fleet;
  adj = name: remote: (fleet name).adjacencies.${remote};
  members = {
    hub = "192.168.1.1";
    victim = "192.168.1.2";
    rogue = "192.168.1.3";
    hub2 = "192.168.1.4";
  };
  stable = lib.mapAttrs (name: _: {inherit (fleet name) ipv4 ipv6;}) members;
  outsider = "192.168.1.66";
  zone4 = "192.168.50.0/24";
in {
  name = "hostile-fabric";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines =
        lib.mapAttrs (_: _: {}) members
        // {
          outsider = {};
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
              hub = {};
              hub2 = {};
            };
            leaf.machines = {
              victim = {};
              rogue = {};
            };
          };
        };

        # D77 (fabric origin): the victim declares a network behind it,
        # as a router declares a fabric zone (specs/gateway.md G32)
        zones = {
          module.name = "zone-fixture";
          module.input = "self";
          roles.default.machines.victim = {};
        };
      };
    };

    modules.zone-fixture = {
      _class = "clan.service";
      manifest = {
        name = "zone-fixture";
        description = "A network behind a member, carried by the fabric";
        readme = "Publishes fabric_origin for hostile-fabric.";
        exports.out = ["fabric_origin"];
      };
      roles.default = {
        description = "Publish the zone network";
        perInstance = {mkExports, ...}: {
          exports = mkExports {fabric_origin.prefixes = [zone4];};
          # the zone's link is inside the fabric, as the router declares
          # a fabric zone's links
          nixosModule.clan._networkFacts.fabricInside = ["zone0"];
        };
      };
    };
  };

  nodes =
    lib.mapAttrs
    (name: address: {
      lib,
      pkgs,
      ...
    }: {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${address}/24"];
        })
      ];
      environment = {
        systemPackages = [
          pkgs.tcpdump
          pkgs.nmap
          pkgs.netcat-openbsd
          pkgs.iperf3
        ];
        # DP-F4: the reload loop applies its own variants of frr.conf
        etc."frr-reload.py" = {
          source = "${pkgs.frr}/libexec/frr/frr-reload.py";
          mode = "0755";
        };
      };
      # DP-H3, DP-F12: at the boot after the suite sets the flag, the
      # guard is gone before FRR and the verifier start, as after a
      # failed load. Once: the unit removes its flag.
      systemd.services.drop-guard = lib.mkIf (name == "victim") {
        description = "Delete the fabric guard table once at boot (hostile-fabric)";
        wantedBy = ["multi-user.target"];
        after = ["nftables.service"];
        before = ["frr.service" "clan-guard-verifier.service"];
        unitConfig.ConditionPathExists = "/var/lib/drop-guard/at-next-boot";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = [
            "${pkgs.coreutils}/bin/rm /var/lib/drop-guard/at-next-boot"
            "${pkgs.nftables}/bin/nft delete table inet routed-fabric-fleet"
          ];
        };
      };
      virtualisation = {
        cores = 1;
        memorySize = 1536;
      };
    })
    members
    // {
      outsider = {pkgs, ...}: {
        imports = [
          (import ../../../../tests/ifstate-vm.nix {
            ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
            addresses = ["${outsider}/24"];
            withBase = true;
          })
        ];
        networking.firewall.enable = false;
        boot.kernelModules = ["wireguard"];
        environment.systemPackages = [
          pkgs.tcpdump
          pkgs.nmap
          pkgs.netcat-openbsd
          pkgs.wireguard-tools
          pkgs.iputils
        ];
        virtualisation = {
          cores = 2;
          memorySize = 1024;
        };
      };
    };

  testScript = ''
    import base64
    import json
    import re


    fabric = [hub, hub2, victim, rogue]
    underlay = ${builtins.toJSON members}
    stable = ${builtins.toJSON stable}
    hub_victim = "${(adj "hub" "victim").interface}"
    hub_rogue = "${(adj "hub" "rogue").interface}"
    victim_hub = "${(adj "victim" "hub").interface}"
    rogue_hub = "${(adj "rogue" "hub").interface}"
    hub_on_rogue_link4 = "${(adj "hub" "rogue").ipv4}"
    hub_on_rogue_link6 = "${(adj "hub" "rogue").ipv6}"
    rogue_on_hub_link4 = "${(adj "rogue" "hub").ipv4}"
    rogue_on_hub_link6 = "${(adj "rogue" "hub").ipv6}"
    victim_hub2 = "${(adj "victim" "hub2").interface}"
    rogue_hub2 = "${(adj "rogue" "hub2").interface}"
    hub2_victim = "${(adj "hub2" "victim").interface}"
    hub2_rogue = "${(adj "hub2" "rogue").interface}"
    hub_on_victim_link4 = "${(adj "hub" "victim").ipv4}"
    hub2_on_victim_link4 = "${(adj "hub2" "victim").ipv4}"
    hub2_on_rogue_link4 = "${(adj "hub2" "rogue").ipv4}"
    victim_on_hub_link4 = "${(adj "victim" "hub").ipv4}"
    victim_on_hub_link6 = "${(adj "victim" "hub").ipv6}"
    hub_on_victim_link6 = "${(adj "hub" "victim").ipv6}"
    hub_hub2 = "${(adj "hub" "hub2").interface}"
    hub2_hub = "${(adj "hub2" "hub").interface}"
    hub2_on_hub_link4 = "${(adj "hub2" "hub").ipv4}"
    # D77: the preshared-key generator of every link, by member
    psk_generators = ${builtins.toJSON (lib.genAttrs ["hub" "hub2" "victim" "rogue"] (name: lib.sort builtins.lessThan (map (a: a.pskGenerator) (builtins.attrValues (fleet name).adjacencies))))}
    contract = ${builtins.toJSON (lib.genAttrs ["hub" "hub2" "victim" "rogue"] (name: lib.mapAttrs (_: a: {inherit (a) sources destinations allowedIPs;}) (fleet name).adjacencies))}
    outsider_ip = "${outsider}"



    def capture(machine, unit, iface, direction, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -Q {direction} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit):
        """The packets a capture saw, one text line each."""
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump -nr /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def open_ports(target, family=""):
        """Open TCP ports of one address, as the outsider sees them."""
        out = outsider.succeed(f"nmap {family} -n -Pn -sS -p- --min-rate 3000 --max-retries 1 -oG - {target} 2>&1")
        found = []
        for line in out.splitlines():
            if "Ports:" in line:
                found += [p.split("/")[0].strip() for p in line.split("Ports:")[1].split(",") if "/open/" in p]
        return found




    def guard_drops(machine, comment):
        return drops(machine, "inet routed-fabric-fleet", comment)


    GUARDS = ["inet routed-fabric-fleet", "inet clan-forward"]


    def guard_off(machine):
        """For a positive control: the same attack without the guards. The
        fabric's guard table and the shared forward table both refuse a
        packet that is not the fabric's, and the verifier puts a missing
        table back within a second (DP-H3). So the control stops the
        verifier and removes both."""
        machine.succeed("systemctl stop clan-guard-verifier.service")
        for table in GUARDS:
            machine.succeed(f"nft delete table {table}")


    def guard_on(machine):
        machine.succeed("systemctl reload nftables")
        for table in GUARDS:
            machine.succeed(f"nft list table {table} >/dev/null")
        machine.succeed("systemctl start clan-guard-verifier.service")


    def established(machine):
        return int(machine.succeed("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' || true").strip())


    def uptimes(machine):
        """Milliseconds each BGP session of a machine has been up."""
        out = json.loads(machine.succeed("vtysh -c 'show bgp summary json'"))
        result = {}
        for family in out.values():
            for peer, data in family.get("peers", {}).items():
                result[peer] = data.get("peerUptimeEstablishedEpoch", 0) if data.get("state") == "Established" else -1
        return result


    def restarted(before, after):
        """Sessions that are down or came up anew. FRR derives the epoch
        from "now minus uptime", so it moves by a second between reads."""
        return sorted(peer for peer in before if after.get(peer, -1) < 0 or abs(after[peer] - before[peer]) > 5)


    def bfd_up(machine):
        out = json.loads(machine.succeed("vtysh -c 'show bfd peers json'"))
        return sorted((p.get("peer"), p.get("status"), p.get("uptime", 0) > 0) for p in out)


    def widen(machine, link, extra):
        """A hostile root adds prefixes to its own WireGuard ACL."""
        peer, allowed = machine.succeed(f"wg show {link} allowed-ips").strip().split("\t")
        machine.succeed(f"wg set {link} peer {peer} allowed-ips {allowed.replace(' ', ',')},{extra}")


    def link_acl(machine, link):
        """The one peer of a link and its WireGuard ACL, comma-separated."""
        peer, allowed = machine.succeed(f"wg show {link} allowed-ips").strip().split("\t")
        return peer, allowed.replace(" ", ",")


    def first_group(pattern, text):
        """Group 1 of the first match of `pattern` in `text`; the match must exist."""
        found = re.search(pattern, text)
        assert found, f"no match for {pattern!r}"
        return found.group(1)


    def frr_variant(machine, name, conf):
        """Write a variant of frr.conf to /tmp/<name> on the machine."""
        encoded = base64.b64encode(conf.encode()).decode()
        machine.succeed(f"echo {encoded} | base64 -d > /tmp/{name}")


    def frr_apply(machine, path):
        """Apply a frr.conf with frr-reload, as a reload does. After it
        applies any other file, frr-reload writes the running config over
        /etc/frr/frr.conf: the rendered file is put back each time."""
        machine.succeed(
            "cp -P /etc/frr/frr.conf /tmp/frr.conf.rendered"
            f" && {{ /etc/frr-reload.py --reload --stdout --bindir /run/current-system/sw/bin --confdir /etc/frr --rundir /var/run/frr {path} >/dev/null 2>&1; rc=$?; }}"
            " ; rm -f /etc/frr/frr.conf && cp -P /tmp/frr.conf.rendered /etc/frr/frr.conf && exit $rc"
        )


    def bgp_routes(machine, family, neighbor):
        """The prefixes one machine ACCEPTED from one neighbor."""
        out = machine.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} routes json'")
        return sorted(json.loads(out).get("routes", {}).keys())


    try:
        start_all()
        outsider.wait_for_unit("multi-user.target")

        with subtest("the fabric is up before any attack"):
            for machine in fabric:
                machine.wait_for_unit("frr.service", timeout=180)
            for machine, sessions in [(hub, 6), (hub2, 6), (victim, 4), (rogue, 4)]:
                machine.wait_until_succeeds(
                    f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{sessions}$' >/dev/null",
                    timeout=240,
                )
            for source in fabric:
                for target in stable:
                    if target != source.name:
                        source.wait_until_succeeds(f"ping -c 2 -W 2 {stable[target]['ipv4']}", timeout=120)
                        source.wait_until_succeeds(f"ping -6 -c 2 -W 2 {stable[target]['ipv6']}", timeout=120)
            link_local = {
                machine.name: machine.succeed("ip -6 -o addr show dev eth1 scope link | awk '{print $4}' | cut -d/ -f1").strip()
                for machine in fabric
            }
            asn = {
                machine.name: machine.succeed("vtysh -c 'show running-config' | awk '/^router bgp/ {print $3; exit}'").strip()
                for machine in fabric
            }
            link_local_outsider = outsider.succeed("ip -6 -o addr show dev eth1 scope link | awk '{print $4}' | cut -d/ -f1").strip()
            print(f"link-local: {link_local}; outsider {link_local_outsider}; asn: {asn}")

        # ------------------------------------------------------------------
        # The outsider: on the underlay LAN, no key
        # ------------------------------------------------------------------
        with subtest("outsider: a full TCP scan of every member's underlay address, both families"):
            # control: the same scan finds a port the hub opens on purpose
            # a change on purpose: recorded, or the verifier puts the table back (R7)
            hub.succeed("nft insert rule inet nixos-fw input-allow iifname eth1 tcp dport { 4444, 4445 } accept && clan-guard-digest record")
            hub.succeed("systemd-run --unit=listen-4444 $(command -v nc) -4 -lk 4444")
            hub.succeed("systemd-run --unit=listen-4445 $(command -v nc) -6 -lk 4445")
            hub.wait_until_succeeds("ss -tln | grep ':4444 ' >/dev/null && ss -tln | grep ':4445 ' >/dev/null", timeout=20)
            seen4, seen6 = open_ports(underlay["hub"]), open_ports(f"{link_local['hub']}%eth1", "-6")
            control("F01/F02 the scan finds the ports the hub opened on its underlay", "4444" in seen4 and "4445" in seen6, f"IPv4 {seen4}, IPv6 {seen6}")
            hub.succeed("systemctl stop listen-4444 listen-4445")
            hub.succeed("nft delete rule inet nixos-fw input-allow handle $(nft -a list chain inet nixos-fw input-allow | awk '/4445/ {print $NF}') && clan-guard-digest record")
            for name, address in underlay.items():
                found = open_ports(address)
                verdict(f"F01 no TCP port open on the underlay ({name}, IPv4)", not found, f"open: {found}")
                found = open_ports(f"{link_local[name]}%eth1", "-6")
                verdict(f"F02 no TCP port open on the underlay ({name}, IPv6 link-local)", not found, f"open: {found}")

        with subtest("outsider: BGP is not reachable from the underlay, directly or through the spine"):
            # every fabric address by way of the spine's underlay address
            outsider.succeed("ip route add 198.18.0.0/15 via 192.168.1.1")
            outsider.succeed(f"ip -6 route add fd00::/8 via {link_local['hub']} dev eth1")
            capture(hub, "cap-f03", "eth1", "in", f"tcp port 179 and src host {outsider_ip}")
            for name in stable:
                code, _ = outsider.execute(f"nc -z -w 3 {stable[name]['ipv4']} 179")
                verdict(f"F03 BGP (179) of {name}'s fabric address refuses the outsider (IPv4)", code != 0)
                code, _ = outsider.execute(f"nc -z -w 3 {stable[name]['ipv6']} 179")
                verdict(f"F04 BGP (179) of {name}'s fabric address refuses the outsider (IPv6)", code != 0)
            syns = captured(hub, "cap-f03")
            control("F03 the outsider's connects to 179 arrive on the spine's underlay", len(syns) >= len(stable), f"{len(syns)} packets")

        with subtest("outsider: its own address cannot enter the fabric through the spine"):
            capture(hub, "cap-f05", hub_victim, "out", f"host {outsider_ip}")
            code, _ = outsider.execute(f"ping -c 3 -W 1 {stable['victim']['ipv4']}")
            forwarded = captured(hub, "cap-f05")
            verdict("F05 the spine does not forward underlay traffic into a fabric link", not forwarded, f"{len(forwarded)} packets forwarded: {forwarded[:2]}")
            verdict("F06 a member does not answer the outsider on its fabric address through the spine", code != 0)
            code, _ = outsider.execute(f"ping -c 3 -W 1 {stable['hub']['ipv4']}")
            verdict("F07 the spine does not answer the outsider on its fabric address", code != 0)
            capture(hub, "cap-f05c", hub_victim, "out", f"host {outsider_ip}")
            guard_off(hub)
            outsider.execute(f"ping -c 3 -W 1 {stable['victim']['ipv4']}")
            code, _ = outsider.execute(f"ping -c 3 -W 1 {stable['hub']['ipv4']}")
            guard_on(hub)
            forwarded = captured(hub, "cap-f05c")
            control("F05..F07/F28 without the spine's guard tables it forwards the outsider into a fabric link and answers on its fabric address", forwarded and code == 0, f"{len(forwarded)} packets forwarded; ping of the hub's loopback rc={code}")

        with subtest("outsider: a forged fabric source cannot enter the fabric through the spine"):
            for family, flag, key in [("IPv4", "", "ipv4"), ("IPv6", "-6", "ipv6")]:
                forged, target = stable["rogue"][key], stable["victim"][key]
                outsider.succeed(f"ip addr add {forged} dev lo")
                capture(victim, "cap-f08", victim_hub, "in", f"src host {forged} and (icmp or icmp6)")
                capture(rogue, "cap-f09", rogue_hub, "in", f"src host {target} and (icmp or icmp6)")
                outsider.execute(f"ping {flag} -c 3 -W 1 -I {forged} {target}")
                arrived = [l for l in captured(victim, "cap-f08") if "echo request" in l]
                reflected = [l for l in captured(rogue, "cap-f09") if "echo reply" in l]
                verdict(f"F08 a packet with a forged member source does not reach a member ({family})", not arrived, f"{len(arrived)} forged echo requests arrived at victim")
                verdict(f"F09 a member is not made to answer a forged source ({family})", not reflected, f"{len(reflected)} unasked echo replies reached the forged member")
                capture(victim, "cap-f08c", victim_hub, "in", f"src host {forged} and (icmp or icmp6)")
                guard_off(hub)
                outsider.execute(f"ping {flag} -c 3 -W 1 -I {forged} {target}")
                guard_on(hub)
                arrived = [l for l in captured(victim, "cap-f08c") if "echo request" in l]
                control(f"F08/F09 without the spine's guard table the forged source reaches a member ({family})", arrived, f"{len(arrived)} forged echo requests arrived at victim")
                outsider.succeed(f"ip addr del {forged} dev lo")

        with subtest("outsider: WireGuard does not answer an unknown key"):
            port = hub.succeed(f"wg show {hub_rogue} listen-port").strip()
            public = hub.succeed(f"wg show {hub_rogue} public-key").strip()
            capture(hub, "cap-f10", "eth1", "in", f"udp port {port} and src host {outsider_ip}")
            outsider.succeed(
                "umask 077; wg genkey > /tmp/key; ip link add wgx type wireguard; "
                f"wg set wgx private-key /tmp/key peer {public} endpoint 192.168.1.1:{port} allowed-ips 0.0.0.0/0 persistent-keepalive 1; "
                "ip link set wgx up; sleep 8"
            )
            handshake = outsider.succeed("wg show wgx latest-handshakes").split()
            verdict("F10 WireGuard completes no handshake with an unknown key", handshake[1] == "0", f"latest handshake: {handshake[1]}")
            initiations = captured(hub, "cap-f10")
            control("F10 the outsider's handshake initiations arrive at the spine's WireGuard port", initiations, f"{len(initiations)} packets")
            outsider.succeed("ip link del wgx")

        # ------------------------------------------------------------------
        # The rogue member: valid keys and sessions, hostile root
        # ------------------------------------------------------------------
        with subtest("rogue: forged sources on its own link"):
            # control: the same ping with the rogue's own source arrives
            capture(hub, "cap-f11c", hub_rogue, "in", f"src host {stable['rogue']['ipv4']} and icmp")
            rogue.execute(f"ping -c 3 -W 1 -I {stable['rogue']['ipv4']} {stable['hub']['ipv4']}")
            arrived = [l for l in captured(hub, "cap-f11c") if "echo request" in l]
            control("F11 the rogue's echo requests with its own source arrive at the spine", len(arrived) == 3, f"{len(arrived)} of 3")
            cases = [
                ("another member's address", stable["victim"]["ipv4"], ""),
                ("another member's address", stable["victim"]["ipv6"], "-6"),
                ("an address outside the fabric", "203.0.113.9", ""),
            ]
            for label, forged, flag in cases:
                target = stable["hub"]["ipv6" if flag else "ipv4"]
                rogue.succeed(f"ip addr add {forged} dev lo")
                capture(hub, "cap-f11", hub_rogue, "in", f"src host {forged} and (icmp or icmp6)")
                rogue.execute(f"ping {flag} -c 3 -W 1 -I {forged} {target}")
                arrived = [l for l in captured(hub, "cap-f11") if "echo request" in l]
                rogue.succeed(f"ip addr del {forged} dev lo")
                verdict(f"F11 the spine drops {label} as a source on a leaf link ({forged})", not arrived, f"{len(arrived)} forged echo requests accepted by hub")

        with subtest("rogue: BGP hijacks are not accepted"):
            own4, own6 = stable["rogue"]["ipv4"] + "/32", stable["rogue"]["ipv6"] + "/128"
            hijack4 = [stable["victim"]["ipv4"] + "/32", stable["hub"]["ipv4"] + "/32", "0.0.0.0/0", "10.66.0.0/16", "198.18.0.0/15"]
            hijack6 = [stable["victim"]["ipv6"] + "/128", stable["hub"]["ipv6"] + "/128", "::/0", "fd66::/48"]
            assert bgp_routes(hub, "ipv4", rogue_on_hub_link4) == [own4], "precondition: the rogue's own /32 only"
            before4 = victim.succeed("ip -4 route show table all | grep -v ' expires ' | sort")
            before6 = victim.succeed("ip -6 route show table all | grep -v ' expires ' | sort")
            commands = ["conf t", "route-map EVIL permit 10", "exit", f"router bgp {asn['rogue']}", "no bgp network import-check"]
            commands += ["address-family ipv4 unicast", f"neighbor {hub_on_rogue_link4} route-map EVIL out"]
            commands += [f"network {prefix}" for prefix in hijack4] + ["exit-address-family"]
            commands += ["address-family ipv6 unicast", f"neighbor {hub_on_rogue_link6} route-map EVIL out"]
            commands += [f"network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            rogue.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))
            rogue.succeed("vtysh -c 'clear bgp * soft out'")
            # the attack is real: the rogue advertises every hijack
            for family, neighbor, hijacks in [("ipv4", hub_on_rogue_link4, hijack4), ("ipv6", hub_on_rogue_link6, hijack6)]:
                rogue.wait_until_succeeds(
                    f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json' | grep -F '\"{hijacks[0]}\"' >/dev/null",
                    timeout=60,
                )
                sent = json.loads(rogue.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json'"))
                missing = [p for p in hijacks if p not in sent.get("advertisedRoutes", {})]
                control(f"F12..F16 the rogue advertises every hijack ({family})", not missing, f"not advertised: {missing}")
            hub.succeed("sleep 15")
            got4 = bgp_routes(hub, "ipv4", rogue_on_hub_link4)
            got6 = bgp_routes(hub, "ipv6", rogue_on_hub_link6)
            verdict("F12 the spine accepts only the leaf's own /32 from it", got4 == [own4], f"accepted: {got4}")
            verdict("F13 the spine accepts only the leaf's own /128 from it", got6 == [own6], f"accepted: {got6}")
            route = hub.succeed(f"ip route get {stable['victim']['ipv4']}")
            verdict("F14 the spine still routes the victim's address to the victim", hub_victim in route, route.strip())
            after4 = victim.succeed("ip -4 route show table all | grep -v ' expires ' | sort")
            after6 = victim.succeed("ip -6 route show table all | grep -v ' expires ' | sort")
            verdict("F15 the victim's IPv4 routes did not change", before4 == after4, "" if before4 == after4 else f"before:\n{before4}\nafter:\n{after4}")
            verdict("F16 the victim's IPv6 routes did not change", before6 == after6, "" if before6 == after6 else f"before:\n{before6}\nafter:\n{after6}")
            victim.succeed(f"ping -c 2 -W 2 {stable['hub']['ipv4']}")
            hub.succeed(f"ping -c 2 -W 2 {stable['victim']['ipv4']}")
            # the rogue takes its hijacks back: a locally originated /32 of
            # another member replaced its own learned route to that member
            undo = ["conf t", f"router bgp {asn['rogue']}", "address-family ipv4 unicast"]
            undo += [f"no network {prefix}" for prefix in hijack4] + ["exit-address-family", "address-family ipv6 unicast"]
            undo += [f"no network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            rogue.succeed("vtysh " + " ".join(f"-c '{c}'" for c in undo))
            rogue.wait_until_succeeds(f"ping -c 2 -W 2 {stable['victim']['ipv4']}", timeout=60)
            rogue.wait_until_succeeds(f"ping -6 -c 2 -W 2 {stable['victim']['ipv6']}", timeout=60)

        with subtest("rogue: hijacks announced in a loop while the contract changes and FRR reloads are never installed (DP-F4)"):
            conf = hub.succeed("cat /etc/frr/frr.conf")
            hub.succeed("cp /etc/frr/frr.conf /tmp/f31.base")
            rin4 = first_group(rf"neighbor {re.escape(rogue_on_hub_link4)} route-map (\S+) in", conf)
            rin6 = first_group(rf"neighbor {re.escape(rogue_on_hub_link6)} route-map (\S+) in", conf)
            hijack4 = ["0.0.0.0/0", "10.66.0.0/16"]
            hijack6 = ["::/0", "fd66::/48"]
            # the contract changes: the rogue's other list takes a new block
            # and its host list is renumbered (what a join does to it)
            changed = []
            for line in conf.splitlines():
                if line.startswith((f"ip prefix-list {rin4}_r ", f"ipv6 prefix-list {rin6}_r ")):
                    continue
                if line.startswith((f"ip prefix-list {rin4}_h seq ", f"ipv6 prefix-list {rin6}_h seq ")):
                    words = line.split()
                    words[4] = str(int(words[4]) * 7)
                    line = " ".join(words)
                changed.append(line)
            # before `end`: frr-reload ignores what follows it
            at = changed.index("end") if "end" in changed else len(changed)
            changed[at:at] = [f"ip prefix-list {rin4}_r seq 5 permit 198.51.100.0/24", f"ipv6 prefix-list {rin6}_r seq 5 permit 2001:db8:51::/48"]
            frr_variant(hub, "f31.changed", "\n".join(changed) + "\n")
            # the control: the rogue's second route-map entry loses its match line
            loose = [line for line in conf.splitlines() if line.strip() not in (f"match ip address prefix-list {rin4}_r", f"match ipv6 address prefix-list {rin6}_r")]
            frr_variant(hub, "f31.loose", "\n".join(loose) + "\n")
            # every route the hub installs, also for an instant
            hub.succeed("systemd-run --unit=f31-monitor -p StandardOutput=file:/tmp/f31.monitor $(command -v ip) monitor route")
            announce = ["conf t", f"router bgp {asn['rogue']}", "no bgp network import-check", "address-family ipv4 unicast"]
            announce += [f"network {prefix}" for prefix in hijack4] + ["exit-address-family", "address-family ipv6 unicast"]
            announce += [f"network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            rogue.succeed("vtysh " + " ".join(f"-c '{c}'" for c in announce))
            applied = 0
            for _ in range(6):
                for path in ["/tmp/f31.changed", "/tmp/f31.base"]:
                    rogue.succeed(f"vtysh -c 'clear bgp {hub_on_rogue_link4} soft out' -c 'clear bgp {hub_on_rogue_link6} soft out'")
                    frr_apply(hub, path)
                    running = hub.succeed("vtysh -c 'show running-config'")
                    applied += (f"ip prefix-list {rin4}_r seq 5 permit 198.51.100.0/24" in running) == (path == "/tmp/f31.changed")
            hub.succeed("sleep 10")
            sent = json.loads(rogue.succeed(f"vtysh -c 'show bgp ipv4 unicast neighbors {hub_on_rogue_link4} advertised-routes json'")).get("advertisedRoutes", {})
            hub.succeed("systemctl stop f31-monitor")
            monitor = hub.succeed("cat /tmp/f31.monitor").splitlines()
            installs = [line for line in monitor if "proto bgp" in line and not line.startswith("Deleted") and line.split()[0] in ["default", "10.66.0.0/16", "fd66::/48"]]
            control("F31 the rogue announces the hijacks and every reload changed the hub's running contract", all(prefix in sent for prefix in hijack4) and applied == 12, f"advertised: {sorted(sent)}; reloads that applied their file: {applied} of 12")
            verdict("F31 no hijack is installed while the contract changes and FRR reloads twelve times", not installs, f"{len(installs)} installs: {installs[:4]}")
            # control: a route-map entry with no match line permits everything
            frr_apply(hub, "/tmp/f31.loose")
            rogue.succeed(f"vtysh -c 'clear bgp {hub_on_rogue_link4} soft out'")
            loosened = seconds_until(hub, "ip route show 10.66.0.0/16 | grep via", limit=60)
            control("F31 with the rogue's route-map entry stripped of its match line the hub installs the hijack", loosened is not None, f"after {loosened} s")
            frr_apply(hub, "/tmp/f31.base")
            hub.wait_until_fails("ip route show 10.66.0.0/16 | grep via >/dev/null", timeout=60)
            withdraw = ["conf t", f"router bgp {asn['rogue']}", "address-family ipv4 unicast"]
            withdraw += [f"no network {prefix}" for prefix in hijack4] + ["exit-address-family", "address-family ipv6 unicast"]
            withdraw += [f"no network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            rogue.succeed("vtysh " + " ".join(f"-c '{c}'" for c in withdraw))

        with subtest("rogue: the spine is not its router to the underlay"):
            # a hostile root widens its own WireGuard ACL first
            peer, allowed = rogue.succeed(f"wg show {rogue_hub} allowed-ips").strip().split("\t")
            rogue.succeed(f"wg set {rogue_hub} peer {peer} allowed-ips {allowed.replace(' ', ',')},{outsider_ip}/32")
            rogue.succeed(f"ip route add {outsider_ip}/32 via {hub_on_rogue_link4} dev {rogue_hub}")
            capture(outsider, "cap-f17", "eth1", "in", f"src host {stable['rogue']['ipv4']} and icmp")
            rogue.execute(f"ping -c 3 -W 1 -I {stable['rogue']['ipv4']} {outsider_ip}")
            leaked = [l for l in captured(outsider, "cap-f17") if "echo request" in l]
            verdict("F17 the spine does not forward fabric traffic out to the underlay", not leaked, f"{len(leaked)} packets with a fabric source left on the underlay")
            capture(outsider, "cap-f17c", "eth1", "in", f"src host {stable['rogue']['ipv4']} and icmp")
            guard_off(hub)
            rogue.execute(f"ping -c 3 -W 1 -I {stable['rogue']['ipv4']} {outsider_ip}")
            guard_on(hub)
            leaked = [l for l in captured(outsider, "cap-f17c") if "echo request" in l]
            control("F17 without the spine's guard table the rogue's packets leave on the underlay", leaked, f"{len(leaked)} packets")
            rogue.succeed(f"ip route del {outsider_ip}/32")

        # ------------------------------------------------------------------
        # The link contract (D73): one value per adjacency
        # ------------------------------------------------------------------
        with subtest("contract: the two ends of every adjacency mirror, and WireGuard carries exactly the sources"):
            mirrored, acl = [], []
            for name, links in contract.items():
                for remote, own in links.items():
                    other = contract[remote][name]
                    host = lambda cidrs: sorted(c for c in cidrs if not c.startswith("198.19.") and ":1:" not in c)
                    if host(own["sources"]) != host(other["destinations"]):
                        mirrored.append(f"{name}<-{remote}")
                    if sorted(own["allowedIPs"]) != sorted(own["sources"]):
                        acl.append(f"{name}<-{remote}")
            verdict("C01 what one end accepts as a source is what the other end is sent routes for", not mirrored, f"differ: {mirrored}")
            verdict("C02 the WireGuard ACL of every link equals its source contract", not acl, f"differ: {acl}")
            live = sorted(hub.succeed(f"wg show {hub_rogue} allowed-ips").split("\t")[1].split())
            verdict("C03 the running ACL of hub's link to rogue is the rogue's own addresses and its transfer address", live == sorted(contract["hub"]["rogue"]["sources"]), f"live: {live}")
            zero = [f"{n}<-{r}" for n, links in contract.items() for r, own in links.items() if any(c.endswith("/0") for c in own["allowedIPs"])]
            verdict("C04 no fabric link has a 0/0 ACL", not zero, f"{zero}")

        with subtest("rogue: a destination it has no route for is refused on the spine"):
            # the victim's transfer address on the hub-victim link: hub has a
            # connected route for it, the rogue is sent no route for it
            widen(rogue, rogue_hub, f"{victim_on_hub_link4}/32,{victim_on_hub_link6}/128,{underlay['victim']}/32")
            for label, target, flag in [("IPv4", victim_on_hub_link4, ""), ("IPv6", victim_on_hub_link6, "-6")]:
                via = hub_on_rogue_link4 if not flag else hub_on_rogue_link6
                rogue.succeed(f"ip {flag} route add {target} via {via} dev {rogue_hub}")
                before = guard_drops(hub, "rogue: destination outside its contract")
                capture(victim, "cap-f18", victim_hub, "in", f"src host {stable['rogue']['ipv6' if flag else 'ipv4']} and (icmp or icmp6)")
                code, _ = rogue.execute(f"ping {flag} -c 3 -W 1 -I {stable['rogue']['ipv6' if flag else 'ipv4']} {target}")
                arrived = [l for l in captured(victim, "cap-f18") if "echo request" in l]
                after = guard_drops(hub, "rogue: destination outside its contract")
                rogue.succeed(f"ip {flag} route del {target}")
                verdict(f"F18 a leaf does not reach an address it is sent no route for ({label})", code != 0 and not arrived and after >= before + 3, f"ping rc={code}, {len(arrived)} arrived, hub dropped {after - before}")
            # control: without the spine's guard the same packets arrive
            rogue.succeed(f"ip route add {victim_on_hub_link4} via {hub_on_rogue_link4} dev {rogue_hub}")
            capture(victim, "cap-f18c", victim_hub, "in", f"src host {stable['rogue']['ipv4']} and icmp")
            guard_off(hub)
            rogue.execute(f"ping -c 3 -W 1 -I {stable['rogue']['ipv4']} {victim_on_hub_link4}")
            guard_on(hub)
            arrived_c = [l for l in captured(victim, "cap-f18c") if "echo request" in l]
            rogue.succeed(f"ip route del {victim_on_hub_link4}")
            control("F18 without the spine's guard table the echo requests reach the victim's transfer address", len(arrived_c) == 3, f"{len(arrived_c)} of 3")
            # an underlay address of another member, through the spine
            rogue.succeed(f"ip route add {underlay['victim']}/32 via {hub_on_rogue_link4} dev {rogue_hub}")
            capture(victim, "cap-f19", "eth1", "in", f"src host {stable['rogue']['ipv4']} and icmp")
            before = guard_drops(hub, "rogue: destination outside its contract")
            rogue.execute(f"ping -c 3 -W 1 -I {stable['rogue']['ipv4']} {underlay['victim']}")
            leaked = [l for l in captured(victim, "cap-f19") if "echo request" in l]
            after = guard_drops(hub, "rogue: destination outside its contract")
            capture(victim, "cap-f19c", "eth1", "in", f"src host {stable['rogue']['ipv4']} and icmp")
            guard_off(hub)
            rogue.execute(f"ping -c 3 -W 1 -I {stable['rogue']['ipv4']} {underlay['victim']}")
            guard_on(hub)
            leaked_c = [l for l in captured(victim, "cap-f19c") if "echo request" in l]
            control("F19 without the spine's guard table the rogue's packets reach the victim's underlay address", len(leaked_c) == 3, f"{len(leaked_c)} of 3")
            rogue.succeed(f"ip route del {underlay['victim']}/32")
            verdict("F19 the spine is not a leaf's router to another member's underlay address", not leaked and after >= before + 3, f"{len(leaked)} leaked, hub dropped {after - before}")

        with subtest("a leaf gives no transit, also when its root turns hostile (DP-F2)"):
            hub4, hub2_4 = stable["hub"]["ipv4"], stable["hub2"]["ipv4"]
            ping_hub2 = f"ping -c 3 -W 1 -I {hub4} {hub2_4}"
            # the hub is made to send hub2's loopback through the victim
            hub.succeed(f"ip route add {hub2_4}/32 via {victim_on_hub_link4} dev {hub_victim} src {hub4} metric 1")
            capture(victim, "cap-f30a", victim_hub, "in", f"icmp and dst host {hub2_4}")
            code, _ = hub.execute(ping_hub2)
            arrived = [l for l in captured(victim, "cap-f30a") if "echo request" in l]
            verdict("F30a the spine's link contract sends a leaf nothing addressed beyond it", code != 0 and not arrived, f"ping rc={code}; {len(arrived)} echo requests reached the victim")
            # a spine that sends it anyway: the leaf's guard drops it
            peer, allowed = link_acl(hub, hub_victim)
            hub.succeed(f"wg set {hub_victim} peer {peer} allowed-ips {allowed},{hub2_4}/32")
            capture(victim, "cap-f30", victim_hub2, "out", f"icmp and dst host {hub2_4}")
            before = guard_drops(victim, "hub: destination outside its contract")
            code, _ = hub.execute(ping_hub2)
            relayed = [l for l in captured(victim, "cap-f30") if "echo request" in l]
            after = guard_drops(victim, "hub: destination outside its contract")
            verdict("F30 a leaf relays nothing between its fabric links", code != 0 and not relayed and after >= before + 3, f"ping rc={code}; {len(relayed)} relayed toward hub2; victim dropped {after - before}")
            # control: without the leaf's guards and with forwarding on, the same packets leave toward hub2
            forwarding = victim.succeed("sysctl -n net.ipv4.conf.all.forwarding").strip()
            capture(victim, "cap-f30c", victim_hub2, "out", f"icmp and dst host {hub2_4}")
            guard_off(victim)
            victim.succeed("sysctl -w net.ipv4.conf.all.forwarding=1")
            hub.execute(ping_hub2)
            victim.succeed(f"sysctl -w net.ipv4.conf.all.forwarding={forwarding}")
            guard_on(victim)
            relayed = [l for l in captured(victim, "cap-f30c") if "echo request" in l]
            control("F30 without the leaf's guards and with forwarding on, the leaf relays the packets toward hub2", len(relayed) >= 3, f"{len(relayed)} relayed")
            hub.succeed(f"wg set {hub_victim} peer {peer} allowed-ips {allowed}")
            hub.succeed(f"ip route del {hub2_4}/32 via {victim_on_hub_link4} dev {hub_victim} metric 1")
            # the rogue's hostile root relays: forwarding on, its guards off,
            # a route to hub2 over its own link. The next spine refuses it.
            hub.succeed(f"ip route add {hub2_4}/32 via {rogue_on_hub_link4} dev {hub_rogue} src {hub4} metric 1")
            peer, allowed = link_acl(hub, hub_rogue)
            hub.succeed(f"wg set {hub_rogue} peer {peer} allowed-ips {allowed},{hub2_4}/32")
            forwarding = rogue.succeed("sysctl -n net.ipv4.conf.all.forwarding").strip()
            guard_off(rogue)
            rogue.succeed("sysctl -w net.ipv4.conf.all.forwarding=1")
            rogue.succeed(f"ip route add {hub2_4}/32 via {hub2_on_rogue_link4} dev {rogue_hub2} metric 1")
            rx_errors = f"cat /sys/class/net/{hub2_rogue}/statistics/rx_errors"
            capture(rogue, "cap-f30r", rogue_hub2, "out", f"icmp and dst host {hub2_4}")
            capture(hub2, "cap-f30h", hub2_rogue, "in", f"icmp and dst host {hub2_4}")
            before = int(hub2.succeed(rx_errors).strip())
            code, _ = hub.execute(ping_hub2)
            sent = [l for l in captured(rogue, "cap-f30r") if "echo request" in l]
            arrived = [l for l in captured(hub2, "cap-f30h") if "echo request" in l]
            after = int(hub2.succeed(rx_errors).strip())
            control("F30b the hostile leaf relays the packets out to hub2", len(sent) >= 3, f"{len(sent)} relayed")
            verdict("F30b the next spine refuses what a hostile leaf relays: nothing arrives, WireGuard counts it", code != 0 and not arrived and after >= before + 3, f"ping rc={code}; {len(arrived)} arrived at hub2; hub2 rx errors +{after - before}")
            # control: with the link's source contract widened on hub2 it arrives
            peer2, allowed2 = link_acl(hub2, hub2_rogue)
            guard_off(hub2)
            hub2.succeed(f"wg set {hub2_rogue} peer {peer2} allowed-ips {allowed2},{hub4}/32")
            capture(hub2, "cap-f30hc", hub2_rogue, "in", f"icmp and dst host {hub2_4}")
            hub.execute(ping_hub2)
            arrived = [l for l in captured(hub2, "cap-f30hc") if "echo request" in l]
            hub2.succeed(f"wg set {hub2_rogue} peer {peer2} allowed-ips {allowed2}")
            guard_on(hub2)
            control("F30b with hub2's source contract widened and its guard off, the relayed packets arrive", len(arrived) >= 3, f"{len(arrived)} arrived")
            rogue.succeed(f"ip route del {hub2_4}/32 via {hub2_on_rogue_link4} dev {rogue_hub2} metric 1")
            rogue.succeed(f"sysctl -w net.ipv4.conf.all.forwarding={forwarding}")
            guard_on(rogue)
            hub.succeed(f"wg set {hub_rogue} peer {peer} allowed-ips {allowed}")
            hub.succeed(f"ip route del {hub2_4}/32 via {rogue_on_hub_link4} dev {hub_rogue} metric 1")
            hub.wait_until_succeeds(f"ping -c 2 -W 2 {hub2_4}", timeout=60)

        with subtest("outsider: ARP for a fabric address on the underlay"):
            # D75 (H16): arp_ignore = 1, arp_announce = 2 on every member
            answers = {}
            for name in stable:
                code, out = outsider.execute(f"arping -c 3 -w 4 -I eth1 {stable[name]['ipv4']} 2>&1")
                answers[name] = "Unicast reply" in out
            code, own = outsider.execute(f"arping -c 2 -w 3 -I eth1 {underlay['hub']} 2>&1")
            control("F20 a member still answers ARP for its underlay address", "Unicast reply" in own, own.strip().splitlines()[-1:] if own.strip() else code)
            # control: the attack is real; with the kernel default the hub
            # answers ARP for its fabric loopback on the underlay
            hub.succeed("sysctl -w net.ipv4.conf.all.arp_ignore=0 net.ipv4.conf.eth1.arp_ignore=0")
            code, without = outsider.execute(f"arping -c 3 -w 4 -I eth1 {stable['hub']['ipv4']} 2>&1")
            hub.succeed("sysctl -w net.ipv4.conf.all.arp_ignore=1")
            control("F20 with arp_ignore = 0 the hub answers ARP for its fabric loopback on the underlay", "Unicast reply" in without, without.strip().splitlines()[-1:] if without.strip() else code)
            verdict("F20 no member answers ARP for its fabric address on the underlay", not any(answers.values()), f"answered: {answers}")
            keys = ["net.ipv4.conf.{}.accept_redirects", "net.ipv4.conf.{}.send_redirects", "net.ipv4.conf.{}.accept_source_route", "net.ipv6.conf.{}.accept_ra", "net.ipv6.conf.{}.accept_redirects"]
            values = {link: hub.succeed("sysctl -n " + " ".join(key.format(link) for key in keys)).split() for link in [hub_rogue]}
            print(f"FINDING A8 sysctls IfState set on a fabric link of hub: {values}")
            verdict("F20c a fabric link takes no redirect, no source route and no router advertisement", all(v == ["0"] * len(keys) for v in values.values()), f"{values}")

        with subtest("victim: a fabric destination never leaves by the underlay"):
            # what a rogue DHCP server would push: a more specific route
            victim.succeed(f"ip route add {stable['rogue']['ipv4']}/32 via {outsider_ip} metric 1")
            route = victim.succeed(f"ip route get {stable['rogue']['ipv4']}")
            assert "eth1" in route, route
            capture(outsider, "cap-f22", "eth1", "in", f"dst host {stable['rogue']['ipv4']}")
            before = guard_drops(victim, "fabric destination on a link outside the fabric")
            code, out = victim.execute(f"ping -c 3 -W 1 {stable['rogue']['ipv4']} 2>&1")
            leaked = captured(outsider, "cap-f22")
            after = guard_drops(victim, "fabric destination on a link outside the fabric")
            # control: without the member's guard the same ping leaves by the underlay
            capture(outsider, "cap-f22c", "eth1", "in", f"dst host {stable['rogue']['ipv4']}")
            guard_off(victim)
            victim.execute(f"ping -c 3 -W 1 {stable['rogue']['ipv4']} 2>&1")
            guard_on(victim)
            leaked_c = captured(outsider, "cap-f22c")
            control("F22 without the member's guard table the packets for a fabric address arrive on the LAN gateway", len(leaked_c) >= 3, f"{len(leaked_c)} packets")
            victim.succeed(f"ip route del {stable['rogue']['ipv4']}/32 via {outsider_ip} metric 1")
            verdict("F22 a bogus more-specific route does not send fabric traffic to the underlay", not leaked and after >= before + 3, f"{len(leaked)} leaked, victim dropped {after - before}; ping: {out.strip().splitlines()[-1] if out.strip() else code}")

            # its fabric links are gone and the LAN offers a default route
            victim.succeed(f"ip route add default via {outsider_ip}")
            victim.succeed(f"ip -6 route add default via {link_local_outsider} dev eth1")
            victim.succeed(f"ip link set {victim_hub} down; ip link set {victim_hub2} down")
            victim.wait_until_fails(f"ip route show {stable['rogue']['ipv4']} | grep via >/dev/null", timeout=30)
            victim.wait_until_fails(f"ip -6 route show {stable['rogue']['ipv6']} | grep via >/dev/null", timeout=30)
            unreachable = victim.succeed("ip route show type unreachable; ip -6 route show type unreachable").strip().splitlines()
            print("FINDING P2 unreachable routes on victim: " + " | ".join(unreachable))
            # layer 1, the unreachable aggregates (D75): the lookup fails
            capture(outsider, "cap-f21", "eth1", "in", f"dst host {stable['rogue']['ipv4']} or dst host {stable['rogue']['ipv6']}")
            route = victim.succeed(f"ip route get {stable['rogue']['ipv4']} 2>&1 || true").strip()
            code4, out4 = victim.execute(f"ping -c 3 -W 1 {stable['rogue']['ipv4']} 2>&1")
            code6, out6 = victim.execute(f"ping -6 -c 3 -W 1 {stable['rogue']['ipv6']} 2>&1")
            print("FINDING P2 a ping to a withdrawn fabric address with a LAN default route: " + " | ".join((out4.strip().splitlines() + out6.strip().splitlines())[:4]))
            leaked = captured(outsider, "cap-f21")
            refused = lambda out: "unreachable" in out.lower() or "no route" in out.lower()
            verdict("F21 with its fabric links down a member answers a fabric address with 'No route to host'", not leaked and code4 != 0 and code6 != 0 and refused(route) and refused(out4) and refused(out6), f"{len(leaked)} leaked; route: {' '.join(route.split())}; ping: {out4.strip().splitlines()[-1:]} {out6.strip().splitlines()[-1:]}")
            # layer 2, and the control of layer 1: without the aggregates
            # the kernel routes a fabric address to the LAN gateway, and
            # the guard's egress chain drops it
            for line in unreachable:
                family = "-6" if ":" in line.split()[1] else "-4"
                victim.succeed(f"ip {family} route del {line}")
            route = victim.succeed(f"ip route get {stable['rogue']['ipv4']} 2>&1 || true").strip()
            control("F21 without the unreachable aggregates the member routes a fabric address to the LAN default route", f"via {outsider_ip}" in route, " ".join(route.split()))
            capture(outsider, "cap-f21b", "eth1", "in", f"dst host {stable['rogue']['ipv4']}")
            before = guard_drops(victim, "fabric destination on a link outside the fabric")
            code, out = victim.execute(f"ping -c 3 -W 1 {stable['rogue']['ipv4']} 2>&1")
            leaked = captured(outsider, "cap-f21b")
            after = guard_drops(victim, "fabric destination on a link outside the fabric")
            verdict("F21b without the aggregates the guard still keeps fabric traffic off the default route", not leaked and after >= before + 3, f"{len(leaked)} leaked; victim dropped {after - before}; ping: {out.strip().splitlines()[-1] if out.strip() else code}")
            victim.succeed(f"ip route del default via {outsider_ip}")
            victim.succeed(f"ip -6 route del default via {link_local_outsider} dev eth1")
            # a link that went down lost its IPv6 addresses: IfState puts them back
            victim.succeed("systemctl restart ifstate.service")
            victim.wait_until_succeeds(
                "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null",
                timeout=180,
            )
            victim.wait_until_succeeds(f"ping -c 2 -W 2 {stable['rogue']['ipv4']}", timeout=60)

        with subtest("rogue and outsider: BGP and BFD answer the link's peer address only"):
            sessions, bfd = established(hub), bfd_up(hub)
            times = uptimes(hub)
            code_loopback, _ = rogue.execute(f"nc -z -w 2 {stable['hub']['ipv4']} 179")
            code_source, _ = rogue.execute(f"nc -z -w 2 -s {stable['rogue']['ipv4']} {hub_on_rogue_link4} 179")
            code_other, _ = rogue.execute(f"nc -z -w 2 -s {rogue_on_hub_link4} {stable['hub']['ipv6']} 179")
            verdict("F23 BGP refuses a member on the spine's loopback and from a source that is not the link's peer address", code_loopback != 0 and code_source != 0 and code_other != 0, f"loopback rc={code_loopback}, loopback source rc={code_source}, v6 loopback rc={code_other}")
            # control: the forged packets must arrive, or "nothing changed" proves nothing
            capture(hub, "cap-f24", hub_rogue, "in", f"udp and (port 4784 or (port 3784 and (ip[8] == 64 or src host {stable['rogue']['ipv4']})))")
            capture(hub, "cap-f24u", "eth1", "in", f"udp port 3784 and src host {outsider_ip}")
            outsider.execute(f"nping --udp -p 3784 --ttl 255 -c 5 --delay 100ms {underlay['hub']} >/dev/null 2>&1")
            rogue.execute(f"nping --udp -p 3784 --ttl 64 -c 5 --delay 100ms -S {rogue_on_hub_link4} {hub_on_rogue_link4} >/dev/null 2>&1")
            rogue.execute(f"nping --udp -p 4784 --ttl 255 -c 5 --delay 100ms -S {rogue_on_hub_link4} {hub_on_rogue_link4} >/dev/null 2>&1")
            rogue.execute(f"nping --udp -p 3784 --ttl 255 -c 5 --delay 100ms -S {stable['rogue']['ipv4']} {stable['hub']['ipv4']} >/dev/null 2>&1")
            hub.succeed("sleep 3")
            forged_seen = len(captured(hub, "cap-f24")) + len(captured(hub, "cap-f24u"))
            control("F24 the forged BFD packets arrive on the spine", forged_seen >= 15, f"{forged_seen} of 20")
            fw = hub.succeed("nft list chain inet nixos-fw input-allow")
            verdict("F24 forged BFD packets change no session", forged_seen >= 15 and bfd_up(hub) == bfd and established(hub) == sessions and "4784" not in fw, f"{forged_seen} forged packets arrived on hub; bfd before={len(bfd)} after={len(bfd_up(hub))}; 4784 open: {'4784' in fw}")
            verdict("F23b the spine's sessions did not reset", not restarted(times, uptimes(hub)), f"restarted: {restarted(times, uptimes(hub))}")
            # R6 (probe A1, 2026-12-08): a local user who is neither root
            # nor FRR sends no BGP and no BFD on a fabric link. Before,
            # `nobody` reset both of the rogue's sessions with this connect.
            refused_before = guard_drops(rogue, "BGP and BFD on a fabric link are for FRR")
            code_user4, _ = rogue.execute(f"runuser -u nobody -- nc -z -w 2 -s {rogue_on_hub_link4} {hub_on_rogue_link4} 179")
            code_user6, _ = rogue.execute(f"runuser -u nobody -- nc -z -w 2 -s {rogue_on_hub_link6} {hub_on_rogue_link6} 179")
            # 100 bytes: no BFD packet of the real sessions has that length
            capture(hub, "cap-f34", hub_rogue, "in", f"udp and src host {rogue_on_hub_link4} and udp[4:2] = 108")
            for port in [3784, 4784]:
                rogue.execute(f"runuser -u nobody -- sh -c 'head -c 100 /dev/zero | nc -u -w 1 -s {rogue_on_hub_link4} {hub_on_rogue_link4} {port}'")
            user_bfd = len(captured(hub, "cap-f34"))
            refused = guard_drops(rogue, "BGP and BFD on a fabric link are for FRR") - refused_before
            hub.succeed("sleep 3")
            moved_by_user = restarted(times, uptimes(hub))
            verdict("F34 a local user who is not root or FRR cannot connect to the peer's BGP on a fabric link, and no session restarts", code_user4 != 0 and code_user6 != 0 and not moved_by_user, f"rc IPv4={code_user4}, IPv6={code_user6}; restarted: {moved_by_user}")
            verdict("F34 a local user who is not root or FRR sends no BFD packet on a fabric link", user_bfd == 0, f"{user_bfd} arrived on the spine")
            fact("F34 the member counted what it refused", refused >= 4, f"{refused} refused")
            # control: root's same datagram leaves and arrives
            capture(hub, "cap-f34r", hub_rogue, "in", f"udp and src host {rogue_on_hub_link4} and udp[4:2] = 108")
            rogue.execute(f"sh -c 'head -c 100 /dev/zero | nc -u -w 1 -s {rogue_on_hub_link4} {hub_on_rogue_link4} 3784'")
            root_bfd = len(captured(hub, "cap-f34r"))
            control("F34 root's same datagram to the BFD port arrives on the spine", root_bfd >= 1, f"{root_bfd} arrived")
            # a control, last: the one legal path is the peer's own address
            # on its own link. With graceful restart FRR reads a second
            # TCP connection from an established peer as "the peer
            # restarted": a member can reset its own session, nobody else's.
            code_legal, _ = rogue.execute(f"nc -z -w 2 -s {rogue_on_hub_link4} {hub_on_rogue_link4} 179")
            hub.succeed("sleep 3")
            after_legal = uptimes(hub)
            moved = restarted(times, after_legal)
            print(f"FINDING I9 a TCP connect to 179 from the peer's own address on its own link: rc={code_legal}; sessions that restarted: {moved} (the rogue's own IPv4 session is {rogue_on_hub_link4})")
            control("F23 the same connect from the peer's own address on its own link succeeds", code_legal == 0, f"rc={code_legal}")
            control("F34 as root the same connect succeeds and restarts the rogue's own session (F23d)", code_legal == 0 and rogue_on_hub_link4 in moved, f"rc={code_legal}; restarted: {moved}")
            verdict("F23d a member can disturb no BGP session but its own", set(moved) <= {rogue_on_hub_link4}, f"restarted: {moved}")
            hub.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null", timeout=120)
            kinds = json.loads(hub.succeed("vtysh -c 'show bfd peers json'"))
            single = [p.get("peer") for p in kinds if not p.get("multihop") and p.get("status") == "up" and p.get("interface")]
            verdict("F24b every BFD session of the spine is single hop, bound to its link, and up", len(single) == 6 and len(kinds) == 6, f"{len(single)} of {len(kinds)}")

        with subtest("outsider: a forged member source to a member's underlay address is not answered into the fabric"):
            # control: with its own source the outsider is answered
            outsider.succeed(f"ping -c 2 -W 2 {underlay['hub']}")
            forged = stable["victim"]["ipv4"]
            outsider.succeed(f"ip addr add {forged} dev lo")
            # the reply would leave the hub by its link to the victim (the
            # victim's WireGuard then drops it: the hub's underlay address is
            # no source of that link), so the hub's side is what is watched
            capture(hub, "cap-f25", hub_victim, "out", f"icmp and dst host {forged}")
            before = guard_drops(hub, "fabric source from outside the fabric")
            outsider.execute(f"ping -c 3 -W 1 -I {forged} {underlay['hub']}")
            reflected = [l for l in captured(hub, "cap-f25") if "echo reply" in l]
            after = guard_drops(hub, "fabric source from outside the fabric")
            capture(hub, "cap-f25c", hub_victim, "out", f"icmp and dst host {forged}")
            guard_off(hub)
            outsider.execute(f"ping -c 3 -W 1 -I {forged} {underlay['hub']}")
            guard_on(hub)
            reflected_c = [l for l in captured(hub, "cap-f25c") if "echo reply" in l]
            control("F25 without the hub's guard table it sends echo replies into the victim's link", reflected_c, f"{len(reflected_c)} echo replies")
            outsider.succeed(f"ip addr del {forged} dev lo")
            verdict("F25 a member does not answer a forged fabric source that arrives on its underlay", not reflected and after >= before + 3, f"{len(reflected)} replies reflected, hub dropped {after - before}")

        with subtest("stability: reloading the guard resets no session"):
            before = uptimes(hub)
            hub.succeed("systemctl reload nftables")
            hub.succeed("sleep 5")
            after = uptimes(hub)
            verdict("F27 reloading nftables keeps every BGP session", not restarted(before, after) and established(hub) == 6, f"restarted: {restarted(before, after)}; {len(after)} sessions")
            hub.succeed("systemctl restart nftables")
            hub.succeed("sleep 5")
            again = uptimes(hub)
            print(f"FINDING I15 a restart (not reload) of nftables.service keeps the sessions: {not restarted(before, again)}; frr active: {hub.succeed('systemctl is-active frr').strip()}; guard present: {hub.execute('nft list table inet routed-fabric-fleet >/dev/null')[0] == 0}")

        with subtest("stability: the two directions of a flow through different spines"):
            for machine in [victim, rogue]:
                machine.succeed("nft insert rule inet nixos-fw input-allow tcp dport 5201 accept && clan-guard-digest record")
            victim.succeed(
                f"ip route add {stable['rogue']['ipv4']}/32 metric 5 src {stable['victim']['ipv4']} "
                f"nexthop via {hub_on_victim_link4} dev {victim_hub} weight 255 nexthop via {hub2_on_victim_link4} dev {victim_hub2} weight 1"
            )
            rogue.succeed(
                f"ip route add {stable['victim']['ipv4']}/32 metric 5 src {stable['rogue']['ipv4']} "
                f"nexthop via {hub_on_rogue_link4} dev {rogue_hub} weight 1 nexthop via {hub2_on_rogue_link4} dev {rogue_hub2} weight 255"
            )
            rogue.succeed("systemd-run --unit=iperf-s01 $(command -v iperf3) -s -1")
            rogue.wait_until_succeeds("ss -tln | grep ':5201 ' >/dev/null", timeout=20)
            capture(hub, "cap-s01-hub-fwd", hub_victim, "in", "tcp port 5201")
            capture(hub, "cap-s01-hub-rev", hub_victim, "out", "tcp port 5201")
            capture(hub2, "cap-s01-hub2-fwd", hub2_victim, "in", "tcp port 5201")
            capture(hub2, "cap-s01-hub2-rev", hub2_victim, "out", "tcp port 5201")
            code, out = victim.execute(f"iperf3 -c {stable['rogue']['ipv4']} -t 5 2>&1")
            counts = {
                "hub victim->rogue": len(captured(hub, "cap-s01-hub-fwd")),
                "hub rogue->victim": len(captured(hub, "cap-s01-hub-rev")),
                "hub2 victim->rogue": len(captured(hub2, "cap-s01-hub2-fwd")),
                "hub2 rogue->victim": len(captured(hub2, "cap-s01-hub2-rev")),
            }
            asymmetric = counts["hub victim->rogue"] > 0 and counts["hub rogue->victim"] == 0 and counts["hub2 rogue->victim"] > 0 and counts["hub2 victim->rogue"] == 0
            print(f"FINDING S01 packets per spine and direction: {counts}; asymmetric: {asymmetric}")
            control("S01 the two directions of the stream use different spines", asymmetric, f"{counts}")
            victim.succeed(f"ip route del {stable['rogue']['ipv4']}/32 metric 5")
            rogue.succeed(f"ip route del {stable['victim']['ipv4']}/32 metric 5")
            verdict("S01 a TCP stream whose directions use different spines completes", code == 0 and asymmetric, f"iperf rc={code}; {counts}; {out.strip().splitlines()[-3:] if code else None}")

        with subtest("stability: a path-MTU error from the spine arrives inside the contract"):
            for spine, link in [(hub, hub_rogue), (hub2, hub2_rogue)]:
                spine.succeed(f"ip link set {link} mtu 1300")
            victim.succeed("ip route flush cache; ip -6 route flush cache")
            capture(victim, "cap-s03", "any", "in", "(icmp and icmp[0] == 3) or (icmp6 and ip6[40] == 2)")
            code4, out4 = victim.execute(f"ping -M do -c 2 -W 2 -s 1340 {stable['rogue']['ipv4']} 2>&1")
            code6, out6 = victim.execute(f"ping -6 -M do -c 2 -W 2 -s 1320 {stable['rogue']['ipv6']} 2>&1")
            errors = captured(victim, "cap-s03")
            print(f"FINDING A7 path-MTU errors seen on victim: {errors[:4]}")
            control("S03 the packets are too big for the spine's link to the rogue", code4 != 0 and code6 != 0, f"ping rc IPv4={code4} IPv6={code6}")
            for spine, link in [(hub, hub_rogue), (hub2, hub2_rogue)]:
                spine.succeed(f"ip link set {link} mtu 1420")
            verdict("S03 'fragmentation needed' from the spine reaches the sender (IPv4)", "mtu" in out4.lower() and any("unreachable" in e or "need to frag" in e for e in errors), out4.strip().splitlines()[1] if len(out4.strip().splitlines()) > 1 else out4)
            verdict("S03 'packet too big' from the spine reaches the sender (IPv6)", "mtu" in out6.lower() or "too big" in out6.lower(), out6.strip().splitlines()[1] if len(out6.strip().splitlines()) > 1 else out6)
            victim.succeed("ip route flush cache; ip -6 route flush cache")

        with subtest("fail closed: FRR does not start without the guard table"):
            boot = {
                m.name: m.succeed("systemctl show -p ActiveEnterTimestampMonotonic --value nftables.service").strip()
                + " " + m.succeed("systemctl show -p ExecMainStartTimestampMonotonic --value frr.service").strip()
                for m in fabric
            }
            print(f"FINDING A4 boot order, monotonic microseconds: nftables active, frr started: {boot}")
            victim.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null", timeout=120)
            state = victim.execute("systemctl is-active frr")[1].strip()
            control("F26 FRR runs with its four sessions before the guard table is deleted", state == "active", f"frr is {state}")
            routes_before = int(victim.succeed("ip route show proto bgp | wc -l").strip())
            # the verifier would put the table back: this is FRR's own
            # check, the layer under it
            victim.succeed("systemctl stop clan-guard-verifier.service")
            victim.succeed("nft delete table inet routed-fabric-fleet")
            victim.succeed("systemctl restart --no-block frr")
            victim.succeed("sleep 15")
            state = victim.execute("systemctl is-active frr")[1].strip()
            daemons = victim.succeed("pgrep -c -x 'bgpd|zebra|bfdd' || true").strip()
            routes_after = int(victim.succeed("ip route show proto bgp | wc -l").strip())
            print(f"FINDING I14 frr 15 s after a restart without the guard table: {state}, {daemons} routing daemons; kernel BGP routes before {routes_before}, after {routes_after} (zebra -r keeps them)")
            hub.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null", timeout=120)
            verdict("F26 FRR does not run while the guard table is missing", state != "active" and daemons == "0", f"frr is {state}, {daemons} daemons")
            # what a member that boots without its guard holds: zebra keeps
            # the kernel's routes when it stops (-r); a boot never learned any
            victim.succeed("for f in -4 -6; do ip $f -o route show proto bgp | awk '{print $1}' | while read -r dst; do ip $f route del \"$dst\" proto bgp || true; done; done")
            victim.succeed("sleep 3")
            routes = victim.succeed("ip route show proto bgp | wc -l; ip -6 route show proto bgp | wc -l").split()
            links = victim.succeed("wg show interfaces").split()
            sessions = established(hub)
            verdict("F26c without its guard the member holds no BGP route and the spine no session with it", len(links) == 2 and routes == ["0", "0"] and sessions == 4, f"WireGuard links up {len(links)}; kernel BGP routes v4/v6 {routes}; hub sessions {sessions} of 6")
            # the unreachable aggregates alone (the guard's egress chain is
            # gone too) keep a fabric address off a LAN default route
            victim.succeed(f"ip route add default via {outsider_ip}")
            victim.succeed(f"ip -6 route add default via {link_local_outsider} dev eth1")
            capture(outsider, "cap-f21c", "eth1", "in", f"dst host {stable['rogue']['ipv4']} or dst host {stable['rogue']['ipv6']}")
            route = victim.succeed(f"ip route get {stable['rogue']['ipv4']} 2>&1 || true").strip()
            code4, out4 = victim.execute(f"ping -c 3 -W 1 {stable['rogue']['ipv4']} 2>&1")
            code6, out6 = victim.execute(f"ping -6 -c 3 -W 1 {stable['rogue']['ipv6']} 2>&1")
            leaked = captured(outsider, "cap-f21c")
            victim.succeed(f"ip route del default via {outsider_ip}")
            victim.succeed(f"ip -6 route del default via {link_local_outsider} dev eth1")
            refused = lambda out: "unreachable" in out.lower() or "no route" in out.lower()
            verdict("F21c with FRR down and its guard table gone, a member with a LAN default route answers a fabric address with 'No route to host'", not leaked and code4 != 0 and code6 != 0 and refused(route) and refused(out4) and refused(out6), f"{len(leaked)} leaked; route: {' '.join(route.split())}; ping: {out4.strip().splitlines()[-1:]} {out6.strip().splitlines()[-1:]}")
            # FRR keeps waiting: past its 80 s pre-start wait the unit
            # retries, and there is no start limit to end that
            victim.succeed("sleep 100")
            state = victim.execute("systemctl is-active frr")[1].strip()
            result = victim.succeed("systemctl show -p Result --value frr").strip()
            limit = victim.succeed("systemctl show -p StartLimitIntervalUSec --value frr").strip()
            fact("F26d FRR keeps waiting for its guard: no start limit ends it", result != "start-limit-hit" and limit == "0" and state in ("activating", "failed", "inactive"), f"frr is {state}, Result={result}, StartLimitIntervalUSec={limit}")
            # the verifier puts the guard back: FRR starts by itself,
            # nobody reloads nftables by hand or resets a start limit
            victim.succeed("systemctl start clan-guard-verifier.service")
            victim.wait_until_succeeds("nft list table inet routed-fabric-fleet >/dev/null", timeout=30)
            recovered = seconds_until(victim, "systemctl is-active frr | grep '^active$'", limit=120)
            victim.wait_until_succeeds(
                "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null",
                timeout=180,
            )
            victim.wait_until_succeeds(f"ping -c 2 -W 2 {stable['rogue']['ipv4']}", timeout=60)
            verdict("F26b with the guard back FRR starts by itself and the fabric recovers", recovered is not None, f"active {recovered} s after the guard loaded")

        with subtest("fail closed at boot: a member that boots without its guard is closed, gets it back and starts FRR by itself (DP-H3)"):
            victim.succeed("mkdir -p /var/lib/drop-guard && touch /var/lib/drop-guard/at-next-boot")
            victim.shutdown()
            victim.start()
            victim.wait_for_unit("drop-guard.service", timeout=180)
            dropped = victim.succeed("systemctl show -p Result --value drop-guard.service").strip()
            back = seconds_until(victim, "nft list table inet routed-fabric-fleet >/dev/null 2>&1", limit=60)
            locked = seconds_until(victim, "journalctl -b -u clan-guard-verifier --no-pager | grep 'lockdown loaded' >/dev/null", limit=30)
            victim.wait_until_succeeds("! nft list table inet clan-lockdown 2>/dev/null", timeout=30)
            victim.wait_for_unit("frr.service", timeout=180)
            hub.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null", timeout=240)
            victim.wait_until_succeeds(f"ping -c 2 -W 2 {stable['rogue']['ipv4']}", timeout=60)
            fact("F29b a member that boots without its guard locks down, gets the guard back from the verifier and starts FRR by itself", dropped == "success" and back is not None and locked is not None, f"the guard was deleted at boot: {dropped}; back {back} s after the test looked; lockdown seen after {locked} s")

        with subtest("DP-H3: a spine whose guard tables are deleted lets nothing in and puts them back"):
            hub.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null", timeout=180)
            capture(hub, "cap-f28", hub_victim, "out", f"icmp and src host {outsider_ip}")
            # the verifier runs: this is the attack of F05, 30 packets in
            # 6 s, against a spine whose two guard tables are deleted
            # under it. The promise is the time: closed in under two
            # seconds (10 packets), not "nothing ever passes".
            outsider.succeed(f"ping -c 30 -i 0.2 -W 1 {stable['victim']['ipv4']} >/dev/null 2>&1 &")
            hub.succeed("sleep 0.5")
            for table in GUARDS:
                hub.succeed(f"nft delete table {table}")
            back = seconds_until(hub, " && ".join(f"nft list table {table} >/dev/null" for table in GUARDS) + " && ! nft list table inet clan-lockdown 2>/dev/null", limit=30)
            outsider.succeed("sleep 7")
            forwarded = captured(hub, "cap-f28")
            verdict("F28 with its guard tables deleted the spine forwards the outsider into a fabric link for under two seconds", len(forwarded) < 10, f"{len(forwarded)} of 30 packets forwarded")
            fact("F29 the deleted guard tables are back and the lockdown is lifted", back is not None, f"after {back} s")
            hub.succeed("journalctl -b -u clan-guard-verifier --no-pager | grep 'lockdown loaded' >/dev/null")
            # the lockdown cuts the spine's own sessions for about a second
            # (it closes the machine); they return by themselves
            hub.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null", timeout=180)
            victim.wait_until_succeeds(f"ping -c 2 -W 2 {stable['rogue']['ipv4']}", timeout=60)
            fact("F29 the fabric works again after the lockdown", True)

        # D77 (specs/routed-fabric.md, probes P3, P3b): every link has its own key
        # pair per end and its own preshared key, held by its two ends
        # only. The behaviour that buys: one link's keys change and the
        # member's other links stay up (I16).
        # D77 (fabric origin): a network a member declares (a router's
        # fabric zone) crosses the fabric with its hosts' own addresses,
        # so a far node sees the host itself (Cilium: `world`, SPEC.md
        # H21), and nobody but that member may originate it or send from it.
        with subtest("zone: a member's declared network keeps its own source across the fabric, and nobody else may originate it"):
            zone4, host4, gw4, forged = "${zone4}", "192.168.50.2", "192.168.50.1", "192.168.50.9"
            victim.succeed("ip netns add zh && ip link add zone0 type veth peer name zh0 && ip link set zh0 netns zh")
            victim.succeed(f"ip addr add {gw4}/24 dev zone0 && ip link set zone0 up && sysctl -w net.ipv4.ip_forward=1")
            victim.succeed(f"ip netns exec zh ip addr add {host4}/24 dev zh0 && ip netns exec zh ip link set zh0 up && ip netns exec zh ip link set lo up && ip netns exec zh ip route add default via {gw4}")
            accepted = seconds_until(hub, f"vtysh -c 'show bgp ipv4 unicast neighbors {victim_on_hub_link4} routes json' | grep -F '\"{zone4}\"'", limit=90)
            control("Z2 the spine accepts the zone network from the member that declares it", accepted is not None, f"after {accepted} s: {bgp_routes(hub, 'ipv4', victim_on_hub_link4)}")
            capture(hub2, "cap-z1", "any", "in", f"src host {host4} and icmp")
            code, _ = victim.execute(f"ip netns exec zh ping -c 3 -W 2 {stable['hub2']['ipv4']}")
            seen = [line for line in captured(hub2, "cap-z1") if "echo request" in line]
            verdict("Z1 a host of a member's declared network crosses the fabric with its own address", code == 0 and len(seen) >= 3, f"ping rc={code}; hub2 saw {len(seen)} echo requests from {host4}")
            # the rogue originates the victim's network (its out route-map
            # still permits everything) and sends from inside it
            commands = ["conf t", f"router bgp {asn['rogue']}", "no bgp network import-check", "address-family ipv4 unicast", f"network {zone4}", "exit-address-family"]
            rogue.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))
            rogue.succeed("vtysh -c 'clear bgp * soft out'")
            advertised = seconds_until(rogue, f"vtysh -c 'show bgp ipv4 unicast neighbors {hub_on_rogue_link4} advertised-routes json' | grep -F '\"{zone4}\"'", limit=60)
            control("Z2 the rogue advertises the victim's network", advertised is not None, f"after {advertised} s")
            hub.succeed("sleep 10")
            got = bgp_routes(hub, "ipv4", rogue_on_hub_link4)
            path = hub.succeed(f"ip route get {host4}")
            verdict("Z2 the spine refuses a declared network from any member but its own", zone4 not in got and hub_victim in path, f"accepted from the rogue: {got}; {path.strip()}")
            rogue.succeed(f"ip addr add {forged}/32 dev lo")
            capture(hub, "cap-z3", hub_rogue, "in", f"src host {forged} and icmp")
            rogue.execute(f"ping -c 3 -W 1 -I {forged} {stable['hub']['ipv4']}")
            arrived = [line for line in captured(hub, "cap-z3") if "echo request" in line]
            rogue.succeed(f"ip addr del {forged}/32 dev lo")
            verdict("Z3 another member cannot send from a declared network", not arrived, f"{len(arrived)} echo requests from {forged} accepted by hub")
            undo = ["conf t", f"router bgp {asn['rogue']}", "address-family ipv4 unicast", f"no network {zone4}", "exit-address-family"]
            rogue.succeed("vtysh " + " ".join(f"-c '{c}'" for c in undo))
            victim.succeed("ip netns del zh; ip link del zone0 2>/dev/null || true")

        with subtest("keys: a key pair per adjacency end, a preshared key per adjacency, one link rotates alone"):
            def table(machine, command, width):
                rows = [line.split("\t") for line in machine.succeed(command).strip().splitlines()]
                return {row[0]: row[1:width] for row in rows}
            public = {m.name: {k: v[0] for k, v in table(m, "wg show all public-key", 2).items()} for m in fabric}
            peer = {m.name: {k: v[0] for k, v in table(m, "wg show all peers", 2).items()} for m in fabric}
            psk = {m.name: {k: v[1] for k, v in table(m, "wg show all preshared-keys", 3).items()} for m in fabric}
            pairs = [("hub", hub_victim, "victim", victim_hub), ("hub", hub_rogue, "rogue", rogue_hub), ("hub2", hub2_victim, "victim", victim_hub2), ("hub2", hub2_rogue, "rogue", rogue_hub2), ("hub", hub_hub2, "hub2", hub2_hub)]
            expected_links = {"hub": 3, "hub2": 3, "victim": 2, "rogue": 2}
            read = {name: (len(public[name]), len(psk[name])) for name in expected_links}
            control("P3 every link's keys are read on both ends", all(read[name] == (count, count) for name, count in expected_links.items()), f"(public keys, preshared keys) per member: {read}")
            same = all(psk[a][la] == psk[b][lb] and psk[a][la] != "(none)" for a, la, b, lb in pairs)
            distinct = len({psk[a][la] for a, la, _, _ in pairs}) == len(pairs)
            verdict("P3 every adjacency has its own preshared key, the same on both ends", same and distinct, f"same={same} distinct={distinct}")
            own_pairs = all(len(set(keys.values())) == len(keys) for keys in public.values())
            mirrored = all(peer[a][la] == public[b][lb] and peer[b][lb] == public[a][la] for a, la, b, lb in pairs)
            verdict("P3c every adjacency end has its own key pair, and the other end knows exactly it", own_pairs and mirrored, f"distinct per member: {own_pairs}; mirrored: {mirrored}")
            held = {}
            for machine in fabric:
                found = machine.succeed("find /run/secrets/ /run/secrets.d /var/lib/sops-nix -name psk 2>/dev/null | xargs -r -n1 dirname | xargs -r -n1 basename | sort -u || true").split()
                held[machine.name] = sorted(name for name in found if name.endswith("-psk"))
            control("P3b the search finds each member's own preshared keys", all(set(psk_generators[name]) <= set(held[name]) for name in held), f"{held}")
            verdict("P3b a member holds the preshared keys of its own adjacencies only", held == psk_generators, f"held {held}, own {psk_generators}")
            # I16: the victim changes the key of its link to hub only
            victim.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null", timeout=120)
            sessions_before = uptimes(victim)
            victim.succeed(f"wg show {victim_hub} private-key > /tmp/p3d.orig && wg genkey > /tmp/p3d.new && wg set {victim_hub} private-key /tmp/p3d.new")
            dark = seconds_until(victim, "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^2$'", limit=60)
            control("P3d the rotated link goes dark: its two sessions drop", dark is not None, f"after {dark} s")
            reach = {f"{target} {family}": victim.execute(f"ping {family} -c 2 -W 2 {stable[target]['ipv4' if family == '-4' else 'ipv6']}")[0] == 0 for target in ["hub", "rogue"] for family in ["-4", "-6"]}
            sessions_after = uptimes(victim)
            others = sorted(set(restarted(sessions_before, sessions_after)) - {hub_on_victim_link4, hub_on_victim_link6})
            victim.succeed(f"wg set {victim_hub} private-key /tmp/p3d.orig")
            victim.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null", timeout=180)
            verdict("P3d one link's keys change and the member stays on the fabric by its other link, whose sessions do not restart", all(reach.values()) and not others, f"reachable: {reach}; other sessions restarted: {others}")

        with subtest("a flooding neighbour is torn down at its limit alone, and honest traffic keeps flowing (DP-F5)"):
            hub.wait_until_succeeds("vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null", timeout=180)
            running = hub.succeed("vtysh -c 'show running-config'")
            limit = int(first_group(rf"neighbor {re.escape(hub2_on_hub_link4)} maximum-prefix (\d+)", running))
            taken = {stable[name]["ipv4"] for name in stable}
            flood = [f"198.18.100.{i}/32" for i in range(1, 255) if f"198.18.100.{i}" not in taken][: limit + 16]
            assert len(flood) == limit + 16, f"the session limit {limit} needs a larger flood range"

            def originate(prefixes, undo=False):
                commands = ["conf t", f"router bgp {asn['hub2']}", "no bgp network import-check", "address-family ipv4 unicast"]
                verb = "no network" if undo else "network"
                commands += [f"{verb} {prefix}" for prefix in prefixes] + ["exit-address-family"]
                hub2.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))

            def flood_routes():
                return int(hub.succeed("ip -o route show proto bgp | grep -c '^198\\.18\\.100\\.' || true").strip())

            # control: the flood's prefixes pass the hub's import contract
            originate(flood[:8])
            taken_in = seconds_until(hub, "test $(ip -o route show proto bgp | grep -c '^198\\.18\\.100\\.') -eq 8", limit=60)
            control("F32 a few of the flood's prefixes are accepted and installed by the hub: the flood is inside the contract", taken_in is not None, f"8 installed after {taken_in} s")
            # every receiver of the flood: the hub and the two leaves
            receivers = [(hub, hub2_on_hub_link4), (victim, hub2_on_victim_link4), (rogue, hub2_on_rogue_link4)]
            times = {machine.name: uptimes(machine) for machine, _ in receivers}
            victim.succeed(f"ping -i 0.1 -c 150 -W 1 {stable['rogue']['ipv4']} > /tmp/f32.ping 2>&1 &")
            originate(flood[8:])
            down = seconds_until(hub, f"vtysh -c 'show bgp neighbors {hub2_on_hub_link4}' | grep 'Reached received prefix count' >/dev/null", limit=60)
            hub.succeed("sleep 5")
            left = flood_routes()
            exceeded = hub.succeed("journalctl -b -u frr --no-pager | grep -c MAXPFXEXCEED || true").strip()
            moved = {machine.name: restarted(times[machine.name], uptimes(machine)) for machine, _ in receivers}
            alone = all(set(moved[machine.name]) <= {flooder} for machine, flooder in receivers) and moved["hub"] == [hub2_on_hub_link4]
            victim.succeed("sleep 12")
            summary = victim.succeed("grep 'packets transmitted' /tmp/f32.ping").strip()
            received = int(summary.split(" received")[0].split()[-1])
            verdict("F32 a neighbour that sends more than its session's limit is torn down, and its flood leaves no route", down is not None and left == 0, f"torn down after {down} s (limit {limit}, {len(flood)} sent, {exceeded} MAXPFXEXCEED lines); flood routes left on hub {left}")
            verdict("F32b each receiver tears down the flooding session only", alone, f"restarted per receiver: {moved}")
            fact("F32c honest traffic between two leaves keeps flowing during the flood", received >= 149, summary)
            originate(flood, undo=True)
            for machine, flooder in receivers:
                machine.succeed(f"vtysh -c 'clear bgp {flooder}'")
            for machine, sessions in [(hub, 6), (victim, 4), (rogue, 4)]:
                machine.wait_until_succeeds(f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{sessions}$' >/dev/null", timeout=180)
            hub.wait_until_succeeds(f"ping -c 2 -W 2 {stable['hub2']['ipv4']}", timeout=60)

        with subtest("stability: a spine dies during a TCP stream"):
            rogue.succeed("systemd-run --unit=iperf-s02 $(command -v iperf3) -s -1")
            rogue.wait_until_succeeds("ss -tln | grep ':5201 ' >/dev/null", timeout=20)
            victim.succeed(f"systemd-run --unit=iperf-s02c --property=StandardOutput=file:/tmp/s02.json $(command -v iperf3) -c {stable['rogue']['ipv4']} -t 20 -P 4 -i 0.5 -J")
            # ECMP hashes per flow (L4): the four streams may take both
            # spines, and the spine that dies must carry at least one of
            # them, or the verdict proves nothing
            path = victim.succeed(f"ip route get {stable['rogue']['ipv4']} from {stable['victim']['ipv4']}")
            dying = hub if victim_hub in path else hub2
            capture(dying, "cap-s02", "any", "in", "tcp port 5201")
            victim.succeed("sleep 5")
            on_hub = len(captured(dying, "cap-s02"))
            control("S02 the spine that dies carries the stream", on_hub > 0, f"the stream leaves the victim through {dying.name}; {on_hub} of its packets were seen there before it dies")
            dead_link = victim_hub if dying is hub else victim_hub2
            dying.crash()
            # the bound (owner, 2026-12-08, R22): BFD 3 x 300 ms plus
            # convergence, 2 s. The path moves off the dead spine's link...
            moved_after = seconds_until(victim, f"ip route get {stable['rogue']['ipv4']} from {stable['victim']['ipv4']} | grep -v {dead_link} | grep dev >/dev/null", limit=30, interval=0.1)
            victim.wait_until_fails("systemctl is-active iperf-s02c >/dev/null", timeout=90)
            result = json.loads(victim.succeed("cat /tmp/s02.json"))
            # ...and no stream stalls longer: per stream, half seconds with
            # no bytes (the sum hides a stream on the dead spine)
            intervals = result.get("intervals", [])
            width = 0.5
            streams = len(intervals[0]["streams"]) if intervals else 0
            stalls = [round(width * sum(1 for i in intervals if i["streams"][n]["bytes"] == 0), 1) for n in range(streams)]
            tail = [i["sum"]["bytes"] for i in intervals[-3:]]
            print(f"FINDING S02 path off {dead_link} after {moved_after} s; seconds with no bytes per stream: {stalls}; last intervals: {tail}; error: {result.get('error')}")
            verdict("S02 the loss of one spine moves the path within 2 s", moved_after is not None and moved_after <= 2, f"the victim's path left {dead_link} after {moved_after} s")
            verdict("S02 a TCP stream survives the loss of one spine and no stream stalls longer than 2 s", on_hub > 0 and "error" not in result and all(tail) and streams > 0 and max(stalls) <= 2, f"{on_hub} packets of the stream crossed {dying.name} before it died; stalled seconds per stream {stalls}")

        hostile_finish(pending=${builtins.toJSON ((import ../../../../tests/contract.nix).pendingControls."services/routed-fabric/tests/vm/hostile.nix" or [])})
        print("HOSTILE_FABRIC_OK")
    except Exception:
        for machine in fabric:
            machine.execute("nft list ruleset >&2; ip route >&2; wg show >&2; vtysh -c 'show bgp summary' >&2")
        raise
  '';
}
