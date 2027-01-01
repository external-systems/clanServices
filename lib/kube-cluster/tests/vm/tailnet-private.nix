# The pool `private` (D302): Services for the people of the tailnet.
#
#   head     Headscale
#   alpha    the server, which announces the whole pool, and the entry of
#            the public addresses
#   beta, gamma  workers
#   guest    a device of ann, a super-admin
#   dev      a device of dan, a developer
#   probe    a tagged machine that is no node
#   client   a stranger on the underlay
{
  lib,
  distro,
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta" "gamma"];
    guests = ["dev" "guest" "probe"];
    entries = ["alpha"];
  };
  inherit (base) vip4 vip6;
  # Each port answers with the address it sees.
  app = builtins.toJSON {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = {
      name = "app";
      namespace = "people";
    };
    spec = {
      replicas = 1;
      selector.matchLabels.app = "app";
      strategy.rollingUpdate = {
        maxSurge = 1;
        maxUnavailable = 0;
      };
      template = {
        metadata.labels = {
          app = "app";
          "clan.lol/outside" = "tailnet";
        };
        spec = {
          nodeSelector."kubernetes.io/hostname" = "beta";
          terminationGracePeriodSeconds = 5;
          tolerations = [{operator = "Exists";}];
          affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
            {
              topologyKey = "kubernetes.io/hostname";
              labelSelector.matchLabels.app = "app";
            }
          ];
          containers = [
            {
              name = "app";
              image = "busybox:1.36.1";
              imagePullPolicy = "IfNotPresent";
              command = ["sh" "-c" "mkdir -p /tmp/cgi-bin && printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho $REMOTE_ADDR\\n' > /tmp/cgi-bin/ip && chmod +x /tmp/cgi-bin/ip && tcpsvd -E :: 9000 sh -c 'echo tcp' & udpsvd :: 9001 sh -c 'head -n 1 > /dev/null; echo $UDPREMOTEADDR' & trap 'sleep 2; exit' TERM; httpd -f -p 8080 -h /tmp & wait"];
              readinessProbe = {
                periodSeconds = 1;
                httpGet = {
                  path = "/cgi-bin/ip";
                  port = 8080;
                };
              };
            }
          ];
        };
      };
    };
  };
  service = {
    name,
    pool,
    extra ? {},
  }:
    builtins.toJSON {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        inherit name;
        namespace = "people";
        labels."clan.lol/pool" = pool;
      };
      spec =
        {
          type = "LoadBalancer";
          loadBalancerClass = "io.cilium/bgp-control-plane";
          ipFamilyPolicy = "RequireDualStack";
          ipFamilies = ["IPv4" "IPv6"];
          selector.app = "app";
          ports = [
            {
              name = "http";
              port = 80;
              targetPort = 8080;
            }
            {
              name = "tcp";
              port = 9000;
            }
            {
              name = "udp";
              port = 9001;
              protocol = "UDP";
            }
          ];
        }
        // extra;
    };
  watchLink = {pkgs, ...}: {
    environment.systemPackages = [
      (pkgs.writeShellApplication {
        name = "watch-link";
        runtimeInputs = [pkgs.coreutils pkgs.gnused pkgs.bpftools];
        text = ''
          while sleep 0.5; do
            on=$(bpftool net show dev tailscale0 2>/dev/null | sed -n 's/.*\(cil_[a-z_]*\).*/\1/p' | sort | tr '\n' ' ' || true)
            echo "$(cut -d' ' -f1 /proc/uptime) ''${on:-nothing}" >> /tmp/link
          done
        '';
      })
    ];
  };
in {
  clan = lib.recursiveUpdate base.clan {
    inventory.instances = {
      ${distro}.roles = lib.genAttrs ["server" "agent" "elastic"] (_: {settings.privatePool.enable = true;});
      # people in groups (D301): no rule lets a developer reach everything
      tailnet.roles = {
        server.machines.head.settings.people = {
          super-admin = {
            users = ["ann"];
            reach = ["*"];
          };
          developer = {
            users = ["dan"];
            reach = ["machines:22"];
          };
        };
        client.machines = {
          guest.settings.user = "ann";
          dev.settings.user = "dan";
          probe.settings.tags = ["tag:probe"];
        };
      };
    };
  };
  nodes =
    base.nodes
    // {
      beta.imports = [base.nodes.beta watchLink];
      alpha.imports = [
        base.nodes.alpha
        watchLink
        {
          environment.etc = {
            "tailnet/app.json".text = app;
            "tailnet/private.json".text = service {
              name = "app";
              pool = "private";
            };
            "tailnet/wide.json".text = service {
              name = "wide";
              pool = "private";
              extra.loadBalancerSourceRanges = ["0.0.0.0/0"];
            };
            # asks for `Cluster`, which would hide the sender
            "tailnet/front.json".text = service {
              name = "front";
              pool = "public";
              extra = {
                externalTrafficPolicy = "Cluster";
                loadBalancerSourceRanges = ["0.0.0.0/0" "::/0"];
              };
            };
          };
        }
      ];
      dev = {pkgs, ...}: {
        imports = [base.nodes.dev];
        environment.systemPackages = [pkgs.curl];
      };
      probe = {pkgs, ...}: {
        imports = [base.nodes.probe];
        environment.systemPackages = [pkgs.curl];
      };
      guest = {pkgs, ...}: {
        imports = [base.nodes.guest];
        environment.systemPackages = [
          pkgs.curl
          (pkgs.writeShellApplication {
            name = "ask-private";
            runtimeInputs = [pkgs.coreutils pkgs.curl];
            # five a second, both families in turn, none waits for another
            text = ''
              n=0
              while [ ! -e /tmp/stop ]; do
                n=$((n + 1))
                host=$1
                if [ $((n % 2)) = 0 ]; then host="[$2]"; fi
                (
                  at=$(date +%s.%N | cut -c1-14)
                  code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "http://$host/cgi-bin/ip" || true)
                  echo "$at $host $code" >> /tmp/answers
                ) &
                sleep 0.2
              done
              wait
            '';
          })
        ];
      };
    };
  testScript =
    base.script
    + ''
      import datetime as dt
      import time

      PEOPLE = f"{KUBECTL} -n people"
      nodes = {"alpha": alpha, "beta": beta, "gamma": gamma}
      provide(alpha, "public")
      guest4, guest6 = join(guest, head.succeed("headscale auth keys create ann --expiry 1h").strip())
      dev4, dev6 = join(dev, head.succeed("headscale auth keys create dan --expiry 1h").strip())
      join(probe, key_of("probe"))
      for machine in [guest, dev, probe]:
          machine.succeed("tailscale set --accept-routes")

      def report():
          for command in [
              f"{PEOPLE} get svc,endpointslices,pods -o wide; {PEOPLE} get svc app -o yaml",
              "kubectl --kubeconfig /var/lib/rancher/${distro}/agent/kubelet.kubeconfig get svc -A",
          ]:
              print(f"--- {command}\n{alpha.execute(command + ' 2>&1')[1]}")
          for machine in nodes.values():
              if machine.is_up():
                  print(machine.name, machine.execute("tailscale debug prefs | jq -c .AdvertiseRoutes; journalctl -b -u '${distro}-*-private-routes' --no-pager | tail -20")[1])
          print(head.execute("headscale nodes list-routes")[1])
          print(guest.execute("tailscale debug netmap | jq -c '[.Peers[]? | {Name, AllowedIPs}]'; ip route show table 52; ip -6 route show table 52")[1])

      def address_of(name):
          ips = alpha.wait_until_succeeds(f"{PEOPLE} get svc {name} -o json | jq -re '[.status.loadBalancer.ingress[].ip] | select(length == 2) | join(\" \")'", timeout=60).split()
          return sorted(ips, key=lambda ip: ":" in ip)

      def http(machine, address, tries=1):
          host = f"[{address}]" if ":" in address else address
          code, out = machine.execute(f"for i in $(seq {tries}); do curl -s -m 3 http://{host}/cgi-bin/ip && exit 0; sleep 1; done; exit 1")
          return out.strip().strip("[]").removeprefix("::ffff:") if code == 0 else None

      def raw(machine, kind, address, port):
          return machine.execute(f"timeout 4 bash -c 'exec 3<>/dev/{kind}/{address}/{port}; echo hi >&3; head -n 1 <&3'")[1].strip()

      def announcers(route):
          return sorted(name for name, machine in nodes.items() if machine.is_up() and route in machine.execute("tailscale debug prefs | jq -r '.AdvertiseRoutes // [] | .[]'")[1].split())

      def holder(route):
          """The node the guest sends this address to."""
          peers = json.loads(guest.succeed("tailscale status --json"))["Peer"].values()
          names = [peer["HostName"] for peer in peers if route in (peer.get("PrimaryRoutes") or [])]
          return names[0] if names else None

      def reached(what, tries=30):
          for address, own in [(v4, guest4), (v6, guest6)]:
              got = http(guest, address, tries)
              print(f"{what}: {address} answers, the pod sees {'the device' if got == own else got}")
              if got != own:
                  report()
              assert got == own, got

      def ask_private():
          guest.succeed(f"rm -f /tmp/stop /tmp/answers; touch /tmp/answers; systemd-run --unit=asking --collect /run/current-system/sw/bin/ask-private {v4} {v6}")
          guest.succeed("sleep 3")

      def answers_of(what, limit):
          guest.succeed("touch /tmp/stop; sleep 4")
          lines = [line.split() for line in guest.succeed("sort /tmp/answers").splitlines()]
          for family in [v4, f"[{v6}]"]:
              mine = [line for line in lines if line[1] == family]
              failed = [float(line[0]) for line in mine if line[2] != "200"]
              gap = round(failed[-1] - failed[0] + 0.4, 1) if failed else 0
              print(f"FINDING {what}, {'IPv6' if ':' in family else 'IPv4'}: {len(failed)} of {len(mine)} requests failed, {gap} s from the first to the last")
              if gap > limit:
                  report()
              assert len(mine) > 20 and gap <= limit, failed
              assert mine[-1][2] == "200", mine[-5:]

      def routes_of(machine):
          return sorted(machine.execute("tailscale debug prefs | jq -r '.AdvertiseRoutes // [] | .[]'")[1].split())

      def restart_tailscaled(machine):
          """Every start of tailscaled empties the announced routes (D303)."""
          before = routes_of(machine)
          print(f"{machine.name} announces {before}")
          assert f"{v4}/32" in before and f"{v6}/128" in before and len(before) >= 4, before
          unit = "${distro}-${distro}-private-routes.service"
          started = machine.succeed(f"systemctl show -p ActiveEnterTimestampMonotonic --value {unit}")
          # when Cilium's programs are on the new link again
          machine.succeed("rm -f /tmp/link; systemd-run --unit=watch-link --collect /run/current-system/sw/bin/watch-link")
          ask_private()
          # the starts of `both_writers` count against systemd's limit
          machine.succeed("systemctl reset-failed; systemctl restart tailscaled.service")
          for _ in range(60):
              again = machine.succeed(f"systemctl show -p ActiveEnterTimestampMonotonic --value {unit}") != started
              if again and routes_of(machine) == before:
                  break
              time.sleep(0.5)
          after = routes_of(machine)
          if after != before:
              report()
          assert after == before, after
          assert machine.succeed("tailscale debug prefs | jq .RouteAll").strip() == "true"
          for address in [v4, v6]:
              http(guest, address, 60)
          guest.succeed("sleep 10")
          print("the link " + machine.succeed("systemctl stop watch-link; uniq -f 1 /tmp/link | tail -20"))
          print(alpha.execute(f"{KUBECTL} -n kube-system logs --since=90s $({KUBECTL} -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName={machine.name} -o name) -c cilium-agent | grep -iE 'device|datapath|tailscale0|regenerat|level=(warn|error)' | cut -c1-260 | tail -40")[1])
          answers_of(f"tailscaled restarts on {machine.name}, the only announcer", 60)

      def both_writers(machine):
          """The pod routes and the private ones write one list: start both
          at once, again and again, and look at the list all the time."""
          want = " ".join(routes_of(machine))
          units = "${distro}-${distro}-pod-routes.service ${distro}-${distro}-private-routes.service"
          out = machine.succeed(
              f"systemctl reset-failed; for i in $(seq 4); do systemctl restart --no-block {units}; for j in $(seq 12); do tailscale debug prefs | jq -r '.AdvertiseRoutes // [] | sort | join(\" \")'; sleep 0.2; done; done"
          ).splitlines()
          lost = [line for line in out if set(want.split()) - set(line.split())]
          print(f"FINDING both writers of {machine.name} started at once 4 times: {len(lost)} of {len(out)} looks missed a route")
          assert len(out) == 48 and not lost, lost[:3]

      def moved_to(route, name):
          alpha.wait_until_succeeds(f"{PEOPLE} rollout status deployment/app --timeout=20s", timeout=180)
          for _ in range(40):
              if announcers(route) == [name] and holder(route) == name:
                  return
              time.sleep(1)
          report()
          raise AssertionError(f"{route}: {announcers(route)}, {holder(route)}")

      with subtest("a Service of the pool answers the tailnet, by default"):
          alpha.succeed(f"{KUBECTL} -n default delete svc web; {KUBECTL} create namespace people")
          alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/app.json -f /etc/tailnet/private.json")
          v4, v6 = address_of("app")
          assert v4.startswith("10.129.") and v6.startswith("fd12:1:"), (v4, v6)
          stored = json.loads(alpha.succeed(f"{PEOPLE} get svc app -o json"))["spec"]
          assert stored["loadBalancerSourceRanges"] == ["100.64.0.0/10", "fd7a:115c:a1e0::/48"], stored
          assert stored["externalTrafficPolicy"] == "Local", stored
          code, out = alpha.execute(f"{KUBECTL} apply -f /etc/tailnet/wide.json 2>&1")
          assert code != 0 and "allowed sources" in out, out

      with subtest("the pod on a worker: TCP, UDP and HTTP, both families"):
          moved_to(f"{v4}/32", "beta")
          assert announcers("10.129.0.0/16") == ["alpha"], announcers("10.129.0.0/16")
          reached("the pod on beta")
          for address, own in [(v4, guest4), (v6, guest6)]:
              assert raw(guest, "tcp", address, 9000) == "tcp"
              got = raw(guest, "udp", address, 9001)
              print(f"UDP at {address}: {got}")
              assert own in got, got

      with subtest("every group of people reaches the pool, a tagged machine does not"):
          for address, own in [(v4, dev4), (v6, dev6)]:
              got = http(dev, address, 30)
              print(f"a developer: {address} answers, the pod sees {'the device' if got == own else got}")
              if got != own:
                  report()
              assert got == own, got
              assert raw(dev, "tcp", address, 9000) == "tcp"
              assert own in raw(dev, "udp", address, 9001)
          # the control: it is on the tailnet and sees the announcing node
          probe.succeed(f"tailscale ping -c 5 --until-direct=false {at['beta'][0]}")
          for address in [v4, v6]:
              assert http(probe, address, 2) is None, address

      with subtest("tailscaled restarts on the node with the pod"):
          both_writers(beta)
          restart_tailscaled(beta)
          reached("after the restart on beta")

      with subtest("the pod moves to the node that announces the pool"):
          ask_private()
          alpha.succeed(f"{PEOPLE} patch deployment app --type merge -p '{json.dumps({'spec': {'template': {'spec': {'nodeSelector': {'kubernetes.io/hostname': 'alpha'}}}}})}'")
          moved_to(f"{v4}/32", "alpha")
          guest.succeed("sleep 5")
          answers_of("a pod moves to another node", 10)
          reached("the pod on alpha")
          both_writers(alpha)
          restart_tailscaled(alpha)
          assert "10.129.0.0/16" in routes_of(alpha) and "fd12:1::/112" in routes_of(alpha), routes_of(alpha)
          reached("after the restart on alpha")

      with subtest("a stranger does not reach the pool"):
          to4 = alpha.succeed("ip -4 -o addr show public | grep -oE '192[0-9.]+' | head -1").strip()
          to6 = alpha.succeed("ip -6 -o addr show public | grep -oE '2001[0-9a-f:]+' | head -1").strip()
          client.succeed(f"ip route replace 10.129.0.0/16 via {to4}; ip -6 route replace fd12:1::/112 via {to6}")
          before = alpha.succeed("nft list table inet kube-${distro} | grep 'outside to the cluster'")
          for address in [v4, v6]:
              assert http(client, address, 2) is None, address
          after = alpha.succeed("nft list table inet kube-${distro} | grep 'outside to the cluster'")
          print(f"{before}\n{after}")
          assert before != after, "the packets never came"

      with subtest("a pod for the tailnet behind a public Service"):
          alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/front.json")
          assert address_of("front") == ["${vip4}", "${vip6}"]
          policy = alpha.succeed(f"{PEOPLE} get svc front -o jsonpath='{{.spec.externalTrafficPolicy}}'").strip()
          print(f"FINDING a Service that asks for externalTrafficPolicy Cluster is stored as {policy}")
          assert policy == "Local"
          client.sleep(5)
          for address in ["${vip4}", "${vip6}"]:
              assert http(client, address, 2) is None, address
          # the control: the same pod, open to all
          alpha.succeed(f"{PEOPLE} label pod -l app=app clan.lol/outside=allow --overwrite")
          for address in ["${vip4}", "${vip6}"]:
              assert http(client, address, 40) in [client4, client6], address
          reached("labelled for everybody")

      with subtest("an unlabelled pod refuses the tailnet too"):
          alpha.succeed(f"{PEOPLE} label pod -l app=app clan.lol/outside-")
          for address in [v4, v6]:
              guest.wait_until_fails(f"curl -s -m 3 'http://{'[' + address + ']' if ':' in address else address}/cgi-bin/ip'", timeout=40)
              assert http(guest, address, 2) is None, address
          # its namespace opens it again
          alpha.succeed(f"{KUBECTL} label namespace people clan.lol/outside=tailnet")
          reached("the namespace is labelled", 60)
          for address in ["${vip4}", "${vip6}"]:
              assert http(client, address, 2) is None, address

      with subtest("two pods: the holder is shut down, then the next one dies"):
          # one change: the old pod stays on alpha until both are ready
          both = {"spec": {"replicas": 2, "template": {"spec": {"nodeSelector": None, "affinity": {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [{"matchExpressions": [{"key": "kubernetes.io/hostname", "operator": "In", "values": ["beta", "gamma"]}]}]}}}}}}}
          alpha.succeed(f"{PEOPLE} patch deployment app --type merge -p '{json.dumps(both)}'")
          alpha.wait_until_succeeds(f"{PEOPLE} rollout status deployment/app --timeout=20s", timeout=180)
          route = f"{v4}/32"

          def both_announce():
              for _ in range(120):
                  if announcers(route) == ["beta", "gamma"] and holder(route) in ["beta", "gamma"]:
                      return holder(route)
                  time.sleep(1)
              report()
              raise AssertionError(announcers(route))

          first = both_announce()
          reached("two pods")
          ask_private()
          nodes[first].succeed("systemd-run --on-active=1 --timer-property=AccuracySec=100ms systemctl poweroff")
          nodes[first].wait_for_shutdown(timeout=dt.timedelta(seconds=120))
          guest.succeed("sleep 15")
          answers_of("the holder is shut down", 10)
          nodes[first].start()
          nodes[first].wait_for_unit("multi-user.target", timeout=300)
          alpha.wait_until_succeeds(f"{PEOPLE} rollout status deployment/app --timeout=20s", timeout=300)
          second = both_announce()
          print(f"the holder was {first}, now {second}")
          ask_private()
          nodes[second].crash()
          guest.succeed("sleep 60")
          answers_of("the holder dies", 45)
      print("TAILNET_PRIVATE_OK")
    '';
}
