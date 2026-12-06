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
  images = pkgs: [(busyboxImage pkgs)] ++ hubbleImages pkgs;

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

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    DATA = "${dataDir}"
    DISTRO = "${distro}"
    SERVER_UNIT = "${serverUnit}"
    AGENT_UNIT = "${agentUnit}"
    fabric = ${builtins.toJSON fabricAddress}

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
        return seconds_until(alpha, f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2 && {KUBECTL} get pods -A --no-headers | grep -v -E 'Running|Completed' | wc -l | grep -x 0", limit=limit)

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
        observe("P2 4244 listeners", alpha, "ss -tlnpH | grep -E ':4244|:9965' || true")
        observe("P2 nixos-fw chains", alpha, "nft list chains inet nixos-fw 2>&1 | grep chain")
        for node in (alpha, beta):
            observe(f"P2 temporary accept 4244 on {node.name}", node, "nft insert rule inet nixos-fw input tcp dport 4244 accept")
        time.sleep(30)
        status, out = dbg("beta", f"hubble list nodes --server {relay}:80")
        finding("P2 hubble list nodes through Relay (after accepting 4244 on the nodes)", f"rc={status}\n{out}")
        observe("P2 Relay log (after)", alpha, f"{KUBECTL} -n kube-system logs deploy/hubble-relay --tail=15")
        ui = alpha.succeed(f"{KUBECTL} -n kube-system get svc hubble-ui -o jsonpath='{{.spec.clusterIP}}'").strip()
        observe("P2 UI answers on its ClusterIP", alpha, f"curl -s -m 10 -o /dev/null -w '%{{http_code}}' http://{ui}/")
        observe("P2 UI backend log", alpha, f"{KUBECTL} -n kube-system logs deploy/hubble-ui -c backend --tail=15")
        observe("P2 Hubble metrics on the node (9965)", alpha, f"curl -s -m 10 http://{fabric['alpha']['ipv4']}:9965/metrics | grep -c '^hubble_' ; curl -s -m 10 http://[{fabric['alpha']['ipv6']}]:9965/metrics | grep -m3 '^hubble_'")
        observe("P2 the monitoring host reaches 4244 / 9965 / 9963 / 9964 on alpha?", mon, " ; ".join(f"echo {p}: $(curl -s -m 4 -o /dev/null -w '%{{http_code}}' http://{fabric['alpha']['ipv4']}:{p}/metrics)" for p in (4244, 9965, 9962, 9963, 9964)))
        print("PROBE_HUBBLE_OK")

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
        time.sleep(5)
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

    with subtest("P6 every listener"):
        for machine in (alpha, beta, mon):
            observe(f"P6 TCP listeners on {machine.name}", machine, "ss -tlnpH | sort -k4")
            observe(f"P6 UDP listeners on {machine.name}", machine, "ss -ulnpH | sort -k4")
        observe(f"P6 {DISTRO} etcd and kubelet flags on alpha", alpha, "ps -eo args | grep -E '^(etcd|kube-apiserver|kubelet)' | tr ' ' '\\n' | grep -E 'listen|bind|address|advertise|node-ip' | sort -u | head -40; true")
        print("PROBE_LISTENERS_OK")

    with subtest("P7 exact binds"):
        a4, a6 = fabric["alpha"]["ipv4"], fabric["alpha"]["ipv6"]
        def restart_server(label, yaml):
            alpha.succeed(f"mkdir -p /etc/rancher/{DISTRO}/config.yaml.d && cat > /etc/rancher/{DISTRO}/config.yaml.d/99-probe.yaml <<'EOF'\n{yaml}\nEOF")
            alpha.execute(f"timeout 600 systemctl restart {SERVER_UNIT}.service")
            got = wait_ready(limit=600)
            finding(f"P7 {label}: cluster healthy again after (s)", got)
            observe(f"P7 {label}: listeners", alpha, "ss -tlnpH | grep -E ':(2379|2380|2381|6443|10250|9345|6444) ' | sort -k4")
            return got
        restart_server("etcd metrics on loopback + fabric", f'etcd-arg:\n  - "listen-metrics-urls=http://127.0.0.1:2381,http://{a4}:2381,http://[{a6}]:2381"')
        observe("P7 etcd metrics over the fabric", alpha, f"curl -s -m 5 http://{a4}:2381/metrics | grep -c '^etcd_'; curl -s -m 5 http://[{a6}]:2381/metrics | grep -c '^etcd_'")
        restart_server("etcd client URLs loopback + fabric v4 + v6", f'etcd-arg:\n  - "listen-metrics-urls=http://127.0.0.1:2381,http://{a4}:2381,http://[{a6}]:2381"\n  - "listen-client-urls=https://127.0.0.1:2379,https://{a4}:2379,https://[{a6}]:2379"')
        restart_server("API server bind-address = fabric IPv4", f'etcd-arg:\n  - "listen-metrics-urls=http://127.0.0.1:2381,http://{a4}:2381,http://[{a6}]:2381"\n  - "listen-client-urls=https://127.0.0.1:2379,https://{a4}:2379,https://[{a6}]:2379"\nkube-apiserver-arg:\n  - "bind-address={a4}"')
        status, out = kexec("client", "wget -q -T 5 -O - --no-check-certificate https://kubernetes.default.svc/livez")
        finding("P7 a pod reaches the API Service with bind-address = fabric IPv4", f"rc={status} {out[-200:]}")
        observe("P7 logs/exec through the API to a kubelet", alpha, f"{KUBECTL} logs web --tail=1; {KUBECTL} exec web -- true && echo exec-ok")
        restart_server("bind-address removed again", f'etcd-arg:\n  - "listen-metrics-urls=http://127.0.0.1:2381,http://{a4}:2381,http://[{a6}]:2381"\n  - "listen-client-urls=https://127.0.0.1:2379,https://{a4}:2379,https://[{a6}]:2379"')
        observe("P7 the kubeconfig's server", alpha, f"grep server: /etc/rancher/{DISTRO}/{DISTRO}.yaml")
        beta.succeed(f"mkdir -p /etc/rancher/{DISTRO}/config.yaml.d && cat > /etc/rancher/{DISTRO}/config.yaml.d/99-probe.yaml <<'EOF'\nkubelet-arg:\n  - \"address={fabric['beta']['ipv4']}\"\nEOF")
        beta.execute(f"timeout 600 systemctl restart {AGENT_UNIT}.service")
        got = wait_ready(limit=600)
        finding("P7 kubelet address = fabric IPv4 on beta: cluster healthy after (s)", got)
        observe("P7 beta listeners with the kubelet address set", beta, "ss -tlnpH | grep -E ':(10250|10248|10249|10256) '")
        observe("P7 logs/exec to a pod on beta", alpha, f"{KUBECTL} logs client --tail=1; {KUBECTL} exec client -- true && echo exec-ok")
        print("PROBE_BINDS_OK")

    print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName)}_OK")
  '';
}
