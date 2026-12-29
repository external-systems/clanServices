# <distro>-tailnet-entry-node-hostile: a machine that is an entry and a
# node, under attack (specs/tailnet-services.md §8). It takes more from the
# tunnel than either alone: requests, and other nodes' answers.
#
#   alpha, beta   entries and nodes; alpha holds the addresses
#   gamma         a worker that turns bad
#   guest         on the tailnet, no member of the cluster
#   client        on the underlay only: the public, and forged packets
{
  lib,
  distro,
}: let
  base = import ./tailnet-entry-base.nix {
    inherit lib distro;
    workers = ["beta" "gamma"];
    entries = ["alpha" "beta"];
    guests = ["guest"];
  };
  inherit (base) vip4 vip6;
  attack = import ./tailnet-attack.nix;
  inherit ((import ../../../public-entry {inherit lib;}).constants) selfSource4 selfSource6;
in {
  inherit (base) clan;
  nodes = base.nodes // lib.genAttrs ["alpha" "beta" "gamma" "guest" "client"] (name: {imports = [base.nodes.${name} attack.module];});

  testScript =
    base.script
    + attack.script
    + ''
      VIPS = ["${vip4}", "${vip6}"]
      own = {"${vip4}": client4, "${vip6}": client6}
      # what alpha's own pods leave with, inside the machine
      inner = ["${selfSource4}", "${selfSource6}"]
      at["guest"] = join(guest, head.succeed("headscale auth keys create tailnet --expiry 1h").strip())
      up = provide(alpha, "public")
      alpha.succeed("edge-entry hold")
      beta.succeed("edge-entry release")

      def passed(machine, host, action):
          """The forged packets (source port 4444), and answers to them, that
          got past the tunnel's device or the uplink."""
          lines = seen_by(machine, f"tcp port 4444 and host {host}", action)
          return [line for line in lines if not any(f" {device} " in line for device in ["pe0", "pr0", "pr1", "public"])]

      # a node has one tunnel device per entry
      tunnels = json.loads(gamma.succeed("ip -d -j link show type ip6tnl"))
      way = next(item["ifname"] for item in tunnels if item and item["linkinfo"]["info_data"].get("remote") == at["alpha"][1])

      with subtest("the public path works"):
          ranges = json.dumps({"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0", "::/0"]}})
          alpha.succeed(f"{KUBECTL} patch svc web --type merge -p '{ranges}'")
          for vip in VIPS:
              host = f"[{vip}]" if ":" in vip else vip
              client.wait_until_succeeds(f"curl -s -m 3 http://{host}/cgi-bin/ip", timeout=120)
              control(f"EN00 the client reaches {vip}", client.execute(f"curl -s -m 5 http://{host}/cgi-bin/ip")[0] == 0, "open")

      with subtest("the public asks an entry for what is inside it"):
          for index in [0, 1]:
              for target, port in [(web["alpha"][index + 1], 8080), (at["alpha"][index], 6443), (at["alpha"][index], 10250), (inner[index], 6443), (inner[index], 10250)]:
                  route(client, target, f"via {up[index]} dev eth1")
                  arrived = seen_by(alpha, f"dst host {target} and tcp dst port {port}", lambda: verdict(f"EN01 the public does not reach {target} port {port}", not opens(client, target, port), "closed"), "public")
                  control(f"EN01 alpha was asked for {target} port {port}", len(arrived) > 0, f"{arrived[:1]}")
          drops = entry_drops(alpha, "only answers to the pods")
          control("EN01 the rule for the pods' own way out counted", drops > 0, f"{drops}")

      with subtest("the public claims the address of alpha's own pods"):
          for index, vip in enumerate(VIPS):
              forged_route(client, vip, f"via {up[index]} dev eth1")
              before = filtered(alpha, "public")
              got = passed(alpha, inner[index], lambda: client.succeed(f"forge eth1 {inner[index]} {vip} 80 S"))
              after = filtered(alpha, "public")
              control(f"EN02 the packet from {inner[index]} arrives and is counted", after > before, f"{before} -> {after}")
              verdict(f"EN02 and goes nowhere ({vip})", got == [], f"{got[:2]}")

      with subtest("tunnelled packets from the underlay"):
          for vip in VIPS:
              before = entry_drops(alpha, "from outside the tailnet")
              got = passed(alpha, own[vip], lambda: client.succeed(f"forge eth1 {own[vip]} {vip} 80 S {client6} {up[1]}"))
              after = entry_drops(alpha, "from outside the tailnet")
              control(f"EN03 a tunnelled packet to {vip} arrives and is counted", after > before, f"{before} -> {after}")
              verdict(f"EN03 and goes nowhere ({vip})", got == [], f"{got[:2]}")

      with subtest("a worker that turns bad: at the entry itself"):
          for index, vip in enumerate(VIPS):
              # what it may send: an answer from a public address
              forged_route(gamma, own[vip], f"dev {way}")
              got = seen_by(client, f"src host {vip} and tcp dst port 7777", lambda: gamma.succeed(f"forge {way} {vip} {own[vip]} 7777 A"), "eth1")
              control(f"EN04 an answer from {vip} passes alpha to the client", len(got) > 0, f"{got[:1]}")
              # the same right, used on what is inside; and no right at all
              for source, kind in [(vip, "a public address"), (own[vip], "a client")]:
                  for target, port in [(web["alpha"][index + 1], 8080), (at["alpha"][index], 10250), (at["alpha"][index], 6443), (up[index], 22), (inner[index], 6443)]:
                      forged_route(gamma, target, f"dev {way}")
                      before = filtered(alpha, "pe0")
                      got = passed(alpha, target, lambda: gamma.succeed(f"forge {way} {source} {target} {port} S"))
                      after = filtered(alpha, "pe0")
                      control(f"EN04 as {kind}, to {target} port {port}: arrives and is counted", after > before, f"{before} -> {after}")
                      verdict(f"EN04 as {kind}, to {target} port {port}: goes nowhere", got == [], f"{got[:2]}")

      with subtest("a worker that turns bad: through the entry"):
          for index, vip in enumerate(VIPS):
              stranger = ["198.51.100.7", "2001:db8:bad::7"][index]
              for source in [stranger, web["gamma"][index + 1], at["gamma"][index]]:
                  before = filtered(alpha, "pe0")
                  got = seen_by(client, f"src host {source} and tcp dst port 7777", lambda: gamma.succeed(f"forge {way} {source} {own[vip]} 7777 A"), "eth1")
                  after = filtered(alpha, "pe0")
                  control(f"EN05 the packet from {source} arrives and is counted", after > before, f"{before} -> {after}")
                  verdict(f"EN05 alpha sends nothing out from {source}", got == [], f"{got[:2]}")
              # into the tailnet, where alpha may go and the worker may not
              target = at["guest"][index]
              forged_route(gamma, target, f"dev {way}")
              before = filtered(alpha, "pe0")
              got = seen_by(guest, f"src host {vip}", lambda: gamma.succeed(f"forge {way} {vip} {target} 22 S"))
              after = filtered(alpha, "pe0")
              control(f"EN05 the packet to a tailnet machine arrives and is counted ({vip})", after > before, f"{before} -> {after}")
              verdict(f"EN05 alpha passes nothing on into the tailnet ({vip})", got == [], f"{got[:2]}")

      with subtest("a worker that turns bad: what it announces"):
          ways = "ip route show table 7200; ip -6 route show table 7200"
          was = [line.split(" proto")[0] for line in alpha.succeed(ways).splitlines()]
          gamma.succeed("ip route add blackhole 198.51.100.7/32; ip -6 route add blackhole 2001:db8:bad::7/128")
          bgp = " ".join(f"-c '{line}'" for line in [
              "configure terminal", "router bgp 4209999001", "no bgp network import-check",
              "address-family ipv4 unicast", "network 198.51.100.7/32", "no neighbor ENTRIES route-map TO-ENTRY out", "neighbor ENTRIES default-originate", "exit-address-family",
              "address-family ipv6 unicast", "network 2001:db8:bad::7/128", "no neighbor ENTRIES route-map TO-ENTRY out", "neighbor ENTRIES default-originate", "exit-address-family",
          ])
          gamma.succeed(f"vtysh {bgp}")
          gamma.sleep(10)
          for family, stranger, vip in [("ipv4", "198.51.100.7", VIPS[0]), ("ipv6", "2001:db8:bad::7", VIPS[1])]:
              told = gamma.succeed(f"vtysh -c 'show bgp {family} unicast neighbors {at['alpha'][1]} advertised-routes'")
              control(f"EN06 the worker announces {stranger}", stranger in told, told[-300:])
              taken = alpha.succeed(f"vtysh -c 'show bgp {family} unicast'; ip route show table all; ip -6 route show table all")
              verdict(f"EN06 alpha does not take {stranger}", stranger not in taken, "no route")
              control(f"EN06 it still has the public address {vip}", vip in taken, "routed")
          now_ = [line.split(" proto")[0] for line in alpha.succeed(ways).splitlines()]
          verdict("EN06 the worker does not become the way of alpha's answers", now_ == was, f"{was} -> {now_}")

      with subtest("a tailnet machine that is no member"):
          for index, vip in enumerate(VIPS):
              sent = []
              got = passed(alpha, own[vip], lambda: sent.extend(seen_by(guest, f"ip6 dst host {at['alpha'][1]}", lambda: guest.succeed(f"forge tailscale0 {own[vip]} {vip} 80 S {at['guest'][1]} {at['alpha'][1]}"), "tailscale0")))
              control(f"EN07 the guest sends a tunnelled packet to {vip}", len(sent) > 0, f"{sent[:1]}")
              verdict(f"EN07 it goes nowhere ({vip})", got == [], f"{got[:2]}")
          for name in ["alpha", "beta"]:
              verdict(f"EN07 the guest opens no BGP session to {name}", not opens(guest, at[name][1], 179) and not opens(guest, at[name][0], 179), "closed")

      with subtest("after it all"):
          for index, vip in enumerate(VIPS):
              host = f"[{vip}]" if ":" in vip else vip
              fact(f"EN08 the client still reaches {vip}", client.execute(f"curl -s -m 5 http://{host}/cgi-bin/ip")[0] == 0, "open")

      hostile_finish()
      print("TAILNET_ENTRY_NODE_HOSTILE_OK")
    '';
}
