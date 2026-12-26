# ingress-standby: a cluster server as the cold standby of an entry
# machine (D217, D220, D225, D228; specs/ingress.md §11, hole 9).
#
#   gate         the entry machine, holds the floating addresses first
#   alpha        a k3s server, the standby
#   beta         an agent; a host backend and CrowdSec's Local API
#   provider     routes the floating addresses, here by hand
#   client       somewhere on the internet, at three addresses
{lib, ...}: let
  cloud = import ./cloud.nix {
    inherit lib;
    nodes = {
      alpha = 11;
      beta = 12;
    };
    entries.gate = 21;
  };
  inherit (cloud) private4 public4 public6 client4 names;
  float4 = "203.0.113.50";
  float6 = "2001:db8:f::50";
  banned = "192.0.2.99";
  busy = "192.0.2.98";

  certs = pkgs:
    pkgs.runCommand "ingress-standby-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      make() {
        openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
          -out $out/$1.crt -keyout $out/$1.key -subj "/CN=$1" -addext "subjectAltName=DNS:$2"
      }
      make host host.site.test
      make wild '*.k8s.test'
      cat $out/*.crt > $out/all.pem
    '';
  whoamiImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "whoami";
      tag = "test";
      copyToRoot = [pkgs.whoami];
      config.Entrypoint = ["/bin/whoami"];
    };
  workload = builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          selector.matchLabels.app = "app";
          template = {
            metadata.labels.app = "app";
            spec = {
              terminationGracePeriodSeconds = 1;
              tolerations = [{operator = "Exists";}];
              containers = [
                {
                  name = "whoami";
                  image = "whoami:test";
                  imagePullPolicy = "Never";
                  args = ["--port" "8080"];
                }
              ];
            };
          };
        };
      }
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          selector.app = "app";
          ipFamilyPolicy = "RequireDualStack";
          ports = [{port = 8080;}];
        };
      }
      {
        apiVersion = "gateway.networking.k8s.io/v1";
        kind = "HTTPRoute";
        metadata = {
          name = "app";
          namespace = "web";
        };
        spec = {
          parentRefs = [
            {
              name = "ingress-front";
              sectionName = "wild";
            }
          ];
          hostnames = ["app.k8s.test"];
          rules = [
            {
              backendRefs = [
                {
                  name = "app";
                  port = 8080;
                }
              ];
            }
          ];
        };
      }
    ];
  };
in {
  name = "ingress-standby";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines = lib.genAttrs ["gate" "alpha"] (_: {pkgs, ...}: {
      clan.core.vars.generators."ingress-front-certificate-host.site.test" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/host.crt "$out/certificate"
          cp ${certs pkgs}/host.key "$out/key"
        '';
      };
    });
    inventory = {
      meta.domain = "test.clan";
      machines = lib.genAttrs (names ++ ["client" "provider"]) (_: {});
      instances = {
        inherit (cloud.instances) net cloud;
        prod = {
          module.name = "k3s";
          module.input = "self";
          roles = let
            settings = {
              network.site = "cloud";
              cilium.id = 1;
            };
          in {
            server = {
              inherit settings;
              machines.alpha.settings.clusterInit = true;
            };
            agent = {
              inherit settings;
              machines.beta = {};
            };
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry = {
              machines = {
                gate = {};
                alpha.settings = {
                  standby = true;
                  hostFirewall.sshSources = [banned];
                };
              };
              settings = {
                cluster = "prod";
                scope.namespaces = ["web"];
                addresses = {
                  ipv4 = [float4];
                  ipv6 = [float6];
                };
                certificates.default = "var";
                crowdsec = {
                  enable = true;
                  localApi = "beta";
                };
                limits.connections = {
                  perSecond = 20;
                  burst = 40;
                };
                gateway.listeners.wild = {
                  hostname = "*.k8s.test";
                  secret = "wild-tls";
                };
              };
            };
            backend.machines.beta.settings.endpoints.host = {
              hostnames = ["host.site.test"];
              port = 8080;
            };
          };
        };
      };
    };
  };

  nodes = let
    node = {pkgs, ...}: {
      services.k3s.images = [(whoamiImage pkgs)];
      virtualisation = {
        vlans = [1 2];
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
      };
      environment = {
        systemPackages = [pkgs.kubectl pkgs.jq pkgs.curl pkgs.netcat];
        etc = {
          certs.source = certs pkgs;
          "workload.json".text = workload;
        };
      };
    };
  in {
    alpha = {
      imports = [node];
      services.openssh.enable = true;
      # as a machine whose own settings open it to everybody
      networking.firewall.allowedUDPPorts = [5353];
    };
    beta = {pkgs, ...}: {
      imports = [node];
      systemd.services.host-site = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.whoami} --port 8080 --name host";
          DynamicUser = true;
        };
      };
    };
    gate = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      environment.systemPackages = [pkgs.curl pkgs.netcat];
      systemd.services.floating = {
        description = "The floating addresses, which this machine always has";
        wantedBy = ["multi-user.target"];
        path = [pkgs.iproute2];
        script = ''
          ip addr replace ${float4}/32 dev lo
          ip -6 addr replace ${float6}/128 dev lo nodad preferred_lft 0
        '';
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
      };
    };
    inherit (cloud) provider;
    client = {pkgs, ...}: {
      imports = [cloud.client];
      environment = {
        systemPackages = [pkgs.netcat];
        etc.certs.source = certs pkgs;
      };
    };
  };

  testScript = ''
    import time

    F4, F6 = "${float4}", "${float6}"
    C4, BANNED, BUSY = "${client4}", "${banned}", "${busy}"
    KUBECTL = "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl"
    COLD = ["ingress-front", "ingress-front-api", "ingress-front-redirects", "ingress-crowdsec"]


    def curl(name, host, extra=""):
        at = f"[{host}]" if ":" in host else host
        return f"curl -s --max-time 5 --cacert /etc/certs/all.pem --resolve {name}:443:{at} {extra} https://{name}/"


    def site(name, host=F4, machine=None, extra=""):
        return (machine or client).execute(curl(name, host, extra))


    def field(body, name):
        return next((line.split(": ", 1)[1] for line in body.splitlines() if line.startswith(name + ": ")), "")


    def active(machine, units):
        return {u: machine.execute(f"systemctl is-active {u}.service")[1].strip() for u in units}


    def point(machine4, link6):
        """What the provider's API does: both addresses to one machine."""
        provider.succeed(f"ip route replace {F4} via {machine4} dev eth1 onlink && ip -6 route replace 2001:db8:f::/64 via {link6} dev eth1")


    def to_gate():
        point("${public4.gate}", "fe80::21")


    def to_alpha():
        point("${public4.alpha}", "fe80::11")


    start_all()
    for machine in [provider, client]:
        machine.wait_for_unit("stand-in-net.service")
    client.succeed(f"ip addr add {BANNED}/24 dev eth1 && ip addr add {BUSY}/24 dev eth1")
    to_gate()
    alpha.wait_until_succeeds(f"{KUBECTL} get node alpha beta | grep -c ' Ready' | grep -x 2", timeout=600)
    alpha.wait_until_succeeds(f"{KUBECTL} get gateway -n web ingress-front", timeout=300)
    alpha.succeed(f"{KUBECTL} create secret tls -n web wild-tls --cert /etc/certs/wild.crt --key /etc/certs/wild.key")
    alpha.succeed(f"{KUBECTL} apply -f /etc/workload.json")
    alpha.succeed(f"{KUBECTL} rollout status -n web daemonset/app --timeout=300s")
    client.wait_until_succeeds(curl("app.k8s.test", F4, "-f"), timeout=180)
    beta.wait_for_unit("ingress-crowdsec.service")

    with subtest("at rest"):
        found = active(alpha, COLD)
        kept = active(alpha, ["ingress-bans", "ingress-bouncer"])
        fact("IS01 a standby runs nothing but the bans", all(v == "inactive" for v in found.values()) and all(v == "active" for v in kept.values()), f"{found} {kept}")
        alpha.succeed("systemctl start ingress-front.service ingress-front-api.service ingress-crowdsec.service")
        found = active(alpha, COLD)
        fact("IS02 and nothing wakes it by accident", all(v == "inactive" for v in found.values()), str(found))
        rules = alpha.execute("nft list table inet ingress-front")[0]
        body = site("host.site.test", machine=alpha)[1]
        fact("IS03 its own requests to the address reach the machine that serves", rules != 0 and field(body, "Name") == "host" and field(body, "RemoteAddr").startswith("${private4.gate}:"), body[:200])

    with subtest("the bans are there before the address"):
        beta.succeed(f"ingress-cscli decisions add --ip {BANNED} --duration 1h --reason test")
        alpha.wait_until_succeeds(f"nft list set inet ingress-bans banned4 | grep {BANNED}", timeout=60)
        fact("IS04 a ban reaches the standby at rest", True, BANNED)

    with subtest("it takes over"):
        for family, address in [("IPv4", F4), ("IPv6", F6)]:
            fact(f"IS05 before, the entry machine serves ({family})", site("app.k8s.test", address)[0] == 0, "")
        gate.succeed("systemctl stop ingress-front.service")
        to_alpha()
        started = time.monotonic()
        alpha.succeed("systemctl start --no-block ingress-front-serve.service")
        codes = []
        while time.monotonic() - started < 60:
            code, body = site("app.k8s.test", extra="-f --connect-timeout 1")
            codes.append(code)
            if code == 0:
                break
        took = time.monotonic() - started
        print(f"MEASURED IS05 the first answer of a cold standby: {took:.1f} s")
        fact("IS05 it serves the cluster's site", codes[-1] == 0, str(codes))
        # 7 is "refused": a browser shows that, and does not try again
        fact("IS06 nobody is refused while it starts", 7 not in codes, str(codes))
        for address in [F4, F6]:
            seen = set()
            for _ in range(12):
                code, body = site("app.k8s.test", address)
                seen.add((code, field(body, "Hostname"), field(body, "X-Forwarded-For")))
            hosts = {s[1] for s in seen}
            fact(f"IS07 the pods of both nodes, with the client's address ({address})", len(hosts) == 2 and all(s[0] == 0 for s in seen) and len({s[2] for s in seen}) == 1 and "" not in {s[2] for s in seen}, str(seen))
        body = site("host.site.test")[1]
        fact("IS07 and the host backend of another node", field(body, "Name") == "host" and field(body, "RemoteAddr").startswith("${private4.alpha}:"), body[:200])
        body = site("host.site.test", machine=alpha)[1]
        fact("IS03b its own requests are its own now", field(body, "RemoteAddr").startswith("${private4.alpha}:"), body[:200])

    with subtest("only what it should"):
        for address in ["${public4.alpha}", "${public6.alpha}"]:
            verdict("IS08 the node's own address answers nobody", site("app.k8s.test", address)[0] != 0, address)
        control("IS08 it is there: it answers a ping", client.execute("ping -c1 -W2 ${public4.alpha} && ping -c1 -W2 ${public6.alpha}")[0] == 0, "")
        verdict("IS04 a banned client is dropped at once", site("app.k8s.test", extra=f"--interface {BANNED}")[0] != 0, BANNED)
        alpha.wait_for_unit("ingress-crowdsec.service")
        beta.succeed(f"ingress-cscli decisions delete --ip {BANNED}")
        client.wait_until_succeeds(curl("app.k8s.test", F4, f"-f --interface {BANNED}"), timeout=60)
        control("IS04 and served when the ban ends", True, BANNED)
        answers = client.succeed(f"seq 150 | xargs -P150 -I@ curl -sk -o /dev/null --connect-timeout 1 --max-time 5 --interface {BUSY} --resolve host.site.test:443:{F4} -w '%{{http_code}}\\n' https://host.site.test/ || true").split()
        good = answers.count("200")
        fact("IS09 one client gets so many connections", 40 <= good < 130, f"{good} of {len(answers)}")
        control("IS09 and the others are not in its way", site("host.site.test")[0] == 0, C4)

    with subtest("the host's own ports"):
        ssh = {name: client.execute(f"nc -z -w2 -s {name} ${public4.alpha} 22")[0] == 0 for name in [C4, BANNED]}
        verdict("IS10 SSH is shut but for its sources", not ssh[C4], str(ssh))
        control("IS10 they reach it, and so does the private network", ssh[BANNED] and gate.execute("nc -z -w2 ${private4.alpha} 22")[0] == 0, str(ssh))
        client.succeed("echo x | nc -u -w1 ${public4.alpha} 5353")
        rule = alpha.succeed("nft list table inet ingress-host | grep mDNS")
        verdict("IS11 mDNS from outside is dropped, whatever opened it", "packets 0 " not in rule, rule.strip())
        alpha.succeed("nft delete table inet ingress-host && systemd-run --unit=mdns --setenv=PATH=/run/current-system/sw/bin sh -c 'nc -u -l 5354 > /tmp/mdns' && nft add table ip open && nft 'add chain ip open pre { type nat hook prerouting priority -101; }' && nft add rule ip open pre udp dport 5353 redirect to :5354 && nft insert rule inet nixos-fw input udp dport 5354 accept")
        client.succeed("echo x | nc -u -w1 ${public4.alpha} 5353")
        control("IS11 without that table it comes in", "x" in alpha.succeed("cat /tmp/mdns"), "")
        alpha.succeed("nft delete table ip open && systemctl restart nftables.service")

    with subtest("the machine stays a node"):
        alpha.succeed("systemctl restart ifstate.service")
        fact("IS12 the network's owner leaves the address alone", site("app.k8s.test")[0] == 0 and site("app.k8s.test", F6)[0] == 0, "")
        alpha.succeed("systemctl restart nftables.service")
        fact("IS12 so does a restart of the firewall", site("app.k8s.test")[0] == 0, "")
        ready = alpha.succeed(f"{KUBECTL} get node alpha beta | grep -c ' Ready'").strip()
        internal = alpha.succeed(f"{KUBECTL} get node alpha -o jsonpath='{{.status.addresses}}'")
        nodes = alpha.succeed(f"{KUBECTL} get ciliumnode alpha -o jsonpath='{{.spec.addresses}}'")
        fact("IS13 the cluster does not take the address for the node's", ready == "2" and F4 not in internal + nodes and F6 not in internal + nodes, internal + nodes)

    with subtest("it rests again"):
        gate.succeed("systemctl start ingress-front.service")
        alpha.succeed("systemctl stop ingress-front-serve.service")
        to_gate()
        alpha.wait_until_succeeds('test "$(systemctl is-active ingress-crowdsec.service)" = inactive', timeout=60)
        found = active(alpha, COLD)
        left = alpha.succeed("ip addr show dev lo") + alpha.succeed("ls -A /run/ingress-serve")
        fact("IS14 everything of it is gone", all(v == "inactive" for v in found.values()) and F4 not in left and F6 not in left and "front" not in left and alpha.execute("nft list table inet ingress-front")[0] != 0, f"{found} {left}")
        client.wait_until_succeeds(curl("app.k8s.test", F4, "-f"), timeout=60)
        body = site("host.site.test", machine=alpha)[1]
        fact("IS14 and the entry machine serves, this node too", field(body, "RemoteAddr").startswith("${private4.gate}:"), body[:200])

    hostile_finish()
    print("INGRESS_STANDBY_OK")
  '';
}
