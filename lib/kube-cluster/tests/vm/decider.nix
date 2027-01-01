# <distro>-decider: the state beacon and the init decider (D78,
# specs/kube.md) of three servers on the tailnet. The members answer `data`
# (also with their server stopped), the decider refuses while a member
# remembers the cluster, waits for silent members and refuses, founds when
# every member says `empty` or the found marker exists. One writer at a
# time applies the bundle (DP-K30), and with the writer down another
# server puts a deleted guard back (DP-K10). Then the init
# server's etcd data is really wiped: it refuses to start, and after
# `kubectl delete node alpha` and the rejoin marker it joins the live cluster
# with its old data. The loss of a server is in <distro>-tailnet-ha.
{
  lib,
  distro,
}: let
  base = import ./tailnet-base.nix {
    inherit lib distro;
    servers = ["alpha" "beta" "gamma"];
    workers = [];
  };
in {
  name = "${distro}-decider";
  inherit (base) clan;
  nodes =
    base.nodes
    // lib.genAttrs ["alpha" "beta" "gamma"] (name: {
      imports = [base.nodes.${name}];
      environment.sessionVariables.KUBECONFIG = "/etc/rancher/${distro}/${distro}.yaml";
    });

  testScript = ''
    ${base.script}
    import time

    with subtest("three servers"):
        at = {"alpha": join(alpha, key_of("alpha"))}
        ready(alpha, ["alpha"])
        for name, machine in [("beta", beta), ("gamma", gamma)]:
            at[name] = join(machine, key_of(name))
        ready(alpha, ["alpha", "beta", "gamma"], timeout=900)

    # --- The state beacon and the init decider (D78) -------------------
    # A drop-in points the decider at an etcd directory that does not
    # exist, so it decides as on a wiped clusterInit server while the real
    # server keeps running. A short deadline keeps the suite quick.
    guard = "${distro}-${distro}-init-guard"
    state = "${distro}-${distro}-state"
    found = "/var/lib/rancher/${distro}/server/allow-new-cluster-${distro}"
    rejoin_mark = "/var/lib/rancher/${distro}/server/rejoin-${distro}"
    dropin = "/etc/rancher/${distro}/config.yaml.d/90-rejoin-${distro}.yaml"
    beacon = 9442 + 1


    def answer(m, target):
        return m.succeed(f"timeout 6 bash -c 'exec 3<>/dev/tcp/{target}/{beacon} && read -r -t 4 a <&3 && echo $a' || true").strip()


    def guard_dropin():
        alpha.succeed(
            f"mkdir -p /run/systemd/system/{guard}.service.d && "
            f"printf '[Service]\\nEnvironment=INIT_GUARD_ETCD_DIR=/var/lib/no-etcd INIT_GUARD_WAIT=30\\n' "
            f"> /run/systemd/system/{guard}.service.d/test.conf && systemctl daemon-reload"
        )


    def journal_has(text):
        return alpha.execute(f"journalctl -u {guard} --no-pager | grep -F '{text}' >/dev/null")[0] == 0


    with subtest("decider: every member's beacon answers data, a stopped server too"):
        with soft_checks("beacon") as check:
            for name in ["beta", "gamma"]:
                for address in at[name]:
                    got = answer(alpha, address)
                    check(got == "data", f"{name} at {address} says data", got)
            beta.succeed("systemctl stop ${base.serverUnit}")
            got = answer(alpha, at["beta"][0])
            check(got == "data", "beta with its server stopped still says data (socket activation)", got)

    with subtest("decider: a member remembers the cluster, so it refuses (a peer's server stopped)"):
        guard_dropin()
        alpha.fail(f"systemctl start {guard}")
        with soft_checks("refusal") as check:
            check(journal_has("these members remember a cluster"), "the refusal names the members")
            check(journal_has(f"{at['beta'][0]}(data)"), "beta, its server stopped, is named with data")
            check(journal_has("kubectl delete node"), "the refusal names the rejoin")
        beta.succeed("systemctl start ${base.serverUnit}")

    with subtest("decider: silent members, it waits for the deadline and refuses"):
        alpha.succeed(
            "nft add table inet beaconhold && "
            "nft add chain inet beaconhold out '{ type filter hook output priority 0; }' && "
            f"nft add rule inet beaconhold out ip daddr '{{ {at['beta'][0]}, {at['gamma'][0]} }}' tcp dport {beacon} drop"
        )
        started = time.monotonic()
        alpha.fail(f"systemctl start {guard}")
        waited = time.monotonic() - started
        alpha.succeed("nft delete table inet beaconhold")
        with soft_checks("silent") as check:
            check(waited >= 28, "the decider waited for its 30 s deadline", f"{waited:.0f} s")
            said = alpha.succeed(f"journalctl -u {guard} --no-pager | grep -F 'did not answer for 30 s: ' | tail -n 1")
            check(all(at[name][0] in said for name in ["beta", "gamma"]), "the refusal names the silent members", said.strip())
            check(journal_has(found), "the refusal names the found marker")

    with subtest("decider: every member says empty, it founds"):
        for m in [beta, gamma]:
            m.succeed(
                f"mkdir -p /run/systemd/system/{state}@.service.d && "
                f"printf '[Service]\\nEnvironment=STATE_DATA_DIR=/var/lib/nothing\\n' > /run/systemd/system/{state}@.service.d/test.conf && "
                "systemctl daemon-reload"
            )
        with soft_checks("empty") as check:
            for name in ["beta", "gamma"]:
                got = answer(alpha, at[name][0])
                check(got == "empty", f"{name} says empty", got)
            check(alpha.execute(f"systemctl start {guard}")[0] == 0, "the decider lets the server found a cluster")
        for m in [beta, gamma]:
            m.succeed(f"rm -r /run/systemd/system/{state}@.service.d && systemctl daemon-reload")

    with subtest("decider: the found marker allows one start"):
        alpha.succeed(f"touch {found}")
        with soft_checks("found marker") as check:
            check(alpha.execute(f"systemctl start {guard}")[0] == 0, "the marker lets it start")
            check(alpha.execute(f"test -e {found}")[0] != 0, "the marker is gone")
            check(alpha.execute(f"systemctl start {guard}")[0] != 0, "the next start is judged again")

    with subtest("decider: back to normal, the server with data starts"):
        alpha.succeed(f"rm -r /run/systemd/system/{guard}.service.d && systemctl daemon-reload")
        alpha.succeed(f"systemctl start {guard}")
        # the decider's runs never touched the running server
        alpha.succeed("systemctl is-active ${base.serverUnit}")

    # --- DP-K30: the writer Lease (R23) ---------------------------------
    # The Lease is held for another server (a server made writer while
    # alpha still holds it): alpha's repair applies nothing. Once the
    # Lease has expired, alpha takes it and applies.
    with subtest("the writer Lease: one writer at a time (DP-K30)"):
        repair = "${distro}-${distro}-bootstrap-repair"
        lease = "clan-writer-${distro}"
        K = "kubectl -n kube-system"
        alpha.succeed(f"systemctl stop {repair}.timer")
        alpha.wait_until_succeeds(f"{K} get lease {lease} -o jsonpath='{{.spec.holderIdentity}}' | grep '^alpha$'", timeout=120)
        alpha.succeed(f"{K} patch cm cilium-config --type merge -p '{{\"data\":{{\"enable-policy\":\"never\"}}}}'")
        now = alpha.succeed("date -u +%Y-%m-%dT%H:%M:%S.000000Z").strip()
        alpha.succeed(f"{K} patch lease {lease} --type merge -p '{{\"spec\":{{\"holderIdentity\":\"beta\",\"renewTime\":\"{now}\"}}}}'")
        since = alpha.succeed("date +%s").strip()
        code, _ = alpha.execute(f"systemctl start {repair}.service")
        journal = alpha.succeed(f"journalctl -u {repair}.service --since @{since} --no-pager -o cat")
        kept = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
        verdict("K111 with the Lease held by another server the writer applies nothing and says WRITER CONFLICT", code != 0 and "WRITER CONFLICT" in journal and kept == "never", f"rc={code}; enable-policy {kept}; {journal[-300:]}")
        alpha.succeed(f"{K} patch lease {lease} --type merge -p '{{\"spec\":{{\"renewTime\":\"2020-01-01T00:00:00.000000Z\"}}}}'")
        alpha.succeed(f"systemctl start {repair}.service")
        holder = alpha.succeed(f"{K} get lease {lease} -o jsonpath='{{.spec.holderIdentity}}'").strip()
        fixed = alpha.succeed(f"{K} get cm cilium-config -o jsonpath='{{.data.enable-policy}}'").strip()
        control("K111 once the Lease has expired the writer takes it and applies", holder == "alpha" and fixed != "never", f"holder {holder}; enable-policy {fixed}")
        alpha.succeed(f"systemctl start {repair}.timer")

    # --- DP-K10: the writer is lost -----------------------------------
    # One writer: only the clusterInit server holds the bundle and its
    # apply unit. Every server runs the guards keeper, which restores an
    # absent guard from the copy the writer stored in the cluster. With
    # the writer gone, a guard deleted by a cluster admin comes back from
    # another server.
    with subtest("the writer is lost: another server's keeper restores deleted guards from the stored copy (DP-K10)"):
        keeper = "${distro}-${distro}-guards"
        apply_unit = "${distro}-${distro}-bootstrap-apply"
        bundle_file = "/etc/clan-bootstrap/${distro}/bundle.yaml"
        holders = {
            m.name: (
                m.execute(f"test -e {bundle_file}")[0] == 0,
                m.execute(f"systemctl cat {apply_unit}.service >/dev/null 2>&1")[0] == 0,
                m.execute(f"systemctl cat {keeper}.service >/dev/null 2>&1")[0] == 0,
            )
            for m in [alpha, beta, gamma]
        }
        fact(
            "K88 only the init server holds the bundle and its apply unit; every server runs the guards keeper",
            holders == {"alpha": (True, True, True), "beta": (False, False, True), "gamma": (False, False, True)},
            f"(bundle, apply unit, keeper): {holders}",
        )
        alpha.wait_until_succeeds(f"systemctl show -p Result --value {apply_unit} | grep '^success$' >/dev/null", timeout=600)
        for m in [alpha, beta, gamma]:
            ok = False
            try:
                m.wait_until_succeeds(f"systemctl start {keeper}.service", timeout=120)
                ok = True
            except Exception:
                pass
            fact(f"K89 the guards keeper of {m.name} passes", ok, m.execute(f"journalctl -u {keeper} --no-pager -o cat | tail -n 10")[1][-500:])

        # the writer crashes and stays down
        scan_before_stop(alpha)
        alpha.crash()
        beta.wait_until_succeeds(
            "test \"$(kubectl get node alpha -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" != 'True'",
            timeout=300,
        )
        guards = [("ciliumclusterwidenetworkpolicy", "clan-outside-to-pods"), ("validatingadmissionpolicybinding", "clan-service-sources")]
        for kind, name in guards:
            beta.succeed(f"kubectl delete {kind} {name}")
        absent = [name for kind, name in guards if beta.execute(f"kubectl get {kind} {name}")[0] != 0]
        control("K87 the delete acts: both guards are gone from the cluster", len(absent) == 2, f"absent: {absent}")
        code = beta.execute(f"systemctl start {keeper}.service")[0]
        present = [name for kind, name in guards if beta.execute(f"kubectl get {kind} {name}")[0] == 0]
        said = beta.succeed(f"journalctl -u {keeper} --no-pager -o cat | grep 'GUARD RESTORED from the guard copy' || true")
        verdict(
            "K87 with the writer down a deleted guard does not stay deleted: beta's keeper restores both from the stored copy",
            len(present) == 2 and all(name in said for _, name in guards),
            f"rc={code}, present: {present}, journal: {said.strip()[-300:]}",
        )
        for m in [beta, gamma]:
            ok = False
            try:
                m.wait_until_succeeds(f"systemctl start {keeper}.service", timeout=120)
                ok = True
            except Exception:
                pass
            fact(f"K89 with the writer down the guards keeper of {m.name} passes", ok, m.execute(f"journalctl -u {keeper} --no-pager -o cat | tail -n 10")[1][-500:])
        alpha.start()
        beta.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha --timeout=20s", timeout=600)
        alpha.wait_until_succeeds("kubectl get --raw /readyz", timeout=300)
    print("${lib.toUpper distro}_WRITER_OK")

    with subtest("a wiped init server refuses, then rejoins once its node is deleted"):
        # the data of the first cluster, written before the wipe
        alpha.succeed("kubectl create configmap ${distro}-before-wipe --from-literal=probe=first")
        alpha.succeed("systemctl stop ${base.serverUnit}")
        alpha.succeed("rm -rf /var/lib/rancher/${distro}/server/db && sync")
        scan_before_stop(alpha)
        alpha.crash()
        alpha.start()
        alpha.wait_until_succeeds(f"journalctl -b -u {guard} --no-pager | grep -F 'these members remember a cluster' >/dev/null", timeout=600)
        with soft_checks("refused") as check:
            check(alpha.execute("systemctl is-active ${base.serverUnit}")[0] != 0, "the server did not start")
            check(alpha.execute("test -d /var/lib/rancher/${distro}/server/db/etcd")[0] != 0, "no second etcd was made")
            nodes = beta.succeed("kubectl get nodes --no-headers | wc -l").strip()
            check(nodes == "3", "the live cluster still has its three nodes", nodes)
        print("DECIDER_WIPED_INIT_REFUSES_OK")
        # the operator's rejoin: delete the node object on a live server, then
        # the marker on the wiped one
        beta.succeed("kubectl delete node alpha")
        alpha.succeed(f"touch {rejoin_mark}")
        alpha.succeed("systemctl reset-failed ${base.serverUnit} {guard}.service || true".replace("{guard}", guard))
        alpha.execute("systemctl start --no-block ${base.serverUnit}")
        # the first starts can fail until alpha's HAProxy has a backend (probe
        # P4); the unit restarts and the decider lets the joiner start again
        for attempt in range(20):
            if beta.execute("kubectl get node alpha -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -x True >/dev/null")[0] == 0:
                break
            if alpha.execute("systemctl is-active ${base.serverUnit}")[0] != 0:
                alpha.execute("systemctl reset-failed ${base.serverUnit}; systemctl start --no-block ${base.serverUnit}")
            time.sleep(30)
        beta.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha --timeout=60s", timeout=300)
        with soft_checks("rejoined") as check:
            check(alpha.execute(f"test -e {dropin}")[0] == 0, "the drop-in makes alpha a joiner, and it stays")
            check(alpha.execute(f"test -e {rejoin_mark}")[0] != 0, "the rejoin marker is gone")
            got = alpha.execute("kubectl get configmap ${distro}-before-wipe -o jsonpath={.data.probe}")[1].strip()
            check(got == "first", "alpha serves the first cluster's data", got)
            servers = beta.succeed("kubectl get nodes -l node-role.kubernetes.io/etcd=true -o name").split()
            check(len(servers) == 3, "three servers hold etcd", f"{servers}")
            check(answer(beta, at["alpha"][0]) == "data", "alpha's beacon says data again")
            # the boot gave these up when the server was refused (D231)
            for unit in ["bootstrap-apply", "hubble-secrets"]:
                name = f"${distro}-${distro}-{unit}.service"
                code, _ = alpha.execute(f"timeout 240 sh -c 'until systemctl is-active {name} >/dev/null; do sleep 3; done'")
                check(code == 0, f"{name} ran after the late start", alpha.execute(f"systemctl show -P ActiveState {name}")[1].strip())
            code, _ = alpha.execute("systemctl restart ${base.serverUnit}")
            check(code == 0, "a restart with data and the drop-in works", f"rc={code}")
    hostile_finish()
    print("${lib.toUpper distro}_DECIDER_OK")
  '';
}
