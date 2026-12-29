# <distro>-tailnet-join: a cluster on the clan's tailnet
# (specs/tailnet-services.md §5, §8). No node address is written down:
# Headscale assigns them, and every node finds the others by tag.
#
#   head     Headscale
#   alpha    the server
#   beta     a worker
#   guest    on the same tailnet, no member of the cluster
{
  lib,
  distro,
}: let
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha"];
    workers = ["beta"];
    guests = ["guest"];
  };
in {
  name = "${distro}-tailnet-join";
  inherit (base) clan nodes;

  testScript = ''
    ${base.script}
    keys = {name: head.succeed(f"headscale-tailnet-key {name}").strip() for name in ["alpha", "beta"]}
    plain = head.succeed("headscale auth keys create tailnet --expiry 1h").strip()

    with subtest("the cluster comes up on addresses nobody wrote down"):
        verdict("KT01 the server does not start without its address", alpha.execute("systemctl is-active ${base.serverUnit}")[1].strip() != "active", alpha.execute("systemctl is-active ${base.serverUnit}")[1].strip())
        at = {"alpha": join(alpha, keys["alpha"]), "beta": join(beta, keys["beta"])}
        alpha.wait_for_unit("${base.serverUnit}", timeout=600)
        beta.wait_for_unit("${base.agentUnit}", timeout=600)
        ready(alpha, ["alpha", "beta"])
        for name in ["alpha", "beta"]:
            found = alpha.succeed(f"{KUBECTL} get node {name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'").split()
            control(f"KT01 {name} is Ready with its tailnet addresses", sorted(found) == sorted(at[name]), f"{found}")

    with subtest("a machine of the tailnet that is no member"):
        at["guest"] = join(guest, plain)
        guest.wait_until_succeeds(f"tailscale ping -c 1 --timeout 3s {at['alpha'][0]} || tailscale status | grep -F {at['alpha'][0]}", timeout=60)
        for address in at["alpha"]:
            control(f"KT02 the worker reaches the API at {address}", opens(beta, address, 6443), "open")
            verdict(f"KT02 the guest does not reach the API at {address}", not opens(guest, address, 6443), "closed")
            verdict(f"KT02 the guest does not reach etcd at {address}", not opens(guest, address, 2379), "closed")
            verdict(f"KT02 the worker does not reach etcd at {address}", not opens(beta, address, 2379), "closed")
        for address in at["beta"]:
            control(f"KT02 the server reaches the kubelet at {address}", opens(alpha, address, 10250), "open")
            verdict(f"KT02 the guest does not reach the kubelet at {address}", not opens(guest, address, 10250), "closed")

    with subtest("a reload of the firewall"):
        beta.succeed("systemctl reload nftables.service")
        members = beta.succeed(f"nft list set {TABLE} members4")
        fact("KT03 the sets are full again", all(at[name][0] in members for name in ["alpha", "beta"]), members)
        fact("KT03 the server still reaches the kubelet", opens(alpha, at["beta"][0], 10250), "open")

        beta.succeed("systemctl restart nftables.service")
        members = beta.succeed(f"nft list set {TABLE} members4")
        fact("KT03 also after a restart", all(at[name][0] in members for name in ["alpha", "beta"]) and opens(alpha, at["beta"][0], 10250), members)
        beta.succeed("systemctl start clan-guard-verifier.service")
        beta.sleep(12)
        fact("KT03 the verifier accepts the filled sets", beta.execute("nft list table inet clan-lockdown")[0] != 0, "no lockdown")
        beta.succeed(f"nft delete table {TABLE}")
        beta.wait_until_succeeds(f"nft list set {TABLE} members4 | grep -F {at['alpha'][0]}", timeout=60)
        fact("KT03 a deleted table is put back, with its sets", True, "back")
        alpha.wait_until_succeeds(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{at['beta'][0]}/10250'", timeout=60)

    with subtest("the finder restarts"):
        before = beta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${base.agentUnit}")
        beta.succeed("systemctl restart tailnet-peers.service")
        beta.sleep(5)
        after = beta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${base.agentUnit}")
        fact("KT04 the cluster's unit keeps running", before == after, after.strip())

    with subtest("the servers become known while HAProxy still starts"):
        config = beta.succeed("readlink -f /etc/haproxy.cfg").strip()
        port = beta.succeed(f"grep -A6 -E '^ *frontend .*_kubeapi' {config} | grep -oE 'bind 127.0.0.1:[0-9]+' | head -1 | cut -d: -f2").strip()
        fact("KT04 the API's front answers", beta.execute(f"curl -sk -m 5 https://127.0.0.1:{port}/version")[0] == 0, port)
        # HAProxy has read its file, and systemd still calls it `activating`.
        beta.succeed("mkdir -p /run/systemd/system/haproxy.service.d && printf '[Service]\\nExecStartPost=/run/current-system/sw/bin/sleep 8\\n' > /run/systemd/system/haproxy.service.d/slow.conf && systemctl daemon-reload")
        beta.succeed(f"systemctl stop haproxy; sed -i '/^ *server /d' {config}; systemctl start --no-block haproxy; sleep 4; test $(systemctl is-active haproxy) = activating")
        fact("KT04 without a server the API's front is dead", beta.execute(f"curl -sk -m 5 https://127.0.0.1:{port}/version")[0] != 0, port)
        beta.succeed("systemctl restart --no-block tailnet-peers.service")
        beta.wait_until_succeeds(f"grep -qE '^ *server ' {config}", timeout=30)
        code, _ = beta.execute(f"for i in $(seq 30); do curl -sk -m 5 https://127.0.0.1:{port}/version && exit 0; sleep 1; done; exit 1")
        print(beta.execute("journalctl -b -t systemd --no-pager | grep -i haproxy | tail -8")[1])
        fact("KT04 HAProxy takes servers it learns while it starts", code == 0, port)
        beta.succeed("rm -r /run/systemd/system/haproxy.service.d && systemctl daemon-reload")

    with subtest("pods across nodes"):
        for machine in [alpha, beta]:
            machine.wait_until_succeeds("test -s /var/lib/${distro}-${distro}-pod-routes/blocks.json", timeout=120)
        web = start_web(alpha)
        assert sorted(web) == ["alpha", "beta"], f"{web}"
        for source, target in [("alpha", "beta"), ("beta", "alpha")]:
            for family in [1, 2]:
                got = seen(alpha, web[source][0], web[target][family])
                fact(f"KT05 the pod on {target} sees the pod on {source} at its own address", got == web[source][family], f"{got} for {web[source][family]}")
        for address in web["beta"][1:]:
            control(f"KT06 the server's node reaches the pod at {address}", opens(alpha, address, 8080), "open")
            guest.succeed("tailscale set --accept-routes")
            guest.sleep(3)
            verdict(f"KT06 the guest does not reach the pod at {address}, also with the routes accepted", not opens(guest, address, 8080), "closed")

    with subtest("the cluster's DNS"):
        # every name goes to MagicDNS here, headscale's default
        wrong = names_unresolved(alpha, web)
        fact("KT08 the pods resolve names by MagicDNS", wrong == [], f"{wrong}")

    with subtest("a worker boots while the API is down"):
        block = json.loads(beta.succeed("cat /var/lib/${distro}-${distro}-pod-routes/blocks.json"))
        boot = alpha.succeed(f"{KUBECTL} get node beta -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
        beta.succeed("sync")
        # the Cilium operator on the worker loses its lease with the API: an
        # exit it means
        expect_daemon_abort(r"Leader election lost, shutting down")
        alpha.succeed("systemctl stop ${base.serverUnit}")
        beta.shutdown()
        beta.start()
        beta.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        beta.wait_until_succeeds(f"tailscale debug prefs | jq -e '.AdvertiseRoutes | contains({json.dumps(block)})'", timeout=60)
        fact("KT07 it announces its pod blocks from disk", alpha.execute("systemctl is-active ${base.serverUnit}")[1].strip() == "inactive", f"{block}")
        alpha.succeed("systemctl start ${base.serverUnit}", timeout=600)
        # the API still shows the worker as it was before the reboot
        alpha.wait_until_succeeds(f"test \"$({KUBECTL} get node beta -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot}' && {KUBECTL} wait --for=condition=Ready node/beta --timeout=10s", timeout=600)
        alpha.succeed(f"{KUBECTL} delete pod -l app=web --field-selector spec.nodeName=beta --wait=true --timeout=60s")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=400)
        web = pods(alpha)
        assert sorted(web) == ["alpha", "beta"], f"{web}"
        for family in [1, 2]:
            got = seen(alpha, web["alpha"][0], web["beta"][family])
            fact("KT07 and its pods answer once the API is back", got == web["alpha"][family], f"{got}")

    hostile_finish()
    print("TAILNET_JOIN_OK")
  '';
}
