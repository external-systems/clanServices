# Public addresses with nodes that are entries too (specs/tailnet-services.md
# §6): `alpha` and `beta` are both, `gamma` is a node only. The provider
# sends the addresses to one of them and takes them from no other.
{
  lib,
  distro,
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta" "gamma"];
    entries = ["alpha" "beta"];
  };
  inherit (base) vip4 vip6;
in {
  inherit (base) clan nodes;
  testScript =
    base.script
    + ''
      entries, everyone = [alpha, beta], [alpha, beta, gamma]
      problems = []

      def state():
          for machine in everyone:
              for command in [
                  "edge-entry status || true",
                  "vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast' -c 'show bfd peers brief'",
                  "ip route show proto bgp; ip -6 route show proto bgp; ip nexthop; ip route show table 7400",
                  "ip rule; ip -6 rule; for t in 7200 7300; do ip route show table $t; ip -6 route show table $t; done",
                  "ip -br link; ip -br addr show scope global",
                  "clan-source-filter hits; nft list table inet public-entry; nft list ruleset | grep -E 'masquerade|counter' | grep -v 'packets 0 ' | head -40",
                  "journalctl -b -u public-entry-flows -u public-entry-frr -u frr -u tailnet-peers --no-pager | grep -v 'Invalid link address' | tail -30",
              ]:
                  print(f"--- {machine.name}: {command}\n{machine.execute(command + ' 2>&1')[1]}")
          print(client.execute("nft list table inet provider")[1])

      def trace_path(address):
          """Where the packets of a few requests end, on every machine, and
          what Cilium says of them."""
          host = f"[{address}]" if ":" in address else address
          print(f"pods: { {node: pod for node, (pod, _, _) in web.items()} }")
          agents = {item["spec"]["nodeName"]: item["metadata"]["name"] for item in json.loads(alpha.succeed(f"{KUBECTL} -n kube-system get pods -l k8s-app=cilium -o json"))["items"]}
          for node, agent in agents.items():
              alpha.succeed(f"(timeout 25 env {KUBECTL} -n kube-system exec {agent} -c cilium-agent -- cilium-dbg monitor --type drop --type trace > /tmp/monitor-{node} 2>&1 &)")
          for machine in everyone:
              machine.succeed("(timeout 25 tcpdump -lnni any -s 160 'port 80 or port 8080 or icmp' > /tmp/path 2>/dev/null &)")
          client.succeed("sleep 4")
          codes = client.succeed(f"for p in $(seq 31001 31012); do echo $p $(curl -s -m 2 --local-port $p -o /dev/null -w '%{{http_code}}' http://{host}/cgi-bin/ip); done || true").splitlines()
          print(f"{address}: {codes}")
          client.succeed("sleep 10")
          for port in [line.split()[0] for line in codes if not line.endswith("200")][:2]:
              for machine in everyone:
                  print(f"--- port {port} on {machine.name}\n{machine.execute(f'grep -a {port} /tmp/path | head -16 || true')[1]}")
              for node in agents:
                  print(f"--- port {port}, Cilium on {node}\n{alpha.execute(f'grep -a {port} /tmp/monitor-{node} | cut -c1-220 | head -12 || true')[1]}")
          good = [line.split()[0] for line in codes if line.endswith("200")][:3]
          for port in good:
              for machine in everyone:
                  print(f"--- answered port {port} on {machine.name}\n{machine.execute(f'grep -a {port} /tmp/path | head -7 || true')[1]}")
          print(alpha.execute("head -5 /tmp/monitor-beta; grep -ac . /tmp/monitor-beta")[1])
          for machine in everyone:
              _, pod4, pod6 = web[machine.name]
              for source, target, via in [(pod4, client4, "${vip4}"), (pod6, client6, "${vip6}")]:
                  print(f"--- {machine.name}: the two lookups of a reply to {target}\n" + machine.execute(f"for link in $(ls /sys/class/net | grep -E '^lxc[0-9a-f]' | head -1) lo pei; do ip route get {target} from {source} iif $link; ip route get {target} from {via} iif $link; done 2>&1; ip rule | grep -c 5281")[1])
              print(machine.execute("for link in pei peo pr0 public eth1; do echo $link $(ip -s -j link show $link 2>/dev/null | jq -c '.[0].stats64 | {rx: .rx.packets, tx: .tx.packets, rxd: .rx.dropped, txd: .tx.dropped}'); done")[1])
          for node, agent in agents.items():
              print(f"--- Cilium's devices on {node}\n{alpha.execute(f'env {KUBECTL} -n kube-system exec {agent} -c cilium-agent -- cilium-dbg status 2>&1 | grep -E KubeProxy; env {KUBECTL} -n kube-system logs {agent} -c cilium-agent 2>&1 | grep -iE "device|datapath" | grep -E "pei|pr0" | tail -5 | cut -c1-300')[1]}")

      def answered(what):
          """Every node's pods answer, and see the client's own address."""
          for address, own in [("${vip4}", client4), ("${vip6}", client6)]:
              host = f"[{address}]" if ":" in address else address
              try:
                  client.wait_until_succeeds(f"curl -s -m 3 http://{host}/cgi-bin/ip", timeout=60)
                  answers = ask(address, 60)
                  names = client.succeed(f"for i in $(seq 40); do curl -sN -m 1 http://{host}/cgi-bin/stream | head -1; done || true").split()
                  print(f"{what}, {address}: {len(answers)} answers, {set(answers)}, {[(n, names.count(n)) for n in sorted(set(names))]}")
                  assert answers == [own] * 60, answers
                  assert set(names) == {name for name, _, _ in web.values()}, names
              except Exception:
                  trace_path(address)
                  raise

      ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
      alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
      provide(alpha, "public")

      with subtest("each entry learns every node, itself too"):
          try:
              for entry in entries:
                  for family in ["-4 route show ${vip4}", "-6 route show ${vip6}"]:
                      entry.wait_until_succeeds(f"test $(ip {family} proto bgp | grep -cE 'dev (pe0|peo|pr[0-7])') = 3", timeout=120)
          except Exception:
              state()
              raise

      # Until then both offer themselves alike, and a node may answer by the
      # one the provider takes nothing from: with two entries, one is told.
      with subtest("one entry is told to hold the addresses, the other to release them"):
          print(alpha.succeed("edge-entry status"))
          for machine in everyone:
              machine.succeed("systemd-run --unit=routes --collect -p StandardOutput=file:/tmp/routes $(type -P ip) -ts monitor route rule")
          start_asking()
          client.succeed("sleep 5")
          told = now()
          alpha.succeed("edge-entry hold; edge-entry status | grep -x '${distro} held'")
          beta.succeed("edge-entry release ${distro}")
          done = now()
          client.succeed("sleep 10")
          failed = stop_asking("the first holder")
          print(f"told {told:.2f}, done {done:.2f}, failed after {[round(item[0] - told, 2) for item in failed]}")
          for machine in everyone:
              print(f"--- routes of {machine.name}, now {machine.succeed('date +%s.%N').strip()}\n{machine.succeed('systemctl stop routes; tail -60 /tmp/routes')}")
          late = [item for item in failed if item[0] > done + 1]
          assert not late, late
          answered("alpha holds")

      with subtest("pods reach the outside from every node"):
          client.succeed("systemd-run --unit=outside --collect python3 -m http.server 8000 --bind ::")
          client.wait_until_succeeds("curl -s -m 2 -o /dev/null http://127.0.0.1:8000/", timeout=30)
          # control: the machine itself gets there, by its own uplink
          for address in [client4, client6]:
              host = f"[{address}]" if ":" in address else address
              gamma.succeed(f"curl -s -m 5 -o /dev/null http://{host}:8000/")
          missing = []
          for node, (pod, _, _) in sorted(web.items()):
              for address in [client4, client6]:
                  host = f"[{address}]" if ":" in address else address
                  code, out = alpha.execute(f"{KUBECTL} exec {pod} -- wget -q -T 5 -O /dev/null http://{host}:8000/ 2>&1", timeout=60)
                  print(f"{node} to {address}: {code} {out}")
                  if code != 0:
                      missing.append((node, address))
          visitors = client.succeed("journalctl -u outside -o cat --no-pager")
          print(visitors)
          # each leaves with its own node's address, and no other
          for machine, link in [(alpha, "public"), (beta, "public"), (gamma, "eth1")]:
              for family, start in [("-4", "192"), ("-6", "2001")]:
                  own = machine.succeed(f"ip {family} -o addr show {link} | grep -oE '{start}[0-9a-f.:]+' | head -1").strip()
                  if own not in visitors:
                      missing.append((machine.name, f"nobody saw {own}"))
          if missing:
              state()
              problems.append(f"no way out: {missing}")

      with subtest("the addresses move: the old holder tells, the new one takes them"):
          start_asking()
          client.succeed("sleep 5")
          moved = now()
          provide(beta, "public")
          beta.succeed("edge-entry hold")
          alpha.succeed("edge-entry release")
          done = now()
          client.succeed("sleep 15")
          late = [item for item in stop_asking("the addresses move") if not moved - 2.5 <= item[0] <= done + 3]
          print(f"the move took {done - moved:.1f} s")
          if late:
              state()
          assert not late, late
          answered("beta holds")

      with subtest("the holder dies: the other entry takes over"):
          start_asking()
          client.succeed("sleep 5")
          died = now()
          beta.crash()
          provide_after = now()
          provide(alpha, "public")
          alpha.succeed("edge-entry hold")
          done = now()
          client.succeed("sleep 30")
          late = [item for item in stop_asking("the holder dies") if not died - 2.5 <= item[0] <= done + 3]
          print(f"the takeover took {done - died:.1f} s, {done - provide_after:.1f} s of it the test's own")
          if late:
              everyone = [alpha, gamma]
              state()
          assert not late, late
          for address, own in [("${vip4}", client4), ("${vip6}", client6)]:
              answers = ask(address, 40)
              assert answers == [own] * 40, answers
      assert not problems, problems
      print("TAILNET_ENTRY_NODE_OK")
    '';
}
