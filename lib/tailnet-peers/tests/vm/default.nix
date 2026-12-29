# tailnet-peers: a worker finds its servers by tag (lib/tailnet-peers,
# specs/tailnet-services.md §3.2, D271).
#
#   head     Headscale and its relay
#   relay    a relay, for the reboot without Headscale
#   api1     a server of the cluster `prod`
#   api2     another one, which joins later
#   fake     calls itself api1 and is a server of no cluster
#   worker   the machine under test: a worker of `prod`
_: let
  certs = pkgs:
    pkgs.runCommand "tailnet-peers-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=head' \
        -addext "subjectAltName=DNS:head,DNS:relay"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/var/lib/headscale-test/authkey";
  tls = {
    mode = "files";
    certFile = "/etc/headscale-test/cert.pem";
    keyFile = "/etc/headscale-test/key.pem";
  };
in {
  name = "tailnet-peers";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        head = {};
        relay = {};
        api1 = {};
        api2 = {};
        fake = {};
        worker = {};
      };
      instances = {
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.head.settings = {
              serverUrl = "https://head";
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
                api1 = {};
                api2 = {};
                fake = {};
                worker = {};
              };
            };
          };
        };
        prod = {
          module.name = "cluster-stub";
          module.input = "self";
          roles = {
            server.machines = {
              api1 = {};
              api2 = {};
            };
            worker.machines.worker = {};
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq];
    };
    holder = {pkgs, ...}: {
      environment.etc = {
        "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
        "headscale-test/key.pem".source = "${certs pkgs}/key.pem";
      };
    };
  in {
    head.imports = [trust holder];
    relay.imports = [trust holder];
    api1.imports = [trust];
    api2.imports = [trust];
    fake.imports = [trust];
    worker = {pkgs, ...}: {
      imports = [trust ../../default.nix];
      clanServices.tailnetPeers.queries.api = {
        tags = ["tag:prod-server"];
        run = pkgs.writeShellScript "peers-changed" ''
          ${pkgs.jq}/bin/jq -c '[.peers[].ipv4]' "$1" >> /var/lib/peers-log
        '';
      };
    };
  };

  testScript = ''
    import json

    start_all()

    def join(machine, key):
        machine.wait_for_unit("tailscaled.service")
        machine.succeed(f"mkdir -p /var/lib/headscale-test && printf %s '{key}' > ${keyFile} && sync")
        machine.succeed("systemctl restart --no-block tailscaled-autoconnect.service")
        machine.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        v4, v6 = machine.succeed("tailscale ip").split()
        return {"ipv4": v4, "ipv6": v6}

    def found():
        return json.loads(worker.succeed("cat /run/tailnet-peers/api.json"))

    def peers():
        return sorted(peer["ipv4"] for peer in found()["peers"])

    def wait_peers(wanted, timeout):
        text = json.dumps(sorted(wanted))
        worker.wait_until_succeeds(f"jq -e '([.peers[].ipv4] | sort) == {text}' /run/tailnet-peers/api.json", timeout=timeout)

    def runs():
        return worker.succeed("cat /var/lib/peers-log").split()

    head.wait_for_unit("headscale-tailnet-users.service")
    relay.wait_for_unit("headscale-tailnet-relay.service")
    keys = {name: head.succeed(f"headscale-tailnet-key {name}").strip() for name in ["api1", "api2", "worker"]}

    with subtest("a machine finds its servers"):
        verdict("TP06 the unit is not up before the machine has joined", worker.execute("systemctl is-active tailnet-peers.service")[1].strip() == "activating", "activating")
        api1_at = join(api1, keys["api1"])
        me = join(worker, keys["worker"])
        wait_peers([api1_at["ipv4"]], 30)
        worker.wait_for_unit("tailnet-peers.service")
        now = found()
        control("TP06 it is up once it knows its own addresses and its command ran", now["self"] == me and len(runs()) >= 1, json.dumps(now["self"]))
        control("TP01 a machine with the tag is found, both families", now["peers"] == [api1_at], json.dumps(now["peers"]))

        # the policy shows the worker every machine now, whatever its tag
        plain = head.succeed("headscale auth keys create tailnet --expiry 1h").strip()
        fake.succeed("hostnamectl set-hostname --transient api1")
        fake_at = join(fake, plain)
        fake.succeed("tailscale set --hostname=api1")
        fake.wait_until_succeeds(f"tailscale ping -c 1 --timeout 3s {me['ipv4']}", timeout=60)
        worker.wait_until_succeeds(f"tailscale status --json | jq -e '[.Peer[].TailscaleIPs[0]] | index(\"{fake_at['ipv4']}\") != null'", timeout=60)
        worker.sleep(3)
        verdict("TP01 a machine that calls itself like a server is not", peers() == [api1_at["ipv4"]], json.dumps(peers()))

    with subtest("a new server"):
        before = len(runs())
        api2_at = join(api2, keys["api2"])
        wait_peers([api1_at["ipv4"], api2_at["ipv4"]], 15)
        worker.sleep(3)
        both = sorted([api1_at["ipv4"], api2_at["ipv4"]])
        fact("TP02 it is found with no change on the worker, and the command ran once", len(runs()) == before + 1, f"{runs()}")

    with subtest("tailscaled goes away"):
        before = len(runs())
        worker.succeed("systemctl stop tailscaled.service")
        worker.sleep(5)
        gone = peers()
        worker.succeed("systemctl start tailscaled.service")
        worker.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=60)
        worker.sleep(5)
        fact("TP03 the peers stand while tailscaled is stopped and when it is back", gone == both and peers() == both and len(runs()) == before, f"{gone} {runs()}")

    with subtest("a reboot without Headscale"):
        worker.succeed("sync")
        head.crash()
        worker.shutdown()
        worker.start()
        worker.wait_for_unit("tailnet-peers.service", timeout=90)
        fact("TP04 the peers are there after a reboot while Headscale is off", peers() == both and found()["self"] == me, json.dumps(found()))
        head.start()
        head.wait_for_unit("headscale-tailnet-users.service")

    with subtest("servers leave"):
        def delete(name):
            node = head.succeed(f"headscale nodes list -o json | jq -r '.[] | select(.owner.tags != null) | select(.name == \"{name}\") | .id'").split()[0]
            head.succeed(f"headscale nodes delete {node} --force")
        delete("api2")
        wait_peers([api1_at["ipv4"]], 90)
        fact("TP05 a deleted server is gone from the file", True, json.dumps(peers()))
        delete("api1")
        worker.wait_until_succeeds("journalctl -u tailnet-peers.service | grep -F 'the last 1 stand'", timeout=90)
        fact("TP05 the last one stands", peers() == [api1_at["ipv4"]], json.dumps(peers()))

    hostile_finish()
    print("TAILNET_PEERS_OK")
  '';
}
