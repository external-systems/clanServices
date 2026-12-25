# ingress-l4: TCP and UDP through one instance (specs/ingress.md §8;
# D207, D212).
#
#   gate    entry machine with two addresses per family. Port 5432 is
#           four listeners: TCP and UDP, each on address A and on B
#   back    the services: each answers with its name and the sender it
#           sees; some expect the PROXY protocol
#   client  its IPv6 address is nearer to B than to A: a reply whose
#           source the kernel picks comes from B
{lib, ...}: let
  a = {
    v4 = "192.168.1.16";
    v6 = "2001:db8:1::10";
  };
  b = {
    v4 = "192.168.1.32";
    v6 = "2001:db8:1::20";
  };
  back = {
    v4 = "192.168.1.8";
    v6 = "2001:db8:1::8";
  };
  client = {
    v4 = "192.168.1.34";
    v6 = "2001:db8:1::22";
  };
  # name -> port on `back`, how it speaks, the PROXY protocol's version
  services = {
    tcp-a = {port = 9001;};
    tcp-b = {port = 9002;};
    udp-a = {
      port = 9003;
      kind = "udp";
    };
    udp-b = {
      port = 9004;
      kind = "udp";
    };
    proxied1 = {
      port = 9005;
      version = 1;
    };
    proxied2 = {
      port = 9006;
      version = 2;
    };
    pool = {port = 9007;};
  };
  tls = {
    # passed through with the client's address, and without; terminated
    secret = 9443;
    plain = 9444;
  };
  certs = pkgs: name:
    pkgs.runCommand "ingress-l4-${name}" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=${name}' -addext "subjectAltName=DNS:${name},DNS:*.apps.test"
    '';
  # `serve NAME tcp|udp PORT PROXY [CERT KEY]`: answers `hold N` after N
  # seconds, anything else at once: "NAME <sender it sees> <client named>"
  serve = pkgs:
    pkgs.writers.writePython3Bin "serve" {doCheck = false;} ''
      import socket
      import ssl
      import struct
      import sys
      import threading
      import time

      name, kind, port, version = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
      tls = None
      if len(sys.argv) > 5:
          tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
          tls.load_cert_chain(sys.argv[5], sys.argv[6])


      def plain(address):
          return address.removeprefix("::ffff:")


      def exactly(conn, count):
          data = b""
          while len(data) < count:
              more = conn.recv(count - len(data))
              if not more:
                  raise EOFError
              data += more
          return data


      def header(conn):
          if version == 1:
              line = b""
              while not line.endswith(b"\r\n"):
                  line += exactly(conn, 1)
              return line.decode().split()[2]
          start = exactly(conn, 16)
          assert start[:12] == b"\r\n\r\n\0\r\nQUIT\n", start
          body = exactly(conn, struct.unpack("!H", start[14:16])[0])
          if start[13] >> 4 == 1:
              return socket.inet_ntop(socket.AF_INET, body[:4])
          return socket.inet_ntop(socket.AF_INET6, body[:16])


      def one(conn, peer):
          try:
              told = header(conn) if version else "nobody"
              if tls:
                  conn = tls.wrap_socket(conn, server_side=True)
              while data := conn.recv(4096):
                  words = data.decode().split()
                  if words[:1] == ["hold"]:
                      time.sleep(int(words[1]))
                  conn.sendall(f"{name} {plain(peer)} {plain(told)}\n".encode())
          except (OSError, EOFError, AssertionError) as error:
              print(name, "closed:", repr(error), flush=True)
          finally:
              conn.close()


      def later(server, peer, wait):
          time.sleep(wait)
          server.sendto(f"{name} {plain(peer[0])} nobody\n".encode(), peer)


      if kind == "udp":
          server = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
          server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
          server.bind(("::", port))
          while True:
              data, peer = server.recvfrom(65535)
              words = data.decode().split()
              wait = int(words[1]) if words[:1] == ["hold"] else 0
              threading.Thread(target=later, args=(server, peer, wait), daemon=True).start()
      server = socket.create_server(("::", port), family=socket.AF_INET6, dualstack_ipv6=True)
      while True:
          conn, peer = server.accept()
          threading.Thread(target=one, args=(conn, peer[0]), daemon=True).start()
    '';
  # `ask tcp|udp|tls HOST PORT MESSAGE WAIT [NAME CA]`: one question on a
  # connected socket, which takes an answer from that address only
  ask = pkgs:
    pkgs.writers.writePython3Bin "ask" {doCheck = false;} ''
      import socket
      import ssl
      import sys

      kind, host, port, message, wait = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], float(sys.argv[5])
      family = socket.AF_INET6 if ":" in host else socket.AF_INET
      conn = socket.socket(family, socket.SOCK_DGRAM if kind == "udp" else socket.SOCK_STREAM)
      conn.settimeout(wait)
      try:
          conn.connect((host, port))
          if kind == "tls":
              conn = ssl.create_default_context(cafile=sys.argv[7]).wrap_socket(conn, server_hostname=sys.argv[6])
          conn.sendall(message.encode())
          print(conn.recv(4096).decode().strip() or "closed")
      except OSError as error:
          print("nothing:", type(error).__name__)
    '';
  unit = pkgs: name: {
    kind ? "tcp",
    port,
    version ? 0,
    cert ? "",
  }: {
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      ExecStart = "${lib.getExe (serve pkgs)} ${name} ${kind} ${toString port} ${toString version} ${cert}";
      Restart = "always";
      DynamicUser = true;
    };
  };
in {
  name = "ingress-l4";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators = lib.genAttrs ["ingress-front-certificate-web.site.test" "ingress-front-certificate-wildcard.apps.test"] (_: {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs "web.site.test"}/cert.pem "$out/certificate"
          cp ${certs pkgs "web.site.test"}/key.pem "$out/key"
        '';
      });
    };
    inventory = {
      machines = lib.genAttrs ["back" "client" "gate"] (_: {});
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            gate.settings.links.lan = {
              interface = "eth1";
              static.ipv4 = ["${a.v4}/24" "${b.v4}/24"];
              static.ipv6 = ["${a.v6}/64" "${b.v6}/64"];
              ra = false;
            };
            back.settings.links.lan = {
              interface = "eth1";
              static.ipv4 = ["${back.v4}/24"];
              static.ipv6 = ["${back.v6}/64"];
              ra = false;
            };
          };
        };
        home = {
          module.name = "site";
          module.input = "self";
          roles.host = {
            settings = {
              kind = "lan";
              links.node = "lan";
            };
            machines = lib.genAttrs ["back" "gate"] (_: {});
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              addresses = {
                ipv4 = [a.v4 b.v4];
                ipv6 = [a.v6 b.v6];
              };
              certificates.default = "var";
              # shows what a quiet connection of layer 4 is spared
              limits.timeouts.read = 5;
              entryPoints = let
                on = address: protocol: {
                  port = 5432;
                  inherit protocol;
                  addresses = [address.v4 address.v6];
                };
              in {
                tcp-a = on a "tcp";
                tcp-b = on b "tcp";
                udp-a = on a "udp" // {idle = 20;};
                udp-b = on b "udp";
                proxied1.port = 7001;
                proxied2.port = 7002;
                pool.port = 7003;
              };
            };
            backend.machines = {
              back.settings.endpoints =
                lib.mapAttrs (name: s: {
                  inherit (s) port;
                  protocol = s.kind or "tcp";
                  entryPoint = name;
                  proxyProtocol = s.version or null;
                })
                services
                // {
                  secret = {
                    hostnames = ["secret.site.test" "secret.apps.test"];
                    port = tls.secret;
                    protocol = "https";
                    tls = "passthrough";
                    proxyProtocol = 2;
                  };
                  plain = {
                    hostnames = ["plain.site.test"];
                    port = tls.plain;
                    protocol = "https";
                    tls = "passthrough";
                  };
                };
              gate.settings.endpoints = {
                pool = {
                  inherit (services.pool) port;
                  protocol = "tcp";
                  entryPoint = "pool";
                };
                proxied2 = {
                  inherit (services.proxied2) port;
                  protocol = "tcp";
                  entryPoint = "proxied2";
                  proxyProtocol = 2;
                };
                web = {
                  hostnames = ["web.site.test" "*.apps.test"];
                  port = 8080;
                };
              };
            };
          };
        };
      };
    };
  };

  nodes = {
    back = {pkgs, ...}: {
      systemd.services =
        lib.mapAttrs (unit pkgs) services
        // {
          secret = unit pkgs "secret" {
            port = tls.secret;
            version = 2;
            cert = "${certs pkgs "secret.site.test"}/cert.pem ${certs pkgs "secret.site.test"}/key.pem";
          };
          plain = unit pkgs "plain" {
            port = tls.plain;
            cert = "${certs pkgs "plain.site.test"}/cert.pem ${certs pkgs "plain.site.test"}/key.pem";
          };
        };
    };
    gate = {pkgs, ...}: {
      environment.systemPackages = [(ask pkgs)];
      systemd.services = {
        pool = unit pkgs "pool-gate" services.pool;
        proxied2 = unit pkgs "proxied2-gate" services.proxied2;
        web = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = "${lib.getExe pkgs.whoami} --port 8080 --name web";
            DynamicUser = true;
          };
        };
      };
    };
    client = {pkgs, ...}: {
      environment = {
        systemPackages = [pkgs.curl (ask pkgs)];
        etc = lib.genAttrs ["secret.site.test" "plain.site.test" "web.site.test"] (name: {source = "${certs pkgs name}/cert.pem";});
      };
      networking.interfaces.eth1 = {
        ipv4.addresses = lib.mkForce [
          {
            address = client.v4;
            prefixLength = 24;
          }
        ];
        ipv6.addresses = lib.mkForce [
          {
            address = client.v6;
            prefixLength = 64;
          }
        ];
      };
    };
  };

  testScript = ''
    from collections import Counter

    A4, A6, B4, B6 = "${a.v4}", "${a.v6}", "${b.v4}", "${b.v6}"
    ME4, ME6 = "${client.v4}", "${client.v6}"
    BACK = "${back.v4}"


    def ask(kind, host, port, message="hello", wait=5.0, more="", machine=None):
        """The words of one answer; the first is the service's name."""
        return ((machine or client).execute(f"ask {kind} {host} {port} '{message}' {wait} {more}")[1].strip() or "nothing").split()


    def tls(name, message="hello", wait=5.0, host=None):
        return ask("tls", host or A4, 443, message, wait, f"{name} /etc/{name}")


    start_all()
    gate.wait_for_unit("ingress-front.service")
    for unit in [${lib.concatMapStringsSep ", " (n: ''"${n}"'') (builtins.attrNames services)}, "secret", "plain"]:
        back.wait_for_unit(f"{unit}.service")
    client.wait_until_succeeds(f"ask tcp {A4} 5432 hello 3 | grep tcp-a >/dev/null", timeout=60)

    with subtest("one port number, four listeners"):
        tcp = {host: ask("tcp", host, 5432)[0] for host in [A4, A6, B4, B6]}
        fact("IL01 tcp: each address leads to its service, and the answer comes from it", tcp == {A4: "tcp-a", A6: "tcp-a", B4: "tcp-b", B6: "tcp-b"}, str(tcp))
        udp = {host: ask("udp", host, 5432)[0] for host in [A4, A6, B4, B6]}
        fact("IL02 udp: each address leads to its service, and the answer comes from it", udp == {A4: "udp-a", A6: "udp-a", B4: "udp-b", B6: "udp-b"}, str(udp))

    with subtest("a quiet UDP session"):
        slow = {host: ask("udp", host, 5432, "hold 10", 14)[0] for host in [A4, A6]}
        fact("IL03 an answer after 10 s of silence arrives", slow == {A4: "udp-a", A6: "udp-a"}, str(slow))
        late = ask("udp", A4, 5432, "hold 26", 30)
        fact("IL04 the session ends after the entry point's `idle`", late[0] == "nothing:", " ".join(late))

    with subtest("a quiet TCP connection"):
        quiet = ask("tcp", A4, 5432, "hold 15", 20), tls("plain.site.test", "hold 15", 20)
        fact("IL05 the instance's read limit does not cut layer 4, nor TLS passed through", [q[0] for q in quiet] == ["tcp-a", "plain"], str(quiet))

    with subtest("the client's address"):
        for number, port in [(1, 7001), (2, 7002)]:
            told = [ask("tcp", host, port)[2:] for host in [A4, A6]]
            fact(f"IL06 PROXY protocol {number} names the client", told == [[ME4], [ME6]], str(told))
        shown = ask("tcp", A4, 5432)
        fact("IL07 without it the service sees the entry machine", shown[1:] == [A4, "nobody"] or shown[1:] == [B4, "nobody"], str(shown))
        forged = client.execute(f"ask tcp {A4} 7002 \"$(printf 'PROXY TCP4 192.0.2.66 192.0.2.67 1 2\\r\\n')\" 5")[1].split()
        verdict("IL08 a client cannot name another address with a header of its own", forged[2:] == [ME4], str(forged))
        control("IL08 the service believes the entry machine's", ask("tcp", A4, 7002)[2:] == [ME4], ME4)

    with subtest("TLS by name, beside HTTPS"):
        secret, plain = tls("secret.site.test"), tls("plain.site.test")
        fact("IL09 passed through to the holder of the certificate, with the client's address where asked", (secret[0], secret[2:], plain[0], plain[2:]) == ("secret", [ME4], "plain", ["nobody"]), f"{secret} {plain}")
        web = client.succeed(f"curl -s --max-time 5 --cacert /etc/web.site.test --resolve web.site.test:443:{A4} https://web.site.test/")
        fact("IL10 a terminated site is served on the same port", "Name: web" in web, web.splitlines()[0])

        under = ask("tls", A4, 443, "hello", 5, "secret.apps.test /etc/secret.site.test")
        beside = client.execute(f"curl -s --max-time 5 --cacert /etc/web.site.test --resolve other.apps.test:443:{A4} https://other.apps.test/")[1]
        fact("IL16 a name passed through under a terminated wildcard", under[0] == "secret" and "Name: web" in beside, f"{under} {beside.splitlines()[:1]}")

    with subtest("two servers of one service"):
        names = Counter(ask("tcp", A4, 7003)[0] for _ in range(8))
        fact("IL11 connections are spread over both machines", set(names) == {"pool", "pool-gate"}, str(dict(names)))
        back.succeed("systemctl stop pool")
        # two checks of 2 s, and one to spare
        client.sleep(6)
        left = Counter(ask("tcp", A4, 7003)[0] for _ in range(8))
        fact("IL12 a dead server gets no connection", left == {"pool-gate": 8}, str(dict(left)))
        back.succeed("systemctl start pool")
        client.sleep(6)
        again = Counter(ask("tcp", A4, 7003)[0] for _ in range(8))
        fact("IL12 back, it gets its share again", set(again) == {"pool", "pool-gate"}, str(dict(again)))
        told = [ask("tcp", A4, 7002) for _ in range(4)]
        fact("IL12 the check does not take out a service that expects the PROXY protocol", {t[0] for t in told} == {"proxied2", "proxied2-gate"} and all(t[2:] == [ME4] for t in told), str(told))

    with subtest("what stays closed"):
        direct = [ask(kind, BACK, port)[0] for kind, port in [("tcp", 9001), ("udp", 9003), ("tcp", 9006)]]
        verdict("IL13 nobody but the entry machine reaches a service", direct == ["nothing:"] * 3, str(direct))
        inside = [ask(kind, BACK, port, machine=gate)[0] for kind, port in [("tcp", 9001), ("udp", 9003)]]
        control("IL13 the entry machine does", inside == ["tcp-a", "udp-a"], str(inside))
        own = [ask(kind, host, port)[0] for kind, port in [("tcp", 18503), ("udp", 18505)] for host in [A4, A6]]
        verdict("IL14 Traefik's own ports are not reachable", own == ["nothing:"] * 4, str(own))
        control("IL14 the public port is", ask("tcp", A4, 5432)[0] == "tcp-a", "5432")

    with subtest("big datagrams"):
        big = ask("udp", A4, 5432, "x" * 8000)
        fact("IL15 a datagram in fragments arrives", big[0] == "udp-a", str(big[:1]))

    hostile_finish()
    print("INGRESS_L4_OK")
  '';
}
