# <distro>-tailnet-tuned: `host-tuning` on the nodes of a cluster on the
# tailnet (DP-H4, D310). The settings of both hold together while Cilium,
# tailscaled and the kubelet write theirs, and after an IfState reapply, a
# restart of tailscaled and of Cilium, and a reboot.
#
#   alpha   the server, and the cluster's entry: its uplink `public` is no
#           Cilium device, so it takes CAKE and UDP GRO forwarding
#   beta    a worker: its uplink `eth1` is a Cilium device, so RPS only
#   client  asks the public address; knows no tailnet
{
  lib,
  distro,
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta"];
    entries = ["alpha"];
  };
  inherit (base) vip4 vip6;
in {
  name = "${distro}-tailnet-tuned";
  nodes =
    base.nodes
    // lib.genAttrs ["alpha" "beta"] (name: {pkgs, ...}: {
      imports = [base.nodes.${name}];
      environment.systemPackages = [pkgs.ethtool];
      # the test framework's own value, which no machine has
      boot.kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
    });
  clan = lib.recursiveUpdate base.clan {
    inventory.instances.tuning = {
      module.name = "host-tuning";
      module.input = "self";
      roles.default = {
        settings.preempt = "full";
        machines = {
          alpha.settings.links = {
            public = {
              rps = true;
              udpGroForwarding = true;
              rings = "max";
              shape.bandwidth = "400mbit";
            };
            tailscale0.rps = true;
          };
          beta.settings.links = {
            eth1 = {
              rps = true;
              rings = "max";
            };
            tailscale0.rps = true;
          };
        };
      };
    };
  };

  testScript =
    base.script
    + ''
      import time

      LINKS = {"alpha": ["public", "tailscale0"], "beta": ["eth1", "tailscale0"]}
      CILIUM = {"alpha": ["tailscale0"], "beta": ["eth1", "tailscale0"]}
      # who sets it: {key: value}
      SETTINGS = {
          "host-tuning": {
              "net.ipv4.tcp_congestion_control": "bbr",
              "net.core.default_qdisc": "fq",
              "net.core.rmem_max": "33554432",
              "net.core.wmem_max": "33554432",
              "net.ipv4.tcp_rmem": "4096\t131072\t33554432",
              "net.ipv4.tcp_wmem": "4096\t65536\t33554432",
              "net.ipv4.tcp_notsent_lowat": "131072",
              "net.ipv4.tcp_fastopen": "3",
              "net.ipv4.tcp_mtu_probing": "1",
              "net.ipv4.tcp_slow_start_after_idle": "0",
              "net.core.netdev_max_backlog": "16384",
          },
          "the cluster": {
              "net.ipv4.conf.all.src_valid_mark": "0",
              "net.ipv4.ip_forward": "1",
              "net.ipv6.conf.all.forwarding": "1",
          },
          "Cilium": {
              # the cluster writes 2; the agent puts 0 here at each start
              "net.ipv4.conf.all.rp_filter": "0",
              "net.ipv4.conf.cilium_host.rp_filter": "0",
              "net.ipv4.conf.cilium_host.forwarding": "1",
              "net.ipv6.conf.cilium_host.forwarding": "1",
          },
          "the kubelet": {
              "vm.overcommit_memory": "1",
              "vm.panic_on_oom": "0",
              "kernel.panic": "10",
              "kernel.panic_on_oops": "1",
          },
      }
      ENTRY = {"net.ipv4.fib_multipath_hash_policy": "3", "net.ipv6.fib_multipath_hash_policy": "3"}

      def until(check, limit=120):
          """What `check()` still finds wrong after at most `limit` seconds."""
          end = time.time() + limit
          while True:
              wrong = check()
              if not wrong or time.time() > end:
                  return wrong
              time.sleep(3)

      def settings_off():
          """The sysctls that are not as their owner set them."""
          wrong = {}
          for machine in [alpha, beta]:
              wanted = {(owner, key): value for owner, keys in SETTINGS.items() for key, value in keys.items()}
              if machine is alpha:
                  wanted |= {("the entry", key): value for key, value in ENTRY.items()}
              for (owner, key), value in wanted.items():
                  got = machine.execute(f"sysctl -n {key}")[1].strip()
                  if got != value:
                      wrong[f"{machine.name} {key}"] = f"{got!r}, {owner} wants {value!r}"
              # the kernel takes the higher of `all` and the link's own
              for link in LINKS[machine.name]:
                  got = machine.execute(f"sysctl -n net.ipv4.conf.{link}.rp_filter")[1].strip()
                  if got not in ["0", "2"]:
                      wrong[f"{machine.name} {link} rp_filter"] = f"{got!r} is strict"
          return wrong

      def links_off():
          """The link settings and the qdiscs that are not as they should be."""
          wrong = {}
          for machine in [alpha, beta]:
              for link in LINKS[machine.name]:
                  unit = f"host-tuning-tuning-link-{link}.service"
                  state = machine.execute(f"systemctl show -P Result {unit}; systemctl show -P ExecMainStatus {unit}; systemctl show -P ExecMainExitTimestampMonotonic {unit}")[1].split()
                  if state[:2] != ["success", "0"] or state[2:] in ([], ["0"]):
                      wrong[f"{machine.name} {unit}"] = state
                  mask = machine.execute(f"cat /sys/class/net/{link}/queues/rx-0/rps_cpus")[1].strip()
                  if not mask or int(mask.replace(",", ""), 16) != 3:
                      wrong[f"{machine.name} {link} RPS"] = mask
                  qdisc = machine.execute(f"tc qdisc show dev {link}")[1]
                  if link in CILIUM[machine.name]:
                      good = "qdisc fq " in qdisc and "cake" not in qdisc
                  else:
                      good = "qdisc cake" in qdisc and "400Mbit" in qdisc
                  if not good:
                      wrong[f"{machine.name} {link} qdisc"] = qdisc
          gro = alpha.execute("ethtool -k public | grep rx-udp-gro-forwarding")[1].strip()
          if not gro.startswith("rx-udp-gro-forwarding: on"):
              wrong["alpha public UDP GRO forwarding"] = gro
          for machine in [alpha, beta]:
              mode = machine.execute("cat /sys/kernel/debug/sched/preempt")[1]
              if "(full)" not in mode:
                  wrong[f"{machine.name} preempt"] = mode
          return wrong

      def datapath_off():
          """The cluster's own check of Cilium's datapath, on both nodes."""
          wrong = {}
          for machine in [alpha, beta]:
              code, out = machine.execute("systemctl start ${distro}-${distro}-datapath-check.service 2>&1", timeout=200)
              if code != 0:
                  wrong[machine.name] = out + machine.execute("journalctl -u ${distro}-${distro}-datapath-check.service -o cat --no-pager | tail -5")[1]
          return wrong

      def pods_off():
          """The pods that do not see each other at their own addresses."""
          wrong = {}
          for source, target in [("alpha", "beta"), ("beta", "alpha")]:
              for family in [1, 2]:
                  got = seen(alpha, web[source][0], web[target][family])
                  if got != web[source][family]:
                      wrong[f"{source} to {web[target][family]}"] = got
          return wrong

      def http_rule_off():
          """An HTTP rule of Cilium holds, both families (`src_valid_mark`)."""
          rule = {"apiVersion": "cilium.io/v2", "kind": "CiliumNetworkPolicy", "metadata": {"name": "http", "namespace": "default"}, "spec": {
              "endpointSelector": {"matchLabels": {"app": "web"}},
              "ingress": [{"fromEndpoints": [{}], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}], "rules": {"http": [{"method": "GET", "path": "/cgi-bin/ip"}]}}]}],
          }}
          alpha.succeed(f"cat > /tmp/http.json <<'END'\n{json.dumps(rule)}\nEND")
          alpha.succeed(f"{KUBECTL} apply -f /tmp/http.json")

          def asked():
              wrong = {}
              for address in web["beta"][1:]:
                  host = f"[{address}]" if ":" in address else address
                  for path, want in [("/cgi-bin/ip", "200"), ("/other", "403")]:
                      out = alpha.execute(f"{KUBECTL} exec {web['alpha'][0]} -- wget -S -T 4 -O /dev/null http://{host}:8080{path} 2>&1")[1]
                      if f" {want} " not in out:
                          wrong[f"{address} {path}"] = f"{out[-200:]!r}, wanted {want}"
              return wrong

          wrong = until(asked, limit=90)
          alpha.succeed(f"{KUBECTL} delete -f /tmp/http.json --wait=true")
          return wrong

      def public_off():
          """The public address answers, and the pod sees the client."""
          wrong = {}
          for address, own in [("${vip4}", client4), ("${vip6}", client6)]:
              got = ask(address, 20)
              if got != [own] * 20:
                  wrong[address] = got
          return wrong

      def holds(when):
          """Everything, `when` something happened."""
          ready(alpha, ["alpha", "beta"])
          wrong = until(settings_off, 120)
          fact(f"HT30 every sysctl is as its owner set it, {when}", not wrong, f"{wrong}")
          wrong = until(links_off, 120)
          fact(f"HT31 RPS, rings, UDP GRO forwarding, preemption, CAKE on the entry's uplink and Cilium's fq on its devices, {when}", not wrong, f"{wrong}")
          wrong = until(datapath_off, 300)
          fact(f"HT32 Cilium's datapath is the profile's, {when}", not wrong, f"{wrong}")
          wrong = until(pods_off, 120)
          fact(f"HT33 pods of two nodes see each other's own address, both families, {when}", not wrong, f"{wrong}")
          wrong = until(http_rule_off, 1)
          verdict(f"HT34 an HTTP rule refuses another path, both families, {when}", not any(asked.endswith("/other") for asked in wrong), f"{wrong}")
          control(f"HT34 it lets the named path through, {when}", not any(asked.endswith("/ip") for asked in wrong), f"{wrong}")
          wrong = until(public_off, 120)
          fact(f"HT35 the public address answers with the client's address kept, {when}", not wrong, f"{wrong}")

      ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
      alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
      provide(alpha, "public")
      expect_daemon_abort(r"Leader election lost, shutting down")

      with subtest("a running cluster"):
          holds("at the start")
          sent = alpha.succeed("tc -s -j qdisc show dev public root | jq '.[0].bytes'").strip()
          fact("HT36 the cluster's traffic leaves through CAKE", int(sent) > 1000000, f"{sent} bytes")

      with subtest("an IfState reapply on both nodes"):
          for machine in [beta, alpha]:
              machine.succeed("systemctl reset-failed ifstate.service; systemctl restart ifstate.service", timeout=300)
          holds("after a reapply")

      with subtest("tailscaled restarts on both nodes"):
          for machine in [beta, alpha]:
              before = machine.succeed("cat /sys/class/net/tailscale0/ifindex").strip()
              machine.succeed("systemctl restart tailscaled.service")
              machine.wait_until_succeeds("test -e /sys/class/net/tailscale0", timeout=60)
              after = machine.succeed("cat /sys/class/net/tailscale0/ifindex").strip()
              fact(f"HT37 {machine.name}: the link is a new one, so its settings had to come again", before != after, f"{before}, {after}")
          holds("after a restart of tailscaled")

      with subtest("Cilium starts again and writes its own sysctls (D310)"):
          # what host-tuning refuses on a node: Cilium takes it back
          beta.succeed("sysctl -w net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel net.ipv4.tcp_slow_start_after_idle=1 net.core.netdev_max_backlog=500")
          agent = alpha.succeed(f"{KUBECTL} -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=beta -o name").strip()
          alpha.succeed(f"{KUBECTL} -n kube-system delete {agent} --wait=true --timeout=120s")
          alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system rollout status daemonset/cilium --timeout=20s", timeout=300)
          keys = ["net.ipv4.tcp_congestion_control", "net.core.default_qdisc", "net.ipv4.tcp_slow_start_after_idle", "net.core.netdev_max_backlog"]
          got = [beta.succeed(f"sysctl -n {key}").strip() for key in keys]
          fact("HT38 another congestion control, default qdisc, slow start or a smaller backlog does not survive Cilium", got == ["bbr", "fq", "0", "1000"], f"{got}")
          beta.succeed("sysctl -w net.core.netdev_max_backlog=16384")
          holds("after a restart of Cilium")

      with subtest("both nodes reboot"):
          # the only server is away: a Cilium agent gives up and starts again
          expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
          for machine in [beta, alpha]:
              boot = alpha.succeed(f"{KUBECTL} get node {machine.name} -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
              scan_before_stop(machine)
              machine.shutdown()
              machine.start()
              alpha.wait_until_succeeds(f"test \"$({KUBECTL} get node {machine.name} -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot}'", timeout=900)
              ready(alpha, ["alpha", "beta"])
          alpha.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=400)
          until(lambda: sorted(pods(alpha)) != ["alpha", "beta"])
          web = pods(alpha)
          holds("after a reboot")

      hostile_finish()
      print("TAILNET_TUNED_OK")
    '';
}
