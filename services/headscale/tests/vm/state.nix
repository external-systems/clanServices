# headscale-state: a disk that lost everything is restored from a backup
# (specs/headscale.md §8, D265).
#
#   server   Headscale, a client of itself, and a client of clan-core's
#            `borgbackup` with a repository on its own disk
{pkgs, ...}: let
  repo = "/var/borg/headscale";
  certs = pkgs.runCommand "headscale-state-certs" {nativeBuildInputs = [pkgs.openssl];} ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=server' \
      -addext "subjectAltName=DNS:server"
    mkdir -p $out
    cp key.pem cert.pem $out
  '';
in {
  name = "headscale-state";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines.server = {};
      instances = {
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.server.settings = {
              serverUrl = "https://server";
              baseDomain = "tail.test";
              overrideLocalDns = false;
              tls = {
                mode = "files";
                certFile = "/etc/headscale-test/cert.pem";
                keyFile = "/etc/headscale-test/key.pem";
              };
            };
            client.machines.server.settings.tags = ["tag:cache"];
          };
        };
        borgbackup = {
          module.name = "borgbackup";
          module.input = "self";
          roles.client.machines.server.settings.destinations.disk.repo = repo;
        };
      };
    };
  };

  nodes.server = {
    security.pki.certificateFiles = ["${certs}/cert.pem"];
    environment = {
      systemPackages = [pkgs.jq];
      etc = {
        "headscale-test/cert.pem".source = "${certs}/cert.pem";
        "headscale-test/key.pem" = {
          source = "${certs}/key.pem";
          user = "headscale";
          mode = "0400";
        };
      };
    };
    systemd.tmpfiles.rules = ["d /var/borg 0700 root root -"];
  };

  testScript = ''
    import json

    def nodes():
        return json.loads(server.succeed("headscale nodes list -o json")) or []

    def joined():
        server.wait_until_succeeds("tailscale status --json | jq -e '.BackendState == \"Running\" and .Self.Online'", timeout=120)
        return server.succeed("tailscale ip -4").strip()

    server.start()
    server.wait_for_unit("headscale-tailnet-users.service")

    with subtest("the backup (D265)"):
        address = joined()
        noise = server.succeed("sha256sum < /var/lib/headscale/noise_private.key")
        server.succeed("borgbackup-create >&2")
        # it starts the job and does not wait for it
        server.wait_until_succeeds("test \"$(systemctl show -P ActiveState borgbackup-job-disk)\" = inactive", timeout=60)
        server.succeed("test \"$(systemctl show -P Result borgbackup-job-disk)\" = success")
        archives = json.loads(server.succeed("borgbackup-list"))
        fact("HS14 clan-core's borgbackup takes the state with nothing set in this service", len(archives) == 1, json.dumps(archives))
        kept = server.succeed(f"borg-job-disk list --short ::{archives[0]['name'].split('::')[-1]}")
        fact("HS14 the backup holds the database and the server's keys", all(f"headscale-backup/{f}" in kept for f in ["db.sqlite", "noise_private.key", "derp_server_private.key"]), kept)

    with subtest("the copy holds private keys (D265)"):
        copy = "/var/lib/headscale-backup"
        for file in ["db.sqlite", "noise_private.key", "derp_server_private.key"]:
            control(f"HS16 root reads {file}", server.execute(f"head -c1 {copy}/{file} >/dev/null")[0] == 0, file)
            rc, out = server.execute(f"su -s /bin/sh nobody -c 'head -c1 {copy}/{file}' 2>&1 >/dev/null")
            verdict(f"HS16 another user does not read {file} from the copy", rc != 0 and "Permission denied" in out, f"rc={rc} {out.strip()!r}")

    with subtest("the restore on an empty disk (D265)"):
        server.succeed("systemctl stop headscale.service")
        server.succeed("rm -rf /var/lib/headscale/* /var/lib/headscale-backup")
        server.succeed("systemctl start headscale-tailnet-users.service")
        control("HS15 without the restore the machine is unknown", nodes() == [], json.dumps(nodes()))
        server.succeed(f"NAME='{archives[0]['name']}' FOLDERS=/var/lib/headscale-backup borgbackup-restore >&2")
        server.succeed("post-restore-headscale")
        server.wait_for_unit("headscale.service")
        again = joined()
        fact("HS15 the machine is back at its address without a new key", again == address and [n["addresses"][0] for n in nodes()] == [address], f"{address} {again}")
        fact("HS15 the server is the one clients know", server.succeed("sha256sum < /var/lib/headscale/noise_private.key") == noise, noise.strip())

    hostile_finish()
    print("HEADSCALE_STATE_OK")
  '';
}
