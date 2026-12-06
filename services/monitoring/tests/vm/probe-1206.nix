# probe-1206: a throwaway probe, never merged (branch probes-2026-12-06).
# It prints FINDING lines and asserts only its own setup. The facts feed
# the next round's design (monitoring tiers A/B, Hubble, Cilium's L7
# proxy, bandwidth limits, exact binds).
#
#   alpha   server (clusterInit), spine, target; the web pod
#   beta    agent, leaf, target; the client and bw pods
#   mon     a fabric member, no node: the monitoring server
#
# Phases:
#   P1 versions, the Cilium L7 proxy as shipped (Envoy DaemonSet?)
#   P2 Hubble with supplied certificates, Relay and UI (live patches)
#   P3 bandwidth limits, with no policy, a DNS-only egress rule, an HTTP
#      egress rule and an HTTP ingress rule
#   P4 L7 HTTP and DNS rules on netkit, both families; Hubble's L7 flows
#   P5 the tier B client certificate (kubelet, cAdvisor, API server)
#   P6 every listener on every machine
#   P7 exact binds: etcd metrics and client URLs, the API server's
#      bind-address, the kubelet's address
{distro}: {
  lib,
  inputs,
  ...
}: let
  k3s = distro == "k3s";
  pkgsForPing = inputs.org-pkgs.inputs.nixpkgs.legacyPackages.x86_64-linux;
  suiteName = "probe-1206" + lib.optionalString (!k3s) "-rke2";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  dataDir = "/var/lib/rancher/${distro}";
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    mon = "192.168.1.3";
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
  };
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
  hubbleImages = pkgs: [
    (pkgs.dockerTools.pullImage {
      imageName = "quay.io/cilium/hubble-relay";
      imageDigest = "sha256:d0b3f5b944adc4a79f82ac51bcdc2d723b734c2c97872d8551626ad48b3c5538";
      hash = "sha256-uQ0IfiPXllAsYstNd52cw/yoS2YENFrdfWM/sqwjzyk=";
      finalImageTag = "v1.20.5";
    })
    (pkgs.dockerTools.pullImage {
      imageName = "quay.io/cilium/hubble-ui-backend";
      imageDigest = "sha256:83b3fc763f3d49948c306bf49b08277383e195904b9ca5c0c0022b2112628787";
      hash = "sha256-uStaFRhhxie+j7vhKA+meSWiX/p7FPMe5IxDfVMZmVU=";
      finalImageTag = "v0.13.6";
    })
    (pkgs.dockerTools.pullImage {
      imageName = "quay.io/cilium/hubble-ui";
      imageDigest = "sha256:049a80a03585c043d0c3121bdc518c72b0fd42bae07e4bcce0fdb8f1e88041d0";
      hash = "sha256-Q+YA34Kj/eJoA8I+Xm0ng7jgo6mEWsPP/54dZw1kJnU=";
      finalImageTag = "v0.13.6";
    })
  ];
  rke2ImageLink = image: "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf image)} - - - - ${image}";
  nftImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "nfttool";
      tag = "probe";
      copyToRoot = [pkgs.nftables pkgs.busybox pkgsForPing.iputils];
      config.Entrypoint = ["/bin/sleep" "infinity"];
    };
  images = pkgs: [(busyboxImage pkgs) (nftImage pkgs)] ++ hubbleImages pkgs;

  # The Hubble objects of the pinned chart (1.20.5), rendered with
  # supplied certificates (existingSecret), Relay and UI on.
  hubbleValues = {
    hubble = {
      enabled = true;
      tls = {
        enabled = true;
        auto.enabled = false;
        server.existingSecret = "hubble-server-certs";
      };
      metrics = {
        enableOpenMetrics = true;
        enabled = ["dns" "drop" "tcp" "flow" "icmp" "httpV2:exemplars=true;labelsContext=source_ip,source_namespace,source_workload,destination_ip,destination_namespace,destination_workload,traffic_direction"];
      };
      redact = {
        enabled = true;
        http = {
          urlQuery = true;
          userInfo = true;
          headers.deny = ["Authorization" "Cookie"];
        };
      };
      relay = {
        enabled = true;
        image.useDigest = false;
        tls.client.existingSecret = "hubble-relay-client-certs";
      };
      ui = {
        enabled = true;
        frontend.image.useDigest = false;
        backend.image.useDigest = false;
      };
    };
  };
  hubbleObjects = pkgs: let
    manifest = inputs.org-pkgs.lib.renderChart pkgs {
      name = "cilium";
      namespace = "kube-system";
      chart = pkgs.fetchurl {
        url = "https://helm.cilium.io/cilium-1.20.5.tgz";
        hash = "sha256-DHWS63UXns9G3T7CIUWRbwFkxEASFOoVr7WyMLHRGiE=";
      };
      values = hubbleValues;
    };
  in
    pkgs.runCommand "hubble-objects.yaml" {nativeBuildInputs = [pkgs.yq-go];} ''
      yq 'select(.kind != null and (.metadata.name | test("^hubble")))' ${manifest} > $out
    '';
  # what the chart adds to cilium-config and the agent DaemonSet (read
  # from the same render, written out by hand)
  hubbleConfig = builtins.toJSON {
    data = {
      "enable-hubble" = "true";
      "hubble-socket-path" = "/var/run/cilium/hubble.sock";
      "hubble-metrics-server" = ":9965";
      "hubble-metrics-server-enable-tls" = "false";
      "enable-hubble-open-metrics" = "true";
      "hubble-metrics" = lib.concatStringsSep " " hubbleValues.hubble.metrics.enabled;
      "hubble-network-policy-correlation-enabled" = "true";
      "hubble-redact-enabled" = "true";
      "hubble-redact-http-urlquery" = "true";
      "hubble-redact-http-userinfo" = "true";
      "hubble-redact-http-headers-deny" = "Authorization Cookie";
      "hubble-listen-address" = ":4244";
      "hubble-disable-tls" = "false";
      "hubble-tls-cert-file" = "/var/lib/cilium/tls/hubble/server.crt";
      "hubble-tls-key-file" = "/var/lib/cilium/tls/hubble/server.key";
      "hubble-tls-client-ca-files" = "/var/lib/cilium/tls/hubble/client-ca.crt";
    };
  };
  hubbleDaemonSet = builtins.toJSON {
    spec.template.spec = {
      volumes = [
        {
          name = "hubble-tls";
          projected = {
            defaultMode = 256;
            sources = [
              {
                secret = {
                  name = "hubble-server-certs";
                  optional = true;
                  items = [
                    {
                      key = "tls.crt";
                      path = "server.crt";
                    }
                    {
                      key = "tls.key";
                      path = "server.key";
                    }
                    {
                      key = "ca.crt";
                      path = "client-ca.crt";
                    }
                  ];
                };
              }
            ];
          };
        }
      ];
      containers = [
        {
          name = "cilium-agent";
          volumeMounts = [
            {
              name = "hubble-tls";
              mountPath = "/var/lib/cilium/tls/hubble";
              readOnly = true;
            }
          ];
        }
      ];
    };
  };

  pod = name: node: extra:
    lib.recursiveUpdate {
      apiVersion = "v1";
      kind = "Pod";
      metadata = {
        inherit name;
        namespace = "default";
        labels.app = name;
      };
      spec = {
        nodeName = node;
        terminationGracePeriodSeconds = 1;
        containers = [
          {
            name = "main";
            image = "busybox:1.36.1";
            command = ["sh" "-c" "mkdir -p /www && echo ok > /www/ok && echo no > /www/deny && dd if=/dev/zero of=/www/big bs=1M count=12 2>/dev/null && httpd -p 8080 -h /www && sleep infinity"];
          }
        ];
      };
    }
    extra;
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      (pod "web" "alpha" {})
      (pod "client" "beta" {})
      (pod "bw" "beta" {
        metadata.annotations = {
          "kubernetes.io/egress-bandwidth" = "10M";
          "kubernetes.io/ingress-bandwidth" = "10M";
        };
      })
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "web";
          namespace = "default";
        };
        spec = {
          ipFamilyPolicy = "PreferDualStack";
          selector.app = "web";
          ports = [
            {
              port = 8080;
              targetPort = 8080;
            }
          ];
        };
      }
    ];
  };
  kubeDns = {
    matchLabels = {
      "k8s:io.kubernetes.pod.namespace" = "kube-system";
      "k8s-app" = "kube-dns";
    };
  };
  cnp = name: spec:
    builtins.toJSON {
      apiVersion = "cilium.io/v2";
      kind = "CiliumNetworkPolicy";
      metadata = {
        inherit name;
        namespace = "default";
      };
      inherit spec;
    };
  dnsPort = rules:
    {
      ports = [
        {
          port = "53";
          protocol = "UDP";
        }
        {
          port = "53";
          protocol = "TCP";
        }
      ];
    }
    // rules;
  port8080 = rules:
    {
      ports = [
        {
          port = "8080";
          protocol = "TCP";
        }
      ];
    }
    // rules;
  policies = {
    # bw: an egress DNS rule only (L7 DNS), plain L4 toward web
    bw-dns = cnp "bw-dns" {
      endpointSelector.matchLabels.app = "bw";
      egress = [
        {
          toEndpoints = [kubeDns];
          toPorts = [(dnsPort {rules.dns = [{matchPattern = "*";}];})];
        }
        {
          toEndpoints = [{matchLabels.app = "web";}];
          toPorts = [(port8080 {})];
        }
      ];
    };
    # bw: an egress HTTP rule toward web, DNS plain L4
    bw-http = cnp "bw-http" {
      endpointSelector.matchLabels.app = "bw";
      egress = [
        {
          toEndpoints = [kubeDns];
          toPorts = [(dnsPort {})];
        }
        {
          toEndpoints = [{matchLabels.app = "web";}];
          toPorts = [(port8080 {rules.http = [{}];})];
        }
      ];
    };
    # bw: an ingress HTTP rule only
    bw-ingress-http = cnp "bw-ingress-http" {
      endpointSelector.matchLabels.app = "bw";
      ingress = [
        {
          fromEndpoints = [{}];
          toPorts = [(port8080 {rules.http = [{}];})];
        }
      ];
    };
    # web: only GET /ok from the client (HTTP, Envoy)
    web-l7 = cnp "web-l7" {
      endpointSelector.matchLabels.app = "web";
      ingress = [
        {
          fromEndpoints = [{matchLabels.app = "client";}];
          toPorts = [
            (port8080 {
              rules.http = [
                {
                  method = "GET";
                  path = "/ok";
                }
              ];
            })
          ];
        }
      ];
    };
    # client: DNS only for web's name (the agent's DNS proxy)
    client-dns = cnp "client-dns" {
      endpointSelector.matchLabels.app = "client";
      egress = [
        {
          toEndpoints = [kubeDns];
          toPorts = [(dnsPort {rules.dns = [{matchName = "web.default.svc.cluster.local";}];})];
        }
        {
          toEndpoints = [{matchLabels.app = "web";}];
          toPorts = [(port8080 {})];
        }
      ];
    };
  };
  # a pod that may set marks in its own netns (NET_ADMIN)
  forger = builtins.toJSON {
    apiVersion = "v1";
    kind = "Pod";
    metadata = {
      name = "forger";
      namespace = "default";
      labels.app = "forger";
    };
    spec = {
      nodeName = "beta";
      terminationGracePeriodSeconds = 1;
      containers = [
        {
          name = "main";
          image = "nfttool:probe";
          securityContext.capabilities.add = ["NET_ADMIN"];
        }
      ];
    };
  };
  # tier B: the monitoring host's identity, metrics only
  metricsRbac = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRole";
        metadata.name = "clan-monitoring-metrics";
        rules = [
          {
            apiGroups = [""];
            resources = ["nodes/metrics"];
            verbs = ["get"];
          }
          {
            nonResourceURLs = ["/metrics"];
            verbs = ["get"];
          }
        ];
      }
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRoleBinding";
        metadata.name = "clan-monitoring-metrics";
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "ClusterRole";
          name = "clan-monitoring-metrics";
        };
        subjects = [
          {
            apiGroup = "rbac.authorization.k8s.io";
            kind = "User";
            name = "clan-monitoring";
          }
        ];
      }
    ];
  };
in {
  name = suiteName;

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
            };
          };
        };

        ${distro} = {
          module.name = distro;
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
            clusters = [distro];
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
    clusterNode = name: memory: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name})];
      services.${distro}.images = images pkgs;
      systemd.tmpfiles.rules = lib.optionals (!k3s) (map rke2ImageLink (images pkgs));
      virtualisation = {
        cores = 2;
        memorySize = memory;
        diskSize = 10240;
      };
      environment.systemPackages = [pkgs.kubectl pkgs.curl pkgs.jq pkgs.openssl pkgs.iproute2];
    };
  in {
    alpha = {pkgs, ...}: {
      services.prometheus.exporters = {
        frr = {
          enable = true;
          listenAddress = "127.0.0.1";
        };
        wireguard = {
          enable = true;
          listenAddress = "127.0.0.1";
        };
        systemd = {
          enable = true;
          listenAddress = "127.0.0.1";
        };
      };
      imports = [
        (clusterNode "alpha" (
          if k3s
          then 4608
          else 6144
        ))
      ];
      environment.etc =
        {
          "probe/workload.json".text = workload;
          "probe/hubble-objects.yaml".source = hubbleObjects pkgs;
          "probe/hubble-config.json".text = hubbleConfig;
          "probe/hubble-ds.json".text = hubbleDaemonSet;
          "probe/metrics-rbac.json".text = metricsRbac;
          "probe/forger.json".text = forger;
        }
        // lib.mapAttrs' (name: text: lib.nameValuePair "probe/cnp-${name}.json" {inherit text;}) policies;
    };
    beta = clusterNode "beta" (
      if k3s
      then 3584
      else 4608
    );
    mon = {pkgs, ...}: {
      imports = [(fixture nodeAddress.mon)];
      environment.systemPackages = [pkgs.curl pkgs.jq pkgs.iproute2];
      virtualisation = {
        cores = 2;
        memorySize = 2048;
      };
    };
  };

  testScript = ''
    import json
    import time

    KUBECTL = "env KUBECONFIG=${kubeconfig} kubectl"
    DATA = "${dataDir}"
    DISTRO = "${distro}"
    SERVER_UNIT = "${serverUnit}"
    AGENT_UNIT = "${agentUnit}"
    fabric = ${builtins.toJSON fabricAddress}
    IPUTILS = "${pkgsForPing.iputils}/bin/ping"
    RUN_ALL = False

    def finding(label, value):
        print(f"FINDING {label}: {value}")

    def k(cmd, machine=None):
        return (machine or alpha).execute(f"{KUBECTL} {cmd} 2>&1")

    def kexec(pod, cmd, timeout=90):
        status, out = alpha.execute(f"timeout {timeout} {KUBECTL} exec {pod} -- {cmd} 2>&1")
        return status, out.strip()

    def agent_pod(node):
        return alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o jsonpath='{{.items[0].metadata.name}}'").strip()

    def dbg(node, cmd, timeout=60):
        pod = agent_pod(node)
        return alpha.execute(f"timeout {timeout} {KUBECTL} -n kube-system exec {pod} -c cilium-agent -- {cmd} 2>&1")

    def pod_ip(name, family):
        ips = json.loads(alpha.succeed(f"{KUBECTL} get pod {name} -o jsonpath='{{.status.podIPs}}'"))
        for entry in ips:
            if (":" in entry["ip"]) == (family == 6):
                return entry["ip"]
        return None

    def url(ip, path):
        return f"http://[{ip}]:8080{path}" if ":" in ip else f"http://{ip}:8080{path}"

    def fetch(pod, ip, path, timeout=60):
        """busybox wget from a pod; returns (rc, seconds, output)"""
        start = time.time()
        status, out = kexec(pod, f"wget -T {timeout} -O /dev/null {url(ip, path)}", timeout=timeout + 30)
        return status, round(time.time() - start, 2), out[-300:]

    def apply_policy(name):
        alpha.succeed(f"{KUBECTL} apply -f /etc/probe/cnp-{name}.json")
        time.sleep(8)

    def delete_policy(name):
        alpha.succeed(f"{KUBECTL} delete -f /etc/probe/cnp-{name}.json --ignore-not-found")
        time.sleep(8)

    def wait_ready(limit=900):
        return seconds_until(alpha, f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2 && {KUBECTL} -n kube-system rollout status ds/cilium --timeout=5s", limit=limit)

    with subtest("P1 the cluster and the workload come up; versions; the L7 proxy as shipped"):
        start_all()
        alpha.wait_for_unit(f"{SERVER_UNIT}.service", timeout=900)
        alpha.wait_until_succeeds(f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2", timeout=900)
        print_versions(alpha, ["kernel", DISTRO, "cilium", "frr"])
        alpha.succeed(f"{KUBECTL} apply -f /etc/probe/workload.json")
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/web pod/client pod/bw --timeout=60s", timeout=600)
        observe("P1 kernel on beta", beta, "uname -r")
        observe("P1 Envoy as a DaemonSet", alpha, f"{KUBECTL} -n kube-system get ds -o wide")
        observe("P1 cilium-config L7 keys", alpha, f"{KUBECTL} -n kube-system get cm cilium-config -o json | jq '.data | with_entries(select(.key | test(\"l7|envoy|proxy|tproxy|dns|bandwidth|netkit|datapath|cluster-name\")))'")
        status, out = dbg("beta", "cilium-dbg status --verbose")
        finding("P1 cilium-dbg status (proxy, bandwidth, datapath lines)", "\n" + "\n".join(line for line in out.splitlines() if any(word in line.lower() for word in ("proxy", "envoy", "bandwidth", "datapath", "host routing", "masquerad", "kube-proxy", "netkit", "hubble"))))
        observe("P1 the kube-dns pods' labels", alpha, f"{KUBECTL} -n kube-system get pods -l k8s-app=kube-dns --show-labels")
        print("PROBE_UP_OK")

    with subtest("P11 full-size pod packets over the WireGuard fabric (cilium#49915)"):
        alpha.succeed(f"{KUBECTL} run mtu --image=nfttool:probe --overrides='{{\"spec\":{{\"nodeName\":\"beta\",\"terminationGracePeriodSeconds\":1}}}}'")
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/mtu --timeout=30s", timeout=300)
        mtu = int(alpha.succeed(f"{KUBECTL} exec mtu -- cat /sys/class/net/eth0/mtu").strip())
        observe("P11 device MTUs on beta", beta, "ip -o link | grep -E ' rf| cilium_host' | sed -E 's/^[0-9]+: ([^:@]+).* mtu ([0-9]+).*/\\1 \\2/'")
        for family in (4, 6):
            ip = pod_ip("web", family)
            header = 28 if family == 4 else 48
            status, out = alpha.execute(f"{KUBECTL} exec mtu -- ping -{family} -c 2 -W 2 {ip} 2>&1")
            finding(f"P11 control ping IPv{family} (56 bytes)", f"rc={status} {out.strip().splitlines()[-1] if out.strip() else '-'}")
            results = {}
            for size in (mtu - header - 300, mtu - header - 20, mtu - header - 11, mtu - header - 10, mtu - header - 5, mtu - header - 1, mtu - header):
                status, out = alpha.execute(f"{KUBECTL} exec mtu -- {IPUTILS} -{family} -M do -c 3 -W 2 -s {size} {ip} 2>&1")
                results[size + header] = "ok" if status == 0 else "LOST " + (out.strip().splitlines()[-1] if out.strip() else "-")
            finding(f"P11 mtu (beta) -> web (alpha) IPv{family}, packet size, pod MTU {mtu}", results)
            status, out = alpha.execute(f"{KUBECTL} exec mtu -- {IPUTILS} -{family} -M do -c 2 -W 2 -s {mtu - header + 1} {ip} 2>&1")
            finding(f"P11 one byte over the pod MTU IPv{family}", f"rc={status} {out.strip().splitlines()[-1] if out.strip() else '-'}")
        status, seconds, out = fetch("mtu", pod_ip("web", 4), "/big", timeout=30)
        finding("P11 12 MiB TCP web -> mtu over the fabric", f"rc={status} {seconds} s")
        print("PROBE_MTU_OK")

    if RUN_ALL:
        with subtest("P10 a forged proxy mark from a privileged pod"):
            alpha.succeed(f"{KUBECTL} create namespace forge && {KUBECTL} label namespace forge pod-security.kubernetes.io/enforce=privileged")
            alpha.succeed(f"sed 's/\"namespace\":\"default\"/\"namespace\":\"forge\"/' /etc/probe/forger.json > /tmp/forger.json && {KUBECTL} apply -f /tmp/forger.json")
            alpha.wait_until_succeeds(f"{KUBECTL} -n forge wait --for=condition=Ready pod/forger --timeout=30s", timeout=300)
            forger_ip = json.loads(alpha.succeed(f"{KUBECTL} -n forge get pod forger -o jsonpath='{{.status.podIPs}}'"))[0]["ip"]
            finding("P10 forger admitted in a privileged namespace", forger_ip)
            for node in (alpha, beta):
                node.succeed(
                    "nft add table inet probe;"
                    "nft 'add chain inet probe pre { type filter hook prerouting priority -500; }';"
                    f"nft add rule inet probe pre ip saddr {forger_ip} tcp dport '{{ 10250, 9963 }}' log prefix '\"probe-forge \"' flags all"
                )
            out = alpha.execute(f"{KUBECTL} -n forge exec forger -- sh -c 'nft add table ip t && nft add chain ip t o \"{{ type route hook output priority 0; }}\" && nft add rule ip t o meta mark set 0x200 && nft list ruleset' 2>&1")
            finding("P10 the forger marks its own packets 0x200", f"rc={out[0]} {out[1][-300:]}")
            def forge_round(level):
                result = {}
                for node in ("beta", "alpha"):
                    for port in (10250, 9963):
                        status, _ = alpha.execute(f"timeout 20 {KUBECTL} -n forge exec forger -- nc -z -w 3 {fabric[node]['ipv4']} {port}")
                        result[f"forger -> {node}:{port}"] = "OPEN" if status == 0 else "closed"
                finding(f"P10 {level}", result)
                for node in (alpha, beta):
                    observe(f"P10 {level}: the mark the host sees on {node.name}", node, "journalctl -k --no-pager -o cat | grep probe-forge | grep -o -E 'IN=[^ ]* .*DPT=[0-9]+|MARK=[^ ]*' | paste - - | sort | uniq -c | tail -6")
            def exempt(rules, tag):
                for node in (alpha, beta):
                    for chain, rule in rules:
                        node.succeed(f"nft insert rule inet nixos-fw {chain} {rule} counter accept comment {tag}")
            def unexempt(tag):
                for node in (alpha, beta):
                    node.succeed(f"for chain in rpfilter input; do for h in $(nft -a list chain inet nixos-fw $chain | grep 'comment \"{tag}\"' | sed 's/.*# handle //'); do nft delete rule inet nixos-fw $chain handle $h; done; done")
            forge_round("no exemption")
            exempt([("rpfilter", "meta mark and 0x00000f00 == 0x00000200 socket transparent 1"), ("input", "meta mark and 0x00000f00 == 0x00000200 socket transparent 1")], "narrow")
            forge_round("narrow exemption (mark and socket transparent)")
            unexempt("narrow")
            exempt([("rpfilter", "meta mark and 0x00000f00 == { 0x00000200, 0x00000a00, 0x00000b00 }"), ("input", "meta mark and 0x00000f00 == 0x00000200")], "broad")
            forge_round("broad exemption (mark only)")
            unexempt("broad")
            print("PROBE_FORGE_OK")

        with subtest("P2 Hubble with supplied certificates, Relay and UI"):
            cluster = alpha.succeed(f"{KUBECTL} -n kube-system get cm cilium-config -o jsonpath='{{.data.cluster-name}}'").strip()
            finding("P2 cluster-name", cluster)
            alpha.succeed(
                "set -e; mkdir -p /tmp/hubble && cd /tmp/hubble;"
                "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 -keyout ca.key -out ca.crt -subj /CN=hubble-ca;"
                f"openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout server.key -out server.csr -subj /CN=*.{cluster}.hubble-grpc.cilium.io;"
                f"printf 'subjectAltName=DNS:*.{cluster}.hubble-grpc.cilium.io\\nextendedKeyUsage=serverAuth,clientAuth\\n' > server.ext;"
                "openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -extfile server.ext -out server.crt;"
                "openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout relay.key -out relay.csr -subj /CN=*.hubble-relay.cilium.io;"
                "printf 'subjectAltName=DNS:*.hubble-relay.cilium.io\\nextendedKeyUsage=clientAuth\\n' > relay.ext;"
                "openssl x509 -req -in relay.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -extfile relay.ext -out relay.crt"
            )
            alpha.succeed(f"cd /tmp/hubble && {KUBECTL} -n kube-system create secret generic hubble-server-certs --type=kubernetes.io/tls --from-file=ca.crt=ca.crt --from-file=tls.crt=server.crt --from-file=tls.key=server.key")
            alpha.succeed(f"cd /tmp/hubble && {KUBECTL} -n kube-system create secret generic hubble-relay-client-certs --type=kubernetes.io/tls --from-file=ca.crt=ca.crt --from-file=tls.crt=relay.crt --from-file=tls.key=relay.key")
            alpha.succeed(f"sed 's/cluster-name: default/cluster-name: {cluster}/' /etc/probe/hubble-objects.yaml > /tmp/hubble/objects.yaml")
            observe("P2 apply the Hubble objects", alpha, f"{KUBECTL} apply -f /tmp/hubble/objects.yaml")
            observe("P2 patch cilium-config", alpha, f"{KUBECTL} -n kube-system patch cm cilium-config --type merge --patch-file /etc/probe/hubble-config.json")
            observe("P2 patch the agent DaemonSet", alpha, f"{KUBECTL} -n kube-system patch ds cilium --type strategic --patch-file /etc/probe/hubble-ds.json")
            observe("P2 the agents roll", alpha, f"timeout 400 {KUBECTL} -n kube-system rollout status ds/cilium --timeout=380s")
            got = seconds_until(alpha, f"{KUBECTL} -n kube-system rollout status deploy/hubble-relay --timeout=5s && {KUBECTL} -n kube-system rollout status deploy/hubble-ui --timeout=5s", limit=400)
            finding("P2 Relay and UI ready after (s)", got)
            observe("P2 Hubble pods", alpha, f"{KUBECTL} -n kube-system get pods -o wide | grep -E 'hubble|cilium-'")
            status, out = dbg("beta", "hubble status")
            finding("P2 hubble status on beta (local socket)", f"rc={status}\n{out}")
            relay = alpha.succeed(f"{KUBECTL} -n kube-system get svc hubble-relay -o jsonpath='{{.spec.clusterIP}}'").strip()
            time.sleep(20)
            status, out = dbg("beta", f"hubble status --server {relay}:80")
            finding("P2 hubble status through Relay (before any firewall change)", f"rc={status}\n{out}")
            status, out = dbg("beta", f"hubble list nodes --server {relay}:80")
            finding("P2 hubble list nodes through Relay (before)", f"rc={status}\n{out}")
            observe("P2 Relay log", alpha, f"{KUBECTL} -n kube-system logs deploy/hubble-relay --tail=25")
            observe("P2 Relay previous log", alpha, f"{KUBECTL} -n kube-system logs deploy/hubble-relay --previous --tail=15")
            observe("P2 hubble-peer endpoints", alpha, f"{KUBECTL} -n kube-system get endpointslices -l kubernetes.io/service-name=hubble-peer -o wide; {KUBECTL} -n kube-system get svc hubble-peer -o wide")
            for node in ("alpha", "beta"):
                status, out = kexec("client", f"nc -z -w 3 {fabric[node]['ipv4']} 4244")
                finding(f"P2 a pod reaches {node}:4244 (before)", f"rc={status} {out}")
            observe("P2 4244 listeners", alpha, "ss -tlnpH | grep -E ':4244|:9965' || true")
            observe("P2 nixos-fw chains", alpha, "nft list chains inet nixos-fw 2>&1 | grep chain")
            for node in (alpha, beta):
                observe(f"P2 temporary accept 4244 on {node.name}", node, "nft insert rule inet nixos-fw input tcp dport 4244 accept")
            for node in ("alpha", "beta"):
                status, out = kexec("client", f"nc -z -w 3 {fabric[node]['ipv4']} 4244")
                finding(f"P2 a pod reaches {node}:4244 (after)", f"rc={status} {out}")
            alpha.succeed(f"{KUBECTL} -n kube-system delete pod -l k8s-app=hubble-relay --wait=false")
            got = seconds_until(alpha, f"{KUBECTL} -n kube-system rollout status deploy/hubble-relay --timeout=5s", limit=180)
            finding("P2 a fresh Relay is ready after (s), 4244 accepted", got)
            status, out = dbg("beta", f"hubble list nodes --server {relay}:80")
            finding("P2 hubble list nodes through Relay (after accepting 4244 on the nodes)", f"rc={status}\n{out}")
            observe("P2 Relay log (after)", alpha, f"{KUBECTL} -n kube-system logs deploy/hubble-relay --tail=15")
            ui = alpha.succeed(f"{KUBECTL} -n kube-system get svc hubble-ui -o jsonpath='{{.spec.clusterIP}}'").strip()
            observe("P2 UI answers on its ClusterIP", alpha, f"curl -s -m 10 -o /dev/null -w '%{{http_code}}' http://{ui}/")
            observe("P2 UI backend log", alpha, f"{KUBECTL} -n kube-system logs deploy/hubble-ui -c backend --tail=15")
            observe("P2 Hubble metrics on the node (9965)", alpha, f"curl -s -m 10 http://{fabric['alpha']['ipv4']}:9965/metrics | grep -c '^hubble_' ; curl -s -m 10 http://[{fabric['alpha']['ipv6']}]:9965/metrics | grep -m3 '^hubble_'")
            observe("P2 the monitoring host reaches 4244 / 9965 / 9963 / 9964 on alpha?", mon, " ; ".join(f"echo {p}: $(curl -s -m 4 -o /dev/null -w '%{{http_code}}' http://{fabric['alpha']['ipv4']}:{p}/metrics)" for p in (4244, 9965, 9962, 9963, 9964)))
            print("PROBE_HUBBLE_OK")

        with subtest("P9 the exact proxy-mark exemption, a forged mark, availability, resources, metrics, exporters"):
            web4 = pod_ip("web", 4)
            web6 = pod_ip("web", 6)
            dns = alpha.succeed(f"{KUBECTL} -n kube-system get svc kube-dns -o jsonpath='{{.spec.clusterIP}}'").strip()
            alpha.succeed(f"{KUBECTL} run near --image=busybox:1.36.1 --labels=app=client --overrides='{{\"spec\":{{\"nodeName\":\"alpha\",\"terminationGracePeriodSeconds\":1}}}}' -- sleep infinity")
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/near --timeout=30s", timeout=300)
            # log every proxy-marked packet once per interface (prerouting and input)
            for node in (alpha, beta):
                node.succeed(
                    "nft add table inet probe;"
                    "nft 'add chain inet probe pre { type filter hook prerouting priority -500; }';"
                    "nft 'add chain inet probe inp { type filter hook input priority -500; }';"
                    "nft add rule inet probe pre meta mark and 0x00000f00 '{ 0x00000200, 0x00000a00, 0x00000b00 }' limit rate 20/minute log prefix '\"probe-pre \"' flags all;"
                    "nft add rule inet probe inp meta mark and 0x00000f00 '{ 0x00000200, 0x00000a00, 0x00000b00 }' limit rate 20/minute log prefix '\"probe-inp \"' flags all"
                )
            apply_policy("web-l7")
            apply_policy("client-dns")
            def l7_round(level):
                results = {}
                for who in ("client", "near"):
                    for ip in (web4, web6):
                        for path in ("/ok", "/deny"):
                            status, seconds, out = fetch(who, ip, path, timeout=6)
                            results[f"{who} {path} {'v6' if ':' in ip else 'v4'}"] = f"rc={status} {seconds}s"
                    status, out = kexec(who, f"nslookup web.default.svc.cluster.local {dns}", timeout=20)
                    results[f"{who} dns web"] = f"rc={status}"
                    status, out = kexec(who, f"nslookup kubernetes.default.svc.cluster.local {dns}", timeout=20)
                    results[f"{who} dns kubernetes (refused expected)"] = f"rc={status} {out.splitlines()[-1] if out else '-'}"
                finding(f"P9 {level}", "\n" + "\n".join(f"  {key}: {value}" for key, value in results.items()))
                return results
            def exemptions(rules, tag):
                for node in (alpha, beta):
                    for chain, rule in rules:
                        node.succeed(f"nft insert rule inet nixos-fw {chain} {rule} counter accept comment {tag}")
            def drop_exemptions(tag):
                for node in (alpha, beta):
                    node.succeed(f"for chain in rpfilter input; do for h in $(nft -a list chain inet nixos-fw $chain | grep 'comment \"{tag}\"' | sed 's/.*# handle //'); do nft delete rule inet nixos-fw $chain handle $h; done; done")
            def counters(tag):
                for node in (alpha, beta):
                    observe(f"P9 counters {tag} on {node.name}", node, f"nft list chain inet nixos-fw rpfilter | grep {tag}; nft list chain inet nixos-fw input | grep {tag}")
            narrow = [("rpfilter", "meta mark and 0x00000f00 == 0x00000200 socket transparent 1"), ("input", "meta mark and 0x00000f00 == 0x00000200 socket transparent 1")]
            exemptions(narrow, "narrow")
            l7_round("N1 both chains: mark 0x200 AND socket transparent")
            counters("narrow")
            for node in (alpha, beta):
                observe(f"P9 the kernel log of proxy-marked packets on {node.name}", node, "journalctl -k --no-pager -o cat | grep -E 'probe-(pre|inp)' | sed -E 's/(MACSRC|MACDST|MACPROTO|LEN|TOS|PREC|TTL|ID|WINDOW|RES|URGP|OPT \\([0-9A-F]*\\))=?[^ ]* ?//g' | sort | uniq -c | sort -rn | head -30")
            drop_exemptions("narrow")
            broad = [("rpfilter", "meta mark and 0x00000f00 == { 0x00000200, 0x00000a00, 0x00000b00 }"), ("input", "meta mark and 0x00000f00 == 0x00000200")]
            # forged mark: does a pod's own mark reach the host, and does an exemption let it in?
            observe("P9 the forger pod is admitted (NET_ADMIN)", alpha, f"{KUBECTL} apply -f /etc/probe/forger.json && {KUBECTL} wait --for=condition=Ready pod/forger --timeout=120s")
            forged = kexec("forger", "sh -c 'nft add table ip t && nft add chain ip t o \"{ type route hook output priority 0; }\" && nft add rule ip t o meta mark set 0x200 && nft add table ip6 t && nft add chain ip6 t o \"{ type route hook output priority 0; }\" && nft add rule ip6 t o meta mark set 0x200 && nft list ruleset'", timeout=30)
            finding("P9 the forger marks its own packets 0x200", f"rc={forged[0]} {forged[1][-300:]}")
            def forge_round(level):
                out = {}
                for node in ("beta", "alpha"):
                    for port in (10250, 9963):
                        status, text = kexec("forger", f"nc -z -w 3 {fabric[node]['ipv4']} {port}", timeout=20)
                        out[f"forger -> {node}:{port}"] = "OPEN" if status == 0 else "closed"
                finding(f"P9 forged mark, {level}", out)
                for node in (alpha, beta):
                    observe(f"P9 forged mark, {level}: logged on {node.name}", node, "journalctl -k --no-pager -o cat | grep -E 'probe-(pre|inp)' | grep -E 'DPT=(10250|9963)' | tail -4")
            forge_round("no exemption")
            exemptions(narrow, "narrow")
            forge_round("narrow exemption")
            drop_exemptions("narrow")
            exemptions(broad, "broad")
            forge_round("broad exemption")
            drop_exemptions("broad")
            exemptions(narrow, "narrow")
            # availability: DNS across an agent restart, HTTP across an Envoy restart
            def loop(pod, cmd, seconds, action, action_at=5):
                alpha.succeed(f"sh -c '{KUBECTL} exec {pod} -- sh -c \"end=\\$((\\$(date +%s)+{seconds})); ok=0; bad=0; while [ \\$(date +%s) -lt \\$end ]; do if {cmd} >/dev/null 2>&1; then ok=\\$((ok+1)); else bad=\\$((bad+1)); echo bad \\$(date +%s); fi; sleep 0.2; done; echo ok=\\$ok bad=\\$bad\" > /tmp/loop-{pod}.txt 2>&1 &'")
                time.sleep(action_at)
                alpha.execute(action)
                time.sleep(seconds - action_at + 8)
                observe(f"P9 loop in {pod} ({cmd})", alpha, f"cat /tmp/loop-{pod}.txt | tail -25")
            loop("client", f"nslookup web.default.svc.cluster.local {dns}", 70, f"{KUBECTL} -n kube-system delete pod {agent_pod('beta')} --wait=false")
            wait_ready(limit=300)
            loop("near", f"wget -q -T 2 -O /dev/null http://{web4}:8080/ok", 60, f"{KUBECTL} -n kube-system delete pod $({KUBECTL} -n kube-system get pod -l k8s-app=cilium-envoy --field-selector spec.nodeName=alpha -o name) --wait=false")
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status ds/cilium-envoy --timeout=5s", timeout=300)
            # resources at rest and under L7 load
            for node in (alpha, beta):
                observe(f"P9 RSS at rest on {node.name}", node, "ps -eo rss,comm | grep -E 'cilium-envoy|cilium-agent|cilium-operator|hubble' | sort -k2")
            alpha.execute(f"timeout 60 {KUBECTL} exec near -- sh -c 'i=0; while [ $i -lt 2000 ]; do wget -q -T 2 -O /dev/null http://{web4}:8080/ok; i=$((i+1)); done'")
            observe("P9 RSS after 2000 L7 requests on alpha", alpha, "ps -eo rss,pcpu,comm | grep -E 'cilium-envoy|cilium-agent' | sort -k3")
            # Hubble metrics cardinality, with and without IP labels
            observe("P9 Hubble series with IP labels (alpha)", alpha, f"curl -s http://{fabric['alpha']['ipv4']}:9965/metrics | grep -v '^#' | wc -l; curl -s http://{fabric['alpha']['ipv4']}:9965/metrics | grep -c '^hubble_http'")
            alpha.succeed(f"{KUBECTL} -n kube-system patch cm cilium-config --type merge -p '{{\"data\":{{\"hubble-metrics\":\"dns drop tcp flow icmp httpV2:exemplars=true;labelsContext=source_namespace,source_workload,destination_namespace,destination_workload,traffic_direction\"}}}}'")
            alpha.succeed(f"{KUBECTL} -n kube-system rollout restart ds/cilium")
            wait_ready(limit=300)
            alpha.execute(f"timeout 60 {KUBECTL} exec near -- sh -c 'i=0; while [ $i -lt 2000 ]; do wget -q -T 2 -O /dev/null http://{web4}:8080/ok; i=$((i+1)); done'")
            alpha.execute(f"timeout 60 {KUBECTL} exec client -- sh -c 'i=0; while [ $i -lt 300 ]; do wget -q -T 2 -O /dev/null http://{web4}:8080/ok; i=$((i+1)); done'")
            observe("P9 Hubble series with workload labels only (alpha)", alpha, f"curl -s http://{fabric['alpha']['ipv4']}:9965/metrics | grep -v '^#' | wc -l; curl -s http://{fabric['alpha']['ipv4']}:9965/metrics | grep -c '^hubble_http'")
            # tier A exporters
            for port, name in ((9342, "frr"), (9586, "wireguard"), (9558, "systemd")):
                observe(f"P9 the {name} exporter", alpha, f"systemctl is-active prometheus-{name}-exporter; curl -s -m 5 http://127.0.0.1:{port}/metrics | grep -v '^#' | wc -l; curl -s -m 5 http://127.0.0.1:{port}/metrics | grep -v '^#' | grep -E '^(frr_bgp_peer_state|frr_bfd|wireguard_latest_handshake|wireguard_peer|systemd_unit_state)' | head -4")
                observe(f"P9 the {name} exporter journal", alpha, f"journalctl -u prometheus-{name}-exporter --no-pager -n 6 -o cat")
            # the kubelet's address, waited for properly
            beta.succeed(f"mkdir -p /etc/rancher/{DISTRO}/config.yaml.d && printf 'kubelet-arg:\\n  - \"address={fabric['beta']['ipv4']}\"\\n' > /etc/rancher/{DISTRO}/config.yaml.d/99-probe.yaml")
            beta.execute(f"timeout 300 systemctl restart {AGENT_UNIT}.service")
            got = seconds_until(beta, "ss -tlnH | grep -E ':10250 '", limit=240)
            finding("P9 kubelet address = fabric IPv4: 10250 back after (s)", got)
            observe("P9 beta's kubelet listeners", beta, "ss -tlnpH | grep -E ':(10250|10248) '")
            time.sleep(20)
            observe("P9 logs and exec to a pod on beta", alpha, f"{KUBECTL} logs client --tail=1; {KUBECTL} exec client -- true && echo exec-ok")
            observe("P9 kubelet metrics over the fabric IPv6 with the address set", alpha, f"curl -s -m 5 -k -o /dev/null -w '%{{http_code}}' https://[{fabric['beta']['ipv6']}]:10250/healthz")
            print("PROBE_P9_OK")

        with subtest("P3 bandwidth limits with and without L7 rules"):
            bw4 = pod_ip("bw", 4)
            web4 = pod_ip("web", 4)
            def bandwidth_round(label):
                status, listing = dbg("beta", "cilium-dbg bpf bandwidth list")
                finding(f"P3 {label}: bpf bandwidth list on beta", "\n" + listing)
                egress = fetch("web", bw4, "/big")
                ingress = fetch("bw", web4, "/big")
                egress_note = egress[2] if egress[0] else "-"
                ingress_note = ingress[2] if ingress[0] else "-"
                finding(f"P3 {label}: 12 MiB web <- bw (bw's egress, limit 10M)", f"rc={egress[0]} {egress[1]} s {egress_note}")
                finding(f"P3 {label}: 12 MiB bw <- web (bw's ingress, limit 10M)", f"rc={ingress[0]} {ingress[1]} s {ingress_note}")
            control_run = fetch("client", web4, "/big")
            finding("P3 control: 12 MiB client <- web, no limit", f"rc={control_run[0]} {control_run[1]} s")
            bandwidth_round("no policy")
            apply_policy("bw-dns")
            bandwidth_round("egress DNS rule only")
            status, out = kexec("bw", "nslookup web.default.svc.cluster.local")
            finding("P3 bw resolves under its DNS rule", f"rc={status} {out[-200:]}")
            delete_policy("bw-dns")
            apply_policy("bw-http")
            bandwidth_round("egress HTTP rule")
            delete_policy("bw-http")
            apply_policy("bw-ingress-http")
            bandwidth_round("ingress HTTP rule")
            delete_policy("bw-ingress-http")
            bandwidth_round("policies removed again")
            print("PROBE_BANDWIDTH_OK")

        with subtest("P4 L7 HTTP and DNS rules on netkit, both families; Hubble's L7 flows"):
            apply_policy("web-l7")
            for family in (4, 6):
                ip = pod_ip("web", family)
                for path in ("/ok", "/deny", "/ok?token=secret123"):
                    status, seconds, out = fetch("client", ip, path, timeout=10)
                    finding(f"P4 HTTP rule: client GET {path} to web IPv{family}", f"rc={status} {out[-160:]}")
                status, seconds, out = fetch("bw", ip, "/ok", timeout=10)
                finding(f"P4 HTTP rule: bw (not allowed) GET /ok to web IPv{family}", f"rc={status} {out[-160:]}")
            status, out = dbg("alpha", "hubble observe --last 30 --protocol http -o compact")
            finding("P4 Hubble HTTP flows on alpha (redaction: no token value)", "\n" + out[-2500:])
            delete_policy("web-l7")
            apply_policy("client-dns")
            for name in ("web.default.svc.cluster.local", "kubernetes.default.svc.cluster.local", "web"):
                status, out = kexec("client", f"nslookup {name}")
                finding(f"P4 DNS rule: client resolves {name}", f"rc={status} {out[-240:]}")
            status, out = dbg("beta", "hubble observe --last 20 --protocol dns -o compact")
            finding("P4 Hubble DNS flows on beta", "\n" + out[-2000:])
            delete_policy("client-dns")
            status, out = dbg("beta", "cilium-dbg status --verbose")
            finding("P4 proxy status on beta", "\n" + "\n".join(line for line in out.splitlines() if "proxy" in line.lower() or "redirect" in line.lower()))
            observe("P4 the Envoy listeners and TPROXY rules on beta", beta, "ss -tlnpH | grep -i envoy | head; nft list ruleset | grep -i -c tproxy")
            print("PROBE_L7_OK")

        with subtest("P5 the tier B client certificate"):
            alpha.succeed(
                "set -e; mkdir -p /tmp/tierb && cd /tmp/tierb;"
                "openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout mon.key -out mon.csr -subj /O=clan-monitoring/CN=clan-monitoring;"
                "printf 'extendedKeyUsage=clientAuth\\n' > mon.ext;"
                f"openssl x509 -req -in mon.csr -CA {DATA}/server/tls/client-ca.crt -CAkey {DATA}/server/tls/client-ca.key -CAcreateserial -days 30 -extfile mon.ext -out mon.crt"
            )
            observe("P5 kubelet serving certificate on beta (issuer, SANs)", beta, f"openssl x509 -in {DATA}/agent/serving-kubelet.crt -noout -issuer -ext subjectAltName")
            observe("P5 API server serving certificate (issuer, SANs)", alpha, f"openssl x509 -in {DATA}/server/tls/serving-kube-apiserver.crt -noout -issuer -ext subjectAltName")
            cert = "--cert /tmp/tierb/mon.crt --key /tmp/tierb/mon.key"
            def code(machine, target, path, extra=""):
                return machine.execute(f"curl -s -m 8 -o /dev/null -w '%{{http_code}}' {extra} {target}{path}")[1].strip()
            kubelet4 = f"https://{fabric['beta']['ipv4']}:10250"
            kubelet6 = f"https://[{fabric['beta']['ipv6']}]:10250"
            api = f"https://{fabric['alpha']['ipv4']}:6443"
            paths = ("/metrics", "/metrics/cadvisor", "/metrics/resource", "/metrics/probes", "/pods", "/stats/summary")
            finding("P5 before RBAC: kubelet", {p: code(alpha, kubelet4, p, f"-k {cert}") for p in paths})
            finding("P5 before RBAC: API /metrics", code(alpha, api, "/metrics", f"-k {cert}"))
            alpha.succeed(f"{KUBECTL} apply -f /etc/probe/metrics-rbac.json")
            # the kubelet caches an authorization denial (30 s by default)
            time.sleep(45)
            finding("P5 with RBAC: kubelet over the fabric IPv4", {p: code(alpha, kubelet4, p, f"-k {cert}") for p in paths})
            finding("P5 with RBAC: kubelet over the fabric IPv6", {p: code(alpha, kubelet6, p, f"-k {cert}") for p in paths})
            finding("P5 with RBAC: kubelet, TLS verified against server-ca", code(alpha, kubelet4, "/metrics", f"--cacert {DATA}/server/tls/server-ca.crt {cert}"))
            finding("P5 with RBAC: API server", {p: code(alpha, api, p, f"-k {cert}") for p in ("/metrics", "/api/v1/pods", "/api/v1/secrets", "/api/v1/nodes", "/livez")})
            finding("P5 with RBAC: API server, TLS verified against server-ca", code(alpha, api, "/metrics", f"--cacert {DATA}/server/tls/server-ca.crt {cert}"))
            sample = alpha.execute(f"curl -s -m 8 -k {cert} {kubelet4}/metrics/cadvisor | grep -c '^container_'")[1].strip()
            finding("P5 cAdvisor container_ series on beta", sample)
            mon.succeed("mkdir -p /tmp/tierb")
            for name in ("mon.crt", "mon.key"):
                content = alpha.succeed(f"cat /tmp/tierb/{name}")
                mon.succeed(f"cat > /tmp/tierb/{name} <<'EOF'\n{content}EOF")
            finding("P5 from the monitoring host (firewall as rendered today): kubelet, API", {"kubelet": code(mon, kubelet4, "/metrics", f"-k {cert}"), "api": code(mon, api, "/metrics", f"-k {cert}")})
            print("PROBE_TIERB_OK")

        with subtest("P7 exact binds: the kubelet's address, the API server's bind"):
            a4 = fabric["alpha"]["ipv4"]
            beta.succeed(f"mkdir -p /etc/rancher/{DISTRO}/config.yaml.d && printf 'kubelet-arg:\\n  - \"address={fabric['beta']['ipv4']}\"\\n' > /etc/rancher/{DISTRO}/config.yaml.d/99-probe.yaml && cat /etc/rancher/{DISTRO}/config.yaml.d/99-probe.yaml")
            beta.execute(f"timeout 300 systemctl restart {AGENT_UNIT}.service")
            got = wait_ready(limit=300)
            finding("P7 kubelet address = fabric IPv4 on beta: Ready again after (s)", got)
            observe("P7 beta's kubelet listeners", beta, "ss -tlnpH | grep -E ':(10250|10248) '")
            observe("P7 logs and exec to a pod on beta", alpha, f"{KUBECTL} logs client --tail=1; {KUBECTL} exec client -- true && echo exec-ok")
            observe("P7 the node's InternalIP addresses", alpha, f"{KUBECTL} get node beta -o jsonpath='{{.status.addresses}}'")
            observe("P7 the kubeconfig's server", alpha, f"grep server: /etc/rancher/{DISTRO}/{DISTRO}.yaml")
            option = "bind-address" if DISTRO == "k3s" else "kube-apiserver-arg"
            line = f"bind-address: {a4}" if DISTRO == "k3s" else f'kube-apiserver-arg:\n  - "bind-address={a4}"'
            alpha.succeed(f"mkdir -p /etc/rancher/{DISTRO}/config.yaml.d && cat > /etc/rancher/{DISTRO}/config.yaml.d/99-probe.yaml <<'EOF'\n{line}\nEOF")
            alpha.execute(f"timeout 300 systemctl restart {SERVER_UNIT}.service")
            got = wait_ready(limit=300)
            finding(f"P7 API bind ({option}) = fabric IPv4: Ready again after (s)", got)
            observe("P7 alpha's API listeners", alpha, "ss -tlnpH | grep -E ':(6443|6444|9345) '")
            status, out = kexec("client", "wget -q -T 5 -O - --no-check-certificate https://kubernetes.default.svc/livez")
            finding("P7 a pod reaches the API Service", f"rc={status} {out[-200:]}")
            observe("P7 logs and exec through the API", alpha, f"{KUBECTL} logs web --tail=1; {KUBECTL} exec web -- true && echo exec-ok")
            print("PROBE_BINDS_OK")

    print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName)}_OK")
  '';
}
