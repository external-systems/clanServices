# <distro>-tailnet-l7: Cilium's HTTP and DNS rules on a cluster on the
# tailnet, both families (DP-K27). tailscaled would set
# `net.ipv4.conf.all.src_valid_mark`, with which the kernel drops every IPv4
# packet such a rule redirects. The suite shows that the setting is the
# cause, that nothing tailscaled does brings it back, and that the tailnet
# works without it: direct, through the relay, with a new route. It also
# measures how long pods of two nodes lose each other when tailscaled
# restarts, dies, or is changed by a switch.
#
#   alpha  the server
#   beta   a worker, where the judged pod runs
#   guest  on the tailnet, no member: offers a route
{
  lib,
  nodes,
  distro,
}: let
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha"];
    workers = ["beta"];
    guests = ["guest"];
    splitDns = true;
  };
in {
  name = "${distro}-tailnet-l7";
  inherit (base) clan;
  nodes =
    base.nodes
    // {
      beta = {
        imports = [base.nodes.beta];
        specialisation = {
          # a deploy that changes tailscaled's unit
          changed.configuration.systemd.services.tailscaled.environment.TEST_CHANGED = "1";
          # the system as it was before D303
          unfixed.configuration = {
            boot.kernel.sysctl."net.ipv4.conf.all.src_valid_mark" = lib.mkOverride 10 null;
            systemd.services = {
              tailscaled.environment.TS_DEBUG_DISABLE_SRC_VALID_MARK = lib.mkForce null;
              "${distro}-${distro}-pod-routes".partOf = lib.mkForce ["tailscaled-set.service" base.agentUnit];
            };
          };
        };
      };
    };

  testScript = ''
    ${base.script}
    import re
    import time

    SETTING = "net.ipv4.conf.all.src_valid_mark"
    NAMES = ["kubernetes.default.svc.cluster.local", "outside.example"]

    def until(check, limit=120):
        """Whether the Python `check()` holds within `limit` seconds."""
        end = time.time() + limit
        while time.time() < end:
            if check():
                return True
            time.sleep(2)
        return False

    def setting():
        return {machine.name: machine.succeed(f"sysctl -n {SETTING}").strip() for machine in [alpha, beta]}

    def status(client, address, path):
        """The HTTP status a pod gets from `address`, empty without an answer."""
        host = f"[{address}]" if ":" in address else address
        out = alpha.execute(f"{KUBECTL} exec {client} -- wget -S -T 4 -O /dev/null http://{host}:8080{path} 2>&1")[1]
        found = re.findall(r"HTTP/1\.[01] ([0-9]{3})", out)
        return found[-1] if found else ""

    def answers():
        """{client, family, path: status}, from both nodes."""
        return {
            f"{where} {family} {path}": status(client, address, path)
            for where, client in clients.items()
            for family, address in [("IPv4", target[1]), ("IPv6", target[2])]
            for path in ["/cgi-bin/ip", "/other"]
        }

    def judged(got):
        """The HTTP rule holds everywhere: one path answers, Envoy refuses the other."""
        return all(code == ("200" if key.endswith("ip") else "403") for key, code in got.items())

    def resolved():
        """{client, name: whether it resolves}, from both nodes."""
        return {
            f"{where} {name}": alpha.execute(f"timeout 15 env {KUBECTL} exec {client} -- nslookup {name} 2>&1 | grep -A3 -F 'Name:' | grep -F Address")[0] == 0
            for where, client in clients.items()
            for name in NAMES
        }

    def policy(name, spec):
        body = {"apiVersion": "cilium.io/v2", "kind": "CiliumNetworkPolicy", "metadata": {"name": name, "namespace": "default"}, "spec": spec}
        alpha.succeed(f"cat > /tmp/{name}.json <<'EOF'\n{json.dumps(body)}\nEOF")
        alpha.succeed(f"{KUBECTL} apply -f /tmp/{name}.json")

    def path_to_beta():
        """How alpha's tailscaled reaches beta: `via DERP(...)` or an address."""
        return alpha.execute(f"tailscale ping --until-direct=false -c 3 --timeout 4s {at['beta'][0]} 2>&1 | grep -F pong | tail -n 1")[1].strip()

    def works():
        """Whether the setting is off on both nodes and the HTTP rule holds
        on both families, same node and across nodes; and what was seen."""
        until(lambda: judged(answers()), limit=90)
        now, got = setting(), answers()
        return set(now.values()) == {"0"} and judged(got), f"{now} {json.dumps(got)}"

    with subtest("the cluster"):
        # Cilium's operator on beta reaches the API over the tailnet; it gives
        # up its lease when tailscaled is away too long, and starts again
        expect_daemon_abort(r"Leader election lost, shutting down")
        plain = head.succeed("headscale auth keys create tailnet --expiry 1h").strip()
        at = {"alpha": join(alpha, key_of("alpha")), "beta": join(beta, key_of("beta")), "guest": join(guest, plain)}
        ready(alpha, ["alpha", "beta"])
        web = start_web(alpha)
        target = web["beta"]
        alpha.succeed(f"{KUBECTL} run near --image=busybox:1.36.1 --overrides='{{\"spec\":{{\"nodeName\":\"beta\",\"terminationGracePeriodSeconds\":1}}}}' -- sleep infinity")
        alpha.succeed(f"{KUBECTL} wait --for=condition=Ready pod/near --timeout=120s")
        clients = {"near": "near", "far": web["alpha"][0]}
        # CoreDNS runs and every pod resolves
        wrong = names_unresolved(alpha, web)
        assert wrong == [], f"{wrong}"

    with subtest("the HTTP and the DNS rule"):
        before = answers()
        control("KL01 without a rule the pod answers both paths itself", all(code == ("200" if key.endswith("ip") else "404") for key, code in before.items()), json.dumps(before))
        policy("http", {
            "endpointSelector": {"matchLabels": {"app": "web"}},
            "ingress": [{"fromEndpoints": [{}], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}], "rules": {"http": [{"method": "GET", "path": "/cgi-bin/ip"}]}}]}],
        })
        verdict("KL01 the HTTP rule works on a cluster as it starts", *works())
        control("KL02 without a DNS rule both names resolve", all(resolved().values()), "")
        policy("dns", {
            "endpointSelector": {},
            "egress": [
                {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}], "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchName": NAMES[0]}]}}]},
                {"toEndpoints": [{}]},
            ],
        })
        wanted = {f"{where} {name}": name == NAMES[0] for where in clients for name in NAMES}
        until(lambda: resolved() == wanted)
        got = resolved()
        verdict("KL02 the DNS rule resolves the allowed name only, from both nodes", got == wanted, json.dumps(got))

    with subtest("the setting is the cause"):
        beta.succeed(f"sysctl -w {SETTING}=1")
        got = answers()
        control("KL03 with the setting on, IPv4 fails on beta and IPv6 works", all((code == "") == ("IPv4" in key) for key, code in got.items()), json.dumps(got))
        beta.succeed(f"sysctl -w {SETTING}=0")
        verdict("KL03 the HTTP rule works with the setting off again", *works())

    def gap(act, limit=90):
        """Seconds without an answer between pods of two nodes while `act()`
        runs on a node, for IPv4 and IPv6. The pod on alpha asks."""
        source = web["alpha"][0]
        hosts = {"4": target[1], "6": f"[{target[2]}]"}
        alpha.succeed(f"{KUBECTL} exec {source} -- sh -c 'rm -f /tmp/stop /tmp/beats*'")
        for family, host in hosts.items():
            loop = f"while [ ! -e /tmp/stop ]; do wget -q -T 1 -O /dev/null http://{host}:8080/cgi-bin/ip && cut -d\\  -f1 /proc/uptime >> /tmp/beats{family}; sleep 0.2; done"
            alpha.succeed(f"{KUBECTL} exec {source} -- sh -c '({loop}) >/dev/null 2>&1 &'")
        alpha.wait_until_succeeds(f"{KUBECTL} exec {source} -- test -s /tmp/beats4 -a -s /tmp/beats6", timeout=60)
        time.sleep(2)
        act()
        began = time.time()
        back = until(lambda: all(alpha.execute(f"{KUBECTL} exec {source} -- wget -q -T 2 -O /dev/null http://{host}:8080/cgi-bin/ip")[0] == 0 for host in hosts.values()), limit=limit)
        # a later loss counts too: the units settle
        time.sleep(max(0, 20 - (time.time() - began)))
        alpha.wait_until_succeeds(f"{KUBECTL} exec {source} -- touch /tmp/stop", timeout=60)
        found = {}
        for family in hosts:
            beats = [float(line) for line in alpha.succeed(f"{KUBECTL} exec {source} -- cat /tmp/beats{family}").split()]
            found[family] = round(max(after - before for before, after in zip(beats, beats[1:])), 1)
        print(f"MEASURED gap {found}, back {back}")
        return back and all(seconds < 30 for seconds in found.values()), f"longest pause in seconds {found}, back {back}"

    with subtest("tailscaled restarts under a running cluster"):
        for machine in [beta, alpha]:
            result = gap(lambda: machine.succeed("systemctl restart tailscaled.service"))
            verdict("KL04 pods of two nodes reach each other again after a restart of tailscaled", *result)
            said = machine.succeed("journalctl -b -u tailscaled -o cat | grep -cF 'skipping src_valid_mark' || true").strip()
            control("KL04 tailscaled came to the setting at both starts, and skipped it", int(said) >= 2, f"{machine.name}: {said} times")
        verdict("KL04 the HTTP rule works after a restart of tailscaled", *works())
        result = gap(lambda: beta.succeed("systemctl kill -s KILL tailscaled.service"))
        verdict("KL09 pods of two nodes reach each other again after tailscaled died", *result)
        control("KL09 tailscaled started again by itself", beta.succeed("systemctl show -p NRestarts --value tailscaled.service").strip() != "0", "")

    with subtest("a switch that changes tailscaled's settings"):
        before = beta.succeed("systemctl show -p MainPID --value tailscaled.service").strip()
        result = gap(lambda: beta.succeed("/run/current-system/specialisation/changed/bin/switch-to-configuration test", timeout=300))
        control("KL10 the switch restarted tailscaled", beta.succeed("systemctl show -p MainPID --value tailscaled.service").strip() != before, before)
        verdict("KL10 pods of two nodes reach each other again after the switch", *result)
        verdict("KL10 the HTTP rule works after the switch", *works())

    with subtest("from a system without the fix to this one"):
        def reached():
            return all(alpha.execute(f"{KUBECTL} exec {web['alpha'][0]} -- wget -q -T 2 -O /dev/null http://{host}:8080/cgi-bin/ip")[0] == 0 for host in [target[1], f"[{target[2]}]"])

        # no HTTP rule here: without the fix it fails on IPv4 by itself
        alpha.succeed(f"{KUBECTL} delete ciliumnetworkpolicy http --wait=true")
        beta.succeed("/run/booted-system/specialisation/unfixed/bin/switch-to-configuration test", timeout=300)
        control("KL11 the pods reach each other before the restart", until(reached, limit=60), "")
        beta.succeed("systemctl restart tailscaled.service")
        beta.sleep(10)
        control("KL11 without the fix a restart of tailscaled parts the pods for good", not until(reached, limit=40), "")
        control("KL11 without the fix tailscaled turns the setting on", until(lambda: setting()["beta"] == "1", limit=20), f"{setting()}")
        beta.succeed("systemctl restart ${distro}-${distro}-pod-routes.service")
        fact("KL11 a restart of the pod routes' unit by hand heals it", until(reached, limit=60), "")
        result = gap(lambda: beta.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=300))
        verdict("KL11 pods of two nodes reach each other again after the switch that brings the fix", *result)
        alpha.succeed(f"{KUBECTL} apply -f /tmp/http.json")
        verdict("KL11 the HTTP rule works after that switch", *works())

    with subtest("a new route"):
        number = next(node["id"] for node in json.loads(head.succeed("headscale nodes list -o json")) if at["guest"][0] in json.dumps(node))
        guest.succeed("sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1")
        # the generated policy gives a worker no route
        policy_file = "${nodes.head.services.headscale.settings.policy.path}"
        more = {"action": "accept", "src": ["tag:${distro}-worker"], "dst": ["198.51.100.0/24:*"]}
        head.succeed(f"jq -c '.acls += [{json.dumps(more)}]' {policy_file} > /run/policy.json && mount --bind /run/policy.json {policy_file}")
        head.succeed("systemctl restart headscale.service")
        head.wait_until_succeeds("headscale nodes list", timeout=60)
        guest.succeed("tailscale set --advertise-routes=198.51.100.0/24")
        head.wait_until_succeeds(f"headscale nodes routes set {number} 198.51.100.0/24", timeout=60)
        control("KL05 beta got the new route", until(lambda: "198.51.100.0/24" in beta.succeed("ip route show table 52")), beta.succeed("ip route show table 52"))
        verdict("KL05 the HTTP rule works with a new route", *works())

    with subtest("a direct path, then the relay"):
        until(lambda: "192.168.1." in path_to_beta() or "2001:db8:1:" in path_to_beta(), limit=90)
        direct = path_to_beta()
        fact("KL07 the nodes reach each other directly", "pong" in direct and "DERP" not in direct, direct)
        alpha.succeed("nft add table inet cut && nft 'add chain inet cut in { type filter hook input priority -300; }' && nft 'add chain inet cut out { type filter hook output priority -300; }'")
        peers = ["ip {} 192.168.1.0/24", "ip6 {} 2001:db8:1::/64"]
        for peer in peers:
            alpha.succeed(f"nft 'add rule inet cut in {peer.format('saddr')} udp dport != 53 udp sport != 53 drop'")
            alpha.succeed(f"nft 'add rule inet cut out {peer.format('daddr')} udp dport != 53 udp sport != 53 drop'")
        relayed = until(lambda: "DERP" in path_to_beta(), limit=90)
        control("KL08 with UDP cut the nodes use the relay", relayed, path_to_beta())
        verdict("KL08 the HTTP rule works through the relay", *works())
        alpha.succeed("nft delete table inet cut")

    hostile_finish()
    print("TAILNET_L7_OK")
  '';
}
