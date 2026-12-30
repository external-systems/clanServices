# ingress-tailnet-logs: a scan of a proxy in a cluster on the tailnet is a
# ban on every node, and no address of the tailnet is in the config (D294).
#
#   alpha   the k3s server: Envoy in a pod, the role `bouncer`
#   beta    an agent, the role `bouncer`
#   watch   a tailnet client, no node: the role `reader`, and the Local API
#   other   a tailnet client with no part in it
#   client  the outside
#   head    Headscale
{lib, ...}: let
  base = import ../../../../lib/kube-cluster/tests/vm/tailnet-base.nix {
    inherit lib;
    distro = "k3s";
    servers = ["alpha"];
    workers = ["beta"];
    guests = ["watch" "other"];
    outsiders = ["client"];
  };
  envoy = import ./envoy.nix;
  inherit (envoy) port;
  # by the order of the names: alpha, beta, client, head, other, watch
  public4 = "192.168.1.1";
  public6 = "2001:db8:1::1";
in {
  name = "ingress-tailnet-logs";

  clan = lib.recursiveUpdate base.clan {
    directory = ./.;
    inventory.instances.guard = {
      module.name = "ingress";
      module.input = "self";
      roles = {
        reader.machines.watch.settings = {
          cluster = "k3s";
          proxies.web = {
            namespace = "gateway";
            selector = "component=proxy";
          };
        };
        bouncer.machines = {
          alpha.settings.localApi = "watch";
          beta.settings.localApi = "watch";
        };
      };
    };
  };

  nodes =
    base.nodes
    // {
      alpha.imports = [base.nodes.alpha envoy.node];
      client = {pkgs, ...}: {environment.systemPackages = [pkgs.curl];};
      watch = {pkgs, ...}: {
        imports = [base.nodes.watch];
        environment.systemPackages = [pkgs.curl];
        virtualisation.memorySize = 1536;
      };
    };

  testScript =
    base.script
    + ''
      import time

      PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]
      FROM = {name: f"192.168.1.{number}" for name, number in [("good", 60), ("first", 61), ("rolled", 62), ("rebooted", 63), ("again", 64)]}
      FROM6 = "2001:db8:1:6::6"

      def url(source, path=""):
          host = "[${public6}]" if ":" in source else "${public4}"
          return f"http://{host}:${toString port}/{path}"

      def status(source):
          return client.execute(f"curl -s --max-time 4 --interface {source} -o /dev/null -w '%{{http_code}}' {url(source)}")[1].strip()

      def scan(source):
          urls = " ".join(f"-o /dev/null {url(source, path)}" for path in PATHS)
          # a ban that comes meanwhile stops every request after it
          client.execute(f"timeout 8 curl -s --max-time 4 --interface {source} {urls}")

      def banned(machine, address):
          family = "6" if ":" in address else "4"
          return machine.execute(f"nft get element inet ingress-bans banned{family} '{{ {address} }}'")[0] == 0

      def report():
          for machine, command in [
              (watch, "systemctl status 'ingress-*' --no-pager | head -60; cat /run/ingress-logs-guard-servers/servers.cfg; journalctl -b -u ingress-logs-guard-api -u ingress-crowdsec --no-pager | tail -40; ingress-cscli bouncers list; ingress-cscli decisions list; curl -s http://127.0.0.1:17991/metrics | grep -i envoy | head"),
              (alpha, f"nft list table {TABLE} | head -60; cat /run/ingress-crowdsec-api/env; journalctl -b -u ingress-bouncer -u tailnet-peers --no-pager | tail -40"),
          ]:
              print(f"--- {machine.name}\n{machine.execute(command + ' 2>&1')[1]}")

      def ban_everywhere(what, source, element=None, limit=60):
          """A scan is a ban on both nodes. Scans again: the log may be
          read anew only a moment after an outage."""
          started = time.monotonic()
          while time.monotonic() - started < limit:
              scan(source)
              # a bouncer asks every 10 s
              for _ in range(15):
                  if all(banned(machine, element or source) for machine in [alpha, beta]):
                      took = round(time.monotonic() - started, 1)
                      print(f"FINDING {what}: banned on both nodes after {took} s")
                      assert status(source) == "000", what
                      assert status(FROM["good"]) == "200", what
                      return
                  time.sleep(1)
          report()
          raise AssertionError(f"{what}: no ban after {limit} s")

      def envoy_runs():
          alpha.wait_until_succeeds(f"{KUBECTL} rollout status -n gateway deployment/envoy --timeout=10s", timeout=240)
          client.wait_until_succeeds(f"curl -sf --max-time 4 --interface {FROM['good']} {url(FROM['good'])}", timeout=90)

      client.wait_for_unit("multi-user.target")
      for address in FROM.values():
          client.succeed(f"ip addr add {address}/24 dev eth1")
      client.succeed(f"ip addr add {FROM6}/128 dev eth1 nodad")

      with subtest("the reader starts before it knows a server"):
          watch.wait_for_unit("ingress-crowdsec.service", timeout=180)
          watch.fail("test -e /run/ingress-logs-guard-servers/servers.cfg")
          assert watch.succeed("systemctl list-units --failed --no-legend 'ingress-*'").strip() == ""

      for name, machine in [("alpha", alpha), ("beta", beta), ("watch", watch)]:
          join(machine, key_of(name))
      join(other, head.succeed("headscale auth keys create tailnet --expiry 1h").strip())
      ready(alpha, ["alpha", "beta"])
      alpha.succeed(f"ip route replace {FROM6}/128 dev eth1")
      alpha.wait_until_succeeds(f"{KUBECTL} get rolebinding -n gateway clan-logs-guard", timeout=300)
      alpha.succeed(f"{KUBECTL} label namespace gateway pod-security.kubernetes.io/enforce=privileged")
      # Envoy is on the machine the outside dials
      alpha.succeed("sed 's/\"hostNetwork\":true/\"hostNetwork\":true,\"nodeName\":\"alpha\"/' /etc/workload.json > /tmp/workload.json")
      alpha.succeed(f"{KUBECTL} apply -f /tmp/workload.json")
      envoy_runs()

      with subtest("both nodes find the Local API by its tag"):
          address = watch.succeed("tailscale ip -4").strip()
          for machine in [alpha, beta]:
              machine.wait_until_succeeds(f"grep -x INGRESS_LAPI={address} /run/ingress-crowdsec-api/env", timeout=60)
          try:
              watch.wait_until_succeeds("test $(ingress-cscli bouncers list -o json | grep -c '\"last_pull\": \"2') -ge 3", timeout=120)
          except Exception:
              report()
              raise

      with subtest("a scan is a ban on every node"):
          assert {status(source) for source in FROM.values()} == {"200"}
          ban_everywhere("a scan", FROM["first"], limit=120)
          ban_everywhere("a scan over IPv6", FROM6, "2001:db8:1:6::")

      with subtest("who else is let in"):
          watch_ip = watch.succeed("tailscale ip -4").strip()
          alpha_ip = alpha.succeed("tailscale ip -4").strip()
          # controls: the ones the tags name
          assert opens(alpha, watch_ip, 17990)
          assert opens(watch, alpha_ip, 6443)
          # a client of the tailnet with no part in it
          assert not opens(other, watch_ip, 17990)
          assert not opens(other, alpha_ip, 6443)
          # still so after a reload of the firewall
          watch.succeed("systemctl reload nftables.service")
          assert opens(alpha, watch_ip, 17990)
          assert not opens(other, watch_ip, 17990)
          # the reader reaches the API, and nothing else of the server
          assert not opens(watch, alpha_ip, 10250)
          # the outside
          assert not opens(client, "192.168.1.6", 17990)
          assert not opens(client, "${public4}", 6443)

      with subtest("a machine that is in the tailnet already gets a tag"):
          # it belongs to a user until now, and the command would ask
          head.succeed("timeout 20 headscale nodes tags set other tag:crowdsec-user-watch --force")
          other_ip = other.succeed("tailscale ip -4").strip()
          watch.wait_until_succeeds(f"nft get element inet ingress-crowdsec-users users4 '{{ {other_ip} }}'", timeout=60)
          assert opens(other, watch_ip, 17990)
          assert not opens(other, alpha_ip, 6443)

      with subtest("the tailnet itself is never banned"):
          code, out = watch.execute(f"ingress-cscli decisions add --ip {alpha_ip} --duration 1h 2>&1")
          time.sleep(15)
          print(f"a ban of a node by hand: {code} {out}")
          assert opens(watch, alpha_ip, 6443)
          assert opens(alpha, watch_ip, 17990)

      with subtest("a new pod is read with no deploy"):
          alpha.succeed(f"{KUBECTL} rollout restart -n gateway deployment/envoy")
          envoy_runs()
          ban_everywhere("a new pod", FROM["rolled"])

      with subtest("the reader is away: the bans hold"):
          watch.crash()
          time.sleep(20)
          assert status(FROM["first"]) == "000"
          assert status(FROM["good"]) == "200"
          for machine in [alpha, beta]:
              assert banned(machine, FROM["first"])

      with subtest("a node restarts while the reader is away"):
          # the one API server is away: the operator on the other node gives up
          expect_daemon_abort(r"Leader election lost, shutting down")
          expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
          alpha.shutdown()
          alpha.start()
          ready(alpha, ["alpha", "beta"])
          alpha.succeed(f"ip route replace {FROM6}/128 dev eth1")
          envoy_runs()
          assert status(FROM["good"]) == "200"

      with subtest("the reader is back: bans old and new"):
          watch.start()
          watch.wait_for_unit("ingress-crowdsec.service", timeout=180)
          ban_everywhere("after the reader's restart", FROM["again"], limit=180)
          alpha.wait_until_succeeds(f"nft get element inet ingress-bans banned4 '{{ {FROM['first']} }}'", timeout=90)
          for machine in [alpha, beta, watch]:
              failed = machine.succeed("systemctl --failed --no-legend").strip()
              assert failed == "", f"{machine.name}: {failed}"
      print("INGRESS_TAILNET_LOGS_OK")
    '';
}
