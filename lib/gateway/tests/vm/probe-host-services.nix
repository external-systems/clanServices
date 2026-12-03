# The probe-host-services family (round 6, run S; throwaway probes;
# specs/host-services.md and specs/evidence/2026-12-02/run-s.md on branch
# probes-2026-11-30). It prints FINDING lines; it asserts nothing but its
# own setup.
#
#   alpha    server (clusterInit), fabric spine
#   beta     agent, fabric leaf
#   gamma    agent, fabric leaf
#   mon      fabric leaf, `access = "member"` with the probe option
#            `podRoutes`: the monitoring host, no kube node
#   outside  on the nodes' underlay LAN, no key: the outside sender
#
# Parts (one suite each; the test script is probe-hs/common.py plus the
# part's file):
#   net         the design end to end: a member-level scraper, both
#               families, the policies as files (probe-hs/net.py)
#   coexist     Docker at boot on kube nodes, host sockets, admission
#               (probe-hs/coexist.py)
#   monitoring  Prometheus, Alertmanager, Grafana and node exporters as
#               host services, push and direct scrape, Cilium's own
#               metrics (probe-hs/monitoring.py)
#   podman      Podman at boot on kube nodes, beside Docker on one of
#               them: rootful, rootless, oci-containers (probe-hs/podman.py)
{
  inputs,
  lib,
  distro ? "k3s",
  part,
}: let
  k3s = distro == "k3s";
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  partName = {
    net = "probe-host-services";
    coexist = "probe-coexist";
    monitoring = "probe-monitoring";
    podman = "probe-podman";
  };
  suiteName = partName.${part} + lib.optionalString (!k3s) "-rke2";
  marker = lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName) + "_OK";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    gamma = "192.168.1.3";
    mon = "192.168.1.9";
    outside = "192.168.1.66";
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
    gamma = {
      ipv4 = "192.168.77.3";
      ipv6 = "fd00:77::3";
    };
    mon = {
      ipv4 = "192.168.77.9";
      ipv6 = "fd00:77::9";
    };
  };
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  # a host service that answers and logs who called: name, the peer address
  server = builtins.toFile "who.py" ''
    import http.server
    import socket
    import sys

    name, bind, port = sys.argv[1], sys.argv[2], int(sys.argv[3])


    class S(http.server.ThreadingHTTPServer):
        address_family = socket.AF_INET6 if ":" in bind else socket.AF_INET


    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            peer = self.client_address[0].replace("::ffff:", "")
            body = (name + " " + peer + "\n").encode()
            print(name, peer, flush=True)
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)


    S((bind, port), H).serve_forever()
  '';
  fixture = address: extra:
    import ../../../../tests/ifstate-vm.nix ({
        inherit ifstateOverlay;
        addresses = ["${address}/24"];
      }
      // extra);
  clusterSettings =
    {
      network.fabric = {
        service = "routed-fabric";
        instance = "mesh";
      };
      cilium.id = 1;
    }
    // lib.optionalAttrs (part == "monitoring") {
      # the agent in the cluster reads the kubelets
      firewall.kubeletFromPods = true;
    };
  busybox = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
  promAgent = pkgs:
    pkgs.dockerTools.buildLayeredImage {
      name = "prom-agent";
      tag = "probe";
      contents = [
        pkgs.prometheus
        pkgs.busybox
      ];
    };
  prelude = ''
    DISTRO = "${distro}"
    KUBECONFIG = "${kubeconfig}"
    SERVER_UNIT = "${serverUnit}"
    AGENT_UNIT = "${agentUnit}"
    fabric = ${builtins.toJSON fabricAddress}
    underlay = ${builtins.toJSON nodeAddress}
  '';
in {
  name = suiteName;

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules = {
      routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {inherit ifstateOverlay;};
      ${distro} = lib.modules.importApply (../../../../services + "/${distro}/default.nix") {inherit inputs;};
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
      node_transport = ../../../node-transport-interface.nix;
      kube_cluster = ../../../kube-cluster/kube-cluster-interface.nix;
    };
    inventory = {
      meta.domain = "test.clan";
      machines = lib.mapAttrs (_: _: {}) nodeAddress;
      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) (removeAttrs nodeAddress ["outside"]);
        };
        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings.site = "lab";
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines.alpha.settings = fabricAddress.alpha // {inherit endpointSources;};
            leaf.machines = {
              beta.settings = fabricAddress.beta // {inherit endpointSources;};
              gamma.settings = fabricAddress.gamma // {inherit endpointSources;};
              mon.settings =
                fabricAddress.mon
                // {
                  inherit endpointSources;
                  # the scrape allowance's route half: pod routes, no admin
                  podRoutes = true;
                };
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
            machines = {
              beta = {};
              gamma = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    tools = pkgs: [
      pkgs.curl
      pkgs.jq
      pkgs.python3
      pkgs.netcat-openbsd
      pkgs.tcpdump
    ];
    clusterNode = name: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name} {})];
      services =
        {
          ${distro}.images = [(busybox pkgs)] ++ lib.optional (part == "monitoring") (promAgent pkgs);
        }
        // lib.optionalAttrs (part == "monitoring") {
          prometheus.exporters.node = {
            enable = true;
            port = 9100;
          };
        };
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf (busybox pkgs))} - - - - ${busybox pkgs}"
      ];
      # rootless Podman: a plain user with a lingering session
      users.users = lib.mkIf (part == "podman" && name == "beta") {
        alice = {
          isNormalUser = true;
          linger = true;
        };
      };
      environment = {
        etc."who.py".source = server;
        etc."busybox.tar".source = busybox pkgs;
        systemPackages = tools pkgs ++ [pkgs.kubectl];
      };
      virtualisation = {
        # coexist: Docker starts at boot on the spine and on one leaf
        docker.enable = (part == "coexist" && lib.elem name ["alpha" "beta"]) || (part == "podman" && name == "beta");
        # podman: alone on the spine, beside Docker on one leaf
        podman.enable = part == "podman" && lib.elem name ["alpha" "beta"];
        # the declared way on NixOS: a container as a systemd unit
        oci-containers.containers = lib.mkIf (part == "podman" && name == "beta") {
          web-oci = {
            image = "busybox:1.36.1";
            imageFile = busybox pkgs;
            extraOptions = ["--network=host"];
            cmd = ["sh" "-c" "mkdir -p /w && echo beta-oci > /w/index.html && exec httpd -f -p 8090 -h /w"];
          };
        };
        # alpha: published ports bind loopback unless a run names an address
        docker.daemon.settings = lib.mkIf (part == "coexist" && name == "alpha") {ip = "127.0.0.1";};
        cores = 2;
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 10240;
      };
    };
  in {
    alpha = clusterNode "alpha";
    beta = clusterNode "beta";
    gamma = clusterNode "gamma";
    mon = {pkgs, ...}: {
      imports = [(fixture nodeAddress.mon {})];
      environment.etc."who.py".source = server;
      environment.systemPackages = tools pkgs;
      systemd.tmpfiles.rules = ["d /run/prom-targets 0755 root root -"];
      services = lib.mkIf (part == "monitoring") {
        prometheus = {
          enable = true;
          listenAddress = "0.0.0.0";
          port = 9090;
          extraFlags = ["--web.enable-remote-write-receiver"];
          globalConfig = {
            scrape_interval = "5s";
            evaluation_interval = "5s";
          };
          scrapeConfigs = [
            {
              job_name = "prometheus";
              static_configs = [{targets = ["127.0.0.1:9090"];}];
            }
            {
              # direction A: node targets from the inventory
              job_name = "node";
              static_configs = [{targets = map (n: "${fabricAddress.${n}.ipv4}:9100") ["alpha" "beta" "gamma" "mon"];}];
            }
            {
              # Cilium's own metrics: agent, operator, Envoy (host network)
              job_name = "cilium";
              static_configs = [{targets = lib.concatMap (n: map (p: "${fabricAddress.${n}.ipv4}:${toString p}") [9962 9963 9964]) ["alpha" "beta" "gamma"];}];
            }
            {
              # step 2: pods pulled directly (targets written by the probe)
              job_name = "pods-direct";
              file_sd_configs = [{files = ["/run/prom-targets/*.json"];}];
            }
          ];
          alertmanagers = [{static_configs = [{targets = ["127.0.0.1:9093"];}];}];
          rules = [
            (builtins.toJSON {
              groups = [
                {
                  name = "probe";
                  rules = [
                    {
                      alert = "ProbeAlways";
                      expr = "vector(1)";
                    }
                  ];
                }
              ];
            })
          ];
          alertmanager = {
            enable = true;
            listenAddress = "0.0.0.0";
            configuration = {
              route.receiver = "none";
              receivers = [{name = "none";}];
            };
          };
          exporters.node = {
            enable = true;
            port = 9100;
          };
        };
        grafana = {
          enable = true;
          settings = {
            server.http_addr = "0.0.0.0";
            security.secret_key = "probe-only-not-a-secret";
            analytics.reporting_enabled = false;
          };
          provision = {
            enable = true;
            datasources.settings.datasources = [
              {
                name = "Prometheus";
                type = "prometheus";
                uid = "prom";
                url = "http://127.0.0.1:9090";
                isDefault = true;
              }
            ];
          };
        };
      };
      virtualisation = {
        cores = 2;
        memorySize =
          if part == "monitoring"
          then 2560
          else 1024;
      };
    };
    outside = {pkgs, ...}: {
      imports = [(fixture nodeAddress.outside {withBase = true;})];
      networking.firewall.enable = false;
      environment.systemPackages = tools pkgs;
      virtualisation = {
        cores = 1;
        memorySize = 768;
      };
    };
  };

  testScript =
    ''
      ${import ../../../../tests/suite-lib.nix}
    ''
    + prelude
    + builtins.readFile ./probe-hs/common.py
    + builtins.readFile (./probe-hs + "/${part}.py")
    + ''

      print("${marker}")
    '';
}
