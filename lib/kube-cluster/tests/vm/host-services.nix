# <distro>-host-services: host services and a cluster on the service
# code (specs/host-services.md; DP-K20, DP-K24, DP-K25). Hermetic: one
# test VLAN, images preloaded.
#
#   alpha   server, spine. A host service of its own: `node-app` (9191)
#   beta    agent, leaf
#   mon     a fabric member, no node (`access = "member"`). It scrapes
#           the nodes' host port 9100 (never a pod), and offers
#           `remote-write` (9090) to the cluster's pods
#   other   a fabric member with no export: the control
#
# The app services are one small clan service of the suite, `app`, which
# exports `host_service`. It writes no policy and no firewall row: the
# kube services and the fabric render everything.
{
  lib,
  inputs,
  distro,
}: let
  k3s = distro == "k3s";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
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
  # the suite's app service: it only exports
  appModule = {
    _class = "clan.service";
    manifest = {
      name = "app";
      description = "A test service that exports host_service";
      readme = "A test service of the host-services suite: it exports `host_service` and renders nothing.";
      categories = ["Utility"];
      exports.out = ["host_service"];
    };
    roles.default = {
      description = "A machine with a host service";
      interface = {lib, ...}: {
        options.hostService = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = {};
          description = "The machine's host_service export.";
        };
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports {host_service = settings.hostService;};
        nixosModule = {};
      };
    };
  };
  busyboxImage = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
  # answers every request with the address it came from
  whoami = pkgs:
    pkgs.writers.writePython3Bin "whoami" {flakeIgnore = ["E501"];} ''
      import socket
      import sys
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


      class Handler(BaseHTTPRequestHandler):
          def do_GET(self):
              # an IPv4 client of the dual-stack socket: without the mapping prefix
              body = self.client_address[0].removeprefix("::ffff:").encode()
              self.send_response(200)
              self.send_header("Content-Length", str(len(body)))
              self.end_headers()
              self.wfile.write(body)

          def log_message(self, *args):
              pass


      class Server(ThreadingHTTPServer):
          address_family = socket.AF_INET6

          def server_bind(self):
              self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
              super().server_bind()


      Server(("::", int(sys.argv[1])), Handler).serve_forever()
    '';
  listener = pkgs: port: {
    description = "A host service on ${toString port}";
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      ExecStart = "${lib.getExe (whoami pkgs)} ${toString port}";
      Restart = "always";
    };
  };
  pod = name: namespace: labels: {
    apiVersion = "v1";
    kind = "Pod";
    metadata = {inherit name namespace labels;};
    spec = {
      nodeName = "beta";
      terminationGracePeriodSeconds = 1;
      containers = [
        {
          name = "main";
          image = "busybox:1.36.1";
          command = ["sh" "-c" "mkdir -p /www && echo ok > /www/index.html && httpd -p 8080 -h /www && httpd -p 8081 -h /www && sleep infinity"];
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
          name = "allowed";
          labels = {
            "clan.lol/to-remote-write" = "allow";
            "clan.lol/to-node-app" = "allow";
          };
        };
      }
      (pod "pusher" "allowed" {})
      (pod "stranger" "default" {})
      # a scrape label opens nothing; the outside label is the control
      (pod "target" "default" {"clan.lol/scrape" = "true";})
      (pod "opened" "default" {"clan.lol/outside" = "allow";})
      (pod "plain" "default" {})
    ];
  };
in {
  name = "${distro}-host-services";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules = {
      routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
        ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
      };
      app = appModule;
    };
    exportInterfaces = {
      routed_fabric = ../../../../services/routed-fabric/routed-fabric-interface.nix;
      node_transport = ../../../node-transport-interface.nix;
      host_service = ../../../host-service-interface.nix;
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

        apps = {
          module.name = "app";
          module.input = "self";
          roles.default.machines = {
            mon.settings.hostService = {
              scrape = {
                clusters = [distro];
                hostPorts = [9100];
              };
              endpoints.remote-write = {
                port = 9090;
                fromClusters = [distro];
              };
            };
            alpha.settings.hostService.endpoints.node-app = {
              port = 9191;
              fromClusters = [distro];
            };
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
      services.${distro}.images = [(busyboxImage pkgs)];
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf (busyboxImage pkgs))} - - - - ${busyboxImage pkgs}"
      ];
      virtualisation = {
        cores = 2;
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 8192;
      };
      environment.systemPackages = [pkgs.kubectl pkgs.curl pkgs.tcpdump pkgs.jq];
      # what a scraper reads on a node, and a port it must not reach
      systemd.services.node-exporter-stub = listener pkgs 9100;
      systemd.services.other-port = listener pkgs 9101;
    };
    member = name: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name})];
      environment.systemPackages = [pkgs.curl pkgs.tcpdump pkgs.iputils];
      virtualisation = {
        cores = 1;
        memorySize = 1536;
      };
    };
  in {
    alpha = {pkgs, ...}: {
      imports = [(clusterNode "alpha")];
      environment.etc."host-services/workload.json".text = workload;
      systemd.services.node-app = listener pkgs 9191;
    };
    beta = clusterNode "beta";
    mon = {pkgs, ...}: {
      imports = [(member "mon")];
      systemd.services.remote-write = listener pkgs 9090;
      # a port of the same machine nobody exported
      systemd.services.private-port = listener pkgs 9099;
    };
    other = member "other";
  };

  testScript = ''
    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    FABRIC = ${builtins.toJSON fabricAddress}

    def url(address, port, path="/"):
        return f"http://[{address}]:{port}{path}" if ":" in address else f"http://{address}:{port}{path}"

    def fetch(machine, address, port, prefix=""):
        """(worked, body) of one GET from a machine or, with `prefix`, a pod."""
        code, out = machine.execute(f"{prefix} curl -s -m 4 {url(address, port)}" if not prefix else f"{prefix} wget -q -T 4 -O - '{url(address, port)}'")
        return code == 0, out.strip()

    def in_pod(namespace, name):
        return f"{KUBECTL} -n {namespace} exec {name} --"

    def pod_ips(namespace, name):
        ips = alpha.succeed(f"{KUBECTL} -n {namespace} get pod {name} -o jsonpath='{{.status.podIPs[*].ip}}'").split()
        return [ip for ip in ips if ":" not in ip][0], [ip for ip in ips if ":" in ip][0]

    def both(check):
        """A check that must hold for IPv4 and IPv6: (all, details)."""
        results = [check(0), check(1)]
        return all(ok for ok, _ in results), "; ".join(detail for _, detail in results)

    with state_dump_on_failure([alpha, beta, mon, other]):
        with subtest("the cluster, the fabric and the workload come up"):
            start_all()
            alpha.wait_for_unit("${serverUnit}.service", timeout=900)
            alpha.wait_until_succeeds(f"test $({KUBECTL} get nodes --no-headers | grep -c ' Ready ') -eq 2", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} get ccnp clan-outside-to-pods clan-host-service-remote-write clan-host-service-node-app", timeout=600)
            print_versions(alpha, ["kernel", "${distro}", "cilium", "frr", "nftables"])
            alpha.succeed(f"{KUBECTL} apply -f /etc/host-services/workload.json")
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/target pod/opened pod/plain pod/stranger --timeout=60s && {KUBECTL} -n allowed wait --for=condition=Ready pod/pusher --timeout=60s", timeout=600)
            for machine in (mon, other):
                machine.wait_until_succeeds(f"ping -c 1 -W 2 {FABRIC['alpha']['ipv4']} && ping -c 1 -W 2 {FABRIC['beta']['ipv6']}", timeout=300)
            # a namespace label takes about 20 s to take effect
            alpha.succeed("sleep 30")
            observe("mon: its routes to the pods (DP-K20: for this member only)", mon, "ip route | grep -E '^10\\.' ; ip -6 route | grep -E '^fd10'")
            observe("other: no pod route", other, "ip route | grep -E '^10\\.' ; ip -6 route | grep -E '^fd10'")
            print("HOST_SERVICES_UP_OK")

        with subtest("DP-K20: the scraper reaches the declared host ports of nodes, and no pod"):
            target, plain, opened = pod_ips("default", "target"), pod_ips("default", "plain"), pod_ips("default", "opened")
            mon.wait_until_succeeds(f"curl -s -m 4 {url(opened[0], 8080)}", timeout=120)
            ok, detail = both(lambda i: (fetch(mon, opened[i], 8080)[0], f"{opened[i]}:8080 {fetch(mon, opened[i], 8080)}"))
            control("H01/H02/H03 the scraper reaches a pod labelled clan.lol/outside=allow: the path is open, the guard decides", ok, detail)
            ok, detail = both(lambda i: (not fetch(mon, target[i], 8080)[0] and not fetch(mon, target[i], 8081)[0], f"{target[i]}:8080 and :8081"))
            verdict("H01 the scraper reaches no port of a pod labelled clan.lol/scrape=true", ok, detail)
            ok, detail = both(lambda i: (not fetch(mon, plain[i], 8080)[0], f"{plain[i]}:8080 {fetch(mon, plain[i], 8080)}"))
            verdict("H02 the scraper reaches no pod without a label", ok, detail)
            ok, detail = both(lambda i: (mon.execute(f"ping -c 2 -W 2 {target[i]}")[0] != 0, f"ping {target[i]} rc={mon.execute(f'ping -c 1 -W 2 {target[i]}')[0]}"))
            verdict("H03 the scraper pings no pod", ok, detail)

            ok, detail = both(lambda i: (fetch(mon, FABRIC["beta"][("ipv4", "ipv6")[i]], 9100)[0] and fetch(mon, FABRIC["alpha"][("ipv4", "ipv6")[i]], 9100)[0], f"alpha and beta :9100 over {('ipv4', 'ipv6')[i]}"))
            control("H04/H05 the scraper reads the declared node port on every node", ok, detail)
            ok, detail = both(lambda i: (not fetch(mon, FABRIC["beta"][("ipv4", "ipv6")[i]], 9101)[0] and not fetch(mon, FABRIC["beta"][("ipv4", "ipv6")[i]], 10250)[0], f"beta :9101 and :10250 over {('ipv4', 'ipv6')[i]}"))
            verdict("H05 the scraper reaches no other port of a node", ok, detail)
            ok, detail = both(lambda i: (not fetch(other, FABRIC["beta"][("ipv4", "ipv6")[i]], 9100)[0] and not fetch(other, target[i], 8080)[0], f"other -> beta:9100 and {target[i]}:8080"))
            verdict("H04 a member without the allowance reaches no node port and no pod", ok, detail)
            print("HOST_SERVICES_SCRAPE_OK")

        with subtest("DP-K24, DP-K25: a pod reaches a host service only from a labelled namespace, with its own address"):
            pusher = pod_ips("allowed", "pusher")
            def reach(machine_name, port):
                """(what the labelled namespace got, what the unlabelled one got), both families."""
                alpha.wait_until_succeeds(f"{in_pod('allowed', 'pusher')} wget -q -T 4 -O - '{url(FABRIC[machine_name]['ipv4'], port)}'", timeout=120)
                seen = [fetch(alpha, FABRIC[machine_name][family], port, in_pod("allowed", "pusher")) for family in ("ipv4", "ipv6")]
                refused = [fetch(alpha, FABRIC[machine_name][family], port, in_pod("default", "stranger")) for family in ("ipv4", "ipv6")]
                return seen, refused

            seen, refused = reach("mon", 9090)
            control("H10/H13/H14 a pod of a labelled namespace reaches the host service on a member", all(ok for ok, _ in seen), f"{seen}")
            verdict("H10 a pod of a namespace without the label does not reach the host service on a member", not any(ok for ok, _ in refused), f"{refused}")
            fact("H11 the member sees the pod's own address, both families", [body for _, body in seen] == [pusher[0], pusher[1]], f"the service saw {[body for _, body in seen]}, the pod is {pusher}")
            seen, refused = reach("alpha", 9191)
            control("H12 a pod of a labelled namespace reaches the host service on a node", all(ok for ok, _ in seen), f"{seen}")
            verdict("H12 a pod of a namespace without the label does not reach the host service on a node", not any(ok for ok, _ in refused), f"{refused}")
            private = [fetch(alpha, FABRIC["mon"][family], 9099, in_pod("allowed", "pusher")) for family in ("ipv4", "ipv6")]
            verdict("H13 a port of the member that nobody exported stays closed, also for the labelled namespace", not any(ok for ok, _ in private), f"{private}")
            # a pod label alone does not pass: whoever may create a pod could set it
            alpha.succeed(f"{KUBECTL} label pod stranger clan.lol/to-remote-write=allow && sleep 25")
            labelled = [fetch(alpha, FABRIC["mon"][family], 9090, in_pod("default", "stranger")) for family in ("ipv4", "ipv6")]
            verdict("H14 a pod label alone does not open the host service", not any(ok for ok, _ in labelled), f"{labelled}")
            print("HOST_SERVICES_ENDPOINTS_OK")

        with subtest("DP-K24: no Service and no pod takes a port a host service owns on a node"):
            def create(manifest):
                code, out = alpha.execute(f"cat <<'EOF' | {KUBECTL} create --dry-run=server -f - 2>&1\n{manifest}\nEOF")
                return code == 0, out.strip()[-200:]

            def host_port_pod(port):
                return f"apiVersion: v1\nkind: Pod\nmetadata: {{name: taker, namespace: kube-system}}\nspec:\n  containers: [{{name: main, image: 'busybox:1.36.1', ports: [{{containerPort: 80, hostPort: {port}}}]}}]"

            lb_port = "apiVersion: v1\nkind: Service\nmetadata: {name: taker, namespace: default}\nspec:\n  type: LoadBalancer\n  externalTrafficPolicy: Local\n  selector: {app: none}\n  ports: [{port: 9191, targetPort: 80}]"
            ok, said = create(lb_port)
            verdict("H20 a LoadBalancer Service on a host service's port is refused", not ok and "host service" in said, said)
            ok, said = create(host_port_pod(9191))
            verdict("H21 a pod hostPort on a host service's port is refused, in kube-system too", not ok and "host service" in said, said)
            ok_service, said_service = create(lb_port.replace("9191", "9192"))
            ok_pod, said_pod = create(host_port_pod(9192))
            control("H20/H21 the same objects on another port are admitted", ok_service and ok_pod, f"{said_service}; {said_pod}")
            print("HOST_SERVICES_ADMISSION_OK")

        hostile_finish()
    print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] "${distro}-host-services")}_OK")
  '';
}
