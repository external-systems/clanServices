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
      # The control of the source filter phase: detach exactly the
      # filter. `bpftool net detach` names no program, and Cilium's are
      # on the same hook.
      (pkgs.writeShellScriptBin "detach-source-filter" ''
        exec ${pkgs.python3}/bin/python3 -c 'import importlib.util, sys
        spec = importlib.util.spec_from_file_location("source_filter", "${../../../guards/source-filter.py}")
        tool = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tool)
        tool.detach(tool.PROG, sys.argv[1])' "$1"
      '')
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
      import ipaddress
      import json
      import re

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
              # A zone link is not the cluster's: the router judges it.
              # But for a zone with `fabric = true` (home, eth3): its
              # guests reach the private LoadBalancers that name the
              # zone, and Cilium serves a VIP only on its devices
              # (DP-K23).
              assert "eth1" not in devices and "eth3" in devices, devices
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

          with subtest("DP-K23: a guest of the fabric zone reaches the private LoadBalancers that name its zone, and nothing else"):
              # Two DaemonSets (one labelled for the outside) and three
              # LoadBalancers from the fabric pool. The guest is `world`
              # for Cilium: a Service meant for guests names the zone in
              # its source ranges and its backends carry the label.
              def workload(name, labels):
                  return {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": name, "namespace": "default"},
                          "spec": {"selector": {"matchLabels": {"app": name}},
                                   "template": {"metadata": {"labels": {"app": name, **labels}},
                                                "spec": {"containers": [{"name": "web", "image": "busybox:1.36.1", "imagePullPolicy": "Never",
                                                                         "command": ["httpd", "-f", "-p", "8080", "-h", "/tmp"]}]}}}}

              def balancer(name, selector, vip, ranges):
                  return {"apiVersion": "v1", "kind": "Service",
                          "metadata": {"name": name, "namespace": "default", "labels": {"clan.lol/pool": "k3s-fabric"}, "annotations": {"lbipam.cilium.io/ips": vip}},
                          "spec": {"type": "LoadBalancer", "loadBalancerClass": "io.cilium/bgp-control-plane", "externalTrafficPolicy": "Local",
                                   "selector": {"app": selector}, "ports": [{"port": 80, "targetPort": 8080}], "loadBalancerSourceRanges": ranges}}

              def applied(obj):
                  alpha.succeed(f"cat > /tmp/k23-{obj['metadata']['name']}.json <<'EOF'\n{json.dumps(obj)}\nEOF")
                  alpha.succeed(f"{K} kubectl apply -f /tmp/k23-{obj['metadata']['name']}.json")

              def http_code(machine, vip):
                  status, out = machine.execute(f"curl -s --max-time 6 -o /dev/null -w '%{{http_code}}' http://{vip}/")
                  return status, out.strip()

              zone = ["192.168.10.0/24", "2001:db8:3::/64"]
              for obj in [
                  workload("k23-web", {}),
                  workload("k23-open", {"clan.lol/outside": "allow"}),
                  balancer("k23-zone-plain", "k23-web", "172.16.1.95", zone),
                  balancer("k23-zone-open", "k23-open", "172.16.1.96", zone),
                  balancer("k23-other", "k23-open", "172.16.1.97", ["192.168.1.3/32"]),
              ]:
                  applied(obj)
              alpha.wait_until_succeeds(f"{K} kubectl rollout status ds/k23-web --timeout=10s && {K} kubectl rollout status ds/k23-open --timeout=10s", timeout=240)
              alpha.wait_until_succeeds(f"{K} kubectl get svc k23-zone-open -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}' | grep 172.16.1.96 >/dev/null", timeout=120)
              alpha.wait_until_succeeds(f"{K} kubectl get svc k23-other -o jsonpath='{{.status.loadBalancer.ingress[0].ip}}' | grep 172.16.1.97 >/dev/null", timeout=120)
              client.wait_until_succeeds("curl -s --max-time 6 -o /dev/null http://172.16.1.96/", timeout=90)
              for vip in ["172.16.1.95", "172.16.1.96", "172.16.1.97"]:
                  router.succeed(f"ip route replace {vip}/32 via 192.168.1.1")
              with soft_checks("K23") as check:
                  status, code = http_code(client, "172.16.1.96")
                  check(status == 0 and code in ("200", "404"), "the guest reaches the LoadBalancer that names its zone (labelled backends)", f"rc={status} http={code}")
                  status, code = http_code(client, "172.16.1.95")
                  check(status != 0, "the same Service shape with unlabelled backends is refused: a guest is `world` (H21)", f"rc={status} http={code}")
                  status, code = http_code(client, "172.16.1.97")
                  check(status != 0, "a LoadBalancer whose source ranges do not name the zone is refused", f"rc={status} http={code}")
                  status, code = http_code(router, "172.16.1.96")
                  check(status != 0, "a host of a zone without `fabric` reaches no LoadBalancer, also with a route", f"rc={status} http={code}")
                  for name in NODES:
                      reached, detail = home_reaches(pod4(name), f"unlabelled pod on {name}, the zone link a Cilium device")
                      check(not reached, f"the guest still reaches no unlabelled pod on {name}", detail)
                  devices = [line.strip() for line in agent("alpha", "cilium-dbg status --verbose").splitlines() if "Devices" in line or "Masquerading" in line]
                  print(f"FINDING K23 Cilium on the router: {devices}")
              refusals("the fabric zone's link is a Cilium device")
              for vip in ["172.16.1.95", "172.16.1.96", "172.16.1.97"]:
                  router.succeed(f"ip route del {vip}/32")
              alpha.succeed(f"{K} kubectl delete svc k23-zone-plain k23-zone-open k23-other; {K} kubectl delete ds k23-web k23-open")
              print("ROUTER_KUBE_GUEST_LB_OK")

          with subtest("DP-S1, DP-S2: a zone host that forges a pod's address reaches no pod: the source filter ahead of Cilium"):
              # The home zone's link is a Cilium device (DP-K23): eBPF hands
              # a packet for a local pod over before netfilter sees it. An
              # own filter, first on that link's ingress, drops a source
              # that only the inside may carry (a pod, a member, a fabric
              # address). The zone's own networks are at home there.
              filter_config = alpha.succeed("systemctl cat clan-source-filter.service | grep -o '/nix/store/[^ ]*clan-source-filter.json' | head -n1").strip()
              alpha.succeed(f"clan-source-filter check {filter_config}")
              link = alpha.succeed("ip -o -4 addr show | awk '$4 ~ /^192.168.10.1\\// {print $2}'").strip()
              forged, target = pod4("beta"), pod4("alpha")
              pod_ns = alpha.succeed(f"for ns in $(ip netns list | awk '{{print $1}}'); do ip -n $ns -4 -o addr 2>/dev/null | grep -F ' {target}/' >/dev/null && echo $ns; done; true").strip()
              assert pod_ns and "\n" not in pod_ns, f"no namespace for the pod {target}: {pod_ns!r}"

              def forged_arrivals(tag):
                  """Echo requests with a pod's source, sent by the zone host, seen inside the target pod."""
                  alpha.succeed(f"rm -f /tmp/{tag}; systemd-run --unit={tag} ip netns exec {pod_ns} $(command -v tcpdump) -pUnli eth0 -w /tmp/{tag} 'icmp[icmptype] == icmp-echo and src host {forged}'")
                  alpha.succeed("sleep 2")
                  client.execute(f"ping -c 3 -W 1 -I {forged} {target}")
                  alpha.succeed(f"sleep 2; systemctl stop {tag}")
                  return int(alpha.succeed(f"tcpdump -nr /tmp/{tag} 2>/dev/null | wc -l").strip())

              client.succeed(f"ip addr add {forged}/32 dev lo")
              try:
                  with soft_checks("source filter") as check:
                      reached, detail = home_reaches(pod4("open-alpha"), "the labelled pod on alpha, the client's own address")
                      check(reached, "control: the zone host reaches a labelled pod with its own address", detail)
                      hits = alpha.succeed("clan-source-filter hits").strip()
                      arrived = forged_arrivals("forged-filtered")
                      check(arrived == 0, "with the filter no forged packet arrives in the pod", f"{arrived} packets; hits before: {hits}; after: {alpha.succeed('clan-source-filter hits').strip()}")
                      # the attack is real: with the filter detached (the verifier
                      # stopped, or it would put the filter back within a second)
                      alpha.succeed(f"systemctl stop clan-guard-verifier.service && detach-source-filter {link}")
                      arrived = forged_arrivals("forged-open")
                      check(arrived >= 1, "control: without the filter the forged packets arrive in the pod", f"{arrived} packets")
                      alpha.succeed("systemctl start clan-guard-verifier.service")
                      back = seconds_until(alpha, f"clan-source-filter check {filter_config}", limit=20)
                      check(back is not None, "the verifier attaches the filter again (DP-S5)", f"after {back} s")
                      arrived = forged_arrivals("forged-again")
                      check(arrived == 0, "and the forged source is refused again", f"{arrived} packets")
              finally:
                  alpha.execute("systemctl start clan-guard-verifier.service")
                  client.succeed(f"ip addr del {forged}/32 dev lo")
              print("ROUTER_KUBE_SOURCE_FILTER_OK")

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
              # Type LoadBalancer: admission refuses type NodePort in every
              # namespace (DP-K3). It names no pool: no address, a NodePort
              # for the default ranges, on the node that runs the pod.
              kubectl("expose pod anchor-alpha --port=8080 --type=LoadBalancer --name=np")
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
