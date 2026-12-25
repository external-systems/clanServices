# headscale-ingress: Headscale behind the `ingress` service on ANOTHER
# machine (specs/ingress.md §7.5; D212, D196).
#
#   gate    `ingress`, role `entry`: serves https://hs.site.test with a
#           certificate from a clan var. Its read timeout is 5 s, so a
#           connection quiet for longer shows whether Traefik cuts it
#   server  Headscale (`tls.mode = "ingress"`), plain HTTP on the LAN,
#           and STUN on its own address; also a client of its tailnet
#   client  a client that may use the relay only: every tailnet packet
#           between it and the server goes through Traefik
{lib, ...}: let
  number = {
    client = 1;
    gate = 2;
    server = 3;
  };
  address = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  host = "hs.site.test";
  certs = pkgs:
    pkgs.runCommand "headscale-ingress-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=${host}' \
        -addext "subjectAltName=DNS:${host}"
    '';
  keyFile = "/run/headscale-test/authkey";
in {
  name = "headscale-ingress";

  clan = {
    directory = ./.;
    test.useContainers = false;
    # here and not in `nodes`: the framework makes the vars from the clan
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators."ingress-front-certificate-${host}" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/cert.pem "$out/certificate"
          cp ${certs pkgs}/key.pem "$out/key"
        '';
      };
    };
    inventory = {
      machines = {
        client = {};
        gate = {};
        server = {};
      };
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs ["gate" "server"] (name: {
            settings.links.lan = {
              interface = "eth1";
              static.ipv4 = ["${address.${name}}/24"];
              static.ipv6 = ["2001:db8:1::${toString number.${name}}/64"];
              ra = false;
            };
          });
        };
        home = {
          module.name = "site";
          module.input = "self";
          roles.host = {
            settings = {
              kind = "lan";
              links.node = "lan";
            };
            machines = lib.genAttrs ["gate" "server"] (_: {});
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              tags = ["public"];
              addresses.ipv4 = [address.gate];
              certificates.default = "var";
              limits.timeouts.read = 5;
            };
            backend.machines.server = {};
          };
        };
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.server.settings = {
              serverUrl = "https://${host}";
              baseDomain = "tail.test";
              tls = {
                mode = "ingress";
                ingress = {
                  tag = "public";
                  stun.ipv4 = address.server;
                };
              };
            };
            client.machines = {
              server = {};
              client.settings.authKeyFile = keyFile;
            };
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      networking.hosts.${address.gate} = [host];
      environment.systemPackages = [pkgs.jq pkgs.curl pkgs.openssl];
    };
  in {
    server.imports = [trust];
    client = {
      imports = [trust];
      systemd.services.tailscaled.environment.TS_DEBUG_ALWAYS_USE_DERP = "1";
    };
    gate.imports = [trust];
  };

  testScript = ''
    import json
    import re

    CLIENT = "${address.client}"
    GATE = "${address.gate}"
    SERVER = "${address.server}"

    start_all()
    gate.wait_for_unit("ingress-front.service")
    server.wait_for_unit("headscale-tailnet-users.service")


    def to_gate(machine):
        """The local ports of a machine's open connections to the entry machine."""
        out = machine.succeed(f"ss -Htn state established dst {GATE} dport = :443")
        return set(re.findall(r"\S+:(\d+)\s+\S+:443", out))


    with subtest("the entry machine serves Headscale, and nobody else reaches it"):
        client.wait_until_succeeds("curl -sf --max-time 5 https://${host}/health", timeout=120)
        rc, out = client.execute(f"curl -s --max-time 3 http://{SERVER}:8085/health")
        verdict("HI01 Headscale's plain port is closed to another machine", rc != 0, f"rc={rc} {out!r}")
        control("HI01 the entry machine reaches it", gate.execute(f"curl -sf --max-time 5 http://{SERVER}:8085/health")[0] == 0, "8085")

    uid = server.succeed("headscale users list -o json | jq -r '.[] | select(.name == \"tailnet\") | .id'").strip()
    key = json.loads(server.succeed(f"headscale preauthkeys create --reusable --expiration 1h --user {uid} -o json"))["key"]

    with subtest("a join through Traefik"):
        client.succeed(f"mkdir -p /run/headscale-test && printf %s '{key}' > ${keyFile}")
        client.execute("systemctl restart tailscaled-autoconnect.service")
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 2", timeout=120)
        s4 = server.succeed("tailscale ip -4").strip()
        s6 = server.succeed("tailscale ip -6").strip()
        client.wait_until_succeeds(f"ping -c1 -W2 {s4}", timeout=90)
        client.wait_until_succeeds(f"ping -c1 -W2 {s6}", timeout=90)
        fact("HI02 a client joins through the entry machine and reaches the server, both families", True, f"{s4} {s6}")

    with subtest("the relay through Traefik carries the traffic"):
        path = client.succeed(f"tailscale ping -c 1 --until-direct=false {s4}").strip()
        fact("HI03 packets go through the relay behind the entry machine", "via DERP(tailnet)" in path, path)

    with subtest("STUN goes to the server itself"):
        check = json.loads(client.succeed("tailscale netcheck --format=json 2>/dev/null"))
        fact("HI04 STUN answers with the client's own address, not the entry machine's", check["UDP"] and check["GlobalV4"].startswith(f"{CLIENT}:"), json.dumps({k: check[k] for k in ["UDP", "GlobalV4", "PreferredDERP"]}))

    with subtest("a quiet connection outlives the read timeout"):
        before = to_gate(client)
        client.sleep(25)
        after = to_gate(client)
        kept = before & after
        fact("HI05 the control and relay connections stay open for 25 s, the read timeout is 5 s", len(before) >= 2 and kept == before, f"{sorted(before)} -> {sorted(after)}")
        # the timeout itself is real: a request that never ends its header
        cut = client.succeed(
            "s=$(date +%s); timeout 20 openssl s_client -quiet -connect ${host}:443 -servername ${host} "
            "< <(printf 'GET / HTTP/1.1\\r\\nHost: x'; sleep 25 2>/dev/null) >/dev/null 2>&1; echo $(( $(date +%s) - s ))"
        ).strip()
        fact("HI05 a request that never arrives is cut by it", 3 <= int(cut) <= 12, f"{cut} s")

    hostile_finish()
    print("HEADSCALE_INGRESS_OK")
  '';
}
