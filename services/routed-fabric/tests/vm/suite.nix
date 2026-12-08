# The routed-fabric suite body; `default.nix` adds the netif underlay
# (specs/netif.md N14: netif proven under FRR alone, no Kubernetes). The
# fixture-underlay variant was folded in here in round 69: netif renders
# every machine's underlay, and the netif phase runs in the same boot.
{
  lib,
  nodes,
  ...
}: let
  indent = prefix: text: lib.concatMapStringsSep "\n" (line: lib.optionalString (line != "") (prefix + line)) (lib.splitString "\n" text);
  netifHelpers = "\n\n" + import ../../../../tests/ifstate-noop.nix;
  # one more phase inside the script's `try:` block
  netifPhase =
    "\n"
    + indent "    " ''
      with subtest("netif under a live fabric: status, drift watch, a reapply that changes nothing (N14)"):
          netif_uptimes = {machine.name: bgp_uptimes(machine) for machine in machines}
          rib(beta, "/tmp/rib.netif.before")
          beta.succeed("ip route show > /tmp/fib.netif.before")
          for machine in machines:
              status = json.loads(machine.succeed("netif-status --json"))
              uplink = [l for l in status["links"] if l["interface"] == "eth1"]
              assert len(uplink) == 1 and uplink[0]["state"] == "UP" and "trusted" not in uplink[0], status
              # FRR and the fabric own their links, routes and rules:
              # IfState proposes no change, and a real reapply changes nothing
              code, preview = machine.execute("netif-preview")
              print(preview)
              assert code == 0, f"{machine.name}: IfState would change a live fabric node:\n{preview}"
              machine.succeed("systemctl start netif-drift.service")
              assert_ifstate_noop(machine)
          # spine-a's gateway does not exist, so its guard is off
          for machine in [spine_b, alpha, beta, gamma]:
              machine.succeed("grep '\"outcome\": \"committed\"' /run/netif/guard/status.json >/dev/null")
          # no BGP session restarted, and beta's RIB and FIB are the same
          for machine in machines:
              before, after = netif_uptimes[machine.name], bgp_uptimes(machine)
              assert after.keys() == before.keys(), (machine.name, before, after)
              assert all(after[peer] >= before[peer] for peer in before), (machine.name, before, after)
          rib(beta, "/tmp/rib.netif.after")
          beta.succeed("ip route show > /tmp/fib.netif.after")
          beta.succeed("diff -u /tmp/rib.netif.before /tmp/rib.netif.after")
          beta.succeed("diff -u /tmp/fib.netif.before /tmp/fib.netif.after")
          for source in machines:
              for target in machines:
                  if source.name != target.name:
                      source.succeed(f"ping -c 2 -W 2 {stable[target.name]['ipv4']}")
                      source.succeed(f"ping -6 -c 2 -W 2 {stable[target.name]['ipv6']}")
          print("NETIF_UNDER_FRR_OK")
    '';
  spineABeta = nodes.spine-a.clan.networkFacts.fabric.fleet.adjacencies.beta.ipv4;
  spineBBeta = nodes.spine-b.clan.networkFacts.fabric.fleet.adjacencies.beta.ipv4;
  spineASpineB = nodes.spine-a.clan.networkFacts.fabric.fleet.adjacencies.spine-b.ipv4;
  gammaSpineA = nodes.gamma.clan.networkFacts.fabric.fleet.adjacencies.spine-a.ipv4;
  spineAAlpha = nodes.spine-a.clan.networkFacts.fabric.fleet.adjacencies.alpha.ipv4;
  stable = lib.mapAttrs (_: node: {
    inherit (node.clan.networkFacts.fabric.fleet) ipv4 ipv6;
  }) (lib.getAttrs ["spine-a" "spine-b" "alpha" "beta" "gamma"] nodes);
  loopback = nodes.alpha.clan.networkFacts.fabric.fleet.loopback;
  # each spine's link to beta (DP-F18, DP-F22: which spine carries a flow)
  spineLinksToBeta = {
    spine-a = nodes.spine-a.clan.networkFacts.fabric.fleet.adjacencies.beta.interface;
    spine-b = nodes.spine-b.clan.networkFacts.fabric.fleet.adjacencies.beta.interface;
  };
  # the derived graph and the roles (DP-F13: the hop bound)
  graph = lib.mapAttrs (_: node: {
    inherit (node.clan.networkFacts.fabric.fleet) topology;
    neighbours = builtins.attrNames node.clan.networkFacts.fabric.fleet.adjacencies;
  }) (lib.getAttrs ["spine-a" "spine-b" "alpha" "beta" "gamma"] nodes);
  # beta's underlay link and spine-a's underlay address
  underlayLink = "eth1";
in {
  name = "routed-fabric";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines = {
        spine-a = {};
        spine-b = {};
        alpha = {};
        beta = {};
        gamma = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          # Literal VM-LAN addresses: single-label hostnames race LLMNR
          # against the fabric loopback bring-up in the hermetic test (a
          # spine's WG endpoint can resolve to the peer's fabric address
          # and blackhole); IPs keep the underlay resolution-free.
          roles.default.machines = {
            spine-a.settings.host = "192.168.1.4";
            spine-b.settings.host = "192.168.1.5";
            alpha.settings.host = "192.168.1.1";
            beta.settings.host = "192.168.1.2";
            gamma.settings.host = "192.168.1.3";
          };
        };

        # D59: two spines with an automatically derived spine<->spine
        # pair; alpha/beta attach every spine by default; gamma is an
        # explicit single-homed leaf proving spine<->spine readvertisement.
        fleet = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            # one LAN: the fast timers (the default between sites is `wan`)
            spine.settings.site = "lab";
            leaf.settings.site = "lab";
            # D75 (A5): gamma pins its loopbacks inside their pools
            # (IPv4 in the default pool); the others are generated
            spine.settings.loopback6Pool = "fd77::/64";
            leaf.settings.loopback6Pool = "fd77::/64";
            spine.machines = {
              spine-a.settings = {
                endpointSources = [
                  {
                    service = "clan-core/internet";
                    instance = "underlay";
                  }
                ];
              };
              spine-b.settings.endpointSources = [
                {
                  service = "clan-core/internet";
                  instance = "underlay";
                }
              ];
            };
            leaf.machines = {
              alpha = {};
              beta = {};
              gamma.settings = {
                ipv4 = "198.18.77.5";
                ipv6 = "fd77::5";
                spines = ["spine-a"];
              };
            };
          };
        };
      };
    };
  };

  nodes = lib.genAttrs ["spine-a" "spine-b" "alpha" "beta" "gamma"] (name: {
    lib,
    pkgs,
    ...
  }: {
    # DP-F22: a deploy that changes the drain unit, as a specialisation
    # that differs from the system in that unit only
    specialisation = lib.mkIf (name == "spine-b") {
      drain-unit-changed.configuration.systemd.services.fabric-drain.environment.CLAN_DRAIN_UNIT = "changed";
    };
    environment = {
      systemPackages = [
        pkgs.tcpdump
        pkgs.socat
        pkgs.nftables
      ];
      etc."frr-reload.py" = {
        source = "${pkgs.frr}/libexec/frr/frr-reload.py";
        mode = "0755";
      };
    };
    virtualisation = {
      cores = 1;
      memorySize = 1536;
    };
  });

  testScript = ''
    import json
    import re${netifHelpers}


    machines = [spine_a, spine_b, alpha, beta, gamma]
    stable = ${builtins.toJSON stable}
    spine_links_to_beta = ${builtins.toJSON spineLinksToBeta}
    graph = ${builtins.toJSON graph}
    spines = [spine_a, spine_b]
    # One WireGuard interface per derived adjacency, two BGP sessions
    # (v4 + v6 transfer neighbors) and two BFD peers per adjacency.
    adjacency_counts = {
        "spine-a": 4,  # spine-b + alpha + beta + gamma
        "spine-b": 3,  # spine-a + alpha + beta
        "alpha": 2,
        "beta": 2,
        "gamma": 1,  # explicit single-homed leaf
    }


    def dump(machine):
        for command in [
            "ip -br addr >&2",
            "ip route >&2; ip -6 route >&2",
            "ip rule >&2",
            f"ip route get {stable['alpha']['ipv4']} from {stable['beta']['ipv4']} >&2 || true",
            f"ip -6 route get {stable['alpha']['ipv6']} from {stable['beta']['ipv6']} >&2 || true",
            f"ip route get {stable['gamma']['ipv4']} from {stable['spine-b']['ipv4']} >&2 || true",
            f"ip route get {stable['spine-b']['ipv4']} from {stable['gamma']['ipv4']} >&2 || true",
            "ifstatecli check >&2 || true",
            "cat /tmp/ping.cap >&2 || true",
            "sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding >&2",
            "nft list ruleset >&2",
            "wg show >&2",
            "vtysh -c 'show bgp summary' >&2",
            "vtysh -c 'show bfd peers brief' >&2",
            "vtysh -c 'show ip route' >&2; vtysh -c 'show ipv6 route' >&2",
            "journalctl -u frr --no-pager -l | tail -n 100 >&2",
            "journalctl -u ifstate.service --no-pager -l | tail -n 80 >&2",
        ]:
            machine.execute(command)


    def rib(machine, path):
        machine.succeed(
            "vtysh -c 'show ip route' | sed -E 's/, (XX|[0-9]{2,}):[0-9]{2}:[0-9]{2}$//' > %s" % path
        )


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


    def sessions_of(name):
        return 2 * adjacency_counts[name]


    def bgp_uptimes(machine):
        summary = json.loads(machine.succeed("vtysh -c 'show bgp summary json'"))
        return {
            peer: details["peerUptimeMsec"]
            for afi in ["ipv4Unicast", "ipv6Unicast"]
            for peer, details in summary.get(afi, {}).get("peers", {}).items()
        }


    try:
        start_all()
        print("ALLOCATIONS " + json.dumps(stable, sort_keys=True))
        with subtest("fabric addresses and adjacencies"):
            for machine in machines:
                machine.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
                machine.wait_for_unit("frr.service", timeout=180)
                addresses = stable[machine.name]
                machine.succeed(f"ip -br addr show ${loopback} | grep -F '{addresses['ipv4']}/32'")
                machine.succeed(f"ip -br addr show ${loopback} | grep -F '{addresses['ipv6']}/128'")
                expected = adjacency_counts[machine.name]
                machine.wait_until_succeeds(
                    f"test \"$(wg show interfaces | wc -w)\" -eq {expected}", timeout=120
                )
                machine.fail("ip route show | grep '^default' | grep 'rf' >/dev/null")
                machine.fail("ip -6 route show | grep '^default' | grep 'rf' >/dev/null")
            print("ROUTED_FABRIC_ALLOCATED_OK")

        with subtest("BGP and BFD sessions established"):
            for machine in machines:
                expected = adjacency_counts[machine.name]
                sessions = 2 * expected
                machine.wait_until_succeeds(
                    f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{sessions}$' >/dev/null",
                    timeout=240,
                )
                machine.wait_until_succeeds(
                    f"vtysh -c 'show bfd peers brief' | grep -c ' up ' | grep '^{sessions}$' >/dev/null",
                    timeout=240,
                )

        with subtest("full-mesh reachability over the fabric"):
            for machine in [spine_b, spine_a, gamma]:
                machine.execute(f"tcpdump -ni any 'host {stable['spine-b']['ipv4']} or host {stable['gamma']['ipv4']}' > /tmp/ping.cap 2>&1 &")
            for source in machines:
                for target in machines:
                    if source.name == target.name:
                        continue
                    target_addresses = stable[target.name]
                    ipv4, ipv6 = target_addresses["ipv4"], target_addresses["ipv6"]
                    source.wait_until_succeeds(f"ping -c 2 -W 2 {ipv4}", timeout=120)
                    source.wait_until_succeeds(f"ping -6 -c 2 -W 2 {ipv6}", timeout=120)
            for machine in [spine_b, spine_a, gamma]:
                machine.execute("pkill tcpdump || true")

            for machine in machines:
                handshakes = machine.succeed("wg show all latest-handshakes").strip().splitlines()
                assert handshakes and all(int(line.split()[-1]) > 0 for line in handshakes), handshakes
                machine.succeed("ip link show | grep 'mtu 1420' >/dev/null")
                machine.fail("vtysh -c 'show ip route' | grep 'r>' >/dev/null")
                machine.fail("vtysh -c 'show ipv6 route' | grep 'r>' >/dev/null")

        with subtest("the path between two members is the graph's shortest: a TTL matrix (DP-F13)"):
            def routers_between(source, target):
                """Routers on the shortest path of the derived graph; only spines relay."""
                depth = {source: 0}
                queue = [source]
                while queue:
                    node = queue.pop(0)
                    if node == target:
                        return depth[node] - 1
                    if node != source and graph[node]["topology"] != "spine":
                        continue
                    for neighbour in graph[node]["neighbours"]:
                        if neighbour not in depth:
                            depth[neighbour] = depth[node] + 1
                            queue.append(neighbour)
                return -1

            def least_ttl(machine, address, flag, expected):
                """The smallest TTL (hop limit) that reaches `address`: routers + 1.
                A TTL from the expected one up gets a second try (one lost ping)."""
                for ttl in range(1, 6):
                    for _ in range(2 if ttl >= expected else 1):
                        if machine.execute(f"ping {flag} -c 1 -W 2 -t {ttl} {address}")[0] == 0:
                            return ttl
                return 0

            # control: the probe sees a router; TTL 1 dies at the spine between two leaves
            code, out = alpha.execute(f"ping -c 1 -W 2 -t 1 {stable['beta']['ipv4']} 2>&1")
            control("F40 the probe counts routers: TTL 1 between two leaves dies at the spine", code != 0 and "exceeded" in out.lower(), " ".join(out.split())[:200])
            wrong = []
            for source in machines:
                for target in machines:
                    if source.name == target.name:
                        continue
                    expected = routers_between(source.name, target.name) + 1
                    for flag, key in [("", "ipv4"), ("-6", "ipv6")]:
                        found = least_ttl(source, stable[target.name][key], flag, expected)
                        if found != expected:
                            wrong.append(f"{source.name}->{target.name} {key}: least TTL {found}, the graph says {expected}")
            print(f"FINDING F40 TTL matrix: {len(machines) * (len(machines) - 1) * 2} paths, {len(wrong)} differ from the graph")
            verdict("F40 no path between two members is longer than the graph's shortest path", not wrong, "; ".join(wrong))

        # Leaf ECMP: beta reaches alpha through both spines.
        with subtest("leaf ECMP and spine readvertisement"):
            beta.succeed("ip route show ${stable.alpha.ipv4} | grep -E 'via ${spineABeta}( |$)' >/dev/null")
            beta.succeed("ip route show ${stable.alpha.ipv4} | grep -E 'via ${spineBBeta}( |$)' >/dev/null")
            beta.succeed("ip route show ${stable.alpha.ipv4} | grep -E 'src ${stable.beta.ipv4}( |$)' >/dev/null")
            beta.succeed("ip -6 route show ${stable.alpha.ipv6} | grep -E 'via fe80::.* dev rf' >/dev/null")
            beta.succeed("ip -6 route show ${stable.alpha.ipv6} | grep -E 'src ${stable.beta.ipv6}( |$)' >/dev/null")
            # Spine<->spine readvertisement with next-hop-self: spine-b reaches
            # the single-homed gamma only through spine-a.
            spine_b.succeed("ip route show ${stable.gamma.ipv4} | grep -E 'via ${spineASpineB}( |$)' >/dev/null")
            spine_a.succeed("ip route show ${stable.gamma.ipv4} | grep -E 'via ${gammaSpineA}( |$)' >/dev/null")
            beta.wait_until_succeeds("ping -M do -c 1 -W 2 -s 1392 ${stable.spine-a.ipv4}", timeout=60)
            beta.fail("ping -M do -c 1 -W 2 -s 1393 ${stable.spine-a.ipv4}")
            beta.wait_until_succeeds("ping -M do -c 1 -W 2 -s 1372 ${stable.spine-a.ipv6}", timeout=60)
            beta.fail("ping -M do -c 1 -W 2 -s 1373 ${stable.spine-a.ipv6}")

        with subtest("ECMP per flow: the flows of one address pair use both spines, and each flow one (DP-F18)"):
            for key in ["ipv4", "ipv6"]:
                target = stable["alpha"][key]
                for spine in spines:
                    capture(spine, "cap-f41", spine_links_to_beta[spine.name], "in", f"udp and dst host {target} and dst portrange 30000-30031")
                # 32 flows, three packets each: one socket per flow, so one 5-tuple
                beta.succeed(
                    "bash -c 'for p in $(seq 30000 30031); do exec 3>/dev/udp/" + target + "/$p; "
                    "for i in 1 2 3; do echo x >&3; done; exec 3>&-; done'"
                )
                packets = {}
                for spine in spines:
                    for line in captured(spine, "cap-f41"):
                        port = re.search(r"> \S+\.(\d+): ", line)
                        if port:
                            packets.setdefault(int(port.group(1)), []).append(spine.name)
                carriers = {port: sorted(set(names)) for port, names in packets.items()}
                per_spine = {spine.name: sum(1 for names in carriers.values() if names == [spine.name]) for spine in spines}
                split = sorted(port for port, names in carriers.items() if len(names) > 1)
                short = sorted(port for port, names in packets.items() if len(names) != 3)
                print(f"FINDING F41 {key}: flows per spine {per_spine}; flows on two spines {split}; flows not seen three times {short}")
                control(f"F42 the spines' captures see every flow of the test ({key})", len(packets) == 32, f"{len(packets)} of 32 flows seen")
                fact(f"F41 the flows of one address pair use both spines ({key}, L4 hash)", all(per_spine.values()), f"{per_spine}")
                verdict(f"F42 no flow is spread over two spines: one path per flow, no reordering by ECMP ({key})", not split and not short, f"on two spines: {split}; not three packets: {short}")

        # BGP is exposed on the fabric but not on the underlay.
        with subtest("BGP exposure"):
            spine_a.succeed("ss -ltn | grep -E '(\\*|0\\.0\\.0\\.0):179 ' >/dev/null")
            beta.succeed("timeout 2 bash -c 'echo > /dev/tcp/${spineABeta}/179'")
            beta.fail("timeout 2 bash -c 'echo > /dev/tcp/192.168.1.4/179'")
            print("ROUTED_FABRIC_TRANSPORT_OK")

        with subtest("a spine holds no connection state for what it relays (DP-F10)"):
            gamma4 = stable["gamma"]["ipv4"]
            # beta reaches the single-homed gamma through spine-a only
            beta.succeed(f"ip route get {gamma4} | grep -E 'via ${spineABeta}( |$)' >/dev/null")

            def tracked():
                return int(spine_a.succeed("cat /proc/sys/net/netfilter/nf_conntrack_count").strip())

            def relay_flood(first):
                # 2000 one-way UDP flows from beta to gamma, relayed by spine-a
                beta.succeed(f"bash -c 'for p in $(seq {first} {first + 1999}); do echo x > /dev/udp/{gamma4}/$p; done'")

            before = tracked()
            relay_flood(20000)
            relayed = tracked() - before
            # control: without the relay rule's notrack the same flood is tracked
            listing = spine_a.succeed("nft -a list table inet routed-fabric-fleet")
            chain, rules = "", []
            for line in listing.splitlines():
                words = line.split()
                if words[:1] == ["chain"]:
                    chain = words[1]
                if "relayed: no state" in line and "# handle " in line:
                    rules.append((chain, line.split("# handle ")[1].strip()))
            assert rules, "spine-a has no relay rule"
            # a change on purpose: recorded at once, or the verifier puts
            # the table back (R7)
            spine_a.succeed(" && ".join(f"nft delete rule inet routed-fabric-fleet {chain} handle {handle}" for chain, handle in rules) + " && clan-guard-digest record")
            before = tracked()
            relay_flood(22000)
            without = tracked() - before
            spine_a.succeed("systemctl reload nftables")
            spine_a.succeed("nft list table inet routed-fabric-fleet | grep 'relayed: no state' >/dev/null")
            print(f"FINDING F43 conntrack entries on spine-a for 2000 relayed flows: {relayed} with the relay rule, {without} without it")
            control("F43 without the relay rule's notrack spine-a tracks the same relayed flood", without >= 1000, f"{without} new entries")
            verdict("F43 relayed traffic does not fill the spine's connection table", relayed < 100, f"{relayed} new entries for 2000 relayed flows")

        # R5: the fabric links are no trusted interfaces. A member reaches
        # BGP and BFD on the link and nothing else a service did not open.
        with subtest("the fabric is no trust zone: an unopened port on a member's loopback is refused"):
            alpha.succeed("systemd-run --unit=probe-listener $(command -v socat) TCP-LISTEN:9999,fork,reuseaddr EXEC:true")
            alpha.wait_until_succeeds("ss -tln | grep ':9999 ' >/dev/null", timeout=30)
            alpha.succeed("timeout 3 bash -c 'echo > /dev/tcp/127.0.0.1/9999'")
            for source in [beta, gamma, spine_a, spine_b]:
                source.succeed(f"ping -c 1 -W 2 {stable['alpha']['ipv4']}")
                source.fail(f"timeout 3 bash -c 'echo > /dev/tcp/{stable['alpha']['ipv4']}/9999'")
                source.fail(f"timeout 3 bash -c 'echo > /dev/tcp/{stable['alpha']['ipv6']}/9999'")
            alpha.succeed("systemctl stop probe-listener")
            for machine in machines:
                machine.fail("nft list chain inet nixos-fw input | grep 'trusted interfaces' | grep '\"rf' >/dev/null")
            print("ROUTED_FABRIC_UNTRUSTED_OK")

        # D73 (I8): a fabric destination never leaves by a link outside
        # the fabric. A bogus more-specific route (what a rogue DHCP server
        # would push) sends beta's traffic for gamma to the underlay: it
        # is dropped on beta and counted, and never reaches spine-a. That
        # a spine forwards nothing from outside into the fabric is the
        # hostile-fabric suite's (F05..F09): it needs a machine that is
        # no member.
        with subtest("a fabric destination does not leave by the underlay, also with a bogus route"):
            def guard_drops(machine, comment):
                return drops(machine, "inet routed-fabric-fleet", comment)
            before = guard_drops(beta, "fabric destination on a link outside the fabric")
            arrived = guard_drops(spine_a, "outside to a fabric address")
            beta.succeed("ip route add ${stable.gamma.ipv4}/32 via 192.168.1.4 dev ${underlayLink} metric 1")
            try:
                beta.succeed("ip route get ${stable.gamma.ipv4} | grep 'dev ${underlayLink}' >/dev/null")
                beta.fail("ping -c 3 -W 1 -I ${underlayLink} ${stable.gamma.ipv4}")
            finally:
                beta.succeed("ip route del ${stable.gamma.ipv4}/32 via 192.168.1.4 dev ${underlayLink} metric 1")
            after = guard_drops(beta, "fabric destination on a link outside the fabric")
            assert after >= before + 3, (before, after)
            assert guard_drops(spine_a, "outside to a fabric address") == arrived, "the packets left beta"
            # the fabric path still works
            beta.succeed("ping -c 1 -W 2 ${stable.gamma.ipv4}")
            print("ROUTED_FABRIC_FORWARD_FILTER_OK")

        # Spine HA: FRR reload/restart keep the RIB/FIB stable across a
        # single-spine failure and recovery.
        with subtest("daemon-preserving FRR reload"):
            rib(beta, "/tmp/rib.before")
            beta.succeed("ip route show > /tmp/fib.before")

            # Reload is daemon-preserving (FRR 10.7 probe, SPEC.md D19/D63).
            rib(spine_a, "/tmp/rib.spine-a.before")
            before_uptimes = bgp_uptimes(spine_a)
            reload_diff = spine_a.succeed(
                "/etc/frr-reload.py --bindir /run/current-system/sw/bin --test /etc/frr/frr.conf 2>&1"
            )
            print(reload_diff)
            assert "Lines To Delete" not in reload_diff, reload_diff
            assert "Lines To Add" not in reload_diff, reload_diff
            spine_a.succeed("systemctl reload frr")
            spine_a.succeed(
                "vtysh -c 'show ip route' | sed -E 's/, (XX|[0-9]{2,}):[0-9]{2}:[0-9]{2}$//' > /tmp/rib.spine-a.after && diff -u /tmp/rib.spine-a.before /tmp/rib.spine-a.after"
            )
            after_uptimes = bgp_uptimes(spine_a)
            assert after_uptimes.keys() == before_uptimes.keys(), (before_uptimes, after_uptimes)
            assert all(after_uptimes[peer] >= before_uptimes[peer] for peer in before_uptimes), (
                before_uptimes,
                after_uptimes,
            )

        # Fail spine-b; dual-homed leaves lose one ECMP leg and converge on
        # spine-a, and traffic to/from the single-homed leaf keeps flowing.
        with subtest("spine-b failure converges on spine-a"):
            spine_b.succeed("systemctl stop frr")
            beta.wait_until_succeeds(
                "test \"$(ip route show ${stable.alpha.ipv4} | grep -c 'via ')\" -eq 1", timeout=120
            )
            beta.succeed("ip route show ${stable.alpha.ipv4} | grep -E 'via ${spineABeta}( |$)' >/dev/null")
            alpha.succeed("ip route show ${stable.gamma.ipv4} | grep -E 'via ${spineAAlpha}( |$)' >/dev/null")
            for source in [alpha, beta, gamma]:
                for target in [alpha, beta, gamma]:
                    if source.name == target.name:
                        continue
                    target_addresses = stable[target.name]
                    ipv4, ipv6 = target_addresses["ipv4"], target_addresses["ipv6"]
                    source.wait_until_succeeds(f"ping -c 2 -W 2 {ipv4}", timeout=120)
                    source.wait_until_succeeds(f"ping -6 -c 2 -W 2 {ipv6}", timeout=120)
            spine_a.wait_until_succeeds(
                "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null",
                timeout=120,
            )

        # Recover spine-b; then a full restart must re-converge to the
        # exact pre-failure RIB/FIB.
        with subtest("spine-b recovery restores RIB and FIB"):
            spine_b.succeed("systemctl start frr")
            beta.wait_until_succeeds(
                "test \"$(ip route show ${stable.alpha.ipv4} | grep -c 'via ')\" -eq 2", timeout=240
            )
            spine_b.wait_until_succeeds(
                "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null",
                timeout=240,
            )
            spine_b.succeed("systemctl restart frr")
            spine_b.wait_until_succeeds(
                "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null",
                timeout=240,
            )
            beta.wait_until_succeeds(
                "test \"$(ip route show ${stable.alpha.ipv4} | grep -c 'via ')\" -eq 2", timeout=240
            )
            rib(beta, "/tmp/rib.after")
            beta.succeed("ip route show > /tmp/fib.after")
            beta.succeed("diff -u /tmp/rib.before /tmp/rib.after")
            beta.succeed("diff -u /tmp/fib.before /tmp/fib.after")
            print("ROUTED_FABRIC_SPINE_HA_OK")${netifPhase}

        with subtest("a fabric link that flaps gets its addresses and its sessions back (DP-F18)"):
            link = alpha.succeed("ip -o link show | grep -oE 'rf[0-9a-f]{13}' | head -n1").strip()
            addresses = f"ip -o addr show dev {link} | awk '{{print $4}}' | sort | tr '\\n' ' '"
            before = alpha.succeed(addresses)
            assert len(before.split()) == 3, f"{link} holds {before!r}: a /31, a /127 and a link-local are expected"
            for attempt in range(3):
                alpha.succeed(f"ip link set {link} down; sleep 1; ip link set {link} up")
                back = seconds_until(alpha, "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^4$' >/dev/null", limit=90)
                assert back is not None, f"flap {attempt + 1}: the sessions of alpha did not come back"
                after = alpha.succeed(addresses)
                assert after == before, f"flap {attempt + 1}: {link} holds {after!r}, before the flap {before!r}"
                print(f"FINDING relink flap {attempt + 1}: all four sessions back after {back} s")
            alpha.succeed("journalctl -b -u 'routed-fabric-*-relink.service' --no-pager | grep 'its addresses are back' >/dev/null")
            print("ROUTED_FABRIC_RELINK_OK")

        with subtest("a planned FRR restart of the spine that carries a flow loses nothing: fabric-drain moves traffic away first (DP-F22)"):
            beta.wait_until_succeeds(
                "test \"$(ip route show ${stable.alpha.ipv4} | grep -c 'via ')\" -eq 2", timeout=240
            )
            for spine in spines:
                assert spine.succeed("fabric-drain status").strip() == "serving"
                # FRR was stopped and started in an earlier phase: the drain
                # unit came back with it
                assert spine.succeed("systemctl is-active fabric-drain.service").strip() == "active"
            # 400 pings, 50 ms apart: 20 s around the restart. One ping
            # process is one flow, so it keeps one spine: find that spine
            # first, or a restart of the other one proves nothing
            for spine in spines:
                capture(spine, "cap-f44", spine_links_to_beta[spine.name], "in", "icmp and src host ${stable.beta.ipv4} and dst host ${stable.alpha.ipv4}")
            beta.succeed("ping -i 0.05 -c 400 -W 1 ${stable.alpha.ipv4} > /tmp/drain.ping 2>&1 &")
            beta.succeed("sleep 1")
            seen = {spine.name: sum(1 for line in captured(spine, "cap-f44") if "echo request" in line) for spine in spines}
            carrier = spine_a if seen["spine-a"] >= seen["spine-b"] else spine_b
            control("F44 the flow crosses the spine that restarts, and only that one", seen[carrier.name] >= 10 and min(seen.values()) == 0, f"echo requests per spine before the restart: {seen}")
            drains = int(carrier.succeed("journalctl -b -t fabric-drain --no-pager | grep -cE ': drained$' || true").strip())
            carrier.succeed("systemctl restart frr")
            drained = int(carrier.succeed("journalctl -b -t fabric-drain --no-pager | grep -cE ': drained$' || true").strip())
            assert drained == drains + 1, f"this restart of FRR on {carrier.name} did not drain first ({drains} drains before, {drained} after)"
            beta.succeed("sleep 22")
            summary = beta.succeed("grep 'packets transmitted' /tmp/drain.ping")
            received = int(summary.split(" received")[0].split()[-1])
            print(f"FINDING drain of {carrier.name}: {summary.strip()}")
            verdict(f"F44 a planned restart of the spine that carries a flow loses no packet of it ({carrier.name})", received >= 399, f"{400 - received} of 400 lost: {summary.strip()}")
            # FRR is back as frr.conf says: serving
            carrier.wait_until_succeeds(
                f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{sessions_of(carrier.name)}$' >/dev/null",
                timeout=240,
            )
            assert carrier.succeed("fabric-drain status").strip() == "serving"
            assert carrier.succeed("systemctl is-active fabric-drain.service").strip() == "active"
            # by hand: on, then off
            spine_b.succeed("fabric-drain on")
            assert spine_b.succeed("fabric-drain status").strip() == "drained"
            spine_b.succeed("fabric-drain off")
            assert spine_b.succeed("fabric-drain status").strip() == "serving"
            spine_b.wait_until_succeeds(
                "vtysh -c 'show bfd peers brief' | grep -c ' up' | grep '^6$' >/dev/null", timeout=120
            )
            print("ROUTED_FABRIC_DRAIN_OK")

        with subtest("a deploy that changes the drain unit does not drain (DP-F22)"):
            spine_b.wait_until_succeeds(
                "vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^6$' >/dev/null", timeout=240
            )
            beta.wait_until_succeeds(
                "test \"$(ip route show ${stable.alpha.ipv4} | grep -c 'via ')\" -eq 2", timeout=240
            )

            def drain_count():
                return int(spine_b.succeed("journalctl -b -t fabric-drain --no-pager | grep -cE ': drained$' || true").strip())

            def gshut_routes():
                """Routes beta holds with the graceful-shutdown community."""
                return beta.succeed("vtysh -c 'show bgp ipv4 unicast community graceful-shutdown' | grep -cE '^[ *>=]+ *[0-9]' || true").strip()

            drains = drain_count()
            switched = spine_b.succeed("/run/current-system/specialisation/drain-unit-changed/bin/switch-to-configuration test 2>&1")
            print(f"FINDING F45 switch to a generation with a changed drain unit:\n{switched}")
            environment = spine_b.succeed("systemctl show -p Environment --value fabric-drain.service")
            changed = "CLAN_DRAIN_UNIT=changed" in environment
            spine_b.succeed("sleep 5")
            status, count, gshut = spine_b.succeed("fabric-drain status").strip(), drain_count(), gshut_routes()
            paths = int(beta.succeed("ip route show ${stable.alpha.ipv4} | grep -c 'via '").strip())
            verdict("F45 a deploy that changes the drain unit does not drain the member", changed and status == "serving" and count == drains and gshut == "0" and paths == 2, f"unit changed: {changed}; status {status}; drains {drains} -> {count}; GSHUT routes at beta {gshut}; beta's paths to alpha {paths}")
            # control: the probe sees a drain; a restart of the same unit drains
            spine_b.succeed("systemctl restart fabric-drain.service")
            seen = beta.wait_until_succeeds("vtysh -c 'show bgp ipv4 unicast community graceful-shutdown' | grep -E '^[ *>=]+ *[0-9]'", timeout=30)
            control("F45 a restart of the changed drain unit drains, and beta sees the graceful-shutdown routes", spine_b.succeed("fabric-drain status").strip() == "drained" and drain_count() == drains + 1, seen.strip()[:200])
            spine_b.succeed("fabric-drain off")
            spine_b.succeed("/run/booted-system/bin/switch-to-configuration test >/dev/null 2>&1")
            assert spine_b.succeed("fabric-drain status").strip() == "serving"
            spine_b.wait_until_succeeds(
                "vtysh -c 'show bfd peers brief' | grep -c ' up' | grep '^6$' >/dev/null", timeout=120
            )
            beta.wait_until_succeeds(
                "test \"$(ip route show ${stable.alpha.ipv4} | grep -c 'via ')\" -eq 2", timeout=240
            )

        hostile_finish(pending=${builtins.toJSON ((import ../../../../tests/contract.nix).pendingControls."services/routed-fabric/tests/vm/suite.nix" or [])})
        print("ROUTED_FABRIC_OK")
    except Exception:
        for machine in machines:
            try:
                dump(machine)
            except Exception:
                pass
        raise
  '';
}
