# Probe G with Cilium: a LoadBalancer Service on a public address, k3s and
# Cilium on the backends with their tailnet address as node IP, entries
# without Kubernetes. The entry has ONE multipoint GRE device: the next hop
# is the worker's tailnet address (IPv6: `::a.b.c.d`), so BGP could fill the
# routes. A worker has one GRE device per entry. Throwaway, see `run`.
{
  pkgs,
  org,
  run ? 1,
  mtu ? 1360,
  mode ? "vxlan",
  stopEarly ? false,
}: let
  inherit (pkgs) lib;
  cilium = import ./cilium.nix {inherit pkgs org mtu mode who;};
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
        {
          src = ["10.42.0.0/16" "fd42::/56" "tag:node"];
          dst = ["10.42.0.0/16" "fd42::/56"];
          ip = protocols;
        }
      ];
      autoApprovers.routes = {
        "10.42.0.0/16" = ["tag:node"];
        "fd42::/56" = ["tag:node"];
      };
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
            c.sendall(f"HTTP/1.0 200 OK\r\n\r\n{os.environ.get('NODE', os.uname().nodename)} {a[0]}\n".encode())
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
    virtualisation = {
      memorySize = lib.mkForce 3072;
      cores = lib.mkForce 4;
      diskSize = 8192;
    };
    environment.etc.hosts.mode = "0644";
    services.k3s = {
      enable = true;
      role =
        if name == "n1"
        then "server"
        else "agent";
      token = "probe";
      serverAddr = lib.mkIf (name != "n1") "https://api.test:6443";
      inherit (cilium) images;
      extraFlags = lib.optionals (name == "n1") ["--flannel-backend=none" "--disable-network-policy" "--disable-kube-proxy" "--disable=traefik,servicelb,metrics-server,local-storage,coredns" "--tls-san=api.test" "--cluster-cidr=10.42.0.0/16,fd42::/56" "--service-cidr=10.43.0.0/16,fd43::/112"];
    };
    # started by the test, after the machine joined the tailnet
    systemd.services.k3s.wantedBy = lib.mkForce [];
  };
in
  pkgs.testers.runNixOSTest {
    name = "probe-g-cilium-${mode}-${toString mtu}-${toString run}";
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

      def tunnels(mtu):
          for name, m in members.items():
              if name in ("b1", "b2"):
                  m.succeed(f"ip link add g0 type gre local {ts[name]} ttl 64", f"ip link set g0 mtu {mtu} up")
              else:
                  for e in ("b1", "b2"):
                      m.succeed(f"ip link add g{e} type gre local {ts[name]} remote {ts[e]} ttl 64", f"ip link set g{e} mtu {mtu} up")

      def entry(name, backends):
          m = members[name]
          for f, v, base, pre in (("-4", V4, 100, ""), ("-6", V6, 200, "::")):
              ids = []
              for b in backends:
                  i = base + int(b[1]); ids.append(str(i))
                  code, out = m.execute(f"ip {f} neigh replace {pre}{ts[b]} lladdr {ts[b]} dev g0 nud permanent 2>&1; ip {f} nexthop replace id {i} via {pre}{ts[b]} dev g0 onlink 2>&1")
                  if out.strip(): finding(f"entry {name} {f} hop {b}: {out.strip()}")
              code, out = m.execute(f"ip nexthop replace id {base} group {'/'.join(ids)} 2>&1; ip {f} route replace {v} nhid {base} table 7100 2>&1; ip {f} rule | grep -qw 'lookup 7100' || ip {f} rule add to {v} lookup 7100 pref 90")
              if out.strip(): finding(f"entry {name} {f}: {out.strip()}")

      def reply_by(name):
          for b in ("n1", "n2", "n3"):
              for f, v in (("-4", V4), ("-6", V6)):
                  code, out = members[b].execute(f"ip {f} route replace default dev g{name} table 7200 2>&1; ip {f} rule | grep -qw 'lookup 7200' || ip {f} rule add from {v} lookup 7200 pref 91; ip {f} rule | grep -w 'lookup 7200' >/dev/null || echo 'no rule right after adding it'")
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

      mtu, native = ${toString mtu}, ${
        if cilium.native
        then "True"
        else "False"
      }
      kc = "k3s kubectl"
      print(f"==== mode ${mode}, tailnet mtu {mtu}")
      join(mtu)
      tunnels(mtu - 24)
      n1.succeed(f"sed 's/API_ADDRESS/{ts['n1']}/' ${cilium.manifest} > /root/cilium.yaml")
      for b in ("n1", "n2", "n3"):
          six = members[b].succeed("tailscale ip -6").strip()
          members[b].succeed(f"echo '{ts['n1']} api.test' >> /etc/hosts; mkdir -p /etc/rancher/k3s/config.yaml.d; echo 'node-ip: {ts[b]},{six}' > /etc/rancher/k3s/config.yaml.d/50-node-ip.yaml")
      n1.succeed("systemctl start k3s"); n1.wait_until_succeeds(f"{kc} get node n1", timeout=120)
      n1.succeed(f"{kc} apply --server-side -f /root/cilium.yaml >/dev/null")
      for b in ("n2", "n3"): members[b].succeed("systemctl start --no-block k3s")
      n1.wait_until_succeeds(f"[ $({kc} get nodes --no-headers | grep -cw Ready) = 3 ]", timeout=240)
      finding("nodes and their addresses: " + n1.succeed(kc + " get nodes -o jsonpath='{range .items[*]}{.metadata.name}={.status.addresses[*].address} pods={.spec.podCIDRs} {end}'"))
      n1.wait_until_succeeds(kc + " apply -f ${cilium.objects}", timeout=120)
      if native:
          for b in ("n1", "n2", "n3"):
              nets = n1.succeed(kc + f" get node {b} -o jsonpath='{{.spec.podCIDRs[*]}}'").split()
              members[b].succeed(f"tailscale set --advertise-routes {','.join(nets)} --snat-subnet-routes=false --accept-routes")
      n1.wait_until_succeeds(f"[ $({kc} get pods -l app=who --no-headers | grep -cw Running) = 3 ]", timeout=180)
      time.sleep(5)
      finding("cilium: " + " | ".join(l.strip() for l in n1.execute(kc + " -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E 'health|Routing|Masq|IPAM'")[1].splitlines()))
      pods = {}
      for line in n1.succeed(kc + " get pods -l app=who -o json | jq -r '.items[] | [.spec.nodeName, .metadata.name, .status.podIPs[].ip] | join(\" \")'").splitlines():
          node, *rest = line.split(); pods[node] = rest
      for fam, k in (("IPv4", 1), ("IPv6", 2)):
          addr = pods["n2"][k]; host = f"[{addr}]" if ":" in addr else addr; curl = f"{kc} exec {pods['n1'][0]} -- /bin/curl -gs"
          out = n1.execute(f"{curl} -m 3 http://{host}/")[1].strip()
          big = n1.execute(f"{curl} -m 5 -o /dev/null -w '%{{speed_download}}' http://{host}/big")[1].strip()
          finding(f"pod to pod on another node, {fam}: {out or 'FAILED'}, own address kept: {pods['n1'][k] in out}, {float(big or 0) * 8 / 1e9:.2f} Gbit/s")
      reply_by("b1"); entry("b1", ["n1", "n2", "n3"])
      before = forged()
      # when does the Service answer on every node: seconds after the pods run
      for node in ("n1", "n2", "n3"):
          entry("b1", [node]); t = time.time()
          good = True
          for v in (V4, f"[{V6}]"):
              code, out = client.execute(f"for t in $(seq 25); do ok=1; for i in 1 2 3 4 5; do curl -gsf -m 1 http://{v}/ >/dev/null || {{ ok=0; break; }}; done; [ $ok = 1 ] && exit 0; sleep 0.3; done; exit 1")
              good = good and code == 0
          if not good:
              print(f"STUCK {node}\n" + n1.execute(f"{kc} get pods -A -o wide; {kc} get ciliumnode -o yaml | grep -A12 'pools:'; {kc} get endpointslices -l kubernetes.io/service-name=who -o yaml | grep -E 'nodeName|ready|- 10|- fd'")[1])
              m = members[node]; client.execute(f"(for i in 1 2 3; do curl -gs -m 1 http://{V4}/; done) >/dev/null 2>&1 &")
              print(m.execute(f"set +e; ip -4 rule; ip -4 route show table 7200; ip -4 route get {PUB4['client']} from {V4} iif lo; ip -6 rule; ip -6 route show table 7200; ip -br link; timeout 3 tcpdump -nli any -c 12 'host {V4}' 2>/dev/null | cut -c1-120; C=$(k3s crictl ps -q --name cilium-agent); k3s crictl logs --tail 12 $C 2>&1 | cut -c1-260; journalctl -b --no-pager | grep -iE 'rule|table=200' | tail -12 | cut -c1-300")[1])
          finding(f"{node} alone answers both families: {good}, after {time.time() - t:.1f} s")
      entry("b1", ["n1", "n2", "n3"]); ask()
      for m, dev in ((b1, "any"), (n2, "any")): m.execute(f"timeout 9 tcpdump -nli {dev} -c 60 'ip proto 47 or host {V4}' > /tmp/dump 2>/dev/null &")
      n2.execute(f"{'true'}; ps aux | grep -m1 cilium-agent > /dev/null")
      time.sleep(1); ask(6); time.sleep(2)
      print("DUMP b1\n" + b1.execute("head -24 /tmp/dump; ip nexthop; ip -s link show g0; ip -4 rule")[1])
      print("DUMP n2\n" + n2.execute("head -30 /tmp/dump; ip -s link show gb1; ip -4 rule; ip -4 route show table 7200; ip route get 192.0.2.1 from 203.0.113.10 iif lo; k3s crictl ps | grep agent | cut -c1-12 > /tmp/id; k3s crictl exec $(cat /tmp/id) cilium-dbg bpf lb list | grep -A3 203.0; k3s crictl exec $(cat /tmp/id) cilium-dbg metrics list 2>/dev/null | grep -i drop; k3s crictl exec $(cat /tmp/id) cilium-dbg bpf metrics list | grep -iv forwarded | head -20")[1])
      speed()
      finding(f"packets with a forged sender at the provider: {forged() - before}")

      if ${
        if stopEarly
        then "True"
        else "False"
      }: raise SystemExit(0)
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
