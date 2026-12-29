# Public addresses of a cluster on the tailnet (specs/tailnet-services.md
# §6): `gate` is the entry and no node, `client` a machine of the underlay
# that knows no tailnet. The provider is a route on the client.
{
  lib,
  distro,
}: let
  vip4 = "203.0.113.10";
  vip6 = "2001:db8:f::10";
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha"];
    workers = ["beta" "gamma"];
    guests = ["gate"];
    outsiders = ["client"];
  };
  service = builtins.toJSON {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "web";
      namespace = "default";
      labels."clan.lol/pool" = "public";
      annotations."lbipam.cilium.io/ips" = "${vip4},${vip6}";
    };
    spec = {
      type = "LoadBalancer";
      externalTrafficPolicy = "Local";
      ipFamilyPolicy = "RequireDualStack";
      ipFamilies = ["IPv4" "IPv6"];
      selector.app = "web";
      ports = [
        {
          port = 80;
          targetPort = 8080;
        }
      ];
    };
  };
in
  lib.recursiveUpdate (removeAttrs base ["script"]) {
    clan.inventory.instances = {
      edge = {
        module.name = "edge";
        module.input = "self";
        roles.entry.machines.gate.settings = {
          cluster = distro;
          uplink = "eth1";
        };
      };
      ${distro}.roles = lib.genAttrs ["server" "agent"] (_: {
        settings.pools.public = {
          blocks = ["${vip4}/32" "${vip6}/128"];
          delivery = "shared-bgp";
          public = true;
        };
      });
    };
    nodes =
      base.nodes
      // {
        client = {pkgs, ...}: {
          environment.systemPackages = [
            pkgs.curl
            pkgs.tcpdump
            (pkgs.writeShellApplication {
              name = "hold-all";
              runtimeInputs = [pkgs.coreutils pkgs.curl];
              text = ''
                rm -rf /tmp/held; mkdir /tmp/held
                for n in $(seq 40); do
                  host=${vip4}
                  if [ $((n % 2)) = 0 ]; then host='[${vip6}]'; fi
                  curl -sN "http://$host/cgi-bin/stream" > "/tmp/held/$n" &
                done
                wait
              '';
            })
            (pkgs.writeShellApplication {
              name = "ask-all";
              # A transient unit has no path of its own.
              runtimeInputs = [pkgs.coreutils pkgs.curl];
              text = ''
                port=20000
                while [ ! -e /tmp/stop ]; do
                  port=$((port + 1))
                  host=${vip4}
                  if [ $((port % 2)) = 0 ]; then host='[${vip6}]'; fi
                  (
                    at=$(date +%s.%N | cut -c1-14)
                    code=$(curl -s -m 2 --local-port "$port" -o /dev/null -w '%{http_code}' "http://$host/cgi-bin/ip" || true)
                    echo "$at $port $code" >> /tmp/answers
                  ) &
                  sleep 0.2
                done
                wait
              '';
            })
          ];
          environment.etc."service.json".text = service;
        };
        gate = {pkgs, ...}: {
          imports = [base.nodes.gate];
          environment.systemPackages = [pkgs.tcpdump];
        };
        alpha.imports = [base.nodes.alpha {environment.etc."tailnet/service.json".text = service;}];
      };
    testScript =
      base.script
      + ''
        join(alpha, key_of("alpha"))
        join(beta, key_of("beta"))
        join(gamma, key_of("gamma"))
        join(gate, key_of("gate"))
        ready(alpha, ["alpha", "beta", "gamma"])
        # Before the pods: Cilium needs up to 20 s per node to take a new
        # namespace label to pods that run already, and refuses until then.
        alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside=allow --overwrite")
        web = start_web(alpha)
        alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/service.json")

        gate4 = gate.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        gate6 = gate.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()
        client4 = client.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        client6 = client.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()
        client.succeed(f"ip route add ${vip4}/32 via {gate4}; ip -6 route add ${vip6}/128 via {gate6}")

        def state():
            for machine, commands in [
                (gate, ["vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast' -c 'show bfd peers brief'", "ip route show proto bgp; ip -6 route show proto bgp", "ip nexthop; ip route show table 7400; ip rule", "nft list table inet public-entry", "journalctl -b -u public-entry-flows -u frr -u tailnet-peers --no-pager | tail -40"]),
                (beta, ["vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast'", "ip -d link show type ip6tnl", "ip rule; ip route show table 7200; ip -6 route show table 7200", "clan-source-filter hits", "nft list table inet public-entry", "journalctl -b -u frr -u tailnet-peers --no-pager | tail -40"]),
                (alpha, [f"{KUBECTL} get svc web -o wide; {KUBECTL} get ciliumbgpnodeconfigs -o yaml | tail -60"]),
            ]:
                for command in commands:
                    print(f"--- {machine.name}: {command}\n{machine.execute(command + ' 2>&1')[1]}")

        def ask(address, count):
            """The client asks `count` times: how often it was answered, and
            the addresses the pods saw."""
            host = f"[{address}]" if ":" in address else address
            out = client.succeed(f"for i in $(seq {count}); do curl -s -m 3 http://{host}/cgi-bin/ip || echo failed; done").split()
            return [line.strip("[]").removeprefix("::ffff:") for line in out]

        def record(machine):
            """Record what this machine sees of the public addresses."""
            machine.succeed("rm -f /tmp/asked; (timeout 900 tcpdump -lntti any -s 160 'port 80 or port 8080 or ip6 proto 4 or ip6 proto 41 or icmp' > /tmp/asked 2>/dev/null &)")

        def now():
            return float(client.succeed("date +%s.%N"))

        def start_asking():
            """Five requests a second, both families in turn, none waits for
            another. Each has a port of its own, so it can be followed."""
            client.succeed("rm -f /tmp/stop /tmp/answers; touch /tmp/answers; systemd-run --unit=asking --collect ask-all")

        def stop_asking(what):
            """The requests that failed: [(when, port)]."""
            client.succeed("touch /tmp/stop; sleep 4")
            lines = [line.split() for line in client.succeed("sort /tmp/answers").splitlines()]
            failed = [(float(line[0]), line[1]) for line in lines if line[2] != "200"]
            print(f"{what}: {len(failed)} of {len(lines)} requests failed: {failed[:40]}")
            assert len(lines) > 20, lines
            return failed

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

        def held():
            """The long connections: {number: (pod, seconds it has run)}."""
            found = {}
            for line in client.succeed("cd /tmp/held; for n in *; do echo $n $(head -1 $n) $(tail -1 $n); done").splitlines():
                parts = line.split()
                if len(parts) == 3 and parts[2].isdigit():
                    found[parts[0]] = (parts[1], int(parts[2]))
            return found

        def broken():
            """The long connections that no longer run."""
            before = held()
            client.succeed("sleep 8")
            after = held()
            return {number for number, (_, at) in before.items() if after[number][1] < at + 5}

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
