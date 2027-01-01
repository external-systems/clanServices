# `floating-ip` moves the public addresses of a cluster on the tailnet
# (specs/tailnet-services.md §6): `alpha` and `beta` are nodes and entries,
# `gamma` is a node only, so a move leaves nodes that keep their connections,
# `client` is also the provider, with its API, its routes and its rule to
# take an address from its holder only.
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
  port = 8090;
  # by the order of the names: alpha, beta, client, gamma, head
  servers = {
    "101" = "192.168.1.1";
    "102" = "192.168.1.2";
  };
  address = "192.168.1.3";
  metadata = "169.254.169.254";
  mockApi = ../../../../services/floating-ip/floating_ip/mock_api.py;
  state = {
    token = "test-token";
    robot_user = "unused";
    robot_password = "unused";
    servers =
      lib.mapAttrs (id: ip: {
        name = id;
        inherit ip;
        route_via = ip;
      })
      servers;
  };
in {
  clan = lib.recursiveUpdate base.clan {
    inventory.instances.web-ip = {
      module.name = "floating-ip";
      module.input = "self";
      roles.candidate = {
        settings = {
          entry = distro;
          provider = {
            endpoint = "http://${address}:${toString port}/v1";
            # a made-up token of the mock, no secret
            credentials.token = "/etc/floating-ip-test/token";
          };
        };
        # no `target`: each reads its own id from the metadata service (D103)
        machines = {
          alpha = {};
          beta = {};
        };
      };
    };
  };
  nodes = let
    candidate = {environment.etc."floating-ip-test/token".text = "test-token";};
  in
    base.nodes
    // {
      alpha.imports = [base.nodes.alpha candidate];
      beta.imports = [base.nodes.beta candidate];
      # the gateway of the nodes, and the provider's metadata service
      head = {pkgs, ...}: {
        imports = [base.nodes.head];
        networking.firewall.allowedTCPPorts = [80];
        environment = {
          systemPackages = [pkgs.nftables];
          etc."mock/state.json".text = builtins.toJSON state;
        };
        systemd.services.mock-metadata = {
          description = "The mock of the provider's metadata service";
          wantedBy = ["multi-user.target"];
          path = [pkgs.iproute2];
          serviceConfig = {
            ExecStartPre = "${pkgs.iproute2}/bin/ip address replace ${metadata}/32 dev lo";
            ExecStart = "${pkgs.python3}/bin/python3 ${mockApi} 80 /etc/mock/state.json";
          };
        };
      };
      client = {pkgs, ...}: {
        imports = [base.nodes.client];
        networking.firewall.allowedTCPPorts = [port];
        environment.etc = {
          "mock/state.json".text = builtins.toJSON (state
            // {
              floating_ips = {
                "1" = {
                  name = "web4";
                  ip = vip4;
                  type = "ipv4";
                  server = null;
                };
                "2" = {
                  name = "web6";
                  ip = "2001:db8:f::/64";
                  type = "ipv6";
                  server = null;
                };
              };
              route_hook = "/etc/mock/route-hook {ip} {via}";
            });
          "mock/route-hook".source = lib.getExe (pkgs.writeShellApplication {
            name = "route-hook";
            runtimeInputs = [pkgs.iproute2 pkgs.nftables];
            text = ''
              number=''${2##*.}
              case "$1" in
                *:*) family=ip6 to="2001:db8:1::$number" ;;
                *) family=ip to=$2 ;;
              esac
              ip route replace "$1" via "$to"
              echo "table inet provider-$family; delete table inet provider-$family; table inet provider-$family { chain in { type filter hook input priority -50; $family saddr $1 ether saddr != 52:54:00:12:01:0$number counter drop; }; }" | nft -f -
            '';
          });
        };
        systemd.services.mock-provider = {
          description = "The mock of the provider's API";
          wantedBy = ["multi-user.target"];
          path = [pkgs.iproute2];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${mockApi} ${toString port} /etc/mock/state.json";
        };
      };
    };
  testScript =
    base.script
    + ''
      import time

      both = {"alpha": alpha, "beta": beta}
      NODE = {"101": "alpha", "102": "beta"}
      UNIT = "floating-ip-web-ip.service"

      def moves():
          """Every move the provider did, in order."""
          log = json.loads(client.succeed("curl -s http://127.0.0.1:${toString port}/_log"))
          return [(move["ip"], NODE[str(move["server"])]) for move in log["moves"]]

      def mock(**settings):
          client.succeed(f"curl -s -X POST -d '{json.dumps(settings)}' http://127.0.0.1:${toString port}/_control >/dev/null")

      def gateway_silent(names):
          """The nodes' gateway answers these no more: they are unhealthy."""
          macs = ", ".join(both[name].succeed("cat /sys/class/net/public/address").strip() for name in names)
          rule = f"ether saddr {{ {macs} }} drop;" if names else ""
          head.succeed(f"echo 'table netdev silent; delete table netdev silent; table netdev silent {{ chain in {{ type filter hook ingress device eth1 priority -500; {rule} }}; }}' | nft -f -")

      def metrics(name):
          """(healthy, holder), as the alert rules read them."""
          return both[name].succeed("cat /run/floating-ip-web-ip/metrics.prom").split()[1::2]

      def states(up):
          return {name: both[name].succeed("edge-entry status").split()[-1] for name in up}

      def report(up):
          print(f"moves: {moves()}")
          for name in up:
              for command in [
                  f"edge-entry status; journalctl -b -u {UNIT} -u floating-ip-web-ip-leave -u public-entry-apply --no-pager | tail -40",
                  "ls -la /run/public-entry; head /run/public-entry/state /run/public-entry/applied",
                  "vtysh -c 'show bgp summary' -c 'show ip route bgp' -c 'show ipv6 route bgp'; ip rule; ip -6 rule",
              ]:
                  print(f"--- {name}: {command}\n{both[name].execute(command + ' 2>&1')[1]}")

      def settled(name, up, limit):
          """Until the provider, the lock and every entry agree on `name`."""
          started = time.monotonic()
          want = {other: "held" if other == name else "released" for other in up}
          last = {}
          while time.monotonic() - started < limit:
              last = states(up)
              places = dict(moves())
              if last == want and len(places) == 2 and set(places.values()) == {name}:
                  return round(time.monotonic() - started, 1)
              time.sleep(1)
          report(up)
          raise AssertionError(f"{name} does not hold the addresses after {limit} s: {last}, {moves()}")

      def answered(what, count=40):
          for address, own in [("${vip4}", client4), ("${vip6}", client6)]:
              answers = ask(address, count)
              print(f"{what}, {address}: {len(answers)} answers, {set(answers)}")
              if answers != [own] * count:
                  report([name for name, machine in both.items() if machine.is_up()])
              assert answers == [own] * count, answers

      def to_beta():
          """The decider of alpha stops: beta takes the free lock."""
          alpha.succeed(f"systemctl stop {UNIT}")
          settled_beta = time.monotonic()
          while set(dict(moves()).values()) != {"beta"}:
              assert time.monotonic() - settled_beta < 90, moves()
              time.sleep(1)
          alpha.succeed(f"systemctl start {UNIT}")
          settled("beta", ["alpha", "beta"], 60)

      def hold():
          """40 long connections, 20 per family, made while every entry has
          dealt its slots out: a slot in use waits for its connection."""
          client.execute("systemctl stop holding; pkill -f cgi-bin/stream; true")
          client.succeed("sleep 30")
          client.succeed("systemd-run --unit=holding --collect hold-all; sleep 6")
          found = held()
          print(f"held: { {pod: sum(1 for p, _ in found.values() if p == pod) for pod in {p for p, _ in found.values()}} }")
          assert len(found) == 40, found
          return found

      def kept(what, before, gone=None):
          """Every connection runs that is not on `gone`, the pod of the node
          that went (a node that restarts gets a pod with a new name)."""
          lost = broken()
          assert gone is None or gone in {pod for pod, _ in before.values()}, f"no connection on {gone}"
          there = {n for n, (pod, _) in before.items() if pod != gone}
          print(f"FINDING {what}: {len(lost & there)} of {len(there)} long connections to other nodes lost, {len(lost - there)} of {len(before) - len(there)} to the node that went")
          families = {n: "IPv6" if int(n) % 2 == 0 else "IPv4" for n in lost & there}
          if lost & there:
              problems.append((what, families))

      problems = []

      def outage(failed):
          """From the first failed request to the last one, in seconds."""
          return round(failed[-1][0] - failed[0][0] + 2, 1) if failed else 0

      ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
      alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")

      with subtest("one machine takes both addresses, the other releases them"):
          started = time.monotonic()
          while len(moves()) < 2:
              if time.monotonic() - started > 180:
                  report(both)
                  raise AssertionError("nobody moved the addresses")
              time.sleep(1)
          first = moves()[0][1]
          settled(first, both, 60)
          for name, machine in both.items():
              user = machine.succeed(f"ps -o uid= -p $(systemctl show -P MainPID {UNIT})").strip()
              print(f"{name}: the decider runs as {user}")
              assert user != "0"
              # D103: the id of the metadata service is the target
              own = machine.succeed("curl -s -m 5 http://${metadata}/hetzner/v1/metadata/instance-id").strip()
              assert NODE[own] == name, own
              machine.succeed(f"journalctl -u {UNIT} --no-pager | grep 'start: target {own} ' >/dev/null")
          # control: nobody else may write who holds them
          for machine in both.values():
              machine.fail("setpriv --reuid=65534 --regid=65534 --clear-groups edge-entry hold")
          answered(f"{first} holds")

      with subtest("nothing moves while nothing changes"):
          before = len(moves())
          start_asking()
          client.succeed("sleep 40")
          failed = stop_asking("a quiet time")
          assert not failed, failed
          assert len(moves()) == before, moves()

      with subtest("a rollout of the backends moves nothing"):
          before = len(moves())
          alpha.succeed(f"{KUBECTL} rollout restart ds/web && {KUBECTL} rollout status ds/web --timeout=180s")
          assert len(moves()) == before, moves()
          answered("after the rollout")

      with subtest("the cluster does not answer for 45 s: the address stays and is served"):
          before = len(moves())
          expect_daemon_abort(r"Leader election lost, shutting down")
          expect_daemon_abort(r"failed to start: Get .*/api/v1/namespaces/kube-system.*: EOF")
          alpha.succeed("systemctl stop ${base.serverUnit}")
          client.succeed("sleep 45")
          # it cannot renew the lock, so it yields (D235), and serves
          assert states([first]) == {first: "yielding"}, states(both)
          answered("the cluster is away")
          alpha.succeed("systemctl start ${base.serverUnit}")
          alpha.wait_until_succeeds(f"{KUBECTL} get --raw=/readyz", timeout=300)
          settled(first, both, 120)
          assert len(moves()) == before, moves()

      with subtest("an unhealthy holder and a dead provider: the address stays; the provider is back: it moves once"):
          before = len(moves())
          other = "beta" if first == "alpha" else "alpha"
          mock(down=True)
          gateway_silent([first])
          alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system get configmap floating-ip-web-ip -o jsonpath='{{.data.holderIdentity}}' | grep -x {other}", timeout=120)
          client.succeed("sleep 15")
          assert len(moves()) == before and states(both)[other] != "held", f"{moves()} {states(both)}"
          answered("the provider is away")
          # back, with a switch that takes 10 s
          mock(down=False, move_delay=10)
          settled(other, both, 180)
          answered(f"{other} holds")
          mock(move_delay=0)
          gateway_silent([])
          client.succeed("sleep 30")
          # one move of each address, and the healthy old holder takes none back
          assert len(moves()) == before + 2, moves()
          settled(other, both, 30)
          first = other

      with subtest("every candidate looks bad: nothing moves, and nobody reports the lock"):
          before = len(moves())
          assert metrics(first) == ["1", "1"], metrics(first)
          gateway_silent(list(both))
          for machine in both.values():
              machine.wait_until_succeeds("test \"$(awk '{print $2}' /run/floating-ip-web-ip/metrics.prom | tr -d '\\n')\" = 00", timeout=90)
          assert len(moves()) == before, moves()
          answered("nobody is healthy")
          gateway_silent([])
          started = time.monotonic()
          while "1" not in [metrics(name)[1] for name in both]:
              assert time.monotonic() - started < 120, [metrics(name) for name in both]
              time.sleep(2)
          first = moves()[-1][1]
          client.succeed("sleep 15")
          first = moves()[-1][1]
          settled(first, both, 90)

      with subtest("a reapply of the network keeps the public addresses (D293)"):
          for name, machine in both.items():
              code, out = machine.execute("netif-preview 2>&1")
              print(f"{name}: a reapply would change:\n{out}")
              machine.succeed("systemctl start netif-drift.service")
          before = len(moves())
          rules = {name: machine.succeed("ip rule; ip -6 rule") for name, machine in both.items()}
          start_asking()
          for machine in both.values():
              machine.succeed("systemctl restart ifstate.service")
          client.succeed("sleep 5")
          failed = stop_asking("a reapply of the network")
          assert not failed, failed
          assert rules == {name: machine.succeed("ip rule; ip -6 rule") for name, machine in both.items()}
          assert len(moves()) == before, moves()
          answered("after the reapply")

      with subtest("the addresses move between two entries that live (D298)"):
          if first == "beta":
              beta.succeed(f"systemctl stop {UNIT}")
              settled_alpha = time.monotonic()
              while set(dict(moves()).values()) != {"alpha"}:
                  assert time.monotonic() - settled_alpha < 90, moves()
                  time.sleep(1)
              beta.succeed(f"systemctl start {UNIT}")
              settled("alpha", both, 60)
          before = hold()
          to_beta()
          client.succeed("sleep 5")
          kept("a move between two entries", before)

      with subtest("a planned shutdown moves the addresses first"):
          answered("beta holds")
          before_shutdown, gone = hold(), pods(alpha)["beta"][0]
          before = len(moves())
          start_asking()
          client.succeed("sleep 5")
          beta.succeed("systemd-run --on-active=1 --timer-property=AccuracySec=100ms systemctl poweroff")
          beta.wait_for_shutdown()
          settled("alpha", ["alpha"], 30)
          client.succeed("sleep 10")
          failed = stop_asking("a planned shutdown")
          print(f"planned shutdown: {outage(failed)} s, moves {moves()[before:]}")
          if outage(failed) > 5:
              report(["alpha"])
          assert outage(failed) <= 5, failed
          kept("a planned shutdown", before_shutdown, gone)
          answered("alpha holds")

      with subtest("the machine is back and takes nothing"):
          before = len(moves())
          beta.start()
          beta.wait_for_unit(UNIT, timeout=180)
          alpha.wait_until_succeeds(f"{KUBECTL} get node beta | grep -w Ready", timeout=180)
          client.succeed("sleep 20")
          assert states(both) == {"alpha": "held", "beta": "released"}, states(both)
          assert len(moves()) == before, moves()
          answered("beta is back")

      with subtest("the holder dies: the other takes the addresses by itself"):
          to_beta()
          answered("beta holds again")
          before_crash, gone = hold(), pods(alpha)["beta"][0]
          start_asking()
          client.succeed("sleep 5")
          beta.crash()
          took = settled("alpha", ["alpha"], 60)
          client.succeed("sleep 10")
          failed = stop_asking("the holder dies")
          print(f"dead holder: settled after {took} s, {outage(failed)} s of failed requests")
          if outage(failed) > 45:
              report(["alpha"])
          assert outage(failed) <= 45, failed
          # a sender that waited through the outage tries again late
          client.succeed("sleep 40")
          kept("the holder dies", before_crash, gone)
          answered("alpha holds after the crash")
      assert not problems, problems
      print("TAILNET_FLOATING_IP_OK")
    '';
}
