# <distro>-tailnet-entry-hostile: the public path of a cluster on the
# tailnet under attack (specs/tailnet-services.md §8). WireGuard proves who
# sent a tunnelled packet, and nothing proves what is in it.
#
#   gate     the entry, later one that turns bad
#   beta     a worker that turns bad
#   guest    on the tailnet, no member of the cluster
#   client   on the underlay only: the public, and forged packets
{
  lib,
  distro,
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta"];
    guests = ["guest"];
  };
  inherit (base) vip4 vip6;
  # forge <device> <packet>: send a packet with every header as written
  forge = {pkgs, ...}: {
    environment.systemPackages = [
      pkgs.tcpdump
      (pkgs.writers.writePython3Bin "forge" {
          libraries = [pkgs.python3Packages.scapy];
          flakeIgnore = ["E501"];
        } ''
          import socket
          import sys
          from scapy.all import IP, TCP, IPv6, raw


          def header(source, target, **more):
              return IPv6(src=source, dst=target, **more) if ":" in target else IP(src=source, dst=target, **more)


          device, source, target, port, flags, *outer = sys.argv[1:]
          inner = header(source, target) / TCP(sport=4444, dport=int(port), flags=flags)
          packet = header(*outer) / inner if outer else inner
          reached = outer[1] if outer else target
          family = socket.AF_INET6 if ":" in reached else socket.AF_INET
          link = socket.socket(family, socket.SOCK_RAW, socket.IPPROTO_RAW)
          link.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, device.encode())
          # its own routes (table 999): the machine's other packets, WireGuard's
          # too, keep theirs
          link.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, 0x57)
          for _ in range(3):
              link.sendto(raw(packet), (reached, 0))
        '')
    ];
  };
in {
  inherit (base) clan;
  nodes = base.nodes // lib.genAttrs ["beta" "gate" "guest" "client"] (name: {imports = [base.nodes.${name} forge];});

  testScript =
    base.script
    + ''
      VIPS = ["${vip4}", "${vip6}"]
      own = {"${vip4}": client4, "${vip6}": client6}
      lan = {name: machine.succeed("ip -j addr show dev eth1 | jq -r '.[0].addr_info[] | select(.scope == \"global\") | .local'").split() for name, machine in [("alpha", alpha), ("gate", gate)]}
      lan6 = {name: next(ip for ip in addresses if ":" in ip) for name, addresses in lan.items()}
      at["guest"] = join(guest, head.succeed("headscale auth keys create tailnet --expiry 1h").strip())

      def route(machine, target, way):
          """A route of the attacker's own, to one address."""
          flag, bits = ("-6", 128) if ":" in target else ("-4", 32)
          machine.succeed(f"ip {flag} route replace {target}/{bits} {way}")

      def forged_route(machine, target, way):
          """The same, for forged packets only."""
          flag = "-6" if ":" in target else "-4"
          machine.succeed(f"ip {flag} rule show | grep -q 'lookup 999' || ip {flag} rule add pref 1 fwmark 0x57 lookup 999; ip {flag} route replace {target} {way} table 999")

      def seen_by(machine, what, action, device="any"):
          """The packets a machine sees while `action` runs."""
          machine.succeed(f"rm -f /tmp/seen; systemd-run --unit=seen --collect -- $(command -v tcpdump) -lnni {device} -w /tmp/seen '{what}'; sleep 2")
          action()
          machine.succeed("sleep 2; systemctl stop seen")
          return machine.succeed("tcpdump -nnr /tmp/seen 2>/dev/null | cut -c1-150").splitlines()

      def entry_drops(machine, word):
          """What the rules of the entry's table dropped, by a word of the rule."""
          rules = machine.succeed("nft list table inet public-entry").splitlines()
          return sum(int(line.split("counter packets ")[1].split()[0]) for line in rules if "counter packets" in line and word in line)

      def filtered(machine, device):
          lines = [line.split() for line in machine.succeed("clan-source-filter hits").splitlines()]
          return sum(int(words[1]) for words in lines if words[0] == device)

      with subtest("the public path works"):
          ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
          alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
          for vip in VIPS:
              host = f"[{vip}]" if ":" in vip else vip
              client.wait_until_succeeds(f"curl -s -m 3 http://{host}/cgi-bin/ip", timeout=120)
              control(f"EH00 the client reaches {vip}", client.execute(f"curl -s -m 5 http://{host}/cgi-bin/ip")[0] == 0, "open")

      with subtest("the public asks for more than the public addresses"):
          for index, bits in [(1, 32), (2, 128)]:
              pod, node = web["alpha"][index], at["alpha"][index - 1]
              via = gate4 if index == 1 else gate6
              for target, port in [(pod, 8080), (node, 6443), (node, 10250)]:
                  route(client, target, f"via {via} dev eth1")
                  arrived = seen_by(gate, f"dst host {target} and tcp dst port {port}", lambda: verdict(f"EH01 the public does not reach {target} port {port} through the entry", not opens(client, target, port), "closed"), "eth1")
                  control(f"EH01 the entry was asked for {target} port {port}", len(arrived) > 0, f"{arrived[:1]}")
          for port in [22, 179, 3784]:
              verdict(f"EH01 the public does not reach the entry's port {port}", not opens(client, gate4, port) and not opens(client, gate6, port), "closed")

      with subtest("tunnelled packets from the underlay"):
          for vip in VIPS:
              inner = f"{own[vip]} {vip} 80 S"
              before = entry_drops(alpha, "from outside the tailnet")
              got = seen_by(alpha, f"src host {vip}", lambda: client.succeed(f"forge eth1 {inner} {client6} {lan6['alpha']}"))
              after = entry_drops(alpha, "from outside the tailnet")
              control(f"EH02 a tunnelled packet to {vip} arrives on the uplink and is counted", after > before, f"{before} -> {after}")
              verdict(f"EH02 and nobody answers it ({vip})", got == [], f"{got[:2]}")
              # with the entry's own tailnet address as its sender
              forged_route(client, at["alpha"][1], f"via {lan6['alpha']} dev eth1")
              arrived = []
              got = seen_by(alpha, f"src host {vip}", lambda: arrived.extend(seen_by(client, f"ip6 dst host {at['alpha'][1]}", lambda: client.succeed(f"forge eth1 {inner} {at['gate'][1]} {at['alpha'][1]}"), "eth1")))
              control(f"EH02 the forged packet leaves ({vip})", len(arrived) > 0, f"{arrived[:1]}")
              verdict(f"EH02 a forged entry on the underlay is not answered ({vip})", got == [], f"{got[:2]}")

      with subtest("a tailnet machine that is no entry"):
          for vip in VIPS:
              sent = []
              got = seen_by(alpha, f"src host {vip} or (ip6 src host {at['guest'][1]})", lambda: sent.extend(seen_by(guest, f"ip6 dst host {at['alpha'][1]}", lambda: guest.succeed(f"forge tailscale0 {own[vip]} {vip} 80 S {at['guest'][1]} {at['alpha'][1]}"), "tailscale0")))
              control(f"EH03 the guest sends a tunnelled packet to {vip}", len(sent) > 0, f"{sent[:1]}")
              verdict(f"EH03 the node neither sees nor answers it ({vip})", got == [], f"{got[:2]}")
          for name in ["gate", "alpha"]:
              verdict(f"EH03 the guest opens no BGP session to {name}", not opens(guest, at[name][1], 179) and not opens(guest, at[name][0], 179), "closed")

      with subtest("an entry that turns bad"):
          for index, vip in [(1, VIPS[0]), (2, VIPS[1])]:
              way = f"via {'inet6 ' if index == 1 else ""}{at['alpha'][1]} dev pe0 onlink"
              answers = seen_by(client, f"src host {vip}", lambda: gate.succeed(f"forge pe0 {own[vip]} {vip} 80 S"), "eth1")
              control(f"EH04 the entry's own packet to {vip} is answered", len(answers) > 0, f"{answers[:1]}")
              for target, port in [(web["alpha"][index], 8080), (at["alpha"][index - 1], 10250), (at["alpha"][index - 1], 6443), (web["beta"][index], 8080)]:
                  forged_route(gate, target, way)
                  before = filtered(alpha, "pr0")
                  got = seen_by(alpha, f"src host {target} and tcp src port {port} and dst host {own[vip]}", lambda: gate.succeed(f"forge pe0 {own[vip]} {target} {port} S"))
                  after = filtered(alpha, "pr0")
                  control(f"EH04 the tunnelled packet to {target} port {port} arrives and is counted", after > before, f"{before} -> {after}")
                  verdict(f"EH04 {target} port {port} is out of an entry's reach", got == [], f"{got[:2]}")

      with subtest("a worker that turns bad: what it sends"):
          for index, vip in [(1, VIPS[0]), (2, VIPS[1])]:
              forged_route(beta, own[vip], "dev pr0")
              got = seen_by(client, f"src host {vip} and tcp dst port 7777", lambda: beta.succeed(f"forge pr0 {vip} {own[vip]} 7777 A"), "eth1")
              control(f"EH05 a reply from {vip} reaches the client", len(got) > 0, f"{got[:1]}")
              stranger = "198.51.100.7" if index == 1 else "2001:db8:bad::7"
              for source in [stranger, web["beta"][index], at["beta"][index - 1]]:
                  before = entry_drops(gate, "no reply of a public address")
                  got = seen_by(client, f"src host {source}", lambda: beta.succeed(f"forge pr0 {source} {own[vip]} 7777 A"), "eth1")
                  after = entry_drops(gate, "no reply of a public address")
                  control(f"EH05 the packet from {source} arrives at the entry and is counted", after > before, f"{before} -> {after}")
                  verdict(f"EH05 the entry sends nothing out from {source}", got == [], f"{got[:2]}")
              # at the entry itself, and through it into the tailnet
              for target, name in [(gate4 if index == 1 else gate6, "the entry"), (at["gate"][index - 1], "the entry's tailnet address")]:
                  forged_route(beta, target, "dev pr0")
                  before = entry_drops(gate, "no reply of a public address")
                  got = seen_by(gate, f"src host {target} and dst host {vip}", lambda: beta.succeed(f"forge pr0 {vip} {target} 22 S"))
                  after = entry_drops(gate, "no reply of a public address")
                  control(f"EH05 the packet to {name} arrives and is counted ({vip})", after > before, f"{before} -> {after}")
                  verdict(f"EH05 {name} does not answer the tunnel ({vip})", got == [], f"{got[:2]}")
              target = at["guest"][index - 1]
              forged_route(beta, target, "dev pr0")
              arrived = []
              got = seen_by(guest, f"src host {vip}", lambda: arrived.extend(seen_by(gate, f"src host {vip} and dst host {target}", lambda: beta.succeed(f"forge pr0 {vip} {target} 22 S"), "pe0")))
              control(f"EH05 the packet to a tailnet machine reaches the entry ({vip})", len(arrived) > 0, f"{arrived[:1]}")
              verdict(f"EH05 the entry passes nothing on into the tailnet ({vip})", got == [], f"{got[:2]}")

      with subtest("a worker that turns bad: what it announces"):
          beta.succeed("ip route add blackhole 198.51.100.7/32; ip -6 route add blackhole 2001:db8:bad::7/128")
          bgp = " ".join(f"-c '{line}'" for line in [
              "configure terminal", "router bgp 4209999001", "no bgp network import-check",
              "address-family ipv4 unicast", "network 198.51.100.7/32", "no neighbor ENTRIES route-map TO-ENTRY out", "exit-address-family",
              "address-family ipv6 unicast", "network 2001:db8:bad::7/128", "no neighbor ENTRIES route-map TO-ENTRY out", "exit-address-family",
          ])
          beta.succeed(f"vtysh {bgp}")
          beta.sleep(10)
          for family, stranger, vip in [("ipv4", "198.51.100.7", VIPS[0]), ("ipv6", "2001:db8:bad::7", VIPS[1])]:
              told = beta.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {at['gate'][1]} advertised-routes'")
              control(f"EH06 the worker announces {stranger}", stranger in told, told[-300:])
              taken = gate.succeed(f"vtysh -c 'show bgp {family} unicast'; ip route show table all; ip -6 route show table all")
              verdict(f"EH06 the entry does not take {stranger}", stranger not in taken, "no route")
              control(f"EH06 it still has the public address {vip}", vip in taken, "routed")
              verdict(f"EH06 the entry's own default route stays ({family})", not [line for line in taken.splitlines() if line.startswith("default") and "pe0" in line], "no default over the tunnel")

      with subtest("after it all"):
          for vip in VIPS:
              host = f"[{vip}]" if ":" in vip else vip
              fact(f"EH07 the client still reaches {vip}", client.execute(f"curl -s -m 5 http://{host}/cgi-bin/ip")[0] == 0, "open")

      hostile_finish()
      print("TAILNET_ENTRY_HOSTILE_OK")
    '';
}
