# headscale-front: Headscale, Traefik and CrowdSec on ONE machine, whose
# bans close SSH too (specs/ingress.md §9.2; D285, D286).
#
#   server   `ingress` (role `entry`), Headscale (`tls.mode = "ingress"`)
#            and a client of its own tailnet. Two sshd: the machine's, and
#            one on an exempt port, as a remote builder's
#   alice    a tailnet client with a direct path to the server. Every
#            address of `from` is one of its own too: many clients
#   bob      a tailnet client that can reach alice by the relay only
#
# sshd itself refuses an address with failed logins for a while (its
# penalties): it takes the connection and closes it. A ban is told apart
# by the TCP connection, which never comes to be.
{lib, ...}: let
  number = {
    alice = 1;
    bob = 2;
    server = 3;
  };
  address = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  from = {
    reader = "192.168.1.50";
    scanner = "192.168.1.51";
    guesser = "192.168.1.52";
    # in `never`
    home = "192.168.1.53";
    admin = "192.168.1.54";
    unguarded = "192.168.1.55";
    builder = "192.168.1.56";
    after = "192.168.1.57";
  };
  host = "hs.site.test";
  otherSsh = 22998;
  certs = pkgs:
    pkgs.runCommand "headscale-front-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=${host}' \
        -addext "subjectAltName=DNS:${host}"
    '';
  keyFile = "/run/headscale-test/authkey";
in {
  name = "headscale-front";

  clan = {
    directory = ./.;
    test.useContainers = false;
    machines.server = {pkgs, ...}: {
      clan.core.vars.generators."ingress-front-certificate-${host}" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/cert.pem "$out/certificate"
          cp ${certs pkgs}/key.pem "$out/key"
        '';
      };
    };
    inventory = {
      machines = lib.mapAttrs (_: _: {}) number;
      instances = {
        front = {
          module.name = "ingress";
          module.input = "self";
          roles.entry.machines.server.settings = {
            certificates.default = "var";
            http3.enable = false;
            limits = {
              timeouts.read = 5;
              connections = {
                perSecond = 1;
                burst = 60;
              };
            };
            crowdsec = {
              ssh.enable = true;
              exemptPorts.tcp = [otherSsh];
              never = ["100.64.0.0/10" "fd7a:115c:a1e0::/48" from.home];
            };
          };
        };
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.server.settings = {
              serverUrl = "https://${host}";
              baseDomain = "tail.test";
              tls = {
                mode = "ingress";
                ingress.instance = "front";
              };
            };
            client.machines = {
              server = {};
              alice.settings.authKeyFile = keyFile;
              bob.settings.authKeyFile = keyFile;
            };
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      networking.hosts.${address.server} = [host];
      environment.systemPackages = [pkgs.jq pkgs.curl pkgs.netcat];
    };
  in {
    server = {pkgs, ...}: {
      imports = [trust];
      services.openssh = {
        enable = true;
        # a unit per connection; the other form is in `ingress-crowdsec`
        startWhenNeeded = true;
        # as noisy as it gets: every key a client offers is a line
        settings.LogLevel = "VERBOSE";
      };
      networking.firewall.allowedTCPPorts = [otherSsh];
      systemd.services.other-sshd = {
        wantedBy = ["multi-user.target"];
        wants = ["sshd-keygen.service"];
        after = ["sshd-keygen.service"];
        serviceConfig.ExecStart = "${pkgs.openssh}/bin/sshd -D -e -p ${toString otherSsh} -f /etc/ssh/sshd_config -o PidFile=none -o PerSourcePenalties=no";
      };
    };
    alice = {pkgs, ...}: {
      imports = [trust];
      environment.systemPackages = [pkgs.openssh];
    };
    bob.imports = [trust];
  };

  testScript = ''
    import json
    import re
    import time

    SERVER, ALICE, BOB = "${address.server}", "${address.alice}", "${address.bob}"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "${lib.toUpper name} = \"${value}\"") from)}
    PATHS = [".env", ".git/config", ".aws/credentials", ".ssh/id_rsa", "backup.sql", ".htpasswd", ".git/HEAD", ".env.local", "config.php.bak", "dump.sql", ".svn/entries", ".DS_Store", "wp-config.php~", "id_rsa"]
    OTHER = ${toString otherSsh}
    # bounded: a ban also cuts the connection that brought it
    SSH = "timeout 10 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o BatchMode=yes -o IdentitiesOnly=yes"


    def web(source):
        """The status one address gets from Headscale, or 000."""
        return alice.execute(f"curl -s --max-time 4 --interface {source} -o /dev/null -w '%{{http_code}}' https://${host}/health")[1].strip()


    def connects(source, port=22):
        """Whether a TCP connection comes to be: a ban never lets it."""
        return alice.execute(f"nc -z -w 3 -s {source} {SERVER} {port}")[0] == 0


    def scan(source):
        urls = " ".join(f"-o /dev/null 'https://${host}/{p}'" for p in PATHS)
        alice.execute(f"curl -s --max-time 20 --interface {source} {urls}")


    def guess(source, port=22, times=12):
        """Logins of users that do not exist."""
        for n in range(times):
            alice.execute(f"{SSH} -b {source} -p {port} guess{n}@{SERVER} true")


    def banned(address):
        return server.execute(f"nft get element inet ingress-bans banned4 '{{ {address} }}'")[0] == 0


    def wait_ban(address, there=True, timeout=45):
        start = time.monotonic()
        while time.monotonic() - start < timeout:
            if banned(address) == there:
                return round(time.monotonic() - start, 1)
            time.sleep(1)
        return None


    def lift(address):
        server.succeed(f"ingress-cscli decisions delete --ip {address}")
        assert wait_ban(address, there=False) is not None, f"{address} is still banned"


    def to_server(machine):
        """The local ports of a machine's open connections to Traefik."""
        out = machine.succeed(f"ss -Htn state established dst {SERVER} dport = :443")
        return set(re.findall(r"\S+:(\d+)\s+\S+:443", out))


    def tailnet(machine, target, way):
        """Whether a tailnet ping gets there `way` ("DERP" or an address)."""
        out = machine.execute(f"tailscale ping -c 3 --timeout 3s --until-direct=false {target}")[1]
        return f"via {way}" in out, out.strip().splitlines()[-1:] or ["nothing"]


    # The relay is the only way between the two clients.
    alice.start()
    bob.start()
    server.start()
    for machine in [alice, bob]:
        machine.wait_for_unit("multi-user.target")
    # after boot, so that none of them is the one alice sends from by herself
    for source in ${builtins.toJSON (builtins.attrValues from)}:
        alice.succeed(f"ip address add {source}/24 dev eth1")
    mac = {m.name: m.succeed("cat /sys/class/net/eth1/address").strip() for m in [alice, bob]}
    for machine, other in [(alice, mac["bob"]), (bob, mac["alice"])]:
        machine.succeed(f"for t in iptables ip6tables; do $t -t raw -I PREROUTING -m mac --mac-source {other} -j DROP; done")
    # A ban is of one address. With IPv6 too, the tailnet would move there.
    server.wait_for_unit("multi-user.target")
    server.succeed(f"nft 'table inet apart {{ chain in {{ type filter hook prerouting priority raw; ether saddr {mac['alice']} meta nfproto ipv6 drop; }}; }}'")
    for unit in ["ingress-front", "ingress-crowdsec", "ingress-bans", "ingress-bouncer", "other-sshd", "headscale-tailnet-users"]:
        server.wait_for_unit(f"{unit}.service")
    server.wait_for_unit("sshd.socket")
    alice.wait_until_succeeds("curl -sf --max-time 5 https://${host}/health", timeout=120)
    server.wait_until_succeeds("test $(ingress-cscli bouncers list -o json | grep -c '\"last_pull\": \"2') = 1", timeout=60)

    with subtest("only Traefik reaches Headscale"):
        rc = alice.execute(f"curl -s --max-time 3 http://{SERVER}:8085/health")[0]
        verdict("HF01 Headscale's plain port is closed to other machines", rc != 0, f"curl exit {rc}")
        control("HF01 the machine itself reaches it", server.execute("curl -sf --max-time 5 http://127.0.0.1:8085/health")[0] == 0, "8085")

    with subtest("real clients join through Traefik"):
        key = server.succeed("headscale auth keys create tailnet --reusable --expiry 1h").strip()
        for machine in [alice, bob]:
            machine.succeed(f"mkdir -p /run/headscale-test && printf %s '{key}' > ${keyFile}")
            machine.execute("systemctl restart tailscaled-autoconnect.service")
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq length)\" = 3", timeout=120)
        s4, a4, b4 = [m.succeed("tailscale ip -4").strip() for m in [server, alice, bob]]
        alice.wait_until_succeeds(f"ping -c1 -W2 {s4}", timeout=90)
        bob.wait_until_succeeds(f"ping -c1 -W2 {s4}", timeout=90)
        fact("HF02 two clients join through Traefik on Headscale's own machine", True, f"{s4} {a4} {b4}")

    with subtest("the relay and STUN"):
        alice.wait_until_succeeds(f"tailscale ping -c 1 --until-direct=false {b4}", timeout=60)
        apart = all(alice.execute(f"ping -c 2 -W 2 {a}")[0] != 0 for a in [BOB, "2001:db8:1::2"])
        there, back = tailnet(alice, b4, "DERP(tailnet)"), tailnet(bob, a4, "DERP(tailnet)")
        fact("HF03 two clients with no direct path talk by the relay behind Traefik", apart and there[0] and back[0], f"direct path shut: {apart}; {there[1]} {back[1]}")
        check = json.loads(alice.succeed("tailscale netcheck --format=json 2>/dev/null"))
        fact("HF04 STUN answers with the client's own address", check["UDP"] and check["GlobalV4"].startswith(f"{ALICE}:"), json.dumps({k: check[k] for k in ["UDP", "GlobalV4", "PreferredDERP"]}))

    with subtest("quiet for four minutes, then Traefik restarts"):
        before = {m.name: to_server(m) for m in [alice, bob]}
        time.sleep(240)
        after = {m.name: to_server(m) for m in [alice, bob]}
        fact("HF05 control and relay connections stay open for 240 s, the read timeout is 5 s", all(len(before[n]) >= 2 and before[n] <= after[n] for n in before), f"{before} -> {after}")
        server.succeed("systemctl restart ingress-front.service")
        start = time.monotonic()
        alice.wait_until_succeeds(f"tailscale ping -c 1 --timeout 2s --until-direct=false {b4}", timeout=120)
        server.wait_until_succeeds("test \"$(headscale nodes list -o json | jq '[.[] | select(.connectedToControl)] | length')\" = 3", timeout=120)
        gone = [n for m in [alice, bob] for n in [m.name] if before[n] & to_server(m)]
        fact("HF06 after a restart of Traefik every client is back by itself", not gone, f"after {round(time.monotonic() - start, 1)} s; old connections left: {gone}")

    with subtest("a scanner loses SSH too"):
        seen = {s: (web(s), connects(s)) for s in [READER, SCANNER, GUESSER, HOME]}
        fact("HF07 before it, everybody reaches both ports", set(seen.values()) == {("200", True)}, str(seen))
        scan(SCANNER)
        took = wait_ban(SCANNER)
        seen = (web(SCANNER), connects(SCANNER))
        verdict("HF08 who scans the site reaches neither 443 nor 22", took is not None and seen == ("000", False), f"after {took} s: {seen}")
        seen = (web(READER), connects(READER))
        control("HF08 another address reaches both", seen == ("200", True), str(seen))

    with subtest("a guesser loses HTTPS too"):
        guess(GUESSER)
        took = wait_ban(GUESSER)
        seen = (web(GUESSER), connects(GUESSER))
        reasons = server.succeed(f"ingress-cscli alerts list --ip {GUESSER} -o json | jq -r '.[].scenario'").split()
        verdict("HF09 who guesses SSH logins reaches neither 22 nor 443", took is not None and seen == ("000", False) and any("ssh" in r for r in reasons), f"after {took} s: {seen}, {reasons}")
        seen = (web(READER), connects(READER))
        control("HF09 another address reaches both", seen == ("200", True), str(seen))

    with subtest("an exempt address does the same"):
        scan(HOME)
        guess(HOME)
        time.sleep(20)
        seen = (web(HOME), connects(HOME))
        verdict("HF10 an address of `never` is not banned for a scan and guesses", not banned(HOME) and seen == ("200", True), str(seen))
        control("HF10 both were a ban for the others", banned(SCANNER) and banned(GUESSER), "scanner and guesser")

    with subtest("another sshd on an exempt port"):
        seen = {s: (connects(s, OTHER), connects(s)) for s in [SCANNER, GUESSER]}
        fact("HF11 a banned address still reaches the exempt port, and only that", set(seen.values()) == {(True, False)}, str(seen))
        guess(BUILDER, OTHER)
        time.sleep(20)
        lines = int(server.succeed(f"journalctl -u other-sshd -o cat | grep -c 'Invalid user guess.* from {BUILDER}' || true"))
        verdict("HF12 failed logins at another sshd ban nobody", not banned(BUILDER) and lines >= 12, f"{lines} of them in its log")
        guess(BUILDER)
        took = wait_ban(BUILDER)
        control("HF12 the same at the machine's own sshd do", took is not None, f"after {took} s")

    with subtest("logins that succeed"):
        alice.succeed("cd /root && for k in wrong1 wrong2 wrong3 wrong4 right; do ssh-keygen -q -t ed25519 -N ''' -f $k; done")
        pub = alice.succeed("cat /root/right.pub").strip()
        server.succeed(f"mkdir -p -m 700 /root/.ssh && echo '{pub}' > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys")
        keys = " ".join(f"-i /root/{k}" for k in ["wrong1", "wrong2", "wrong3", "wrong4", "right"])


        def logins(source):
            return sum(alice.execute(f"{SSH} {keys} -b {source} root@{SERVER} true")[0] == 0 for _ in range(10))


        done = logins(ADMIN)
        time.sleep(20)
        lines = int(server.succeed(f"journalctl _SYSTEMD_SLICE=system-sshd.slice -o cat | grep -c 'Failed publickey for root from {ADMIN}' || true"))
        verdict("HF13 ten logins, each with four wrong keys first, are no ban", done == 10 and not banned(ADMIN), f"{done} logins, {lines} refused keys in the log")
        # the same engine without the rule for them
        server.succeed(
            "conf=$(systemctl show ingress-crowdsec -p ExecStart --value | grep -oE '/nix/store/[^ ]*ingress-crowdsec.yaml' | head -1); "
            "dir=$(jq -r .config_paths.config_dir $conf) && cp -rL --no-preserve=mode $dir /etc/bare && rm /etc/bare/parsers/s02-enrich/02-offered-keys.yaml && "
            "sed \"s,$dir,/etc/bare,g\" $conf > /etc/bare.yaml && chmod -R a+rX /etc/bare /etc/bare.yaml && mkdir -p /run/systemd/system/ingress-crowdsec.service.d && "
            "printf '[Service]\\nExecStart=\\nExecStart=%s -c /etc/bare.yaml\\n' $(systemctl show ingress-crowdsec -p ExecStart --value | grep -oE '/nix/store/[^ ]*/bin/crowdsec' | head -1) > /run/systemd/system/ingress-crowdsec.service.d/bare.conf && "
            "systemctl daemon-reload && systemctl restart ingress-crowdsec"
        )
        logins(UNGUARDED)
        took = wait_ban(UNGUARDED)
        control("HF13 without its rule they are one", took is not None, f"after {took} s")
        server.succeed("rm -r /run/systemd/system/ingress-crowdsec.service.d && systemctl daemon-reload && systemctl restart ingress-crowdsec")

    with subtest("a banned address keeps its tailnet"):
        alice.wait_until_succeeds(f"tailscale ping -c 5 {s4}", timeout=60)
        direct = tailnet(alice, s4, SERVER)
        server.succeed(f"ingress-cscli decisions add --ip {ALICE} --duration 1h --reason test")
        took = wait_ban(ALICE)
        shut = (web(ALICE), connects(ALICE))
        lost = alice.execute(f"ping -i 1 -c 60 {s4}")[1]
        still = tailnet(alice, s4, SERVER)
        inside = alice.execute(f"nc -z -w 3 {s4} 22")[0] == 0
        verdict("HF14 a ban shuts 443 and 22 to the address, not its tailnet", took is not None and shut == ("000", False) and " 0% packet loss" in lost and still[0] and inside, f"{shut}; before {direct[1]}, then {still[1]}; {lost.strip().splitlines()[-2:]}; SSH in the tailnet: {inside}")
        server.succeed("h=$(nft -a list chain inet ingress-bans bans | grep 'udp dport' | grep -oE 'handle [0-9]+') && nft delete rule inet ingress-bans bans $h")
        time.sleep(5)
        cut = alice.execute(f"ping -i 1 -c 10 {s4}")[0] != 0
        control("HF14 without the open port the tailnet is cut too", cut, f"cut: {cut}; {tailnet(alice, s4, SERVER)[1]}")
        server.succeed("systemctl reload ingress-bans")
        alice.wait_until_succeeds(f"ping -c 1 -W 2 {s4}", timeout=90)
        lift(ALICE)

    with subtest("CrowdSec is away"):
        server.succeed("systemctl kill --signal=KILL ingress-crowdsec ingress-bouncer")
        time.sleep(1)
        crashed = (web(READER), connects(READER))
        server.succeed("systemctl stop ingress-crowdsec ingress-bouncer")
        server.succeed("systemctl restart ingress-front headscale sshd.socket")
        alice.wait_until_succeeds("curl -sf --max-time 5 https://${host}/health", timeout=60)
        scan(AFTER)
        guess(AFTER)
        time.sleep(20)
        seen = (web(READER), connects(READER))
        unguarded = (web(AFTER), connects(AFTER))
        alice.wait_until_succeeds(f"tailscale ping -c 1 --timeout 2s --until-direct=false {b4}", timeout=120)
        fact("HF15 Headscale, its relay and SSH work while CrowdSec is killed, and start without it", crashed == ("200", True) and seen == ("200", True), f"{crashed}, then {seen}")
        control("HF08/HF09 without CrowdSec the same scan and guesses shut nobody out", unguarded == ("200", True), str(unguarded))
        server.succeed("systemctl start ingress-crowdsec ingress-bouncer")
        back = wait_ban(SCANNER, timeout=90)
        fact("HF16 when it is back it has its bans again", back is not None, f"after {back} s")

    hostile_finish()
    print("HEADSCALE_FRONT_OK")
  '';
}
