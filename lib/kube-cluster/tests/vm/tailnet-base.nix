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
              command = ["sh" "-c" "mkdir -p /tmp/cgi-bin && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && chmod +x /tmp/cgi-bin/ip && exec httpd -f -p 8080 -h /tmp"];
            }
          ];
        };
      };
    };
  };
  clusterSettings = {
    network.tailnet = "tailnet";
    cilium.id = 1;
  };
  machines = names: lib.genAttrs names (_: {});
  everyone = lib.sort builtins.lessThan (["head"] ++ servers ++ workers ++ guests ++ outsiders);
  # the test driver's own addresses: by the order of the names
  number = name: toString (1 + lib.lists.findFirstIndex (other: other == name) null everyone);
in {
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
              overrideLocalDns = false;
              tls = {
                mode = "files";
                certFile = "/etc/headscale-test/cert.pem";
                keyFile = "/etc/headscale-test/key.pem";
              };
            };
            client = {
              settings.authKeyFile = keyFile;
              machines = machines (servers ++ workers ++ guests);
            };
          };
        };
        # the uplink of the nodes. Its gateway routes nothing: the outside
        # of these suites is the same link.
        uplink = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs (servers ++ workers) (name: {
            settings.links.wan = {
              interface = "eth1";
              static = {
                ipv4 = ["192.168.1.${number name}/24"];
                ipv6 = ["2001:db8:1::${number name}/64"];
              };
              gateway = {
                ipv4 = "192.168.1.${number "head"}";
                ipv6 = "2001:db8:1::${number "head"}";
              };
              ra = false;
            };
          });
        };
        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles = {
            server = {
              settings = clusterSettings;
              machines = lib.recursiveUpdate (machines servers) {${lib.head servers}.settings.clusterInit = true;};
            };
            agent = {
              settings = clusterSettings;
              machines = machines workers;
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
        memorySize = 3584;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.tcpdump];
        etc."tailnet/web.json".text = web;
      };
      services.${distro}.images = [
        (pkgs.dockerTools.pullImage {
          imageName = "busybox";
          imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
          hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
          finalImageTag = "1.36.1";
        })
      ];
    };
  in
    {
      head = {pkgs, ...}: {
        imports = [trust];
        environment.etc = {
          "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
          "headscale-test/key.pem".source = "${certs pkgs}/key.pem";
        };
      };
    }
    // lib.genAttrs (servers ++ workers) (_: node)
    // lib.genAttrs guests (_: trust);

  # the helpers of the test script
  script = ''
    import json

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    TABLE = "inet kube-${distro}-tailnet"

    start_all()

    def join(machine, key):
        machine.wait_for_unit("tailscaled.service")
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

    def start_web(api):
        api.succeed(f"{KUBECTL} apply -f /etc/tailnet/web.json")
        api.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=600)
        return pods(api)

    head.wait_for_unit("headscale-tailnet-users.service")
  '';
}
