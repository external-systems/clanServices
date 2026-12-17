# headscale: the service on real machines (specs/headscale.md §8, D102).
# Offline: a self-signed certificate (tls.mode = "files") stands in for
# Let's Encrypt, which needs the internet.
#
#   server   Headscale on 443 with its own TLS, DERP and STUN
#   router   client; advertises 192.168.2.0/24 (vlan 2, guard group
#            `lan`) and 192.168.3.0/24 (vlan 3, group `other`), and
#            forwards into `lan` only
#   client   client; accepts routes; systemd-resolved, split DNS
#            (the instance sets overrideLocalDns = false, D123); two
#            desktop users and the operator rule (D125); rejoins at the
#            end with an ephemeral key of a restricted tag (D126)
# The server runs the nftables firewall (the limits, D124).
#   lan      a web server behind the router, in the allowed group
#   other    a web server behind the router, in a group with no pair
_: let
  certs = pkgs:
    pkgs.runCommand "headscale-test-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=server' \
        -addext "subjectAltName=DNS:server"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/run/headscale-test/authkey";
in {
  name = "headscale";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        server = {};
        router = {};
        client = {};
        lan = {};
        other = {};
      };
      instances.tailnet = {
        module.name = "headscale";
        module.input = "self";
        roles = {
          server.machines.server.settings = {
            serverUrl = "https://server";
            baseDomain = "tail.test";
            overrideLocalDns = false;
            restrictedTags."tag:infra-test" = {};
            ephemeralTimeout = "90s";
            tls = {
              mode = "files";
              certFile = "/etc/headscale-test/cert.pem";
              keyFile = "/etc/headscale-test/key.pem";
            };
            extraRecords = [
              {
                name = "grafana.tail.test";
                type = "A";
                value = "198.51.100.7";
              }
            ];
          };
          client.machines = {
            router.settings = {
              authKeyFile = keyFile;
              advertiseRoutes = ["192.168.2.0/24" "192.168.3.0/24"];
              forwardTo = ["lan"];
            };
            client.settings = {
              authKeyFile = keyFile;
              acceptRoutes = true;
              systray = true;
            };
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq pkgs.dnsutils pkgs.curl];
    };
    web = vlan: {pkgs, ...}: {
      virtualisation.vlans = [vlan];
      networking.firewall.allowedTCPPorts = [8000];
      systemd.services.web = {
        wantedBy = ["multi-user.target"];
        script = "cd /etc && exec ${pkgs.python3}/bin/python3 -m http.server 8000";
      };
      environment.etc."whoami".text = "vlan-${toString vlan}";
    };
  in {
    server = {pkgs, ...}: {
      imports = [trust];
      networking.nftables.enable = true;
      # the paths the instance's tls settings name
      environment.etc = {
        "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
        "headscale-test/key.pem" = {
          source = "${certs pkgs}/key.pem";
          user = "headscale";
          mode = "0400";
        };
      };
    };
    router = {
      imports = [trust];
      virtualisation.vlans = [1 2 3];
      clanServices.guards.forward.groups = {
        lan = ["eth2"];
        other = ["eth3"];
      };
    };
    client = {
      imports = [trust];
      # a LAN resolver the client keeps: split DNS must leave it alone
      services.resolved.enable = true;
      networking.nameservers = ["192.0.2.53"];
      users.users = {
        alice.isNormalUser = true;
        bob.isNormalUser = true;
      };
    };
    lan = web 2;
    other = web 3;
  };

  testScript = ''
    import json

    start_all()

    def addr(machine, link):
        return machine.succeed(f"ip -4 -o addr show {link} | awk '{{print $4}}' | cut -d/ -f1").strip()

    def nodes():
        return json.loads(server.succeed("headscale nodes list -o json")) or []

    def login(machine, key):
        machine.succeed(f"mkdir -p /run/headscale-test && printf %s '{key}' > ${keyFile}")
        machine.execute("systemctl restart tailscaled-autoconnect.service")

    server.wait_for_unit("headscale-tailnet-users.service")
    lan.wait_for_unit("web.service")
    other.wait_for_unit("web.service")
    lan_ip, other_ip = addr(lan, "eth1"), addr(other, "eth1")

    with subtest("Headscale serves its own TLS"):
        client.wait_until_succeeds("curl -sf --max-time 5 https://server/health", timeout=120)
        owner = server.succeed("ss -Htlnp 'sport = :443'")
        fact("HS01 Headscale itself listens on 443 and serves a TLS client", "headscale" in owner and "nginx" not in owner, owner.strip())

    uid = server.succeed("headscale users list -o json | jq -r '.[] | select(.name == \"tailnet\") | .id'").strip()
    key = json.loads(server.succeed(f"headscale preauthkeys create --reusable --expiration 1h --user {uid} -o json"))["key"]

    with subtest("join: a wrong key stays out, the instance key joins"):
        login(client, "not-a-key")
        client.sleep(10)
        verdict("HS02 a node with a wrong key does not join", len(nodes()) == 0, f"{len(nodes())} node(s)")
        login(client, key)
        login(router, key)
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 2", timeout=120)
        names = sorted(n["given_name"] for n in nodes())
        control("HS02 the instance key joins", names == ["client", "router"], f"{names}")
        fact("HS03 both clients joined with the instance key", names == ["client", "router"], f"{names}")

    with subtest("the tailnet, both families"):
        r4 = router.succeed("tailscale ip -4").strip()
        r6 = router.succeed("tailscale ip -6").strip()
        client.wait_until_succeeds(f"ping -c1 -W2 {r4}", timeout=90)
        client.wait_until_succeeds(f"ping -c1 -W2 {r6}", timeout=90)
        fact("HS04 clients reach each other over the tailnet, IPv4 and IPv6", True, f"{r4} {r6}")

    with subtest("the route: approved by the policy, forwarded into the allowed group only"):
        client.wait_until_succeeds("tailscale status --json | jq -e '[.Peer[].PrimaryRoutes[]?] | index(\"192.168.2.0/24\")'", timeout=90)
        routes = client.succeed("tailscale status --json | jq -c '[.Peer[].PrimaryRoutes[]?]'").strip()
        fact("HS05 the router's routes are approved by the generated policy alone", "192.168.2.0/24" in routes and "192.168.3.0/24" in routes, routes)
        client.wait_until_succeeds(f"curl -sf --max-time 5 http://{lan_ip}:8000/whoami | grep vlan-2 >/dev/null", timeout=60)
        fact("HS06 a client reaches a host behind the router through the route", True, lan_ip)
        rc, out = client.execute(f"curl -sf --max-time 5 http://{other_ip}:8000/whoami")
        verdict("HS07 the router forwards nothing into a group without a pair", rc != 0, f"rc={rc} {out!r}")
        rc, out = client.execute(f"curl -sf --max-time 5 http://{lan_ip}:8000/whoami")
        control("HS07 the same path into the allowed group works", rc == 0 and "vlan-2" in out, f"rc={rc} {out!r}")

    with subtest("MagicDNS"):
        answer = client.succeed("dig +short grafana.tail.test @100.100.100.100").strip()
        fact("HS08 MagicDNS answers an extra record", answer == "198.51.100.7", answer)

    with subtest("split DNS: the tailnet's names only"):
        client.wait_until_succeeds("resolvectl domain tailscale0 | grep -F 'tail.test'", timeout=60)
        got = client.succeed("getent hosts router.tail.test").strip()
        control("HS09 the system resolver answers a tailnet name through MagicDNS", got.startswith("100.") or got.startswith("fd7a:"), got)
        default_route = client.succeed("resolvectl default-route tailscale0").strip()
        lan_kept = "192.0.2.53" in client.succeed("resolvectl dns")
        verdict("HS09 tailscale0 is not the default DNS route and the LAN resolver stays", default_route.endswith("no") and lan_kept, f"{default_route} lan_kept={lan_kept}")

    with subtest("per-source connection limit (D124), nftables"):
        rules = server.succeed("nft list table inet headscale-tailnet")
        fact("HS10 the nftables firewall carries the per-source limits in its own table", "tcp dport 443" in rules and "udp dport 3478" in rules and "priority filter - 10" in rules, rules.strip())
        # 90 new connections at once over one family (curl would fall back
        # to the other, a second source): the burst (60) passes, the rest
        # is dropped (a dropped SYN times out)
        out = client.succeed("for i in $(seq 1 90); do curl -6 -so /dev/null --max-time 1 -w '%{http_code}' https://server/health || printf drop; echo; done")
        # curl prints 000 then `drop`; the bucket refills 30/min while
        # dropped SYNs time out, so a few more than the burst pass
        ok = out.split().count("200")
        dropped = sum(1 for w in out.split() if w.endswith("drop"))
        verdict("HS10 a source over the rate is dropped", dropped >= 15 and ok + dropped == 90, f"{ok} ok, {dropped} dropped")
        code = router.succeed("curl -6 -so /dev/null --max-time 5 -w '%{http_code}' https://server/health").strip()
        control("HS10 another source still gets through", code == "200", code)
        status = client.succeed("tailscale status --json | jq -r .BackendState").strip()
        fact("HS10 the client's joined session is untouched", status == "Running", status)

    with subtest("the operator follows the session (D125)"):
        # the store path the sudo rule names (bin/tailscale links to tailscaled)
        ts = client.succeed("dirname $(readlink -f $(command -v tailscale))").strip() + "/tailscale"
        client.succeed(f"su - alice -c '/run/wrappers/bin/sudo -n {ts} set --operator=alice'")
        op = client.succeed("tailscale debug prefs | jq -r .OperatorUser").strip()
        fact("HS11 a desktop user makes itself the operator through its sudo rule", op == "alice", op)
        rc, out = client.execute(f"su - alice -c '/run/wrappers/bin/sudo -n {ts} set --operator=bob' 2>&1")
        verdict("HS11 a user cannot make another user the operator", rc != 0, f"rc={rc} {out.strip()!r}")
        client.succeed("su - alice -c 'tailscale set --accept-routes=true'")
        control("HS11 the operator changes a setting without sudo", True, "alice: tailscale set")
        user_unit = client.succeed("cat /etc/systemd/user/tailscale-systray.service")
        fact("HS11 the tray unit takes the operator first", "set --operator=%u" in user_unit and "systray" in user_unit, user_unit.strip())

    with subtest("another fleet's machine: a restricted tag, an ephemeral key (D126)"):
        router_ip = router.succeed("tailscale ip -4").strip()
        eph = json.loads(server.succeed(f"headscale preauthkeys create --ephemeral --tags tag:infra-test --expiration 1h --user {uid} -o json"))["key"]
        client.succeed("tailscale logout")
        old = [n["id"] for n in nodes() if n["given_name"] == "client"]
        for i in old:
            server.succeed(f"headscale nodes delete -i {i} --force")
        login(client, eph)
        server.wait_until_succeeds("headscale nodes list -o json | jq -e 'any(.[]; (.tags // []) | index(\"tag:infra-test\"))'", timeout=120)
        client_ip = client.succeed("tailscale ip -4").strip()
        router.wait_until_succeeds(f"ping -c1 -W2 {client_ip}", timeout=90)
        control("HS12 the instance's user reaches the restricted node", True, client_ip)
        rc, out = client.execute(f"ping -c2 -W2 {router_ip}")
        verdict("HS12 a restricted tag reaches nothing beyond its list", rc != 0, f"rc={rc}")
        client.succeed("systemctl stop tailscaled.service")
        server.wait_until_succeeds("! headscale nodes list -o json | jq -e 'any(.[]; (.tags // []) | index(\"tag:infra-test\"))'", timeout=300)
        fact("HS13 an ephemeral node offline past ephemeralTimeout is deleted", True, "gone")

    hostile_finish()
    print("HEADSCALE_OK")
  '';
}
