# <distro>-tailnet-hostile: the guards of a cluster on the tailnet under
# attack (specs/tailnet-services.md §8, D273).
#
#   alpha    the server
#   beta     a worker, at the end one that turns bad
#   gamma    a worker, whose pods beta then claims
#   guest    on the tailnet, no member of the cluster
#   mallory  on the underlay only; forges addresses, and holds the address
#            of a provider's metadata service
{
  lib,
  distro,
}: let
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha"];
    workers = ["beta" "gamma"];
    guests = ["guest"];
    outsiders = ["mallory"];
    splitDns = true;
  };
in {
  name = "${distro}-tailnet-hostile";
  inherit (base) clan;
  nodes =
    base.nodes
    // {
      mallory = {pkgs, ...}: {
        environment.systemPackages = [pkgs.python3];
        networking.firewall.enable = false;
      };
    };

  testScript = ''
    ${base.script}
    def dropped(machine, word):
        """The packets dropped at the door: by the source filter, which
        comes first on an uplink, and by a rule of the guard table."""
        rules = json.loads(machine.succeed(f"nft -j list table {TABLE}"))["nftables"]
        lines = [line.split() for line in machine.succeed("clan-source-filter hits").splitlines()]
        filtered = sum(int(words[1]) for words in lines if len(words) == 2 and words[0] in ("100.64.0.0/10", "fd7a:115c:a1e0::/48"))
        return filtered + sum(part["counter"]["packets"] for item in rules if word in item.get("rule", {}).get("comment", "") for part in item["rule"]["expr"] if "counter" in part)

    with subtest("the cluster"):
        plain = head.succeed("headscale auth keys create tailnet --expiry 1h").strip()
        at = {"alpha": join(alpha, key_of("alpha")), "beta": join(beta, key_of("beta")), "gamma": join(gamma, key_of("gamma")), "guest": join(guest, plain)}
        ready(alpha, ["alpha", "beta", "gamma"])
        web = start_web(alpha)
        assert sorted(web) == ["alpha", "beta", "gamma"], f"{web}"
        lan = {name: machine.succeed("ip -j addr show dev eth1 | jq -r '.[0].addr_info[] | select(.scope == \"global\") | .local'").split() for name, machine in [("alpha", alpha), ("beta", beta)]}

    with subtest("a machine of the underlay takes a worker's tailnet address"):
        for index in [0, 1]:
            source, target = at["beta"][index], at["alpha"][index]
            via = next(ip for ip in lan["alpha"] if (":" in ip) == (index == 1))
            flag, bits, any_ip = ("-6", 128, "nodad") if index else ("-4", 32, "")
            mallory.succeed(f"ip {flag} addr add {source}/{bits} dev eth1 {any_ip}")
            mallory.succeed(f"ip {flag} route replace {target}/{bits} via {via} dev eth1 src {source}")
            before = dropped(alpha, "a tailnet source on another link")
            got = opens(mallory, target, 6443)
            after = dropped(alpha, "a tailnet source on another link")
            control(f"KH01 the forged packets arrive and are counted ({target})", after > before, f"{before} -> {after}")
            verdict(f"KH01 a forged tailnet source does not reach the API at {target}", not got, "closed")
            mallory.succeed(f"ip {flag} addr del {source}/{bits} dev eth1")
            mallory.execute(f"ip {flag} route del {target}/{bits}")
            pod = web["alpha"][index + 1]
            mallory.succeed(f"ip {flag} route replace {pod}/{bits} via {via} dev eth1")
            control(f"KH02 the pod at {pod} answers its node", opens(alpha, pod, 8080), "open")
            verdict(f"KH02 the underlay does not reach the pod at {pod}", not opens(mallory, pod, 8080), "closed")

    with subtest("who may announce a pod range"):
        blocks = {name: json.loads(machine.succeed("cat /var/lib/${distro}-${distro}-pod-routes/blocks.json")) for name, machine in [("alpha", alpha), ("beta", beta)]}

        def approved(name):
            """The approved routes of a machine, by its tailnet address."""
            nodes = json.loads(head.succeed("headscale nodes list -o json"))
            return next(node.get("enabledRoutes") or [] for node in nodes if at[name][0] in json.dumps(node))

        control("KH03 a worker's own blocks are approved", set(blocks["beta"]) <= set(approved("beta")), f"{approved('beta')}")
        guest.succeed(f"tailscale set --advertise-routes={','.join(blocks['beta'])}")
        guest.sleep(5)
        verdict("KH03 a machine that is no member gets no pod block approved", not set(blocks["beta"]) & set(approved("guest")), f"{approved('guest')}")
        got = seen(alpha, web["alpha"][0], web["beta"][1])
        fact("KH03 and the pod's traffic still goes to its node", got == web["alpha"][1], got)

    with subtest("a pod"):
        # the image's nc: `-w` ends it
        def pod_opens(address, port):
            return alpha.execute(f"{KUBECTL} exec {web['beta'][0]} -- timeout 6 nc -w 4 {address} {port} </dev/null 2>&1")[0] == 0

        mallory.succeed("ip addr add 169.254.169.254/32 dev eth1")
        mallory.succeed("systemd-run --unit=metadata -- python3 -u -m http.server --bind :: 80")
        via = next(ip for ip in mallory.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").split() if ip.startswith("192.168."))
        beta.succeed(f"ip route replace 169.254.169.254/32 via {via} dev eth1")
        beta.wait_until_succeeds("timeout 4 bash -c 'exec 3<>/dev/tcp/169.254.169.254/80'", timeout=30)
        control("KH04 the node reaches the metadata address", opens(beta, "169.254.169.254", 80), "open")
        # a pod leaves behind its node's address (the uplink is a Cilium
        # device), or no answer would come back
        via6 = "2001:db8:1::" + via.rsplit(".", 1)[1]
        for address, own in [(via, next(ip for ip in lan["beta"] if ":" not in ip)), (via6, next(ip for ip in lan["beta"] if ":" in ip))]:
            control(f"KH04 the pod reaches the underlay at {address}", pod_opens(address, 80), "open")
            host = f"[{address}]" if ":" in address else address
            mallory.succeed("journalctl --rotate --vacuum-time=1s")
            code, _ = alpha.execute(f"{KUBECTL} exec {web['beta'][0]} -- wget -q -T 5 -O /dev/null http://{host}/")
            asked = mallory.succeed("journalctl -u metadata.service -o cat | grep GET || true")
            fact(f"KH04 {address} sees the node, not the pod", code == 0 and own in asked and web["beta"][2 if ":" in address else 1] not in asked, asked.strip())
        verdict("KH04 the pod does not reach the metadata address", not pod_opens("169.254.169.254", 80), "closed")
        for address in at["alpha"]:
            control(f"KH05 the pod reaches the API at {address}", pod_opens(address, 6443), "open")
            verdict(f"KH05 the pod does not reach etcd at {address}", not pod_opens(address, 2379), "closed")
            verdict(f"KH05 the pod does not reach the kubelet at {address}", not pod_opens(address, 10250), "closed")

    with subtest("names, with a DNS server on the uplink"):
        wrong = names_unresolved(alpha, web)
        fact("KH09 the pods resolve names by the uplink's DNS server", wrong == [], f"{wrong}")

    with subtest("a NodePort"):
        code, out = alpha.execute(f"{KUBECTL} create service clusterip probe --tcp=8080:8080 2>&1 && {KUBECTL} delete service probe 2>&1")
        control("KH07 the API takes a ClusterIP Service", code == 0, out.strip()[-160:])
        code, out = alpha.execute(f"{KUBECTL} create service nodeport probe --tcp=8080:8080 2>&1")
        verdict("KH07 the API refuses a NodePort Service", code != 0 and "denied" in out, out.strip()[-160:])

    with subtest("the guard without an answer"):
        control("KH06 the worker reaches the API", opens(beta, at["alpha"][0], 6443), "open")
        alpha.succeed(f"nft flush set {TABLE} members4")
        verdict("KH06 an empty set lets nobody in", not opens(beta, at["alpha"][0], 6443), "closed")
        alpha.succeed("systemctl reload nftables.service")
        fact("KH06 a reload fills it again", opens(beta, at["alpha"][0], 6443), "open")

    with subtest("a worker that turns bad claims another node's pod"):
        # Accepted, and measured here: a cluster is one trust zone
        # (specs/tailnet-services.md §8), and the policy approves a pod
        # route by the tag every worker holds.
        victim = web["gamma"][1]
        control("KH08 the pod on gamma answers alpha", seen(alpha, web["alpha"][0], victim) == web["alpha"][1], victim)
        beta.succeed(f"tailscale set --advertise-routes={','.join(blocks['beta'] + [victim + '/32'])}")
        beta.sleep(10)
        taken = f"{victim}/32" in approved("beta")
        reached = alpha.execute(f"{KUBECTL} exec {web['alpha'][0]} -- wget -q -T 4 -O - http://{victim}:8080/cgi-bin/ip")[0] == 0
        print(f"FINDING KH08 beta's claim of {victim}/32: approved {taken}, the pod still answers alpha {reached}")
        beta.succeed(f"tailscale set --advertise-routes={','.join(blocks['beta'])}")
        fact("KH08 the pod answers again once the claim is gone", seen(alpha, web["alpha"][0], victim) == web["alpha"][1], victim)

    hostile_finish()
    print("TAILNET_HOSTILE_OK")
  '';
}
