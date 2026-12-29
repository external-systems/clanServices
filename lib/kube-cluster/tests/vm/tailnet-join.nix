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
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  keyFile = "/var/lib/headscale-test/authkey";
in {
  name = "${distro}-tailnet-join";
  inherit (base) clan nodes;

  testScript = ''
    import json

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    TABLE = "inet kube-${distro}-tailnet"

    start_all()

    def join(machine, key):
        machine.wait_for_unit("tailscaled.service")
        machine.succeed(f"mkdir -p /var/lib/headscale-test && printf %s '{key}' > ${keyFile} && sync")
        machine.succeed("systemctl restart --no-block tailscaled-autoconnect.service")
        machine.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        return machine.succeed("tailscale ip").split()

    def opens(machine, address, port):
        host = f"[{address}]" if ":" in address else address
        return machine.execute(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{host.strip('[]')}/{port}'")[0] == 0

    head.wait_for_unit("headscale-tailnet-users.service")
    keys = {name: head.succeed(f"headscale-tailnet-key {name}").strip() for name in ["alpha", "beta"]}
    plain = head.succeed("headscale auth keys create tailnet --expiry 1h").strip()

    with subtest("the cluster comes up on addresses nobody wrote down"):
        verdict("KT01 the server does not start without its address", alpha.execute("systemctl is-active ${distro}.service")[1].strip() != "active", alpha.execute("systemctl is-active ${distro}.service")[1].strip())
        at = {"alpha": join(alpha, keys["alpha"]), "beta": join(beta, keys["beta"])}
        alpha.wait_for_unit("${distro}.service", timeout=600)
        beta.wait_for_unit("${distro}.service", timeout=600)
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta --timeout=20s", timeout=900)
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
        before = beta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${distro}.service")
        beta.succeed("systemctl restart tailnet-peers.service")
        beta.sleep(5)
        after = beta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${distro}.service")
        fact("KT04 the cluster's unit keeps running", before == after, after.strip())

    def pods():
        """The running pods: {node: (name, IPv4, IPv6)}."""
        found = {}
        for item in json.loads(alpha.succeed(f"{KUBECTL} get pods -l app=web -o json"))["items"]:
            ips = [entry["ip"] for entry in item["status"].get("podIPs", [])]
            if item["status"].get("phase") == "Running" and len(ips) == 2 and not item["metadata"].get("deletionTimestamp"):
                v6, v4 = sorted(ips, key=lambda ip: ":" not in ip)
                found[item["spec"]["nodeName"]] = (item["metadata"]["name"], v4, v6)
        return found

    def seen(source, address):
        """The address the pod at `address` sees when the pod `source` asks."""
        host = f"[{address}]" if ":" in address else address
        return alpha.succeed(f"for i in $(seq 40); do {KUBECTL} exec {source} -- wget -q -T 4 -O - http://{host}:8080/cgi-bin/ip && exit 0; sleep 2; done; exit 1", timeout=300).strip().strip("[]").removeprefix("::ffff:")

    with subtest("pods across nodes"):
        for machine in [alpha, beta]:
            machine.wait_until_succeeds("test -s /var/lib/${distro}-${distro}-pod-routes/blocks.json", timeout=120)
        alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/web.json")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=400)
        web = pods()
        assert sorted(web) == ["alpha", "beta"], f"{web}"
        for source, target in [("alpha", "beta"), ("beta", "alpha")]:
            for family in [1, 2]:
                got = seen(web[source][0], web[target][family])
                fact(f"KT05 the pod on {target} sees the pod on {source} at its own address", got == web[source][family], f"{got} for {web[source][family]}")
        for address in web["beta"][1:]:
            control(f"KT06 the server's node reaches the pod at {address}", opens(alpha, address, 8080), "open")
            guest.succeed("tailscale set --accept-routes")
            guest.sleep(3)
            verdict(f"KT06 the guest does not reach the pod at {address}, also with the routes accepted", not opens(guest, address, 8080), "closed")

    with subtest("a worker boots while the API is down"):
        block = json.loads(beta.succeed("cat /var/lib/${distro}-${distro}-pod-routes/blocks.json"))
        boot = alpha.succeed(f"{KUBECTL} get node beta -o jsonpath='{{.status.nodeInfo.bootID}}'").strip()
        beta.succeed("sync")
        # the Cilium operator on the worker loses its lease with the API: an
        # exit it means
        expect_daemon_abort(r"Leader election lost, shutting down")
        alpha.succeed("systemctl stop ${distro}.service")
        beta.shutdown()
        beta.start()
        beta.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        beta.wait_until_succeeds(f"tailscale debug prefs | jq -e '.AdvertiseRoutes | contains({json.dumps(block)})'", timeout=60)
        fact("KT07 it announces its pod blocks from disk", alpha.execute("systemctl is-active ${distro}.service")[1].strip() == "inactive", f"{block}")
        alpha.succeed("systemctl start ${distro}.service", timeout=600)
        # the API still shows the worker as it was before the reboot
        alpha.wait_until_succeeds(f"test \"$({KUBECTL} get node beta -o jsonpath='{{.status.nodeInfo.bootID}}')\" != '{boot}' && {KUBECTL} wait --for=condition=Ready node/beta --timeout=10s", timeout=600)
        alpha.succeed(f"{KUBECTL} delete pod -l app=web --field-selector spec.nodeName=beta --wait=true --timeout=60s")
        alpha.wait_until_succeeds(f"{KUBECTL} rollout status daemonset/web --timeout=20s", timeout=400)
        web = pods()
        assert sorted(web) == ["alpha", "beta"], f"{web}"
        for family in [1, 2]:
            got = seen(web["alpha"][0], web["beta"][family])
            fact("KT07 and its pods answer once the API is back", got == web["alpha"][family], f"{got}")

    hostile_finish()
    print("TAILNET_JOIN_OK")
  '';
}
