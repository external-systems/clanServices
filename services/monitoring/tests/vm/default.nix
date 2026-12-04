# monitoring: the service on real machines (specs/host-services.md §9).
# Hermetic: one test VLAN, images preloaded.
#
#   alpha   k3s server, spine, target
#   beta    k3s agent, leaf, target
#   mon     a fabric member, no node: the server, and a target
#   other   a fabric member with no role in the service: the control
#
# In the cluster: a Prometheus in agent mode (namespace `monitoring`,
# labelled `clan.lol/to-remote-write=allow`) that pushes to the server,
# and a pod in a namespace without the label.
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
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  clusterSettings = {
    network.fabric = {
      service = "routed-fabric";
      instance = "mesh";
    };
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
            external_labels.cluster = "k3s";
          };
          scrape_configs = [
            {
              job_name = "agent";
              static_configs = [{targets = ["127.0.0.1:9090"];}];
            }
          ];
          remote_write = [{url = "http://${fabricAddress.mon.ipv4}:9090/api/v1/write";}];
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
    exportInterfaces.routed_fabric = ../../../routed-fabric/routed-fabric-interface.nix;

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

    def query(expression):
        out = mon.succeed(f"curl -s -G --data-urlencode 'query={expression}' {API}/query")
        return json.loads(out)["data"]["result"]

    def reaches(machine, address, port, prefix="", path="/"):
        if prefix:
            return machine.execute(f"{prefix} wget -q -T 4 -O /dev/null 'http://{address}:{port}{path}'")[0] == 0
        return machine.execute(f"curl -s -m 4 -o /dev/null http://{address}:{port}{path}")[0] == 0

    def in_pod(namespace, name):
        return f"{KUBECTL} -n {namespace} exec {name} --"

    with state_dump_on_failure([alpha, beta, mon, other], extra=["systemctl status prometheus grafana alertmanager prometheus-node-exporter --no-pager -n 5 || true"]):
        with subtest("the cluster, the fabric, the server and the agent come up"):
            start_all()
            alpha.wait_for_unit("k3s.service", timeout=900)
            alpha.wait_until_succeeds(f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} get ccnp clan-host-service-remote-write", timeout=600)
            for unit in ("prometheus.service", "alertmanager.service", "grafana.service", "prometheus-node-exporter.service"):
                mon.wait_for_unit(unit, timeout=300)
            print_versions(alpha, ["kernel", "k3s", "cilium", "frr"])
            observe("mon: its listeners", mon, "ss -tlnp | grep -E ':(9090|9093|3000|9100) '")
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

        with subtest("pods push to the server, through an outage of the server"):
            got = seconds_until(mon, f"curl -s -G --data-urlencode 'query=up{{cluster=\"k3s\"}}' {API}/query | jq -e '.data.result | length >= 1'", limit=240)
            observe("the agent", alpha, f"{KUBECTL} -n monitoring logs deploy/agent --tail=8")
            pushed = query('up{cluster="k3s"}')
            fact("M02 a series pushed from the cluster arrives, with the cluster's label", got is not None, f"after {got} s: {pushed}")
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

        with subtest("nothing else is reachable"):
            control("M10/M11/M12 the labelled namespace reaches the remote-write port", reaches(alpha, MON, 9090, in_pod("monitoring", "inside"), "/-/ready"))
            verdict("M10 a pod of a namespace without the label does not reach the server", not reaches(alpha, MON, 9090, in_pod("default", "stranger"), "/-/ready"))
            verdict("M11 another fabric member does not reach the server", not reaches(other, MON, 9090, path="/-/ready"))
            closed = {
                f"{who} -> {port}": reaches(machine, MON, port, prefix)
                for port in (3000, 9093)
                for who, machine, prefix in (("the labelled pod", alpha, in_pod("monitoring", "inside")), ("another member", other, ""), ("a node", beta, ""))
            }
            verdict("M12 Grafana and Alertmanager answer no pod, no member and no node", not any(closed.values()), f"{closed}")
            fact("M14 Grafana and Alertmanager answer on the server itself", reaches(mon, MON, 3000, path="/api/health") and reaches(mon, MON, 9093, path="/-/ready"))
            print("MONITORING_CLOSED_OK")

        hostile_finish()
    print("MONITORING_OK")
  '';
}
