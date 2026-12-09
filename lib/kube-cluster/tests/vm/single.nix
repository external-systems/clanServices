# <distro>-single: one clusterInit server on the routed fabric, a lone
# spine (routed-fabric, FRR, Cilium native routing), and `outside`, a host
# on the same LAN that is no cluster member: it reaches no cluster port
# (SPEC.md §6.12).
# Shared by the k3s and rke2 suites; every distro difference is a `k3s`
# branch below.
{
  lib,
  inputs,
  distro,
}: let
  k3s = distro == "k3s";
  serverUnit =
    if k3s
    then "k3s"
    else "rke2-server";
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  # The fabric loopback that holds the node addresses.
  loopback = "rflo${builtins.substring 0 10 (builtins.hashString "sha256" "mesh")}";
  lbPorts =
    if k3s
    then ''"6443", "7443", "8404"''
    else ''"7443", "8443", "8404"'';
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
  # The pod-side cluster.local lookup both distros run (at different points).
  corednsDefaultLookup = ''
    out = alpha.succeed("""
        kubectl run -n ${distro}-test --rm --attach --restart=Never --image=busybox:1.36.1 coredns-default \
            -- nslookup kubernetes.default.svc.cluster.local
    """)
    assert "10.2.0.1" in out, f"kubernetes.default lookup failed: {out!r}"'';
  applyUnit = "${distro}-${distro}-bootstrap-apply";
  bundleEtc = "clan-bootstrap/${distro}/bundle.yaml";
in {
  name = "${distro}-single";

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
        # no cluster member: the negative firewall probe
        outside = {};
      };

      instances = {
        underlay = {
          module.name = "internet";
          roles.default.machines.alpha.settings.host = "alpha";
        };

        mesh = {
          module.name = "routed-fabric";
          module.input = "self";
          # one LAN: the fast timers (the default between sites is `wan`)
          roles.spine.settings.site = "lab";
          # D75 (A5): the pinned loopbacks lie in their pools
          roles.spine.settings.loopback4Pool = "192.168.77.0/24";
          roles.spine.settings.loopback6Pool = "fd00:77::/64";
          roles.leaf.settings.loopback4Pool = "192.168.77.0/24";
          roles.leaf.settings.loopback6Pool = "fd00:77::/64";
          roles.leaf.settings.site = "lab";
          roles.spine.machines.alpha.settings = {
            ipv4 = "192.168.77.1";
            ipv6 = "fd00:77::1";
            endpointSources = [
              {
                service = "clan-core/internet";
                instance = "underlay";
              }
            ];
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

              coredns.rewrites = [
                "name foo.test.clan kubernetes.default.svc.cluster.local"
              ];
            };
            machines.alpha.settings = {
              clusterInit = true;
            };
          };
        };
      };
    };
  };

  # A host on alpha's LAN that is not a cluster member (the test driver's
  # own address on eth1), with a route to alpha's node address.
  nodes.outside = {pkgs, ...}: {
    networking.interfaces.eth1.ipv4.routes = [
      {
        address = "192.168.77.1";
        prefixLength = 32;
        via = "192.168.1.1";
      }
    ];
    environment.systemPackages = [pkgs.netcat];
  };

  nodes.alpha = {
    config,
    pkgs,
    ...
  }: let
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
        addresses = ["192.168.1.1/24"];
      })
    ];
    virtualisation = {
      cores = 2;
      memorySize = 4096;
      diskSize = 8192;
    };

    environment.systemPackages = [
      pkgs.kubectl
      pkgs.cilium-cli
      pkgs.socat
      pkgs.openssl
    ];

    # D40 (K4/K5): a generation whose deployed bundle has one more
    # labelled pool. Switching to it re-applies the bundle; switching
    # back prunes the pool. Only the deployed file differs, as after a
    # deploy that adds a pool to the inventory.
    specialisation.morepool.configuration.environment.etc.${bundleEtc}.source = lib.mkForce (
      pkgs.concatText "bundle-morepool.yaml" [
        config.environment.etc.${bundleEtc}.source
        (pkgs.writeText "k4-extra-pool.yaml" ''

          ---
          apiVersion: cilium.io/v2
          kind: CiliumLoadBalancerIPPool
          metadata:
            name: k4-extra
            labels:
              clan.lol/cluster: ${distro}
          spec:
            blocks:
              - cidr: 198.51.100.0/28
        '')
      ]
    );
    environment.sessionVariables.KUBECONFIG = kubeconfig;

    services.${distro}.images = [busyboxImage];
    # RKE2: a top-level symlink plus the service's .cache.json marker makes
    # the airgap importer see the busybox image.
    systemd.tmpfiles.rules = lib.mkIf (!k3s) [
      "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf busyboxImage)} - - - - ${busyboxImage}"
    ];
  };

  testScript = ''
    import json


    def fail_dump(m):
        for cmd in [
            "journalctl -u ${serverUnit} --no-pager -l | tail -n 80",${extra 8 k3s ''
        "journalctl -u k3s-k3s-bootstrap-apply --no-pager -l | tail -n 60 >&2 || true",''}
            "journalctl -u haproxy --no-pager -l | tail -n 40 >&2",
            "kubectl get nodes,pods -A -o wide >&2 || true",
            "kubectl get service,endpoints,endpointslices -A -o wide >&2 || true",
            "kubectl get endpoints kubernetes -o yaml >&2 || true",
            "kubectl get configmap -n kube-system cilium-config -o yaml >&2 || true",
            "kubectl -n kube-system exec ds/cilium -- cilium-dbg service list >&2 || true",
            "kubectl -n kube-system exec ds/cilium -- cilium-dbg endpoint list >&2 || true",
            "nft list chain inet nixos-fw input >&2 || true",
            "nft list chain inet nixos-fw forward >&2 || true",
            "ip route >&2; ip -6 route >&2",
            "kubectl describe pod -n kube-system -l k8s-app=cilium >&2 || true",
            "kubectl logs -n kube-system -l k8s-app=cilium --tail=200 >&2 || true",
            ${indent 8 (
      if k3s
      then ''
        "kubectl get configmap -n kube-system coredns -o yaml >&2 || true",
        "kubectl logs -n kube-system -l k8s-app=kube-dns --tail=200 >&2 || true",
        "for ip in $(kubectl get pod -n kube-system -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do echo === coredns $ip === >&2; kubectl exec -n k3s-probe api-probe -- nslookup kubernetes.default.svc.cluster.local \"$ip\" >&2; done || true",
        "for j in $(kubectl get jobs -n kube-system -o name); do echo === $j === >&2; kubectl logs -n kube-system $j --all-containers=true --tail=40 >&2; done",''
      else ''
        # The clan CoreDNS (D46): configmap + pod logs.
        "kubectl get configmap -n kube-system coredns -o yaml >&2 || true",
        "kubectl logs -n kube-system -l k8s-app=kube-dns --tail=100 >&2 || true",''
    )}
            "kubectl get events -A --sort-by=.lastTimestamp | tail -n 120 >&2 || true",
            "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock >&2 || true",${extra 8 (!k3s) ''
        "journalctl -u rke2-rke2-bootstrap-apply --no-pager -l | tail -n 60 >&2 || true",''}
            "cilium status >&2 || true",
        ]:
            m.execute(cmd)

    try:
        start_all()

        with subtest("ifstate, haproxy and the runtime come up"):
            alpha.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
            alpha.wait_for_unit("haproxy.service", timeout=240)
            alpha.wait_for_unit("${serverUnit}.service", timeout=600)

        # Transport (§6.3, dual-stack asserted in every boot test): the
        # node holds both families on its fabric loopback.
        with subtest("dual-stack node addresses on the fabric loopback"):
            alpha.succeed("ip -br addr show ${loopback} | grep '192.168.77.1/32' >/dev/null")
            alpha.succeed("ip -br addr show ${loopback} | grep 'fd00:77::1/128' >/dev/null")

        # The bootstrap bundle was applied by the oneshot (D40): unit
        ${indent 4 (
      if k3s
      then ''
        # succeeded, bundle at the clan-owned path, nothing clan-owned in
        # the distro's watched manifests dir.''
      else ''
        # succeeded, bundle at the clan-owned path, nothing in the distro's
        # watched manifests dir.''
    )}
        with subtest("bootstrap bundle applied by the oneshot"):
            alpha.wait_until_succeeds(
                "systemctl show -p Result --value ${distro}-${distro}-bootstrap-apply | grep '^success$' >/dev/null",
                timeout=900,
            )
            alpha.succeed("test -f /etc/clan-bootstrap/${distro}/bundle.yaml")
            ${indent 8 (
      if k3s
      then ''
        alpha.wait_until_succeeds(
            "kubectl get configmap -n kube-system cilium-config -o jsonpath='{.metadata.labels.clan\.lol/cluster}' | grep '^k3s$' >/dev/null",
            timeout=300,
        )''
      else ''
        # Nothing clan-owned in the distro's watched manifests dir (D40):
        # no rke2-cilium chart manifest, no clan manifests.
        alpha.wait_until_succeeds(
            "! ls /var/lib/rancher/rke2/server/manifests/ 2>/dev/null | grep -i cilium >/dev/null",
            timeout=300,
        )''
    )}

        ${indent 4 (
      if k3s
      then ''
        # The initial server seeded the pre-generated PKI before k3s started,
        # and the per-node haproxy LB is bound on the node address.''
      else ''
        # The pre-generated PKI was synced in before rke2-server started,
        # and the per-node haproxy LB is bound on the node address.
        # (pki-sync is a oneshot — prove the RESULT, not the unit state.)''
    )}
        with subtest("PKI in place and the haproxy LB serving"):${extra 8 k3s ''
        alpha.succeed("systemctl show -p Result --value k3s-k3s-pki-seed | grep '^success$' >/dev/null")''}
            alpha.succeed("test -f /var/lib/rancher/${distro}/server/tls/server-ca.crt")
            alpha.succeed("test -f /var/lib/rancher/${distro}/server/tls/etcd/server-ca.crt")
            alpha.succeed("test -f /var/lib/rancher/${distro}/server/tls/service.key")
            for port in [${lbPorts}]:
                alpha.succeed(f"ss -tln | grep ':{port}' >/dev/null")
            alpha.wait_until_succeeds(
                "echo show stat | socat - UNIX-CONNECT:/run/haproxy/haproxy.sock | grep '^${distro}_api,alpha-4,' | grep ',UP,' >/dev/null",
                timeout=300,
            )

        with subtest("node Ready with dual-stack InternalIPs and topology labels"):
            alpha.wait_until_succeeds(
                "kubectl wait --for=condition=Ready node/alpha --timeout=120s", timeout=180
            )

            # The node registers BOTH node address families as InternalIPs, and the
            # topology labels default to the instance name (invariant 7).
            out = alpha.succeed(
                "kubectl get node alpha -o jsonpath='{.status.addresses[?(@.type==\"InternalIP\")].address}'"
            )
            assert "192.168.77.1" in out and "fd00:77::1" in out, f"dual-stack InternalIPs: {out!r}"
            alpha.succeed("kubectl get node alpha --show-labels | grep 'topology.kubernetes.io/region=${distro}' >/dev/null")
            alpha.succeed("kubectl get node alpha --show-labels | grep 'topology.kubernetes.io/zone=${distro}' >/dev/null")

        # The admin kubeconfig (vars PKI client cert) works through the
        # local haproxy LB (server URL = kubeapi FQDN on the LB port).
        with subtest("admin kubeconfig works through the local LB"):
            alpha.succeed(
                "kubectl --kubeconfig /etc/rancher/${distro}/admin-kubeconfig get --raw /readyz | grep ok >/dev/null"
            )

        # K10: the system:masters identity lives 365 days; the HAProxy
        # health-check certificate keeps a long life; serials are random.
        # The lifetime is notAfter minus notBefore, never "from now": the
        # test vars are generated once and reused while their inputs stay
        # the same, so a check against the clock fails a day later.
        with subtest("certificate lifetimes and random serials"):
            admin = "grep client-certificate-data /etc/rancher/${distro}/admin-kubeconfig | awk '{print $2}' | base64 -d"

            def lifetime_days(cert):
                start = alpha.succeed(f"date -d \"$({cert} | openssl x509 -noout -startdate | cut -d= -f2)\" +%s").strip()
                end = alpha.succeed(f"date -d \"$({cert} | openssl x509 -noout -enddate | cut -d= -f2)\" +%s").strip()
                return (int(end) - int(start)) / 86400

            days = lifetime_days(admin)
            assert 364 <= days <= 366, f"the admin certificate lives {days} days, not 365"
            pem = alpha.succeed("grep -o '/[^ ]*kubeapi-client.pem' /etc/haproxy.cfg | head -n1").strip()
            days = lifetime_days(f"cat {pem}")
            assert days >= 9 * 365, f"the HAProxy health-check certificate lives {days} days"
            for cert in [admin, f"cat {pem}"]:
                serial = alpha.succeed(f"{cert} | openssl x509 -noout -serial").strip().split("=")[1]
                assert len(serial) >= 30, f"serial {serial!r} is not random"

        # Pod API clients need both the real apiserver endpoint and Cilium's
        # ClusterIP translation.
        with subtest("pods reach the apiserver directly and via ClusterIP"):
            alpha.succeed("kubectl create namespace ${distro}-probe")
            alpha.succeed(
                "kubectl run -n ${distro}-probe api-probe --image=busybox:1.36.1 --restart=Never -- sleep infinity"
            )
            alpha.wait_until_succeeds(
                "kubectl wait -n ${distro}-probe --for=condition=Ready pod/api-probe --timeout=120s",
                timeout=180,
            )
            for host, port in [("192.168.77.1", 6443), ("10.2.0.1", 443)]:
                alpha.wait_until_succeeds(
                    f"kubectl exec -n ${distro}-probe api-probe -- nc -z -w 3 {host} {port}",
                    timeout=60,
                )

        # SPEC.md §6.12: a pod is a source like any other. It reaches the
        # cluster ports, not every port of its node.
        with subtest("a pod reaches no host port outside the cluster set"):
            alpha.succeed("systemd-run --unit k2-listener socat TCP-LISTEN:9999,fork,reuseaddr SYSTEM:true")
            alpha.wait_until_succeeds("socat -u /dev/null TCP:192.168.77.1:9999", timeout=30)
            alpha.fail("kubectl exec -n ${distro}-probe api-probe -- nc -z -w 3 192.168.77.1 9999")
            alpha.succeed("systemctl stop k2-listener")

        # SPEC.md §6.12: no cluster port answers a host that is no member,
        # on the node address or the LAN address (the path itself works).
        with subtest("an outside host reaches no cluster port"):
            outside.wait_until_succeeds("ping -c1 -W2 192.168.77.1", timeout=120)
            for addr in ["192.168.77.1", "192.168.1.1"]:
                # 4244 and 9965: Hubble's peer service and metrics (D96)
                for port in [6443, 10250, 2379, 2380, 4244, 9965, ${
      if k3s
      then "7443"
      else "7443, 8443, 9345"
    }]:
                    outside.fail(f"nc -z -w 3 {addr} {port}")

        # Cilium health (kube-proxy replacement is enabled).
        with subtest("Cilium healthy"):
            alpha.wait_until_succeeds(
                "KUBECONFIG=${kubeconfig} cilium status", timeout=180
            )

        # DP-K16: no node waits for a cloud controller. The service runs
        # none (disable-cloud-controller), passes the kubelet no cloud
        # flag, and the node keeps no cloud startup taint.
        with subtest("no cloud controller: no pod, no kubelet cloud flag, no cloud taint (DP-K16)"):
            pods = alpha.succeed("kubectl get pods -A -o jsonpath='{.items[*].metadata.name}'").split()
            control("K90 the pod listing shows the cluster's own controllers", any(p.startswith("cilium-operator") for p in pods), f"{pods}")
            ccm = [p for p in pods if "cloud-controller" in p]
            verdict("K90 no cloud-controller-manager pod runs", ccm == [], f"{ccm}")
            ${indent 8 (
      if k3s
      then ''
        # k3s runs the kubelet in its own process and logs its flags
        kubelet = alpha.succeed("journalctl -u k3s --no-pager -o cat | grep -o 'Running kubelet .*' || true")''
      else ''
        # rke2 runs the kubelet as a process of its own
        kubelet = alpha.succeed("ps -o args= -C kubelet || true")''
    )}
            control("K91 the kubelet's flags are read: it runs with the node's addresses", "--node-ip=" in kubelet, kubelet[:300])
            verdict("K91 the kubelet runs without a cloud-provider flag", "--cloud-provider" not in kubelet, kubelet[:300])
            alpha.succeed("kubectl taint node alpha k92-probe=yes:PreferNoSchedule")
            taints = alpha.succeed("kubectl get node alpha -o jsonpath='{.spec.taints[*].key}'").split()
            control("K92 a taint on the node is seen", "k92-probe" in taints, f"{taints}")
            alpha.succeed("kubectl taint node alpha k92-probe=yes:PreferNoSchedule-")
            taints = alpha.succeed("kubectl get node alpha -o jsonpath='{.spec.taints[*].key}'").split()
            verdict("K92 the node keeps no cloud startup taint", not any(t.startswith("node.cloudprovider.kubernetes.io/") for t in taints), f"{taints}")

        # DP-F19: the fast path is in use. The datapath check (a oneshot
        # on a timer) compares what the agent reports with the profile;
        # the agent runs netkit and the bandwidth manager with BBR.
        with subtest("the datapath check passes: BPF host routing, netkit, BBR (DP-F19)"):
            check_unit = "${distro}-${distro}-datapath-check"
            code, out = alpha.execute(f"systemctl start {check_unit}.service", timeout=1500)
            report = alpha.succeed(f"journalctl -u {check_unit} --no-pager -o cat | grep -E 'datapath ok|DATAPATH CHECK FAILED' | tail -n 1 || true").strip()
            fact("K93 the datapath check unit succeeds and reports BPF host routing", code == 0 and '"hostRouting":"BPF"' in report, f"rc={code} {report}")
            status = alpha.succeed("kubectl -n kube-system exec ds/cilium -- cilium-dbg status --verbose")
            bandwidth = [line.strip() for line in status.splitlines() if line.strip().startswith("BandwidthManager:")]
            fact("K94 the agent runs netkit", "netkit" in status.lower(), "no netkit in cilium-dbg status")
            fact("K94b the agent runs the bandwidth manager with BBR", len(bandwidth) == 1 and "BBR" in bandwidth[0], f"{bandwidth}")
            # D100: the CT clock is jiffies, the CT map has per-CPU pools
            # (BPF_F_NO_COMMON_LRU, flag 0x2)
            clock = [line.strip() for line in status.splitlines() if line.strip().startswith("Clock Source for BPF:")]
            fact("K94c the agent's CT clock is jiffies", len(clock) == 1 and "jiffies" in clock[0], f"{clock}")
            ct_map = json.loads(alpha.succeed("kubectl -n kube-system exec ds/cilium -c cilium-agent -- bpftool -j map show name cilium_ct4_glob"))
            ct_map = ct_map[0] if isinstance(ct_map, list) else ct_map
            fact("K94d the CT map has per-CPU LRU pools", ct_map.get("type") == "lru_hash" and int(ct_map.get("flags", 0)) & 0x2 == 0x2, f"{ct_map.get('type')} flags={ct_map.get('flags')} max_entries={ct_map.get('max_entries')}")

        # D96: Hubble, Relay and UI always on, with the clan-vars TLS; Relay
        # serves mutual TLS on 443 (R5): the CLI shows a certificate of the
        # group's Hubble CA (the agent's own, which also allows client auth)
        with subtest("Hubble: Relay reads every node over TLS, the UI answers (D96)"):
            alpha.wait_until_succeeds("kubectl -n kube-system rollout status deploy/hubble-relay --timeout=30s", timeout=600)
            relay = alpha.succeed("kubectl -n kube-system get svc hubble-relay -o jsonpath='{.spec.clusterIP}'").strip()
            listed = ""
            for _ in range(60):
                code, listed = alpha.execute(f"timeout 30 kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble list nodes --server {relay}:443 --tls --tls-server-name ui.hubble-relay.cilium.io --tls-ca-cert-files /var/lib/cilium/tls/hubble/client-ca.crt --tls-client-cert-file /var/lib/cilium/tls/hubble/server.crt --tls-client-key-file /var/lib/cilium/tls/hubble/server.key 2>&1")
                if code == 0 and "Connected" in listed:
                    break
                alpha.execute("sleep 5")
            issuer = alpha.succeed("kubectl -n kube-system get secret hubble-server-certs -o jsonpath='{.data.ca\\.crt}' | base64 -d | openssl x509 -noout -subject").strip()
            ui = alpha.succeed("kubectl -n kube-system get svc hubble-ui -o jsonpath='{.spec.clusterIP}'").strip()
            code_ui = alpha.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -m 5 http://{ui}/ || true").strip()
            ui_type = alpha.succeed("kubectl -n kube-system get svc hubble-ui -o jsonpath='{.spec.type}'").strip()
            fact("K37 Relay lists the node over TLS from the group's Hubble CA; the UI answers on its ClusterIP only", "Connected" in listed and "CN=hubble-" in issuer.replace(" ", "") and code_ui == "200" and ui_type == "ClusterIP", f"{listed.strip()[-300:]} | {issuer} | UI {code_ui} {ui_type}")

        # DP-F15: a packet is encrypted once, by the fabric link: Cilium's
        # own encryption is off.
        with subtest("Cilium's own encryption is off (DP-F15)"):
            config = json.loads(alpha.succeed("kubectl get configmap -n kube-system cilium-config -o jsonpath='{.data}'"))
            control("K95 the Cilium configuration is read: native routing", config.get("routing-mode") == "native", f"{config.get('routing-mode')}")
            on = {key: config.get(key) for key in ["enable-wireguard", "enable-ipsec"] if config.get(key, "false").lower() == "true"}
            verdict("K95 Cilium WireGuard and IPsec are off", on == {}, f"{on}")

        # DP-K10: the guards keeper of the server proves every guard by
        # behaviour. It fails until the writer's first apply has stored the
        # guard copy (bootstrap-apply succeeded above), then passes.
        with subtest("the guards keeper passes after boot (DP-K10)"):
            keeper = "${distro}-${distro}-guards"
            alpha.wait_until_succeeds("systemctl show -p Result --value ${applyUnit} | grep '^success$' >/dev/null", timeout=600)
            passed = True
            try:
                alpha.wait_until_succeeds(f"systemctl start {keeper}.service", timeout=600)
            except Exception:
                passed = False
            journal = alpha.succeed(f"journalctl -u {keeper} --no-pager -o cat | tail -n 20")
            fact("K96 the guards keeper passes: every guard holds", passed, journal[-600:])
            hostile_finish()

        # D40 (K4/K5): a deploy that changes the bundle re-applies it
        # without restarting the server; one that drops an object prunes
        # it, and only it: hand-made pools stay.
        with subtest("a changed bundle is re-applied and pruned without a server restart"):
            pid = alpha.succeed("systemctl show -p MainPID --value ${serverUnit}").strip()
            alpha.succeed(
                "echo '{\"apiVersion\":\"cilium.io/v2\",\"kind\":\"CiliumLoadBalancerIPPool\",\"metadata\":{\"name\":\"hand-unlabelled\"},\"spec\":{\"blocks\":[{\"cidr\":\"198.51.100.32/28\"}]}}' | kubectl create -f -"
            )
            alpha.succeed(
                "echo '{\"apiVersion\":\"cilium.io/v2\",\"kind\":\"CiliumLoadBalancerIPPool\",\"metadata\":{\"name\":\"hand-labelled\",\"labels\":{\"clan.lol/cluster\":\"${distro}\"}},\"spec\":{\"blocks\":[{\"cidr\":\"198.51.100.48/28\"}]}}' | kubectl create -f -"
            )
            alpha.fail("kubectl get ciliumloadbalancerippool k4-extra")
            alpha.succeed("/run/booted-system/specialisation/morepool/bin/switch-to-configuration test >&2")
            alpha.succeed("systemctl show -p Result --value ${applyUnit} | grep '^success$' >/dev/null")
            alpha.succeed("kubectl get ciliumloadbalancerippool k4-extra")
            alpha.succeed("/run/booted-system/bin/switch-to-configuration test >&2")
            alpha.succeed("systemctl show -p Result --value ${applyUnit} | grep '^success$' >/dev/null")
            alpha.wait_until_fails("kubectl get ciliumloadbalancerippool k4-extra", timeout=60)
            alpha.succeed("journalctl -u ${applyUnit} --no-pager | grep 'pruning ciliumloadbalancerippools.cilium.io /k4-extra' >/dev/null")
            alpha.succeed("kubectl get ciliumloadbalancerippool hand-unlabelled hand-labelled")
            # nothing the current bundle has was pruned
            alpha.fail("journalctl -u ${applyUnit} --no-pager | grep pruning | grep -v k4-extra")
            after = alpha.succeed("systemctl show -p MainPID --value ${serverUnit}").strip()
            assert pid == after, f"the server restarted: MainPID {pid} -> {after}"
            alpha.succeed("kubectl delete ciliumloadbalancerippool hand-unlabelled hand-labelled")

        # ClusterIP service round-trip proves kube-proxy replacement works.
        with subtest("ClusterIP round-trip"):
            alpha.succeed("kubectl create namespace ${distro}-test")
            alpha.succeed("""
                kubectl run -n ${distro}-test server --image=busybox:1.36.1 --restart=Never -- sleep infinity
            """)
            alpha.wait_until_succeeds(
                "kubectl wait -n ${distro}-test --for=condition=Ready pod/server --timeout=120s", timeout=180
            )
            alpha.succeed("""
                kubectl exec -n ${distro}-test server -- sh -c 'echo OK > /tmp/index.html && httpd -f -p 8080 -h /tmp >/tmp/httpd.log 2>&1 </dev/null &'
            """)
            alpha.succeed("kubectl expose pod -n ${distro}-test server --port=80 --target-port=8080")
            alpha.wait_until_succeeds(
                "kubectl get endpoints -n ${distro}-test server -o jsonpath='{.subsets[0].addresses[0].ip}'",
                timeout=60,
            )
            ${indent 8 (
      if k3s
      then ''
        out = alpha.succeed("""
            kubectl run -n k3s-test --rm --attach --restart=Never --image=busybox:1.36.1 client \
                -- wget -qO- http://server.k3s-test.svc.cluster.local/
        """)''
      else ''
        cluster_ip = alpha.succeed(
            "kubectl get service -n rke2-test server -o jsonpath='{.spec.clusterIP}'"
        ).strip()
        out = alpha.succeed(f"""
            kubectl run -n rke2-test --rm --attach --restart=Never --image=busybox:1.36.1 client \
                -- wget -qO- http://{cluster_ip}/
        """)''
    )}
            assert "OK" in out, f"ClusterIP round-trip returned {out!r}"

        with subtest("clan CoreDNS: cluster.local, rewrites and a negative lookup"):
            ${indent 8 (
      if k3s
      then ''
        # CoreDNS default lookup from a pod.
        ${corednsDefaultLookup}

        # CoreDNS rewrite from a pod.
        out = alpha.succeed("""
            kubectl run -n k3s-test --rm --attach --restart=Never --image=busybox:1.36.1 coredns-rewrite \
                -- nslookup foo.test.clan
        """)
        assert "10.2.0.1" in out, f"foo.test.clan rewrite failed: {out!r}"

        # The clan CoreDNS (D46): Service pinned to the derived clusterDNS
        # IP; direct pod-IP queries prove cluster.local + rewrites; a name
        # outside the served zones does not resolve (negative).''
      else ''
        # --- The clan CoreDNS (D46): uniform cluster.local DNS ----------''
    )}
            alpha.wait_until_succeeds(
                "kubectl wait -n kube-system --for=condition=Available deployment/coredns --timeout=180s",
                timeout=240,
            )${extra 8 (!k3s) ''
        # The Service is pinned to the derived clusterDNS IP.''}
            dns_ip = alpha.succeed(
                "kubectl get service -n kube-system kube-dns -o jsonpath='{.spec.clusterIP}'"
            ).strip()
            assert dns_ip == "10.2.0.10", f"kube-dns clusterIP is {dns_ip!r}, expected 10.2.0.10"${extra 8 (!k3s) ''

      # cluster.local resolution from a pod (through the pod's
      # resolv.conf -> the pinned clusterDNS Service IP).
      ${corednsDefaultLookup}

      # Direct query against the CoreDNS POD IP: cluster.local and the
      # coredns.rewrites aliasing (D21/D22).''}
            pod_ip = alpha.succeed(
                "kubectl get pod -n kube-system -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}'"
            ).strip()
            out = alpha.succeed(f"""
                kubectl exec -n ${distro}-probe api-probe -- nslookup kubernetes.default.svc.cluster.local {pod_ip}
            """)
            assert "10.2.0.1" in out, f"pod-IP direct lookup failed: {out!r}"
            out = alpha.succeed(f"""
                kubectl exec -n ${distro}-probe api-probe -- nslookup foo.test.clan {pod_ip}
            """)
            assert "10.2.0.1" in out, f"foo.test.clan rewrite${lib.optionalString k3s " via pod IP"} failed: {out!r}"${extra 8 (!k3s) ''

      # Negative: a name outside the served zones does not resolve.''}
            alpha.fail(f"""
                kubectl exec -n ${distro}-probe api-probe -- nslookup nowhere.test.clan {pod_ip}
            """)

        # etcd smoke check
        with subtest("etcd smoke write"):
            alpha.succeed("kubectl create configmap ${distro}-smoke --from-literal=probe=ok")
            out = alpha.succeed("kubectl get configmap ${distro}-smoke -o jsonpath={.data.probe}")
            assert out.strip() == "ok", f"etcd smoke read back {out!r}"

        # T4 (D78): a server with data refuses a server token var that
        # differs from the one it last started with, and names the runbook.
        with subtest("a changed server token var is refused at the next start"):
            stamp = "/var/lib/rancher/${distro}/server/token-stamp-${distro}"
            token_file = alpha.succeed("find /run/secrets* -path '*kube-server-token-${distro}*' -type f -name server-token").strip()
            with soft_checks("token stamp") as check:
                same = alpha.succeed(f"sha256sum < {token_file} | cut -d' ' -f1").strip() == alpha.succeed(f"cat {stamp}").strip()
                check(same, "the stamp holds the hash of the running server token")
                alpha.succeed(f"cp {token_file} /root/server-token.good")
                alpha.succeed(f"sed -i 's/::server:.*/::server:{'0' * 64}/' {token_file}")
                code, _ = alpha.execute("systemctl restart ${serverUnit}.service")
                check(code != 0, "the server refuses to start with the changed token", f"rc={code}")
                code, _ = alpha.execute("journalctl -u ${distro}-${distro}-token-stamp --no-pager | grep -F 'token rotate' >/dev/null")
                check(code == 0, "the refusal names the rotation runbook")
                alpha.succeed(f"cp /root/server-token.good {token_file}")
                alpha.succeed("systemctl reset-failed ${serverUnit}.service ${distro}-${distro}-token-stamp.service")
                alpha.succeed("systemctl start ${serverUnit}.service")
                alpha.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha --timeout=60s", timeout=600)
                check(True, "with the token the cluster holds, the server starts again")
        ${indent 4 (lib.optionalString (!k3s) ''
      # K10: a regenerated vars CA set is staged, never copied into the
      # live TLS dir (the probe rke2-probe-pki-sync: rke2 then refuses
      # to start, "newer than datastore"). The server restarts on its
      # live CAs.
      with subtest("a changed vars CA set is staged and the server still starts"):
          key = alpha.succeed("systemctl cat rke2-rke2-pki-sync-tls.service | sed -n 's/^AssertPathExists=//p'").strip()
          vars_dir = key.rsplit("/", 1)[0]
          live = alpha.succeed("sha256sum /var/lib/rancher/rke2/server/tls/client-ca.key").split()[0]
          alpha.succeed(f"openssl ecparam -name prime256v1 -genkey -noout -out /root/new-client-ca.key && cat /root/new-client-ca.key > {vars_dir}/client-ca.key")
          alpha.succeed("systemctl restart rke2-server.service")
          alpha.wait_for_unit("rke2-server.service", timeout=600)
          alpha.wait_until_succeeds("kubectl wait --for=condition=Ready node/alpha --timeout=60s", timeout=600)
          after = alpha.succeed("sha256sum /var/lib/rancher/rke2/server/tls/client-ca.key").split()[0]
          assert live == after, "the live client CA key was overwritten"
          alpha.succeed("cmp /root/new-client-ca.key /var/lib/rancher/rke2/server/tls-staged/client-ca.key")
          alpha.succeed("journalctl -u rke2-rke2-pki-sync-tls --no-pager | grep 'differ from the live ones' >/dev/null")
    '')}
        print("${lib.toUpper distro}_SINGLE_OK")
    except Exception:
        fail_dump(alpha)
        raise
  '';
}
