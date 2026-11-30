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
{
  inputs,
  distro ? "k3s",
}: {
  lib,
  nodes,
  ...
}: let
  serverUnit =
    if distro == "k3s"
    then "k3s"
    else "rke2-server";
  agentUnit =
    if distro == "k3s"
    then "k3s"
    else "rke2-agent";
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
    name = "router-kube${lib.optionalString (distro != "k3s") "-${distro}"}";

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
              alpha.wait_for_unit("${serverUnit}.service", timeout=600)
              beta.wait_for_unit("${agentUnit}.service", timeout=600)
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

          # ---------------- probes of run C (2026-11-30) ----------------
          def finding(key, detail):
              print(f"FINDING {key}: {detail}")

          def sh(machine, cmd, limit=1500):
              code, out = machine.execute(f"( {cmd} ) 2>&1")
              return f"rc={code} {out.strip()[:limit]}"

          def tried(key, fn):
              try:
                  return fn()
              except Exception as error:
                  finding(key, f"probe error: {str(error)[:900]}")
                  return None

          def nft_load(machine, path, text):
              blob = __import__("base64").b64encode(text.encode()).decode()
              return sh(machine, f"echo {blob} | base64 -d > {path} && nft -f {path} && echo loaded")

          FABRIC_LINKS = alpha.succeed("ip -o link show | grep -oE 'rf[0-9a-f]{13}' | sort -u | tr '\\n' ' '").split()
          finding("C info alpha fabric links", FABRIC_LINKS)

          with subtest("probe C6: a default-deny forward table on the router that is a kube spine"):
              rf = ", ".join(f'"{link}"' for link in FABRIC_LINKS)
              pods = '"lxc*", "cilium_*"'
              table = f"""
                  table inet st-forward
                  delete table inet st-forward
                  table inet st-forward {{
                    chain forward {{
                      type filter hook forward priority filter - 10; policy drop;
                      ct state established,related counter accept comment "replies"
                      iifname {{ {pods} }} oifname {{ {pods} }} counter accept comment "pair pods-pods"
                      iifname {{ {pods} }} oifname {{ {rf} }} counter accept comment "pair pods-fabric"
                      iifname {{ {rf} }} oifname {{ {pods} }} counter accept comment "pair fabric-pods"
                      iifname {{ {rf} }} oifname {{ {rf} }} counter accept comment "pair fabric-fabric"
                      iifname {{ {pods} }} oifname "eth2" counter accept comment "pair pods-wan"
                      iifname "eth1" oifname "eth2" counter accept comment "pair servers-wan"
                      iifname "eth3" oifname "eth2" counter accept comment "pair home-wan"
                      iifname "eth3" oifname {{ {pods}, {rf} }} counter accept comment "pair home(fabric zone)-cluster"
                      iifname {{ {rf} }} oifname "eth2" counter accept comment "pair fabric-wan"
                      meta l4proto {{ icmp, ipv6-icmp }} counter comment "seen: icmp about to drop"
                      counter drop comment "forward: no declared pair"
                    }}
                  }}
              """
              finding("C6 load", nft_load(alpha, "/run/st-forward.nft", table))

              def c6_checks(label):
                  tried(f"C6 [{label}] egress", lambda: (egress(label), finding(f"C6 [{label}] egress", "all IPv4 seen as the WAN; IPv6 routed: PASS")))
                  tried(f"C6 [{label}] refusals", lambda: (refusals(label), finding(f"C6 [{label}] refusals and fabric-zone reach", "PASS")))
                  for name in NODES:
                      finding(f"C6 [{label}] home -> labelled pod on {name}", home_reaches(pod4("open-" + name), "labelled"))
                      finding(f"C6 [{label}] home -> UNLABELLED pod on {name} (must be False)", home_reaches(pod4(name), "unlabelled"))
                  finding(f"C6 [{label}] beta host -> alpha's pod", sh(beta, f"nc -z -w 3 {pod4('alpha')} 8080"))
                  finding(f"C6 [{label}] counters", sh(alpha, "nft list table inet st-forward | grep -E 'counter packets' | sed -E 's/^ +//'", 3000))

              c6_checks("forward table on")
              # an undeclared pair: a hand route through alpha from zone servers to zone home
              finding("C6 servers -> home through alpha (router's own deny AND the table)", sh(router, "ip route replace 192.168.10.0/24 via 192.168.1.1; ping -c 2 -W 1 192.168.10.10"))
              finding("C6 counters at the end", sh(alpha, "nft list table inet st-forward | grep -E 'counter packets' | sed -E 's/^ +//'", 3000))
              alpha.execute("nft delete table inet st-forward")
              router.execute("ip route del 192.168.10.0/24 via 192.168.1.1")

          with subtest("probe C5: fabric fail closed on a kube node (pod CIDR, VIP block, fabric origin)"):
              pools = tried("C5 pools", lambda: json.loads(kubectl("get ciliumpodippools -o json"))) or {"items": []}
              lbpools = tried("C5 lb pools", lambda: json.loads(kubectl("get ciliumloadbalancerippools -o json"))) or {"items": []}
              pod_cidrs = sorted({c for p in pools["items"] for c in (p["spec"].get("ipv4") or {}).get("cidrs", [])})
              lb_blocks = sorted({b.get("cidr") for p in lbpools["items"] for b in p["spec"].get("blocks", []) if b.get("cidr") and ":" not in b.get("cidr")})
              finding("C5 contract", f"pod CIDRs {pod_cidrs}; LB blocks {lb_blocks}; fabric origin 192.168.10.0/24")
              if not pod_cidrs:
                  pod_cidrs = [str(ipaddress.ip_network(pod4("alpha") + "/16", strict=False))]
              vip = str(ipaddress.ip_network(lb_blocks[0]).network_address + 10) if lb_blocks else "198.18.250.10"
              targets = [("alpha's pod", pod4("alpha")), ("a VIP of the LB block", vip), ("the fabric origin (home client)", CLIENT4)]
              beta_rf = beta.succeed("ip -o link show | grep -oE 'rf[0-9a-f]{13}' | sort -u | tr '\\n' ' '").split()

              def leaks(label):
                  res = {}
                  for name, target in targets:
                      beta.execute("systemctl stop c5cap 2>/dev/null; systemctl reset-failed c5cap 2>/dev/null; rm -f /tmp/c5cap")
                      beta.succeed(f"systemd-run --unit=c5cap $(command -v tcpdump) -pni eth2 -Q out -w /tmp/c5cap 'dst host {target}'")
                      beta.wait_until_succeeds("test -s /tmp/c5cap", timeout=20)
                      route = beta.execute(f"ip route get {target} 2>&1")[1].strip().replace(chr(10), " ")
                      beta.execute(f"ping -c 3 -W 1 {target}; nc -z -w 2 {target} 8080")
                      beta.execute("sleep 1; systemctl stop c5cap")
                      count = len(beta.succeed("tcpdump -nr /tmp/c5cap 2>/dev/null || true").strip().splitlines())
                      res[name] = f"{count} packets out of eth2; route [{route[:110]}]"
                  finding(f"C5 [{label}] packets that left beta by its LAN link", res)

              tried("C5 up", lambda: leaks("BGP up (control)"))
              for link in beta_rf:
                  beta.succeed(f"ip link set {link} down")
              moved = seconds_until(beta, f"ip route get {pod4('alpha')} | grep -E 'dev eth2|unreachable' >/dev/null", limit=120, interval=2)
              finding("C5 BGP routes gone on beta after the links went down", f"after {moved} s")
              tried("C5 down", lambda: leaks("BGP down, as rendered today (the gap?)"))

              # the fix: unreachable aggregates for the whole contract + an egress set
              contract = pod_cidrs + lb_blocks + ["192.168.10.0/24"]
              for cidr in contract:
                  beta.execute(f"ip route replace unreachable {cidr} metric 4294967000")
              elems = ", ".join(contract)
              fix = f"""
                  table inet st-fc
                  delete table inet st-fc
                  table inet st-fc {{
                    chain out {{
                      type filter hook output priority filter; policy accept;
                      oifname "eth2" ip daddr {{ {elems} }} counter drop comment "contract destination on a link outside the fabric"
                    }}
                    chain fwd {{
                      type filter hook forward priority filter; policy accept;
                      oifname "eth2" ip daddr {{ {elems} }} counter drop comment "contract destination on a link outside the fabric"
                    }}
                  }}
              """
              finding("C5 fix load", nft_load(beta, "/run/st-fc.nft", fix))
              tried("C5 fix", lambda: leaks("BGP down, FIX: aggregates + egress set"))
              finding("C5 fix egress drops", sh(beta, "nft list table inet st-fc | grep counter"))

              for link in beta_rf:
                  beta.succeed(f"ip link set {link} up")
              back = seconds_until(beta, BGP_ALL_UP, limit=240, interval=3)
              finding("C5 BGP back with the fix in place", f"after {back} s")
              tried("C5 up+fix", lambda: leaks("BGP up again, FIX in place"))
              finding("C5 controls with the fix", {
                  "beta host -> alpha's pod": sh(beta, f"nc -z -w 3 {pod4('alpha')} 8080"),
                  "beta host -> its own pod": sh(beta, f"nc -z -w 3 {pod4('beta')} 8080"),
                  "beta's pod -> alpha's pod": pod_exec("beta", f"wget -T 5 -qO- http://{pod4('alpha')}:8080/ >/dev/null && echo ok")[1][-40:],
                  "alpha's pod -> beta's pod": pod_exec("alpha", f"wget -T 5 -qO- http://{pod4('beta')}:8080/ >/dev/null && echo ok")[1][-40:],
                  "home -> labelled pod on beta": home_reaches(pod4("open-beta"), "labelled"),
                  "beta's routes for the contract": sh(beta, "ip route | grep -E 'unreachable|bgp' | head -n 12", 900),
              })
              tried("C5 egress with the fix", lambda: (egress("C5 fix"), finding("C5 egress with the fix", "PASS")))
              for cidr in contract:
                  beta.execute(f"ip route del unreachable {cidr} metric 4294967000")
              beta.execute("nft delete table inet st-fc")

      for machine in [alpha, beta]:
          print(f"FINDING guard drops on {machine.name} at the end of the suite: " + " | ".join(l.strip() for l in machine.succeed("nft list ruleset | awk '/^table inet (routed-fabric|kube)-/,/^}/' | grep 'counter packets [1-9]' || true").splitlines()))
      print("ROUTER_KUBE_OK")
    '';
  }
