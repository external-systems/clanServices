# The FRR failure phases of k3s-v6only (D72; the former k3s-frr-failure,
# folded in by the review of 2026-12-08). FRR is on every node, and
# there is no second data plane to fall back on: these phases are the
# answer D72 gives for that cost. They run LAST in the join body
# (join.nix, `frrFailure = true`), after the netif, reboot and IPv6-only
# phases, on the join cluster (alpha a spine and the server, beta a leaf
# and the agent; Cilium native routing over routed-fabric):
#
#   - bgpd crashes (SIGKILL). watchfrr starts it again; every BGP
#     session, the leaf's routes to the spine's pods and the pod network
#     in both families come back without anyone acting.
#   - the Cilium agent restarts on the spine: the leaf keeps the spine's
#     pod routes (FRR is the graceful-restart helper).
#   - a deploy carries a broken FRR config (a specialisation whose
#     frr.conf has a line FRR rejects). The reload refuses it; FRR keeps
#     the running config, bgpd and every session; pods still reach each
#     other. Switching back reloads cleanly. The switch itself exits 0:
#     the refusal shows only in the journal (an upstream fact, D72).
#     A real deploy never gets that far: the build-time check
#     (lib/frr-check.nix, `checks.frr-conf`) fails the build first, so
#     the specialisation turns it off to reach the runtime path.
#   - a deploy carries a valid FRR change: FRR reloads it, bgpd and
#     every session stay (a deploy never restarts FRR).
#   - FRR restarts as a whole (`systemctl restart frr`): bfdd goes with
#     bgpd, so the leaf may treat the spine as dead and drop its routes
#     at once (a race; graceful restart is promised for a bgpd restart
#     only: routed-fabric R2, accepted, BFD must still find a dead node
#     fast). Everything comes back by itself.
#   - the spine dies (the last phase: alpha stays down). The suite end
#     reads alpha's journal right before the crash (scan_before_stop).
{
  lib,
  kubeconfig,
}: let
  # Not an FRR command: `vtysh -C` and frr-reload refuse the file.
  badLine = "this-is-not-an-frr-command";
  # A valid line a deploy adds: an unused prefix-list.
  goodLine = "ip prefix-list rf_deploy_probe seq 5 permit 192.0.2.0/24";
in {
  # Python, at the indentation of the body's `try:` block (4 spaces).
  phases = ''
    import ipaddress

    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    nodes = [alpha, beta]
    # every BGP session of the node, with Cilium's to the local FRR
    # (one entry per peer: a peer active in both families is listed once)
    PEERS = "vtysh -c 'show bgp summary json' | jq -c '[.[] | (.peers // {}) | to_entries[] | [.key, .value.state]] | unique'"
    # sessions the peers of a node have lost since bgpd started (FRR counts
    # every Established -> down transition per neighbor)
    DROPPED = "vtysh -c 'show bgp neighbors json' | jq '[.[] | objects | .connectionsDropped // 0] | add // 0'"
    BGPD_PID = "pgrep -x bgpd"

    def peers(node):
        return json.loads(node.succeed(PEERS))

    def all_established(node, expected):
        """Every session of `expected` (peer names) is Established again."""
        node.wait_until_succeeds(
            PEERS + " | jq -e --argjson want '" + json.dumps(sorted(expected)) + "' '[.[] | select(.[1] == \"Established\") | .[0]] | unique == $want' >/dev/null",
            timeout=300,
        )

    def probe_ips(name):
        ips = alpha.succeed(f"{KUBECTL} get pod probe-{name} -o jsonpath='{{.status.podIPs[*].ip}}'").split()
        v4 = [ip for ip in ips if ":" not in ip]
        v6 = [ip for ip in ips if ":" in ip]
        assert len(v4) == 1 and len(v6) == 1, f"probe-{name} is not dual-stack: {ips}"
        return v4[0], v6[0]

    def probes_reach_each_other(timeout):
        for source, target in [("alpha", "beta"), ("beta", "alpha")]:
            ipv4, ipv6 = probe_ips(target)
            alpha.wait_until_succeeds(f"{KUBECTL} exec probe-{source} -- ping -c 2 -W 2 {ipv4}", timeout=timeout)
            alpha.wait_until_succeeds(f"{KUBECTL} exec probe-{source} -- ping -6 -c 2 -W 2 {ipv6}", timeout=timeout)

    def leaf_has_spine_pod_routes(timeout):
        """beta's kernel has a BGP route to alpha's pod block (Cilium
        advertises a /24 and a /64 per node), both families."""
        ipv4, ipv6 = probe_ips("alpha")
        net4 = ipaddress.ip_network(f"{ipv4}/24", strict=False)
        net6 = ipaddress.ip_network(f"{ipv6}/64", strict=False)
        beta.wait_until_succeeds(f"ip -4 route show proto bgp {net4} | grep . >/dev/null", timeout=timeout)
        beta.wait_until_succeeds(f"ip -6 route show proto bgp {net6} | grep . >/dev/null", timeout=timeout)

    with state_dump_on_failure(nodes, extra=["vtysh -c 'show bgp summary'", "ip route show proto bgp", "ip -6 route show proto bgp", "journalctl -u frr --no-pager -l | tail -n 60"]):
        with subtest("versions"):
            for node in nodes:
                print_versions(node, ["kernel", "frr", "k3s"])

        with subtest("probe pods on both nodes reach each other over the fabric"):
            for node in nodes:
                alpha.succeed(
                    f"{KUBECTL} run probe-{node.name} --image=busybox:1.36.1 --restart=Always "
                    f"--overrides='{{\"spec\":{{\"nodeName\":\"{node.name}\"}}}}' -- sleep infinity"
                )
            alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready pod/probe-alpha pod/probe-beta --timeout=120s", timeout=300)
            probes_reach_each_other(120)
            leaf_has_spine_pod_routes(120)
            # Cilium's local session (::1) must be up before the snapshot:
            # a session missing here is never checked again.
            for node in nodes:
                node.wait_until_succeeds(
                    PEERS + " | jq -e 'any(.[]; .[0] == \"::1\" and .[1] == \"Established\")' >/dev/null",
                    timeout=300,
                )
            sessions = {node.name: sorted({peer for peer, _ in peers(node)}) for node in nodes}
            for node in nodes:
                assert "::1" in sessions[node.name], f"{node.name}: no Cilium session: {sessions[node.name]}"
                assert len(sessions[node.name]) >= 2, f"{node.name}: no fabric session beside Cilium's: {sessions[node.name]}"
                all_established(node, sessions[node.name])
            print(f"FINDING BGP sessions: {sessions}")

        with subtest("bgpd crashes on the spine: watchfrr restarts it, sessions, routes and pods come back"):
            old_pid = alpha.succeed(BGPD_PID).strip()
            dropped = int(beta.succeed(DROPPED).strip())
            ipv4, _ = probe_ips("alpha")
            spine_pods = ipaddress.ip_network(f"{ipv4}/24", strict=False)
            route_stays = f"ip -4 route show proto bgp {spine_pods} | grep . >/dev/null"
            alpha.succeed("pkill -KILL -x bgpd")
            # the crash is an outage: the leaf loses its session to the
            # spine (else "everything comes back" would prove nothing)
            beta.wait_until_succeeds(f"test \"$({DROPPED})\" -gt {dropped}", timeout=120)
            # graceful restart (specs/gateway.md §16.3): the session is
            # gone, the spine still forwards, and the leaf keeps the
            # spine's routes as stale instead of withdrawing them
            beta.succeed(route_stays)
            stale = beta.succeed("vtysh -c 'show bgp ipv4 unicast' | grep -c '^S' || true").strip()
            print(f"FINDING the leaf holds {stale} stale IPv4 paths while the spine's bgpd is away")
            holds_for(beta, route_stays, 5, interval=0.5)
            alpha.wait_until_succeeds(f"test -n \"$({BGPD_PID})\" && test \"$({BGPD_PID})\" != {old_pid}", timeout=120)
            alpha.succeed("systemctl is-active frr.service")
            for node in nodes:
                all_established(node, sessions[node.name])
            leaf_has_spine_pod_routes(300)
            probes_reach_each_other(300)
            observe("alpha: frr after the crash", alpha, "journalctl -u frr --no-pager -l | grep -i -E 'bgpd|restart' | tail -n 20")
            print("FRR_BGPD_CRASH_OK")

        with subtest("the Cilium agent restarts on the spine: the leaf keeps the spine's pod routes for the 30 s watched, and the pods reach each other after"):
            ipv4, _ = probe_ips("alpha")
            spine_pods = ipaddress.ip_network(f"{ipv4}/24", strict=False)
            route_stays = f"ip -4 route show proto bgp {spine_pods} | grep . >/dev/null"
            beta.succeed(route_stays)
            agent = alpha.succeed(f"{KUBECTL} -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=alpha -o name").strip()
            alpha.succeed(f"{KUBECTL} -n kube-system delete {agent} --wait=false")
            # the agent's own session (::1) drops; FRR is the helper
            alpha.wait_until_succeeds(PEERS + " | jq -e 'any(.[]; .[0] == \"::1\" and .[1] != \"Established\")' >/dev/null", timeout=60)
            holds_for(beta, route_stays, 30, interval=1)
            alpha.wait_until_succeeds(f"{KUBECTL} -n kube-system wait --for=condition=Ready pod -l k8s-app=cilium --timeout=120s", timeout=300)
            for node in nodes:
                all_established(node, sessions[node.name])
            beta.succeed(route_stays)
            probes_reach_each_other(120)
            print("FRR_CILIUM_RESTART_OK")

        with subtest("a broken FRR config is refused at reload (the switch still exits 0); the running FRR, its sessions and the pods stay"):
            pid = alpha.succeed(BGPD_PID).strip()
            running = alpha.succeed("vtysh -c 'show running-config'")
            assert "${badLine}" not in running
            bad = "/run/current-system/specialisation/bad-frr"
            alpha.succeed(f"grep -F '${badLine}' {bad}/etc/frr/frr.conf >/dev/null")
            since = alpha.succeed("date +%s").strip()
            # Upstream fact: frrinit.sh reload exits 0 when vtysh refuses
            # the file, so systemd logs "Reloaded" and the switch succeeds.
            # The refusal shows only in the journal. If the switch starts
            # failing, upstream changed: update SPEC.md D72 and this phase.
            code, out = alpha.execute(f"{bad}/bin/switch-to-configuration test 2>&1")
            print(f"FINDING switch to the broken FRR config: rc={code}\n{out}")
            assert code == 0, f"the switch to a broken FRR config failed (rc={code}): upstream changed"
            alpha.succeed(
                f"journalctl -u frr --no-pager --since @{since} | grep -F 'vtysh failed to process new configuration' >/dev/null"
            )
            alpha.succeed(f"journalctl -u frr --no-pager --since @{since} | grep -F '${badLine}' >/dev/null")
            alpha.succeed("grep -F '${badLine}' /etc/frr/frr.conf >/dev/null")
            alpha.succeed("systemctl is-active frr.service")
            assert alpha.succeed(BGPD_PID).strip() == pid, "bgpd restarted on a refused reload"
            assert "${badLine}" not in alpha.succeed("vtysh -c 'show running-config'"), "the broken line reached the running config"
            for node in nodes:
                all_established(node, sessions[node.name])
            probes_reach_each_other(60)

            # back to the booted config: the reload has nothing to change
            alpha.succeed("/run/booted-system/bin/switch-to-configuration test")
            alpha.fail("grep -F '${badLine}' /etc/frr/frr.conf")
            diff = alpha.succeed("/etc/frr-reload.py --bindir /run/current-system/sw/bin --test /etc/frr/frr.conf 2>&1")
            assert "Lines To Delete" not in diff and "Lines To Add" not in diff, diff
            assert alpha.succeed(BGPD_PID).strip() == pid, "bgpd restarted on the switch back"
            for node in nodes:
                all_established(node, sessions[node.name])
            probes_reach_each_other(60)
            print("FRR_BAD_RELOAD_OK")

        with subtest("a deploy with a valid FRR change reloads FRR: bgpd, the sessions and the pods stay"):
            pid = alpha.succeed(BGPD_PID).strip()
            dropped = int(beta.succeed(DROPPED).strip())
            good = "/run/current-system/specialisation/good-frr"
            alpha.succeed(f"{good}/bin/switch-to-configuration test")
            alpha.wait_until_succeeds("vtysh -c 'show running-config' | grep -F '${goodLine}' >/dev/null", timeout=60)
            assert alpha.succeed(BGPD_PID).strip() == pid, "bgpd restarted on a deploy"
            alpha.succeed("/run/booted-system/bin/switch-to-configuration test")
            alpha.wait_until_succeeds("! vtysh -c 'show running-config' | grep -F 'rf_deploy_probe' >/dev/null", timeout=60)
            assert alpha.succeed(BGPD_PID).strip() == pid, "bgpd restarted on the switch back"
            assert int(beta.succeed(DROPPED).strip()) == dropped, "the leaf lost a session to a deploy"
            for node in nodes:
                all_established(node, sessions[node.name])
            probes_reach_each_other(60)
            print("FRR_DEPLOY_RELOADS_OK")

        with subtest("FRR restarts as a whole on the spine: the session drops (the routes may go at once), and everything comes back"):
            ipv4, _ = probe_ips("alpha")
            spine_pods = ipaddress.ip_network(f"{ipv4}/24", strict=False)
            present = f"ip -4 route show proto bgp {spine_pods} | grep . >/dev/null"
            beta.succeed(present)
            dropped = int(beta.succeed(DROPPED).strip())
            old_pid = alpha.succeed(BGPD_PID).strip()
            alpha.succeed("systemctl restart frr")
            took = seconds_until(beta, f"! {present}", limit=60)
            print(f"FINDING a full FRR restart on the spine: the leaf dropped its pod route after {took} s")
            # R2, accepted: graceful restart is not promised for a full
            # restart. Which one happens is a race between bgpd's
            # NOTIFICATION and bfdd going down: two runs, one dropped the
            # route at once (0.0 s), one kept it stale past 60 s. Only the
            # recovery is asserted.
            alpha.wait_until_succeeds(f"test -n \"$({BGPD_PID})\" && test \"$({BGPD_PID})\" != {old_pid}", timeout=120)
            for node in nodes:
                all_established(node, sessions[node.name])
            assert int(beta.succeed(DROPPED).strip()) > dropped, "the leaf kept its session through a full FRR restart"
            leaf_has_spine_pod_routes(300)
            probes_reach_each_other(300)
            print("FRR_FULL_RESTART_OK")

        with subtest("the spine itself dies: BFD ends the session and the leaf drops the spine's routes within 15 s; graceful restart does not hold a dead node's routes"):
            ipv4, _ = probe_ips("alpha")
            spine_pods = ipaddress.ip_network(f"{ipv4}/24", strict=False)
            beta.succeed(f"ip -4 route show proto bgp {spine_pods} | grep . >/dev/null")
            scan_before_stop(alpha)
            alpha.crash()
            took = seconds_until(beta, f"! ip -4 route show proto bgp {spine_pods} | grep . >/dev/null", limit=90)
            print(f"FINDING the leaf dropped the dead spine's pod route after {took} s")
            assert took is not None and took < 15, took
            print("FRR_DEAD_NODE_OK")
    print("K3S_FRR_FAILURE_OK")
  '';

  # what alpha (the spine) needs beside the join body's node
  alpha = {pkgs, ...}: {
    environment = {
      systemPackages = [pkgs.jq];
      etc."frr-reload.py".source = "${pkgs.frr}/libexec/frr/frr-reload.py";
    };
    # The build-time check (lib/frr-check.nix) would refuse this
    # specialisation; the phase deploys a broken config on purpose.
    specialisation = {
      bad-frr.configuration = {
        clanServices.frr.checkConfig = false;
        services.frr.config = lib.mkAfter ''
          ${badLine}
        '';
      };
      good-frr.configuration.services.frr.config = lib.mkAfter ''
        ${goodLine}
      '';
    };
  };
  beta = {pkgs, ...}: {
    environment.systemPackages = [pkgs.jq];
  };
}
