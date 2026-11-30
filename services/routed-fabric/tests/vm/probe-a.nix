# THROWAWAY review probe (part 2, area fabric): FAB-14, FAB-9, FAB-5,
# FAB-11, FAB-1. Topology of `hostile-fabric` (two spines, two leaves,
# an outsider on the LAN; the victim declares a fabric origin).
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
    hub = "192.168.1.1";
    victim = "192.168.1.2";
    rogue = "192.168.1.3";
    hub2 = "192.168.1.4";
  };
  stable = lib.mapAttrs (name: _: {inherit (fleet name) ipv4 ipv6;}) members;
  outsider = "192.168.1.66";
  zone4 = "192.168.50.0/24";
  links = lib.genAttrs (builtins.attrNames members) (
    name:
      lib.mapAttrs (remote: a: {
        inherit (a) interface;
        local4 = a.ipv4;
        local6 = a.ipv6;
        remote4 = (adj remote name).ipv4;
        remote6 = (adj remote name).ipv6;
      })
      (fleet name).adjacencies
  );
  contract = lib.genAttrs (builtins.attrNames members) (
    name: lib.mapAttrs (_: a: {inherit (a) sources destinations;}) (fleet name).adjacencies
  );
in {
  name = "probe-fabric-a";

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
        readme = "Publishes fabric_origin for the probe.";
        exports.out = ["fabric_origin"];
      };
      roles.default = {
        description = "Publish the zone network";
        perInstance = {mkExports, ...}: {
          exports = mkExports {fabric_origin.prefixes = [zone4];};
          nixosModule.clan._networkFacts.fabricInside = ["zone0"];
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
          addresses = ["${address}/24"];
        })
      ];
      environment.systemPackages = [
        pkgs.tcpdump
        pkgs.netcat-openbsd
      ];
      virtualisation = {
        cores = 2;
        memorySize = 2048;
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
        environment.systemPackages = [
          pkgs.tcpdump
        ];
        virtualisation = {
          cores = 1;
          memorySize = 1024;
        };
      };
    };

  testScript = ''
    import ipaddress
    import json
    import re
    import time

    ${import ../../../../tests/suite-lib.nix}

    fabric = [hub, hub2, victim, rogue]
    stable = ${builtins.toJSON stable}
    links = ${builtins.toJSON links}
    contract = ${builtins.toJSON contract}
    outsider_ip = "${outsider}"
    zone4 = "${zone4}"
    frrinit = "${nodes.hub.systemd.services.frr.serviceConfig.ExecReload}".split()[0]
    frr_root = frrinit.rsplit("/libexec", 1)[0]
    guard = "inet routed-fabric-fleet"
    hub_victim, hub_rogue, hub_hub2 = links["hub"]["victim"]["interface"], links["hub"]["rogue"]["interface"], links["hub"]["hub2"]["interface"]
    victim_hub, victim_hub2 = links["victim"]["hub"]["interface"], links["victim"]["hub2"]["interface"]
    rogue_hub, rogue_hub2 = links["rogue"]["hub"]["interface"], links["rogue"]["hub2"]["interface"]
    victim_on_hub4 = links["hub"]["victim"]["remote4"]
    hub_on_victim4 = links["victim"]["hub"]["remote4"]
    hub2_on_victim4 = links["victim"]["hub2"]["remote4"]
    hub_on_rogue4 = links["rogue"]["hub"]["remote4"]
    hub2_on_rogue4 = links["rogue"]["hub2"]["remote4"]
    rogue_on_hub4 = links["hub"]["rogue"]["remote4"]
    hub2_on_hub4 = links["hub"]["hub2"]["remote4"]
    session_count = {"hub": 6, "hub2": 6, "victim": 4, "rogue": 4}
    ONLY = ["FAB-9"]  # empty list: run every phase


    def wanted_phase(key):
        if len(ONLY) > 0 and key not in ONLY:
            raise RuntimeError(f"phase {key} not selected (ONLY = {ONLY})")


    def fact(key, text):
        print(f"FINDING {key} {text}")


    def capture(machine, unit, iface, direction, expr):
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        machine.succeed(f"systemd-run --unit={unit} $(command -v tcpdump) -pUni {iface} -Q {direction} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit):
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump -nr /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def last_line(out):
        lines = [line for line in out.strip().splitlines() if line.strip()]
        return lines[-2] if len(lines) >= 2 and "rtt" in lines[-1] else (lines[-1] if lines else "")


    def wait_sessions(machines):
        for machine in machines:
            machine.wait_until_succeeds(
                f"vtysh -c 'show bgp neighbors' | grep -c 'BGP state = Established' | grep '^{session_count[machine.name]}$' >/dev/null",
                timeout=300,
            )


    def uptimes(machine):
        out = json.loads(machine.succeed("vtysh -c 'show bgp summary json'"))
        result = {}
        for family in out.values():
            for peer, data in family.get("peers", {}).items():
                result[peer] = data.get("peerUptimeEstablishedEpoch", 0) if data.get("state") == "Established" else -1
        return result


    def restarted(before, after):
        return sorted(peer for peer in before if after.get(peer, -1) < 0 or abs(after[peer] - before[peer]) > 5)


    def bgp_routes(machine, family, neighbor):
        out = machine.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} routes json'")
        return sorted(json.loads(out).get("routes", {}).keys())


    def vty(machine, lines):
        machine.succeed("vtysh " + " ".join(f"-c '{c}'" for c in ["conf t", *lines]))


    def nets(items):
        v4 = [ipaddress.IPv4Network(item, strict=False) for item in items if ":" not in item]
        v6 = [ipaddress.IPv6Network(item, strict=False) for item in items if ":" in item]
        return [str(n) for n in ipaddress.collapse_addresses(v4)] + [str(n) for n in ipaddress.collapse_addresses(v6)]


    def nft_elements(machine, name):
        data = json.loads(machine.succeed(f"nft -j list set {guard} {name}"))
        out = []
        for item in data["nftables"]:
            if "set" not in item:
                continue
            for elem in item["set"].get("elem", []):
                if isinstance(elem, str):
                    out.append(elem)
                elif "prefix" in elem:
                    out.append(f"{elem['prefix']['addr']}/{elem['prefix']['len']}")
                elif "range" in elem:
                    first, last = elem["range"]
                    if ":" in first:
                        out += [str(n) for n in ipaddress.summarize_address_range(ipaddress.IPv6Address(first), ipaddress.IPv6Address(last))]
                    else:
                        out += [str(n) for n in ipaddress.summarize_address_range(ipaddress.IPv4Address(first), ipaddress.IPv4Address(last))]
        return out


    def frr_policy(machine):
        """prefix-lists, route-maps and the maps of every neighbor, from the running config"""
        conf = machine.succeed("vtysh -c 'show running-config'")
        lists = {}
        for m in re.finditer(r"^(?:ip|ipv6) prefix-list (\S+) seq \d+ (permit|deny) (\S+)(.*)$", conf, re.M):
            lists.setdefault(m.group(1), []).append((m.group(2), m.group(3), m.group(4).strip()))
        maps = {}
        for m in re.finditer(r"^route-map (\S+) (permit|deny) (\d+)\n((?: .*\n)*)", conf, re.M):
            maps.setdefault(m.group(1), []).append((m.group(3), re.findall(r"match ip(?:v6)? address prefix-list (\S+)", m.group(4))))
        neighbors = {}
        for m in re.finditer(r"^\s+neighbor (\S+) route-map (\S+) (in|out)$", conf, re.M):
            neighbors.setdefault(m.group(1), {})[m.group(3)] = m.group(2)
        return lists, maps, neighbors


    def frr_entries(policy, neighbor, direction):
        lists, maps, neighbors = policy
        name = neighbors.get(neighbor, {}).get(direction, "")
        out = []
        for _seq, names in maps.get(name, []):
            for list_name in names:
                out += [(prefix, rest) for action, prefix, rest in lists.get(list_name, []) if action == "permit" and prefix != "any"]
        return out


    start_all()
    outsider.wait_for_unit("multi-user.target")
    for machine in fabric:
        machine.wait_for_unit("frr.service", timeout=180)
    wait_sessions(fabric)
    for source in fabric:
        for target in stable:
            if target != source.name:
                source.wait_until_succeeds(f"ping -c 2 -W 2 {stable[target]['ipv4']}", timeout=120)
    asn = {
        machine.name: machine.succeed("vtysh -c 'show running-config' | awk '/^router bgp/ {print $3; exit}'").strip()
        for machine in fabric
    }
    print_versions(hub, ["kernel", "frr", "nftables", "wireguard"])

    with subtest("FAB-14 one source: WireGuard AllowedIPs, FRR prefix-lists and nft sets of every link"):
        try:
            wanted_phase("FAB-14")
            for machine in [hub, victim]:
                policy = frr_policy(machine)
                for remote, link in links[machine.name].items():
                    ifn = link["interface"]
                    wg = set(nets(machine.succeed(f"wg show {ifn} allowed-ips").strip().split("\t")[1].split()))
                    src = set(nets(nft_elements(machine, f"src4_{ifn}") + nft_elements(machine, f"src6_{ifn}")))
                    dst = set(nets(nft_elements(machine, f"dst4_{ifn}") + nft_elements(machine, f"dst6_{ifn}")))
                    fin_raw = frr_entries(policy, link["remote4"], "in") + frr_entries(policy, link["remote6"], "in")
                    fout_raw = frr_entries(policy, link["remote4"], "out") + frr_entries(policy, link["remote6"], "out")
                    fin = set(nets([p for p, _ in fin_raw]))
                    fout = set(nets([p for p, _ in fout_raw]))
                    declared_src = set(nets(contract[machine.name][remote]["sources"]))
                    declared_dst = set(nets(contract[machine.name][remote]["destinations"]))
                    peer_end = set(nets([link["remote4"] + "/32", link["remote6"] + "/128"]))
                    own_end = set(nets([link["local4"] + "/32", link["local6"] + "/128"]))
                    fact(
                        "FAB-14",
                        f"{machine.name}<-{remote} ({ifn}) SOURCES: wg={len(wg)} nft={len(src)} frr-in={len(fin)} declared={len(declared_src)}; "
                        f"wg^nft={sorted(wg ^ src)}; nft^declared={sorted(src ^ declared_src)}; "
                        f"nft-frr (expected: the peer's link address only)={sorted(src - fin)} is-peer-end-only={(src - fin) == peer_end}; frr-nft={sorted(fin - src)}",
                    )
                    fact(
                        "FAB-14",
                        f"{machine.name}->{remote} ({ifn}) DESTINATIONS: nft={len(dst)} frr-out={len(fout)} declared={len(declared_dst)}; "
                        f"nft^declared={sorted(dst ^ declared_dst)}; nft-frr (expected: own link address only)={sorted(dst - fout)} is-own-end-only={(dst - fout) == own_end}; frr-nft={sorted(fout - dst)}",
                    )
                    shapes = sorted({f"{p} {rest}".strip() for p, rest in fin_raw + fout_raw if rest})
                    fact("FAB-14", f"{machine.name}/{remote} FRR entries narrower than the WireGuard/nft prefix (ge/le): {shapes}")
        except Exception as error:
            fact("FAB-14", f"PROBE-ERROR {error!r}")

    with subtest("FAB-9 frr-reload and a prefix-list whose hashed name changes"):
        try:
            wanted_phase("FAB-9")
            vt = victim.succeed("readlink -f $(command -v vtysh)").strip()
            ipbin = hub.succeed("readlink -f $(command -v ip)").strip()
            lists, maps, neighbors = frr_policy(hub)
            rin4 = neighbors[victim_on_hub4]["in"]
            target, target_seq = "", ""
            for seq, names in maps[rin4]:
                for name in names:
                    if any(prefix == zone4 for _, prefix, _ in lists.get(name, [])):
                        target, target_seq = name, seq
            users = sorted(name for name, entries in maps.items() if any(target in names for _, names in entries))
            fact("FAB-9", f"setup: hub's import map of the leaf is {rin4} {maps[rin4]}; the list that holds {zone4} is {target} (entry {target_seq}); route-maps that use this list: {users}")
            assert target

            hijacks = ["10.66.0.0/16", "10.67.0.0/16"]
            vty(victim, ["route-map EVIL permit 10", "exit", f"router bgp {asn['victim']}", "no bgp network import-check", "address-family ipv4 unicast", f"neighbor {hub_on_victim4} route-map EVIL out", "network 10.67.0.0/16", "exit-address-family"])
            victim.succeed("vtysh -c 'clear bgp ipv4 unicast * soft out'")
            head = f"router bgp {asn['victim']}\n address-family ipv4 unicast\n"
            victim.succeed("cat > /tmp/flap-on.conf <<'PROBE_EOF'\n" + head + "".join(f"  network 10.66.{i}.0/24\n" for i in range(1, 121)) + "PROBE_EOF")
            victim.succeed("cat > /tmp/flap-off.conf <<'PROBE_EOF'\n" + head + "".join(f"  no network 10.66.{i}.0/24\n" for i in range(1, 121)) + "PROBE_EOF")
            flap = f"while :; do {vt} -f /tmp/flap-on.conf >/dev/null 2>&1; {vt} -f /tmp/flap-off.conf >/dev/null 2>&1; done"
            victim.succeed(f"systemd-run --unit=probe-flap --property=Nice=19 $(command -v bash) -c '{flap}'")
            hub.succeed(f"systemd-run --unit=probe-mon $(command -v bash) -c 'exec {ipbin} -ts -4 monitor route >> /tmp/mon.log'")
            sent = seconds_until(victim, f"vtysh -c 'show bgp ipv4 unicast neighbors {hub_on_victim4} advertised-routes json' | grep -F '10.67.0.0/16'", limit=60)
            fact("FAB-9", f"the leaf turned hostile: it advertises {hijacks} (permit-all export map; 120 /24 of 10.66.0.0/16 are announced one by one, then withdrawn one by one, in a loop; 10.67.0.0/16 is steady); advertised after {sent} s")

            def events():
                out = hub.succeed("grep -E ' 10\\.6[67]\\.[0-9]+\\.0/' /tmp/mon.log || true")
                return [line for line in out.splitlines() if line.strip()]

            def reset_events():
                hub.succeed(": > /tmp/mon.log")

            def accepted():
                got = bgp_routes(hub, "ipv4", victim_on_hub4)
                bad = [p for p in got if p.startswith("10.6")]
                return f"{[p for p in got if not p.startswith('10.6')]} + {len(bad)} hijacks"

            def describe(found):
                adds = [line for line in found if "Deleted" not in line]
                stamps = [line.split("]")[0].strip("[") for line in adds]
                return f"{len(adds)} kernel installs of a hijack, {len(found) - len(adds)} removals; first install at {stamps[:1]}, last install at {stamps[-1:]}"

            def settle():
                hub.succeed(f"vtysh -c 'clear bgp ipv4 unicast {victim_on_hub4} soft in'; sleep 8")

            def restore():
                hub.succeed("ln -sfn /etc/static/frr/frr.conf /etc/frr/frr.conf; systemctl reload frr; sleep 8")
                wait_sessions([hub])

            hub.succeed(f"vtysh -c 'show bgp neighbors {victim_on_hub4} json' > /tmp/n1; sleep 5; vtysh -c 'show bgp neighbors {victim_on_hub4} json' > /tmp/n2")
            rate = hub.succeed("grep -h -o '\"updatesRecv\":[0-9]*' /tmp/n1 /tmp/n2 | tr '\n' ' '").strip()
            fact("FAB-9", f"UPDATE messages hub received from the leaf, 5 s apart: {rate}")
            settle()
            fact("FAB-9", f"baseline (rendered config): hub accepts {accepted()} from the leaf; {describe(events())}")

            # the three states a reload can pass through, held still
            reset_events()
            vty(hub, [f"no ip prefix-list {target}"])
            settle()
            fact("FAB-9", f"STATE the prefix-list {target} deleted, the route-map still matches on it: hub accepts {accepted()}; {describe(events())}")
            restore()
            reset_events()
            vty(hub, [f"route-map {rin4} permit {target_seq}", f"no match ip address prefix-list {target}"])
            first = seconds_until(hub, "grep -E ' 10\\.6[67]\\.[0-9]+\\.0/' /tmp/mon.log | grep -v Deleted", limit=30, interval=0.2)
            settle()
            fact("FAB-9", f"STATE (CONTROL of the watcher) the entry's match line removed, the entry stays: first hijack in the kernel after {first} s with no refresh asked; hub accepts {accepted()}; {describe(events())}")
            restore()
            reset_events()
            vty(hub, [f"no route-map {rin4}"])
            settle()
            fact("FAB-9", f"STATE the whole route-map {rin4} deleted, the neighbor still names it: hub accepts {accepted()}; {describe(events())}")
            restore()
            settle()
            fact("FAB-9", f"after the three states and a reload of the rendered file: hub accepts {accepted()}")

            orig = hub.succeed("cat /etc/static/frr/frr.conf")
            new_name = "rf_p4_feedfeedfeedfeed"
            old_line = f"ip prefix-list {target} seq 5 permit {zone4}"
            assert old_line in orig, "the rendered file has no such line"
            renamed = orig.replace(target, new_name).replace(f"ip prefix-list {new_name} seq 5 permit {zone4}", f"ip prefix-list {new_name} seq 5 permit 192.168.51.0/24")
            inplace = orig.replace(old_line, f"ip prefix-list {target} seq 5 permit 192.168.51.0/24")
            reseq = re.sub(
                r"(route-map \S+ permit )(\d+)(\n\s*match ip address prefix-list )" + target,
                lambda m: f"{m.group(1)}{int(m.group(2)) + 100}{m.group(3)}{new_name}",
                orig,
            ).replace(old_line, f"ip prefix-list {new_name} seq 5 permit 192.168.51.0/24")
            timer = "bgp route-map delay-timer 0\n"

            def install(text):
                hub.succeed(f"rm -f /etc/frr/frr.conf; cat > /etc/frr/frr.conf <<'PROBE_EOF'\n{text}\nPROBE_EOF")

            def plan(label):
                _, out = hub.execute(f"{frr_root}/libexec/frr/frr-reload.py --test --bindir {frr_root}/bin --confdir /etc/frr --rundir /run/frr /etc/frr/frr.conf 2>&1")
                print(f"FINDING FAB-9 frr-reload --test plan ({label}):\n{out.rstrip()}")

            def reload_once(label):
                reset_events()
                before = uptimes(hub)
                started = time.time()
                code, _ = hub.execute("systemctl reload frr")
                took = round(time.time() - started, 1)
                hub.succeed("sleep 8")
                found = events()
                after = uptimes(hub)
                shown = " | ".join(hub.succeed("vtysh -c 'show running-config' | grep -E 'prefix-list (" + target + "|" + new_name + ") ' || true").strip().splitlines())
                fact("FAB-9", f"RELOAD {label}: rc={code} in {took} s; {describe(found)}; hub accepts now {accepted()}; sessions restarted {restarted(before, after)}; running lists and matches now [{shown}]")
                return len([line for line in found if "Deleted" not in line])

            def cycle(label, text, base_text, rounds):
                total = 0
                for index in range(rounds):
                    install(text)
                    if index == 0:
                        plan(label)
                    total += reload_once(f"{label} #{index + 1} (rendered -> changed)")
                    install(base_text)
                    total += reload_once(f"{label} #{index + 1} (changed -> rendered)")
                fact("FAB-9", f"SUMMARY {label}: {total} hijack installs in {rounds * 2} reloads")

            hub.succeed("vtysh -c 'conf t' -c 'log syslog debugging' -c 'debug route-map' 2>&1 || true")
            cycle("GAP name changes with the content (today's rendering)", renamed, orig, 6)
            # one reload by hand with debug timestamps: how long the window is
            install(renamed)
            _, out = hub.execute(f"{frr_root}/libexec/frr/frr-reload.py --reload --stdout --log-level debug --bindir {frr_root}/bin --confdir /etc/frr --rundir /run/frr /etc/frr/frr.conf 2>&1")
            lines_all = out.splitlines()
            first = next((i for i, line in enumerate(lines_all) if "no match ip address" in line and "LINE" not in line), 0)
            wanted = [line[:230] for line in lines_all[max(first - 3, 0):] if "LINE" not in line]
            print("FINDING FAB-9 frr-reload debug log from the first delete on:\n" + "\n".join(wanted[:70]))
            hub.succeed("sleep 8")
            fact("FAB-9", f"the hand-run reload above: {describe(events())}")
            install(orig)
            hub.succeed("systemctl reload frr; sleep 8")

            cycle("FIX stable name, entries edited in place", inplace, orig, 2)
            cycle("FIX a new route-map sequence per list name (delete entry, add entry)", reseq, orig, 2)
            install(timer + orig)
            hub.succeed("systemctl reload frr; sleep 8")
            cycle("FIX? bgp route-map delay-timer 0", timer + renamed, timer + orig, 1)
            install(orig)
            hub.succeed("systemctl reload frr; sleep 8")

            # a full restart in place of the reload
            install(renamed)
            reset_events()
            rogue.succeed(f"systemd-run --unit=probe-ping --property=StandardOutput=file:/tmp/probe-ping $(command -v ping) -i 0.2 -c 300 -W 1 -q {stable['victim']['ipv4']}")
            started = time.time()
            hub.succeed("systemctl restart frr")
            wait_sessions([hub])
            took = round(time.time() - started, 1)
            hub.succeed("sleep 8")
            rogue.wait_until_fails("systemctl is-active probe-ping >/dev/null", timeout=120)
            loss = rogue.succeed("grep 'packet loss' /tmp/probe-ping || true").strip()
            fact("FAB-9", f"FIX a full restart of FRR with the changed file: all six sessions back after {took} s; {describe(events())}; hub accepts {accepted()}; rogue -> victim ping (300 at 0.2 s, two spines) during it: {loss}")
            victim.succeed("systemctl stop probe-flap; systemctl reload frr")
            hub.succeed("systemctl stop probe-mon")
            restore()
            wait_sessions(fabric)
        except Exception as error:
            fact("FAB-9", f"PROBE-ERROR {error!r}")
            victim.execute("systemctl stop probe-flap; systemctl reload frr")
            hub.execute("ln -sfn /etc/static/frr/frr.conf /etc/frr/frr.conf; systemctl reload frr")

    with subtest("FAB-5 a member floods host routes; maximum-prefix warning-only against a hard limit"):
        try:
            wanted_phase("FAB-5")
            wait_sessions(fabric)
            taken = {int(stable[name]["ipv4"].split(".")[2]) for name in stable}
            start = 96 if not (taken & set(range(96, 120))) else 64

            def kernel_bgp(machine):
                return int(machine.succeed("ip -4 route show proto bgp | wc -l").strip())

            def received(machine, peer):
                out = json.loads(machine.succeed("vtysh -c 'show bgp ipv4 unicast summary json'"))
                data = out.get("peers", {}).get(peer, {})
                return data.get("state"), data.get("pfxRcd")

            def flood(machine, word):
                machine.succeed(
                    "{ echo 'router bgp " + asn[machine.name] + "'; echo ' no bgp network import-check'; echo ' address-family ipv4 unicast'; "
                    "for i in $(seq 0 23); do for j in $(seq 1 250); do echo \"  " + word + " 198.18.$((" + str(start) + " + i)).$j/32\"; done; done; } > /tmp/flood.conf; vtysh -f /tmp/flood.conf >/dev/null 2>&1; true"
                )

            base_hub, base_victim = kernel_bgp(hub), kernel_bgp(victim)
            # a leaf floods: its export map is replaced by permit-all
            vty(rogue, ["route-map EVIL permit 10", "exit", f"router bgp {asn['rogue']}", "address-family ipv4 unicast", f"neighbor {hub_on_rogue4} route-map EVIL out", "exit-address-family"])
            flood(rogue, "network")
            rogue.succeed("sleep 25")
            count = len(json.loads(rogue.succeed(f"vtysh -c 'show bgp ipv4 unicast neighbors {hub_on_rogue4} advertised-routes json'")).get("advertisedRoutes", {}))
            hub.succeed("sleep 10")
            fact("FAB-5", f"a LEAF (no cluster) advertises 6000 host routes inside the loopback pool to its spine ({count} advertised): the spine accepted {received(hub, rogue_on_hub4)} from it; spine kernel BGP routes {base_hub} -> {kernel_bgp(hub)}")
            flood(rogue, "no network")
            rogue.succeed("systemctl reload frr; sleep 5")
            wait_sessions([rogue, hub])

            # a spine floods: its export maps already permit the whole pool as host routes
            times_hub, times_victim = uptimes(hub), uptimes(victim)
            flood(hub2, "network")
            reached = seconds_until(hub, f"test $(ip -4 route show proto bgp | wc -l) -ge {base_hub + 5000}", limit=180)
            hub.succeed("sleep 10")
            log_lines = hub.succeed("journalctl -b --no-pager | grep -i -E 'MAXPFX|maximum.prefix|exceed' | tail -n 2 || true").strip()
            fact("FAB-5", f"a SPINE advertises 6000 host routes inside the loopback pool with its own rendered export maps: hub accepted {received(hub, hub2_on_hub4)} from it and its kernel holds {kernel_bgp(hub)} BGP routes (was {base_hub}) after {reached} s; the leaf victim accepted {received(victim, hub2_on_victim4)} and holds {kernel_bgp(victim)} (was {base_victim}); sessions restarted on hub {restarted(times_hub, uptimes(hub))}, victim {restarted(times_victim, uptimes(victim))}; log: [{log_lines}]")

            # the fix: a hard limit with a restart timer, on every honest peer of the flooder
            limit = 16
            for machine, peer in [(hub, hub2_on_hub4), (victim, hub2_on_victim4), (rogue, hub2_on_rogue4)]:
                vty(machine, [f"router bgp {asn[machine.name]}", "address-family ipv4 unicast", f"neighbor {peer} maximum-prefix {limit} restart 1", "exit-address-family"])
            times_hub, times_victim = uptimes(hub), uptimes(victim)
            rogue.succeed(f"systemd-run --unit=probe-ping5 --property=StandardOutput=file:/tmp/probe-ping5 $(command -v ping) -i 0.2 -c 750 -W 1 -q {stable['victim']['ipv4']}")
            down = seconds_until(hub, f"test $(ip -4 route show proto bgp | wc -l) -le {base_hub + limit}", limit=60)
            states, peak, flaps, previous = [], 0, 0, ""
            started = time.time()
            while time.time() - started < 150:
                state, pfx = received(hub, hub2_on_hub4)
                routes_now = kernel_bgp(hub)
                peak = max(peak, routes_now)
                if state != previous:
                    states.append(f"{round(time.time() - started)}s:{state}/{pfx}")
                    if state == "Established":
                        flaps += 1
                    previous = state
                time.sleep(2)
            rogue.wait_until_fails("systemctl is-active probe-ping5 >/dev/null", timeout=60)
            loss = rogue.succeed("grep 'packet loss' /tmp/probe-ping5 || true").strip()
            others_hub = [peer for peer in restarted(times_hub, uptimes(hub)) if peer != hub2_on_hub4]
            others_victim = [peer for peer in restarted(times_victim, uptimes(victim)) if peer != hub2_on_victim4]
            log_lines = hub.succeed("journalctl -b --no-pager | grep -i -E 'MAXPFX|maximum.prefix|exceed' | tail -n 2 || true").strip()
            fact("FAB-5", f"FIX 'maximum-prefix {limit} restart 1' on the honest peers while the spine keeps flooding: the flood left hub's kernel {down} s after the limit was set; 150 s watch of hub's IPv4 session with the flooder: {states}; times it came up again: {flaps}; most BGP routes in hub's kernel during the watch: {peak} (honest baseline {base_hub}); OTHER sessions restarted: hub {others_hub}, victim {others_victim}; honest traffic rogue -> victim during the watch: {loss}; log: [{log_lines}]")
            v6_state = json.loads(hub.succeed("vtysh -c 'show bgp ipv6 unicast summary json'")).get("peers", {})
            fact("FAB-5", f"FIX side effect: the IPv6 session to the same flooder is a separate session: {[(peer, data.get('state'), data.get('pfxRcd')) for peer, data in v6_state.items()]}")
            flood(hub2, "no network")
            back = seconds_until(hub, f"vtysh -c 'show bgp ipv4 unicast summary json' | grep -A12 '\"{hub2_on_hub4}\"' | grep '\"state\":\"Established\"'", limit=200, interval=1)
            hub.succeed("sleep 5")
            fact("FAB-5", f"FIX recovery: {back} s after the flood stopped the session is Established again: {received(hub, hub2_on_hub4)}; hub kernel BGP routes {kernel_bgp(hub)} (baseline {base_hub}); ping hub -> hub2 fabric address rc={hub.execute('ping -c 2 -W 2 ' + stable['hub2']['ipv4'])[0]}")
            for machine in fabric:
                machine.succeed("systemctl reload frr")
            hub.succeed("sleep 8")
            wait_sessions(fabric)
        except Exception as error:
            fact("FAB-5", f"PROBE-ERROR {error!r}")
            for machine in fabric:
                machine.execute("systemctl reload frr")

    with subtest("FAB-11 reverse-path filtering and ECMP on a leaf"):
        try:
            wanted_phase("FAB-11")
            wait_sessions(fabric)
            chain = victim.succeed("nft list chain inet nixos-fw rpfilter 2>&1 || true")
            sysctls = victim.succeed(f"sysctl net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter net.ipv4.conf.{victim_hub}.rp_filter net.ipv4.conf.eth1.rp_filter").replace("\n", "; ")
            fact("FAB-11", f"as rendered on a non-kube leaf: rpfilter chain [{' | '.join(line.strip() for line in chain.splitlines() if 'fib' in line or 'policy' in line)}]; {sysctls}")
            victim.succeed("nft 'add rule inet nixos-fw rpfilter counter comment \"probe-rpf-drop\"'")
            me, peer = stable["victim"]["ipv4"], stable["rogue"]["ipv4"]

            def mode(strict):
                handle = victim.succeed("nft -a list chain inet nixos-fw rpfilter | awk '/fib saddr/ {print $NF}'").strip()
                expr = "fib saddr . mark . iif oif exists accept" if strict else "fib saddr . mark oif exists accept"
                victim.succeed(f"nft replace rule inet nixos-fw rpfilter handle {handle} {expr}")

            def force(machine, target, via, dev, src):
                machine.succeed(f"ip route replace {target}/32 via {via} dev {dev} src {src} metric 5")

            def unforce(machine, target):
                machine.execute(f"ip route del {target}/32 metric 5")

            def trial(label):
                before = drops(victim, "inet nixos-fw", "probe-rpf-drop")
                code, out = rogue.execute(f"ping -c 5 -i 0.3 -W 1 -I {peer} {me} 2>&1")
                after = drops(victim, "inet nixos-fw", "probe-rpf-drop")
                back = " ".join(victim.succeed(f"ip route get {peer}").split())
                fact("FAB-11", f"{label}: ping rc={code} [{last_line(out)}]; victim rpfilter drops +{after - before}; victim's route back [{back}]")

            trial("loose (as rendered), ECMP both spines")
            mode(True)
            force(rogue, me, hub_on_rogue4, rogue_hub, peer)
            trial("STRICT, victim has ECMP over both spines, the sender uses hub only")
            force(rogue, me, hub2_on_rogue4, rogue_hub2, peer)
            trial("STRICT, victim has ECMP over both spines, the sender uses hub2 only")
            force(victim, peer, hub2_on_victim4, victim_hub2, me)
            force(rogue, me, hub_on_rogue4, rogue_hub, peer)
            trial("STRICT, victim's one best path is hub2 (maximumPaths = 1 or half-converged), the sender uses hub")
            mode(False)
            trial("CONTROL loose, the same asymmetric paths")
            mode(True)
            unforce(victim, peer)
            unforce(rogue, me)
            # a spine session of the victim goes away (the link stays)
            vty(victim, [f"router bgp {asn['victim']}", f"neighbor {hub2_on_victim4} shutdown"])
            victim.succeed("sleep 12")
            force(rogue, me, hub2_on_rogue4, rogue_hub2, peer)
            trial("STRICT, victim's IPv4 session to hub2 is shut down, the sender still uses hub2 (hub2 relays by hub)")
            unforce(rogue, me)
            trial("STRICT, victim's IPv4 session to hub2 is shut down, the sender follows BGP")
            vty(victim, [f"router bgp {asn['victim']}", f"no neighbor {hub2_on_victim4} shutdown"])
            wait_sessions([victim])
            # the fix candidate: the link's source set is the check, the reverse path is not asked on fabric links
            victim.succeed("nft 'add rule inet nixos-fw rpfilter-allow iifname { \"" + victim_hub + "\", \"" + victim_hub2 + "\" } accept'")
            force(victim, peer, hub2_on_victim4, victim_hub2, me)
            force(rogue, me, hub_on_rogue4, rogue_hub, peer)
            trial("FIX strict elsewhere, fabric links exempt (their source sets judge), asymmetric paths")
            unforce(victim, peer)
            unforce(rogue, me)
            hub.succeed("ip addr add 203.0.113.9/32 dev lo")
            before_guard = drops(victim, guard, "source outside its contract")
            before_wg = int(victim.succeed(f"cat /sys/class/net/{victim_hub}/statistics/rx_errors").strip())
            capture(victim, "cap-fab11", victim_hub, "in", "src host 203.0.113.9")
            hub.execute(f"ip route replace {me}/32 via {victim_on_hub4} dev {hub_victim} src 203.0.113.9 metric 5; ping -c 3 -W 1 -I 203.0.113.9 {me}")
            arrived = captured(victim, "cap-fab11")
            after_guard = drops(victim, guard, "source outside its contract")
            after_wg = int(victim.succeed(f"cat /sys/class/net/{victim_hub}/statistics/rx_errors").strip())
            hub.execute(f"ip route del {me}/32 metric 5; ip addr del 203.0.113.9/32 dev lo")
            fact("FAB-11", f"FIX control, with fabric links exempt from the reverse-path check a rooted spine sends a source outside the link's contract (203.0.113.9): WireGuard rx_errors +{after_wg - before_wg}, guard 'source outside its contract' +{after_guard - before_guard}, packets past WireGuard {len(arrived)}")
            victim.succeed("systemctl reload nftables")
        except Exception as error:
            fact("FAB-11", f"PROBE-ERROR {error!r}")
            victim.execute("systemctl reload nftables")

    with subtest("FAB-1 fail closed covers the pools only: a fabric origin follows the default route"):
        try:
            wanted_phase("FAB-1")
            wait_sessions(fabric)
            gw, host = "192.168.50.1", "192.168.50.2"
            victim.succeed("ip netns add zh && ip link add zone0 type veth peer name zh0 && ip link set zh0 netns zh")
            victim.succeed(f"ip addr add {gw}/24 dev zone0 && ip link set zone0 up && sysctl -w net.ipv4.ip_forward=1")
            victim.succeed(f"ip netns exec zh ip addr add {host}/24 dev zh0 && ip netns exec zh ip link set zh0 up && ip netns exec zh ip link set lo up && ip netns exec zh ip route add default via {gw}")
            rogue.wait_until_succeeds(f"ping -c 2 -W 2 {host}", timeout=120)
            rendered = rogue.succeed("ip route show type unreachable; ip -6 route show type unreachable").strip().splitlines()
            egress = [line.strip() for line in rogue.succeed(f"nft list chain {guard} egress").splitlines() if "daddr" in line]
            sets = {name: nets(nft_elements(rogue, name)) for name in ["fabric4", "fabric6"]}
            fact("FAB-1", f"as rendered on the leaf rogue: unreachable routes {rendered}; egress rules {egress}; sets {sets}; the origin {zone4} it consumes is in none of them")
            # the LAN offers a default route, and the gateway holds the origin's address
            rogue.succeed(f"ip route add default via {outsider_ip}")
            outsider.succeed(f"ip addr add {host}/32 dev lo")

            def attempt(label, target=host):
                route = " ".join(rogue.succeed(f"ip route get {target} 2>&1 || true").split())
                capture(outsider, "cap-fab1", "eth1", "in", f"icmp and dst host {target}")
                code, out = rogue.execute(f"ping -c 3 -W 1 {target} 2>&1")
                leaked = [line for line in captured(outsider, "cap-fab1") if "echo request" in line]
                fact("FAB-1", f"{label}: route [{route}]; ping rc={code} [{last_line(out)}]; echo requests seen on the LAN gateway: {len(leaked)}")

            attempt("CONTROL BGP up, a LAN default route present: the origin host is reached by the fabric")
            rogue.succeed(f"ip link set {rogue_hub} down; ip link set {rogue_hub2} down")
            rogue.wait_until_fails(f"ip route show {zone4} | grep via >/dev/null", timeout=30)
            attempt("GAP BGP down (links down): the origin host's address")
            attempt("CONTROL BGP down: a fabric pool address (the unreachable aggregates of today)", stable["victim"]["ipv4"])
            rogue.succeed(f"ip route add unreachable {zone4} metric 4294967000")
            attempt("FIX layer 1, an unreachable aggregate for the origin")
            rogue.succeed(f"ip route del unreachable {zone4} metric 4294967000")
            rogue.succeed("nft 'add rule " + guard + " egress ip daddr " + zone4 + " counter drop comment \"probe-origin-egress\"'")
            attempt("FIX layer 2 alone, the origin in the egress guard")
            fact("FAB-1", f"FIX layer 2 drops counted: {drops(rogue, guard, 'probe-origin-egress')}")
            rogue.succeed(f"ip route add unreachable {zone4} metric 4294967000")
            rogue.succeed("systemctl restart ifstate.service")
            wait_sessions([rogue])
            rogue.wait_until_succeeds(f"ip route show {zone4} | grep via >/dev/null", timeout=120)
            survived = rogue.succeed("ip route show type unreachable; ip route show default").strip().splitlines()
            fact("FAB-1", f"after 'systemctl restart ifstate' the hand-added routes that are left: {survived}")
            rogue.succeed(f"ip route replace unreachable {zone4} metric 4294967000; ip route replace default via {outsider_ip}")
            both = rogue.succeed(f"ip route show {zone4}; ip route show type unreachable").strip().splitlines()
            kept = "probe-origin-egress" in rogue.succeed(f"nft list chain {guard} egress")
            attempt(f"FIX control, BGP up again with both layers in place (routes {both}; probe egress rule still loaded: {kept}): BGP's route wins")
            # the owner of the origin: the same two layers on the victim
            code, out = victim.execute(f"ping -c 2 -W 1 {host} 2>&1")
            fact("FAB-1", f"owner control before: victim -> its own origin host rc={code} [{last_line(out)}]")
            victim.succeed(f"ip route add unreachable {zone4} metric 4294967000")
            victim.succeed("nft 'add rule " + guard + " egress ip daddr " + zone4 + " counter drop comment \"probe-origin-egress\"'")
            code, out = victim.execute(f"ping -c 2 -W 1 {host} 2>&1")
            code_far, out_far = rogue.execute(f"ping -c 2 -W 1 {host} 2>&1")
            fact("FAB-1", f"FIX side effect on the OWNER of the origin (unreachable aggregate and egress drop, as on every member): victim -> its origin host rc={code} [{last_line(out)}]; rogue -> the host through the victim rc={code_far} [{last_line(out_far)}]; egress drops {drops(victim, guard, 'probe-origin-egress')}")
            victim.succeed("nft 'insert rule " + guard + " egress oifname \"zone0\" accept'")
            code, out = victim.execute(f"ping -c 2 -W 1 {host} 2>&1")
            code_far, out_far = rogue.execute(f"ping -c 2 -W 1 {host} 2>&1")
            fact("FAB-1", f"FIX with the declared inside link accepted in egress on the owner: victim -> host rc={code} [{last_line(out)}]; rogue -> host rc={code_far} [{last_line(out_far)}]")
            outsider.succeed(f"ip addr del {host}/32 dev lo")
        except Exception as error:
            fact("FAB-1", f"PROBE-ERROR {error!r}")

    print("PROBE_FABRIC_A_OK")
  '';
}
