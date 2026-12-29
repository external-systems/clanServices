# attic: the service on real machines (specs/attic.md §8; D121, D122, D127).
# Offline: a self-signed certificate stands in for Let's Encrypt.
#
#   server   Headscale (server), its own tailnet client tagged
#            `tag:cache` with the key it makes itself, and atticd
#   pc       a tailnet client of the instance's user and an attic client
#            that pushes to the `dev` cache (watch-store, D127); the
#            server pushes there too, with a token it mints itself
#   ci       a bare machine that joins like a GitHub runner: an
#            ephemeral key tagged `tag:ci`, the tokens the owner hands out
_: let
  certs = pkgs:
    pkgs.runCommand "attic-test-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=server' \
        -addext "subjectAltName=DNS:server"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/run/attic-test/authkey";
  devTokenFile = "/run/attic-test/dev";
  url = "http://server.tail.test:8080";
in {
  name = "attic";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        server = {};
        pc = {};
        ci = {};
      };
      instances = {
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.server.settings = {
              serverUrl = "https://server";
              baseDomain = "tail.test";
              tls = {
                mode = "files";
                certFile = "/etc/headscale-test/cert.pem";
                keyFile = "/etc/headscale-test/key.pem";
              };
            };
            client.machines = {
              server.settings.tags = ["tag:cache"];
              pc.settings.authKeyFile = keyFile;
            };
          };
        };
        cache = {
          module.name = "attic";
          module.input = "self";
          roles = {
            server = {
              machines.server.settings = {
                inherit url;
                caches = {
                  public.public = true;
                  private.public = false;
                  dev = {
                    public = false;
                    everyClient = false;
                    upstreamKeyNames = ["cache.nixos.org-1" "cache-public-1" "cache-private-1"];
                  };
                };
                tokens = {
                  ci-public = {
                    pull = ["public"];
                    push = ["public"];
                  };
                  pull-private.pull = ["public" "private"];
                  dev = {
                    pull = ["public" "private" "dev"];
                    push = ["dev"];
                  };
                };
              };
              # the suite reads the tokens the owner would hand out
              extraModules = [./deploy-tokens.nix];
            };
            client.machines = {
              pc.settings = {
                push = "dev";
                pushTokenFile = devTokenFile;
              };
              server.settings.push = "dev";
            };
          };
        };
      };
    };
  };

  nodes = let
    common = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq pkgs.curl pkgs.netcat];
      nix.settings.experimental-features = ["nix-command"];
      virtualisation.memorySize = 1536;
    };
  in {
    server = {pkgs, ...}: {
      imports = [common];
      environment = {
        # holds a lock on attic's database (AT15)
        systemPackages = [pkgs.sqlite];
        etc = {
          "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
          "headscale-test/key.pem" = {
            source = "${certs pkgs}/key.pem";
            user = "headscale";
            mode = "0400";
          };
        };
      };
      # a port that is not the cache's: CI must not reach it
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [9000];
      systemd.services.other = {
        wantedBy = ["multi-user.target"];
        script = "exec ${pkgs.python3}/bin/python3 -m http.server 9000 --directory /etc";
      };
    };
    pc = {pkgs, ...}: {
      imports = [common];
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [9000];
      systemd.services.other = {
        wantedBy = ["multi-user.target"];
        script = "exec ${pkgs.python3}/bin/python3 -m http.server 9000 --directory /etc";
      };
    };
    # a GitHub runner: nothing of the clan beyond the machine itself
    ci = {pkgs, ...}: {
      imports = [common];
      services.tailscale.enable = true;
      environment.systemPackages = [pkgs.attic-client];
    };
  };

  testScript = ''
    import json

    start_all()

    def nodes():
        return json.loads(server.succeed("headscale nodes list -o json")) or []

    def tsip(machine):
        return machine.succeed("tailscale ip -4").strip()

    def reach(src, ip, port):
        rc, _ = src.execute(f"curl -s -o /dev/null --max-time 5 http://{ip}:{port}/")
        return rc == 0

    server.wait_for_unit("headscale-tailnet-users.service")
    server.wait_for_unit("attic-cache-caches.service")

    with subtest("the server joins its own tailnet, tagged, with no var"):
        server.wait_until_succeeds("tailscale status --json | jq -e '.BackendState == \"Running\"'", timeout=120)
        me = next(n for n in nodes() if n["name"] == "server")
        tags = me["owner"]["tags"]
        fact("AT01 the server joins its own tailnet with the key it made, tagged tag:cache", "tag:cache" in tags, json.dumps(tags))

    user_key = server.succeed("headscale auth keys create tailnet --reusable --expiry 1h").strip()
    ci_key = server.succeed("headscale auth keys create tag:ci --reusable --ephemeral --expiry 1h").strip()
    pull = server.succeed("cat /run/secrets/per-machine/server/attic-cache-tokens/pull-private").strip()
    push = server.succeed("cat /run/secrets/per-machine/server/attic-cache-tokens/ci-public").strip()
    dev = server.succeed("cat /run/secrets/per-machine/server/attic-cache-tokens/dev").strip()

    pc.succeed(f"mkdir -p /run/attic-test && printf %s '{user_key}' > ${keyFile} && printf %s '{dev}' > ${devTokenFile}")
    pc.succeed("systemctl restart tailscaled-autoconnect.service attic-cache-netrc.service attic-cache-watch-store.service")
    ci.succeed(f"tailscale up --login-server https://server --authkey '{ci_key}' --hostname ci --accept-dns=false")
    server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 3", timeout=120)
    server_ip, pc_ip = tsip(server), tsip(pc)
    # the runner resolves the cache like org-ci does: tailscale ip into /etc/hosts
    # (NixOS links /etc/hosts into the store; a runner's is a plain file)
    ci.succeed(f"{{ cat /etc/hosts; echo '{server_ip} server.tail.test'; }} > /tmp/hosts && rm /etc/hosts && mv /tmp/hosts /etc/hosts")

    with subtest("the CI tag reaches the cache port and nothing else"):
        ci.wait_until_succeeds("curl -sf --max-time 5 ${url}/public/nix-cache-info", timeout=90)
        fact("AT02 a CI node reaches the cache over the tailnet", True, server_ip)
        verdict("AT03 a CI node does not reach another port of the cache node", not reach(ci, server_ip, 9000), f"{server_ip}:9000")
        pc.wait_until_succeeds(f"curl -s -o /dev/null --max-time 5 http://{server_ip}:9000/", timeout=60)
        control("AT03 a user's node reaches that port", reach(pc, server_ip, 9000), f"{server_ip}:9000")
        verdict("AT04 a CI node does not reach a user's node", not reach(ci, pc_ip, 9000), f"{pc_ip}:9000")
        server.wait_until_succeeds(f"curl -s -o /dev/null --max-time 5 http://{pc_ip}:9000/", timeout=60)
        control("AT04 the tagged cache node reaches the user's node", reach(server, pc_ip, 9000), f"{pc_ip}:9000")

    with subtest("the cache port opens on the tailnet only"):
        eth = server.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        verdict("AT05 the cache port is closed off the tailnet", not reach(pc, eth, 8080), f"{eth}:8080")
        control("AT05 the same client reaches it over the tailnet", reach(pc, server_ip, 8080), f"{server_ip}:8080")

    with subtest("tokens: a pull token cannot push, the CI token pushes"):
        ci.succeed("echo attic-suite-$RANDOM > /tmp/payload")
        path = ci.succeed("nix-store --add /tmp/payload").strip()
        ci.succeed(f"attic login ro ${url} '{pull}'")
        rc, out = ci.execute(f"attic push ro:public {path} 2>&1")
        verdict("AT06 a pull-only token cannot push", rc != 0, out.strip()[-200:])
        ci.succeed(f"attic login ci ${url} '{push}'")
        rc, out = ci.execute(f"attic push ci:public {path} 2>&1")
        control("AT06 the CI token pushes the same path", rc == 0, out.strip()[-200:])

    with subtest("the private cache needs a token"):
        code = ci.succeed("curl -s -o /dev/null -w '%{http_code}' --max-time 5 ${url}/private/nix-cache-info").strip()
        verdict("AT07 the private cache refuses a pull without a token", code in ("401", "403", "404"), code)
        code = ci.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 5 -H 'Authorization: Bearer {pull}' ${url}/private/nix-cache-info").strip()
        control("AT07 the pull token reads it", code == "200", code)

    with subtest("a client substitutes what CI pushed, signed with the var's key"):
        h = path.split("/")[-1].split("-")[0]
        sig = ci.succeed(f"curl -sf ${url}/public/{h}.narinfo | grep '^Sig:' | cut -d' ' -f2 | cut -d: -f1").strip()
        fact("AT08 attic signs with the key from the clan var", sig == "cache-public-1", sig)
        pc.succeed(f"nix-store -r {path}")
        fact("AT09 the client substitutes the path from the cache and trusts its key", True, path)

    def in_dev(machine, p):
        h = p.split("/")[-1].split("-")[0]
        code = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 5 -H 'Authorization: Bearer {dev}' ${url}/dev/{h}.narinfo").strip()
        return code == "200"

    with subtest("dev machines push what they build to the dev cache (D127)"):
        server.wait_for_unit("attic-cache-watch-store.service")
        pc.wait_for_unit("attic-cache-watch-store.service")
        spath = server.succeed("echo server-build-$RANDOM > /tmp/s && nix-store --add /tmp/s").strip()
        server.wait_until_succeeds(f"curl -sf -H 'Authorization: Bearer {dev}' ${url}/dev/{spath.split('/')[-1].split('-')[0]}.narinfo", timeout=120)
        sig = server.succeed(f"curl -sf -H 'Authorization: Bearer {dev}' ${url}/dev/{spath.split('/')[-1].split('-')[0]}.narinfo | grep '^Sig:' | cut -d' ' -f2 | cut -d: -f1").strip()
        fact("AT11 the server's own build reaches the dev cache by itself, with the token it minted", sig == "cache-dev-1", sig)
        ppath = pc.succeed("echo pc-build-$RANDOM > /tmp/p && nix-store --add /tmp/p").strip()
        pc.wait_until_succeeds(f"curl -sf -H 'Authorization: Bearer {dev}' ${url}/dev/{ppath.split('/')[-1].split('-')[0]}.narinfo", timeout=120)
        server.succeed(f"nix-store -r {ppath}")
        fact("AT12 a PC's build reaches the dev cache and another dev machine substitutes it", True, ppath)

    with subtest("CI never reads the dev cache; upstream paths are not re-pushed"):
        code = ci.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 5 -H 'Authorization: Bearer {push}' ${url}/dev/nix-cache-info").strip()
        verdict("AT13 a CI token cannot pull the dev cache", code in ("401", "403", "404"), code)
        code = ci.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 5 -H 'Authorization: Bearer {dev}' ${url}/dev/nix-cache-info").strip()
        control("AT13 the dev token reads it", code == "200", code)
        # `path` came to the pc from the public cache (AT09), before ppath:
        # the watcher has seen both
        verdict("AT14 a path signed by the public cache is not pushed to dev", not in_dev(ci, path), path)
        control("AT14 the pc's own build is there", in_dev(ci, ppath), ppath)

    with subtest("the caches unit retries while the database is locked"):
        db = "/var/lib/atticd/server.db"
        server.succeed(f"test -e {db}")
        server.succeed(f"systemd-run --unit=db-lock --collect -E PATH=\"$PATH\" sh -c \"(echo '.timeout 20000'; echo 'BEGIN EXCLUSIVE;'; sleep 600) | sqlite3 {db}\"")
        server.wait_until_fails(f"sqlite3 {db} 'BEGIN IMMEDIATE; ROLLBACK;'", timeout=60)
        server.succeed("systemctl restart --no-block attic-cache-caches.service")
        server.wait_until_succeeds("test \"$(systemctl show -P NRestarts attic-cache-caches.service)\" -ge 1", timeout=120)
        server.fail("systemctl is-active attic-cache-caches.service")
        server.succeed("systemctl stop db-lock.service")
        server.wait_until_succeeds("systemctl is-active attic-cache-caches.service", timeout=120)
        fact("AT15 the caches unit fails on a locked database and recovers by itself", True, server.succeed("systemctl show -P NRestarts attic-cache-caches.service").strip())

    with subtest("the database has statistics for its query plans"):
        plan = "sqlite3 /var/lib/atticd/server.db \"EXPLAIN QUERY PLAN SELECT id FROM chunk WHERE chunk_hash = 'x' AND state = 'V' LIMIT 1\""
        before = server.succeed(plan)
        control("AT16 without statistics SQLite picks the index by state", "idx-chunk-state-holders" in before, before)
        server.succeed("systemctl is-active attic-cache-statistics.timer")
        server.succeed("systemctl start attic-cache-statistics.service")
        after = server.succeed(plan)
        verdict("AT16 a chunk is found by its hash", "idx-chunk-chunk-hash" in after, after)
        fact("AT16 atticd still serves", in_dev(ci, ppath), ppath)

    with subtest("an ephemeral CI node leaves when it logs out"):
        ci.succeed("tailscale logout")
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 2", timeout=120)
        fact("AT10 the ephemeral CI node is gone after logout", True, "")

    hostile_finish()
    print("ATTIC_OK")
  '';
}
