# Public addresses of a cluster on the tailnet (specs/tailnet-services.md
# §6): requests, and what becomes of them when a worker dies or returns.
{
  lib,
  distro,
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta" "gamma"];
  };
  inherit (base) vip4 vip6;
in {
  inherit (base) clan nodes;
  testScript =
    base.script
    + ''
      def state():
          for machine, commands in [
              (gate, ["vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast' -c 'show bfd peers brief'", "ip route show proto bgp; ip -6 route show proto bgp", "ip nexthop; ip route show table 7400; ip rule", "nft list table inet public-entry", "journalctl -b -u public-entry-flows -u frr -u tailnet-peers --no-pager | tail -40"]),
              (beta, ["vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast'", "ip -d link show type ip6tnl", "ip rule; ip route show table 7200; ip -6 route show table 7200", "clan-source-filter hits", "nft list table inet public-entry", "journalctl -b -u frr -u tailnet-peers --no-pager | tail -40"]),
              (alpha, [f"{KUBECTL} get svc web -o wide; {KUBECTL} get ciliumbgpnodeconfigs -o yaml | tail -60"]),
          ]:
              for command in commands:
                  print(f"--- {machine.name}: {command}\n{machine.execute(command + ' 2>&1')[1]}")

      def record(machine):
          """Record what this machine sees of the public addresses."""
          machine.succeed("rm -f /tmp/asked; (timeout 900 tcpdump -lntti any -s 160 'port 80 or port 8080 or ip6 proto 4 or ip6 proto 41 or icmp' > /tmp/asked 2>/dev/null &)")

      def follow(failed):
          """Where a few failed requests ended."""
          for _, port in failed[:4] + failed[-4:]:
              for machine in [gate, alpha, beta, gamma]:
                  print(f"--- port {port} on {machine.name}\n{machine.execute(f'grep -aE [.]{port}[^0-9] /tmp/asked | cut -c1-200 | head -6 || true')[1]}")

      def expect_only(failed, start, seconds):
          late = [item for item in failed if not start - 2.5 <= item[0] <= start + seconds]
          if late:
              follow(late)
              state()
          assert not late, f"failed outside the {seconds} s after {start}: {late}"

      with subtest("the entry learns every node"):
          try:
              for family in ["-4 route show ${vip4}", "-6 route show ${vip6}"]:
                  gate.wait_until_succeeds(f"test $(ip {family} proto bgp | grep -c 'dev pe0') -ge 3", timeout=120)
          except Exception:
              state()
              raise

      with subtest("a Service is closed to the public until it says otherwise"):
          code, out = client.execute("curl -s -m 5 http://${vip4}/cgi-bin/ip")
          assert code != 0, out
          ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
          for machine in [gate, alpha, beta, gamma]:
              record(machine)
          start_asking()
          opened = now()
          alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
          client.succeed("sleep 20")
          expect_only(stop_asking("the Service opens"), opened, 5)

      with subtest("a request is answered, the client's address is kept"):
          for address, own in [("${vip4}", client4), ("${vip6}", client6)]:
              try:
                  host = f"[{address}]" if ":" in address else address
                  client.wait_until_succeeds(f"curl -s -m 3 http://{host}/cgi-bin/ip", timeout=60)
                  answers = ask(address, 60)
                  print(f"{address}: {len(answers)} answers, {set(answers)}")
                  assert answers == [own] * 60, answers
              except Exception:
                  state()
                  raise

      with subtest("a worker dies: the others answer"):
          client.succeed("systemd-run --unit=holding --collect hold-all; sleep 6")
          on_beta = {number for number, (pod, _) in held().items() if pod == web["beta"][0]}
          spread = {node: sum(pod == name for pod, _ in held().values()) for node, (name, _, _) in web.items()}
          print(f"long connections per node: {spread}")
          assert sum(spread.values()) == 40 and min(spread.values()) > 0, held()
          assert broken() == set()
          start_asking()
          client.succeed("sleep 5")
          died = now()
          beta.crash()
          client.succeed("sleep 40")
          expect_only(stop_asking("a worker dies"), died, 5)
          for family in ["-4 route show ${vip4}", "-6 route show ${vip6}"]:
              gate.succeed(f"test $(ip {family} proto bgp | grep -c 'dev pe0') = 2")

          lost = broken()
          print(f"long connections lost with the worker: {len(lost)}, it had {len(on_beta)}")
          assert lost == on_beta, (lost, on_beta)

      with subtest("the worker comes back: no request is lost"):
          start_asking()
          back = now()
          beta.start()
          record(beta)
          for family in ["-4 route show ${vip4}", "-6 route show ${vip6}"]:
              gate.wait_until_succeeds(f"test $(ip {family} proto bgp | grep -c 'dev pe0') -ge 3", timeout=300)
          for request in ["dst host ${vip4}", "ip6 dst host ${vip6}"]:
              beta.wait_until_succeeds(f"timeout 5 tcpdump -ni pr0 -c 1 '{request}'", timeout=60)
          client.succeed("sleep 20")
          expect_only(stop_asking("the worker comes back"), back, 0)
          lost = broken() - on_beta
          print(f"long connections lost on the worker's return: {len(lost)} of {40 - len(on_beta)}")
          assert not lost, lost

      with subtest("a node learns an entry while its FRR still starts"):
          # FRR has read its file, and systemd still calls it `activating`.
          gamma.succeed("mkdir -p /run/systemd/system/frr.service.d && printf '[Service]\\nExecStartPost=/run/current-system/sw/bin/sleep 8\\n' > /run/systemd/system/frr.service.d/slow.conf && systemctl daemon-reload")
          gamma.succeed("systemctl stop frr; sed -i '/peer-group ENTRIES$/{/fd7a/d}' /run/public-entry/frr.conf; ! grep -q 'fd7a.*peer-group ENTRIES' /run/public-entry/frr.conf")
          gate.wait_until_succeeds("test $(ip -4 route show ${vip4} proto bgp | grep -c 'dev pe0') = 2", timeout=30)
          gamma.succeed("systemctl start --no-block frr; sleep 4; test $(systemctl is-active frr) = activating")
          gamma.succeed("systemctl restart --no-block tailnet-peers.service")
          gamma.wait_until_succeeds("grep -q 'fd7a.*peer-group ENTRIES' /run/public-entry/frr.conf", timeout=30)
          print(gamma.execute("systemctl is-active frr")[1])
          try:
              gate.wait_until_succeeds("test $(ip -4 route show ${vip4} proto bgp | grep -c 'dev pe0') = 3", timeout=60)
          finally:
              print(gamma.execute("systemctl status frr --no-pager | head -12; vtysh -c 'show bgp summary'; journalctl -b -u frr -u public-entry-frr -t systemd --no-pager | grep -i frr | tail -12")[1])
      print("TAILNET_ENTRY_OK")
    '';
}
