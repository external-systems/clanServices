# Probe: the routes of G come from BGP. Cilium announces the Service address
# over the tailnet, FRR on the entry accepts unknown workers (listen range)
# and installs ECMP by itself. One multipoint ip6tnl device per machine: the
# next hop is the worker's tailnet IPv6 address, for both families, and no
# neighbour entry is needed (`nbma.sh`). Throwaway, see `run`.
#   peering = "direct": Cilium speaks to the entries (no BFD, 9 s hold time;
#             the reply route is static)
#   peering = "frr":    Cilium speaks to FRR on its own node, that one to the
#             entries (BFD, and the reply route comes from the entry)
{
  org,
  run ? 1,
  mtu ? 1360,
  mode ? "vxlan",
  peering ? "direct",
  resilient ? false,
  ...
} @ args: let
  # FRR 10.7.1 with FRRouting/frr#22330 (merged 2026-07-07, in no release)
  pkgs =
    if resilient
    then args.pkgs.extend (_: prev: {frr = prev.frr.overrideAttrs (o: {patches = (o.patches or []) ++ [./frr-22330-resilience.patch];});})
    else args.pkgs;
  inherit (pkgs) lib;
  cilium = import ./cilium.nix {
    inherit pkgs org mtu mode who;
    overhead = 40;
    extraValues.bgpControlPlane.enabled = true;
    serviceLabels.announce = "bgp";
  };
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
    n4 = 8;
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
            q = c.recv(2048)
            if b"/hold" in q:
                import time
                c.sendall(b"HTTP/1.0 200 OK\r\n\r\n")
                while True: c.sendall((os.environ.get("NODE", "?") + "\n").encode()); time.sleep(0.3)
            if b"/big" in q:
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
    environment.systemPackages = [pkgs.iperf3 pkgs.tcpdump pkgs.jq pkgs.curl hold];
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

  hold = pkgs.writers.writePython3Bin "hold" {flakeIgnore = ["E" "W"];} ''
    # hold ADDRESS N: N long connections; /tmp/hold says how many still live
    import socket, sys, threading, time, collections
    state = {}
    def one(i):
        try:
            s = socket.create_connection((sys.argv[1], 80), 5); s.settimeout(4); s.sendall(b"GET /hold HTTP/1.0\r\n\r\n"); s.recv(19)
            while True:
                d = s.recv(4096)
                if not d: raise OSError("closed")
                state[i] = d.split()[-1].decode()
        except OSError: state[i] = "BROKEN"
    for i in range(int(sys.argv[2])): threading.Thread(target=one, args=(i,), daemon=True).start()
    while True:
        time.sleep(0.5); open("/tmp/hold", "w").write(str(dict(collections.Counter(state.values()))))
  '';
  relayCert = pkgs.runCommand "relay-cert" {nativeBuildInputs = [pkgs.openssl];} ''
    mkdir $out; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj /CN=hs.test -addext subjectAltName=DNS:hs.test -keyout $out/hs.test.key -out $out/hs.test.crt
  '';
  bfd = ''
    bfd
     profile fast
      transmit-interval 300
      receive-interval 300
      detect-multiplier 3
     exit
    exit
  '';
  frrMember = {
    services.frr = {
      bgpd.enable = true;
      bfdd.enable = true;
    };
  };
  # nothing here names a worker: the same text for one or a hundred
  entryNode = name: {
    imports = [(member name) frrMember];
    services.frr.config = ''
      frr defaults datacenter
      allow-reserved-ranges
      ${lib.optionalString resilient "zebra nexthop-group resilience buckets 256 idle-timer 10 unbalanced-timer 3600"}
      ipv6 prefix-list PUBLIC6 seq 5 permit 2001:db8:f::/64 ge 128
      ip prefix-list PUBLIC4 seq 5 permit 203.0.113.0/24 ge 32
      route-map FROM-WORKER permit 10
       match ip address prefix-list PUBLIC4
      exit
      route-map FROM-WORKER permit 20
       match ipv6 address prefix-list PUBLIC6
      exit
      route-map NOTHING deny 10
      exit
      route-map HOLDER permit 10
       set metric ${
        if name == "b1"
        then "10"
        else "20"
      }
      exit
      router bgp 64600
       no bgp default ipv4-unicast
       bgp bestpath as-path multipath-relax
       bgp allow-martian-nexthop
       neighbor W peer-group
       neighbor W remote-as external
       neighbor W disable-connected-check
       neighbor W timers 3 9
       neighbor W capability extended-nexthop
       ${lib.optionalString (peering == "frr") "neighbor W bfd profile fast"}
       bgp listen limit 500
       bgp listen range fd7a:115c:a1e0::/48 peer-group W
       address-family ipv4 unicast
        neighbor W activate
        neighbor W route-map FROM-WORKER in
        neighbor W route-map NOTHING out
        neighbor W default-originate route-map HOLDER
        neighbor W maximum-prefix 100
        maximum-paths 64
       exit-address-family
       address-family ipv6 unicast
        neighbor W activate
        neighbor W route-map FROM-WORKER in
        neighbor W route-map NOTHING out
        neighbor W default-originate route-map HOLDER
        neighbor W maximum-prefix 100
        maximum-paths 64
       exit-address-family
      exit
      ${bfd}
    '';
  };
  # the same on every worker; the test adds the entries' addresses
  workerFrr = lib.optionalAttrs (peering == "frr") (lib.recursiveUpdate frrMember {
    services.frr.config = ''
      frr defaults datacenter
      allow-reserved-ranges
      ip prefix-list DEFAULT4 seq 5 permit 0.0.0.0/0
      ipv6 prefix-list DEFAULT6 seq 5 permit ::/0
      route-map FROM-CILIUM permit 10
       set ipv6 next-hop global fd7a:115c:a1e0::ffff
      exit
      route-map TO-ENTRY deny 5
       match ip address prefix-list DEFAULT4
      exit
      route-map TO-ENTRY deny 6
       match ipv6 address prefix-list DEFAULT6
      exit
      route-map TO-ENTRY permit 10
       set ipv6 next-hop peer-address
      exit
      route-map FROM-ENTRY permit 10
       match ip address prefix-list DEFAULT4
       set table 7200
      exit
      route-map FROM-ENTRY permit 20
       match ipv6 address prefix-list DEFAULT6
       set table 7200
      exit
      route-map NOTHING deny 10
      exit
      route-map KERNEL permit 10
       match ip address prefix-list DEFAULT4
      exit
      route-map KERNEL permit 20
       match ipv6 address prefix-list DEFAULT6
      exit
      router bgp 64602
       no bgp default ipv4-unicast
       bgp allow-martian-nexthop
       bgp always-compare-med
       neighbor E peer-group
       neighbor E remote-as 64600
       neighbor E disable-connected-check
       neighbor E timers 3 9
       neighbor E timers connect 2
       neighbor E capability extended-nexthop
       neighbor E bfd profile fast
       neighbor ::1 remote-as 64601
       neighbor ::1 disable-connected-check
       neighbor ::1 timers 3 9
       neighbor ::1 capability extended-nexthop
       address-family ipv4 unicast
        neighbor E activate
        neighbor E route-map FROM-ENTRY in
        neighbor E route-map TO-ENTRY out
        neighbor ::1 activate
        neighbor ::1 route-map FROM-CILIUM in
        neighbor ::1 route-map NOTHING out
        maximum-paths 1
        table-map KERNEL
       exit-address-family
       address-family ipv6 unicast
        neighbor E activate
        neighbor E route-map FROM-ENTRY in
        neighbor E route-map TO-ENTRY out
        neighbor ::1 activate
        neighbor ::1 route-map FROM-CILIUM in
        neighbor ::1 route-map NOTHING out
        maximum-paths 1
        table-map KERNEL
       exit-address-family
      exit
      ${bfd}
    '';
  });
  bgp = peers:
    pkgs.writeText "bgp.yaml" (lib.concatMapStringsSep "\n---\n" builtins.toJSON [
      {
        apiVersion = "cilium.io/v2";
        kind = "CiliumBGPClusterConfig";
        metadata.name = "entries";
        spec.bgpInstances = [
          {
            name = "tailnet";
            localASN = 64601;
            inherit peers;
          }
        ];
      }
      {
        apiVersion = "cilium.io/v2";
        kind = "CiliumBGPPeerConfig";
        metadata.name = "entry";
        spec = {
          timers = {
            connectRetryTimeSeconds = 2;
            holdTimeSeconds = 9;
            keepAliveTimeSeconds = 3;
          };
          families =
            map (afi: {
              inherit afi;
              safi = "unicast";
              advertisements.matchLabels.announce = "bgp";
            })
            ["ipv4" "ipv6"];
        };
      }
      {
        apiVersion = "cilium.io/v2";
        kind = "CiliumBGPAdvertisement";
        metadata = {
          name = "services";
          labels.announce = "bgp";
        };
        spec.advertisements = [
          {
            advertisementType = "Service";
            service.addresses = ["LoadBalancerIP"];
            selector.matchLabels.announce = "bgp";
          }
        ];
      }
    ]);
  bgpObjects = bgp (
    if peering == "frr"
    then [
      {
        name = "self";
        peerASN = 64602;
        peerAddress = "::1";
        peerConfigRef.name = "entry";
      }
    ]
    else
      map (e: {
        name = e;
        peerASN = 64600;
        peerAddress = "ENTRY_${e}";
        peerConfigRef.name = "entry";
      }) ["b1" "b2"]
  );
  backend = name: {
    imports = [(member name) workerFrr];
    virtualisation = {
      memorySize = lib.mkForce 3072;
      cores = lib.mkForce 3;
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
    skipTypeCheck = true;
    skipLint = true;
    name = "probe-bgp-${peering}${lib.optionalString resilient "-resilient"}-${mode}-${toString mtu}-${toString run}";
    nodes =
      {
        provider = {
          virtualisation = {
            vlans = builtins.genList (i: i + 1) 8;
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
              8);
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
          # a working relay: the client always speaks TLS to it
          systemd.services.derper = {
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${pkgs.tailscale.derper}/bin/derper -a :3340 -http-port -1 -c /run/derp.key -certmode manual -certdir ${relayCert} -hostname hs.test -stun";
          };
          systemd.services.headscale = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              ExecStartPre = "${pkgs.coreutils}/bin/cp ${policy ["*" "4:*" "41:*"]} /etc/headscale-policy.json";
              ExecStart = "${headscale}/bin/headscale serve";
              StateDirectory = "headscale";
              RuntimeDirectory = "headscale";
            };
          };
        };
      }
      // lib.genAttrs ["b1" "b2"] entryNode // lib.genAttrs ["n1" "n2" "n3" "n4"] backend;
    testScript = ''
      import re, collections, time
      V4, V6 = "203.0.113.10", "2001:db8:f::10"
      PUB4 = ${builtins.toJSON v4}
      PUB6 = ${builtins.toJSON v6}
      members = {"b1": b1, "b2": b2, "n1": n1, "n2": n2, "n3": n3, "n4": n4}
      port = {"b1": "eth3", "b2": "eth4", "n1": "eth5", "n2": "eth6", "n3": "eth7", "n4": "eth8"}
      ts = {}; six = {}; kc = 'k3s kubectl'; peering = '${peering}'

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

      def join(name):
          m = members[name]
          m.succeed("echo TS_DEBUG_MTU=${toString mtu} > /run/ts-env; systemctl restart tailscaled")
          k = key if name != "n4" else hs.succeed("headscale auth keys create tag:node --ephemeral --expiry 1d 2>/dev/null").strip()
          m.succeed(f"tailscale up --login-server http://{PUB4['hs']}:8080 --auth-key {k} --hostname {name} --netfilter-mode=off --accept-dns=false --timeout 60s")
          ts[name] = m.succeed("tailscale ip -4").strip(); six[name] = m.succeed("tailscale ip -6").strip()
          m.succeed(f"ip link add t0 type ip6tnl mode any local {six[name]} remote :: encaplimit none ttl 64; ip link set t0 mtu ${toString (mtu - 40)} up; ip link set tailscale0 txqueuelen 10000; ip -6 route add fd7a:115c:a1e0::/48 dev t0")

      def worker(name):
          """What an elastic worker does at boot. Nothing here runs on another machine."""
          m = members[name]
          m.succeed(f"echo '{ts['n1']} api.test' >> /etc/hosts; mkdir -p /etc/rancher/k3s/config.yaml.d; echo 'node-ip: {ts[name]},{six[name]}' > /etc/rancher/k3s/config.yaml.d/50-node-ip.yaml")
          m.succeed(f"ip rule add from {V4} lookup 7200 pref 91; ip -6 rule add from {V6} lookup 7200 pref 91")
          # Cilium's fast path hands a reply to a device without a route, so a multipoint device cannot find the peer
          for i, e in enumerate(("b1", "b2")):
              m.succeed(f"ip link add te{i} type ip6tnl mode any local {six[name]} remote {six[e]} encaplimit none ttl 64; ip link set te{i} mtu ${toString (mtu - 26)} up; ip -6 route replace {six[e]}/128 dev te{i}")
          if peering == "frr":
              m.succeed("vtysh -c 'conf t' -c 'router bgp 64602' " + " ".join(f"-c 'neighbor {six[e]} peer-group E'" for e in ("b1", "b2")))
          else: reply_by("b1", [name])
          m.succeed("systemctl start --no-block k3s")

      def reply_by(entry, names):
          if peering == "frr": return
          te = "te0" if entry == "b1" else "te1"
          for b in names: members[b].succeed(f"ip route replace default dev {te} table 7200; ip -6 route replace default dev {te} table 7200")

      def hops(name):
          """The workers in the entry's kernel routes, per family."""
          back = {a: n for n, a in six.items()}
          return [sorted(back.get(a, a) for a in set(re.findall(r"fd7a:[0-9a-f:]+", members[name].execute(f"ip {f} route show {v}")[1]))) for f, v in (("-4", V4), ("-6", V6))]

      def until(name, want, limit):
          t = time.time()
          while time.time() - t < limit:
              if hops(name) == [want, want]: return f"{time.time() - t:.1f} s"
              time.sleep(0.2)
          return f"NOT in {limit} s: {hops(name)}"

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

      def load(seconds):
          """A new request every 50 ms from now on, with a time for each."""
          client.succeed(f"rm -f /tmp/load /tmp/load.end; (for i in $(seq {seconds * 20}); do echo $(date +%s.%N) $(curl -gs -m 1 -o /dev/null -w '%{{http_code}}' http://{V4}/) >> /tmp/load; sleep 0.04; done; touch /tmp/load.end) >/dev/null 2>&1 &")

      def lost(what):
          client.wait_for_file("/tmp/load.end"); rows = [l.split() for l in client.succeed("cat /tmp/load").splitlines()]
          bad = [float(r[0]) for r in rows if r[1:] != ["200"]]
          finding(f"{what}: {len(bad)} of {len(rows)} requests lost" + (f", from the first to the last {bad[-1] - bad[0]:.1f} s" if bad else ""))

      def held(what): time.sleep(5); finding(f"60 long connections, {what}: {client.succeed('cat /tmp/hold')}")
      def hold_new(): client.execute("pkill -f bin/hold; sleep 0.5; rm -f /tmp/hold"); client.succeed(f"hold {V4} 60 >/dev/null 2>&1 &"); held("fresh")

      n4.start(); start_all()
      for m in [provider, client, hs, *members.values()]: m.wait_for_unit("multi-user.target")
      holder("b1"); hs.wait_for_open_port(8080); hs.wait_for_open_port(3340)
      key = hs.succeed("headscale auth keys create tag:node --reusable --expiry 1d 2>/dev/null").strip()
      print("==== peering ${peering}, mode ${mode}")
      for name in ("b1", "b2", "n1", "n2", "n3"): join(name)
      finding("table 52 on the entry: " + b1.succeed("ip -6 route show table 52 | tr '\n' ';'"))
      n1.succeed(f"sed 's/API_ADDRESS/{ts['n1']}/' ${cilium.manifest} > /root/cilium.yaml; sed 's/ENTRY_b1/{six['b1']}/; s/ENTRY_b2/{six['b2']}/' ${bgpObjects} > /root/bgp.yaml")
      worker("n1"); n1.wait_until_succeeds(f"{kc} get node n1", timeout=120)
      n1.succeed(f"{kc} apply --server-side -f /root/cilium.yaml >/dev/null")
      worker("n2"); worker("n3")
      n1.wait_until_succeeds(f"[ $({kc} get nodes --no-headers | grep -cw Ready) = 3 ]", timeout=240)
      n1.wait_until_succeeds(kc + " apply -f ${cilium.objects}", timeout=120)
      n1.wait_until_succeeds(kc + " apply -f /root/bgp.yaml", timeout=120)
      if "${mode}" == "native":
          for b in ("n1", "n2", "n3"):
              nets = n1.succeed(kc + f" get node {b} -o jsonpath='{{.spec.podCIDRs[*]}}'").split()
              members[b].succeed(f"tailscale set --advertise-routes {','.join(nets)} --snat-subnet-routes=false --accept-routes")
      n1.wait_until_succeeds(f"[ $({kc} get pods -l app=who --no-headers | grep -cw Running) = 3 ]", timeout=180)
      three = ["n1", "n2", "n3"]
      finding(f"entry b1 has three next hops per family from BGP alone: {until('b1', three, 60)}, entry b2: {until('b2', three, 30)}")
      print("ENTRY\n" + b1.execute("ip route show 203.0.113.10; ip -6 route show 2001:db8:f::10; ip nexthop; vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast 203.0.113.10/32' -c 'show ip route 203.0.113.10' -c 'show ipv6 route 2001:db8:f::10' -c 'show bfd peers brief'")[1])
      print("WORKER\n" + n2.execute("ip rule; ip route show table 7200; ip -6 route show table 7200; ip route get 192.0.2.1 from 203.0.113.10 iif lo; vtysh -c 'show bgp summary' -c 'show bgp ipv4 unicast' -c 'show bgp ipv6 unicast'; k3s crictl exec $(k3s crictl ps -q --name cilium-agent) cilium-dbg bgp routes advertised ipv4 unicast")[1])
      if hops("b1") != [three, three]: raise SystemExit("no routes: stop here")
      before = forged(); time.sleep(3); ask(); ask()
      print("COUNT\n" + n2.execute("ip -s link show t0")[1] + b1.execute("ip -s link show t0")[1])
      speed(); finding(f"packets with a forged sender at the provider: {forged() - before}")

      print("==== a worker joins, ephemeral, no change on any other machine")
      hold_new(); load(180); t = time.time(); join("n4"); worker("n4")
      if "${mode}" == "native":
          n1.wait_until_succeeds(kc + " get node n4 -o jsonpath='{.spec.podCIDRs[*]}' | grep .", timeout=60)
          n4.succeed("tailscale set --advertise-routes " + ",".join(n1.succeed(kc + " get node n4 -o jsonpath='{.spec.podCIDRs[*]}'").split()) + " --snat-subnet-routes=false --accept-routes")
      state = until("b1", three + ["n4"], 240)
      finding(f"from nothing to fourth next hop: {time.time() - t:.0f} s ({state})"); lost("while it joins"); held("after the join"); ask()
      print("==== it leaves with notice: its pod goes first")
      hold_new(); load(20); time.sleep(2)
      n1.succeed(kc + " patch daemonset who --type merge -p '{\"spec\":{\"template\":{\"spec\":{\"affinity\":{\"nodeAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"kubernetes.io/hostname\",\"operator\":\"NotIn\",\"values\":[\"n4\"]}]}]}}}}}},\"updateStrategy\":{\"type\":\"OnDelete\"}}}'")
      finding(f"its route is gone after {until('b1', three, 40)}"); lost("while it leaves"); held("after it left (its own 1/4 must end)")
      print("==== a path that only the relay carries")
      provider.succeed("nft add table inet q; nft 'add chain inet q f { type filter hook forward priority -5; }'; nft add rule inet q f iifname eth7 udp dport != 3478 drop; nft add rule inet q f oifname eth7 udp sport != 3478 drop")
      time.sleep(25); finding("n3 as the entry sees it: " + b1.succeed("tailscale status | grep n3 | cut -c1-140").strip()); finding(f"next hops: {hops('b1')}"); ask(30)
      provider.succeed("nft delete table inet q"); time.sleep(15); finding("direct again: " + b1.succeed("tailscale status | grep n3 | cut -c1-140").strip())
      print("==== a worker dies without notice")
      hold_new(); load(30); time.sleep(3); n3.crash()
      finding(f"its route is gone after {until('b1', ['n1', 'n2'], 40)}"); lost("a worker dies"); held("after the death (its own 1/3 must end)")
      print("==== the entry dies without notice, the address moves at once")
      load(30); time.sleep(3); b1.crash(); reply_by("b2", ["n1", "n2"]); holder("b2"); lost("the entry dies"); ask(30)
      print("LAST\n" + b2.execute("vtysh -c 'show bgp summary' -c 'show bfd peers brief'; journalctl -u frr --no-pager | tail -30")[1])
    '';
  }
