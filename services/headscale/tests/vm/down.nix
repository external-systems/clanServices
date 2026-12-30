# tailnet-headscale-down: the tailnet while the machine with Headscale is
# off (specs/headscale.md §8, D268).
#
#   server   Headscale; loses its power
#   relay    a relay on another machine: a node that restarted has a new
#            discovery key, and tells the others through it
#   a, b     clients that reboot meanwhile
#   late     a client whose key arrives only then
_: let
  tls = {
    mode = "files";
    certFile = "/etc/headscale-test/cert.pem";
    keyFile = "/etc/headscale-test/key.pem";
  };
  certs = pkgs:
    pkgs.runCommand "headscale-down-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=server' -addext "subjectAltName=DNS:server,DNS:relay"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  # on disk: it must survive the reboots
  keyFile = "/var/lib/headscale-test/authkey";
in {
  name = "tailnet-headscale-down";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        server = {};
        relay = {};
        a = {};
        b = {};
        late = {};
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
          relay.machines.relay.settings = {
            hostname = "relay";
            region = 900;
            inherit tls;
          };
          client = {
            settings.authKeyFile = keyFile;
            machines = {
              a = {};
              b = {};
              late = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    client = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq pkgs.curl];
      networking.firewall.allowedTCPPorts = [8000];
      systemd.services.web = {
        wantedBy = ["multi-user.target"];
        script = "exec ${pkgs.python3}/bin/python3 -m http.server --bind :: 8000";
      };
    };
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
  in {
    server = {pkgs, ...}: {
      imports = [holder];
      environment.systemPackages = [pkgs.python3];
    };
    relay.imports = [holder];
    a.imports = [client];
    b.imports = [client];
    late.imports = [client];
  };

  testScript = ''
    import json

    start_all()

    def join(machine):
        machine.succeed("systemctl restart --no-block tailscaled-autoconnect.service")

    def give_key(machine, key):
        machine.succeed(f"mkdir -p /var/lib/headscale-test && printf %s '{key}' > ${keyFile} && sync")

    def addresses(machine):
        return machine.succeed("tailscale ip").split()

    def reaches(machine, peer):
        for address in at[peer.name]:
            host = f"[{address}]" if ":" in address else address
            machine.wait_until_succeeds(f"curl -sf --max-time 4 -o /dev/null http://{host}:8000/", timeout=120)
        return True

    def direct(machine, peer):
        rc, out = machine.execute(f"tailscale ping -c 20 --timeout 3s {at[peer.name][0]} 2>&1")
        return rc == 0 and "via DERP" not in out.strip().splitlines()[-1], out.strip().splitlines()[-1]

    relay.wait_for_unit("headscale-tailnet-relay.service")
    server.wait_for_unit("headscale-tailnet-users.service")
    key = server.succeed("headscale auth keys create tailnet --reusable --expiry 24h").strip()
    for machine in [a, b]:
        machine.wait_for_unit("tailscaled.service")
        give_key(machine, key)
        join(machine)
    server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 2", timeout=120)
    for machine in [a, b]:
        machine.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=60)
    at = {machine.name: addresses(machine) for machine in [a, b]}
    control("HD01 a and b reach each other with Headscale up", reaches(a, b) and reaches(b, a), json.dumps(at))
    late.wait_for_unit("tailscaled.service")

    server.crash()

    with subtest("Headscale's machine is off"):
        fact("HD01 running nodes keep reaching each other", reaches(a, b) and reaches(b, a), "both ways, both families")

        a.shutdown()
        a.start()
        a.wait_for_unit("multi-user.target")
        back = reaches(a, b) and reaches(b, a)
        fact("HD02 a rebooted node is back at its address and reaches the other", back and addresses(a) == at["a"], json.dumps(addresses(a)))
        ok, last = direct(a, b)
        fact("HD06 and the traffic leaves the relay for the direct path", ok, last)

        for machine in [a, b]:
            machine.shutdown()
        for machine in [a, b]:
            machine.start()
        for machine in [a, b]:
            machine.wait_for_unit("multi-user.target")
        back = reaches(a, b) and reaches(b, a)
        fact("HD03 two nodes that reboot at once find each other", back and addresses(a) == at["a"] and addresses(b) == at["b"], "both ways, both families")
        ok, last = direct(a, b)
        fact("HD06 also after both rebooted", ok, last)

        give_key(late, key)
        join(late)
        late.sleep(20)
        state = json.loads(late.succeed("tailscale status --json || true"))
        verdict("HD04 a new machine does not join", state["BackendState"] != "Running" and not state.get("TailscaleIPs"), state["BackendState"])

    server.start()
    server.wait_for_unit("headscale-tailnet-users.service")

    with subtest("Headscale is back"):
        late.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=180)
        control("HD04 the new machine joins once Headscale is back", len(addresses(late)) == 2, json.dumps(addresses(late)))
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq '[.[] | select(.connectedToControl)] | length')\" = 3", timeout=180)
        same = all(addresses(machine) == at[machine.name] for machine in [a, b])
        fact("HD05 every node is where it was", same and reaches(a, b) and reaches(b, a), json.dumps(at))

    # A web front that outlives its Headscale answers 503, and that is no
    # word about the client (D296; found on real servers 2026-12-30)
    with subtest("Headscale is stopped behind a front that answers 503"):
        server.succeed("systemctl stop headscale.service")
        server.succeed("printf '%s\\n' 'import http.server, ssl' 'class H(http.server.BaseHTTPRequestHandler):' '    def do_GET(self): self.send_error(503)' '    do_POST = do_GET' 's = http.server.ThreadingHTTPServer((\"\", 443), H)' 'c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)' 'c.load_cert_chain(\"/etc/headscale-test/cert.pem\", \"/etc/headscale-test/key.pem\")' 's.socket = c.wrap_socket(s.socket, server_side=True)' 's.serve_forever()' > /tmp/front.py")
        server.succeed("systemd-run --unit=front $(command -v python3) /tmp/front.py")
        a.wait_until_succeeds("test \"$(curl -s -o /dev/null -w '%{http_code}' https://server/health)\" = 503", timeout=30)
        control("HD07 the front answers 503", True, "")
        a.shutdown()
        a.start()
        a.wait_for_unit("multi-user.target")
        back = reaches(a, b) and reaches(b, a)
        fact("HD07 a rebooted node is back while the front answers 503", back and addresses(a) == at["a"], json.dumps(addresses(a)))
        print(relay.succeed("journalctl -b -u headscale-tailnet-relay-admission --no-pager -o cat | sort | uniq -c | tail -5"))

    hostile_finish()
    print("TAILNET_HEADSCALE_DOWN_OK")
  '';
}
