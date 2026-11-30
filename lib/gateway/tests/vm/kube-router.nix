# router-kube (specs/gateway.md G25, §14.5 point 7): a `router` that is
# also a Kubernetes node, the owner's home box.
#
#   internet (IPv4 and IPv6) ── vlan 2, WAN ── alpha ── vlan 3, zone home ── client
#                                               │
#                                 vlan 1, zone servers
#                                   ├── beta    (k3s agent)
#                                   └── router  (the data-plane body's foreign
#                                                FRR host: here a machine in
#                                                zone servers that is no node)
#
#   alpha: k3s server, routed-fabric spine, and the `router` service:
#          NAT44 and default deny for the zones, DHCPv4 and a resolver.
#
# The <distro>-data-plane topology on netif: routed-fabric, FRR, per-pair
# WireGuard, Cilium native routing (SPEC.md D72). The cluster's `devices`
# come from the services (D71).
#
# What the suite pins:
#   - both firewalls are loaded on alpha, and the cluster comes up
#     through them: the fabric's WireGuard arrives on a zone link
#     (`hostPorts`), BGP and the API on unzoned links;
#   - D71: the router's WAN is a Cilium device, so alpha's pods leave
#     with the WAN address;
#   - the zones still work with Cilium on the WAN: NAT44 for a LAN
#     client, a node and a node's pod; routed IPv6; DHCPv4 and DNS
#     through both firewalls;
#   - default deny holds: zone to zone, the WAN to the router's and the
#     cluster's ports, a zone without `fabric = true` to a pod; a zone
#     with it (G32; routed-fabric's guard lets it into the fabric links,
#     SPEC.md D73) reaches pods on both nodes;
#   - SPEC.md H21 (G32): a host of the fabric zone is `world` for
#     Cilium: it reaches a pod labelled `clan.lol/outside=allow` (the
#     positive control) and not an unlabelled pod, on either node. The
#     zone's networks are the router's fabric origin (SPEC.md D77), so
#     the host keeps its address on the other node too (round 73);
#   - a NodePort does not answer on the WAN address (D69);
#   - a restart of nftables and an IfState apply leave all of it working.
{inputs}: {
  lib,
  nodes,
  ...
}: let
  distro = "k3s";
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  base = import ../../../ifstate.nix {inherit ifstateOverlay;};
  echo = import ./echo.nix;
  plain = import ../../../kube-cluster/tests/vm/data-plane.nix {
    inherit inputs distro;
    underlay = "netif";
  } {inherit lib nodes;};
  # D71: nothing is hand-set; the data-plane topology's own `devices` goes
  dropDevices = settings:
    settings
    // {
      cilium =
        settings.cilium
        // {
          helmValues = removeAttrs settings.cilium.helmValues ["devices"];
        };
    };
  roleSettings = lib.genAttrs ["server" "agent"] (role: {
    settings = dropDevices plain.clan.inventory.instances.${distro}.roles.${role}.settings;
  });
  body =
    lib.recursiveUpdateUntil (
      path: _: _:
        lib.elem path (map (role: ["clan" "inventory" "instances" distro "roles" role "settings"]) ["server" "agent"])
    )
    plain {
      clan.inventory.instances.${distro}.roles = roleSettings;
    };
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";

  wan4 = "198.51.100.1";
  wan6 = "2001:db8:2::1";
  internet4 = "198.51.100.80";
  internet6 = "2001:db8:2::80";
  clientAddr4 = "192.168.10.10";
  clientAddr6 = "2001:db8:3::10";

  phys = addresses: {
    inherit addresses;
    link = {
      kind = "physical";
      state = "up";
    };
  };

  node = name: {pkgs, ...}: {
    imports = [body.nodes.${name}];
    environment.systemPackages = [
      pkgs.curl
      pkgs.tcpdump
      pkgs.jq
      pkgs.python3
      pkgs.conntrack-tools
      pkgs.dig
      pkgs.netcat
    ];
  };
  host = {pkgs, ...}: {
    imports = [base];
    virtualisation = {
      cores = 1;
      memorySize = 1024;
    };
    networking.firewall.enable = false;
    environment.systemPackages = [
      pkgs.curl
      pkgs.dig
      pkgs.netcat
      pkgs.busybox
    ];
  };
in
  lib.recursiveUpdate body {
    name = "router-kube";

    clan.inventory = {
      machines = {
        internet = {};
        client = {};
      };
      instances = {
        links = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            alpha.settings.links = {
              servers = {
                interface = "eth1";
                zone = "servers";
                static = {
                  ipv4 = ["192.168.1.1/24"];
                  ipv6 = ["2001:db8:1::1/64"];
                };
                ra = false;
              };
              wan = {
                interface = "eth2";
                zone = "wan";
                static = {
                  ipv4 = ["${wan4}/24"];
                  ipv6 = ["${wan6}/64"];
                };
                gateway = {
                  ipv4 = internet4;
                  ipv6 = internet6;
                };
                ra = false;
              };
              home = {
                interface = "eth3";
                zone = "home";
                static = {
                  ipv4 = ["192.168.10.1/24"];
                  ipv6 = ["2001:db8:3::1/64"];
                };
                ra = false;
              };
            };
            # A node behind the router: its default routes point at it.
            # Its uplink is eth2, a name no zone link of alpha has: the
            # cluster's one `devices` list is a list of names (G25).
            beta.settings.links.uplink = {
              interface = "eth2";
              zone = "lan";
              static = {
                ipv4 = ["192.168.1.2/24"];
                ipv6 = ["2001:db8:1::2/64"];
              };
              gateway = {
                ipv4 = "192.168.1.1";
                ipv6 = "2001:db8:1::1";
              };
              ra = false;
            };
          };
        };
        edge = {
          module.name = "router";
          module.input = "self";
          roles.router.machines.alpha.settings = {
            zones = {
              # the other nodes: the fabric's WireGuard arrives here
              servers = {
                dhcp = false;
                hostPorts = true;
              };
              # G32: the home zone and the cluster's pods and services
              # reach each other; its link is inside the fabric (D73).
              # Its networks are alpha's fabric origin (D77): towards
              # beta its hosts keep their own addresses
              home.fabric = true;
            };
            dns = {
              upstream = [internet4];
              records."service.test" = internet4;
            };
          };
        };
        # no upstream BGP peer: a home network has none
        mesh.roles = {
          spine.machines.alpha.settings.border = null;
          leaf.machines.beta.settings.border = null;
        };
      };
    };

    nodes = {
      alpha = {
        imports = [(node "alpha")];
        virtualisation.vlans = [
          1
          2
          3
        ];
        # a listener on every address: what the WAN must not reach
        services.openssh.enable = true;
      };
      beta = {
        imports = [(node "beta")];
        # eth1 is on a network of its own and stays unused
        virtualisation.vlans = [
          9
          1
        ];
      };
      # the body's foreign FRR host: here a machine in zone servers
      router = {pkgs, ...}: {
        imports = [body.nodes.router];
        environment.systemPackages = [pkgs.netcat];
      };
      internet = {pkgs, ...}: {
        imports = [host];
        virtualisation.vlans = [2];
        networking.ifstate.settings = {
          interfaces.eth1 = phys ["${internet4}/24" "${internet6}/64"];
          # the zones' IPv6 is routed, as an ISP routes a delegation
          routing.routes = [
            {
              to = "2001:db8:1::/64";
              via = wan6;
            }
            {
              to = "2001:db8:3::/64";
              via = wan6;
            }
          ];
        };
        systemd.services.echo = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${echo pkgs [80]}";
        };
      };
      client = {
        imports = [host];
        virtualisation.vlans = [3];
        networking.ifstate.settings = {
          interfaces.eth1 = phys ["${clientAddr4}/24" "${clientAddr6}/64"];
          routing.routes = [
            {
              to = "0.0.0.0/0";
              via = "192.168.10.1";
            }
            {
              to = "::/0";
              via = "2001:db8:3::1";
            }
          ];
        };
      };
    };

    testScript = ''
      import base64
      import ipaddress
      import json
      import re
      import textwrap

      ${import ../../../../tests/suite-lib.nix}
      ${import ../../../../tests/ifstate-noop.nix}

      K = "KUBECONFIG=${kubeconfig}"
      NODES = {"alpha": alpha, "beta": beta}
      WAN4 = "${wan4}"
      WAN6 = "${wan6}"
      INTERNET4 = "${internet4}"
      INTERNET6 = "${internet6}"
      CLIENT4 = "${clientAddr4}"
      CLIENT6 = "${clientAddr6}"
      # the fabric peer and Cilium's local session, both address families
      BGP_ALL_UP = "vtysh -c 'show bgp summary json' | jq -e '[.[] | (.peers // {}) | to_entries[] | .value.state] | length >= 2 and all(. == \"Established\")' >/dev/null"
      ips: dict[str, list[str]] = {}


      def address(text):
          parsed = ipaddress.ip_address(text.strip().strip("[]").split("%")[0])
          return getattr(parsed, "ipv4_mapped", None) or parsed


      def kubectl(args, timeout=60):
          return alpha.succeed(f"{K} timeout {timeout} kubectl {args}")


      def pod_exec(node, command, timeout=40):
          status, out = alpha.execute(f"{K} timeout {timeout} kubectl exec anchor-{node} -- {command} 2>&1")
          return status, out.strip()


      def anchor(node, name="anchor", labels=""):
          """A pod pinned to `node` that serves HTTP on 8080; records its addresses."""
          overrides = json.dumps({"spec": {"nodeSelector": {"kubernetes.io/hostname": node}}})
          kubectl(f"run {name}-{node} --restart=Never --image=busybox:1.36.1 --image-pull-policy=Never --labels=app={name}-{node}{labels} --overrides='{overrides}' -- httpd -f -p 8080")
          alpha.wait_until_succeeds(f"{K} kubectl wait --for=condition=Ready pod/{name}-{node} --timeout=60s", timeout=300)
          pod = json.loads(kubectl(f"get pod {name}-{node} -o json"))
          assert pod["spec"]["nodeName"] == node, pod["spec"]["nodeName"]
          ips[node if name == "anchor" else f"{name}-{node}"] = [ip["ip"] for ip in pod["status"]["podIPs"]]


      def pod4(node):
          return next(ip for ip in ips[node] if ":" not in ip)


      def home_reaches(target, when):
          """The home client's HTTP request to a pod address: (reached, detail)."""
          status, out = client.execute(f"curl -s --max-time 8 -o /dev/null -w '%{{http_code}}' http://{target}:8080/")
          return status == 0 and out.strip() in ("200", "404"), f"{when}: rc={status}, HTTP {out.strip()!r}"


      def agent(node, command):
          pod = kubectl(f"-n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName={node} -o name").strip()
          return kubectl(f"-n kube-system exec {pod} -c cilium-agent -- {command}")


      def masquerade_devices(node):
          lines = [line.strip() for line in agent(node, "cilium-dbg status --verbose").splitlines() if line.strip().startswith("Masquerading:")]
          assert len(lines) == 1 and "BPF" in lines[0], lines
          print(f"FINDING {node}: {lines[0]}")
          match = re.search(r"\[([^\]]*)\]", lines[0])
          assert match is not None, lines[0]
          return sorted(device.strip() for device in match.group(1).split(","))


      def page(target):
          host = f"[{target}]" if ":" in target else target
          return f"curl -sg --max-time 8 http://{host}/"


      def seen_by_internet(machine, target=INTERNET4):
          """The source address the internet host saw."""
          return address(machine.succeed(page(target)).splitlines()[-1])


      def pod_seen(node):
          status, out = pod_exec(node, f"wget -T 8 -qO- http://{INTERNET4}/")
          assert status == 0, f"pod on {node}: rc={status}\n{out}"
          return address(out.splitlines()[-1])


      def egress(when):
          """Everything behind the router leaves with the WAN's IPv4
          address; IPv6 is routed with the sender's own address."""
          wan = address(WAN4)
          got = {
              "alpha's pod": pod_seen("alpha"),
              "beta's host": seen_by_internet(beta),
              "beta's pod": pod_seen("beta"),
              "the home client": seen_by_internet(client),
              "alpha itself": seen_by_internet(alpha),
          }
          assert all(seen == wan for seen in got.values()), f"{when}: the IPv4 internet saw {got}"
          seen = seen_by_internet(client, INTERNET6)
          assert seen == address(CLIENT6), f"{when}: the IPv6 internet saw the home client as {seen}"
          seen = seen_by_internet(beta, INTERNET6)
          assert seen == address("2001:db8:1::2"), f"{when}: the IPv6 internet saw beta as {seen}"


      def refusals(when):
          """Default deny, with a cluster on the router."""
          # zone to zone: home may not open flows to servers
          router.succeed("ping -c1 -W2 192.168.1.2")
          client.fail("ping -c1 -W2 192.168.1.2")
          # the WAN reaches nothing of the router or of the cluster
          for port in [22, 53, 6443, 10250, 2379]:
              internet.fail(f"nc -z -w3 {WAN4} {port}")
              internet.fail(f"nc -z -w3 {WAN6} {port}")
          # a zone reaches the router's SSH and its own resolver, and not
          # the cluster's ports: those are open on the fabric only
          router.succeed("nc -z -w3 192.168.1.1 22")
          client.succeed("nc -z -w3 192.168.10.1 22")
          answer = router.succeed("dig +short +time=2 +tries=2 service.test @192.168.1.1").strip()
          assert answer == INTERNET4, f"{when}: {answer}"
          for port in [6443, 10250, 2379]:
              router.fail(f"nc -z -w3 192.168.1.1 {port}")
              client.fail(f"nc -z -w3 192.168.10.1 {port}")
          # the home zone (`fabric = true`) reaches pods on both nodes: the
          # pods labelled `clan.lol/outside=allow` (H21)
          for name in NODES:
              alpha.succeed("rm -f /tmp/trace; systemd-run --unit=trace -p StandardOutput=file:/tmp/trace /run/current-system/sw/bin/timeout 12 /run/current-system/sw/bin/tcpdump -ni any -c 40 tcp port 8080 and host " + CLIENT4)
              status, out = client.execute(f"curl -s --max-time 8 -o /dev/null -w '%{{http_code}}' http://{pod4('open-' + name)}:8080/")
              if status != 0 or out.strip() not in ("200", "404"):
                  alpha.execute("sleep 5")
                  print(f"FINDING {when}: the home client to the pod on {name}: rc={status} {out!r}; alpha saw:\n" + alpha.execute("cat /tmp/trace")[1])
                  print(agent("alpha", "cilium-dbg bpf ct list global 2>/dev/null | grep -F " + CLIENT4 + " | head -n 10 || true"))
                  print(alpha.execute("conntrack -L 2>/dev/null | grep -F " + CLIENT4 + "; nft list chain inet router forward; ip route get " + CLIENT4 + " from " + pod4('open-' + name) + " iif cilium_host")[1])
              alpha.execute("systemctl stop trace.service 2>/dev/null")
              assert status == 0 and out.strip() in ("200", "404"), f"{when}: the home client to the pod on {name}: rc={status}, HTTP {out}"
          # zone servers has no such permission: a host there that is no
          # node does not reach a pod, though it has a route
          for name in NODES:
              router.succeed(f"ip route replace {pod4(name)}/32 via 192.168.1.1")
              router.fail(f"curl -s --max-time 4 -o /dev/null http://{pod4(name)}:8080/")


      with state_dump_on_failure(
          [alpha, beta, client, internet],
          extra=[
              f"{K} kubectl get nodes,pods -A -o wide",
              "nft list table inet router",
              "nft list table inet nixos-fw",
              "vtysh -c 'show bgp summary'",
              "wg show",
              "conntrack -L 2>/dev/null | tail -n 40",
          ],
      ):
          start_all()

          with subtest("versions; both firewalls are loaded on the router"):
              for machine in [internet, client]:
                  machine.wait_for_unit("multi-user.target", timeout=300)
              internet.wait_until_succeeds("ss -tln | grep ':80 ' >/dev/null", timeout=120)
              for machine in NODES.values():
                  machine.wait_for_unit("multi-user.target", timeout=300)
                  print_versions(machine, ["kernel", "ifstate", "${distro}", "frr", "nftables"])
              for unit in ["nftables.service", "coredns.service", "kea-dhcp4-server.service"]:
                  alpha.wait_for_unit(unit, timeout=120)
              tables = sorted(alpha.succeed("nft list tables").strip().split("\n"))
              print(f"FINDING nftables tables on a router that is a node: {tables}")
              for table in ["table inet router", "table inet nixos-fw"]:
                  assert table in tables, tables
              observe("the router's table", alpha, "nft list table inet router")

          with subtest("the cluster comes up through the router's firewall; the WAN is a Cilium device (D71)"):
              alpha.wait_for_unit("k3s.service", timeout=600)
              beta.wait_for_unit("k3s.service", timeout=600)
              alpha.wait_until_succeeds(f"{K} kubectl wait --for=condition=Ready node/alpha node/beta --timeout=120s", timeout=900)
              alpha.wait_until_succeeds(f"{K} kubectl wait -n kube-system --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=300)
              alpha.wait_until_succeeds(f"{K} kubectl get serviceaccount default", timeout=120)
              for machine in NODES.values():
                  machine.wait_until_succeeds(BGP_ALL_UP, timeout=300)
              config = json.loads(kubectl("-n kube-system get configmap cilium-config -o json"))["data"]
              devices = config["devices"].split()
              print(f"FINDING Cilium devices: {devices}")
              assert "eth2" in devices, devices
              # a zone link is not the cluster's: the router judges it
              assert "eth1" not in devices and "eth3" not in devices, devices
              # beta's default-route link (eth2 there) carries its pods
              assert "eth2" in masquerade_devices("beta")
              assert "eth2" in masquerade_devices("alpha")
              # the fabric's WireGuard arrived on the zone link
              hits = alpha.succeed("nft list chain inet router input | grep 'host ports'")
              print(f"FINDING the router's host-port rules:\n{hits.rstrip()}")
              print("ROUTER_KUBE_CLUSTER_OK")

          with subtest("IPv4 leaves with the WAN address: pods, nodes and a LAN client; IPv6 is routed"):
              for name in NODES:
                  anchor(name)
                  # H21: a pod that takes traffic from outside the cluster
                  anchor(name, "open", ",clan.lol/outside=allow")
              print(f"FINDING pod addresses: {ips}")
              egress("first")
              # which of the two masquerades carried beta's pod
              flows = alpha.succeed(f"conntrack -L -p tcp --dst {INTERNET4} 2>/dev/null | tail -n 12 || true")
              print(f"FINDING alpha's conntrack entries towards the internet host:\n{flows.rstrip()}")
              for name in NODES:
                  status, out = pod_exec(name, f"wget -T 8 -qO- http://[{INTERNET6}]/")
                  print(f"FINDING IPv6 from the pod on {name}: rc={status}, the internet saw {out.splitlines()[-1] if out else None!r}")
              print("ROUTER_KUBE_EGRESS_OK")

          with subtest("default deny holds with a cluster on the router: zones, the WAN, pods"):
              refusals("first")
              print("ROUTER_KUBE_DENY_OK")

          with subtest("H21: a host of the fabric zone is world for Cilium: labelled pods only"):
              with soft_checks("H21") as check:
                  policies = alpha.execute(f"{K} kubectl get ciliumclusterwidenetworkpolicies -o name 2>&1")[1].strip()
                  print(f"FINDING Cilium's clusterwide policies: {policies!r}")
                  # the positive control: the same client reaches a
                  # labelled pod on each node, so a refusal below is the
                  # policy's and not a broken path
                  for name in NODES:
                      reached, detail = home_reaches(pod4("open-" + name), f"labelled pod on {name}")
                      check(reached, f"control: the home client reaches the labelled pod on {name}", detail)
                  # the verdict: alpha's own unlabelled pod refuses it (the
                  # router does not translate towards Cilium's links)
                  reached, detail = home_reaches(pod4("alpha"), "unlabelled pod on alpha")
                  check(not reached, "the home client does not reach an unlabelled pod on the router's node", detail)
                  # The other node (round 73): the home zone's networks are
                  # alpha's fabric origin (SPEC.md D77), so the flow reaches
                  # beta with the client's own address, untranslated. The
                  # control: beta sees the client's address on the way to
                  # its labelled pod.
                  beta.succeed("rm -f /tmp/h21; systemd-run --unit=h21 -p StandardOutput=file:/tmp/h21 /run/current-system/sw/bin/timeout 15 /run/current-system/sw/bin/tcpdump -nli any -c 4 tcp port 8080 and src host " + CLIENT4)
                  beta.wait_until_succeeds("systemctl is-active h21.service >/dev/null && sleep 1", timeout=10)
                  reached, detail = home_reaches(pod4("open-beta"), "labelled pod on beta, traced")
                  beta.execute("sleep 2; systemctl stop h21.service 2>/dev/null")
                  seen = beta.execute("cat /tmp/h21")[1]
                  check(reached and CLIENT4 in seen, "control: the home client's own address arrives on beta", f"{detail}; beta saw: {seen.strip()[:300]!r}")
                  reached, detail = home_reaches(pod4("beta"), "unlabelled pod on beta")
                  check(not reached, "the home client does not reach an unlabelled pod on another node", detail)
                  # D79: the zone's networks are default allowed sources of
                  # a Service front (derived from the router's fabric
                  # origin): admission takes a LoadBalancer Service whose
                  # ranges name the home zone, and refuses one that names a
                  # network nobody declared (the control)
                  def dry_run(ranges):
                      service = json.dumps({"apiVersion": "v1", "kind": "Service", "metadata": {"name": "h21-ranges", "namespace": "default"}, "spec": {"type": "LoadBalancer", "selector": {"app": "none"}, "ports": [{"port": 8080}], "loadBalancerSourceRanges": ranges}})
                      return alpha.execute(f"echo '{service}' | {K} kubectl apply --dry-run=server -f - 2>&1")
                  status, out = dry_run(["192.168.10.0/24", "2001:db8:3::/64"])
                  check(status == 0, "admission takes a Service whose ranges are the fabric zone's networks", out.strip())
                  status, out = dry_run(["203.0.113.0/24"])
                  check(status != 0 and "allowed sources" in out, "control: admission refuses a range outside the allowed sources", out.strip())
              print("ROUTER_KUBE_H21_OK")

          with subtest("sender-truth probe X-5: zone source validation on the router"):
              def finding(key, detail):
                  print(f"FINDING {key}: {detail}")

              def tried(key, fn):
                  try:
                      return fn()
                  except Exception as error:
                      finding(key, f"probe error: {str(error)[:900]}")
                      return None

              def sh(machine, cmd, limit=1800):
                  code, out = machine.execute(f"( {cmd} ) 2>&1")
                  return f"rc={code} {out.strip()[:limit]}"

              def pod_ns(node, ip):
                  return node.succeed(f"for ns in $(ip netns list | awk '{{print $1}}'); do ip -n $ns -4 -o addr 2>/dev/null | grep -F ' {ip}/' >/dev/null && echo $ns; done; true").strip()

              def pod6(key):
                  return next(ip for ip in ips[key] if ":" in ip)

              client.succeed("sysctl -w net.ipv4.conf.all.arp_ignore=1 net.ipv4.conf.all.arp_announce=2")
              fabric4 = {name: kubectl(f"get node {name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'").split() for name in NODES}
              finding("X5 info", f"pods {ips}; node addresses {fabric4}; zone link rules: {sh(alpha, 'nft list table inet router | grep -E eth3 | head -n 20', 2500)}")
              finding("X5 info rpfilter", sh(alpha, "nft list chain inet nixos-fw rpfilter"))
              alpha4 = next(ip for ip in fabric4["alpha"] if ":" not in ip)
              beta4 = next(ip for ip in fabric4["beta"] if ":" not in ip)
              SOURCES4 = [
                  ("real", CLIENT4),
                  ("a pod of alpha", pod4("alpha")),
                  ("the labelled pod of beta", pod4("open-beta")),
                  ("alpha's node address", alpha4),
                  ("beta's node address", beta4),
                  ("a servers-zone address", "192.168.1.77"),
              ]
              SOURCES6 = [("a pod of alpha (IPv6)", pod6("alpha"))]

              def attack(label):
                  def run():
                      target, target6 = pod4("beta"), pod6("beta")
                      ns = pod_ns(beta, target)
                      beta.execute("systemctl stop st-cap 2>/dev/null; systemctl reset-failed st-cap 2>/dev/null; rm -f /tmp/st-cap")
                      beta.succeed(f"systemd-run --unit=st-cap $(command -v ip) netns exec {ns} $(command -v tcpdump) -pUni eth0 -w /tmp/st-cap 'dst host {target} or dst host {target6}'")
                      beta.wait_until_succeeds("test -s /tmp/st-cap", timeout=20)
                      for _, src in SOURCES4:
                          if src != CLIENT4:
                              client.succeed(f"ip addr add {src}/32 dev lo")
                          client.execute(f"ping -c 2 -W 1 -I {src} {target}; nc -z -w 2 -s {src} {target} 8080")
                          if src != CLIENT4:
                              client.succeed(f"ip addr del {src}/32 dev lo")
                      for _, src in SOURCES6:
                          client.succeed(f"ip -6 addr add {src}/128 dev lo nodad")
                          client.execute(f"ping -6 -c 2 -W 1 -I {src} {target6}; nc -z -w 2 -s {src} {target6} 8080")
                          client.succeed(f"ip -6 addr del {src}/128 dev lo")
                      beta.execute("sleep 1; systemctl stop st-cap")
                      lines = beta.succeed("tcpdump -nr /tmp/st-cap 2>/dev/null || true").splitlines()
                      counts = {}
                      for name, src in SOURCES4 + SOURCES6:
                          counts[name] = sum(1 for line in lines if len(line.split()) > 2 and (line.split()[2] == src or line.split()[2].startswith(src + ".")))
                      finding(f"X5 [{label}] packets inside the UNLABELLED pod on beta, by the home client's forged source", counts)
                      # the router's own node: an unlabelled pod on alpha
                      target = pod4("alpha")
                      ns = pod_ns(alpha, target)
                      alpha.execute("systemctl stop st-cap 2>/dev/null; systemctl reset-failed st-cap 2>/dev/null; rm -f /tmp/st-cap")
                      alpha.succeed(f"systemd-run --unit=st-cap $(command -v ip) netns exec {ns} $(command -v tcpdump) -pUni eth0 -w /tmp/st-cap 'dst host {target}'")
                      alpha.wait_until_succeeds("test -s /tmp/st-cap", timeout=20)
                      for _, src in [("a pod of beta", pod4("beta")), ("beta's node address", beta4)]:
                          client.succeed(f"ip addr add {src}/32 dev lo")
                          client.execute(f"ping -c 2 -W 1 -I {src} {target}")
                          client.succeed(f"ip addr del {src}/32 dev lo")
                      alpha.execute("sleep 1; systemctl stop st-cap")
                      lines = alpha.succeed("tcpdump -nr /tmp/st-cap 2>/dev/null || true").splitlines()
                      finding(f"X5 [{label}] packets inside the UNLABELLED pod on alpha (the router's node), forged a pod of beta and beta's node address", len([line for line in lines if "ICMP echo request" in line]))
                  tried(f"X5 [{label}] attack", run)

              def controls(label):
                  def run():
                      res: dict[str, object] = {}
                      for name in NODES:
                          res[f"home client reaches the LABELLED pod on {name}"] = home_reaches(pod4("open-" + name), label)[0]
                          res[f"home client reaches the UNLABELLED pod on {name} (must be False)"] = home_reaches(pod4(name), label)[0]
                      res["home client: IPv4 to the internet (NAT44)"] = client.execute(f"curl -s --max-time 6 http://{INTERNET4}/")
                      res["home client: IPv6 to the internet (routed)"] = client.execute(f"curl -s --max-time 6 http://[{INTERNET6}]/")
                      res["home client: IPv6 to the labelled pod on beta"] = client.execute(f"curl -s --max-time 6 -o /dev/null -w '%{{http_code}}' http://[{pod6('open-beta')}]:8080/")
                      res["home client: DHCPv4 lease"] = "lease of 192.168.10." in client.execute("busybox udhcpc -i eth1 -n -q -f -t 5 -T 2 -s /run/current-system/sw/bin/true 2>&1")[1]
                      res["home client: the zone's resolver"] = client.execute("dig +short +time=2 +tries=2 service.test @192.168.10.1")
                      res["home client: IPv6 neighbour discovery of the router"] = client.execute("ip -6 neigh flush dev eth1; ping -6 -c 2 -W 2 2001:db8:3::1 >/dev/null")[0] == 0
                      res["pod on beta: IPv4 to the internet"] = pod_exec("beta", f"wget -T 8 -qO- http://{INTERNET4}/")[0] == 0
                      finding(f"X5 [{label}] controls", res)
                  tried(f"X5 [{label}] controls", run)

              attack("0 today")
              controls("0 today")

              # the fix: the router drops a zone link's packets whose source is not the zone's
              ZONE = """
                  table inet st-zone
                  delete table inet st-zone
                  table inet st-zone {
                    chain pre {
                      type filter hook prerouting priority raw - 10; policy accept;
                      iifname "eth3" ip saddr 0.0.0.0 udp sport 68 udp dport 67 accept comment "DHCPv4 discover"
                      iifname "eth3" ip saddr != { 192.168.10.0/24 } counter drop comment "zone home: source outside the zone (IPv4)"
                      iifname "eth3" ip6 saddr != { 2001:db8:3::/64, fe80::/10, ::/128 } counter drop comment "zone home: source outside the zone (IPv6)"
                    }
                  }
              """
              blob = base64.b64encode(textwrap.dedent(ZONE).encode()).decode()
              finding("X5 [fix] load", sh(alpha, f"echo {blob} | base64 -d > /run/st-zone.nft && nft -f /run/st-zone.nft && echo loaded"))
              attack("fix: zone source validation on the router")
              controls("fix: zone source validation on the router")
              finding("X5 [fix] counters", sh(alpha, "nft list table inet st-zone | grep counter"))
              alpha.execute("nft delete table inet st-zone")

              # the same idea on the RECEIVING node cannot work: the forged packet arrives on a fabric link, where pod sources are legal
              finding("X5 info where the forged packet arrives on beta", sh(beta, "ip -br link | grep -E 'wg|fab|rf' | head; ip route get " + pod4("alpha") + " | head -n 2"))
              attack("fix removed again (the gap is back)")


          with subtest("DHCPv4 and the zone's resolver answer through both firewalls"):
              out = client.succeed("busybox udhcpc -i eth1 -n -q -f -t 5 -T 2 -s /run/current-system/sw/bin/true 2>&1")
              print(f"FINDING udhcpc on the home zone:\n{out.rstrip()}")
              assert "lease of 192.168.10." in out, out
              answer = client.succeed("dig +short +time=2 +tries=2 service.test @192.168.10.1").strip()
              assert answer == INTERNET4, answer
              answer = client.succeed("dig +tcp +short +time=2 +tries=2 service.test @192.168.10.1").strip()
              assert answer == INTERNET4, answer
              # the other zone's resolver address is not this zone's
              client.fail("dig +short +time=2 +tries=1 service.test @192.168.1.1")
              internet.fail(f"dig +short +time=2 +tries=1 service.test @{WAN4}")

          with subtest("a NodePort does not answer on the WAN address (D69)"):
              # about D69, not source ranges: the namespace opts out of
              # the admission policy that refuses type NodePort (D78)
              kubectl("label --overwrite namespace default clan.lol/service-sources=any")
              kubectl("expose pod anchor-alpha --port=8080 --type=NodePort --name=np")
              kubectl("patch service np --type=json -p '[{\"op\":\"replace\",\"path\":\"/spec/ports/0/nodePort\",\"value\":30080}]'")
              config = json.loads(kubectl("-n kube-system get configmap cilium-config -o json"))["data"]
              print(f"FINDING Cilium nodeport-addresses: {config.get('nodeport-addresses')!r}")
              assert WAN4 not in config.get("nodeport-addresses", ""), config.get("nodeport-addresses")
              code = "curl -s --max-time 4 -o /dev/null -w '%{http_code}' "
              internal = [ip for ip in kubectl("get node alpha -o jsonpath='{.status.addresses[?(@.type==\"InternalIP\")].address}'").split() if ":" not in ip]
              assert internal, "alpha has no IPv4 node address"
              for ip in internal:
                  answer = beta.wait_until_succeeds(f"{code}http://{ip}:30080/ | grep -v '^000$'", timeout=60).strip()
                  print(f"FINDING the NodePort on {ip} answered beta with HTTP {answer}")
              status, answer = internet.execute(f"{code}http://{WAN4}:30080/")
              print(f"FINDING the NodePort on the WAN address from the internet: rc={status} code={answer!r}")
              assert answer.strip() == "000", answer
              kubectl("delete service np")

          with subtest("a restart of nftables and an IfState apply on the router: the cluster and the zones still work"):
              owned = alpha.succeed("nft -s list table inet router")
              alpha.succeed("systemctl restart nftables.service")
              assert alpha.succeed("nft -s list table inet router") == owned
              for machine in NODES.values():
                  machine.wait_until_succeeds(BGP_ALL_UP, timeout=120)
              alpha.wait_until_succeeds(f"{K} kubectl exec anchor-beta -- wget -T 5 -qO- http://{INTERNET4}/", timeout=120)
              egress("after an nftables restart")
              refusals("after an nftables restart")
              assert_ifstate_noop(alpha)
              egress("after an IfState apply")
              alpha.wait_until_succeeds(f"{K} kubectl wait --for=condition=Ready node/alpha node/beta --timeout=60s", timeout=120)
              for machine in [alpha, beta]:
                  machine.fail("systemctl --failed --no-legend | grep .")

      for machine in [alpha, beta]:
          print(f"FINDING guard drops on {machine.name} at the end of the suite: " + " | ".join(l.strip() for l in machine.succeed("nft list ruleset | awk '/^table inet (routed-fabric|kube)-/,/^}/' | grep 'counter packets [1-9]' || true").splitlines()))
      print("ROUTER_KUBE_OK")
    '';
  }
