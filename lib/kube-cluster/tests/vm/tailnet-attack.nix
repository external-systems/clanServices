# What an attacker of the tailnet's public path uses, and how a suite sees
# what became of a packet.
{
  # forge <device> <packet>: send a packet with every header as written
  module = {pkgs, ...}: {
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

  script = ''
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
  '';
}
