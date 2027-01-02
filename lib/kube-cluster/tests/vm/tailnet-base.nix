# What the suites of a cluster on the tailnet share: Headscale on `head`,
# the cluster's machines, tailnet clients that are no member (`guests`) and
# machines of the underlay that are in no tailnet (`outsiders`).
{
  lib,
  distro,
  servers,
  workers,
  guests ? [],
  outsiders ? [],
  # false: the clients ask MagicDNS for every name (headscale's default).
  # true: only for the tailnet's, and the uplink names a DNS server
  splitDns ? false,
  # nodes whose uplink has a name of its own, for it is no Cilium device
  ownUplink ? [],
  # workers of the role `elastic`: the test starts each when it wants it
  elastic ? [],
  # more settings of the cluster, and of single machines of it
  settings ? {},
  machineSettings ? {},
}: let
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  certs = pkgs:
    pkgs.runCommand "tailnet-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=head' \
        -addext "subjectAltName=DNS:head"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/var/lib/headscale-test/authkey";
  # answers with the address it sees
  web = builtins.toJSON {
    apiVersion = "apps/v1";
    kind = "DaemonSet";
    metadata = {
      name = "web";
      namespace = "default";
    };
    spec = {
      selector.matchLabels.app = "web";
      template = {
        metadata.labels.app = "web";
        spec = {
          tolerations = [{operator = "Exists";}];
          terminationGracePeriodSeconds = 1;
          containers = [
            {
              name = "web";
              image = "busybox:1.36.1";
              imagePullPolicy = "IfNotPresent";
              command = ["sh" "-c" "mkdir -p /tmp/cgi-bin && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && chmod +x /tmp/cgi-bin/ip && printf '#!/bin/sh\necho Content-Type: text/plain\necho\nhostname\ni=0\nwhile echo $i; do i=$((i+1)); sleep 1; done\n' > /tmp/cgi-bin/stream && chmod +x /tmp/cgi-bin/stream && exec httpd -f -p 8080 -h /tmp"];
            }
          ];
        };
      };
    };
  };
  clusterSettings =
    lib.recursiveUpdate {
      network.tailnet = "tailnet";
      cilium.id = 1;
    }
    settings;
  machines = names: lib.genAttrs names (_: {});
  members = names: lib.genAttrs names (name: lib.optionalAttrs (machineSettings ? ${name}) {settings = machineSettings.${name};});
  everyone = lib.sort builtins.lessThan (["head"] ++ servers ++ workers ++ elastic ++ guests ++ outsiders);
  # the test driver's own addresses: by the order of the names
  number = name: toString (1 + lib.lists.findFirstIndex (other: other == name) null everyone);
  uplinkOf = name:
    if lib.elem name ownUplink
    then "public"
    else "wan";
  k3s = distro == "k3s";
  busybox = pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "busybox";
      imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
      hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
      finalImageTag = "1.36.1";
    };
  # the DNS server of the outside, on `head`
  dnsServer = "192.168.1.${number "head"}";
in {
  inherit busybox certs;
  serverUnit =
    if k3s
    then "k3s.service"
    else "rke2-server.service";
  agentUnit =
    if k3s
    then "k3s.service"
    else "rke2-agent.service";
  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      meta.domain = "test.clan";
      machines = machines everyone;
      instances = {
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.head.settings = {
              serverUrl = "https://head";
              baseDomain = "tail.test";
              overrideLocalDns = !splitDns;
              nameservers = [dnsServer];
              tls = {
                mode = "files";
                certFile = "/etc/headscale-test/cert.pem";
                keyFile = "/etc/headscale-test/key.pem";
              };
            };
            client = {
              settings.authKeyFile = keyFile;
              machines = machines (servers ++ workers ++ guests) // lib.genAttrs elastic (_: {settings.elastic = true;});
            };
          };
        };
        # the uplink of the nodes. Its gateway routes nothing: the outside
        # of these suites is the same link.
        uplink = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs (servers ++ workers ++ elastic) (name: {
            # `match` renames the link to its key here
            settings.links.${uplinkOf name} = {
              ${
                if lib.elem name ownUplink
                then "match"
                else null
              }.mac = "52:54:00:12:01:0${number name}";
              ${
                if lib.elem name ownUplink
                then null
                else "interface"
              } = "eth1";
              static = {
                ipv4 = ["192.168.1.${number name}/24"];
                ipv6 = ["2001:db8:1::${number name}/64"];
              };
              gateway = {
                ipv4 = "192.168.1.${number "head"}";
                ipv6 = "2001:db8:1::${number "head"}";
              };
              ra = false;
              nameservers = lib.optional splitDns dnsServer;
            };
          });
        };
        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles = {
            server = {
              settings = clusterSettings;
              machines = lib.recursiveUpdate (members servers) {${lib.head servers}.settings.clusterInit = true;};
            };
            agent = {
              settings = clusterSettings;
              machines = members workers;
            };
            elastic = {
              settings = clusterSettings;
              machines = machines elastic;
            };
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq];
    };
    node = {pkgs, ...}: {
      imports = [trust];
      virtualisation = {
        cores = 2;
        # RKE2 needs 4 GiB (AGENTS.md)
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.tcpdump];
        etc."tailnet/web.json".text = web;
      };
      services.${distro}.images = [(busybox pkgs)];
      # RKE2 imports what lies at the top of its directory
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf (busybox pkgs))} - - - - ${busybox pkgs}"
      ];
    };
  in
    {
      head = {pkgs, ...}: {
        imports = [trust];
        # beside resolved's own listener on 127.0.0.53
        services.dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            interface = "eth1";
            except-interface = "lo";
            bind-interfaces = true;
            no-resolv = true;
            address = ["/outside.example/192.0.2.53" "/outside.example/2001:db8:53::53"];
          };
        };
        networking.firewall.allowedUDPPorts = [53];
        networking.firewall.allowedTCPPorts = [53];
        environment.etc = {
          "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
          "headscale-test/key.pem".source = "${certs pkgs}/key.pem";
        };
      };
    }
    // lib.genAttrs (servers ++ workers ++ elastic) (_: node)
    // lib.genAttrs guests (_: trust);

  # the helpers of the test script
  script = ''
    import json

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    TABLE = "inet kube-${distro}-tailnet"

    for machine in machines:
        if machine.name not in ${builtins.toJSON elastic}:
            machine.start()

    def join(machine, key):
        machine.wait_for_unit("tailscaled.service", timeout=120)
        machine.succeed(f"mkdir -p /var/lib/headscale-test && printf %s '{key}' > ${keyFile} && sync")
        machine.succeed("systemctl restart --no-block tailscaled-autoconnect.service")
        machine.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        return machine.succeed("tailscale ip").split()

    def opens(machine, address, port):
        return machine.execute(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{address}/{port}'")[0] == 0

    def key_of(name):
        return head.succeed(f"headscale-tailnet-key {name}").strip()

    def explain(machine):
        """What stands between this machine and the others."""
        print(f"=== {machine.name}")
        for command in [
            f"nft list table {TABLE}",
            "tailscale status --peers; tailscale debug prefs | jq -c '{AdvertiseTags, AdvertiseRoutes, RouteAll}'",
            "tailscale debug netmap | jq -c '{PacketFilter, Peers: [.Peers[]? | {Name, Addresses, AllowedIPs, Tags}]}'",
            "clan-source-filter hits",
            "ip rule; ip route show table 52; ip -6 route show table 52",
            "journalctl -b -u tailscaled --no-pager | grep -E 'Drop|no rules' | tail -n 20",
        ]:
            print(f"--- {command}\n{machine.execute(command + ' 2>&1')[1]}")

    def ready(api, names, timeout=420):
        nodes = " ".join(f"node/{name}" for name in names)
        try:
            api.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready {nodes} --timeout=20s", timeout=timeout)
        except Exception:
            for machine in machines:
                if machine.name in names:
                    explain(machine)
            raise

    def pods(api):
        """The running pods: {node: (name, IPv4, IPv6)}."""
        found = {}
        for item in json.loads(api.succeed(f"{KUBECTL} get pods -l app=web -o json"))["items"]:
            ips = [entry["ip"] for entry in item["status"].get("podIPs", [])]
            if item["status"].get("phase") == "Running" and len(ips) == 2 and not item["metadata"].get("deletionTimestamp"):
                v6, v4 = sorted(ips, key=lambda ip: ":" not in ip)
                found[item["spec"]["nodeName"]] = (item["metadata"]["name"], v4, v6)
        return found

    def seen(api, source, address, tries=40):
        """The address the pod at `address` sees when the pod `source` asks."""
        host = f"[{address}]" if ":" in address else address
        return api.succeed(f"for i in $(seq {tries}); do {KUBECTL} exec {source} -- wget -q -T 4 -O - http://{host}:8080/cgi-bin/ip && exit 0; sleep 2; done; exit 1", timeout=400).strip().strip("[]").removeprefix("::ffff:")

    def names_unresolved(api, web):
        """CoreDNS runs, and a pod on every node resolves a name of the
        cluster and one of the outside. No pod has a search domain of its
        machine (D314). Returns what does not work."""
        wrong = []
        print(api.execute("grep ^search /run/systemd/resolve/resolv.conf")[1])
        code, _ = api.execute(f"{KUBECTL} -n kube-system rollout status deployment/coredns --timeout=180s", timeout=200)
        if code != 0:
            print(api.execute(f"{KUBECTL} -n kube-system describe pods -l k8s-app=kube-dns | tail -40; for pod in $({KUBECTL} -n kube-system get pods -o name | grep coredns); do {KUBECTL} -n kube-system logs --previous --tail=15 $pod; done 2>&1")[1])
            print(api.execute("cat /run/systemd/resolve/resolv.conf; resolvectl status")[1])
            wrong.append("CoreDNS does not run")
        for node, pod in sorted(web.items()):
            search = api.succeed(f"{KUBECTL} exec {pod[0]} -- grep ^search /etc/resolv.conf").split()[1:]
            if any(not domain.endswith("cluster.local") for domain in search):
                wrong.append(f"{node}: a pod searches in {search}")
            for name, answer in [("kubernetes.default.svc.cluster.local", ".1"), ("outside.example", "192.0.2.53")]:
                code, out = api.execute(f"for i in $(seq 10); do {KUBECTL} exec {pod[0]} -- nslookup {name} 2>&1 | grep -A9 {name} && exit 0; sleep 2; done; exit 1", timeout=120)
                print(f"{node} asks for {name}: {out}")
                if code != 0 or answer not in out:
                    wrong.append(f"{node}: {name}")
        return wrong

    def start_web(api):
        api.succeed(f"{KUBECTL} apply -f /etc/tailnet/web.json")
        api.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=600)
        return pods(api)

    head.wait_for_unit("headscale-tailnet-users.service")
  '';
}
