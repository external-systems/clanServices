# Probe G, the network part alone (no Kubernetes): a public address on an
# entry machine, spread by ECMP over backends through a plain GRE tunnel
# inside the tailnet, the client's address kept. Throwaway: it prints
# FINDING lines and asserts nothing but its own set-up.
#   nix build --impure --expr '(import ./g-datapath.nix {pkgs = (builtins.getFlake "nixpkgs").legacyPackages.x86_64-linux;})' -L
{
  pkgs,
  mtu ? 1360,
}: let
  inherit (pkgs) lib;
  headscale = pkgs.runCommand "headscale-0.30.0-beta.1" {} ''
    install -Dm755 ${pkgs.fetchurl {
      url = "https://github.com/juanfont/headscale/releases/download/v0.30.0-beta.1/headscale_0.30.0-beta.1_linux_amd64";
      hash = "sha256-Ai2DpGIZBHLBhpEdZU2IigvyVuqSeH2sDRhr9fYIOEA=";
    }} $out/bin/headscale
  '';
  # one provider port per machine, so that a forged sender is seen
  number = {
    client = 1;
    hs = 2;
    b1 = 3;
    b2 = 4;
    n1 = 5;
    n2 = 6;
    n3 = 7;
  };
  v4 = lib.mapAttrs (_: n: "198.51.100.${toString (n * 4 + 2)}") number;
  v6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::2") number;
  policy = protocols:
    pkgs.writeText "policy.json" (builtins.toJSON {
      tagOwners."tag:node" = [];
      grants = [
        {
          src = ["tag:node"];
          dst = ["tag:node"];
          ip = protocols;
        }
      ];
    });
  config = (pkgs.formats.yaml {}).generate "headscale.yaml" {
    server_url = "http://${v4.hs}:8080";
    listen_addr = "0.0.0.0:8080";
    noise.private_key_path = "/var/lib/headscale/noise.key";
    database = {
      type = "sqlite";
      sqlite.path = "/var/lib/headscale/db.sqlite";
    };
    dns = {
      magic_dns = false;
      override_local_dns = false;
      base_domain = "tail.test";
    };
    derp = {
      server.enabled = false;
      urls = [];
      # plain text: a region id is a bare number, which Nix cannot name
      paths = [
        (pkgs.writeText "derp.yaml" ''
          regions:
            900:
              regionid: 900
              regioncode: t
              regionname: t
              nodes: [{name: 900a, regionid: 900, hostname: hs.test, ipv4: ${v4.hs}, derpport: 3340, insecurefortests: true}]
        '')
      ];
    };
    policy = {
      mode = "file";
      path = "/etc/headscale-policy.json";
    };
  };
  who = pkgs.writers.writePython3 "who" {flakeIgnore = ["E" "W"];} ''
    import socket, threading, os
    def serve(fam, addr):
        s = socket.socket(fam); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if fam == socket.AF_INET6: s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s.bind((addr, 80)); s.listen(512)
        while True:
            c, a = s.accept(); threading.Thread(target=answer, args=(c, a)).start()
    def answer(c, a):
        try:
            if b"/big" in c.recv(2048):
                c.sendall(b"HTTP/1.0 200 OK\r\n\r\n"); z = bytes(1 << 20)
                while True: c.sendall(z)
            c.sendall(f"HTTP/1.0 200 OK\r\n\r\n{os.uname().nodename} {a[0]}\n".encode())
        except OSError: pass
        finally: c.close()
    threading.Thread(target=serve, args=(socket.AF_INET, "0.0.0.0")).start(); serve(socket.AF_INET6, "::")
  '';
  base = name: {
    virtualisation = {
      vlans = [number.${name}];
      memorySize = 1024;
      cores = 2;
    };
    networking = {
      useDHCP = false;
      firewall.enable = false;
      interfaces.eth1 = {
        ipv4.addresses = lib.mkForce [
          {
            address = v4.${name};
            prefixLength = 30;
          }
        ];
        ipv6.addresses = lib.mkForce [
          {
            address = v6.${name};
            prefixLength = 64;
          }
        ];
      };
      defaultGateway = {
        address = "198.51.100.${toString (number.${name} * 4 + 1)}";
        interface = "eth1";
      };
      defaultGateway6 = {
        address = "2001:db8:${toString number.${name}}::1";
        interface = "eth1";
      };
    };
    environment.systemPackages = [pkgs.iperf3 pkgs.tcpdump pkgs.jq pkgs.curl];
  };
  member = name: {
    imports = [(base name)];
    services.tailscale.enable = true;
    systemd.services.tailscaled.serviceConfig.EnvironmentFile = ["-/run/ts-env"];
    boot.kernel.sysctl = {
      "net.ipv4.ip_forward" = 1;
      "net.ipv6.conf.all.forwarding" = 1;
      "net.ipv4.conf.all.rp_filter" = 0;
      "net.ipv4.conf.default.rp_filter" = 0;
      "net.ipv4.fib_multipath_hash_policy" = 1;
      "net.ipv6.fib_multipath_hash_policy" = 1;
    };
  };
  backend = name: {
    imports = [(member name)];
    systemd.services.who = {
      wantedBy = ["multi-user.target"];
      serviceConfig.ExecStart = who;
    };
    systemd.services.iperf = {
      wantedBy = ["multi-user.target"];
      serviceConfig.ExecStart = "${pkgs.iperf3}/bin/iperf3 -s";
    };
  };
in
  pkgs.testers.runNixOSTest {
    name = "probe-g-datapath-${toString mtu}";
    nodes =
      {
        provider = {
          virtualisation = {
            vlans = builtins.genList (i: i + 1) 7;
            memorySize = 1024;
            cores = 4;
          };
          networking = {
            useDHCP = false;
            firewall.enable = false;
            interfaces = lib.listToAttrs (lib.genList (i:
                lib.nameValuePair "eth${toString (i + 1)}" {
                  ipv4.addresses = lib.mkForce [
                    {
                      address = "198.51.100.${toString ((i + 1) * 4 + 1)}";
                      prefixLength = 30;
                    }
                  ];
                  ipv6.addresses = lib.mkForce [
                    {
                      address = "2001:db8:${toString (i + 1)}::1";
                      prefixLength = 64;
                    }
                  ];
                })
              7);
          };
          boot.kernel.sysctl = {
            "net.ipv4.ip_forward" = 1;
            "net.ipv6.conf.all.forwarding" = 1;
            "net.ipv4.conf.all.rp_filter" = 0;
            "net.ipv4.conf.default.rp_filter" = 0;
          };
          environment.systemPackages = [pkgs.nftables];
        };
        client = base "client";
        hs = {
          imports = [(base "hs")];
          environment.systemPackages = [headscale];
          environment.etc."headscale/config.yaml".source = config;
          systemd.services.headscale = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              ExecStartPre = "${pkgs.coreutils}/bin/cp ${policy ["*" "gre:*"]} /etc/headscale-policy.json";
              ExecStart = "${headscale}/bin/headscale serve";
              StateDirectory = "headscale";
              RuntimeDirectory = "headscale";
            };
          };
        };
      }
      // lib.genAttrs ["b1" "b2"] member // lib.genAttrs ["n1" "n2" "n3"] backend;
    testScript = ''
      import re, collections, time
      V4, V6 = "203.0.113.10", "2001:db8:f::10"
      PUB4 = ${builtins.toJSON v4}
      PUB6 = ${builtins.toJSON v6}
      members = {"b1": b1, "b2": b2, "n1": n1, "n2": n2, "n3": n3}
      port = {"b1": "eth3", "b2": "eth4", "n1": "eth5", "n2": "eth6", "n3": "eth7"}
      ts = {}

      def finding(text): print("FINDING " + text)

      def holder(name):
          """The provider routes the public addresses to one machine, and takes them as sender from that one only."""
          provider.succeed(f"ip route replace {V4}/32 via {PUB4[name]}; ip -6 route replace {V6}/128 via {PUB6[name]}")
          rules = "flush ruleset; table inet p { chain f { type filter hook forward priority 0;"
          for m, dev in port.items():
              own4 = PUB4[m] + (", " + V4 if m == name else ""); own6 = PUB6[m] + (", " + V6 if m == name else "")
              rules += f' iifname "{dev}" ip saddr != {{ {own4} }} counter drop comment "forged-{m}"; iifname "{dev}" ip6 saddr != {{ {own6} }} counter drop comment "forged-{m}";'
          provider.succeed(f"echo '{rules} }};}}' | tr ';' '\n' > /tmp/r; nft -f /tmp/r")

      def forged(): return sum(int(x) for x in re.findall(r"counter packets (\d+)", provider.succeed("nft list ruleset")))

      def tunnel(m, mtu):
          m.execute("ip link del g0 2>/dev/null")
          m.succeed("ip link add g0 type gre external", "ip link set g0 up", f"ip link set g0 mtu {mtu}")
          m.execute("sysctl -qw net.ipv6.conf.g0.disable_ipv6=0 net.ipv4.conf.g0.rp_filter=0")

      def entry(name, backends):
          """Nexthop objects: IPv6 refuses device-only hops in a plain multipath route."""
          m = members[name]
          for f, v, base in (("-4", V4, 100), ("-6", V6, 200)):
              ids = []
              for b in backends:
                  i = base + int(b[1]); ids.append(str(i))
                  code, out = m.execute(f"ip {f} nexthop replace id {i} encap ip src {ts[name]} dst {ts[b]} ttl 64 dev g0 2>&1")
                  if out.strip(): finding(f"entry {name} {f} hop {b}: {out.strip()}")
              code, out = m.execute(f"ip nexthop replace id {base} group {'/'.join(ids)} 2>&1; ip {f} route replace {v} nhid {base} table 100 2>&1; ip {f} rule | grep -q 'lookup 100' || ip {f} rule add to {v} lookup 100 pref 90")
              if out.strip(): finding(f"entry {name} {f}: {out.strip()}")

      def reply_by(name):
          for b in ("n1", "n2", "n3"):
              for f, v in (("-4", V4), ("-6", V6)):
                  code, out = members[b].execute(f"ip {f} addr replace {v} dev lo; ip {f} route replace default encap ip src {ts[b]} dst {ts[name]} ttl 64 dev g0 table 200 2>&1; ip {f} rule | grep -q 'lookup 200' || ip {f} rule add from {v} lookup 200 pref 91")
                  if out.strip(): finding(f"backend {b} {f}: {out.strip()}")

      def ask(n=60):
          for fam, url, me in (("IPv4", f"http://{V4}/", PUB4["client"]), ("IPv6", f"http://[{V6}]/", PUB6["client"])):
              out = client.execute(f"seq {n} | xargs -P 10 -I% sh -c 'curl -gs -m 2 {url} || echo LOST'")[1].split("\n")
              served = collections.Counter(l.split()[0] for l in out if l and l != "LOST"); seen = {l.split()[1] for l in out if l and l != "LOST"}
              finding(f"{fam}: {sum(served.values())} of {n} answered, by {dict(served)}, the client's address kept: {seen == {me}}")

      def speed():
          for fam, v in (("IPv4", V4), ("IPv6", V6)):
              url = f"http://[{v}]/big" if ":" in v else f"http://{v}/big"
              out = client.execute(f"seq 4 | xargs -P 4 -I@ curl -gs -m 5 -o /dev/null -w '%{{speed_download}}\n' {url}")[1].split()
              finding(f"speed, 4 downloads from the public {fam}: {sum(float(x) for x in out) * 8 / 1e9:.2f} Gbit/s")

      start_all()
      for m in [provider, client, hs, *members.values()]: m.wait_for_unit("multi-user.target")
      holder("b1")
      hs.wait_for_open_port(8080)
      key = hs.succeed("headscale auth keys create tag:node --reusable --expiry 1d 2>/dev/null").strip()

      def join(mtu):
          for name, m in members.items():
              m.succeed(f"echo TS_DEBUG_MTU={mtu} > /run/ts-env; systemctl restart tailscaled")
              m.succeed(f"tailscale up --login-server http://{PUB4['hs']}:8080 --auth-key {key} --hostname {name} --netfilter-mode=off --accept-dns=false --timeout 60s")
              ts[name] = m.succeed("tailscale ip -4").strip()
          for b in ("n1", "n2", "n3"):
              for e in ("b1", "b2"):
                  members[e].wait_until_succeeds(f"ping -c 1 -W 1 {ts[b]}", timeout=60)
          finding(f"tailnet up, mtu {b1.succeed('cat /sys/class/net/tailscale0/mtu').strip()}, path: {b1.succeed('tailscale status | grep n1').split()[4:8]}")

      for mtu in (${toString mtu},):
          print(f"==== tailnet mtu {mtu}")
          join(mtu)
          for m in members.values(): tunnel(m, mtu - 24)
          reply_by("b1"); entry("b1", ["n1", "n2", "n3"])
          before = forged(); ask(); speed()
          finding(f"packets with a forged sender at the provider: {forged() - before}")

      print("==== the entry moves to b2")
      entry("b2", ["n1", "n2", "n3"])
      client.succeed(f"(for i in $(seq 100); do curl -gs -m 1 -o /dev/null -w '%{{http_code}}\n' http://{V4}/ || true; sleep 0.05; done) > /tmp/move 2>&1 &")
      time.sleep(1); reply_by("b2"); holder("b2"); time.sleep(9)
      finding(f"moving the entry b1 to b2 under load: {collections.Counter(client.succeed('cat /tmp/move').split())}")
      ask(30)

      print("==== an elastic backend leaves and comes back")
      entry("b2", ["n1", "n2"]); ask(30); entry("b2", ["n1", "n2", "n3"]); ask(30)

      print("==== what the policy must allow")
      for text, src in (("only *", "${policy ["*"]}"), ("* and gre:*", "${policy ["*" "gre:*"]}")):
          hs.succeed(f"cp {src} /etc/headscale-policy.json; headscale policy reload"); time.sleep(4)
          finding(f"policy: {text}"); ask(6)
    '';
  }
