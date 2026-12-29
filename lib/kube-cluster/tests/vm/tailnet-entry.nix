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
          environment.systemPackages = [pkgs.curl pkgs.tcpdump];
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
        web = start_web(alpha)
        alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside=allow --overwrite")
        alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/service.json")

        gate4 = gate.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        gate6 = gate.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()
        client4 = client.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        client6 = client.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()
        client.succeed(f"ip route add ${vip4}/32 via {gate4}; ip -6 route add ${vip6}/128 via {gate6}")

        def follow(address):
            """Each packet of a few requests, at every step of the way."""
            host = f"[{address}]" if ":" in address else address
            watched = [gate, alpha, beta, gamma]
            for machine in watched:
                machine.succeed("nft reset counters table inet public-entry > /dev/null; rm -f /tmp/way; (timeout 12 tcpdump -lnvi any -s 160 'not udp and not port 22 and not port 6443 and not port 2379 and not port 2380 and (tcp or icmp or icmp6 or proto 4 or proto 41 or ip6 proto 4 or ip6 proto 41)' > /tmp/way 2>&1 &) ; sleep 1")
            for _ in range(3):
                print(client.execute(f"curl -sv -m 2 http://{host}/cgi-bin/ip 2>&1 | tail -3")[1])
            for machine in watched:
                machine.execute("sleep 6")
                print(f"--- {machine.name}: the way of {address}\n{machine.execute(f'grep -aF -B1 {address} /tmp/way | cut -c1-230 | head -40; echo; echo dropped by the entry table:; nft list table inet public-entry | grep -E counter.*drop')[1]}")
            print(gate.execute("nft list ruleset | grep -E 'counter packets [1-9].*drop'; nstat -asz | grep -vE ' 0 +0.0' | grep -iE 'drop|discard|InNoRoutes|RPFilter|invalid|InAddrErrors'")[1])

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
            alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")

        with subtest("what else comes out of the tunnel"):
            print(gate.execute("timeout 8 tcpdump -lnvi pe0 -c 12 -Q in 2>&1 | cut -c1-200")[1])

        with subtest("a request is answered, the client's address is kept"):
            for address, own in [("${vip4}", client4), ("${vip6}", client6)]:
                try:
                    host = f"[{address}]" if ":" in address else address
                    client.wait_until_succeeds(f"curl -s -m 3 http://{host}/cgi-bin/ip", timeout=60)
                    answers = ask(address, 60)
                    print(f"{address}: {len(answers)} answers, {set(answers)}")
                    assert answers == [own] * 60, answers
                except Exception:
                    follow(address)
                    state()
                    raise
        print("TAILNET_ENTRY_OK")
      '';
  }
