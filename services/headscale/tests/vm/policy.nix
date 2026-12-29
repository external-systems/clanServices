# headscale-policy: the policy the clan's services ask for, and a relay
# (specs/headscale.md §8, D266 and D267).
#
#   server   Headscale, outside the cluster
#   relay    region 900
#   api      the cluster stub's server: listens on 6443 and 6444
#   worker   its worker: may reach api on 6443, and announce pod ranges
#   other    a worker of a second cluster
_: let
  names = ["server" "relay"];
  certs = pkgs:
    pkgs.runCommand "headscale-policy-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=server' \
        -addext "subjectAltName=${builtins.concatStringsSep "," (map (name: "DNS:${name}") names)}"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/run/headscale-test/authkey";
  tls = {
    mode = "files";
    certFile = "/etc/headscale-test/cert.pem";
    keyFile = "/etc/headscale-test/key.pem";
  };
in {
  name = "headscale-policy";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        server = {};
        relay = {};
        api = {};
        worker = {};
        other = {};
      };
      instances = {
        tailnet = {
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
                api = {};
                worker.settings.advertiseRoutes = ["10.42.7.0/24" "10.99.0.0/24"];
                other = {};
              };
            };
          };
        };
        prod = {
          module.name = "cluster-stub";
          module.input = "self";
          roles.server.machines.api = {};
          roles.worker.machines.worker = {};
        };
        lab = {
          module.name = "cluster-stub";
          module.input = "self";
          roles.worker.machines.other = {};
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq pkgs.curl pkgs.iptables];
    };
    holder = {pkgs, ...}: {
      environment.etc = {
        "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
        "headscale-test/key.pem".source = "${certs pkgs}/key.pem";
      };
    };
    listen = port: {pkgs, ...}: {
      networking.firewall.allowedTCPPorts = [port];
      systemd.services."web-${toString port}" = {
        wantedBy = ["multi-user.target"];
        script = "exec ${pkgs.python3}/bin/python3 -m http.server --bind :: ${toString port}";
      };
    };
  in {
    server.imports = [trust holder];
    relay.imports = [trust holder];
    api.imports = [trust (listen 6443) (listen 6444)];
    worker.imports = [trust (listen 6443)];
    other.imports = [trust];
  };

  testScript = ''
    import json

    start_all()

    def nodes():
        return json.loads(server.succeed("headscale nodes list -o json")) or []

    def reach(machine, address, port):
        rc, out = machine.execute(f"curl -s -o /dev/null --max-time 4 -w '%{{http_code}}' 'http://{address}:{port}/'")
        return out.strip() == "200"

    server.wait_for_unit("headscale-tailnet-users.service")
    relay.wait_for_unit("headscale-tailnet-relay.service")

    with subtest("the key command gives a machine the tags of the inventory"):
        for machine in [api, worker, other]:
            key = server.succeed(f"headscale-tailnet-key {machine.name}").strip()
            machine.succeed(f"mkdir -p /run/headscale-test && printf %s '{key}' > ${keyFile}")
            machine.execute("systemctl restart tailscaled-autoconnect.service")
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 3", timeout=120)
        tags = {n["name"]: n["owner"]["tags"] for n in nodes()}
        fact("HP01 each machine joins with the tags of the inventory", tags == {"api": ["tag:prod-server"], "worker": ["tag:prod-worker"], "other": ["tag:lab-worker"]}, json.dumps(tags))
        fact("HP02 a machine without tags gets no key here", server.execute("headscale-tailnet-key relay")[0] == 1, "exit 1")

    a4, a6 = api.succeed("tailscale ip -4").strip(), api.succeed("tailscale ip -6").strip()
    w4 = worker.succeed("tailscale ip -4").strip()

    with subtest("the policy is what the services asked for"):
        worker.wait_until_succeeds(f"curl -sf --max-time 4 -o /dev/null http://{a4}:6443/", timeout=60)
        control("HP03 a worker reaches its server on the port it asked for, both families", reach(worker, a4, 6443) and reach(worker, f"[{a6}]", 6443), a4)
        verdict("HP03 no other port", not reach(worker, a4, 6444), "6444")
        verdict("HP03 not back: the server does not reach the worker", not reach(api, w4, 6443), w4)
        verdict("HP03 a worker of another cluster does not reach the server", not reach(other, a4, 6443), a4)

    with subtest("routes"):
        server.wait_until_succeeds("headscale nodes list -o json | jq -e '.[] | select(.name == \"worker\") | .enabledRoutes | length > 0'", timeout=60)
        routes = next(n for n in nodes() if n["name"] == "worker")
        control("HP04 a part of the range its tag may announce is approved", "10.42.7.0/24" in routes["enabledRoutes"], json.dumps(routes["enabledRoutes"]))
        verdict("HP04 a range nobody gave the tag is not", "10.99.0.0/24" in routes["advertisedRoutes"] and "10.99.0.0/24" not in routes["enabledRoutes"], json.dumps(routes["advertisedRoutes"]))

    with subtest("the link"):
        link = json.loads(worker.succeed("ip -j link show tailscale0"))[0]
        fact("HP05 tailscale0 has the clan's MTU and the long queue", link["mtu"] == 1360 and link["txqlen"] == 10000, f"{link['mtu']} {link['txqlen']}")

    with subtest("the relay"):
        # no direct path: the machines may talk to the relay and the server only
        for m, peer in [(worker, "api"), (api, "worker")]:
            for tool in ["iptables", "ip6tables"]:
                m.succeed(f"{tool} -I OUTPUT -d {peer} ! -o tailscale0 -j DROP")
            m.succeed("systemctl restart tailscaled.service")
        # the ping answers through the relay and still exits 1: no direct path
        worker.wait_until_succeeds(f"(tailscale ping -c 1 --timeout 3s {a4} 2>&1 || true) | grep -F 'DERP(relay)'", timeout=60)
        worker.wait_until_succeeds(f"curl -sf --max-time 5 -o /dev/null http://{a4}:6443/", timeout=60)
        path = worker.execute(f"tailscale ping -c 1 --timeout 3s {a4} 2>&1")[1].strip()
        fact("HP06 with no direct path the traffic takes the relay", "DERP(relay)" in path and reach(worker, a4, 6443), path)
        known = server.succeed("curl -s https://server/verify -d '{\"NodePublic\":\"" + next(n["nodeKey"] for n in nodes() if n["name"] == "api") + "\"}'")
        stranger = server.succeed("curl -s https://server/verify -d '{\"NodePublic\":\"nodekey:" + "11" * 32 + "\"}'")
        control("HP07 the relay's question about a machine of the tailnet is answered yes", json.loads(known)["Allow"] is True, known)
        verdict("HP07 and about a stranger no", json.loads(stranger)["Allow"] is False, stranger)

    hostile_finish()
    print("HEADSCALE_POLICY_OK")
  '';
}
