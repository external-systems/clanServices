# Elastic workers (specs/tailnet-services.md §9). `gamma` and `delta` are
# machines made from the image: `client`, which is also the provider, tells
# each its id and its user data. `alpha`, `beta` and the entry `gate` get no
# deploy and no command while they come and go.
{
  lib,
  distro,
}: let
  images = ["gamma" "delta"];
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta"];
    elastic = images;
  };
  inherit (base) vip4;
  port = 8091;
  # by the order of the names: alpha, beta, client, delta, gamma, gate, head
  provider = "192.168.1.3";
  addresses = {
    delta = "192.168.1.4";
    gamma = "192.168.1.5";
  };
  nodeTimeout = 60;
  # two pods, and one of them must always run
  app = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata.name = "app";
        spec = {
          replicas = 2;
          selector.matchLabels.app = "app";
          template = {
            metadata.labels.app = "app";
            spec = {
              nodeSelector."clan.lol/elastic" = "true";
              terminationGracePeriodSeconds = 1;
              topologySpreadConstraints = [
                {
                  maxSkew = 1;
                  topologyKey = "kubernetes.io/hostname";
                  whenUnsatisfiable = "ScheduleAnyway";
                  labelSelector.matchLabels.app = "app";
                }
              ];
              containers = [
                {
                  name = "app";
                  image = "busybox:1.36.1";
                  imagePullPolicy = "IfNotPresent";
                  command = ["sleep" "86400"];
                  # as slow as a real one: with a quick start the moment
                  # without any pod is too short to be seen
                  readinessProbe = {
                    exec.command = ["true"];
                    initialDelaySeconds = 10;
                    periodSeconds = 1;
                  };
                }
              ];
            };
          };
        };
      }
      {
        apiVersion = "policy/v1";
        kind = "PodDisruptionBudget";
        metadata.name = "app";
        spec = {
          minAvailable = 1;
          selector.matchLabels.app = "app";
        };
      }
    ];
  };
in {
  clan = lib.recursiveUpdate base.clan {
    inventory.instances = {
      tailnet.roles.server.machines.head.settings.ephemeralTimeout = "90s";
      ${distro}.roles = {
        server.settings.elastic = {inherit nodeTimeout;};
        elastic.settings.elastic.drainTimeout = 40;
      };
    };
  };
  nodes =
    base.nodes
    // {
      # A machine that dies closes nothing: Headscale counts it as offline
      # once the kernel gives up on its connection, by default after some
      # 16 minutes. Here after about 100 s, so the suite sees the end of it.
      head = {
        imports = [base.nodes.head];
        boot.kernel.sysctl."net.ipv4.tcp_retries2" = 8;
      };
      alpha.imports = [base.nodes.alpha {environment.etc."tailnet/app.json".text = app;}];
      client = {pkgs, ...}: {
        imports = [base.nodes.client];
        networking.firewall.allowedTCPPorts = [port];
        # every machine finds its own answers, by the address it asks from
        systemd.services.metadata = {
          description = "The provider's metadata service";
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            RuntimeDirectory = "metadata";
            RuntimeDirectoryPreserve = true;
            ExecStart = "${pkgs.python3}/bin/python3 ${pkgs.writeText "metadata.py" ''
              import http.server
              import pathlib


              class Handler(http.server.BaseHTTPRequestHandler):
                  def do_GET(self):
                      path = pathlib.Path("/run/metadata", self.client_address[0], self.path.rsplit("/", 1)[-1])
                      found = path.is_file()
                      self.send_response(200 if found else 404)
                      self.end_headers()
                      self.wfile.write(path.read_bytes() if found else b"")


              http.server.HTTPServer(("0.0.0.0", ${toString port}), Handler).serve_forever()
            ''}";
          };
        };
      };
    }
    // lib.genAttrs images (name: {
      imports = [base.nodes.${name}];
      clanServices.elastic.metadata = "http://${provider}:${toString port}/hetzner/v1";
    });
  testScript =
    base.script
    + ''
      import time

      ADDRESS = json.loads('${builtins.toJSON addresses}')

      def user_data(image):
          """What the admin does for one machine: a key of the Headscale
          server, handed to a server of the cluster."""
          return alpha.succeed(f"echo {key_of(image)} | ${distro}-${distro}-user-data")

      def order(machine, instance, data):
          """The provider makes the machine."""
          place = f"/run/metadata/{ADDRESS[machine.name]}"
          client.succeed(f"mkdir -p {place}; echo {instance} > {place}/instance-id; cat > {place}/userdata <<'EOF'\n{data}\nEOF")
          machine.start()

      def nodes():
          return alpha.succeed(f"{KUBECTL} get nodes -o name").split()

      def on_tailnet():
          return json.loads(head.succeed("headscale nodes list -o json"))

      def why(machine):
          print(alpha.execute(f"{KUBECTL} get nodes,pods -A -o wide; {KUBECTL} describe nodes -l clan.lol/elastic=true | tail -60; journalctl -u ${distro}-${distro}-elastic-cleanup --no-pager | tail -20")[1])
          print(machine.execute("hostname; ls -la /run/clan-elastic; journalctl -b -u clan-elastic -u tailscaled-autoconnect -u ${distro}-${distro}-drain-watch --no-pager | tail -40; systemctl --failed --no-legend; journalctl -b -u ${distro} -u haproxy --no-pager | tail -30")[1])

      def joined(machine, node):
          """Until it is Ready and its pod answers the client."""
          started = time.monotonic()
          try:
              alpha.wait_until_succeeds(f"{KUBECTL} get node {node} | grep -w Ready", timeout=300)
              took = time.monotonic() - started
              alpha.wait_until_succeeds(f"{KUBECTL} get pods -l app=web --field-selector spec.nodeName={node} | grep 1/1", timeout=120)
              pod = pods(alpha)[node][0]
              # curl ends a stream by its time limit, which is no failure
              client.wait_until_succeeds(f"(for i in $(seq 20); do curl -sN -m 1 http://${vip4}/cgi-bin/stream | head -1; done || true) | grep -x {pod}", timeout=120)
          except Exception:
              why(machine)
              raise
          print(f"{node}: Ready after {took:.0f} s, serves the public address after {time.monotonic() - started:.0f} s")

      def gone(node, limit):
          """Until neither the cluster nor the tailnet knows it."""
          started = time.monotonic()
          try:
              alpha.wait_until_fails(f"{KUBECTL} get node {node}", timeout=limit)
              print(f"{node}: no Node after {time.monotonic() - started:.0f} s")
              head.wait_until_fails(f"headscale nodes list -o json | grep -w {node}", timeout=limit)
              print(f"{node}: forgotten by Headscale after {time.monotonic() - started:.0f} s")
          except Exception:
              why(alpha)
              raise

      ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
      alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
      # what the docs ask of a pod: it serves on until the entry has heard
      # that it stops
      pause = json.dumps({"spec": {"template": {"spec": {"terminationGracePeriodSeconds": 15, "containers": [{"name": "web", "lifecycle": {"preStop": {"sleep": {"seconds": 5}}}}]}}}})
      alpha.succeed(f"{KUBECTL} patch daemonset web --type strategic -p '{pause}'")
      alpha.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=120)
      client.wait_until_succeeds("curl -s -m 3 http://${vip4}/cgi-bin/ip", timeout=90)
      assert len(nodes()) == 2, nodes()

      with subtest("a worker of the image joins under load, and no other machine is told"):
          first = user_data("gamma")
          start_asking()
          order(gamma, "4711", first)
          joined(gamma, "${distro}-4711")
          failed = stop_asking("a worker joins")
          assert not failed, failed
          assert gamma.succeed("hostname").strip() == "${distro}-4711"
          # it is what a static worker is, and no more
          tags = [node for node in on_tailnet() if "${distro}-4711" in json.dumps(node)]
          assert len(tags) == 1 and "tag:${distro}-worker" in json.dumps(tags[0]) and "tag:${distro}-server" not in json.dumps(tags[0]), tags

      with subtest("the user data works for one machine only"):
          order(delta, "4712", first)
          delta.wait_for_unit("clan-elastic.service", timeout=120)
          delta.wait_until_succeeds("journalctl -b -u tailscaled-autoconnect --no-pager | grep -iE 'authkey|auth key|already been used|invalid'", timeout=90)
          client.succeed("sleep 15")
          assert delta.execute("tailscale ip")[0] != 0, "the key worked twice"
          assert "node/${distro}-4712" not in nodes(), nodes()
          delta.crash()
          # control: with its own it joins
          order(delta, "4712", user_data("delta"))
          joined(delta, "${distro}-4712")

      with subtest("a worker whose Node was deleted joins with its token again"):
          delta.succeed("systemctl stop ${base.agentUnit or "${distro}.service"}")
          alpha.succeed(f"{KUBECTL} delete node ${distro}-4712 --timeout=60s")
          delta.succeed("systemctl start --no-block ${base.agentUnit or "${distro}.service"}")
          joined(delta, "${distro}-4712")
          delta.succeed("journalctl -b --no-pager | grep -F 'joins with its token again'")

      with subtest("a worker reboots after its token is gone"):
          alpha.succeed("for id in $(${distro} token list | awk 'NR > 1 {print $1}'); do ${distro} token delete $id; done")
          assert len(alpha.succeed("${distro} token list").splitlines()) <= 1
          gamma.shutdown()
          gamma.start()
          joined(gamma, "${distro}-4711")
          assert gamma.succeed("hostname").strip() == "${distro}-4711"
          alpha.wait_until_succeeds(f"test -z \"$({KUBECTL} get node ${distro}-4711 -o jsonpath='{{.spec.unschedulable}}')\"", timeout=120)

      with subtest("a worker that shuts down moves its pods away first, and loses nothing"):
          # both pods on the worker that leaves: only the budget keeps one
          alpha.succeed(f"{KUBECTL} cordon ${distro}-4712; {KUBECTL} apply -f /etc/tailnet/app.json")
          alpha.wait_until_succeeds(f"{KUBECTL} rollout status deployment/app --timeout=20s", timeout=120)
          print(alpha.succeed(f"{KUBECTL} get pods -l app=app -o wide"))
          before = alpha.succeed(f"{KUBECTL} get pods -l app=app -o jsonpath='{{.items[*].spec.nodeName}}'").split()
          assert before == ["${distro}-4711"] * 2, before
          alpha.succeed(f"{KUBECTL} uncordon ${distro}-4712")
          alpha.succeed(f"systemd-run --unit=count --setenv=PATH=/run/current-system/sw/bin $(command -v bash) -c 'while sleep 0.2; do env {KUBECTL} get deployment app -o json | jq -r \".status.availableReplicas // 0\" >> /tmp/available; done'")
          start_asking()
          client.succeed("sleep 5")
          started = time.monotonic()
          address = alpha.succeed(f"{KUBECTL} get node ${distro}-4711 -o json | jq -r '.status.addresses[].address | select(contains(\":\"))'").strip()
          gate.succeed("ip route show ${vip4} | grep -F " + address)
          gate.succeed(f"date +%s.%N > /tmp/off; systemd-run --unit=leaves --setenv=PATH=/run/current-system/sw/bin $(command -v bash) -c 'while ip route show ${vip4} | grep -qF {address}; do sleep 0.05; done; date +%s.%N > /tmp/left'")
          gate.succeed("sleep 0.3; systemctl is-active leaves; test ! -e /tmp/left")
          gamma.succeed("systemd-run --on-active=1 --timer-property=AccuracySec=100ms systemctl poweroff")
          gamma.wait_for_shutdown()
          print(f"the shutdown took {time.monotonic() - started:.0f} s")
          gate.wait_until_succeeds("test -s /tmp/left", timeout=10)
          off, left = (float(gate.succeed(f"cat /tmp/{name}")) for name in ("off", "left"))
          print(f"the entry sends the worker nothing more {left - off - 1:.1f} s after the power off")
          assert left - off - 1 < 4, "the pause of a pod is 5 s"
          where = alpha.succeed(f"{KUBECTL} get pods -l app=app --field-selector status.phase=Running -o jsonpath='{{.items[*].spec.nodeName}}'").split()
          print(f"the app runs on {where}")
          client.succeed("sleep 10")
          available = alpha.succeed("systemctl stop count; cat /tmp/available").split()
          print(f"pods of the app that ran: at least {min(available)} in {len(available)} looks")
          failed = stop_asking("a worker shuts down")
          if failed:
              why(delta)
          assert where == ["${distro}-4712"] * 2, where
          assert not failed, failed
          assert len(available) > 30 and "0" not in available, available
          gone("${distro}-4711", 240)

      with subtest("a worker dies: its Node goes, the others stay"):
          start_asking()
          client.succeed("sleep 5")
          died = now()
          delta.crash()
          client.succeed("sleep 20")
          late = [item for item in stop_asking("a worker dies") if not died - 2.5 <= item[0] <= died + 3]
          assert not late, late
          gone("${distro}-4712", 420)
          assert sorted(nodes()) == ["node/alpha", "node/beta"], nodes()
      print("TAILNET_ELASTIC_OK")
    '';
}
