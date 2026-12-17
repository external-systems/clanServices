# headscale-nginx: Headscale behind the machine's nginx
# (specs/headscale.md §3 and §8, D128).
#
#   server   tls.mode = "nginx": Headscale on 127.0.0.1:8085, nginx on
#            80/443 with a second site beside it; also a client of its
#            own tailnet (its own key, D121); nftables (the limits, D124)
#   client   client; joins through nginx
#
# Offline: Let's Encrypt needs the internet, so the node swaps the
# virtual host's ACME certificate for a self-signed one. Everything else
# is the service's own rendering.
_: let
  certs = pkgs:
    pkgs.runCommand "headscale-nginx-test-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=server' \
        -addext "subjectAltName=DNS:server,DNS:other"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/run/headscale-test/authkey";
in {
  name = "headscale-nginx";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        server = {};
        client = {};
      };
      instances.tailnet = {
        module.name = "headscale";
        module.input = "self";
        roles = {
          server.machines.server.settings = {
            serverUrl = "https://server";
            baseDomain = "tail.test";
            tls.mode = "nginx";
          };
          client.machines = {
            server = {};
            client.settings.authKeyFile = keyFile;
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq pkgs.curl];
    };
  in {
    server = {
      lib,
      pkgs,
      ...
    }: {
      imports = [trust];
      networking.nftables.enable = true;
      security.acme = {
        acceptTerms = true;
        defaults.email = "admin@example.org";
      };
      services.nginx.virtualHosts = {
        # no internet: a self-signed certificate instead of ACME's
        server = {
          enableACME = lib.mkForce false;
          sslCertificate = "${certs pkgs}/cert.pem";
          sslCertificateKey = "${certs pkgs}/key.pem";
        };
        # another site on the same nginx and port
        other = {
          forceSSL = true;
          sslCertificate = "${certs pkgs}/cert.pem";
          sslCertificateKey = "${certs pkgs}/key.pem";
          locations."/".return = "200 'other-site'";
        };
      };
    };
    client = {
      imports = [trust];
    };
  };

  testScript = ''
    import json

    start_all()

    def addr6(machine):
        return machine.succeed("ip -6 -o addr show eth1 scope global | awk '{print $4}' | cut -d/ -f1 | head -1").strip()

    server.wait_for_unit("headscale-tailnet-users.service")
    server.wait_for_unit("nginx.service")
    server_ip6 = addr6(server)

    with subtest("nginx serves 443, Headscale only loopback"):
        client.wait_until_succeeds("curl -sf --max-time 5 https://server/health", timeout=120)
        tls = server.succeed("ss -Htlnp 'sport = :443'")
        http = server.succeed("ss -Htlnp 'sport = :80'")
        backend = server.succeed("ss -Htlnp 'sport = :8085'")
        fact("HN01 nginx listens on 80 and 443, Headscale on 127.0.0.1:8085 only", "nginx" in tls and "headscale" not in tls and "nginx" in http and "127.0.0.1:8085" in backend and "headscale" in backend and backend.count("\n") == 1, f"{tls.strip()} | {backend.strip()}")
        rc, out = client.execute("curl -s --max-time 5 http://server:8085/health")
        verdict("HN02 Headscale's backend port is not reachable from another machine", rc != 0, f"rc={rc} {out!r}")
        server.succeed("curl -sf --max-time 5 http://127.0.0.1:8085/health")
        control("HN02 the backend answers on loopback", True, "127.0.0.1:8085/health")
        redirect = client.succeed("curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://server/health").strip()
        fact("HN01 plain HTTP redirects to HTTPS", redirect == "301 https://server/health", redirect)

    with subtest("another site shares 443"):
        other = client.succeed("curl -sf --max-time 5 https://other/ --resolve other:443:" + f"[{server_ip6}]").strip()
        fact("HN05 a second site on the same nginx answers on 443", other == "other-site", other)

    uid = server.succeed("headscale users list -o json | jq -r '.[] | select(.name == \"tailnet\") | .id'").strip()
    key = json.loads(server.succeed(f"headscale preauthkeys create --reusable --expiration 1h --user {uid} -o json"))["key"]

    with subtest("join through nginx, the tailnet in both families"):
        client.succeed(f"mkdir -p /run/headscale-test && printf %s '{key}' > ${keyFile}")
        client.execute("systemctl restart tailscaled-autoconnect.service")
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 2", timeout=120)
        s4 = server.succeed("tailscale ip -4").strip()
        s6 = server.succeed("tailscale ip -6").strip()
        client.wait_until_succeeds(f"ping -c1 -W2 {s4}", timeout=90)
        client.wait_until_succeeds(f"ping -c1 -W2 {s6}", timeout=90)
        fact("HN03 a client joins through nginx and reaches the server over the tailnet, IPv4 and IPv6", True, f"{s4} {s6}")

    with subtest("the DERP relay through nginx"):
        derp = client.succeed("tailscale debug derp 999 2>&1 || true")
        fact("HN04 the embedded DERP relay answers through nginx", "Successfully established a DERP connection" in derp, derp.strip()[-400:])

    with subtest("the per-source limit covers 443 behind nginx (D124)"):
        rules = server.succeed("nft list table inet headscale-tailnet")
        fact("HN06 the limits table guards 443", "tcp dport 443" in rules, rules.strip())
        out = client.succeed("for i in $(seq 1 90); do curl -6 -so /dev/null --max-time 1 -w '%{http_code}' https://server/health || printf drop; echo; done")
        ok = out.split().count("200")
        dropped = sum(1 for w in out.split() if w.endswith("drop"))
        verdict("HN06 a source over the rate is dropped before nginx", dropped >= 15 and ok + dropped == 90, f"{ok} ok, {dropped} dropped")
        code = server.succeed(f"curl -so /dev/null --max-time 5 -w '%{{http_code}}' --resolve 'server:443:[{server_ip6}]' https://server/health").strip()
        control("HN06 another source still gets through", code == "200", code)
        status = client.succeed("tailscale status --json | jq -r .BackendState").strip()
        fact("HN06 the client's joined session is untouched", status == "Running", status)

    hostile_finish()
    print("HEADSCALE_NGINX_OK")
  '';
}
