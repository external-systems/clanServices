# monitoring: the service on real machines (specs/host-services.md §9).
# Hermetic: one test VLAN, images preloaded.
#
#   alpha   k3s server, spine, target
#   beta    k3s agent, leaf, target
#   mon     a fabric member, no node: the server, and a target
#   other   a fabric member with no role in the service: the control
#
# Tier A (D97): the targets' node, FRR, WireGuard and systemd exporters,
# and the nodes' Cilium, Hubble and etcd ports. Tier B: the kubelet's and
# the API server's metrics with the server's metrics-only certificate.
#
# In the cluster: a Prometheus in agent mode (namespace `monitoring`,
# labelled `clan.lol/to-remote-write=allow`) that pushes to the server's
# push front, and a pod in a namespace without the label. The agent
# claims another cluster's label: the front must overwrite it (R13).
{
  lib,
  inputs,
  ...
}: let
  kubeconfig = "/etc/rancher/k3s/k3s.yaml";
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    mon = "192.168.1.3";
    other = "192.168.1.5";
  };
  fabricAddress = {
    alpha = {
      ipv4 = "192.168.77.1";
      ipv6 = "fd00:77::1";
    };
    beta = {
      ipv4 = "192.168.77.2";
      ipv6 = "fd00:77::2";
    };
    mon = {
      ipv4 = "192.168.77.3";
      ipv6 = "fd00:77::3";
    };
    other = {
      ipv4 = "192.168.77.5";
      ipv6 = "fd00:77::5";
    };
  };
  # the push front (specs/host-services.md §9.6)
  pushPort = 9201;
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  clusterSettings = {
    network.fabric = "mesh";
    cilium.id = 1;
  };
  busyboxImage = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
  agentImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "prometheus-agent";
      tag = "test";
      copyToRoot = [pkgs.prometheus];
      config.Entrypoint = ["/bin/prometheus"];
    };
  shell = name: namespace: {
    apiVersion = "v1";
    kind = "Pod";
    metadata = {inherit name namespace;};
    spec = {
      nodeName = "beta";
      terminationGracePeriodSeconds = 1;
      containers = [
        {
          name = "main";
          image = "busybox:1.36.1";
          command = ["sleep" "infinity"];
        }
      ];
    };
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
        data."prometheus.yml" = builtins.toJSON {
          global = {
            scrape_interval = "5s";
            # a forged label: the push front sets the pod's own cluster
            external_labels.cluster = "other";
          };
          scrape_configs = [
            {
              job_name = "agent";
              static_configs = [{targets = ["127.0.0.1:9090"];}];
            }
          ];
          remote_write = [{url = "http://${fabricAddress.mon.ipv4}:${toString pushPort}/api/v1/write";}];
        };
      }
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          name = "agent";
          namespace = "monitoring";
        };
        spec = {
          replicas = 1;
          selector.matchLabels.app = "agent";
          template = {
            metadata.labels.app = "agent";
            spec = {
              nodeName = "beta";
              terminationGracePeriodSeconds = 1;
              containers = [
                {
                  name = "prometheus";
                  image = "prometheus-agent:test";
                  args = ["--config.file=/etc/prometheus/prometheus.yml" "--agent" "--storage.agent.path=/data"];
                  volumeMounts = [
                    {
                      name = "config";
                      mountPath = "/etc/prometheus";
                    }
                    {
                      name = "data";
                      mountPath = "/data";
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "config";
                  configMap.name = "agent";
                }
                {
                  name = "data";
                  emptyDir = {};
                }
              ];
            };
          };
        };
      }
      (shell "inside" "monitoring")
      (shell "stranger" "default")
    ];
  };
in {
  name = "monitoring";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.routed-fabric = lib.modules.importApply ../../../routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        mon = {};
        other = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) nodeAddress;
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings = {
              site = "lab";
              loopback4Pool = "192.168.77.0/24";
              loopback6Pool = "fd00:77::/64";
            };
            leaf.settings = {
              site = "lab";
              loopback4Pool = "192.168.77.0/24";
              loopback6Pool = "fd00:77::/64";
            };
            spine.machines.alpha.settings = fabricAddress.alpha // {inherit endpointSources;};
            leaf.machines = {
              beta.settings = fabricAddress.beta // {inherit endpointSources;};
              mon.settings = fabricAddress.mon // {inherit endpointSources;};
              other.settings = fabricAddress.other // {inherit endpointSources;};
            };
          };
        };

        k3s = {
          module.name = "k3s";
          module.input = "self";
          roles.server = {
            settings = clusterSettings;
            machines.alpha.settings.clusterInit = true;
          };
          roles.agent = {
            settings = clusterSettings;
            machines.beta = {};
          };
        };

        monitoring = {
          module.name = "monitoring";
          module.input = "self";
          roles.server.machines.mon.settings = {
            clusters = ["k3s"];
            scrapeInterval = "5s";
          };
          roles.target.machines = {
            alpha = {};
            beta = {};
            mon = {};
          };
        };
      };
    };
  };

  nodes = let
    fixture = address:
      import ../../../../tests/ifstate-vm.nix {
        ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
        addresses = ["${address}/24"];
      };
    clusterNode = name: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name})];
      services.k3s.images = [(busyboxImage pkgs) (agentImage pkgs)];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment.systemPackages = [pkgs.kubectl pkgs.curl pkgs.jq];
    };
    member = name: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name})];
      environment.systemPackages = [pkgs.curl pkgs.jq];
      virtualisation = {
        cores = 2;
        memorySize = 2048;
      };
    };
  in {
    alpha = {...}: {
      imports = [(clusterNode "alpha")];
      environment.etc."monitoring/workload.json".text = workload;
    };
    beta = clusterNode "beta";
    mon = member "mon";
    other = member "other";
  };

  testScript = ''
    import json
    import time

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    MON = "${fabricAddress.mon.ipv4}"
    ALPHA = "${fabricAddress.alpha.ipv4}"
    API = f"http://{MON}:9090/api/v1"
    PUSH = ${toString pushPort}

    def query(expression):
        out = mon.succeed(f"curl -s -G --data-urlencode 'query={expression}' {API}/query")
        return json.loads(out)["data"]["result"]

    def reaches(machine, address, port, prefix="", path="/"):
        if prefix:
            return machine.execute(f"{prefix} wget -q -T 4 -O /dev/null 'http://{address}:{port}{path}'")[0] == 0
        return machine.execute(f"curl -s -m 4 -o /dev/null http://{address}:{port}{path}")[0] == 0

    def status(machine, address, port, prefix="", path="/"):
        """The HTTP status a GET gets, or None when nothing answers."""
        if prefix:
            _, out = machine.execute(f"{prefix} wget -S -T 4 -O /dev/null 'http://{address}:{port}{path}' 2>&1")
            found = [line.split()[1] for line in out.splitlines() if line.strip().startswith("HTTP/")]
            return found[-1] if found else None
        code = machine.succeed(f"curl -s -m 4 -o /dev/null -w '%{{http_code}}' 'http://{address}:{port}{path}' || true").strip()
        return None if code in ("", "000") else code

    def in_pod(namespace, name):
        return f"{KUBECTL} -n {namespace} exec {name} --"

    def wait_for(check, limit=120, interval=2):
        """Seconds until the Python `check()` holds, or None."""
        started = time.time()
        while time.time() - started < limit:
            if check():
                return round(time.time() - started, 1)
            time.sleep(interval)
        return None

    with state_dump_on_failure([alpha, beta, mon, other], extra=["systemctl status prometheus grafana alertmanager prometheus-node-exporter --no-pager -n 5 || true"]):
        with subtest("the cluster, the fabric, the server and the agent come up"):
            start_all()
            alpha.wait_for_unit("k3s.service", timeout=900)
            alpha.wait_until_succeeds(f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} get ccnp clan-host-service-remote-write", timeout=600)
            for unit in ("prometheus.service", "alertmanager.service", "grafana.service", "prometheus-node-exporter.service", "prometheus-frr-exporter.service", "prometheus-wireguard-exporter.service", "prometheus-systemd-exporter.service"):
                mon.wait_for_unit(unit, timeout=300)
            print_versions(alpha, ["kernel", "k3s", "cilium", "frr"])
            for unit in ("nginx.service", "monitoring-push-k3s.service"):
                mon.wait_for_unit(unit, timeout=300)
            observe("mon: its listeners", mon, f"ss -tlnp | grep -E ':(9090|9093|3000|9100|{PUSH}|9301) '")
            alpha.succeed(f"{KUBECTL} apply -f /etc/monitoring/workload.json")
            alpha.wait_until_succeeds(f"{KUBECTL} -n monitoring rollout status deploy/agent --timeout=60s && {KUBECTL} -n monitoring wait --for=condition=Ready pod/inside --timeout=60s && {KUBECTL} wait --for=condition=Ready pod/stranger --timeout=60s", timeout=600)
            # a namespace label takes about 20 s to take effect
            alpha.succeed("sleep 30")
            print("MONITORING_UP_OK")

        with subtest("the server reads the node exporter of every target"):
            got = seconds_until(mon, f"curl -s -G --data-urlencode 'query=up{{job=\"node\"}} == 1' {API}/query | jq -e '.data.result | length == 3'", limit=180)
            up = {sample["metric"]["instance"]: sample["value"][1] for sample in query('up{job="node"}')}
            fact("M01 the three targets are up", got is not None and up == {"alpha": "1", "beta": "1", "mon": "1"}, f"after {got} s: {up}")
            control("M13 the server reads a target's exporter", reaches(mon, ALPHA, 9100, path="/metrics"))
            verdict("M13 another fabric member reads no exporter", not reaches(other, ALPHA, 9100, path="/metrics") and not reaches(other, MON, 9100, path="/metrics"))
            print("MONITORING_TARGETS_OK")

        with subtest("tier A and B: every exporter, the nodes' Cilium, Hubble and etcd ports, the kubelet and the API server (D97)"):
            # every job of the server, with the instances it must see up
            expected = {
                "node": {"alpha", "beta", "mon"},
                "frr": {"alpha", "beta", "mon"},
                "wireguard": {"alpha", "beta", "mon"},
                "systemd": {"alpha", "beta", "mon"},
                "k3s-cilium-agent": {"alpha", "beta"},
                "k3s-cilium-operator": {"alpha", "beta"},
                "k3s-cilium-envoy": {"alpha", "beta"},
                "k3s-hubble": {"alpha", "beta"},
                "k3s-etcd": {"alpha"},
                "k3s-kubelet": {"alpha", "beta"},
                "k3s-cadvisor": {"alpha", "beta"},
                "k3s-kubelet-resource": {"alpha", "beta"},
                "k3s-kubelet-probes": {"alpha", "beta"},
                "k3s-apiserver": {"alpha"},
            }

            def up_by_job():
                result = {}
                for sample in query("up == 1"):
                    result.setdefault(sample["metric"]["job"], set()).add(sample["metric"]["instance"])
                return result

            got = wait_for(lambda: all(up_by_job().get(job, set()) >= hosts for job, hosts in expected.items()), limit=300, interval=5)
            seen = up_by_job()
            missing = {job: sorted(hosts - seen.get(job, set())) for job, hosts in expected.items() if hosts - seen.get(job, set())}
            if missing:
                observe("the server's targets", mon, f"curl -s {API}/targets | jq -c '.data.activeTargets[] | select(.health != \"up\") | {{job: .labels.job, instance: .labels.instance, error: .lastError}}'")
            fact("M20 every tier A and tier B job is up on every host it reads", got is not None, f"after {got} s; missing {missing}")
            series = {name: len(query(f"count({name})")) for name in ("container_cpu_usage_seconds_total", "apiserver_request_total", "etcd_server_has_leader", "frr_bgp_peer_state", "wireguard_latest_handshake_seconds", "systemd_unit_state", "hubble_flows_processed_total")}
            fact("M20 cAdvisor, the API server, etcd, FRR, WireGuard, systemd and Hubble series arrive", all(series.values()), json.dumps(series))
            # the scraper's rows on a node, for the server only
            ports = (9962, 9965, 2381, 10250, 6443)
            from_mon = {port: mon.execute(f"curl -s -k -m 4 -o /dev/null https://{ALPHA}:{port}/ || curl -s -m 4 -o /dev/null http://{ALPHA}:{port}/")[0] == 0 for port in ports}
            control("M21 the server reaches the node ports it reads", all(from_mon.values()), json.dumps(from_mon))
            from_other = {port: other.execute(f"curl -s -k -m 4 -o /dev/null https://{ALPHA}:{port}/ || curl -s -m 4 -o /dev/null http://{ALPHA}:{port}/")[0] == 0 for port in ports}
            verdict("M21 another fabric member reaches none of them", not any(from_other.values()), json.dumps(from_other))
            # the certificate reads metrics and nothing else
            # the generator is shared (one certificate per cluster)
            cert = mon.succeed("find /run/secrets -name client.crt -path '*monitoring-monitoring-kube-k3s*' | sed -n 1p").strip()
            assert cert, "no client certificate of the kube-k3s generator on the server"
            key = cert.removesuffix("client.crt") + "client.key"
            ca = cert.removesuffix("client.crt") + "server-ca.crt"

            def api(path):
                return mon.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --cacert {ca} --cert {cert} --key {key} https://{ALPHA}:6443{path}").strip()

            control("M22 the certificate reads the API server's /metrics, TLS verified", api("/metrics") == "200", cert)
            refused = {path: api(path) for path in ("/api/v1/pods", "/api/v1/namespaces/kube-system/secrets", "/api/v1/nodes")}
            verdict("M22 the certificate lists no pod, no Secret and no node", all(code == "403" for code in refused.values()), json.dumps(refused))
            gossip = mon.succeed("ss -Htuln | grep -c ':9094 ' || true").strip()
            fact("M23 Alertmanager opens no cluster port", gossip == "0", f"{gossip} listener(s) on 9094")
            print("MONITORING_TIERS_OK")

        with subtest("pods push to the server, through an outage of the server"):
            got = seconds_until(mon, f"curl -s -G --data-urlencode 'query=up{{cluster=\"k3s\"}}' {API}/query | jq -e '.data.result | length >= 1'", limit=240)
            observe("the agent", alpha, f"{KUBECTL} -n monitoring logs deploy/agent --tail=8")
            pushed = query('up{cluster="k3s"}')
            fact("M02 a series pushed from the cluster arrives, with the cluster's label", got is not None, f"after {got} s: {pushed}")
            # R13: the agent claims cluster="other"; the front's writer
            # sets the pod's own cluster
            forged = query('up{cluster="other"}')
            control("M16 the agent's series arrive under the pod's own cluster", got is not None and any(sample["metric"].get("job") == "agent" for sample in pushed), f"{pushed}")
            verdict("M16 a pushed series cannot claim another cluster: the label the agent set is overwritten", forged == [], f"series with cluster=other: {forged}")
            mon.succeed("systemctl stop prometheus.service")
            stopped = time.time()
            time.sleep(40)
            mon.succeed("systemctl start prometheus.service")
            mon.wait_until_succeeds(f"curl -s {API}/query?query=up >/dev/null", timeout=120)
            started = time.time()
            # the agent replays what it could not send
            replayed = seconds_until(mon, f"curl -s -G --data-urlencode 'query=count_over_time(up{{cluster=\"k3s\"}}[25s])' --data-urlencode 'time={stopped + 32}' {API}/query | jq -e '.data.result | length >= 1 and (.[0].value[1] | tonumber) >= 3'", limit=180)
            fact("M03 samples from the 40 s the server was down arrive afterwards", replayed is not None, f"{round(started - stopped)} s down; the samples of the gap were there {replayed} s after the start")
            print("MONITORING_PUSH_OK")

        with subtest("nothing else is reachable; the push port takes writes only"):
            inside = in_pod("monitoring", "inside")
            # the front answers a GET with 403: it is reached, and refuses
            front = status(alpha, MON, PUSH, inside, "/api/v1/write")
            control("M10/M11/M12 the labelled namespace reaches the push port", front is not None, f"GET /api/v1/write: {front}")
            verdict("M10 a pod of a namespace without the label does not reach the server", status(alpha, MON, PUSH, in_pod("default", "stranger"), "/api/v1/write") is None and not reaches(alpha, MON, 9090, in_pod("default", "stranger"), "/-/ready"))
            verdict("M11 another fabric member does not reach the push port or Prometheus", status(other, MON, PUSH, path="/api/v1/write") is None and not reaches(other, MON, 9090, path="/-/ready"))
            # R13: what a labelled pod can do is push. It reads nothing:
            # the query API is not on the push port, and Prometheus's port
            # is closed to it.
            read = {
                f"{port} {path}": status(alpha, MON, port, inside, path)
                for port, path in ((PUSH, "/api/v1/query?query=up"), (PUSH, "/api/v1/series?match%5B%5D=up"), (PUSH, "/federate?match%5B%5D=up"), (PUSH, "/"), (9090, "/api/v1/query?query=up"))
            }
            control("M15 the labelled pod's push lands (its agent's series are on the server)", len(query('up{cluster="k3s",job="agent"}')) >= 1)
            verdict("M15 a labelled pod reads nothing: every read path on the push port is refused, Prometheus's port does not answer", all(code == "403" for key, code in read.items() if key.startswith(f"{PUSH} ")) and read["9090 /api/v1/query?query=up"] is None, json.dumps(read))
            closed = {
                f"{who} -> {port}": reaches(machine, MON, port, prefix)
                for port in (3000, 9093)
                for who, machine, prefix in (("the labelled pod", alpha, in_pod("monitoring", "inside")), ("another member", other, ""), ("a node", beta, ""))
            }
            verdict("M12 Grafana and Alertmanager answer no pod, no member and no node", not any(closed.values()), f"{closed}")
            fact("M14 Grafana and Alertmanager answer on the server itself", reaches(mon, MON, 3000, path="/api/health") and reaches(mon, MON, 9093, path="/-/ready"))
            print("MONITORING_CLOSED_OK")

        with subtest("the alert rules, the clan state probe and both families (R33)"):
            rules = json.loads(mon.succeed(f"curl -s {API}/rules"))["data"]["groups"]
            names = sorted(rule["name"] for group in rules for rule in group["rules"])
            probe = {name: len(query(name)) for name in ("clan_guard_lockdown", "clan_cilium_drift_reports", "clan_probe_timestamp_seconds")}
            got = wait_for(lambda: all(len(query(name)) >= 3 for name in probe), limit=120, interval=5)
            probe = {name: len(query(name)) for name in probe}
            fact("M24 the minimal alert rules are loaded and every target's clan state probe arrives", {"TargetDown", "BgpSessionDown", "GuardLockdown", "SourceFilterMissing", "CiliumDrift", "FloatingIpNoHolder"} <= set(names) and got is not None, f"rules {names}; probe series after {got} s: {probe}")
            locked = query("clan_guard_lockdown == 1")
            fact("M24 no target is in a guard lockdown and no alert fires for it", locked == [], f"{locked}")
            # both families: Grafana and the WireGuard exporter answer on
            # the fabric loopback's IPv6 address
            six = {
                "grafana": mon.execute("curl -s -m 4 -o /dev/null 'http://[${fabricAddress.mon.ipv6}]:3000/api/health'")[0] == 0,
                "wireguard": mon.execute("curl -s -m 4 --interface ${fabricAddress.mon.ipv6} -o /dev/null 'http://[${fabricAddress.alpha.ipv6}]:9586/metrics'")[0] == 0,
            }
            fact("M25 Grafana and the WireGuard exporter answer on IPv6 too", all(six.values()), json.dumps(six))
            print("MONITORING_ALERTS_OK")

        hostile_finish()
    print("MONITORING_OK")
  '';
}
