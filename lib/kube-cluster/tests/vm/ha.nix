# <distro>-ha and <distro>-decider: three servers (managers) on the
# routed fabric (routed-fabric, FRR, per-pair WireGuard, Cilium native
# routing). Both suites boot the same cluster and prove its HA shape:
# every manager joins through its OWN haproxy (kubeapi FQDN -> loopback;
# k3s: LB kubeapi port 7443 -> manager kube-apiserver backends, rke2: LB
# supervisor port 8443 -> manager supervisor backends, over the fabric),
# etcd quorum with 3 members, Cilium healthy everywhere. Then:
#
#   part = "failover" (<distro>-ha): an unclean loss of one manager
#   (crash): the survivors keep serving through their own haproxy
#   (healthchecks mark the dead manager DOWN), fresh etcd writes succeed
#   with 2/3 quorum, new pods still schedule, and the manager returns.
#
#   part = "decider" (<distro>-decider): the state beacon and the init
#   decider (SPEC.md D78, specs/kube.md): the members answer
#   `data` (also with their server stopped), the decider refuses while a
#   member remembers the cluster, waits for silent members and refuses,
#   founds when every member says `empty` or the found marker exists;
#   then the init server's etcd data is really wiped: it refuses to
#   start, and after `kubectl delete node alpha` and the rejoin marker
#   it joins the live cluster with its old data.
#
# One suite was ~45 min on rke2, near the timeout; the two parts run
# side by side.
#
# alpha and beta are spines, gamma is a leaf attached to both. The
# manager that dies (beta) is a spine, so the survivors also prove that
# the fabric routes around a dead spine.
#
# Shared by the k3s and rke2 suites; every distro difference is a `k3s`
# branch below.
{
  lib,
  inputs,
  distro,
  # "failover" (<distro>-ha) or "decider" (<distro>-decider)
  part ? "failover",
}: let
  k3s = distro == "k3s";
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  # Splice a multi-line distro branch into testScript: every line after the
  # first gets `n` spaces of indentation (blank lines stay empty).
  indent = n: s: let
    lines = lib.splitString "\n" (lib.removeSuffix "\n" s);
  in
    lib.concatStringsSep "\n" (
      [(lib.head lines)]
      ++ map (l: lib.optionalString (l != "") (lib.concatStrings (lib.replicate n " ") + l)) (lib.tail lines)
    );
  # Lines only one distro has, appended after the preceding line.
  extra = n: cond: s: lib.optionalString cond (indent n ("\n" + s));
  failoverPhases = ''
    # --- HA: unclean loss of beta ---------------------------------------
    # The survivors keep serving through their OWN haproxy + apiservers,
    # the fabric routes around the dead node, and etcd holds 2/3 quorum.
    with subtest("unclean loss of beta: survivors mark it DOWN and keep serving"):
        # crash(), not shutdown(): no unit on beta gets to say goodbye.
        scan_before_stop(beta)
        beta.crash()

        # The survivors' haproxy healthchecks mark beta's backends DOWN.
        for m in [alpha, gamma]:
            m.wait_until_succeeds(
                "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep '^${distro}_api,beta-4,' | grep ',DOWN,' >/dev/null",
                timeout=300,
            )

        # The API keeps answering — through the local haproxy (the admin
        # kubeconfig's server URL is the kubeapi FQDN on the LB port).
        for m in [alpha, gamma]:
            m.wait_until_succeeds(
                "kubectl --kubeconfig /etc/rancher/${distro}/admin-kubeconfig get --raw /readyz | grep ok >/dev/null",
                timeout=300,
            )

        # Node list from the survivor: beta falls NotReady, 2/3 stay Ready.
        alpha.wait_until_succeeds(
            "test \"$(kubectl get node beta -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" != 'True'",
            timeout=300,
        )
        for name in ["alpha", "gamma"]:
            out = alpha.succeed(
                f"kubectl get node {name} -o jsonpath='{{.status.conditions[?(@.type==\"Ready\")].status}}'"
            )
            assert out.strip() == "True", f"{name} not Ready after beta loss: {out!r}"

    with subtest("2/3 quorum takes writes and pods still schedule"):
        # A fresh etcd write through the 2/3 quorum.
        alpha.succeed("kubectl create configmap ${distro}-ha-post-crash --from-literal=probe=survived")
        out = alpha.succeed("kubectl get configmap ${distro}-ha-post-crash -o jsonpath={.data.probe}")
        assert out.strip() == "survived", f"post-crash etcd read back {out!r}"

        # Pods still schedule on the survivors: the scheduler picks
        # the node, nothing names one.
        alpha.succeed(
            "kubectl run ha-post-crash --image=busybox:1.36.1 --restart=Never -- sleep infinity"
        )
        alpha.wait_until_succeeds(
            "kubectl wait --for=condition=Ready pod/ha-post-crash --timeout=120s", timeout=180
        )
        placed = alpha.succeed("kubectl get pod ha-post-crash -o jsonpath='{.spec.nodeName}'").strip()
        assert placed in ("alpha", "gamma"), f"the pod was scheduled on {placed!r}"

    with subtest("cluster DNS survives the loss (D70: the replicas never share a node)"):
        print(alpha.succeed("kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide"))
        alpha.wait_until_succeeds(
            "kubectl exec ha-post-crash -- nslookup kubernetes.default.svc.cluster.local | grep 'Address' >/dev/null",
            timeout=180,
        )

    with subtest("beta returns: three Ready nodes, the API on beta, both DNS replicas"):
        beta.start()
        alpha.wait_until_succeeds(
            "test \"$(kubectl get nodes --no-headers | grep -c ' Ready ')\" -eq 3",
            timeout=900,
        )
        beta.wait_until_succeeds(
            "kubectl --kubeconfig /etc/rancher/${distro}/admin-kubeconfig get --raw /readyz | grep ok >/dev/null",
            timeout=600,
        )
        for m in [alpha, gamma]:
            m.wait_until_succeeds(
                "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep '^${distro}_api,beta-4,' | grep ',UP,' >/dev/null",
                timeout=600,
            )
        # a write after the return, read back on the node that was dead
        alpha.succeed("kubectl create configmap ${distro}-ha-rejoined --from-literal=probe=back")
        beta.wait_until_succeeds(
            "kubectl get configmap ${distro}-ha-rejoined -o jsonpath={.data.probe} | grep -x back >/dev/null",
            timeout=300,
        )
        alpha.wait_until_succeeds(
            "kubectl -n kube-system get deployment coredns -o jsonpath='{.status.readyReplicas}' | grep -x 2 >/dev/null",
            timeout=600,
        )
        for m in machines:
            m.wait_until_succeeds("cilium status", timeout=300)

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

    # --- DP-K10: the writer is lost ---------------------------------------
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
            for m in machines
        }
        fact(
            "K88 only the init server holds the bundle and its apply unit; every server runs the guards keeper",
            holders == {"alpha": (True, True, True), "beta": (False, False, True), "gamma": (False, False, True)},
            f"(bundle, apply unit, keeper): {holders}",
        )
        alpha.wait_until_succeeds(f"systemctl show -p Result --value {apply_unit} | grep '^success$' >/dev/null", timeout=600)
        for m in machines:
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
        hostile_finish()
  '';
  deciderPhases = ''
    # --- The state beacon and the init decider (D78) -------------------
    # A drop-in points the decider at an etcd directory that does not
    # exist, so it decides as on a wiped clusterInit server while the real
    # server keeps running. A short deadline keeps the suite quick.
    import time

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
                for ips in [mesh_ips, mesh_ips6]:
                    got = answer(alpha, ips[name])
                    check(got == "data", f"{name} at {ips[name]} says data", got)
            beta.succeed("systemctl stop ${serverUnit}.service")
            got = answer(alpha, mesh_ips["beta"])
            check(got == "data", "beta with its server stopped still says data (socket activation)", got)

    with subtest("decider: a member remembers the cluster, so it refuses (a peer's server stopped)"):
        guard_dropin()
        alpha.fail(f"systemctl start {guard}")
        with soft_checks("refusal") as check:
            check(journal_has("these members remember a cluster"), "the refusal names the members")
            check(journal_has("192.168.77.2(data)"), "beta, its server stopped, is named with data")
            check(journal_has("kubectl delete node"), "the refusal names the rejoin")
        beta.succeed("systemctl start ${serverUnit}.service")

    with subtest("decider: silent members, it waits for the deadline and refuses"):
        alpha.succeed(
            "nft add table inet beaconhold && "
            "nft add chain inet beaconhold out '{ type filter hook output priority 0; }' && "
            f"nft add rule inet beaconhold out ip daddr '{{ 192.168.77.2, 192.168.77.3 }}' tcp dport {beacon} drop"
        )
        started = time.monotonic()
        alpha.fail(f"systemctl start {guard}")
        waited = time.monotonic() - started
        alpha.succeed("nft delete table inet beaconhold")
        with soft_checks("silent") as check:
            check(waited >= 28, "the decider waited for its 30 s deadline", f"{waited:.0f} s")
            check(journal_has("did not answer for 30 s: 192.168.77.2 192.168.77.3"), "the refusal names the silent members")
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
                got = answer(alpha, mesh_ips[name])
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
        alpha.succeed("systemctl is-active ${serverUnit}.service")

    with subtest("a wiped init server refuses, then rejoins once its node is deleted"):
        # the data of the first cluster, written before the wipe
        alpha.succeed("kubectl create configmap ${distro}-before-wipe --from-literal=probe=first")
        alpha.succeed("systemctl stop ${serverUnit}.service")
        alpha.succeed("rm -rf /var/lib/rancher/${distro}/server/db && sync")
        scan_before_stop(alpha)
        alpha.crash()
        alpha.start()
        alpha.wait_until_succeeds(f"journalctl -b -u {guard} --no-pager | grep -F 'these members remember a cluster' >/dev/null", timeout=600)
        with soft_checks("refused") as check:
            check(alpha.execute("systemctl is-active ${serverUnit}.service")[0] != 0, "the server did not start")
            check(alpha.execute("test -d /var/lib/rancher/${distro}/server/db/etcd")[0] != 0, "no second etcd was made")
            nodes = beta.succeed("kubectl get nodes --no-headers | wc -l").strip()
            check(nodes == "3", "the live cluster still has its three nodes", nodes)
        print("DECIDER_WIPED_INIT_REFUSES_OK")
        # the operator's rejoin: delete the node object on a live server, then
        # the marker on the wiped one
        beta.succeed("kubectl delete node alpha")
        alpha.succeed(f"touch {rejoin_mark}")
        alpha.succeed("systemctl reset-failed ${serverUnit}.service {guard}.service || true".replace("{guard}", guard))
        alpha.execute("systemctl start --no-block ${serverUnit}.service")
        # the first starts can fail until alpha's HAProxy has a backend (probe
        # P4); the unit restarts and the decider lets the joiner start again
        for attempt in range(20):
            if beta.execute("kubectl get node alpha -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -x True >/dev/null")[0] == 0:
                break
            if alpha.execute("systemctl is-active ${serverUnit}.service")[0] != 0:
                alpha.execute("systemctl reset-failed ${serverUnit}.service; systemctl start --no-block ${serverUnit}.service")
            time.sleep(30)
        beta.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha --timeout=60s", timeout=300)
        with soft_checks("rejoined") as check:
            check(alpha.execute(f"test -e {dropin}")[0] == 0, "the drop-in makes alpha a joiner, and it stays")
            check(alpha.execute(f"test -e {rejoin_mark}")[0] != 0, "the rejoin marker is gone")
            got = alpha.execute("kubectl get configmap ${distro}-before-wipe -o jsonpath={.data.probe}")[1].strip()
            check(got == "first", "alpha serves the first cluster's data", got)${extra 8 k3s ''
      members = alpha.succeed("ETCDCTL_API=3 etcdctl --endpoints=https://192.168.77.2:2379 --cacert=/var/lib/rancher/k3s/server/tls/etcd/server-ca.crt --cert=/var/lib/rancher/k3s/server/tls/etcd/client.crt --key=/var/lib/rancher/k3s/server/tls/etcd/client.key member list | wc -l").strip()
      check(members == "3", "three etcd members", members)''}${extra 8 (!k3s) ''
      members = beta.succeed("kubectl get pods -n kube-system -o name | grep -c '^pod/etcd-' || true").strip()
      check(members == "3", "three etcd members", members)''}
            check(answer(beta, mesh_ips["alpha"]) == "data", "alpha's beacon says data again")
            # the boot gave these up when the server was refused (D231)
            for unit in ["bootstrap-apply", "hubble-secrets"]:
                name = f"${distro}-${distro}-{unit}.service"
                code, _ = alpha.execute(f"timeout 240 sh -c 'until systemctl is-active {name} >/dev/null; do sleep 3; done'")
                check(code == 0, f"{name} ran after the late start", alpha.execute(f"systemctl show -P ActiveState {name}")[1].strip())
            code, _ = alpha.execute("systemctl restart ${serverUnit}.service")
            check(code == 0, "a restart with data and the drop-in works", f"rc={code}")
  '';
  suiteName =
    if part == "failover"
    then "${distro}-ha"
    else "${distro}-decider";
  # The fabric loopback that holds the node addresses.
  loopback = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" "mesh")}";
  member = n: {
    settings = {
      ipv4 = "192.168.77.${toString n}";
      ipv6 = "fd00:77::${toString n}";
      endpointSources = [
        {
          service = "clan-core/internet";
          instance = "underlay";
        }
      ];
    };
  };
in {
  name = suiteName;

  clan = {
    directory = ./.;
    test.useContainers = false;

    modules.routed-fabric = lib.modules.importApply ../../../../services/routed-fabric/default.nix {
      ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
    };
    exportInterfaces = {
      node_transport = ../../../node-transport-interface.nix;
    };

    inventory = {
      meta.domain = "test.clan";

      machines = {
        alpha = {};
        beta = {};
        gamma = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines = {
            # IP literals: a hostname endpoint is an eval error
            # (routed-fabric R4)
            alpha.settings.host = "192.168.1.1";
            beta.settings.host = "192.168.1.2";
            gamma.settings.host = "192.168.1.3";
          };
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          roles = {
            # one LAN: the fast timers (the default between sites is `wan`)
            spine.settings.site = "lab";
            # D75 (A5): the pinned loopbacks lie in their pools
            spine.settings.loopback4Pool = "192.168.77.0/24";
            spine.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.loopback4Pool = "192.168.77.0/24";
            leaf.settings.loopback6Pool = "fd00:77::/64";
            leaf.settings.site = "lab";
            spine.machines = {
              alpha = member 1;
              beta = member 2;
            };
            leaf.machines.gamma = member 3;
          };
        };

        ${distro} = {
          module.name = distro;
          module.input = "self";

          roles.server = {
            settings = {
              network.fabric = "mesh";
              # Pinned id (§6.2): keeps CIDRs/clusterDNS/HAProxy ports stable.
              cilium.id = 1;
            };
            machines = {
              alpha.settings.clusterInit = true;
              beta.settings.clusterInit = false;
              gamma.settings.clusterInit = false;
            };
          };
        };
      };
    };
  };

  nodes = let
    commonNode = name: {pkgs, ...}: let
      busyboxImage = pkgs.dockerTools.pullImage {
        imageName = "busybox";
        imageDigest = "sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662";
        hash = "sha256-OasmfjRQsuVWudSc4qWuMKK5nNz4hdIS8Si4B0okXEw=";
        finalImageTag = "1.36.1";
      };
    in {
      imports = [
        (import ../../../../tests/ifstate-vm.nix {
          ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
          addresses = [
            "192.168.1.${
              toString
              {
                alpha = 1;
                beta = 2;
                gamma = 3;
              }
                  .${
                name
              }
            }/24"
          ];
        })
      ];
      virtualisation = {
        cores = 2;
        # RKE2 needs 4 GiB (AGENTS.md)
        memorySize =
          if k3s
          then 3584
          else 4096;
        diskSize = 8192;
      };

      # k3s counts embedded-etcd members with etcdctl; rke2 counts its
      # etcd static pods.
      environment.systemPackages =
        [
          pkgs.kubectl
          pkgs.cilium-cli
        ]
        ++ lib.optional k3s pkgs.etcd
        ++ [pkgs.socat];
      environment.sessionVariables.KUBECONFIG = "/etc/rancher/${distro}/${distro}.yaml";

      services.${distro}.images = [busyboxImage];
      # RKE2: a top-level symlink plus the service's .cache.json marker makes
      # the airgap importer see the busybox image.
      systemd.tmpfiles.rules = lib.mkIf (!k3s) [
        "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf busyboxImage)} - - - - ${busyboxImage}"
      ];
    };
  in {
    alpha = commonNode "alpha";
    beta = commonNode "beta";
    gamma = commonNode "gamma";
  };

  testScript = ''

    machines = [alpha, beta, gamma]
    mesh_ips = {
        "alpha": "192.168.77.1",
        "beta": "192.168.77.2",
        "gamma": "192.168.77.3",
    }
    mesh_ips6 = {
        "alpha": "fd00:77::1",
        "beta": "fd00:77::2",
        "gamma": "fd00:77::3",
    }

    def fail_dump(m):
        for cmd in [
            "journalctl -u ${serverUnit} --no-pager -l | tail -n 80 >&2",
            "journalctl -u haproxy --no-pager -l | tail -n 40 >&2",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock >&2 || true",
            "cilium status >&2 || true",
        ]:
            m.execute(cmd)

    try:
        start_all()

        with subtest("ifstate, haproxy and the runtime up on every manager"):
            for m in machines:
                m.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
                m.wait_for_unit("haproxy.service", timeout=240)
                m.wait_for_unit("${serverUnit}.service", timeout=600)

        # --- Transport (§6.3): the routed fabric, dual-stack -------------
        # Every node holds both families on its fabric loopback; remote node InternalIPs are
        ${indent 4 (
      if k3s
      then ''
        # reachable over the fabric in both families (alpha↔beta, alpha↔gamma).''
      else ''
        # reachable over the fabric in both families (alpha→beta/gamma and
        # gamma→alpha/beta).''
    )}
        with subtest("dual-stack node addresses over the routed fabric"):
            for m in machines:
                m.succeed(f"ip -br addr show ${loopback} | grep '{mesh_ips[m.name]}/32' >/dev/null")
                m.succeed(f"ip -br addr show ${loopback} | grep '{mesh_ips6[m.name]}/128' >/dev/null")
            for target in ["beta", "gamma"]:
                alpha.wait_until_succeeds(f"ping -c2 -W2 {mesh_ips[target]}", timeout=120)
                alpha.wait_until_succeeds(f"ping -6 -c2 -W2 {mesh_ips6[target]}", timeout=120)
                gamma.wait_until_succeeds(f"ping -c2 -W2 {mesh_ips[target]}", timeout=120)
                gamma.wait_until_succeeds(f"ping -6 -c2 -W2 {mesh_ips6[target]}", timeout=120)

        # --- Non-init managers joined through THEIR OWN haproxy ----------
        # kubeapi FQDN -> loopback (/etc/hosts), join URL on the LB
        ${
      if k3s
      then "# kubeapi port 7443."
      else "# supervisor port 8443."
    } The clusterInit manager has NO server URL.
        with subtest("non-init managers joined through their own haproxy"):
            for name, m in [("alpha", alpha), ("beta", beta), ("gamma", gamma)]:
                m.succeed("grep -q '^127.0.0.1 kubeapi-${distro}.test.clan$' /etc/hosts")
                m.succeed("grep -q '^::1 kubeapi-${distro}.test.clan$' /etc/hosts")
                for port in [${
      if k3s
      then ''"6443", "7443", "8404"''
      else ''"7443", "8443", "8404"''
    }]:
                    m.succeed(f"ss -tln | grep ':{port}' >/dev/null")
            for m in [beta, gamma]:
                m.succeed(
                    "grep -q '\"server\":\"https://kubeapi-${distro}.test.clan:${
      if k3s
      then "7443"
      else "8443"
    }\"' /etc/rancher/${distro}/config.yaml"
                )
            alpha.succeed("! grep -q '\"server\"' /etc/rancher/${distro}/config.yaml")

        with subtest("every manager Ready with mesh InternalIPs and topology labels"):
            for name in ["alpha", "beta", "gamma"]:
                alpha.wait_until_succeeds(
                    f"kubectl wait --for=condition=Ready node/{name} --timeout=120s", timeout=180
                )

            # Every node registered with its fabric address as the node IP (both
            # families), and topology labels default to the instance name
            # (invariant 7).
            for name in mesh_ips:
                out = alpha.succeed(
                    f"kubectl get node {name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'"
                )
                assert mesh_ips[name] in out and mesh_ips6[name] in out, (
                    f"{name} InternalIPs {out.strip()!r} missing node addresses"
                )
                alpha.succeed(
                    f"kubectl get node {name} --show-labels | grep 'topology.kubernetes.io/region=${distro}' >/dev/null"
                )

        ${indent 4 (
      if k3s
      then ''
        # --- All API backends UP on every node -----------------------------
        # The TLS /readyz healthchecks over the fabric converge after the
        # nodes report Ready (a joining peer is L4-up before it can serve)
        # — poll until every API server line reports UP.
        with subtest("all haproxy backends UP on every node"):
            for m in machines:
                m.wait_until_succeeds(
                    "for b in $(echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep '^k3s_api,' | grep -v ',BACKEND,' | cut -d, -f18); do [ \"$b\" = UP ] || exit 1; done",
                    timeout=300,
                )

        # --- 3 embedded-etcd members -----------------------------------------
        with subtest("3 etcd members"):
            alpha.wait_until_succeeds(
                "test \"$(ETCDCTL_API=3 etcdctl --endpoints=https://192.168.77.1:2379,https://192.168.77.2:2379,https://192.168.77.3:2379 --cacert=/var/lib/rancher/k3s/server/tls/etcd/server-ca.crt --cert=/var/lib/rancher/k3s/server/tls/etcd/client.crt --key=/var/lib/rancher/k3s/server/tls/etcd/client.key member list | wc -l)\" -eq 3",
                timeout=240,
            )''
      else ''
        # --- All backends UP on every node --------------------------------
        # The TLS /readyz healthchecks over the fabric converge after the
        # nodes report Ready (a joining peer is L4-up before it can serve)
        # — poll until every server line of both backends reports UP.
        with subtest("all haproxy backends UP on every node"):
            for m in machines:
                for backend in ["rke2_api", "rke2_supervisor_lb"]:
                    m.wait_until_succeeds(
                        "for b in $(echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep '^%s,' | grep -v ',BACKEND,' | cut -d, -f18); do [ \"$b\" = UP ] || exit 1; done" % backend,
                        timeout=300,
                    )

        # --- 3 etcd members ------------------------------------------------
        with subtest("3 etcd members"):
            alpha.wait_until_succeeds(
                "test \"$(kubectl get pods -n kube-system -o name | grep -c '^pod/etcd-')\" -eq 3",
                timeout=240,
            )''
    )}

        # --- Cilium healthy on every node ----------------------------------
        with subtest("Cilium healthy on every node"):
            for m in machines:
                m.wait_until_succeeds("cilium status", timeout=180)

        # --- etcd smoke -----------------------------------------------------
        with subtest("etcd smoke write"):
            alpha.succeed("kubectl create configmap ${distro}-ha-smoke --from-literal=probe=ok")
            out = alpha.succeed("kubectl get configmap ${distro}-ha-smoke -o jsonpath={.data.probe}")
            assert out.strip() == "ok", f"etcd smoke read back {out!r}"

        ${indent 4 (
      if part == "failover"
      then failoverPhases
      else deciderPhases
    )}
        print("${lib.toUpper (lib.replaceStrings ["-"] ["_"] suiteName)}_OK")
    except Exception:
        for m in machines:
            try:
                fail_dump(m)
            except Exception:
                pass
        raise
  '';
}
