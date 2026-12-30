# monitoring over the clan's tailnet (specs/tailnet-services.md §9b, D284).
#
#   alpha   k3s server, target
#   beta    k3s worker, target; runs the pods that push
#   gamma   an elastic worker, target: it joins late, and `mon` finds it
#   mon     the monitoring server and a target; no node
#   other   the owner's machine: in the tailnet, with no role and no tag
#   client  the elastic worker's provider; no tailnet
{lib, ...}: let
  base = import ../../../../lib/kube-cluster/tests/vm/tailnet-base.nix {
    inherit lib;
    distro = "k3s";
    servers = ["alpha"];
    workers = ["beta"];
    elastic = ["gamma"];
    guests = ["mon" "other"];
    outsiders = ["client"];
  };
  # outside the ranges a pod keeps its address toward anyway (10.0.0.0/8)
  own = {
    ipv4 = "192.168.90.1";
    ipv6 = "fd00:90::1";
  };
  port = 8091;
  # by the order of the names: alpha, beta, client, gamma, head, mon, other
  provider = "192.168.1.3";
  agentImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "prometheus-agent";
      tag = "test";
      copyToRoot = [pkgs.prometheus];
      config.Entrypoint = ["/bin/prometheus"];
    };
  pod = name: namespace: container: {
    apiVersion = "v1";
    kind = "Pod";
    metadata = {inherit name namespace;};
    spec = {
      nodeName = "beta";
      terminationGracePeriodSeconds = 1;
      containers = [({name = "main";} // container)];
      volumes = [
        {
          name = "config";
          configMap.name = "agent";
        }
      ];
    };
  };
  shell = {
    image = "busybox:1.36.1";
    command = ["sleep" "infinity"];
  };
  # an agent per family, each with a forged label
  agent = name:
    pod name "monitoring" {
      image = "prometheus-agent:test";
      args = ["--config.file=/etc/prometheus/${name}.yml" "--agent" "--storage.agent.path=/tmp/data"];
      volumeMounts = [
        {
          name = "config";
          mountPath = "/etc/prometheus";
        }
      ];
    };
  config = name: address:
    builtins.toJSON {
      global = {
        scrape_interval = "5s";
        external_labels.cluster = "other";
      };
      scrape_configs = [
        {
          job_name = name;
          static_configs = [{targets = ["127.0.0.1:9090"];}];
        }
      ];
      remote_write = [{url = "http://${address}:9201/api/v1/write";}];
    };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata = {
          name = "monitoring";
          labels."clan.lol/to-remote-write" = "allow";
        };
      }
      {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = {
          name = "agent";
          namespace = "monitoring";
        };
        data = {
          "agent4.yml" = config "agent4" own.ipv4;
          "agent6.yml" = config "agent6" "[${own.ipv6}]";
        };
      }
      (agent "agent4")
      (agent "agent6")
      (pod "inside" "monitoring" shell)
      (lib.recursiveUpdate (pod "stranger" "default" shell) {spec.volumes = [];})
    ];
  };
in {
  clan = lib.recursiveUpdate base.clan {
    inventory.instances = {
      monitoring = {
        module.name = "monitoring";
        module.input = "self";
        roles.server.machines.mon.settings = {
          clusters = ["k3s"];
          scrapeInterval = "5s";
          tailnetAddress = own;
          logs.enable = true;
        };
        roles.target.machines = lib.genAttrs ["alpha" "beta" "gamma" "mon"] (_: {});
      };
      # a server with netif: IfState removes a link nobody claims (D291)
      uplink.roles.default.machines.mon.settings.links.wan = {
        interface = "eth1";
        static = {
          ipv4 = ["192.168.1.6/24"];
          ipv6 = ["2001:db8:1::6/64"];
        };
        ra = false;
      };
    };
  };
  nodes =
    base.nodes
    // {
      alpha.imports = [base.nodes.alpha {environment.etc."monitoring/workload.json".text = workload;}];
      beta = {pkgs, ...}: {
        imports = [base.nodes.beta];
        services.k3s.images = [(agentImage pkgs)];
      };
      gamma.imports = [base.nodes.gamma {clanServices.elastic.metadata = "http://${provider}:${toString port}/hetzner/v1";}];
      mon = {pkgs, ...}: {
        imports = [base.nodes.mon];
        environment.systemPackages = [pkgs.curl];
        virtualisation = {
          cores = 2;
          memorySize = 2560;
        };
      };
      other = {pkgs, ...}: {
        imports = [base.nodes.other];
        environment.systemPackages = [pkgs.curl];
      };
      client = {pkgs, ...}: {
        environment.systemPackages = [pkgs.python3 pkgs.curl];
        networking.firewall.allowedTCPPorts = [port];
      };
    };

  testScript =
    base.script
    + ''
      import time

      API = "http://${own.ipv4}:9090/api/v1"
      NODES = {"alpha", "beta"}

      def query(expression):
          return json.loads(mon.succeed(f"curl -s -G --data-urlencode 'query={expression}' {API}/query"))["data"]["result"]

      # Prometheus answers with a value of the last five minutes: after a
      # reboot only what it read since then counts
      since = 0

      def up():
          found = {}
          for sample in query(f"up == 1 and timestamp(up) > {since}"):
              found.setdefault(sample["metric"]["job"], set()).add(sample["metric"]["instance"])
          return found

      def expected(nodes):
          jobs = {job: nodes | {"mon"} for job in ("node", "frr", "systemd", "logs")}
          jobs["loki"] = {"mon"}
          jobs |= {f"k3s-{job}": nodes for job in ("cilium-agent", "cilium-envoy", "hubble", "kubelet", "cadvisor", "kubelet-resource", "kubelet-probes")}
          # the operator has two replicas, and they stay where they are
          return jobs | {"k3s-cilium-operator": {"alpha", "beta"}, "k3s-etcd": {"alpha"}, "k3s-apiserver": {"alpha"}}

      def wait_up(nodes, limit):
          """Until every job reads every machine; the seconds it took."""
          started = time.monotonic()
          want = expected(nodes)
          while True:
              seen = up()
              missing = {job: sorted(names - seen.get(job, set())) for job, names in want.items() if names - seen.get(job, set())}
              if not missing:
                  return time.monotonic() - started
              if time.monotonic() - started > limit:
                  print(mon.execute(f"curl -s {API}/targets | jq -c '.data.activeTargets[] | select(.health != \"up\") | [.labels.job, .labels.instance, .scrapeUrl, .lastError]'; ls -la /run/monitoring-monitoring; cat /run/monitoring-monitoring/*.json; journalctl -b -u tailnet-peers -u monitoring-announce --no-pager | tail -20")[1])
                  for machine in [alpha, beta]:
                      print(machine.execute("systemctl --failed --no-legend; journalctl -b -u 'prometheus-*' --no-pager | tail -20; nft list table inet monitoring-monitoring; nft list table inet kube-k3s-tailnet | head -40")[1])
                  raise Exception(f"not up: {missing}")
              time.sleep(3)

      def answers(machine, address, port, scheme="http"):
          host = f"[{address}]" if ":" in address else address
          return machine.execute(f"curl -sk -m 4 -o /dev/null {scheme}://{host}:{port}/")[0] == 0

      at = {}
      for machine in [alpha, beta, mon]:
          at[machine.name] = join(machine, key_of(machine.name))
      # the owner's own machine: no tag, and the policy lets it reach all.
      # What refuses it is the machine it asks.
      at["other"] = join(other, head.succeed("headscale auth keys create tailnet --expiry 1h").strip())
      ready(alpha, ["alpha", "beta"])
      for unit in ("prometheus", "alertmanager", "grafana", "loki", "nginx", "monitoring-push-k3s", "monitoring-announce"):
          mon.wait_for_unit(f"{unit}.service", timeout=180)

      with subtest("the server finds every target and every node by tag"):
          print(f"every job is up after {wait_up(NODES, 420):.0f} s")
          lost = query("up == 0")
          assert not lost, lost

      with subtest("every query of the dashboards has an answer (D295)"):
          mon.wait_until_succeeds("curl -sf http://${own.ipv4}:3000/api/health", timeout=120)
          login = "admin:$(cat $(find -L /run/secrets /run/secrets.d /etc/secrets -path '*monitoring-grafana/admin-password' 2>/dev/null | head -1))"
          ask = f"curl -sf -u \"{login}\" http://${own.ipv4}:3000/api"
          names = {"overview", "servers", "network", "kubernetes", "cilium", "etcd", "logs"}
          mon.wait_until_succeeds(f"{ask}/search?tag=clan | jq -e 'length == {len(names)}'", timeout=60)
          # a rate needs two samples
          mon.wait_until_succeeds(f"curl -s -G --data-urlencode 'query=count(rate(container_cpu_usage_seconds_total[5m]))' {API}/query | jq -e '.data.result | length == 1'", timeout=180)
          queries = []
          of_loki = []
          for name in sorted(names):
              board = json.loads(mon.succeed(f"{ask}/dashboards/uid/clan-{name}"))["dashboard"]
              for part in board["panels"]:
                  asks = [(f"{name} / {part['title']}", target["expr"].replace("$machine", ".*").replace("$cluster", ".*")) for target in part["targets"]]
                  if part["datasource"]["type"] == "loki":
                      of_loki += asks
                  else:
                      queries += asks
          def silent(asked):
              found = []
              for title, expression in asked:
                  mon.succeed(f"cat > /tmp/query <<'QUERY'\n{expression}\nQUERY")
                  answer = json.loads(mon.succeed(f"curl -s -G --data-urlencode query@/tmp/query {API}/query"))
                  assert answer["status"] == "success", (title, answer)
                  if not answer["data"]["result"]:
                      found.append((title, expression))
              return found

          # a rate needs two samples of its own job
          started = time.monotonic()
          left = silent(queries)
          while left and time.monotonic() - started < 120:
              time.sleep(10)
              left = silent(left)
          print(f"{len(queries)} queries, without an answer after {time.monotonic() - started:.0f} s: {left}")
          assert not left, left
          # the plugins come from the store: nothing here reaches grafana.com
          plugins = {plugin["id"] for plugin in json.loads(mon.succeed(f"{ask}/plugins"))}
          assert {"prometheus", "loki", "timeseries", "stat", "logs"} <= plugins, plugins
          through = json.loads(mon.succeed(f"{ask}/datasources/name/Prometheus"))["uid"]
          assert json.loads(mon.succeed(f"{ask}/datasources/proxy/uid/{through}/api/v1/query?query=up"))["data"]["result"], "Grafana does not reach Prometheus"
          # Loki through Grafana, as a dashboard asks. No errors is an answer.
          assert len(of_loki) == 4, of_loki
          for title, expression in of_loki:
              expression = expression.replace("$__auto", "5m").replace("$search", "")
              mon.succeed(f"cat > /tmp/query <<'QUERY'\n{expression}\nQUERY")
              answer = json.loads(mon.succeed(f"curl -s -G -u \"{login}\" --data-urlencode query@/tmp/query http://${own.ipv4}:3000/api/datasources/proxy/uid/clan-logs/loki/api/v1/query_range"))
              assert answer["status"] == "success", (title, answer)
              assert answer["data"]["result"] or "error" in expression, title
          # one process, three endpoints: nothing is stored twice
          for metric, job in [("apiserver_request_total", "k3s-apiserver"), ("kubelet_running_pods", "k3s-kubelet"), ("etcd_mvcc_db_total_size_in_bytes", "k3s-etcd")]:
              jobs = {sample["metric"]["job"] for sample in query(f"count by (job) ({metric})")}
              assert jobs == {job}, (metric, jobs)

      with subtest("only the server reads them"):
          ports = [(9100, "http"), (9342, "http"), (9558, "http"), (2020, "http"), (9962, "http"), (2381, "http"), (10250, "https"), (6443, "https")]
          for port, scheme in ports:
              assert answers(mon, at["alpha"][0], port, scheme), f"control: mon does not reach {port}"
              assert not answers(other, at["alpha"][0], port, scheme), f"other reaches {port}"
          assert not answers(other, at["mon"][0], 9100), "other reads the server's exporter"
          # the nodes' own gate, beside the policy
          for table, set_ in (("monitoring-monitoring", "servers4"), ("kube-k3s-tailnet", "scrapers4")):
              rules = alpha.succeed(f"nft list set inet {table} {set_}")
              assert at["mon"][0] in rules and at["other"][0] not in rules, rules

      with subtest("a removed server is refused by the node itself"):
          alpha.succeed(f"nft delete element inet monitoring-monitoring servers4 '{{ {at['mon'][0]} }}'; nft delete element inet kube-k3s-tailnet scrapers4 '{{ {at['mon'][0]} }}'")
          reached = [port for port, scheme in ports if answers(mon, at["alpha"][0], port, scheme)]
          assert not reached, f"reached without a set entry: {reached}"
          # a reload fills the sets again
          alpha.succeed("systemctl reload nftables.service")
          for port, scheme in ports:
              mon.wait_until_succeeds(f"curl -sk -m 4 -o /dev/null {scheme}://{at['alpha'][0]}:{port}/", timeout=30)

      with subtest("pods push over both families, under their own cluster's name"):
          alpha.succeed(f"{KUBECTL} apply -f /etc/monitoring/workload.json")
          alpha.wait_until_succeeds(f"{KUBECTL} -n monitoring wait --for=condition=Ready pod --all --timeout=20s && {KUBECTL} wait --for=condition=Ready pod/stranger --timeout=20s", timeout=300)
          for job in ("agent4", "agent6"):
              try:
                  mon.wait_until_succeeds(f"curl -s -G --data-urlencode 'query=up{{job=\"{job}\",cluster=\"k3s\"}}' {API}/query | jq -e '.data.result | length == 1'", timeout=180)
              except Exception:
                  print(alpha.execute(f"{KUBECTL} -n monitoring logs {job} --tail=8")[1])
                  print(mon.execute("systemctl status monitoring-announce --no-pager | tail -5; ip route show table 52; ip -6 route show table 52; tailscale debug prefs | jq -c '[.AdvertiseRoutes, .RouteAll]'; journalctl -b -u nginx --no-pager | tail; tail -5 /var/log/nginx/access.log")[1])
                  print(head.execute("headscale nodes routes list || headscale nodes --help")[1])
                  raise
          assert query("up{cluster=\"other\"}") == [], "a forged label stands"

      def lines(selector, text):
          """What Loki has of the last hour with this text: (labels, line)."""
          out = mon.succeed(f"curl -s -G --data-urlencode 'query={selector} |= \"{text}\"' --data-urlencode 'limit=50' http://127.0.0.1:3100/loki/api/v1/query_range")
          return [(stream["stream"], value[1]) for stream in json.loads(out)["data"]["result"] for value in stream["values"]]

      def arrives(selector, text, limit=60):
          started = time.monotonic()
          while time.monotonic() - started < limit:
              found = lines(selector, text)
              if found:
                  print(f"FINDING {text}: in Loki after {time.monotonic() - started:.0f} s, {found[0][0]}")
                  return found
              time.sleep(2)
          for machine in [alpha, beta, mon]:
              print(machine.execute("systemctl status fluent-bit --no-pager | head -20; journalctl -b -u fluent-bit --no-pager | tail -12; cat /run/monitoring-monitoring/*.env*")[1])
          print(mon.execute("journalctl -b -u loki -u nginx --no-pager | tail -20; nft list table inet monitoring-monitoring-logs")[1])
          raise Exception(f"not in Loki after {limit} s: {text}")

      with subtest("the logs of every machine and of the pods arrive (D297)"):
          for machine in [alpha, beta, mon]:
              machine.succeed(f"logger -p user.err -t trial line-of-{machine.name}")
          for machine in [alpha, beta, mon]:
              labels, line = arrives(f"{{job=\"journal\",machine=\"{machine.name}\"}}", f"line-of-{machine.name}")[0]
              assert line == f"line-of-{machine.name}" and labels["level"] == "error", (labels, line)
          alpha.succeed(f"{KUBECTL} -n monitoring exec inside -- sh -c 'echo line-of-the-pod > /proc/1/fd/1'")
          labels, line = arrives("{job=\"pods\"}", "line-of-the-pod")[0]
          assert (labels["machine"], labels["namespace"], labels["pod"], labels["container"], line) == ("beta", "monitoring", "inside", "main", "line-of-the-pod"), (labels, line)
          streams = json.loads(mon.succeed("curl -s -G --data-urlencode 'match[]={job=~\".+\"}' http://127.0.0.1:3100/loki/api/v1/series"))["data"]
          print(f"FINDING {len(streams)} streams")
          assert not [stream for stream in streams if "session-" in stream.get("unit", "")], streams

      with subtest("the way for logs is for writes, and for the targets"):
          front = f"http://{at['mon'][0]}:3101/loki/api/v1"
          def code(machine, address, method="GET"):
              return machine.execute(f"curl -s -m 4 -o /dev/null -w '%{{http_code}}' -X {method} -H 'Content-Type: application/json' -d '{{}}' {address}")[1].strip()
          assert code(alpha, f"{front}/push", "POST") not in ("000", "403"), "control: a target may write"
          assert code(alpha, f"{front}/push") == "403", "a target reads at the push path"
          assert code(alpha, f"{front}/labels") == "403", "a target reads the logs"
          assert code(other, f"{front}/push", "POST") == "000", "the owner's untagged machine writes"
          assert code(other, f"http://{at['mon'][0]}:3100/ready") == "000", "Loki answers the tailnet"
          for path in ("/run/secrets", "/etc/rancher"):
              code_, out = alpha.execute(f"nsenter -m -t $(systemctl show -P MainPID fluent-bit) ls {path} 2>&1")
              assert code_ != 0 or not out.strip(), f"the sender reads {path}: {out}"

      with subtest("the server is away: the lines wait"):
          mon.succeed("systemctl stop loki.service")
          alpha.succeed("logger -t trial line-of-the-outage")
          time.sleep(25)
          alpha.succeed("systemctl restart fluent-bit.service")
          mon.succeed("systemctl start loki.service; systemctl reload nftables.service")
          arrives("{job=\"journal\",machine=\"alpha\"}", "line-of-the-outage", 180)

      with subtest("nobody else reaches the server"):
          def pod(namespace, name, port, path="/"):
              _, out = alpha.execute(f"{KUBECTL} -n {namespace} exec {name} -- wget -S -T 4 -O /dev/null http://${own.ipv4}:{port}{path} 2>&1")
              return next((line.split()[1] for line in out.splitlines() if line.strip().startswith("HTTP/")), None)

          assert pod("monitoring", "inside", 9201, "/api/v1/query?query=up") == "403"
          assert pod("default", "stranger", 9201, "/api/v1/write") is None, "a pod without the label reaches the front"
          for port in (9090, 9093, 3000):
              assert answers(mon, "${own.ipv4}", port), f"control: {port} is not served"
              assert pod("monitoring", "inside", port) is None, f"a pod reaches {port}"
              assert not answers(beta, "${own.ipv4}", port), f"a node reaches {port}"
          assert not answers(client, "192.168.1.6", 9100), "the underlay reaches an exporter"
          # Grafana has a login, and `other` is an untagged machine of the
          # owner's; the two without a login answer nobody
          assert all(answers(other, address, 3000) for address in at["mon"]), "the owner does not reach Grafana by the server's name"
          for port in (9090, 9093, 9201):
              assert not answers(other, at["mon"][0], port), f"other reaches {port} at the server's tailnet address"
          # with the route, or what follows proves nothing
          other.succeed("tailscale set --accept-routes")
          other.wait_until_succeeds("curl -s -m 4 -o /dev/null http://${own.ipv4}:3000/", timeout=30)
          assert answers(other, "${own.ipv6}", 3000), "the owner does not reach Grafana at its address"
          for port in (9090, 9093, 9201):
              assert not answers(other, "${own.ipv4}", port), f"other reaches {port}"

      with subtest("an elastic worker is watched, and no machine is told"):
          data = alpha.succeed(f"echo {key_of('gamma')} | k3s-k3s-user-data")
          place = "/run/provider/hetzner/v1"
          client.succeed(f"mkdir -p {place}/metadata; echo 4711 > {place}/metadata/instance-id; cat > {place}/userdata <<'EOF'\n{data}\nEOF")
          client.succeed("systemd-run --unit=metadata $(command -v python3) -m http.server --directory /run/provider ${toString port}")
          gamma.start()
          alpha.wait_until_succeeds(f"{KUBECTL} get node k3s-4711 | grep -w Ready", timeout=420)
          print(f"the new worker: every job is up {wait_up(NODES | {'k3s-4711'}, 180):.0f} s after it is Ready")
          gamma.succeed("logger -t trial line-of-the-new-worker")
          arrives("{job=\"journal\",machine=\"k3s-4711\"}", "line-of-the-new-worker")
          # a node without the operator is no fault
          mon.wait_until_succeeds(f"curl -s -G --data-urlencode 'query=ALERTS{{alertname=~\"TargetDown|CiliumOperatorDown\"}}' {API}/query | jq -e '.data.result | length == 0'", timeout=90)

      with subtest("the monitoring addresses survive a reapply of the network"):
          mon.succeed("systemctl restart ifstate.service")
          mon.succeed("ip -4 addr show dev monitoring0 | grep -F ${own.ipv4}/32")
          mon.succeed("ip -6 addr show dev monitoring0 | grep -F ${own.ipv6}/128")

      with subtest("the server comes back from a reboot by itself"):
          mon.shutdown()
          mon.start()
          since = int(mon.succeed("date +%s"))
          mon.wait_until_succeeds(f"curl -sf {API}/query?query=up", timeout=180)
          print(f"after the reboot every job is up in {wait_up(NODES | {'k3s-4711'}, 240):.0f} s")
          mon.wait_until_succeeds(f"curl -s -G --data-urlencode 'query=timestamp(up{{job=\"agent4\"}}) > {since}' {API}/query | jq -e '.data.result | length == 1'", timeout=180)
      print("MONITORING_TAILNET_OK")
    '';
}
