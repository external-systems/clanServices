# headscale-relays: two relays, and what happens when one is lost
# (specs/headscale.md §8 and §12, D267 and D270).
#
#   server   Headscale
#   r1       region 900, on its node addresses only; a web server has 443
#            on a second ("floating") address
#   r2       region 901, on every address
#   a, b     clients
#
# The machines get their addresses in the order of their names: a 1, b 2,
# r1 3, r2 4, server 5.
_: let
  certs = pkgs:
    pkgs.runCommand "headscale-relays-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=server' \
        -addext "subjectAltName=DNS:server,DNS:r1,DNS:r2"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/var/lib/headscale-test/authkey";
  tls = {
    mode = "files";
    certFile = "/etc/headscale-test/cert.pem";
    keyFile = "/etc/headscale-test/key.pem";
  };
  r1 = {
    ipv4 = "192.168.1.3";
    ipv6 = "2001:db8:1::3";
  };
  floating = {
    ipv4 = "192.168.1.100";
    ipv6 = "2001:db8:1::100";
  };
in {
  name = "headscale-relays";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        server = {};
        r1 = {};
        r2 = {};
        a = {};
        b = {};
      };
      instances.tailnet = {
        module.name = "headscale";
        module.input = "self";
        roles = {
          server.machines.server.settings = {
            serverUrl = "https://server";
            baseDomain = "tail.test";
            overrideLocalDns = false;
            inherit tls;
          };
          relay = {
            settings = {inherit tls;};
            machines = {
              r1.settings = {
                hostname = "r1";
                region = 900;
                listen = r1;
              };
              r2.settings = {
                hostname = "r2";
                region = 901;
              };
            };
          };
          client = {
            settings.authKeyFile = keyFile;
            machines = {
              a = {};
              b = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    holder = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment = {
        systemPackages = [pkgs.jq];
        etc = {
          "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
          "headscale-test/key.pem".source = "${certs pkgs}/key.pem";
        };
      };
    };
    # Tailscale's STUN server answers Tailscale's request only: it names
    # its software and carries a checksum (tailscale.com/net/stun)
    stun = pkgs:
      pkgs.writers.writePython3Bin "stun" {} ''
        import binascii
        import os
        import socket
        import struct
        import sys

        family = socket.AF_INET6 if ":" in sys.argv[1] else socket.AF_INET
        cookie = bytes.fromhex("2112a442")
        name = struct.pack("!HH", 0x8022, 8) + b"tailnode"
        head = struct.pack("!HH", 1, len(name) + 8) + cookie + os.urandom(12)
        check = binascii.crc32(head + name) ^ 0x5354554E
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.settimeout(3)
            sock.connect((sys.argv[1], 3478))
            sock.send(head + name + struct.pack("!HHI", 0x8028, 4, check))
            reply = sock.recv(1500)
        sys.exit(0 if reply[:2] == b"\x01\x01" and reply[8:20] == head[8:20] else 1)
      '';
    client = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq pkgs.curl pkgs.iptables (stun pkgs)];
      networking.firewall.allowedTCPPorts = [8000];
      systemd.services.web = {
        wantedBy = ["multi-user.target"];
        script = "exec ${pkgs.python3}/bin/python3 -m http.server --bind :: 8000";
      };
    };
  in {
    server.imports = [holder];
    r2.imports = [holder];
    r1 = {pkgs, ...}: {
      imports = [holder];
      systemd.services = let
        web = address: {
          wantedBy = ["multi-user.target"];
          after = ["network-online.target"];
          wants = ["network-online.target"];
          path = [pkgs.iproute2];
          preStart = "ip address replace ${address} dev eth1 nodad";
          script = "cd ${pkgs.writeTextDir "index.html" "floating"} && exec ${pkgs.python3}/bin/python3 -m http.server --bind ${address} 443";
        };
      in {
        web4 = web floating.ipv4;
        web6 = web floating.ipv6;
      };
    };
    a.imports = [client];
    b.imports = [client];
  };

  testScript = ''
    start_all()

    NODE = ["${r1.ipv4}", "${r1.ipv6}"]
    FLOATING = ["${floating.ipv4}", "${floating.ipv6}"]
    R2 = ["192.168.1.4", "2001:db8:1::4"]
    at = {}

    def url(address):
        return f"[{address}]" if ":" in address else address

    def block(machine, addresses):
        for address in addresses:
            tool = "ip6tables" if ":" in address else "iptables"
            machine.succeed(f"{tool} -I OUTPUT -d {address} ! -o tailscale0 -j REJECT")

    def unblock(machine, addresses):
        for address in addresses:
            tool = "ip6tables" if ":" in address else "iptables"
            machine.succeed(f"{tool} -D OUTPUT -d {address} ! -o tailscale0 -j REJECT")

    def home(machine, relay, timeout=90):
        machine.wait_until_succeeds(f"tailscale status --json | jq -e '.Self.Relay == \"{relay}\"'", timeout=timeout)

    def ping(machine, peer):
        return machine.execute(f"tailscale ping -c 1 --timeout 3s {at[peer.name][0]} 2>&1")[1].strip()

    def through(machine, peer, relay):
        machine.wait_until_succeeds(f"(tailscale ping -c 1 --timeout 3s {at[peer.name][0]} 2>&1 || true) | grep -F 'DERP({relay})'", timeout=90)
        return ping(machine, peer)

    def reaches(machine, peer, timeout=90):
        for address in at[peer.name]:
            machine.wait_until_succeeds(f"curl -sf --max-time 4 -o /dev/null http://{url(address)}:8000/", timeout=timeout)
        return True

    def stun(machine, address):
        return machine.execute(f"stun {address}")[0] == 0

    r1.wait_for_unit("headscale-tailnet-relay-ipv4.service")
    r1.wait_for_unit("headscale-tailnet-relay-ipv6.service")
    r1.wait_for_unit("web4.service")
    r1.wait_for_unit("web6.service")
    r2.wait_for_unit("headscale-tailnet-relay.service")
    server.wait_for_unit("headscale-tailnet-users.service")

    with subtest("one port, two owners"):
        for address in NODE:
            a.wait_until_succeeds(f"curl -sf --max-time 4 --connect-to ::{url(address)}: https://r1/derp/probe", timeout=30)
        for address in FLOATING:
            a.wait_until_succeeds(f"curl -sf --max-time 4 http://{url(address)}:443/ | grep -x floating", timeout=30)
        fact("HR01 the relay has 443 on the node addresses and a web server on the others", True, "both families")
        control("HR02 STUN answers on the node addresses", all(stun(a, address) for address in NODE), str(NODE))
        verdict("HR02 STUN does not answer on the other addresses", not any(stun(a, address) for address in FLOATING), str(FLOATING))
        derp = [a.execute(f"curl -sf --max-time 4 --connect-to ::{url(address)}: https://r1/derp/probe")[0] for address in FLOATING]
        verdict("HR02 the relay does not answer there either", all(rc != 0 for rc in derp), str(derp))

    # a sees r1 by IPv4 only, b by IPv6 only; neither sees r2 or the other
    direct = {"a": ["192.168.1.2", "2001:db8:1::2"], "b": ["192.168.1.1", "2001:db8:1::1"]}
    for machine, family in [(a, NODE[1]), (b, NODE[0])]:
        block(machine, [family] + R2 + direct[machine.name])
    key = server.succeed("headscale auth keys create tailnet --reusable --expiry 24h").strip()
    for machine in [a, b]:
        machine.succeed(f"mkdir -p /var/lib/headscale-test && printf %s '{key}' > ${keyFile} && sync")
        machine.succeed("systemctl restart --no-block tailscaled-autoconnect.service")
    for machine in [a, b]:
        machine.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        at[machine.name] = machine.succeed("tailscale ip").split()

    with subtest("one relay to its clients"):
        home(a, "r1")
        home(b, "r1")
        path = through(a, b, "r1")
        fact("HR03 a client on IPv4 and one on IPv6 talk through the two processes", reaches(a, b) and reaches(b, a), path)

    with subtest("a relay is lost, Headscale runs"):
        for machine, family in [(a, NODE[1]), (b, NODE[0])]:
            unblock(machine, [family] + R2)
        r1.crash()
        home(a, "r2")
        home(b, "r2")
        path = through(a, b, "r2")
        fact("HR04 the clients move to the other relay", reaches(a, b) and reaches(b, a), path)

    with subtest("a relay and Headscale are lost, and a node reboots"):
        # both sit on r2 now; r1 is back, and the way between them is open
        r1.start()
        r1.wait_for_unit("headscale-tailnet-relay-ipv4.service")
        r1.wait_for_unit("headscale-tailnet-relay-ipv6.service")
        unblock(b, direct["b"])
        a.succeed("sync")
        server.crash()
        r2.crash()
        a.shutdown()
        a.start()
        a.wait_for_unit("multi-user.target")
        a.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=60)

        def connected():
            return a.execute(f"for i in $(seq 8); do curl -sf --max-time 4 -o /dev/null http://{at['b'][0]}:8000/ && exit 0; sleep 1; done; exit 1")[0] == 0

        # A server that vanishes is noticed after two minutes. Until then b
        # still moves to r1, and a cannot learn it: it looks for b on r2.
        home(b, "r1", 120)
        print(f"HR05 meanwhile, with the other relay up: {'connected' if connected() else 'cut off'}")
        # b keeps its old connection to r2 for a while, and a short loss
        # ends by itself. The case here is the long one.
        b.wait_until_succeeds("journalctl -b -u tailscaled | grep -F 'closing connection to derp-901 (idle)'", timeout=300)
        r2.start()
        r2.wait_for_unit("headscale-tailnet-relay.service")
        b.succeed(f"systemd-run --unit=sender -- bash -c 'while :; do curl -s --max-time 4 -o /dev/null http://{at['a'][0]}:8000/; sleep 1; done'")
        b.sleep(30)
        control("HR05 the relay's return alone does not join them, also when both send", not connected(), "cut off")
        server.start()
        server.wait_for_unit("headscale-tailnet-users.service")
        fact("HR05 Headscale's return joins them again", reaches(a, b, 180) and reaches(b, a, 180), "both ways, both families")

    hostile_finish()
    print("HEADSCALE_RELAYS_OK")
  '';
}
