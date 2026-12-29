# <distro>-tailnet-ha: three servers on the tailnet
# (specs/tailnet-services.md §5, D272). The third joins later, with no
# change on the others; then the first is lost.
{
  lib,
  distro,
}: let
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha" "beta" "gamma"];
    workers = ["delta"];
  };
in {
  name = "${distro}-tailnet-ha";
  inherit (base) clan nodes;

  testScript = ''
    ${base.script}
    def servers_of(machine):
        return machine.succeed("cat /etc/haproxy.cfg")

    with subtest("two servers and a worker, then a third server"):
        # the init guard waits for every member that Headscale knows
        at = {"alpha": join(alpha, key_of("alpha"))}
        ready(alpha, ["alpha"])
        at["beta"] = join(beta, key_of("beta"))
        at["delta"] = join(delta, key_of("delta"))
        ready(alpha, ["alpha", "beta", "delta"])
        uptime = delta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${base.agentUnit}")
        assert gamma.execute("systemctl is-active ${base.serverUnit}")[1].strip() != "active"
        at["gamma"] = join(gamma, key_of("gamma"))
        delta.wait_until_succeeds(f"grep -F '{at['gamma'][0]}:6443' /etc/haproxy.cfg", timeout=60)
        fact("KA01 the worker found the new server, and its cluster unit kept running", delta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${base.agentUnit}") == uptime, at["gamma"][0])
        ready(alpha, ["alpha", "beta", "gamma", "delta"])
        etcd = alpha.succeed(f"{KUBECTL} get nodes -l node-role.kubernetes.io/etcd=true -o name").split()
        fact("KA01 three servers hold etcd", len(etcd) == 3, f"{etcd}")
        web = start_web(alpha)
        assert len(web) == 4, f"{web}"
        for name in ["beta", "delta"]:
            assert all(f"{at[server][0]}:6443" in servers_of(beta if name == "beta" else delta) for server in ["alpha", "beta", "gamma"])

    with subtest("the first server is lost"):
        expect_daemon_abort(r"Leader election lost, shutting down")
        alpha.crash()
        beta.wait_until_succeeds(f"{KUBECTL} get --raw /readyz", timeout=120)
        delta.wait_until_succeeds("curl -sk --max-time 4 https://kubeapi-${distro}.test.clan:7443/ping", timeout=60)
        fact("KA02 the worker reaches the API through another server", True, "ping")
        beta.wait_until_succeeds(f"{KUBECTL} create configmap after-the-loss --from-literal=a=b", timeout=120)
        fact("KA02 the cluster still takes writes", True, "configmap")
        got = seen(beta, web["beta"][0], web["delta"][1])
        fact("KA02 pods on the others reach each other", got == web["beta"][1], got)

        wrong = names_unresolved(beta, {node: pod for node, pod in web.items() if node != "alpha"})
        fact("KA04 names resolve with a server lost", wrong == [], f"{wrong}")

    with subtest("it comes back"):
        # first the cluster calls the node lost
        beta.wait_until_succeeds(f"{KUBECTL} get node alpha -o jsonpath='{{.status.conditions[?(@.type==\"Ready\")].status}}' | grep -v True", timeout=180)
        alpha.start()
        ready(beta, ["alpha", "beta", "gamma", "delta"])
        # its pods too, after a power cut
        code, _ = beta.execute(f"{KUBECTL} rollout status daemonset/web --timeout=180s", timeout=200)
        if code != 0:
            print(beta.succeed(f"{KUBECTL} describe pods -l app=web --field-selector spec.nodeName=alpha"))
            print(beta.execute(f"{KUBECTL} logs --previous --tail=20 $({KUBECTL} get pods -l app=web --field-selector spec.nodeName=alpha -o name)")[1])
            print(alpha.execute("find /var/lib/rancher -path '*snapshots*' -name busybox -exec ls -l {} + | head")[1])
        fact("KA03 its pods run again", code == 0, "daemonset/web")
        control("KA03 it is back at its address and Ready", alpha.succeed("tailscale ip").split() == at["alpha"], f"{at['alpha']}")
        members = beta.succeed(f"{KUBECTL} get nodes -o name").split()
        same = alpha.succeed(f"{KUBECTL} get configmap after-the-loss -o jsonpath='{{.data.a}}'").strip()
        verdict("KA03 it founded no second cluster", len(members) == 4 and same == "b", f"{members} {same}")

    hostile_finish()
    print("TAILNET_HA_OK")
  '';
}
