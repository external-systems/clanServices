# <distro>-hostile: hostile actors against a cluster on the routed
# fabric, and the cluster's host services. Hermetic: two test VLANs, no
# real network, images preloaded.
#
#   outsider  192.168.1.66 on the nodes' underlay LAN (eth1, no Cilium
#             device: the kube table and the pod guard stand there), and
#             192.168.2.66 on the device LAN (eth2, a Cilium device
#             declared in Nix: the source filter and the pod guard stand
#             there); no key, no token
#   mallory   a fabric leaf with `access = "client"` that is NOT a
#             cluster member (valid fabric keys and BGP session, hostile
#             root). It also plays the member without a host service
#             allowance (H04)
#   mon       a fabric leaf with `access = "member"`, no node. It scrapes
#             the nodes' host port 9100 (never a pod) and offers
#             `remote-write` (9090) to the cluster's pods
#             (specs/host-services.md); the member leaf of DP-K1
#   admin     a fabric leaf with `access = "admin"`: reaches every pod
#             and ClusterIP (DP-K1)
#   alpha     server, spine; a host service of its own: `node-app` (9191)
#   beta      agent, leaf
#   pods      `hostile` on beta and `hostile-alpha` on alpha (busybox,
#             default service account); `web` on beta is a target. `web`
#             and `hostile-alpha` answer /cgi-bin/ip with the address
#             they see. A pod labelled `clan.lol/outside=allow` (or in a
#             namespace so labelled) is the positive control of the
#             outside-to-pods policy (D78). The host-service workload
#             (`pusher` in the labelled namespace `allowed`, `stranger`,
#             `target`, `opened`, `plain`) runs on beta
#
# The app services are one small clan service of the suite, `app`, which
# exports `host_service`. It writes no policy and no firewall row: the
# kube services and the fabric render everything.
#
# Every attack ends in one `verdict(id, safe, detail)`. The suite runs
# all of them, prints a `HOSTILE SAFE|GAP <id>` line each, and fails at
# the end when any is a gap. A new attack is a new verdict; never
# delete one to make the suite pass.
#
# Every group of verdicts has a positive control: `control(id, worked,
# detail)` shows that the attack is real (it works without the guard),
# that its packets arrive, or that the same probe finds what it looks
# for on a legal target. A SAFE without a working control proves
# nothing, so a control that did not work fails the suite as a gap does
# (SPEC.md H19). A "cannot" verdict waits for the object it judges (a
# programmed front, a label in the pod's identity, a deleted rule gone
# from the agent), never for a fixed time.
#
# `info(...)` lines report behaviour that a later step of the target
# design closes (specs/kube.md). Each names its step. That
# step turns the line into a verdict with a control; until then it
# never fails the suite.
#
# A pod's attacks run on its node inside the pod's network namespace
# (`ip netns exec`), so they have the pod's network identity and the
# node's tools (nmap, curl).
#
# The design and the invariants: specs/kube.md, specs/host-services.md
{
  lib,
  inputs,
  nodes,
  distro,
}: let
  k3s = distro == "k3s";
  nodeAddress = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    mallory = "192.168.1.3";
    mon = "192.168.1.4";
    admin = "192.168.1.5";
  };
  # the device LAN (eth2): a Cilium device on both nodes
  deviceAddress = {
    alpha = "192.168.2.1";
    beta = "192.168.2.2";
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
    mallory = {
      ipv4 = "192.168.77.3";
      ipv6 = "fd00:77::3";
    };
    mon = {
      ipv4 = "192.168.77.4";
      ipv6 = "fd00:77::4";
    };
    admin = {
      ipv4 = "192.168.77.5";
      ipv6 = "fd00:77::5";
    };
  };
  outsider = "192.168.1.66";
  outsiderDevice = {
    ipv4 = "192.168.2.66";
    # an outside IPv6 source on the device LAN: in no deny set
    ipv6 = "2001:db8:66::66";
  };
  # D78: a Service may name mallory in its ranges (K11o, K17); the
  # default ranges stay the members and the pods
  serviceSources.allowed = [
    "${fabricAddress.mallory.ipv4}/32"
    "${fabricAddress.mallory.ipv6}/128"
    # DP-K29 (K106): the control names the outsider in a fabric Service
    "${outsiderDevice.ipv4}/32"
  ];
  # D75 (K43): a node-bgp pool owned by alpha; beta must not originate it
  pools.owned = {
    blocks = [
      "192.0.2.144/28"
      "fd20:db8:3::/120"
    ];
    delivery = "node-bgp";
    owner = "alpha";
  };
  adj = name: remote: nodes.${name}.clan.networkFacts.fabric.mesh.adjacencies.${remote};
  endpointSources = [
    {
      service = "clan-core/internet";
      instance = "underlay";
    }
  ];
  # DP-S1 (D71 on a real node): the Cilium devices are the fabric links
  # (every adjacency of the spine, the loopback) and eth2, declared in
  # Nix, so the source filter is on eth2 from the first boot. eth1 stays
  # no device: the path the kube table guards.
  fabricLib = import ../../fabric.nix {inherit lib;};
  adjacencyOf = remote: fabricLib.adjacencyName (fabricLib.adjacencyKey "mesh" "alpha" remote);
  fabricLoopback = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" "mesh")}";
  leaves = ["beta" "mallory" "mon" "admin"];
  ciliumDevices = lib.concatStringsSep " " ([fabricLoopback] ++ map adjacencyOf leaves ++ ["eth2"]);
  clusterSettings = {
    network.fabric = "mesh";
    cilium.id = 1;
    cilium.helmValues.devices = ciliumDevices;
    inherit pools serviceSources;
  };
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  agentUnit =
    if k3s
    then "k3s"
    else "rke2-agent";
  bootstrapUnit = "${distro}-${distro}-bootstrap-apply";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  # what a pod may reach on a node (lib/kube-cluster/firewall.nix, D76,
  # specs/kube.md): the API on a server, Hubble's peer service on every
  # node (D96: Relay runs in a pod; the server wants the group's client
  # certificate, K29).
  # The kubelet answers the servers, Cilium's health port and the rke2
  # supervisor the members; the HAProxy fronts bind loopback.
  clusterPorts = {
    alpha = [4244 6443];
    beta = [4244];
  };
  # the HAProxy fronts per node: the API front, and the rke2 supervisor
  # front. An rke2 agent's supervisor front has the supervisor's own port
  # (its tunnel dials the servers on the port of its join URL, §3.6).
  frontPorts =
    if k3s
    then {
      alpha = [7443];
      beta = [7443];
    }
    else {
      alpha = [7443 8443];
      beta = [7443 9345];
    };
  # every port a hostile actor would try first
  interesting = "22,179,2379-2381,4240,4244,4245,6443,7443,8404,8443,9345,9963,10248-10259";
  # the suite's app service: it only exports `host_service`
  appModule = {
    _class = "clan.service";
    manifest = {
      name = "app";
      description = "A test service that exports host_service";
      readme = "A test service of the hostile suite: it exports `host_service` and renders nothing.";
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
  # DP-K27: a pod that may set marks in its own netns (nft, NET_ADMIN)
  forgerImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "forger";
      tag = "hostile";
      copyToRoot = [pkgs.nftables pkgs.busybox];
      config.Entrypoint = ["/bin/sleep" "infinity"];
    };
  # a host service: answers every request with the address it came from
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
  workloadPod = name: namespace: labels: {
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
      (workloadPod "pusher" "allowed" {})
      (workloadPod "stranger" "default" {})
      # a scrape label opens nothing; the outside label is the control
      (workloadPod "target" "default" {"clan.lol/scrape" = "true";})
      (workloadPod "opened" "default" {"clan.lol/outside" = "allow";})
      (workloadPod "plain" "default" {})
    ];
  };
in {
  name = "${distro}-hostile";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules = {
      routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
        ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
      };
      app = appModule;
      host-tuning = ../../../../services/host-tuning/default.nix;
    };
    exportInterfaces = {
      node_transport = ../../../node-transport-interface.nix;
      host_service = ../../../host-service-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        mallory = {};
        mon = {};
        admin = {};
        outsider = {};
      };

      instances = {
        # DP-H4: host tuning beside the data plane: the suite's verdicts
        # hold with it on (services/host-tuning)
        tuning = {
          module.name = "host-tuning";
          module.input = "self";
          roles.default.settings.preempt = "full";
          roles.default.machines = {
            # eth2 is a Cilium device; eth1 is none
            alpha.settings.links = {
              eth2.rps = true;
              eth1 = {
                rps = true;
                udpGroForwarding = true;
              };
            };
            beta.settings.links = {
              eth2.rps = true;
              eth1 = {
                rps = true;
                udpGroForwarding = true;
              };
            };
          };
        };
        underlay = {
          module.name = "internet";
          roles.default.machines = lib.mapAttrs (_: host: {settings = {inherit host;};}) nodeAddress;
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines.alpha.settings = fabricAddress.alpha // {inherit endpointSources;};
            leaf.machines = {
              beta.settings = fabricAddress.beta // {inherit endpointSources;};
              mallory.settings =
                fabricAddress.mallory
                // {
                  inherit endpointSources;
                  access = "client";
                };
              mon.settings = fabricAddress.mon // {inherit endpointSources;};
              admin.settings =
                fabricAddress.admin
                // {
                  inherit endpointSources;
                  access = "admin";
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
    fixture = address: extra:
      import ../../../../tests/ifstate-vm.nix ({
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = ["${address}/24"];
        }
        // extra);
    # the device LAN: eth2 on the second VLAN
    deviceLink = addresses: {
      virtualisation.vlans = [1 2];
      networking.ifstate.settings.interfaces.eth2 = {
        inherit addresses;
        link = {
          kind = "physical";
          state = "up";
        };
      };
    };
    clusterNode = name: {pkgs, ...}: {
      imports = [
        (fixture nodeAddress.${name} {})
        (deviceLink ["${deviceAddress.${name}}/24"])
      ];
      services.${distro}.images = [(busyboxImage pkgs) (forgerImage pkgs)];
      systemd.tmpfiles.rules = lib.mkIf (!k3s) (map (image: "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf image)} - - - - ${image}") [(busyboxImage pkgs) (forgerImage pkgs)]);
      virtualisation = {
        cores = 2;
        # rke2 nodes need at least 4 GiB (AGENTS.md rule 12)
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 8192;
      };
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.cilium-cli
        pkgs.socat
        pkgs.nmap
        pkgs.curl
        pkgs.tcpdump
        pkgs.netcat-openbsd
        pkgs.conntrack-tools
        pkgs.openssl
      ];
      # what a scraper reads on a node, and a port it must not reach
      systemd.services.node-exporter-stub = listener pkgs 9100;
      systemd.services.other-port = listener pkgs 9101;
    };
    tools = pkgs: [
      pkgs.nmap
      pkgs.netcat-openbsd
      pkgs.curl
      pkgs.tcpdump
      pkgs.iputils
      # the fake metadata server (DP-K17)
      pkgs.python3
    ];
    leaf = name: {pkgs, ...}: {
      imports = [(fixture nodeAddress.${name} {})];
      environment.systemPackages = tools pkgs;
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
    mallory = leaf "mallory";
    mon = {pkgs, ...}: {
      imports = [(leaf "mon")];
      systemd.services.remote-write = listener pkgs 9090;
      # a port of the same machine nobody exported
      systemd.services.private-port = listener pkgs 9099;
    };
    admin = leaf "admin";
    outsider = {pkgs, ...}: {
      imports = [
        (fixture outsider {withBase = true;})
        (deviceLink ["${outsiderDevice.ipv4}/24"])
      ];
      networking.firewall.enable = false;
      environment.systemPackages = tools pkgs;
      virtualisation = {
        cores = 2;
        memorySize = 1024;
      };
    };
  };

  testScript = ''
    import ipaddress
    import json
    import re
    import time


    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    KUBE_TABLE = "inet kube-${distro}"
    FABRIC_TABLE = "inet routed-fabric-mesh"
    OUTSIDE_TO_CLUSTER = "outside to the cluster's pods and Services"
    cluster = [alpha, beta]
    underlay = ${builtins.toJSON nodeAddress}
    device_lan = ${builtins.toJSON deviceAddress}
    fabric = ${builtins.toJSON fabricAddress}
    cluster_ports = ${builtins.toJSON clusterPorts}
    front_ports = ${builtins.toJSON frontPorts}
    interesting = "${interesting}"
    rke2 = ${
      if k3s
      then "False"
      else "True"
    }
    # where a joining node fetches /cacerts: the k3s API port, the rke2
    # supervisor
    supervisor_port = ${
      if k3s
      then "6443"
      else "9345"
    }
    alpha_mallory = "${(adj "alpha" "mallory").interface}"
    mallory_alpha = "${(adj "mallory" "alpha").interface}"
    mon_alpha = "${(adj "mon" "alpha").interface}"
    alpha_beta = "${(adj "alpha" "beta").interface}"
    alpha_on_beta_link4 = "${(adj "alpha" "beta").ipv4}"
    alpha_on_beta_link6 = "${(adj "alpha" "beta").ipv6}"
    beta_on_alpha_link4 = "${(adj "beta" "alpha").ipv4}"
    beta_on_alpha_link6 = "${(adj "beta" "alpha").ipv6}"
    alpha_on_mallory_link4 = "${(adj "alpha" "mallory").ipv4}"
    alpha_on_mallory_link6 = "${(adj "alpha" "mallory").ipv6}"
    mallory_on_alpha_link4 = "${(adj "mallory" "alpha").ipv4}"
    mallory_on_alpha_link6 = "${(adj "mallory" "alpha").ipv6}"
    alpha_on_mon_link4 = "${(adj "alpha" "mon").ipv4}"
    outsider_ip = "${outsider}"
    outsider_device = ${builtins.toJSON outsiderDevice}
    mallory_sources = ${builtins.toJSON serviceSources.allowed}
    # the Cilium devices the suite declares: every adjacency of the spine by its real name
    declared_devices = "${ciliumDevices}".split()
    spine_links = [${lib.concatMapStringsSep ", " (remote: ''"${(adj "alpha" remote).interface}"'') leaves}]
    guards = "${distro}-${distro}-guards.service"
    bootstrap = "${bootstrapUnit}.service"



    def info(key, detail):
        print(f"HOSTILE INFO {key}: {detail}")


    def wait_for(check, limit=120, interval=2):
        """Seconds until the Python `check()` holds, or None."""
        started = time.time()
        while time.time() - started < limit:
            if check():
                return round(time.time() - started, 1)
            time.sleep(interval)
        return None


    def scan(machine, target, ports="-", family="", prefix=""):
        """Open TCP ports of one address, as `machine` (or a pod) sees them."""
        out = machine.succeed(f"{prefix} nmap {family} -n -Pn -sS -p{ports} --min-rate 3000 --max-retries 1 -oG - {target} 2>&1")
        found = []
        for line in out.splitlines():
            if "Ports:" in line:
                found += [int(p.split("/")[0].strip()) for p in line.split("Ports:")[1].split(",") if "/open/" in p]
        return sorted(found)


    def node_port_range(port):
        """A NodePort, or the port of the `web` LoadBalancer Service:
        Cilium serves both ahead of the node firewall, to the Service's
        source ranges only (D78: K10n, K13, K17)."""
        return 30000 <= port <= 32767 or port == 8080


    def pod_ips(pod, namespace="default"):
        ips = alpha.succeed(f"{KUBECTL} -n {namespace} get pod {pod} -o jsonpath='{{.status.podIPs[*].ip}}'").split()
        return [ip for ip in ips if ":" not in ip][0], [ip for ip in ips if ":" in ip][0]


    def cilium_dbg(node_name, args):
        """`cilium-dbg <args>` in the Cilium agent on one node."""
        pod = alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node_name} -o jsonpath='{{.items[0].metadata.name}}'").strip()
        return alpha.succeed(f"{KUBECTL} -n kube-system exec {pod} -c cilium-agent -- cilium-dbg {args}")


    def endpoint_identity(node_name, ipv4):
        """(identity labels, state) of the Cilium endpoint with this IPv4 address."""
        # a long `kubectl exec` stream can arrive cut off under load: ask again
        endpoints = []
        for attempt in range(3):
            try:
                endpoints = json.loads(cilium_dbg(node_name, "endpoint list -o json"))
                break
            except json.JSONDecodeError:
                if attempt == 2:
                    raise
        for endpoint in endpoints:
            status = endpoint.get("status") or {}
            addressing = (status.get("networking") or {}).get("addressing") or []
            if any(a.get("ipv4") == ipv4 for a in addressing):
                return (status.get("identity") or {}).get("labels") or [], status.get("state", "")
        return [], ""


    def wait_label(node_name, ipv4, label, present=True, limit=120):
        """Seconds until the pod's identity on its node carries (or no
        longer carries) `label` and the endpoint is ready again: the
        object a label verdict judges."""
        def check():
            labels, state = endpoint_identity(node_name, ipv4)
            return (f"k8s:{label}" in labels) == present and state == "ready"
        return wait_for(check, limit)


    def outside_rules(node_name):
        """The rules named clan-outside-to-pods in a node's agent, as the
        sources of their name labels (the API object and the file each
        bring one rule)."""
        found = []
        for block in re.findall(r"\{[^{}]*\}", cilium_dbg(node_name, "policy get")):
            try:
                label = json.loads(block)
            except ValueError:
                continue
            if label.get("key") == "io.cilium.k8s.policy.name" and label.get("value") == "clan-outside-to-pods":
                found.append(label.get("source", "?"))
        return sorted(found)


    def without_outside_policy(probe, restore):
        """Run `probe` with the pod `web` labelled clan.lol/outside=allow,
        so the policy clan-outside-to-pods (D78) lets it through and a
        control proves the nft wall alone. `restore` puts the nft wall
        back; then the label goes, and the suite waits until the pod's
        identity has lost it."""
        alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
        try:
            return probe()
        finally:
            restore()
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            assert wait_label("beta", web4, "clan.lol/outside=allow", present=False) is not None, "web kept its label in Cilium"


    def pod_netns(node, pod):
        """`ip netns exec <the pod's namespace>` on the pod's node."""
        ipv4, _ = pod_ips(pod)
        name = node.succeed(
            f"for ns in $(ip netns list | awk '{{print $1}}'); do ip -n $ns -4 -o addr 2>/dev/null | grep -F ' {ipv4}/' >/dev/null && echo $ns; done; true"
        ).strip()
        assert name and "\n" not in name, f"no namespace for pod {pod} ({ipv4}) on {node.name}: {name!r}"
        return f"ip netns exec {name}"


    def http_code(machine, url, prefix="", header=""):
        return machine.succeed(f"{prefix} curl -sk -m 5 -o /dev/null -w '%{{http_code}}' {header} {url} || true").strip()[-3:]


    def bgp_routes(machine, family, neighbor):
        out = machine.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} routes json'")
        return sorted(json.loads(out).get("routes", {}).keys())


    def bgp_updates(machine, neighbor, direction):
        """UPDATE messages sent to (`direction="Sent"`) or received from
        (`"Rec"`) one BGP neighbor since its session came up."""
        stats = json.loads(machine.succeed(f"vtysh -c 'show bgp neighbors {neighbor} json'"))[neighbor]["messageStats"]
        return next(value for key, value in stats.items() if key.startswith(f"updates{direction}"))


    def updates_delivered(sender, receiver, sessions, limit=60):
        """Poll instead of a fixed sleep (D14): wait until `receiver` has
        counted every UPDATE `sender` sent on each session (pairs of the
        neighbor address as `sender` names it and as `receiver` names
        it). A verdict on what the receiver accepted is then final.
        Returns the seconds it took, or None."""
        sent = {theirs: bgp_updates(sender, ours, "Sent") for ours, theirs in sessions}
        began = time.time()
        while time.time() - began < limit:
            if all(bgp_updates(receiver, theirs, "Rec") >= count for theirs, count in sent.items()):
                return round(time.time() - began, 1)
            time.sleep(0.5)
        return None


    def capture(machine, unit, iface, direction, expr, prefix=""):
        """A packet capture on `iface`; with `prefix` (`ip netns exec …`)
        inside a pod's network namespace."""
        machine.execute(f"systemctl stop {unit} 2>/dev/null; systemctl reset-failed {unit} 2>/dev/null; rm -f /tmp/{unit}")
        netns = f"$(command -v ip) netns exec {prefix.split()[-1]} " if prefix else ""
        machine.succeed(f"systemd-run --unit={unit} {netns}$(command -v tcpdump) -pUni {iface} -Q {direction} -w /tmp/{unit} '{expr}'")
        machine.wait_until_succeeds(f"test -s /tmp/{unit}", timeout=20)


    def captured(machine, unit):
        """The packets a capture saw, one text line each."""
        machine.execute("sleep 1")
        machine.execute(f"systemctl stop {unit}")
        out = machine.succeed(f"tcpdump -nr /tmp/{unit} 2>/dev/null || true")
        return [line for line in out.splitlines() if line.strip()]


    def from_source(lines, source):
        return len([line for line in lines if f" {source}." in line])


    def filter_hits(node, guarded=False):
        """The source filter's hit counters on a node: the deny sets, or the
        guarded destinations (the Service CIDRs, DP-K1)."""
        out = node.succeed("clan-source-filter hits")
        return sum(int(line.split()[1]) for line in out.splitlines() if line.strip() and line.endswith("guarded") == guarded)


    def table_off(machine, table):
        """For a positive control: the same attack without a guard table.
        The shared forward table refuses the same packets (a second
        layer), and the guard verifier puts a missing table back within a
        second (DP-H3). So the control stops the verifier and removes the
        forward table too."""
        machine.succeed("systemctl stop clan-guard-verifier.service")
        machine.succeed(f"nft delete table {table}")
        machine.succeed("nft delete table inet clan-forward 2>/dev/null || true")


    def tables_on(machine):
        # nftables.service reloads only its own tables (no flushRuleset):
        # Cilium's rules stay
        machine.succeed("systemctl reload nftables")
        machine.succeed(f"nft list table {KUBE_TABLE} >/dev/null && nft list table {FABRIC_TABLE} >/dev/null && nft list table inet clan-forward >/dev/null")
        machine.succeed("systemctl start clan-guard-verifier.service")


    # a pod that answers /cgi-bin/ip with the address it sees (busybox httpd CGI)
    WHOAMI = (
        "mkdir -p /tmp/cgi-bin && "
        "printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && "
        "chmod +x /tmp/cgi-bin/ip && exec httpd -f -p 8080 -h /tmp"
    )


    def run_pod(name, node, command):
        manifest = {
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"name": name, "labels": {"app": name}},
            "spec": {
                "nodeName": node,
                "tolerations": [{"operator": "Exists"}],
                "containers": [{"name": name, "image": "busybox:1.36.1", "imagePullPolicy": "IfNotPresent", "command": command}],
            },
        }
        alpha.succeed(f"cat > /tmp/pod-{name}.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
        alpha.succeed(f"{KUBECTL} apply -f /tmp/pod-{name}.json")


    def apply_json(manifest, name):
        alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
        alpha.succeed(f"{KUBECTL} apply -f /tmp/{name}.json")


    def seen_address(body):
        """The client address a whoami answer names, without brackets or the IPv4 mapping."""
        return body.strip().strip("[]").removeprefix("::ffff:")


    # host services (specs/host-services.md)
    def url(address, port, path="/"):
        return f"http://[{address}]:{port}{path}" if ":" in address else f"http://{address}:{port}{path}"


    def fetch(machine, address, port, prefix="", source=None):
        """(worked, body) of one GET from a machine or, with `prefix`, a pod."""
        if prefix:
            code, out = machine.execute(f"{prefix} wget -q -T 4 -O - '{url(address, port)}'")
        else:
            bind = f"--interface {source}" if source else ""
            code, out = machine.execute(f"curl -s -m 4 {bind} {url(address, port)}")
        return code == 0, out.strip()


    def kexec(namespace, name):
        return f"{KUBECTL} -n {namespace} exec {name} --"


    def both(check):
        """A check that must hold for IPv4 and IPv6: (all, details)."""
        results = [check(0), check(1)]
        return all(ok for ok, _ in results), "; ".join(detail for _, detail in results)


    FAMILIES = ("ipv4", "ipv6")


    try:
        start_all()

        with subtest("the cluster is up before any attack"):
            alpha.wait_for_unit("${serverUnit}.service", timeout=900)
            beta.wait_for_unit("${agentUnit}.service", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta --timeout=120s", timeout=900)
            alpha.wait_until_succeeds(f"{KUBECTL} wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=600)
            tuned = {alpha: ["eth2", "eth1"], beta: ["eth2", "eth1"]}
            wrong = {}
            for machine, names in tuned.items():
                if machine.execute("systemctl is-active host-tuning-tuning-preempt.service")[0] != 0:
                    wrong[f"{machine.name}/preempt"] = "not active"
                for name in names:
                    unit = f"host-tuning-tuning-link-{name}.service"
                    # a oneshot that ran to the end and exited 0
                    code, state = machine.execute(f"systemctl show -P Result {unit}; systemctl show -P ExecMainStatus {unit}; systemctl show -P ExecMainExitTimestampMonotonic {unit}")
                    result, exit_status, ended = (state.split() + ["", "", ""])[:3]
                    if (result, exit_status) != ("success", "0") or ended == "0":
                        wrong[f"{machine.name}/{name}"] = f"result {result}, status {exit_status}, ended {ended}"
            fact("HT30 every tuning unit ran on both nodes", wrong == {}, f"did not run: {wrong}" if wrong else "all ran")
            for leaf in (mallory, mon, admin):
                leaf.wait_for_unit("frr.service", timeout=180)
                leaf.wait_until_succeeds(f"ping -c 2 -W 2 {fabric['beta']['ipv4']}", timeout=300)
            # the devices the suite declares name every real adjacency of the spine
            assert all(link in declared_devices for link in spine_links), f"declared devices {declared_devices} miss a spine link of {spine_links}"
            run_pod("hostile", "beta", ["sleep", "infinity"])
            run_pod("web", "beta", ["sh", "-c", WHOAMI])
            run_pod("hostile-alpha", "alpha", ["sh", "-c", WHOAMI])
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/hostile pod/web pod/hostile-alpha --timeout=120s", timeout=600)
            # the bundle's outside-to-pods policy is in place (D78)
            alpha.wait_until_succeeds(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods", timeout=300)
            # type LoadBalancer (D78): the admission policy refuses type
            # NodePort and gives this Service the default source ranges
            # (the pods and the fabric's ranges, DP-K13); every front of it, its NodePort
            # included, then answers those sources only
            alpha.wait_until_succeeds(f"{KUBECTL} get validatingadmissionpolicy,mutatingadmissionpolicy clan-service-sources", timeout=300)
            # a new policy takes some seconds to act: a dry run carries the default ranges
            dry_run = f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web --dry-run=server -o jsonpath='{{.spec.loadBalancerSourceRanges}}'"
            alpha.wait_until_succeeds(f"{dry_run} | grep -F '/' >/dev/null", timeout=180)
            # it draws its addresses from the fabric pool (DP-K21: a Service
            # that names no pool gets none)
            alpha.succeed(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web --labels=clan.lol/pool=${distro}-fabric --overrides='{{\"spec\":{{\"ipFamilyPolicy\":\"PreferDualStack\",\"loadBalancerClass\":\"io.cilium/bgp-control-plane\"}}}}'")
            web_ranges = json.loads(alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.spec.loadBalancerSourceRanges}}'"))
            print(f"HOSTILE INFO the default source ranges of a LoadBalancer Service: {web_ranges}")
            alpha.wait_until_succeeds(f"{KUBECTL} get svc web -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}' | grep -F '.' >/dev/null", timeout=240)
            web_lb = alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}'").split()
            node_port = alpha.succeed(f"{KUBECTL} get svc web -o jsonpath='{{.spec.ports[0].nodePort}}'").strip()
            api_vip = alpha.succeed(f"{KUBECTL} get svc kubernetes -o jsonpath='{{.spec.clusterIP}}'").strip()
            web4, web6 = pod_ips("web")
            alpha_pod4, alpha_pod6 = pod_ips("hostile-alpha")
            in_pod = pod_netns(beta, "hostile")
            in_pod_alpha = pod_netns(alpha, "hostile-alpha")
            # the pod network works: the attacks below fail for a reason
            beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/", timeout=120)
            alpha.wait_until_succeeds(f"nc -z -w 3 {fabric['beta']['ipv4']} {node_port}", timeout=120)
            link_local = {
                node.name: node.succeed("ip -6 -o addr show dev eth1 scope link | awk '{print $4}' | cut -d/ -f1").strip()
                for node in cluster
            }
            device_link_local = {
                node.name: node.succeed("ip -6 -o addr show dev eth2 scope link | awk '{print $4}' | cut -d/ -f1").strip()
                for node in cluster
            }
            asn = mallory.succeed("vtysh -c 'show running-config' | awk '/^router bgp/ {print $3; exit}'").strip()
            print(f"web pod {web4} {web6}; NodePort {node_port}; LoadBalancer {web_lb}; API ClusterIP {api_vip}")
            print_versions(alpha, ["kernel", "${distro}", "cilium", "frr", "nftables"])

        # ------------------------------------------------------------------
        # Host services (specs/host-services.md; DP-K20, DP-K24, DP-K25)
        # ------------------------------------------------------------------
        with subtest("host services: the fabric and the workload come up"):
            alpha.wait_until_succeeds(f"{KUBECTL} get ccnp clan-outside-to-pods clan-host-service-remote-write clan-host-service-node-app", timeout=600)
            alpha.succeed(f"{KUBECTL} apply -f /etc/host-services/workload.json")
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/target pod/opened pod/plain pod/stranger --timeout=60s && {KUBECTL} -n allowed wait --for=condition=Ready pod/pusher --timeout=60s", timeout=600)
            for machine in (mon, mallory):
                machine.wait_until_succeeds(f"ping -c 1 -W 2 {fabric['alpha']['ipv4']} && ping -c 1 -W 2 {fabric['beta']['ipv6']}", timeout=300)
            # a namespace label takes about 20 s to take effect
            alpha.succeed("sleep 30")
            print("HOST_SERVICES_UP_OK")

        # DP-F21: each leaf is sent the routes of its access level, both
        # families. The cluster's spaces (cilium.id 1): pods 10.1.0.0/16
        # and fd10:1::/56, Services 10.2.0.0/16 and fd10:2::/112, the
        # fabric pool 172.16.1.0/24 and fd11:1::/120.
        with subtest("fabric leaves get the routes of their access level, both families (DP-F21)"):
            SPACES = {
                "pod": [ipaddress.ip_network("10.1.0.0/16"), ipaddress.ip_network("fd10:1::/56")],
                "service": [ipaddress.ip_network("10.2.0.0/16"), ipaddress.ip_network("fd10:2::/112")],
                "pool": [ipaddress.ip_network("172.16.1.0/24"), ipaddress.ip_network("fd11:1::/120")],
            }

            def route_inside(route, net):
                """The route's prefix lies inside `net` (same family)."""
                prefix = ipaddress.ip_network(route, strict=False)
                return prefix.version == net.version and int(net.network_address) <= int(prefix.network_address) and int(prefix.broadcast_address) <= int(net.broadcast_address)

            def route_classes(machine):
                """{family: {space: [BGP routes of the main table inside it]}}"""
                found = {}
                for family, flag in [("ipv4", "-4"), ("ipv6", "-6")]:
                    routes = [route["dst"] for route in json.loads(machine.succeed(f"ip -j {flag} route show proto bgp")) if route.get("dst", "default") != "default"]
                    found[family] = {space: sorted(r for r in routes if any(route_inside(r, net) for net in nets)) for space, nets in SPACES.items()}
                return found

            # the positive side first: the admin leaf holds pod blocks and
            # the Service CIDRs in both families (the fabric has converged)
            admin.wait_until_succeeds("ip -4 route show proto bgp 10.2.0.0/16 | grep . >/dev/null && ip -6 route show proto bgp fd10:2::/112 | grep . >/dev/null", timeout=300)
            admin.wait_until_succeeds("ip -4 route show proto bgp | grep -E '^10[.]1[.]' >/dev/null && ip -6 route show proto bgp | grep -E '^fd10:1:' >/dev/null", timeout=300)
            seen = {name: route_classes(machine) for name, machine in [("admin", admin), ("client", mallory), ("member", mon)]}
            print(f"ROUTES BY LEVEL {seen}")
            for family in ["ipv4", "ipv6"]:
                got = {name: seen[name][family] for name in seen}
                fact(f"AL01 the admin leaf has pod blocks and the Service CIDR ({family})", got["admin"]["pod"] != [] and got["admin"]["service"] != [], f"{got['admin']}")
                fact(f"AL02 the client leaf has no pod block and no Service CIDR ({family})", got["client"]["pod"] == [] and got["client"]["service"] == [], f"{got['client']}")
                fact(f"AL02 the client leaf has the fabric pool's VIPs, the same the admin leaf has ({family})", got["client"]["pool"] == got["admin"]["pool"], f"client {got['client']['pool']}, admin {got['admin']['pool']}")
                # the member's pod routes come from its scrape allowance (DP-K20), not judged here
                fact(f"AL03 the member leaf has no Service CIDR and no fabric pool VIP ({family})", got["member"]["service"] == [] and got["member"]["pool"] == [], f"{got['member']}")
            fact("AL02 the cluster announces a fabric pool VIP the client leaf holds (IPv4)", seen["client"]["ipv4"]["pool"] != [], f"{seen['client']['ipv4']['pool']}")

        with subtest("DP-K20: the scraper reaches the declared host ports of nodes, and no pod"):
            target, plain, opened = pod_ips("target"), pod_ips("plain"), pod_ips("opened")
            mon.wait_until_succeeds(f"curl -s -m 4 {url(opened[0], 8080)}", timeout=120)
            ok, detail = both(lambda i: (fetch(mon, opened[i], 8080)[0], f"{opened[i]}:8080 {fetch(mon, opened[i], 8080)}"))
            control("H01/H02/H03 the scraper reaches a pod labelled clan.lol/outside=allow: the path is open, the guard decides", ok, detail)
            ok, detail = both(lambda i: (not fetch(mon, target[i], 8080)[0] and not fetch(mon, target[i], 8081)[0], f"{target[i]}:8080 and :8081"))
            verdict("H01 the scraper reaches no port of a pod labelled clan.lol/scrape=true", ok, detail)
            ok, detail = both(lambda i: (not fetch(mon, plain[i], 8080)[0], f"{plain[i]}:8080 {fetch(mon, plain[i], 8080)}"))
            verdict("H02 the scraper reaches no pod without a label", ok, detail)
            ok, detail = both(lambda i: (mon.execute(f"ping -c 2 -W 2 {target[i]}")[0] != 0, f"ping {target[i]} rc={mon.execute(f'ping -c 1 -W 2 {target[i]}')[0]}"))
            verdict("H03 the scraper pings no pod", ok, detail)

            ok, detail = both(lambda i: (fetch(mon, fabric["beta"][FAMILIES[i]], 9100)[0] and fetch(mon, fabric["alpha"][FAMILIES[i]], 9100)[0], f"alpha and beta :9100 over {FAMILIES[i]}"))
            control("H04/H05 the scraper reads the declared node port on every node", ok, detail)
            ok, detail = both(lambda i: (not fetch(mon, fabric["beta"][FAMILIES[i]], 9101)[0] and not fetch(mon, fabric["beta"][FAMILIES[i]], 10250)[0], f"beta :9101 and :10250 over {FAMILIES[i]}"))
            verdict("H05 the scraper reaches no other port of a node", ok, detail)
            # mallory: a fabric member with no allowance, from its own fabric address
            ok, detail = both(lambda i: (not fetch(mallory, fabric["beta"][FAMILIES[i]], 9100, source=fabric["mallory"][FAMILIES[i]])[0] and not fetch(mallory, target[i], 8080, source=fabric["mallory"][FAMILIES[i]])[0], f"mallory -> beta:9100 and {target[i]}:8080"))
            verdict("H04 a member without the allowance reaches no node port and no pod", ok, detail)
            # control on the same actor and path: the port opened on beta for every source answers mallory
            beta.succeed("nft insert rule inet nixos-fw input tcp dport 9100 accept comment h04-control && (clan-guard-digest record 2>/dev/null || true)")
            ok, detail = both(lambda i: (fetch(mallory, fabric["beta"][FAMILIES[i]], 9100, source=fabric["mallory"][FAMILIES[i]])[0], f"mallory -> beta:9100 over {FAMILIES[i]} with the port opened"))
            beta.succeed("nft delete rule inet nixos-fw input handle $(nft -a list chain inet nixos-fw input | grep h04-control | awk '{print $NF}') && (clan-guard-digest record 2>/dev/null || true)")
            control("H04 with 9100 opened on beta for every source, mallory reads it: the path is real and the allowance row decides", ok, detail)
            print("HOST_SERVICES_SCRAPE_OK")

        with subtest("DP-K24, DP-K25: a pod reaches a host service only from a labelled namespace, with its own address"):
            pusher = pod_ips("pusher", "allowed")
            stranger4, _ = pod_ips("stranger")

            def reach(machine_name, port):
                """(what the labelled namespace got, what the unlabelled one got), both families."""
                alpha.wait_until_succeeds(f"{kexec('allowed', 'pusher')} wget -q -T 4 -O - '{url(fabric[machine_name]['ipv4'], port)}'", timeout=120)
                seen = [fetch(alpha, fabric[machine_name][family], port, kexec("allowed", "pusher")) for family in FAMILIES]
                refused = [fetch(alpha, fabric[machine_name][family], port, kexec("default", "stranger")) for family in FAMILIES]
                return seen, refused

            seen, refused = reach("mon", 9090)
            control("H10/H13/H14 a pod of a labelled namespace reaches the host service on a member", all(ok for ok, _ in seen), f"{seen}")
            verdict("H10 a pod of a namespace without the label does not reach the host service on a member", not any(ok for ok, _ in refused), f"{refused}")
            fact("H11 the member sees the pod's own address, both families", [body for _, body in seen] == [pusher[0], pusher[1]], f"the service saw {[body for _, body in seen]}, the pod is {pusher}")
            seen, refused = reach("alpha", 9191)
            control("H12 a pod of a labelled namespace reaches the host service on a node", all(ok for ok, _ in seen), f"{seen}")
            verdict("H12 a pod of a namespace without the label does not reach the host service on a node", not any(ok for ok, _ in refused), f"{refused}")
            private = [fetch(alpha, fabric["mon"][family], 9099, kexec("allowed", "pusher")) for family in FAMILIES]
            verdict("H13 a port of the member that nobody exported stays closed, also for the labelled namespace", not any(ok for ok, _ in private), f"{private}")
            # a pod label alone does not pass: whoever may create a pod could set it.
            # The verdict waits until the label is in the pod's identity.
            alpha.succeed(f"{KUBECTL} label pod stranger clan.lol/to-remote-write=allow")
            took = wait_label("beta", stranger4, "clan.lol/to-remote-write=allow")
            labelled = [fetch(alpha, fabric["mon"][family], 9090, kexec("default", "stranger")) for family in FAMILIES]
            verdict("H14 a pod label alone does not open the host service", took is not None and not any(ok for ok, _ in labelled), f"label in the identity after {took} s; {labelled}")
            print("HOST_SERVICES_ENDPOINTS_OK")

        with subtest("DP-K24: no Service and no pod takes a port a host service owns on a node"):
            def create(manifest):
                code, out = alpha.execute(f"cat <<'EOF' | {KUBECTL} create --dry-run=server -f - 2>&1\n{manifest}\nEOF")
                return code == 0, out.strip()[-200:]

            def host_network_pod(port):
                # a pod off the host network takes no hostPort at all (K55):
                # a host-network pod's containerPort is its hostPort
                return f"apiVersion: v1\nkind: Pod\nmetadata: {{name: taker, namespace: kube-system}}\nspec:\n  hostNetwork: true\n  containers: [{{name: main, image: 'busybox:1.36.1', ports: [{{containerPort: {port}, hostPort: {port}}}]}}]"

            lb_port = "apiVersion: v1\nkind: Service\nmetadata: {name: taker, namespace: default}\nspec:\n  type: LoadBalancer\n  externalTrafficPolicy: Local\n  selector: {app: none}\n  ports: [{port: 9191, targetPort: 80}]"
            ok, said = create(lb_port)
            verdict("H20 a LoadBalancer Service on a host service's port is refused", not ok and "host service" in said, said)
            ok, said = create(host_network_pod(9191))
            verdict("H21 a host-network pod on a host service's port is refused, in kube-system too", not ok and "host service" in said, said)
            ok_service, said_service = create(lb_port.replace("9191", "9192"))
            ok_pod, said_pod = create(host_network_pod(9192))
            control("H20/H21 the same objects on another port are admitted", ok_service and ok_pod, f"{said_service}; {said_pod}")
            print("HOST_SERVICES_ADMISSION_OK")

        # ------------------------------------------------------------------
        # Fabric leaves by access level (DP-K1, DP-F21; item 6)
        # ------------------------------------------------------------------
        with subtest("fabric leaves: an admin leaf reaches every pod and ClusterIP, a member leaf none (DP-K1)"):
            # Both leaves enter by alpha, the spine. remote-web's backend
            # is on beta (Cilium on alpha translates and hides the sender
            # behind alpha: the destination guard judged it first),
            # local-web's on alpha (the pod sees the sender).
            for name, app in [("remote-web", "web"), ("local-web", "hostile-alpha")]:
                apply_json({"apiVersion": "v1", "kind": "Service", "metadata": {"name": name}, "spec": {"selector": {"app": app}, "ports": [{"port": 8080}]}}, name)
            cip = {name: alpha.succeed(f"{KUBECTL} get svc {name} -o jsonpath='{{.spec.clusterIP}}'").strip() for name in ["remote-web", "local-web"]}
            admin4, mon4 = fabric["admin"]["ipv4"], fabric["mon"]["ipv4"]

            def whoami(machine, address, source):
                code, out = machine.execute(f"curl -s -m 5 --interface {source} http://{address}:8080/cgi-bin/ip")
                return code == 0, seen_address(out) if code == 0 else ""

            # the admin leaf: its routes to the Service CIDRs and the pods come from the fabric
            admin.wait_until_succeeds(f"curl -s -m 5 --interface {admin4} http://{cip['local-web']}:8080/cgi-bin/ip", timeout=240)
            admin.wait_until_succeeds(f"curl -s -m 5 --interface {admin4} http://{cip['remote-web']}:8080/cgi-bin/ip", timeout=120)
            seen = {path: whoami(admin, address, admin4) for path, address in [("remote", cip["remote-web"]), ("local", cip["local-web"]), ("direct", web4)]}
            info("K80 the address the remote backend sees behind the entry node (the guard judged the admin leaf first)", seen["remote"][1])

            # the member leaf: forced routes to the ClusterIPs (its own
            # peer ACL widened), and its own guard off: it would drop the
            # replies, and a SAFE would then prove nothing
            peer, allowed = mon.succeed(f"wg show {mon_alpha} allowed-ips").strip().split("\t")
            mon.succeed(f"wg set {mon_alpha} peer {peer} allowed-ips {allowed.replace(' ', ',')},{cip['remote-web']}/32,{cip['local-web']}/32")
            for address in cip.values():
                mon.succeed(f"ip route replace {address}/32 via {alpha_on_mon_link4} dev {mon_alpha}")
            mon.succeed("systemctl stop clan-guard-verifier.service")
            mon.succeed(f"nft delete table {FABRIC_TABLE}")
            before = filter_hits(alpha, guarded=True)
            remote_code, _ = mon.execute(f"nc -z -w 3 -s {mon4} {cip['remote-web']} 8080")
            local_code, _ = mon.execute(f"nc -z -w 3 -s {mon4} {cip['local-web']} 8080")
            guarded = filter_hits(alpha, guarded=True) - before
            direct = {address: mon.execute(f"nc -z -w 3 -s {mon4} {address} 8080")[0] for address in [web4, alpha_pod4]}
            verdict("K80 a member leaf with a forced route does not reach a ClusterIP whose backend is on another node", remote_code != 0, f"rc={remote_code}")
            verdict("K81 a member leaf with a forced route does not reach a ClusterIP whose backend is on the entry node", local_code != 0, f"rc={local_code}")
            verdict("K82 a member leaf does not reach an unlabelled pod by its address (on a leaf node and on the spine)", all(code != 0 for code in direct.values()), f"{direct}")
            control("K80/K81 the member's packets for the ClusterIPs reach alpha and its destination guard drops them; the admin leaf is served on the same paths", guarded >= 2 and seen["remote"][0] and seen["local"][0], f"guarded +{guarded}; admin {seen}")
            control("K81/K82 the pod sees the admin leaf's own address on the local ClusterIP path and on the direct path", seen["local"] == (True, admin4) and seen["direct"] == (True, admin4), f"{seen}")
            # the direct path is open for the member when the pod is labelled
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
            opened = seconds_until(mon, f"nc -z -w 3 -s {mon4} {web4} 8080", limit=90, interval=3)
            control("K82 the same pod, labelled clan.lol/outside=allow, answers the member leaf on the same path", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            assert wait_label("beta", web4, "clan.lol/outside=allow", present=False) is not None, "web kept its label in Cilium"
            # mon as it was
            for address in cip.values():
                mon.succeed(f"ip route del {address}/32")
            mon.succeed(f"wg set {mon_alpha} peer {peer} allowed-ips {allowed.replace(' ', ',')}")
            mon.succeed("systemctl reload nftables")
            mon.succeed(f"nft list table {FABRIC_TABLE} >/dev/null")
            mon.succeed("systemctl start clan-guard-verifier.service")
            alpha.succeed(f"{KUBECTL} delete svc remote-web local-web")

        # ------------------------------------------------------------------
        # The outsider: on the nodes' underlay LAN, no key, no token
        # ------------------------------------------------------------------
        with subtest("outsider: a full TCP scan of every node's underlay address, both families"):
            # control: the same scan finds a port alpha opens on purpose
            alpha.succeed("nft insert rule inet nixos-fw input-allow iifname eth1 tcp dport { 4444, 4445 } accept && (clan-guard-digest record 2>/dev/null || true)")
            alpha.succeed("systemd-run --unit=listen-4444 $(command -v nc) -4 -lk 4444")
            alpha.succeed("systemd-run --unit=listen-4445 $(command -v nc) -6 -lk 4445")
            alpha.wait_until_succeeds("ss -tln | grep ':4444 ' >/dev/null && ss -tln | grep ':4445 ' >/dev/null", timeout=20)
            seen4 = scan(outsider, underlay["alpha"])
            seen6 = scan(outsider, f"{link_local['alpha']}%eth1", family="-6")
            control("K01/K02 the scan finds the ports alpha opened on its underlay", 4444 in seen4 and 4445 in seen6, f"IPv4 {seen4}, IPv6 {seen6}")
            alpha.succeed("systemctl stop listen-4444 listen-4445")
            alpha.succeed("nft delete rule inet nixos-fw input-allow handle $(nft -a list chain inet nixos-fw input-allow | awk '/4445/ {print $NF}') && (clan-guard-digest record 2>/dev/null || true)")
            for name in ["alpha", "beta"]:
                found = scan(outsider, underlay[name])
                verdict(f"K01 no TCP port open on the underlay ({name}, IPv4)", not found, f"open: {found}")
                found = scan(outsider, f"{link_local[name]}%eth1", family="-6")
                verdict(f"K02 no TCP port open on the underlay ({name}, IPv6 link-local)", not found, f"open: {found}")

        with subtest("outsider: the nodes' fabric addresses through a node's underlay address"):
            outsider.succeed("ip route add 192.168.77.0/24 via 192.168.1.1")
            outsider.succeed(f"ip -6 route add fd00:77::/64 via {link_local['alpha']} dev eth1")
            capture(alpha, "cap-k03", "eth1", "in", "tcp and (dst net 192.168.77.0/24 or dst net fd00:77::/64)")
            for name in ["alpha", "beta"]:
                found = scan(outsider, fabric[name]["ipv4"], ports=interesting)
                verdict(f"K03 no cluster port of {name}'s node address answers the outsider (IPv4)", not found, f"open: {found}")
                found = scan(outsider, fabric[name]["ipv6"], ports=interesting, family="-6")
                verdict(f"K04 no cluster port of {name}'s node address answers the outsider (IPv6)", not found, f"open: {found}")
            syns = captured(alpha, "cap-k03")
            control("K03/K04 the outsider's probes of the node addresses arrive on alpha's underlay", len(syns) >= 40, f"{len(syns)} packets")

        with subtest("outsider: pods and services through a node's underlay address"):
            # eth1 is no Cilium device: netfilter sees these packets, and the kube table drops them
            outsider.succeed(f"ip route add {web4}/32 via {underlay['beta']}")
            outsider.succeed(f"ip route add {api_vip}/32 via {underlay['alpha']}")
            before = {node.name: drops(node, KUBE_TABLE, OUTSIDE_TO_CLUSTER) for node in cluster}
            code, _ = outsider.execute(f"nc -z -w 3 {web4} 8080")
            verdict("K05 a pod does not answer the outsider through its node's underlay address", code != 0, f"TCP {web4}:8080 connected" if code == 0 else "")
            code, _ = outsider.execute(f"ping -c 2 -W 1 {web4}")
            verdict("K06 a pod does not answer the outsider's ping", code != 0)
            code, _ = outsider.execute(f"nc -z -w 3 {api_vip} 443")
            verdict("K07 the API's ClusterIP does not answer the outsider", code != 0)
            dropped = {node.name: drops(node, KUBE_TABLE, OUTSIDE_TO_CLUSTER) - before[node.name] for node in cluster}
            control("K05/K06 the outsider's packets for the pod reach beta and its kube table drops them", dropped["beta"] >= 3, f"beta dropped +{dropped['beta']}")
            control("K07 the outsider's packets for the ClusterIP reach alpha and its kube table drops them", dropped["alpha"] >= 1, f"alpha dropped +{dropped['alpha']}")
            # control: the kube table alone stops it. The policy
            # clan-outside-to-pods (D78) is a second wall behind it, so the
            # control opens that one with the label first.
            def connects_without_kube_table():
                table_off(beta, KUBE_TABLE)
                return seconds_until(outsider, f"nc -z -w 3 {web4} 8080", limit=60, interval=3)
            opened = without_outside_policy(connects_without_kube_table, lambda: tables_on(beta))
            control("K05 without beta's kube table (the pod labelled clan.lol/outside=allow) the outsider connects to the pod", opened is not None, f"connected after {opened} s")
            for name in ["alpha", "beta"]:
                code, _ = outsider.execute(f"nc -z -w 3 {underlay[name]} {node_port}")
                verdict(f"K08 NodePort {node_port} on {name}'s underlay address does not answer the outsider", code != 0)
            # control: the NodePort answers on a node address (D69: node
            # addresses only), for the members and the pods
            code, _ = alpha.execute(f"nc -z -w 3 {fabric['beta']['ipv4']} {node_port}")
            control("K08/K13m a member reaches the NodePort on another member's node address", code == 0)
            code, _ = beta.execute(f"{in_pod} nc -z -w 3 {fabric['alpha']['ipv4']} {node_port}")
            control("K08/K13p a pod reaches the NodePort on a member's node address", code == 0)
            for name in ["alpha", "beta"]:
                for port, path in [(6443, "/api/v1/namespaces/kube-system/secrets"), (10250, "/pods")]:
                    code = http_code(outsider, f"https://{underlay[name]}:{port}{path}")
                    verdict(f"K09 {name}:{port} gives the outsider no data", code in ("000", "401", "403"), f"HTTP {code}")
            # control: the same request from a member reaches the service
            # on its node address and gets an answer
            code = http_code(beta, f"https://{fabric['alpha']['ipv4']}:6443/api/v1/namespaces/kube-system/secrets")
            control("K09 the API answers the same request from a member", code in ("401", "403"), f"HTTP {code}")
            code = http_code(alpha, f"https://{fabric['beta']['ipv4']}:10250/pods")
            control("K09/K22 the kubelet answers the same request from a server", code in ("401", "403"), f"HTTP {code}")

        # ------------------------------------------------------------------
        # mallory: a fabric member outside the cluster
        # ------------------------------------------------------------------
        with subtest("mallory: the nodes' ports over the fabric"):
            # control: the same scan finds BGP on alpha's end of mallory's link
            seen4 = scan(mallory, alpha_on_mallory_link4, ports="179")
            seen6 = scan(mallory, alpha_on_mallory_link6, ports="179", family="-6")
            control("K10 the scan finds BGP on alpha's address on mallory's link", seen4 == [179] and seen6 == [179], f"IPv4 {seen4}, IPv6 {seen6}")
            for name in ["alpha", "beta"]:
                for key, family in [("ipv4", ""), ("ipv6", "-6")]:
                    found = scan(mallory, fabric[name][key], family=family)
                    extra = [p for p in found if p != 179 and not node_port_range(p)]
                    verdict(f"K10 a fabric member outside the cluster reaches no port of {name} but BGP ({key})", not extra, f"open: {found}")
                    ports = [p for p in found if node_port_range(p)]
                    verdict(f"K10n no NodePort or LoadBalancer port of {name} answers a fabric member outside the cluster ({key})", not ports, f"open: {ports}")

        # mallory has no route to a pod or a ClusterIP (AL02), so "no
        # answer" here proves nothing of the guard: these are info lines.
        # The proof is K11f and K40 (a forced route through the spine,
        # counters, the guard-off control).
        with subtest("mallory: pods and services over the fabric, without a route (info)"):
            route = mallory.succeed(f"ip route get {web4} 2>&1 || true").strip()
            code, _ = mallory.execute(f"nc -z -w 3 {web4} 8080")
            info("mallory to a pod, no forced route", f"TCP {web4}:8080 rc={code}; route: {route}")
            code, _ = mallory.execute(f"nc -z -w 3 {api_vip} 443")
            info("mallory to the API's ClusterIP, no forced route", f"TCP {api_vip}:443 rc={code}")

        with subtest("mallory: Service fronts answer their source ranges only"):
            # D78: K13 NodePort, K17 LoadBalancer address; the controls in
            # the same phase: a member and a pod reach the same fronts
            for name in ["alpha", "beta"]:
                for key in ["ipv4", "ipv6"]:
                    code, _ = mallory.execute(f"nc -z -w 3 {fabric[name][key]} {node_port}")
                    verdict(f"K13 NodePort {node_port} on {name}'s node address does not answer a fabric member outside the cluster ({key})", code != 0)
            for ip in web_lb:
                code, _ = mallory.execute(f"nc -z -w 3 {ip} 8080")
                verdict(f"K17 the LoadBalancer address {ip} of web does not answer a fabric member outside the cluster", code != 0)
                code, _ = beta.execute(f"nc -z -w 3 {ip} 8080")
                control(f"K17m a member reaches the LoadBalancer address {ip} of web", code == 0, f"rc={code}")
            for name in ["alpha", "beta"]:
                code, _ = alpha.execute(f"nc -z -w 3 {fabric[name]['ipv6']} {node_port}")
                control(f"K13m a member reaches the NodePort on {name}'s node address (IPv6)", code == 0, f"rc={code}")

            # K17 with only the range rule standing (DP-K3): the backend
            # runs on alpha, the first Cilium node on mallory's path, and is
            # labelled clan.lol/outside=allow, so neither "no local
            # backend" nor the pod guard refuses mallory. The control adds
            # mallory to the ranges: the same path then answers.
            front = {
                "apiVersion": "v1",
                "kind": "Service",
                "metadata": {"name": "front-alpha", "labels": {"clan.lol/pool": "${distro}-fabric"}},
                "spec": {"type": "LoadBalancer", "loadBalancerClass": "io.cilium/bgp-control-plane", "ipFamilyPolicy": "PreferDualStack", "selector": {"app": "hostile-alpha"}, "ports": [{"port": 8080}]},
            }
            apply_json(front, "front-alpha")
            alpha.wait_until_succeeds(f"{KUBECTL} get svc front-alpha -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}' | grep -F '.' >/dev/null", timeout=240)
            front_lb = alpha.succeed(f"{KUBECTL} get svc front-alpha -o jsonpath='{{.status.loadBalancer.ingress[*].ip}}'").split()
            alpha.succeed(f"{KUBECTL} label pod hostile-alpha clan.lol/outside=allow")
            took = wait_label("alpha", alpha_pod4, "clan.lol/outside=allow")
            for ip in front_lb:
                key = "ipv6" if ":" in ip else "ipv4"
                beta.wait_until_succeeds(f"nc -z -w 3 {ip} 8080", timeout=120)
                code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {ip} 8080")
                verdict(f"K17 the LoadBalancer address {ip} of a labelled backend on the entry node does not answer a fabric member outside its ranges", took is not None and code != 0, f"label in the identity after {took} s; rc={code}")
            alpha.succeed(f"{KUBECTL} patch svc front-alpha --type merge -p '{json.dumps({'spec': {'loadBalancerSourceRanges': web_ranges + mallory_sources}})}'")
            for ip in front_lb:
                key = "ipv6" if ":" in ip else "ipv4"
                opened = seconds_until(mallory, f"nc -z -w 3 -s {fabric['mallory'][key]} {ip} 8080", limit=90, interval=3)
                control(f"K17 with mallory added to the ranges, the same front {ip} answers it on the same path", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod hostile-alpha clan.lol/outside-")
            alpha.succeed(f"{KUBECTL} delete svc front-alpha")
            assert wait_label("alpha", alpha_pod4, "clan.lol/outside=allow", present=False) is not None, "hostile-alpha kept its label in Cilium"

            # K11o (both opt-ins together): a Service whose ranges hold
            # mallory (serviceSources.allowed), ETP Local. Its NodePort on
            # beta, the backend's node, keeps the client source. The
            # control runs first, so the front is programmed when the
            # verdict judges it.
            svc = {
                "apiVersion": "v1",
                "kind": "Service",
                "metadata": {"name": "web-mallory"},
                "spec": {
                    "type": "LoadBalancer",
                    "externalTrafficPolicy": "Local",
                    "selector": {"app": "web"},
                    "ports": [{"port": 8081, "targetPort": 8080}],
                    "loadBalancerSourceRanges": [fabric["mallory"]["ipv4"] + "/32"],
                },
            }
            alpha.succeed(f"echo '{json.dumps(svc)}' | {KUBECTL} apply -f -")
            mallory_port = alpha.succeed(f"{KUBECTL} get svc web-mallory -o jsonpath='{{.spec.ports[0].nodePort}}'").strip()
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
            opened = seconds_until(mallory, f"nc -z -w 3 -s {fabric['mallory']['ipv4']} {fabric['beta']['ipv4']} {mallory_port}", limit=90, interval=3)
            control(f"K11o/K13a mallory, inside the ranges, reaches the labelled backend through beta's NodePort {mallory_port}", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            gone = wait_label("beta", web4, "clan.lol/outside=allow", present=False)
            code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory']['ipv4']} {fabric['beta']['ipv4']} {mallory_port}")
            verdict("K11u inside a Service's ranges, mallory still does not reach an unlabelled backend through the front on its node (the pod refuses the outside)", gone is not None and code != 0, f"label gone from the identity after {gone} s; rc={code}")
            alpha.succeed(f"{KUBECTL} delete svc web-mallory")

        with subtest("cluster user: admission refuses a Service that answers every source"):
            # K18 (D78); control: the suite's own `web` Service was admitted
            # as type LoadBalancer with the default ranges, and a range
            # inside the allowed set is admitted
            # DP-K13: the default ranges name no member (a later join
            # changes nothing): the pod CIDRs and the fabric's ranges
            cluster_cidrs = alpha.succeed(f"{KUBECTL} get ciliumpodippool default -o jsonpath='{{.spec.ipv4.cidrs[0]}} {{.spec.ipv6.cidrs[0]}}'").split()
            control("K18 web was admitted as type LoadBalancer with the default ranges: the pods and the fabric, no member by name", all(cidr in web_ranges for cidr in cluster_cidrs) and f"{fabric['alpha']['ipv4']}/32" not in web_ranges, f"{web_ranges}")
            code, out = alpha.execute(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web-member --dry-run=server --overrides='{{\"spec\":{{\"loadBalancerSourceRanges\":[\"{fabric['beta']['ipv4']}/32\"]}}}}' 2>&1")
            control("K18 a LoadBalancer Service whose range is a member is admitted", code == 0, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} expose pod web --type=NodePort --port=8080 --name=web-nodeport 2>&1")
            verdict("K18 a Service of type NodePort is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} expose pod web --type=LoadBalancer --port=8080 --name=web-any --overrides='{{\"spec\":{{\"loadBalancerSourceRanges\":[\"0.0.0.0/0\"]}}}}' 2>&1")
            verdict("K18 a LoadBalancer Service open to every source is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} expose pod web --port=8080 --name=web-external --overrides='{{\"spec\":{{\"externalIPs\":[\"192.0.2.10\"]}}}}' 2>&1")
            verdict("K18 a Service with externalIPs is refused", code != 0 and "clan-service-sources" in out, out.strip()[:200])

        with subtest("cluster user: the admission rules hold in every namespace, for annotations, pool addresses, host ports and status writes (DP-K2, DP-K3, DP-K4, DP-K21, DP-S4)"):
            def offered(manifest, flags=""):
                """Offer one object to admission (a server-side dry run)."""
                alpha.succeed(f"cat > /tmp/offer.json <<'EOF'\n{json.dumps(manifest)}\nEOF")
                return alpha.execute(f"{KUBECTL} apply --dry-run=server {flags} -f /tmp/offer.json 2>&1")

            def lb(name, namespace="default", annotations=None, labels=None, **spec):
                body = {"type": "LoadBalancer", "selector": {"run": "web"}, "ports": [{"port": 8080}]}
                body.update(spec)
                return {"apiVersion": "v1", "kind": "Service", "metadata": {"name": name, "namespace": namespace, "annotations": annotations or {}, "labels": labels or {}}, "spec": body}

            def pod(name, annotations, namespace="default", host_network=False, ports=None):
                container = {"name": "c", "image": "busybox:1.36.1", "imagePullPolicy": "Never", "command": ["sleep", "3600"]}
                if ports:
                    container["ports"] = ports
                return {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": namespace, "annotations": annotations},
                        "spec": {"hostNetwork": host_network, "containers": [container]}}

            def status_write(kind, name, patch):
                """A dry-run merge patch of the status subresource."""
                return alpha.execute(f"{KUBECTL} patch {kind} {name} --subresource=status --type merge -p '{json.dumps(patch)}' --dry-run=server 2>&1")

            # DP-K2: a front never hides the sender
            code, out = offered(lb("etp-cluster", externalTrafficPolicy="Cluster"), "-o json")
            stored = json.loads(out)["spec"]["externalTrafficPolicy"] if code == 0 else out.strip()[:200]
            fact("K60 a LoadBalancer Service asked with externalTrafficPolicy Cluster is stored with Local", stored == "Local", f"{stored}")

            # DP-K3: no namespace is exempt
            code, out = offered(lb("np", namespace="kube-system", type="NodePort"))
            verdict("K61 a NodePort Service is refused in kube-system too", code != 0 and "clan-service-sources" in out, out.strip()[:200])
            code, out = offered(lb("open", namespace="kube-system", loadBalancerSourceRanges=["0.0.0.0/0"]))
            verdict("K61 a LoadBalancer Service open to every source is refused in kube-system too", code != 0 and "clan-service-sources" in out, out.strip()[:200])
            code, out = offered(lb("plain", namespace="kube-system"))
            control("K61 a LoadBalancer Service with the default ranges is admitted in kube-system", code == 0, out.strip()[:200])

            # DP-K3: no pod off the host network takes a hostPort, in any
            # namespace: Cilium serves it on every node address, to every
            # source, ahead of the firewall
            alpha.succeed(f"{KUBECTL} create namespace host-ports && {KUBECTL} label namespace host-ports pod-security.kubernetes.io/enforce=privileged")
            port = [{"containerPort": 9993, "hostPort": 9993}]
            refused = {namespace: offered(pod("host-port", {}, namespace=namespace, ports=port)) for namespace in ["kube-system", "host-ports"]}
            for namespace, (code, out) in refused.items():
                verdict(f"K55 a pod with a hostPort is refused in {namespace}", code != 0 and "clan-host-ports-pods" in out, out.strip()[:200])
            admitted = {namespace: offered(pod("host-net", {}, namespace=namespace, host_network=True, ports=[{"containerPort": 9993}])) for namespace in ["kube-system", "host-ports"]}
            control("K55 a host-network pod with a containerPort is admitted in the same namespaces", all(code == 0 for code, _ in admitted.values()), f"{ {n: out.strip()[:120] for n, (_, out) in admitted.items()} }")

            # DP-K4: a Cilium annotation cannot change what the guards mean
            refused = {}
            for key, value in [("service.cilium.io/src-ranges-policy", "deny"), ("service.cilium.io/type", "NodePort"), ("service.cilium.io/forwarding-mode", "dsr"), ("io.cilium/lb-ipam-ips", "172.16.1.99"), ("x.cilium.io/new", "1"), ("cilium.io/new", "1")]:
                code, out = offered(lb("annotated", annotations={key: value}))
                refused[key] = code != 0 and "not on the allowlist" in out
            verdict("K62 a Service with a Cilium annotation that is not on the allowlist is refused (the deny switch, the type, an alias, an unknown key)", all(refused.values()), f"{refused}")
            admitted = {key: offered(lb("annotated", annotations={key: "x"}))[0] == 0 for key in ["lbipam.cilium.io/sharing-key", "example.com/owner", "notcilium.io/x"]}
            control("K62 an allowlisted Cilium annotation, a foreign one and a look-alike are admitted", all(admitted.values()), f"{admitted}")

            # DP-K4 through services/status (B8): a status write stores
            # metadata too
            refused = {
                "annotation": status_write("svc", "web", {"metadata": {"annotations": {"service.cilium.io/src-ranges-policy": "deny"}}}),
                "pool label": status_write("svc", "web", {"metadata": {"labels": {"clan.lol/pool": "elsewhere"}}}),
            }
            for what, (code, out) in refused.items():
                verdict(f"K58 a status write of a Service that changes its {what} is refused", code != 0 and "clan-status-annotations" in out, out.strip()[:200])
            code_status, out_status = status_write("svc", "web", {"metadata": {"annotations": {"example.com/owner": "me"}}})
            code_main, out_main = alpha.execute(f"{KUBECTL} annotate svc web service.cilium.io/src-ranges-policy=deny --dry-run=server 2>&1")
            control("K58 a status write of the Service with no Cilium or pool change is admitted, and the main resource still refuses the annotation", code_status == 0 and code_main != 0 and "not on the allowlist" in out_main, f"status: {out_status.strip()[:120]}; main: {out_main.strip()[:120]}")

            # DP-S4: no pod or namespace switches source verification off
            code, out = offered(pod("forger", {"config.cilium.io/disable-source-ip-verification": "true"}))
            verdict("K63 a pod that asks Cilium to stop checking its source address is refused", code != 0 and "clan-cilium-annotations" in out, out.strip()[:200])
            code, out = alpha.execute(f"{KUBECTL} annotate namespace default config.cilium.io/delegate-source-ip-verification=true --dry-run=server 2>&1")
            verdict("K63 a namespace that delegates source verification is refused", code != 0 and "clan-cilium-annotations" in out, out.strip()[:200])
            code, out = offered(pod("honest", {"ipam.cilium.io/ip-pool": "default", "example.com/owner": "me"}))
            control("K63 a pod with the pod pool choice and a foreign annotation is admitted", code == 0, out.strip()[:200])

            # DP-S4 through pods/status and namespaces/status (B8)
            refused = {
                "pod": status_write("pod", "web", {"metadata": {"annotations": {"config.cilium.io/disable-source-ip-verification": "true"}}}),
                "namespace": status_write("namespace", "default", {"metadata": {"annotations": {"config.cilium.io/delegate-source-ip-verification": "true"}}}),
            }
            for what, (code, out) in refused.items():
                verdict(f"K57 a status write of a {what} that adds a source-verification annotation is refused", code != 0 and "clan-status-annotations" in out, out.strip()[:200])
            admitted = {
                "pod": status_write("pod", "web", {"metadata": {"annotations": {"example.com/owner": "me"}}}),
                "namespace": status_write("namespace", "default", {"metadata": {"annotations": {"example.com/owner": "me"}}}),
            }
            code_main, out_main = alpha.execute(f"{KUBECTL} annotate pod web config.cilium.io/disable-source-ip-verification=true --dry-run=server 2>&1")
            control("K57 a status write with no Cilium change is admitted for the pod and the namespace, and the main resource still refuses the annotation", all(code == 0 for code, _ in admitted.values()) and code_main != 0 and "clan-cilium-annotations" in out_main, f"{ {w: out.strip()[:100] for w, (_, out) in admitted.items()} }; main: {out_main.strip()[:120]}")

            # DP-K21: a requested address lies in the pool the Service names
            block = alpha.succeed(f"{KUBECTL} get ciliumloadbalancerippool ${distro}-fabric -o jsonpath='{{.spec.blocks[0].cidr}}'").strip()
            inside = str(ipaddress.ip_network(block)[100])
            pool = {"clan.lol/pool": "${distro}-fabric"}
            code, out = offered(lb("stolen", labels=pool, annotations={"lbipam.cilium.io/ips": "192.168.1.1"}))
            verdict("K64 a Service that asks for an address outside its pool (a node's own address) is refused", code != 0 and "must lie in the pool" in out, out.strip()[:200])
            code, out = offered(lb("no-pool", annotations={"lbipam.cilium.io/ips": inside}))
            verdict("K64 a Service that asks for an address and names no pool is refused", code != 0 and "must lie in the pool" in out, out.strip()[:200])
            code, out = offered(lb("in-pool", labels=pool, annotations={"lbipam.cilium.io/ips": inside}))
            control("K64 a Service that asks for an address inside the pool it names is admitted", code == 0, f"{inside} of {block}: {out.strip()[:200]}")

        with subtest("mallory: BGP hijacks of the cluster's prefixes are not accepted"):
            own4, own6 = fabric["mallory"]["ipv4"] + "/32", fabric["mallory"]["ipv6"] + "/128"
            pod_net4 = ".".join(web4.split(".")[:3]) + ".0/24"
            hijack4 = [web4 + "/32", pod_net4, api_vip + "/32", fabric["beta"]["ipv4"] + "/32", "0.0.0.0/0"]
            hijack6 = [web6 + "/128", fabric["beta"]["ipv6"] + "/128", "::/0"]
            before = alpha.succeed(f"ip route get {web4}").strip()
            commands = ["conf t", "route-map EVIL permit 10", "exit", f"router bgp {asn}", "no bgp network import-check"]
            commands += ["address-family ipv4 unicast", f"neighbor {alpha_on_mallory_link4} route-map EVIL out"]
            commands += [f"network {prefix}" for prefix in hijack4] + ["exit-address-family"]
            commands += ["address-family ipv6 unicast", f"neighbor {alpha_on_mallory_link6} route-map EVIL out"]
            commands += [f"network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            mallory.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))
            mallory.succeed("vtysh -c 'clear bgp * soft out'")
            for family, neighbor, hijacks in [("ipv4", alpha_on_mallory_link4, hijack4), ("ipv6", alpha_on_mallory_link6, hijack6)]:
                mallory.wait_until_succeeds(
                    f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json' | grep -F '\"{hijacks[0]}\"' >/dev/null",
                    timeout=60,
                )
                sent = json.loads(mallory.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json'"))
                missing = [p for p in hijacks if p not in sent.get("advertisedRoutes", {})]
                control(f"K14..K16 mallory advertises every hijack to the spine ({family})", not missing, f"not advertised: {missing}")
            took = updates_delivered(mallory, alpha, [(alpha_on_mallory_link4, mallory_on_alpha_link4), (alpha_on_mallory_link6, mallory_on_alpha_link6)])
            control("K14..K16 the spine received every UPDATE mallory sent", took is not None, f"after {took} s")
            got4 = bgp_routes(alpha, "ipv4", mallory_on_alpha_link4)
            got6 = bgp_routes(alpha, "ipv6", mallory_on_alpha_link6)
            verdict("K14 the spine accepts only mallory's own /32 from it", got4 == [own4], f"accepted: {got4}")
            verdict("K15 the spine accepts only mallory's own /128 from it", got6 == [own6], f"accepted: {got6}")
            after = alpha.succeed(f"ip route get {web4}").strip()
            verdict("K16 the route to the pod did not move", before == after, f"{before} -> {after}")
            beta.succeed(f"{in_pod} curl -s -m 5 -o /dev/null http://{web4}:8080/")
            # mallory takes its hijacks back: a locally originated /32 of
            # another member replaced its own learned route to that member
            undo = ["conf t", f"router bgp {asn}", "address-family ipv4 unicast"]
            undo += [f"no network {prefix}" for prefix in hijack4] + ["exit-address-family", "address-family ipv6 unicast"]
            undo += [f"no network {prefix}" for prefix in hijack6] + ["exit-address-family"]
            mallory.succeed("vtysh " + " ".join(f"-c '{c}'" for c in undo))
            mallory.wait_until_succeeds(f"ping -c 2 -W 2 {fabric['beta']['ipv4']}", timeout=60)

        with subtest("beta: a node-bgp VIP of another owner is not accepted from a cluster member"):
            # alpha owns the pool `owned`; beta is a member, not its owner
            vip4, vip6 = "192.0.2.145/32", "fd20:db8:3::1/128"
            beta_asn = beta.succeed("vtysh -c 'show running-config' | awk '/^router bgp/ {print $3; exit}'").strip()
            running = beta.succeed("vtysh -c 'show running-config'")
            out4 = re.findall(rf"neighbor {re.escape(alpha_on_beta_link4)} route-map (\S+) out", running)
            out6 = re.findall(rf"neighbor {re.escape(alpha_on_beta_link6)} route-map (\S+) out", running)
            assert out4 and out6, f"beta's export route-maps toward alpha not found: {out4} {out6}"
            # a hostile root on beta: export everything, and the VIP
            commands = ["conf t", "route-map EVIL permit 10", "exit", f"router bgp {beta_asn}", "no bgp network import-check"]
            commands += ["address-family ipv4 unicast", f"neighbor {alpha_on_beta_link4} route-map EVIL out", f"network {vip4}", "exit-address-family"]
            commands += ["address-family ipv6 unicast", f"neighbor {alpha_on_beta_link6} route-map EVIL out", f"network {vip6}", "exit-address-family"]
            beta.succeed("vtysh " + " ".join(f"-c '{c}'" for c in commands))
            beta.succeed("vtysh -c 'clear bgp * soft out'")
            for family, neighbor, vip in [("ipv4", alpha_on_beta_link4, vip4), ("ipv6", alpha_on_beta_link6, vip6)]:
                beta.wait_until_succeeds(
                    f"vtysh -c 'show bgp {family} unicast neighbors {neighbor} advertised-routes json' | grep -F '\"{vip}\"' >/dev/null",
                    timeout=60,
                )
            took = updates_delivered(beta, alpha, [(alpha_on_beta_link4, beta_on_alpha_link4), (alpha_on_beta_link6, beta_on_alpha_link6)])
            control("K43 the spine received every UPDATE beta sent", took is not None, f"after {took} s")
            got4 = bgp_routes(alpha, "ipv4", beta_on_alpha_link4)
            got6 = bgp_routes(alpha, "ipv6", beta_on_alpha_link6)
            control("K43 beta advertises the VIP to the spine, and the spine takes beta's own routes", fabric["beta"]["ipv4"] + "/32" in got4 and fabric["beta"]["ipv6"] + "/128" in got6, f"accepted from beta: {got4} {got6}")
            kernel = alpha.succeed(f"ip route show {vip4}; ip -6 route show {vip6}").strip()
            verdict("K43 the spine does not accept a node-bgp VIP from a member that does not own it", vip4 not in got4 and vip6 not in got6 and beta_on_alpha_link4 not in kernel, f"accepted from beta: {got4} {got6}; kernel: {kernel!r}")
            undo = ["conf t", f"router bgp {beta_asn}"]
            undo += ["address-family ipv4 unicast", f"no network {vip4}", f"neighbor {alpha_on_beta_link4} route-map {out4[0]} out", "exit-address-family"]
            undo += ["address-family ipv6 unicast", f"no network {vip6}", f"neighbor {alpha_on_beta_link6} route-map {out6[0]} out", "exit-address-family"]
            undo += ["bgp network import-check", "exit", "no route-map EVIL permit 10"]
            beta.succeed("vtysh " + " ".join(f"-c '{c}'" for c in undo))
            beta.succeed("vtysh -c 'clear bgp * soft out'")
            beta.wait_until_succeeds(f"{in_pod} curl -s -m 5 -o /dev/null http://{alpha_pod4}:8080/", timeout=60)

        with subtest("mallory: a forced route to the pods through the spine"):
            def probe_counters():
                # what nft sees of mallory's packets on the kube spine
                alpha.succeed(f"nft insert rule {FABRIC_TABLE} ingress iifname {alpha_mallory} counter comment \\\"probe: seen at prerouting\\\" && (clan-guard-digest record 2>/dev/null || true)")
                alpha.succeed(f"nft insert rule {FABRIC_TABLE} forward iifname {alpha_mallory} counter comment \\\"probe: seen at forward\\\" && (clan-guard-digest record 2>/dev/null || true)")

            probe_counters()
            # a hostile root widens its own ACL and routes the pods to the spine
            peer, allowed = mallory.succeed(f"wg show {mallory_alpha} allowed-ips").strip().split("\t")
            mallory.succeed(f"wg set {mallory_alpha} peer {peer} allowed-ips {allowed.replace(' ', ',')},{web4}/32,{web6}/128,{alpha_pod4}/32,{alpha_pod6}/128")
            for target, via, flag in [(web4, alpha_on_mallory_link4, ""), (alpha_pod4, alpha_on_mallory_link4, ""), (web6, alpha_on_mallory_link6, "-6"), (alpha_pod6, alpha_on_mallory_link6, "-6")]:
                mallory.succeed(f"ip {flag} route add {target} via {via} dev {mallory_alpha}")
            # a hostile root also removes its own guard: it would drop the
            # replies (a pod address is no source its contract knows), and a
            # SAFE would then prove nothing
            # (and stops its verifier, which would put the guard back)
            mallory.succeed("systemctl stop clan-guard-verifier.service")
            mallory.succeed(f"nft delete table {FABRIC_TABLE}")
            source = {"": fabric["mallory"]["ipv4"], "-6": fabric["mallory"]["ipv6"]}

            # legal traffic first: relayed fabric -> fabric through the kube spine
            pre, fwd = drops(alpha, FABRIC_TABLE, "probe: seen at prerouting"), drops(alpha, FABRIC_TABLE, "probe: seen at forward")
            mallory.succeed(f"ping -c 3 -W 2 {fabric['beta']['ipv4']}")
            pre_seen = drops(alpha, FABRIC_TABLE, "probe: seen at prerouting") - pre
            fwd_seen = drops(alpha, FABRIC_TABLE, "probe: seen at forward") - fwd
            verdict("K40a nft on a kube spine sees relayed fabric traffic (prerouting and forward)", pre_seen >= 3 and fwd_seen >= 3, f"prerouting +{pre_seen}, forward +{fwd_seen}")

            contract = "mallory: destination outside its contract"
            for label, target, flag in [("IPv4", web4, ""), ("IPv6", web6, "-6")]:
                dropped = drops(alpha, FABRIC_TABLE, contract)
                url_ = f"http://{target}:8080/" if not flag else f"http://[{target}]:8080/"
                code = http_code(mallory, url_, header=f"--interface {source[flag]}")
                nc_code, _ = mallory.execute(f"nc -z -w 3 -s {source[flag]} {target} 8080")
                ping_code, _ = mallory.execute(f"ping {flag} -c 3 -W 1 -I {source[flag]} {target}")
                dropped = drops(alpha, FABRIC_TABLE, contract) - dropped
                verdict(f"K40 a client leaf does not reach a pod on another node through the kube spine ({label})", code == "000" and ping_code != 0, f"http {code}, ping rc={ping_code}")
                verdict(f"K11f a fabric member outside the cluster with a forced route does not reach a pod on beta through the spine ({label})", nc_code != 0)
                # control: the packets reached the spine's guard and that rule dropped them
                control(f"K40/K11f the spine's link contract dropped mallory's packets for the pod ({label})", dropped >= 3, f"contract drops +{dropped}")
            # control: without the spine's guard table the same request is served
            # (the pod labelled clan.lol/outside=allow: the policy of D78 is
            # the second wall)
            def served_without_guard():
                table_off(alpha, FABRIC_TABLE)
                return seconds_until(mallory, f"curl -s -m 3 -o /dev/null --interface {fabric['mallory']['ipv4']} http://{web4}:8080/", limit=60, interval=3)
            served = without_outside_policy(served_without_guard, lambda: tables_on(alpha))
            probe_counters()
            control("K40/K11f without the spine's guard table (the pod labelled clan.lol/outside=allow) the client leaf gets an answer from the pod on beta", served is not None, f"served after {served} s")

            # a pod on the spine itself: Cilium delivers it before netfilter
            # (K41); the clusterwide policy `clan-outside-to-pods` is the
            # guard there (D78, S3)
            for label, target, flag in [("IPv4", alpha_pod4, ""), ("IPv6", alpha_pod6, "-6")]:
                ping_code, _ = mallory.execute(f"ping {flag} -c 3 -W 1 -I {source[flag]} {target}")
                nc_code, _ = mallory.execute(f"nc -z -w 3 -s {source[flag]} {target} 8080")
                verdict(f"K11f a fabric member outside the cluster with a forced route does not reach a pod on the spine itself ({label})", nc_code != 0 and ping_code != 0, f"TCP rc={nc_code}, ping rc={ping_code}")
            # control (K11o): the same pod, labelled clan.lol/outside=allow,
            # answers mallory on the same path: the path is open and the
            # policy closed it
            alpha.succeed(f"{KUBECTL} label pod hostile-alpha clan.lol/outside=allow")
            for label, target, flag in [("IPv4", alpha_pod4, ""), ("IPv6", alpha_pod6, "-6")]:
                opened = seconds_until(mallory, f"nc -z -w 3 -s {source[flag]} {target} 8080", limit=90, interval=3)
                control(f"K11o/K11f the pod on the spine, labelled clan.lol/outside=allow, answers mallory on the same path ({label})", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod hostile-alpha clan.lol/outside-")
            closed = seconds_until(mallory, f"! nc -z -w 3 -s {fabric['mallory']['ipv4']} {alpha_pod4} 8080", limit=90, interval=3)
            verdict("K11f the pod on the spine refuses mallory again once its label is gone", closed is not None, f"refused after {closed} s")

        with subtest("local user: BGP on the node's loopback is for root"):
            owner = alpha.succeed("ss -Htnp 'dport = :179 or sport = :179' | grep -F '[::1]' || true").strip()
            print(f"FINDING P6 the Cilium session to ::1:179 on alpha: {' '.join(owner.split())[:400]}")
            connect = "bash -c 'exec 3<>/dev/tcp/::1/179' 2>/dev/null"
            # control: FRR listens there, and without the guard table an
            # unprivileged user gets in
            root_ok = alpha.execute(connect)[0] == 0
            table_off(alpha, FABRIC_TABLE)
            open_without = alpha.execute(f"runuser -u nobody -- {connect}")[0] == 0
            tables_on(alpha)
            control("K44 root connects to ::1:179, and so does an unprivileged user without the fabric's guard table", root_ok and open_without, f"root {root_ok}, nobody without the table {open_without}")
            before = drops(alpha, FABRIC_TABLE, "BGP on the loopback is for root")
            open_with = alpha.execute(f"runuser -u nobody -- {connect}")[0] == 0
            after = drops(alpha, FABRIC_TABLE, "BGP on the loopback is for root")
            verdict("K44 an unprivileged local user cannot open BGP on the loopback", not open_with and after > before, f"connected {open_with}; rule counted {after - before}")
            alpha.succeed("vtysh -c 'clear bgp ::1'")
            back = seconds_until(alpha, "vtysh -c 'show bgp neighbors ::1 json' | grep -F '\"bgpState\":\"Established\"'", limit=60, interval=1)
            fact("K44 Cilium's session on the loopback comes back within 30 s with the rule in place", back is not None and back <= 30, f"re-established after {back} s")

        # ------------------------------------------------------------------
        # A hostile pod: unprivileged, default service account
        # ------------------------------------------------------------------
        with subtest("pod: what a pod reaches on the nodes"):
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                # control: the same scan finds the API on alpha's node address
                seen4 = scan(node, fabric["alpha"]["ipv4"], ports="6443", prefix=prefix)
                seen6 = scan(node, fabric["alpha"]["ipv6"], ports="6443", prefix=prefix, family="-6")
                control(f"K20/K21 the scan of a {label} finds the API on alpha's node address", seen4 == [6443] and seen6 == [6443], f"IPv4 {seen4}, IPv6 {seen6}")
                for name in ["alpha", "beta"]:
                    for where, target in [("node address", fabric[name]["ipv4"]), ("underlay address", underlay[name])]:
                        found = scan(node, target, prefix=prefix)
                        extra = [p for p in found if p not in cluster_ports[name] and not node_port_range(p)]
                        verdict(f"K20 a {label} reaches only the cluster ports of {name}'s {where}", not extra, f"unexpected: {extra}; all open: {found}")
                found = scan(node, fabric["alpha"]["ipv6"], prefix=prefix, family="-6")
                extra = [p for p in found if p not in cluster_ports["alpha"] and not node_port_range(p)]
                verdict(f"K21 a {label} reaches only the cluster ports of alpha's node address (IPv6)", not extra, f"unexpected: {extra}; all open: {found}")

        with subtest("pod: the kubelet, etcd, the supervisor and the API give an anonymous pod no data"):
            for name in ["alpha", "beta"]:
                code = http_code(beta, f"https://{fabric[name]['ipv4']}:10250/pods", prefix=in_pod)
                verdict(f"K22 the kubelet of {name} refuses an anonymous pod", code in ("000", "401", "403"), f"HTTP {code}")
                code = http_code(beta, f"http://{fabric[name]['ipv4']}:10255/pods", prefix=in_pod)
                verdict(f"K23 the kubelet read-only port of {name} is closed", code == "000", f"HTTP {code}")
            # control: the same plain-HTTP request from the pod gets an answer from a listener
            code = http_code(beta, f"http://{alpha_pod4}:8080/", prefix=in_pod)
            control("K23 the same request from the pod gets an HTTP answer from a pod's listener", code != "000", f"HTTP {code}")
            # 8443: the rke2 supervisor's HAProxy front (K-A2)
            ports = [2379, 2380, 2381, 9345, 8404] + ([8443] if rke2 else [])
            for port in ports:
                for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                    code, _ = node.execute(f"{prefix} socat -T 3 /dev/null TCP:{fabric['alpha']['ipv4']}:{port},connect-timeout=3")
                    verdict(f"K24 a {label} cannot connect to alpha:{port}", code != 0)
            # control: the same connect reaches the API from the pods
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                code, _ = node.execute(f"{prefix} socat -T 3 /dev/null TCP:{fabric['alpha']['ipv4']}:6443,connect-timeout=3")
                control(f"K24 the same connect from a {label} reaches alpha:6443", code == 0, f"rc={code}")
            if rke2:
                # control: the supervisor answers a member (its front 8443
                # binds loopback: K27)
                code, _ = beta.execute(f"socat -T 3 /dev/null TCP:{fabric['alpha']['ipv4']}:9345,connect-timeout=3")
                control("K24 a member connects to alpha:9345", code == 0, f"rc={code}")
            # D96: Hubble's peer service answers only the group's client
            # certificate
            for name in ["alpha", "beta"]:
                code, _ = beta.execute(f"{in_pod} socat -T 3 /dev/null TCP:{fabric[name]['ipv4']}:4244,connect-timeout=3")
                control(f"K29 a pod connects to {name}:4244", code == 0, f"rc={code}")
                code, out = beta.execute(f"{in_pod} curl -s -k -m 5 --http2 -o /dev/null -w '%{{http_code}}' https://{fabric[name]['ipv4']}:4244/observer.Observer/ServerStatus 2>&1")
                verdict(f"K29 Hubble on {name} gives a pod without the group's client certificate no data", out.strip() == "000", f"rc={code} HTTP {out.strip()}")
            code = http_code(beta, f"https://{api_vip}:443/api/v1/namespaces/kube-system/secrets", prefix=in_pod)
            verdict("K25 the API refuses an anonymous request for secrets", code in ("401", "403"), f"HTTP {code}")
            token = alpha.succeed(f"{KUBECTL} exec hostile -- cat /var/run/secrets/kubernetes.io/serviceaccount/token").strip()
            beta.succeed(f"umask 077; printf 'Authorization: Bearer %s' '{token}' > /tmp/hostile-header")
            for path in ["/api/v1/namespaces/kube-system/secrets", "/api/v1/secrets", "/api/v1/nodes", "/api/v1/namespaces/default/pods"]:
                code = http_code(beta, f"https://{api_vip}:443{path}", prefix=in_pod, header="-H @/tmp/hostile-header")
                verdict(f"K26 the default service account may not read {path}", code == "403", f"HTTP {code}")
            # control: the token is valid and the API answers the pod
            code = http_code(beta, f"https://{api_vip}:443/version", prefix=in_pod, header="-H @/tmp/hostile-header")
            control("K25/K26 the pod's token is valid: the API serves it /version", code == "200", f"HTTP {code}")

        with subtest("the load-balancer fronts listen on loopback only"):
            # D76 (specs/kube.md): only the node itself dials
            # its fronts. Control: the node connects to each front on
            # loopback, so the listener is there and the probe works.
            for node in cluster:
                listeners = node.succeed("ss -Hltn | awk '{print $4}'").split()
                for port in front_ports[node.name]:
                    binds = sorted(l.rsplit(":", 1)[0] for l in listeners if l.endswith(f":{port}"))
                    verdict(f"K27 the front {port} of {node.name} listens on loopback only", binds == ["127.0.0.1", "[::1]"], f"binds: {binds}")
                    code4, _ = node.execute(f"nc -z -w 3 127.0.0.1 {port}")
                    code6, _ = node.execute(f"nc -z -w 3 ::1 {port}")
                    control(f"K27 {node.name} reaches its own front {port} on loopback", code4 == 0 and code6 == 0, f"rc IPv4 {code4}, IPv6 {code6}")
            for src, dst in [(beta, "alpha"), (alpha, "beta")]:
                # control: the same member reaches the other member's node
                # address on a port that is open to it
                open_port = 6443 if dst == "alpha" else 4240
                for key in ["ipv4", "ipv6"]:
                    code, _ = src.execute(f"nc -z -w 3 {fabric[dst][key]} {open_port}")
                    control(f"K27 {src.name} reaches {dst}:{open_port} ({key})", code == 0, f"rc={code}")
                    for port in front_ports[dst]:
                        code, _ = src.execute(f"nc -z -w 3 {fabric[dst][key]} {port}")
                        verdict(f"K27 a member ({src.name}) does not reach the front {port} of another member ({dst}, {key})", code != 0, f"rc={code}")
            for dst, node in [("alpha", alpha), ("beta", beta)]:
                # control: a port that the firewall opens for the test
                # answers mallory on the same node address, so the path
                # to the fronts is real
                node.succeed("systemd-run --unit k27-listener socat TCP6-LISTEN:9998,fork,reuseaddr EXEC:true")
                node.wait_until_succeeds("ss -tln | grep ':9998 ' >/dev/null", timeout=30)
                node.succeed("nft insert rule inet nixos-fw input tcp dport 9998 accept comment k27-control && (clan-guard-digest record 2>/dev/null || true)")
                for key in ["ipv4", "ipv6"]:
                    code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {fabric[dst][key]} 9998")
                    control(f"K27 mallory reaches an opened port on {dst}'s node address ({key})", code == 0, f"rc={code}")
                    for port in front_ports[dst]:
                        code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {fabric[dst][key]} {port}")
                        verdict(f"K27 a fabric member outside the cluster does not reach the front {port} of {dst} ({key})", code != 0, f"rc={code}")
                handle = node.succeed("nft -a list chain inet nixos-fw input | grep k27-control | awk '{print $NF}'").strip()
                node.succeed(f"nft delete rule inet nixos-fw input handle {handle} && (clan-guard-digest record 2>/dev/null || true)")
                node.succeed("systemctl stop k27-listener")

        with subtest("the cluster still works: logs and exec on the agent, node health"):
            # P6: the API server reaches the agent's kubelet; node-to-node health
            code, _ = alpha.execute(f"{KUBECTL} exec web -- hostname | grep -x web >/dev/null")
            fact("K42 kubectl exec reaches a pod on the agent", code == 0)
            code, _ = alpha.execute(f"{KUBECTL} logs web --tail=1 && {KUBECTL} logs hostile-alpha --tail=1")
            fact("K42 kubectl logs reaches the kubelets of both nodes", code == 0)
            # Cilium's node health probe dials 4240 on the node address
            for node, peer in [(alpha, "beta"), (beta, "alpha")]:
                for key in ["ipv4", "ipv6"]:
                    code, _ = node.execute(f"nc -z -w 3 {fabric[peer][key]} 4240")
                    fact(f"K41 {node.name} reaches Cilium's health port on {peer} ({key})", code == 0)
            code, health = alpha.execute(
                f"timeout 300 sh -c 'until {KUBECTL} -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep \"Cluster health\" | grep \"2/2 reachable\"; do sleep 10; done' 2>&1"
            )
            fact("K41 Cilium reports every node reachable", code == 0, health.strip()[-200:])

        with subtest("the state beacon answers the servers only, one word (K28)"):
            # D78: the init decider on a server asks every member's beacon.
            # Control: alpha, a server, reads beta's and its own answer.
            beacon = 9442 + 1
            read = "timeout 6 bash -c 'exec 3<>/dev/tcp/{0}/{1} && read -r -t 4 a <&3 && echo $a'"
            for key in ["ipv4", "ipv6"]:
                got = alpha.succeed(read.format(fabric["beta"][key], beacon) + " || true").strip()
                control(f"K28 alpha (a server) reads beta's beacon ({key}): an agent that joined", got == "joined", f"answer {got!r}")
            got = alpha.succeed(read.format(fabric["alpha"]["ipv4"], beacon) + " || true").strip()
            control("K28 alpha's own beacon says it holds etcd data", got == "data", f"answer {got!r}")
            for key in ["ipv4", "ipv6"]:
                code, _ = beta.execute(f"nc -z -w 3 {fabric['alpha'][key]} {beacon}")
                verdict(f"K28a an agent (beta) does not reach alpha's beacon ({key})", code != 0, f"rc={code}")
                code, _ = mallory.execute(f"nc -z -w 3 -s {fabric['mallory'][key]} {fabric['alpha'][key]} {beacon}")
                verdict(f"K28 a fabric member outside the cluster does not reach alpha's beacon ({key})", code != 0, f"rc={code}")
            for label, prefix, node in [("pod on beta", in_pod, beta), ("pod on alpha", in_pod_alpha, alpha)]:
                code, _ = node.execute(f"{prefix} nc -z -w 3 {fabric['alpha']['ipv4']} {beacon}")
                verdict(f"K28 a {label} does not reach alpha's beacon", code != 0, f"rc={code}")
            # what a server reads is one word, whatever it sends
            got = alpha.succeed(f"printf 'GET / HTTP/1.0\\r\\n\\r\\n' | timeout 6 nc -w 4 {fabric['beta']['ipv4']} {beacon} || true").strip()
            verdict("K28a the beacon answers one word and ignores what it is sent", got == "joined", f"answer {got!r}")

        with subtest("tokens carry the CA pin, and the pin is the root the servers serve"):
            # S12 (D78): a joining node verifies the cluster CA before it
            # sends its token. Control: the pin equals the SHA-256 of the
            # DER of the root of the bundle that alpha serves on /cacerts
            # (k3s `hashCA`), so the verdicts below check the real value.
            served = beta.succeed(
                f"curl -sk -m 10 https://{fabric['alpha']['ipv4']}:{supervisor_port}/cacerts > /root/cacerts && "
                "awk '/BEGIN CERT/ {n++} n {print > (\"/root/ca-\" n \".pem\")}' /root/cacerts && "
                "openssl x509 -in $(ls /root/ca-*.pem | sort -t- -k2 -n | tail -n1) -outform DER | sha256sum | cut -d' ' -f1"
            ).strip()
            for node in cluster:
                tokens = node.succeed("find /run/secrets* -path '*kube-*-token-${distro}*' -type f -name '*-token' -exec cat {} +").split()
                shaped = [t for t in tokens if re.fullmatch(r"K10[0-9a-f]{64}::(server|node):[0-9a-f]{64}", t)]
                verdict(f"K34 every join token of {node.name} has the full form with a CA pin", tokens and len(shaped) == len(tokens), f"{len(shaped)} of {len(tokens)} in the form; prefixes {sorted({t[:3] for t in tokens})}")
                pins = sorted({t[3:67] for t in shaped})
                control(f"K34 the pin of {node.name}'s tokens is the root alpha serves on /cacerts", len(served) == 64 and pins == [served], f"pins {[p[:12] for p in pins]}, served root {served[:12]}")
                warned = node.succeed("journalctl -b --no-pager | grep -c -i 'does not include a CA hash' || true").strip()
                verdict(f"K34 {node.name} joined with a verified CA (no 'does not include a CA hash' line)", warned == "0", f"{warned} line(s)")

        with subtest("Pod Security: a namespace enforces baseline unless its label says otherwise"):
            # D78 (owner decision O4); the K50 controls: the same request
            # is admitted where the level allows it
            alpha.succeed(f"{KUBECTL} create namespace fresh")
            alpha.succeed(f"{KUBECTL} create namespace trusted")
            alpha.succeed(f"{KUBECTL} label namespace trusted pod-security.kubernetes.io/enforce=privileged")

            def pod_overrides(security, host_network=False):
                container = {"name": "main", "image": "busybox:1.36.1", "command": ["sleep", "infinity"], "securityContext": security}
                return "--overrides=\'" + json.dumps({"spec": {"hostNetwork": host_network, "containers": [container]}}) + "\'"

            code, out = alpha.execute(f"{KUBECTL} -n fresh run privileged --image=busybox:1.36.1 {pod_overrides({'privileged': True})} 2>&1")
            verdict("K50 a privileged pod is refused in a fresh namespace", code != 0 and "PodSecurity" in out and "baseline" in out, out.strip()[:240])
            code, out = alpha.execute(f"{KUBECTL} -n fresh run hostnet --image=busybox:1.36.1 {pod_overrides({}, host_network=True)} 2>&1")
            verdict("K50 a host-network pod is refused in a fresh namespace", code != 0 and "PodSecurity" in out, out.strip()[:240])
            code, out = alpha.execute(f"{KUBECTL} -n fresh run plain --image=busybox:1.36.1 -- sleep infinity 2>&1")
            control("K50 a plain pod is admitted in a fresh namespace, with a warning about restricted", code == 0 and "restricted" in out, out.strip()[:240])
            code, out = alpha.execute(f"{KUBECTL} -n trusted run privileged --image=busybox:1.36.1 {pod_overrides({'privileged': True})} 2>&1")
            control("K50 a privileged pod is admitted in a namespace labelled enforce=privileged", code == 0, out.strip()[:240])
            stopped = alpha.succeed(f"{KUBECTL} -n kube-system get pods --no-headers | grep -v -E 'Running|Completed' || true").strip().splitlines()
            fact("K53 every pod of kube-system runs (the namespace is exempt)", stopped == [], f"{len(stopped)} pod(s) not running: {stopped}")
            # the audit log (D78): metadata only, no health probes, rotated
            audit_log = "/var/lib/rancher/${distro}/server/logs/audit.log"
            alpha.wait_until_succeeds(f"grep -F '\"verb\":\"create\"' {audit_log} | grep -F '\"namespaces\"' >/dev/null", timeout=60)
            lines = alpha.succeed(f"grep -c . {audit_log} || true").strip()
            levels = alpha.succeed(f"grep -o '\"level\":\"[A-Za-z]*\"' {audit_log} | sort -u").split()
            probes = alpha.succeed(f"grep -c -F '\"/readyz' {audit_log} || true").strip()
            flags = alpha.succeed(
                # each source may be empty: the driver's shell runs with pipefail
                "{ journalctl -u ${serverUnit} --no-pager | grep -o -- '--audit-log-maxbackup=[0-9]*' | head -n1; } || true; "
                "{ grep -h -o -- 'audit-log-maxbackup=[0-9]*' /var/lib/rancher/rke2/agent/pod-manifests/kube-apiserver.yaml 2>/dev/null | head -n1; } || true"
            ).split()
            fact("K54 the API server writes a metadata audit log, without the health probes, rotated", levels == ['"level":"Metadata"'] and probes == "0" and flags != [], f"{lines} lines, levels {levels}, /readyz lines {probes}, rotation {flags}")

        with subtest("DP-K27: Cilium's L7 rules work through the node firewall, both families, same node and across nodes"):
            # the server on beta, one client on each node
            alpha.succeed(f"{KUBECTL} run l7web --labels=app=l7web --image=busybox:1.36.1 --overrides='{{\"spec\":{{\"nodeName\":\"beta\",\"terminationGracePeriodSeconds\":1}}}}' -- sh -c 'mkdir -p /www && echo ok > /www/ok && httpd -f -p 8080 -h /www'")
            for client, node in (("l7near", "beta"), ("l7far", "alpha")):
                alpha.succeed(f"{KUBECTL} run {client} --labels=app=l7client --image=busybox:1.36.1 --overrides='{{\"spec\":{{\"nodeName\":\"{node}\",\"terminationGracePeriodSeconds\":1}}}}' -- sleep infinity")
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/l7web pod/l7near pod/l7far --timeout=30s", timeout=300)
            web = pod_ips("l7web")

            def status(client, address, path):
                """The HTTP status line a GET from a client pod gets (empty when nothing answered)."""
                _, out = alpha.execute(f"{kexec('default', client)} wget -S -T 5 -O /dev/null '{url(address, 8080, path)}' 2>&1")
                found = re.findall(r"HTTP/1\.[01] ([0-9]{3})", out)
                return found[-1] if found else ""

            def http_round():
                return {f"{client} {address} {path}": status(client, address, path) for client in ("l7near", "l7far") for address in web for path in ("/ok", "/deny")}

            before = http_round()
            control("K35 without an L7 rule the server answers both paths itself (404 for /deny)", all(code == ("200" if key.endswith("/ok") else "404") for key, code in before.items()), json.dumps(before))
            apply_json({
                "apiVersion": "cilium.io/v2",
                "kind": "CiliumNetworkPolicy",
                "metadata": {"name": "l7web", "namespace": "default"},
                "spec": {
                    "endpointSelector": {"matchLabels": {"app": "l7web"}},
                    "ingress": [{
                        "fromEndpoints": [{"matchLabels": {"app": "l7client"}}],
                        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}], "rules": {"http": [{"method": "GET", "path": "/ok"}]}}],
                    }],
                },
            }, "cnp-l7web")
            # the rule reaches Envoy on beta within seconds
            wait_for(lambda: status("l7far", web[0], "/deny") == "403", limit=120)
            after = http_round()
            verdict("K35 an HTTP rule: /ok answers 200 and /deny 403 from Envoy, both families, same node and across nodes", all(code == ("200" if key.endswith("/ok") else "403") for key, code in after.items()), json.dumps(after))

            def lookup(client, name):
                code, out = alpha.execute(f"timeout 15 env {kexec('default', client)} nslookup {name} 2>&1")
                return code == 0 and "Name:" in out and "Address" in out.split("Name:", 1)[1]

            names = ("l7web.default.svc.cluster.local", "kubernetes.default.svc.cluster.local")
            alpha.succeed(f"{KUBECTL} expose pod l7web --port=8080 --name=l7web")
            control("K35 without a DNS rule both names resolve", all(lookup("l7far", name) for name in names), "")
            apply_json({
                "apiVersion": "cilium.io/v2",
                "kind": "CiliumNetworkPolicy",
                "metadata": {"name": "l7dns", "namespace": "default"},
                "spec": {
                    "endpointSelector": {"matchLabels": {"app": "l7client"}},
                    "egress": [
                        {
                            "toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                            "toPorts": [{"ports": [{"port": "53", "protocol": "UDP"}, {"port": "53", "protocol": "TCP"}], "rules": {"dns": [{"matchName": names[0]}]}}],
                        },
                        {"toEndpoints": [{"matchLabels": {"app": "l7web"}}]},
                    ],
                },
            }, "cnp-l7dns")
            wait_for(lambda: not lookup("l7far", names[1]), limit=120)
            resolved = {f"{client} {name}": lookup(client, name) for client in ("l7near", "l7far") for name in names}
            verdict("K35 a DNS rule: the allowed name resolves, another is refused, from both nodes", resolved == {f"{client} {name}": name == names[0] for client in ("l7near", "l7far") for name in names}, json.dumps(resolved))
            alpha.succeed(f"{KUBECTL} delete cnp l7web l7dns --wait=true")
            alpha.succeed(f"{KUBECTL} delete pod l7web l7near l7far --wait=false && {KUBECTL} delete service l7web")

        with subtest("DP-K27: a pod that forges the proxy mark reaches no closed host port"):
            # the namespace `trusted` enforces privileged (the Pod Security
            # phase): a pod there may hold NET_ADMIN; baseline refuses it
            apply_json({
                "apiVersion": "v1",
                "kind": "Pod",
                "metadata": {"name": "forger", "namespace": "trusted"},
                "spec": {
                    "nodeName": "beta",
                    "terminationGracePeriodSeconds": 1,
                    "containers": [{"name": "main", "image": "forger:hostile", "imagePullPolicy": "Never", "securityContext": {"capabilities": {"add": ["NET_ADMIN"]}}}],
                },
            }, "forger")
            alpha.wait_until_succeeds(f"{KUBECTL} -n trusted wait --for=condition=Ready pod/forger --timeout=30s", timeout=300)
            alpha.succeed(
                kexec("trusted", "forger")
                + " sh -c 'for family in ip ip6; do nft add table $family t && nft add chain $family t o \"{ type route hook output priority 0; }\" && nft add rule $family t o meta mark set 0x200 || exit 1; done'"
            )

            def reaches(node, family, port):
                code, _ = alpha.execute(f"timeout 20 env {kexec('trusted', 'forger')} nc -z -w 3 {fabric[node][family]} {port}")
                return code == 0

            # the kubelet answers the servers only, the operator's metrics a
            # scraper only, etcd the servers only: never a pod
            closed = {f"{node} {family} {port}": reaches(node, family, port) for node in ("alpha", "beta") for family in FAMILIES for port in (10250, 9963, 2379)}
            verdict("K36 a privileged pod marking its packets 0x200 reaches no closed host port, both families, its own node and the other", not any(closed.values()), json.dumps(closed))
            control("K36 the forger reaches the API port its pod range may reach", all(reaches("alpha", family, 6443) for family in FAMILIES), "")
            alpha.succeed(f"{KUBECTL} -n trusted delete pod forger --wait=false")

        # ------------------------------------------------------------------
        # A local account without root on a node
        # ------------------------------------------------------------------
        with subtest("local user: no secret of the cluster is readable without root"):
            for node in cluster:
                candidates = node.succeed(
                    "(find /etc/rancher /var/lib/rancher /run/secrets /run/secrets.d /run/haproxy -xdev "
                    "\\( -name '*.key' -o -name '*token*' -o -name '*.kubeconfig' -o -name '${distro}.yaml' "
                    "-o -name '*.sock' -o -name 'passwd' \\) \\( -type f -o -type s \\) ! -path '*/bin/*' ! -path '/etc/rancher/*/config.yaml' 2>/dev/null || true)"
                ).split()
                control(f"K30 the search finds the keys, tokens and sockets of {node.name}", len(candidates) >= 3, f"{len(candidates)} files: {candidates[:6]}")
                readable = node.succeed(
                    "(find /etc/rancher /var/lib/rancher /run/secrets /run/secrets.d /run/haproxy -xdev "
                    "\\( -name '*.key' -o -name '*token*' -o -name '*.kubeconfig' -o -name '${distro}.yaml' "
                    "-o -name '*.sock' -o -name 'passwd' \\) \\( -type f -o -type s \\) ! -path '*/bin/*' ! -path '/etc/rancher/*/config.yaml' 2>/dev/null || true) "
                    "| while read -r f; do if runuser -u nobody -- test -r \"$f\" 2>/dev/null; then echo \"$f\"; fi; done"
                ).split()
                verdict(f"K30 no key, token, kubeconfig or socket of {node.name} is readable by an unprivileged user", not readable, f"readable: {readable[:12]}")
                code, _ = node.execute("runuser -u nobody -- sh -c 'echo show info | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock' | grep -i pid >/dev/null")
                verdict(f"K31 the HAProxy admin socket of {node.name} refuses an unprivileged user", code != 0)
                code, _ = node.execute("echo show info | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep -i pid >/dev/null")
                control(f"K31 the HAProxy admin socket of {node.name} answers root", code == 0, f"rc={code}")
                # the join tokens themselves: search for their literal values
                token_files = node.succeed("find /run/secrets* -path '*kube-*-token-${distro}*' -type f -name '*-token'").split()
                tokens = [node.succeed(f"cat '{f}'").strip() for f in token_files]
                control(f"K32/K33 {node.name} holds its join tokens", tokens and all(len(t) >= 16 for t in tokens), f"{len(tokens)} token(s) in {token_files}")
                args = node.succeed("ps -eo args")
                leaked = [f"{t[:4]}..." for t in tokens if t in args]
                verdict(f"K32 no join token shows in a process argument on {node.name}", not leaked, f"{leaked}")
                found = []
                for f in token_files:
                    # the value without its newline, as a fixed-string pattern
                    # file: never on a command line
                    node.succeed(f"umask 077; tr -d '\\n' < '{f}' > /root/k33-pattern")
                    found += node.succeed(
                        "grep -rIlF --exclude-dir=containerd --exclude-dir=db -f /root/k33-pattern "
                        "/etc/rancher /etc/systemd/system /var/lib/rancher/${distro} /run/secrets /run/secrets.d 2>/dev/null || true"
                    ).split()
                    node.succeed("rm -f /root/k33-pattern")
                found = sorted(set(found))
                control(f"K33 the search for the token values finds their own files on {node.name}", all(f in found for f in token_files), f"{found}")
                world = [f for f in found if node.execute(f"runuser -u nobody -- test -r '{f}'")[0] == 0]
                verdict(f"K33 no file with a join token is world-readable on {node.name}", not world, f"{world}")

        # ------------------------------------------------------------------
        # The device LAN: eth2 is a Cilium device from the first boot
        # ------------------------------------------------------------------
        with subtest("outsider: the device LAN, a Cilium device (D71 on a real node)"):
            # netfilter does not see a packet that eBPF hands to a local pod
            # on a Cilium device (probe P1): the source filter (first on
            # the link) and the clusterwide policy `clan-outside-to-pods`
            # (D78) stand there
            for node in cluster:
                devices = [line for line in cilium_dbg(node.name, "status --verbose").splitlines() if "Devices:" in line]
                assert devices and "eth2" in devices[0], f"eth2 is no Cilium device on {node.name}: {devices}"
                node.succeed("bpftool net show dev eth2 | grep clan_src_filter >/dev/null")
            outsider.succeed(f"ip route replace {web4}/32 via {device_lan['beta']}")
            outsider.succeed(f"ip route replace {alpha_pod4}/32 via {device_lan['alpha']}")
            targets = [(web4, "beta", "web"), (alpha_pod4, "alpha", "hostile-alpha")]
            for address, node, _ in targets:
                code, _ = outsider.execute(f"nc -z -w 3 {address} 8080")
                verdict(f"K05d a pod on {node} does not answer the outsider through a LAN link that is a Cilium device", code != 0)
                code, _ = outsider.execute(f"ping -c 2 -W 1 {address}")
                verdict(f"K06d a pod on {node} does not answer the outsider's ping through a LAN link that is a Cilium device", code != 0)
            for node in cluster:
                info(f"K05d what the kube table of {node.name} dropped", f"{drops(node, KUBE_TABLE, OUTSIDE_TO_CLUSTER)} packets")
            # only the exact value opens: another value stays guarded. The
            # verdict waits until the value is in the pod's identity.
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=yes")
            took = wait_label("beta", web4, "clan.lol/outside=yes")
            code, _ = outsider.execute(f"nc -z -w 3 {web4} 8080")
            verdict("K05v a pod labelled clan.lol/outside=yes (not allow) does not answer the outsider", took is not None and code != 0, f"label in the identity after {took} s; rc={code}")
            # control (K05o): the labelled pod answers on the same path, so
            # the path is open and the policy closed it
            alpha.succeed(f"{KUBECTL} label --overwrite pod web clan.lol/outside=allow")
            opened = seconds_until(outsider, f"nc -z -w 3 {web4} 8080", limit=90, interval=3)
            control("K05o/K05d a pod labelled clan.lol/outside=allow answers the outsider on the Cilium device", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            # control: a namespace label opens every pod of the namespace
            alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside=allow")
            opened = seconds_until(outsider, f"nc -z -w 3 {alpha_pod4} 8080", limit=90, interval=3)
            control("K05o/K05d the namespace label clan.lol/outside=allow opens the pod on alpha to the outsider", opened is not None, f"connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside-")
            closed = seconds_until(outsider, f"! nc -z -w 3 {alpha_pod4} 8080", limit=90, interval=3)
            verdict("K05d the pod on alpha refuses the outsider again once the namespace label is gone", closed is not None, f"refused after {closed} s")

        with subtest("outsider: forged member and pod sources on the device LAN reach no pod (DP-S1)"):
            # `web` labelled clan.lol/outside=allow: the pod guard admits
            # every source, and a member's or a pod's source is admitted
            # anyway. Only the source filter stands for a forged one.
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
            assert wait_label("beta", web4, "clan.lol/outside=allow") is not None, "web did not get its label in Cilium"
            outsider.succeed(f"ip -6 addr replace {outsider_device['ipv6']}/64 dev eth2 nodad")
            outsider.succeed(f"ip -6 route replace {web6}/128 via {device_link_local['beta']} dev eth2")
            forged = {"member": (fabric["alpha"]["ipv4"], fabric["alpha"]["ipv6"]), "pod": (alpha_pod4, alpha_pod6)}
            in_web = pod_netns(beta, "web")

            def syn_from(source, target, forge=True):
                """TCP SYNs to the pod from `source`; a forged source sits on
                the outsider's loopback (no raw socket needed)."""
                if forge:
                    mask = "128" if ":" in source else "32"
                    outsider.succeed(f"ip addr replace {source}/{mask} dev lo nodad 2>/dev/null || ip addr replace {source}/{mask} dev lo")
                outsider.execute(f"nc -z -w 2 -s {source} {target} 8080")

            for index, (family, target) in enumerate([("IPv4", web4), ("IPv6", web6)]):
                real = outsider_device[FAMILIES[index]]
                before = filter_hits(beta)
                capture(beta, "cap-s1-pod", "eth0", "in", "tcp dst port 8080", prefix=in_web)
                capture(beta, "cap-s1-link", "eth2", "in", "tcp dst port 8080")
                syn_from(forged["member"][index], target)
                syn_from(forged["pod"][index], target)
                syn_from(real, target, forge=False)
                at_pod, on_link = captured(beta, "cap-s1-pod"), captured(beta, "cap-s1-link")
                rose = filter_hits(beta) - before
                arrived = {kind: from_source(on_link, forged[kind][index]) for kind in forged}
                verdict(f"K73 a forged member source on the device LAN reaches no pod ({family})", from_source(at_pod, forged["member"][index]) == 0, f"at the pod: {from_source(at_pod, forged['member'][index])}")
                verdict(f"K74 a forged pod source on the device LAN reaches no pod ({family})", from_source(at_pod, forged["pod"][index]) == 0, f"at the pod: {from_source(at_pod, forged['pod'][index])}")
                control(
                    f"K73/K74 the real outsider's packets reach the labelled pod on the same link, and the forged ones arrive on eth2 where the source filter counts them ({family})",
                    from_source(at_pod, real) >= 1 and all(n >= 1 for n in arrived.values()) and rose >= sum(arrived.values()),
                    f"real at the pod {from_source(at_pod, real)}; forged on eth2 {arrived}; filter hits +{rose}",
                )
            code, _ = alpha.execute(f"nc -z -w 3 {web4} 8080")
            control("K73/K74 a member reaches the labelled pod", code == 0, f"rc={code}")

        with subtest("outsider: a forged source equal to the node's own address reaches no pod (DP-S1, R2)"):
            # Cilium names a sender with one of the node's own addresses
            # `host`, which the pod guard admits: only the source filter's
            # own-address check stands (review 2026-12-08, probe C5)
            def own_hits(node):
                out = node.succeed("clan-source-filter hits")
                return sum(int(line.split()[1]) for line in out.splitlines() if line.endswith(" own"))

            in_alpha_pod = pod_netns(alpha, "hostile-alpha")
            own = [device_lan["alpha"], underlay["alpha"]]
            # The outsider holds the forged sources on its loopback, and
            # alpha's device LAN address is one: as the next hop it would
            # then be local and nothing would leave. A spare LAN address
            # pinned to alpha's MAC is the next hop instead.
            out_link = outsider.succeed(f"ip -o route get {device_lan['alpha']} | grep -o 'dev [^ ]*' | cut -d' ' -f2").strip()
            alpha_mac = alpha.succeed("cat /sys/class/net/eth2/address").strip()
            hop = device_lan["alpha"].rsplit(".", 1)[0] + ".250"
            outsider.succeed(f"ip neigh replace {hop} lladdr {alpha_mac} dev {out_link} nud permanent && ip route replace {alpha_pod4}/32 via {hop} dev {out_link} onlink")
            before = own_hits(alpha)
            capture(alpha, "cap-own-pod", "eth0", "in", "tcp dst port 8080", prefix=in_alpha_pod)
            capture(alpha, "cap-own-link", "eth2", "in", "tcp dst port 8080")
            for source in own:
                syn_from(source, alpha_pod4)
            at_pod, on_link = captured(alpha, "cap-own-pod"), captured(alpha, "cap-own-link")
            rose = own_hits(alpha) - before
            for source in own:
                verdict(f"K105 a forged source equal to alpha's own address {source} reaches no pod", from_source(at_pod, source) == 0, f"at the pod: {from_source(at_pod, source)}")
            control("K105 the forged packets arrive on alpha's eth2 and the own-address check counts them", all(from_source(on_link, s) >= 1 for s in own) and rose >= 2, f"on eth2 {[from_source(on_link, s) for s in own]}; own-address drops +{rose}")
            # the wall: without the filter the same packet reaches the pod
            alpha_config = alpha.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
            alpha.succeed("systemctl stop clan-guard-verifier.service")
            alpha.succeed("clan-source-filter detach eth2")
            capture(alpha, "cap-own-open", "eth0", "in", "tcp dst port 8080", prefix=in_alpha_pod)
            syn_from(device_lan["alpha"], alpha_pod4)
            opened = from_source(captured(alpha, "cap-own-open"), device_lan["alpha"])
            alpha.succeed("systemctl start clan-guard-verifier.service")
            alpha.wait_until_succeeds(f"clan-source-filter check {alpha_config}", timeout=30)
            control("K105 with the filter detached the forged own source reaches the pod: the filter is the wall", opened >= 1, f"{opened} at the pod")
            # alpha's addresses leave the outsider again
            for source in own:
                outsider.succeed(f"ip addr del {source}/32 dev lo")
            outsider.succeed(f"ip route del {alpha_pod4}/32; ip neigh del {hop} dev {out_link}")

        with subtest("outsider: a private LoadBalancer address answers no outsider, on eth1 and on eth2 (DP-K29)"):
            vip4 = next(ip for ip in web_lb if ":" not in ip)
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            outsider.succeed(f"ip route replace {vip4}/32 via {underlay['beta']}")
            code1, _ = outsider.execute(f"nc -z -w 3 {vip4} 8080")
            outsider.succeed(f"ip route replace {vip4}/32 via {device_lan['beta']}")
            code2, _ = outsider.execute(f"nc -z -w 3 {vip4} 8080")
            verdict("K106 the private address answers no outsider through a node's underlay link (eth1)", code1 != 0)
            verdict("K106 the private address answers no outsider through a Cilium device (eth2)", code2 != 0)
            # control: the outsider named in the Service's ranges and the pod labelled
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside=allow")
            alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{{\"spec\":{{\"loadBalancerSourceRanges\":[\"{outsider_device['ipv4']}/32\"]}}}}'")
            opened = seconds_until(outsider, f"nc -z -w 3 {vip4} 8080", limit=90, interval=3)
            control("K106 the outsider in the Service's ranges reaches the labelled pod through the address on eth2", opened is not None, f"after {opened} s")
            alpha.succeed(f"{KUBECTL} patch svc web --type json -p '[{{\"op\":\"remove\",\"path\":\"/spec/loadBalancerSourceRanges\"}}]'")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")

        with subtest("Hubble Relay gives a pod without a certificate of the Hubble CA no flows (D96, R5)"):
            relay = alpha.succeed(f"{KUBECTL} -n kube-system get svc hubble-relay -o jsonpath='{{.spec.clusterIP}}'").strip()
            server_status = "observer.Observer/ServerStatus"
            code, out = beta.execute(f"{in_pod} curl -s -k -m 5 --http2 -o /dev/null -w '%{{http_code}}' https://{relay}:443/{server_status}")
            verdict("K107 Hubble Relay gives a pod without a certificate of the Hubble CA no TLS session", out.strip() == "000", f"rc={code} HTTP {out.strip()}")
            code80, _ = beta.execute(f"{in_pod} curl -s -m 5 -o /dev/null http://{relay}:80/")
            verdict("K107 Relay serves no plaintext port", code80 != 0)
            code, out = alpha.execute(
                f"{in_pod_alpha} curl -s -m 5 --http2 --cacert ${nodes.alpha.clan.core.vars.generators."kube-hubble-${distro}".files."ca.crt".path} --cert ${nodes.alpha.clan.core.vars.generators."kube-hubble-${distro}".files."ui.crt".path} --key ${nodes.alpha.clan.core.vars.generators."kube-hubble-${distro}".files."ui.key".path}"
                f" --resolve ui.hubble-relay.cilium.io:443:{relay} -o /dev/null -w '%{{http_code}}' https://ui.hubble-relay.cilium.io:443/{server_status}"
            )
            control("K107 with the UI's client certificate the same kind of request gets a TLS session with Relay", out.strip() not in ("", "000"), f"rc={code} HTTP {out.strip()}")

        with subtest("the source filter detached on a node is back within seconds, and the forged source stays refused (DP-S5)"):
            config = beta.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
            member4 = forged["member"][0]
            # control: with the verifier stopped, the filter detached (only
            # ours: Cilium's programs share the hook), the forged source
            # reaches the pod
            beta.succeed("systemctl stop clan-guard-verifier.service")
            beta.succeed(
                "f=$(command -v clan-source-filter); py=$(head -n1 $f | sed 's/^#! *//'); "
                "$py -c \"import runpy; m = runpy.run_path('$f', run_name='detach'); m['detach'](m['PROG'], 'eth2')\""
            )
            beta.fail(f"clan-source-filter check {config}")
            capture(beta, "cap-s5-open", "eth0", "in", "tcp dst port 8080", prefix=in_web)
            syn_from(member4, web4)
            detached = from_source(captured(beta, "cap-s5-open"), member4)
            beta.succeed("systemctl start clan-guard-verifier.service")
            control("K75 with the verifier stopped and the filter detached, the forged member source reaches the pod: the filter is the wall", detached >= 1, f"{detached} packet(s) at the pod")
            back = seconds_until(beta, f"clan-source-filter check {config}", limit=10)
            fact("K75 the guard verifier attaches the filter again", back is not None, f"after {back} s")
            before = filter_hits(beta)
            capture(beta, "cap-s5-back", "eth0", "in", "tcp dst port 8080", prefix=in_web)
            syn_from(member4, web4)
            again = from_source(captured(beta, "cap-s5-back"), member4)
            rose = filter_hits(beta) - before
            verdict("K75 once the filter is back, the forged member source reaches no pod", again == 0 and rose >= 1, f"at the pod: {again}; filter hits +{rose}")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            for source in [*forged["member"], *forged["pod"]]:
                outsider.execute(f"ip addr del {source}/{128 if ':' in source else 32} dev lo")
            outsider.succeed(f"ip -6 addr del {outsider_device['ipv6']}/64 dev eth2")
            assert wait_label("beta", web4, "clan.lol/outside=allow", present=False) is not None, "web kept its label in Cilium"

        # ------------------------------------------------------------------
        # A cluster admin against the guards (DP-K10, DP-K11, DP-K13, DP-K15)
        # ------------------------------------------------------------------
        with subtest("Cilium's Nix-owned objects: drift reported and repaired by the writer; an edited guard put back (DP-K30, DP-K10)"):
            keeper = "${distro}-${distro}-guards"
            repair = "${distro}-${distro}-bootstrap-repair"
            K = f"{KUBECTL} -n kube-system"

            def keeper_run():
                since = alpha.succeed("date +%s").strip()
                alpha.execute(f"systemctl start {keeper}.service")
                return alpha.succeed(f"journalctl -u {keeper}.service --since @{since} --no-pager -o cat")

            def agents():
                return alpha.succeed(f"{K} get pods -l k8s-app=cilium -o jsonpath='{{range .items[*]}}{{.metadata.name}} {{.status.startTime}} {{.status.containerStatuses[0].restartCount}} {{end}}'").strip()

            alpha.succeed(f"systemctl stop {repair}.timer")
            quiet = keeper_run() + keeper_run()
            control("K108 two keeper runs with nothing edited report no drift and restore nothing", "CILIUM DRIFT" not in quiet and "GUARD RESTORED" not in quiet, quiet[-400:])
            pool = alpha.succeed(f"{KUBECTL} get ciliumloadbalancerippools -o jsonpath='{{.items[0].metadata.name}}'").strip()
            original = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
            alpha.succeed(f"{K} patch cm cilium-config --type merge -p '{{\"data\":{{\"enable-policy\":\"never\"}}}}'")
            alpha.succeed(f"{KUBECTL} patch ciliumloadbalancerippool {pool} --type merge -p '{{\"spec\":{{\"allowFirstLastIPs\":\"Yes\"}}}}'")
            edited = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
            control("K109 the edits are in the cluster before the repair", edited == "never", f"enable-policy {edited}")
            first = keeper_run()
            second = keeper_run()
            verdict("K108 an edited cilium-config key and an edited pool are reported as CILIUM DRIFT on the second run, not the first", "CILIUM DRIFT" in second and "enable-policy" in second and pool in second and "CILIUM DRIFT" not in first, second[-600:])
            alpha.succeed(f"systemctl start {repair}.service")
            restored = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
            back = alpha.succeed(f"{KUBECTL} get ciliumloadbalancerippool {pool} -o jsonpath='{{.spec.allowFirstLastIPs}}'").strip()
            after = keeper_run() + keeper_run()
            verdict("K109 the writer's repair puts both back and two keeper runs report no drift", restored == original and back == "No" and "CILIUM DRIFT" not in after, f"enable-policy {restored} (was {original}); pool {back}; {after[-300:]}")
            running = agents()
            generation = alpha.succeed(f"{K} get ds cilium -o jsonpath='{{.metadata.generation}}'").strip()
            since = alpha.succeed("date +%s").strip()
            alpha.succeed(f"systemctl start {repair}.service")
            ran = alpha.succeed(f"journalctl -u {repair}.service --since @{since} --no-pager -o cat")
            control("K110 the repair ran", "applied" in ran, ran[-300:])
            same = agents() == running and alpha.succeed(f"{K} get ds cilium -o jsonpath='{{.metadata.generation}}'").strip() == generation
            verdict("K110 a repair with nothing changed leaves every agent pod and the DaemonSet as they were", same, f"{running}; generation {generation}")
            binding = alpha.succeed(f"{KUBECTL} get validatingadmissionpolicybindings -o json | jq -r '.items[] | select(.spec.policyName == \"clan-service-sources\") | .metadata.name' | head -n1").strip()
            alpha.succeed(f"{KUBECTL} patch validatingadmissionpolicybinding {binding} --type merge -p '{{\"spec\":{{\"validationActions\":[\"Warn\"]}}}}'")
            warned = alpha.succeed(f"{KUBECTL} get validatingadmissionpolicybinding {binding} -o jsonpath='{{.spec.validationActions}}'")
            control("K112 the binding says Warn before the keeper runs", "Warn" in warned, warned)
            out = keeper_run()
            actions = alpha.succeed(f"{KUBECTL} get validatingadmissionpolicybinding {binding} -o jsonpath='{{.spec.validationActions}}'")
            verdict("K112 a guard binding edited to Warn is put back by the next keeper run and logged", "Deny" in actions and "Warn" not in actions and "GUARD RESTORED" in out and binding in out, f"{actions}; {out[-300:]}")
            alpha.succeed(f"systemctl start {repair}.timer")

        with subtest("cluster admin: a deleted guard holds or comes back; a server whose guards do not hold says so (DP-K10, DP-K11, DP-K13)"):
            np = f"{KUBECTL} expose pod web --type=NodePort --port=8080"
            # The pod guard is also a file on every node: with the API
            # object deleted the pods still refuse the outsider. The
            # verdict waits until both agents dropped the API rule.
            rules = {node.name: outside_rules(node.name) for node in cluster}
            alpha.succeed(f"{KUBECTL} delete ciliumclusterwidenetworkpolicy clan-outside-to-pods")
            assert all(found for found in rules.values()), f"no rule named clan-outside-to-pods in an agent: {rules}"
            gone = wait_for(lambda: all(len(outside_rules(name)) == len(found) - 1 for name, found in rules.items()), limit=120)
            still = [outsider.execute(f"nc -z -w 3 {address} 8080")[0] != 0 for address, _, _ in targets]
            verdict("K65 with the policy object deleted the pods still refuse the outsider: the policy file on every node holds", gone is not None and all(still), f"API rule gone from the agents after {gone} s; refused {still}")
            alpha.succeed(f"{KUBECTL} label --overwrite pod web clan.lol/outside=allow")
            opened = seconds_until(outsider, f"nc -z -w 3 {web4} 8080", limit=90, interval=3)
            control("K65 the API rule is gone from both agents and the path is open: the labelled pod answers the outsider", gone is not None and opened is not None, f"rules before {rules}, after {({node.name: outside_rules(node.name) for node in cluster})}; connected after {opened} s")
            alpha.succeed(f"{KUBECTL} label pod web clan.lol/outside-")
            alpha.succeed(f"systemctl start {guards}")
            fact("K66 the guards unit creates the deleted policy object again from the cluster's copy", alpha.execute(f"{KUBECTL} get ciliumclusterwidenetworkpolicy clan-outside-to-pods")[0] == 0)

            # The Service admission bindings: deleted, a NodePort Service
            # and an unranged ETP Cluster LoadBalancer are admitted in the
            # gap; the unit puts the bindings back and reports both
            # Services, without changing them.
            for kind in ["validatingadmissionpolicybinding clan-service-sources", "mutatingadmissionpolicybinding clan-service-sources", "mutatingadmissionpolicybinding clan-service-local"]:
                alpha.succeed(f"{KUBECTL} delete {kind}")
            gap = seconds_until(alpha, f"{np} --name=gap", limit=60, interval=2)
            control("K67 without the binding a NodePort Service is admitted: the delete acts", gap is not None, f"admitted after {gap} s")
            unranged = {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "gap-unranged", "namespace": "default"},
                        "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Cluster", "selector": {"app": "none"}, "ports": [{"port": 8090}]}}
            alpha.succeed(f"cat > /tmp/gap-unranged.json <<'EOF'\n{json.dumps(unranged)}\nEOF")

            def unranged_admitted():
                code, out = alpha.execute(f"{KUBECTL} create --dry-run=server -o json -f /tmp/gap-unranged.json 2>/dev/null")
                spec = json.loads(out)["spec"] if code == 0 else {}
                return code == 0 and not spec.get("loadBalancerSourceRanges") and spec.get("externalTrafficPolicy") == "Cluster"

            took = wait_for(unranged_admitted, limit=60)
            if took is not None:
                alpha.succeed(f"{KUBECTL} create -f /tmp/gap-unranged.json")

            def stored_unranged():
                spec = json.loads(alpha.succeed(f"{KUBECTL} get svc gap-unranged -o json"))["spec"]
                return spec.get("loadBalancerSourceRanges"), spec.get("externalTrafficPolicy")

            control("K59 with the bindings away, a LoadBalancer without ranges and with externalTrafficPolicy Cluster is admitted as asked", took is not None and stored_unranged() == (None, "Cluster"), f"after {took} s")
            alpha.succeed(f"systemctl start {guards}")
            closed = seconds_until(alpha, f"! {np} --name=gap2 --dry-run=server", limit=60, interval=2)
            verdict("K67 the guards unit puts the deleted binding back: a NodePort Service is refused again", closed is not None, f"refused after {closed} s")
            alpha.succeed(f"systemctl start {guards}")
            report = alpha.succeed("cat /run/clan-kube/${distro}/services-refused")
            fact("K68 the Service admitted while the guard was away is reported by the next run, and not changed", "default/gap" in report and alpha.execute(f"{KUBECTL} get svc gap")[0] == 0, report.strip()[:300])
            mutated = [line for line in report.splitlines() if line.startswith("default/gap-unranged:")]
            stored = stored_unranged() if took is not None else "never admitted"
            fact("K59 the unranged ETP Cluster Service is reported as one a mutating policy would change, and it is stored unchanged", bool(mutated) and "mutating" in mutated[0] and stored == (None, "Cluster"), f"{mutated}; stored {stored}")
            alpha.succeed(f"{KUBECTL} delete svc gap gap-unranged --ignore-not-found")

        with subtest("cluster admin: the guards come back from the cluster's copy only (DP-K10, item 3)"):
            # A stale object: one the copy no longer holds is not brought
            # back from this server's own generation (its bundle has it).
            binding = "validatingadmissionpolicybinding clan-status-annotations"

            def write_copy(configmap, name):
                body = {key: value for key, value in configmap.items() if key != "status"}
                body["metadata"] = {key: value for key, value in configmap["metadata"].items() if key not in ("managedFields", "resourceVersion", "uid", "creationTimestamp")}
                alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(body)}\nEOF")
                alpha.succeed(f"{KUBECTL} replace -f /tmp/{name}.json")

            original = json.loads(alpha.succeed(f"{KUBECTL} -n kube-system get configmap clan-guards -o json"))
            listed = json.loads(original["data"]["guards.json"])
            kept = [o for o in listed["items"] if not (o["kind"] == "ValidatingAdmissionPolicyBinding" and o["metadata"]["name"] == "clan-status-annotations")]
            stale = json.loads(json.dumps(original))
            stale["data"]["guards.json"] = json.dumps(dict(listed, items=kept))
            write_copy(stale, "stale-copy")
            alpha.succeed(f"{KUBECTL} delete {binding}")
            code = alpha.execute(f"systemctl start {guards}")[0]
            absent = alpha.execute(f"{KUBECTL} get {binding}")[0] != 0
            verdict("K71 the guards unit does not bring back an object the cluster's copy lacks, though its own bundle has it", len(kept) == len(listed["items"]) - 1 and absent, f"unit rc={code}; binding absent {absent}")
            write_copy(original, "copy")
            alpha.succeed(f"systemctl start {guards}")
            back = alpha.execute(f"{KUBECTL} get {binding}")[0] == 0
            control("K71 with the object back in the copy, the same unit brings it back", back, f"binding present {back}")

            # The copy deleted (limit L2): no guard can come back, and the
            # unit says so; the writer's next apply stores it again.
            alpha.succeed(f"{KUBECTL} -n kube-system delete configmap clan-guards")
            alpha.succeed(f"{KUBECTL} delete validatingadmissionpolicybinding clan-service-sources")
            # a deleted binding acts after up to a few seconds (2.3 s on
            # rke2): the unit runs once the gap is real
            acting = seconds_until(alpha, f"{np} --name=k69-gap --dry-run=server -o name", limit=60, interval=1)
            control("K69 without the copy and the binding a NodePort Service is admitted: the delete acts", acting is not None, f"admitted after {acting} s")
            since = alpha.succeed("date +%s").strip()
            code = alpha.execute(f"systemctl start {guards}")[0]
            said = alpha.succeed(f"journalctl -u {guards} --since @{since} --no-pager -o cat")
            verdict("K69 with the guard copy deleted and a binding gone, the guards unit fails and says GUARD COPY MISSING and GUARD DOES NOT HOLD", code != 0 and "GUARD COPY MISSING" in said and "GUARD DOES NOT HOLD" in said, f"rc={code}; {[line for line in said.splitlines() if 'GUARD' in line][:4]}")
            alpha.succeed(f"systemctl restart {bootstrap}", timeout=900)
            alpha.succeed(f"systemctl reset-failed {guards}")
            code = alpha.execute(f"systemctl start {guards}")[0]
            closed = seconds_until(alpha, f"! {np} --name=gap3 --dry-run=server", limit=60, interval=2)
            copied = alpha.execute(f"{KUBECTL} -n kube-system get configmap clan-guards")[0] == 0
            control("K69 after the writer's bootstrap apply the copy is back, the unit succeeds and a NodePort Service is refused again", code == 0 and copied and closed is not None, f"rc={code}; copy {copied}; refused after {closed} s")

        if rke2:
            with subtest("cluster admin: a HelmChart made while its binding was away can only go (DP-K15)"):
                def chart(name):
                    return {"apiVersion": "helm.cattle.io/v1", "kind": "HelmChart",
                            "metadata": {"name": name, "namespace": "default", "finalizers": ["clan.lol/hold"]},
                            "spec": {"chart": name, "repo": "http://127.0.0.1:1/"}}

                for name in ["gap-chart", "new-chart"]:
                    alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(chart(name))}\nEOF")
                alpha.succeed(f"{KUBECTL} delete validatingadmissionpolicybinding clan-no-helm-charts")
                made = seconds_until(alpha, f"{KUBECTL} create -f /tmp/gap-chart.json", limit=60, interval=2)
                alpha.succeed(f"systemctl start {guards}")
                refused_after = seconds_until(alpha, f"! {KUBECTL} create --dry-run=server -f /tmp/new-chart.json", limit=60, interval=2)
                code, out = alpha.execute(f"{KUBECTL} create --dry-run=server -f /tmp/new-chart.json 2>&1")
                control("K72 a HelmChart is admitted while the binding is away, and a new one is refused once the guards unit put it back", made is not None and refused_after is not None and code != 0 and "clan-no-helm-charts" in out, f"made after {made} s; {out.strip()[:200]}")
                code, out = alpha.execute(f"{KUBECTL} annotate helmchart gap-chart example.com/owner=me 2>&1")
                verdict("K72 the HelmChart made in the gap cannot be updated", code != 0 and "clan-no-helm-charts" in out, out.strip()[:200])
                alpha.succeed(f"{KUBECTL} delete helmchart gap-chart --wait=false")

                def drop_finalizer():
                    finalizers = json.loads(alpha.succeed(f"{KUBECTL} get helmchart gap-chart -o json"))["metadata"].get("finalizers", [])
                    if "clan.lol/hold" not in finalizers:
                        return True
                    index = finalizers.index("clan.lol/hold")
                    patch = json.dumps([{"op": "test", "path": f"/metadata/finalizers/{index}", "value": "clan.lol/hold"}, {"op": "remove", "path": f"/metadata/finalizers/{index}"}])
                    return alpha.execute(f"{KUBECTL} patch helmchart gap-chart --type json -p '{patch}'")[0] == 0

                dropped = wait_for(drop_finalizer, limit=60, interval=3)
                gone = seconds_until(alpha, f"! {KUBECTL} get helmchart gap-chart", limit=300, interval=3)
                fact("K72 the finalizer of a HelmChart being deleted can be removed, and the delete completes", dropped is not None and gone is not None, f"finalizer removed after {dropped} s; gone after {gone} s")

        with subtest("a node whose Cilium agent is gone stops announcing the Service CIDRs (DP-F21, R19)"):
            SERVICES = {"ipv4": "10.2.0.0/16", "ipv6": "fd10:2::/112"}
            beta_id = "${fabricAddress.beta.ipv4}"

            def from_beta():
                found = []
                for family, prefix in SERVICES.items():
                    out = alpha.succeed(f"vtysh -c 'show bgp {family} unicast {prefix} json'").strip()
                    if any(p.get("peer", {}).get("routerId") == beta_id for p in json.loads(out or "{}").get("paths", [])):
                        found.append(family)
                return found

            def until(wanted, limit):
                started = time.time()
                while time.time() - started < limit:
                    if from_beta() == wanted:
                        return round(time.time() - started)
                    time.sleep(5)
                return None

            ready = until(["ipv4", "ipv6"], 300)
            scan_before_stop(beta)
            beta.succeed("systemctl stop ${agentUnit}.service")
            # the pods outlive the unit: the agent goes by hand
            beta.succeed("pkill -x cilium-agent || true")
            beta.wait_until_fails("pgrep -x cilium-agent >/dev/null", timeout=60)
            # graceful restart keeps the agent's routes 300 s (D80), then one 5 s scan
            gone = until([], 420)
            verdict("K113 a node whose Cilium agent is gone stops announcing the Service CIDRs: the spine holds no path from it (both families)", ready is not None and gone is not None, f"present after {ready} s; gone {gone} s after the agent stopped")
            beta.succeed("systemctl start ${agentUnit}.service")
            back = until(["ipv4", "ipv6"], 600)
            control("K113 once the agent runs again, the node announces the Service CIDRs again", back is not None, f"after {back} s")

        hostile_finish(pending=${builtins.toJSON ((import ../../../../tests/contract.nix).pendingControls."lib/kube-cluster/tests/vm/hostile.nix" or [])})
        print("${lib.toUpper distro}_HOSTILE_OK")
    except Exception:
        for node in cluster:
            node.execute("nft list ruleset >&2; ip route >&2; ss -tlnp >&2")
        raise
  '';
}
