# probe-mesh-hubble (part B of probe 1206, throwaway, never merged): the
# k3s-clustermesh suite, then Hubble on both clusters with ONE shared
# Hubble CA. Does one Relay see the nodes of both clusters, and which
# sources reach a node's 4244 across the mesh? Prints FINDING lines.
{
  lib,
  inputs,
  ...
}: let
  base = import ../../../../lib/kube-cluster/tests/vm/clustermesh.nix {
    inherit lib inputs;
    distro = "k3s";
  };
  parts = import ../../../monitoring/tests/vm/probe-hubble-parts.nix {inherit lib inputs;};
  netImage = pkgs:
    pkgs.dockerTools.buildImage {
      name = "nettool";
      tag = "probe";
      copyToRoot = [pkgs.iputils pkgs.busybox pkgs.iproute2];
      config.Entrypoint = ["/bin/sleep" "infinity"];
    };
in
  base
  // {
    name = "probe-mesh-hubble";
    nodes =
      lib.mapAttrs (
        name: node: {pkgs, ...}: {
          imports = [node];
          services.k3s.images = parts.hubbleImages pkgs ++ [(netImage pkgs)];
          environment.systemPackages = [pkgs.openssl pkgs.jq];
          environment.etc = lib.optionalAttrs (name == "alpha" || name == "gamma") {
            "probe/hubble-objects.yaml".source = parts.hubbleObjects pkgs;
            "probe/hubble-config.json".text = parts.hubbleConfig;
            "probe/hubble-ds.json".text = parts.hubbleDaemonSet;
          };
        }
      )
      base.nodes;
    testScript =
      base.testScript
      + ''

        import json
        import time

        def hfind(label, value):
            print(f"FINDING {label}: {value}")

        with subtest("H mesh-wide Hubble with one shared CA"):
            servers = {"A": alpha, "B": gamma}
            every = [alpha, beta, gamma, delta]
            names = {key: srv.succeed("kubectl -n kube-system get cm cilium-config -o jsonpath='{.data.cluster-name}'").strip() for key, srv in servers.items()}
            hfind("H cluster names", names)
            commands = [
                "set -e; mkdir -p /tmp/h && cd /tmp/h",
                "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 -keyout ca.key -out ca.crt -subj /CN=hubble-mesh-ca",
            ]
            for key, cluster in names.items():
                commands += [
                    f"openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout server-{key}.key -out server-{key}.csr -subj /CN=*.{cluster}.hubble-grpc.cilium.io",
                    f"printf 'subjectAltName=DNS:*.{cluster}.hubble-grpc.cilium.io\\nextendedKeyUsage=serverAuth,clientAuth\\n' > server-{key}.ext",
                    f"openssl x509 -req -in server-{key}.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -extfile server-{key}.ext -out server-{key}.crt",
                ]
            commands += [
                "openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout relay.key -out relay.csr -subj /CN=*.hubble-relay.cilium.io",
                "printf 'subjectAltName=DNS:*.hubble-relay.cilium.io\\nextendedKeyUsage=clientAuth\\n' > relay.ext",
                "openssl x509 -req -in relay.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -extfile relay.ext -out relay.crt",
            ]
            alpha.succeed("; ".join(commands))
            gamma.succeed("mkdir -p /tmp/h")
            for name in ("ca.crt", "server-B.crt", "server-B.key", "relay.crt", "relay.key"):
                content = alpha.succeed(f"cat /tmp/h/{name}")
                gamma.succeed(f"cat > /tmp/h/{name} <<'EOF'\n{content}EOF")
            for key, srv in servers.items():
                srv.succeed(f"cd /tmp/h && kubectl -n kube-system create secret generic hubble-server-certs --type=kubernetes.io/tls --from-file=ca.crt=ca.crt --from-file=tls.crt=server-{key}.crt --from-file=tls.key=server-{key}.key")
                srv.succeed("cd /tmp/h && kubectl -n kube-system create secret generic hubble-relay-client-certs --type=kubernetes.io/tls --from-file=ca.crt=ca.crt --from-file=tls.crt=relay.crt --from-file=tls.key=relay.key")
                srv.succeed(f"sed 's/cluster-name: default/cluster-name: {names[key]}/' /etc/probe/hubble-objects.yaml > /tmp/h/objects.yaml && kubectl apply -f /tmp/h/objects.yaml")
                srv.succeed("kubectl -n kube-system patch cm cilium-config --type merge --patch-file /etc/probe/hubble-config.json")
                srv.succeed("kubectl -n kube-system patch ds cilium --type strategic --patch-file /etc/probe/hubble-ds.json")
            for key, srv in servers.items():
                srv.execute("timeout 400 kubectl -n kube-system rollout status ds/cilium --timeout=380s")
            time.sleep(30)

            def relay_view(label):
                for key, srv in servers.items():
                    relay = srv.succeed("kubectl -n kube-system get svc hubble-relay -o jsonpath='{.spec.clusterIP}'").strip()
                    status, out = srv.execute(f"timeout 60 kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble list nodes --server {relay}:80 2>&1")
                    hfind(f"H {label}: cluster {key}'s Relay lists", f"rc={status}\n{out}")
                    status, out = srv.execute("kubectl -n kube-system logs deploy/hubble-relay --tail=8 2>&1")
                    hfind(f"H {label}: cluster {key}'s Relay log", "\n" + out)

            relay_view("before any firewall change")
            for machine in every:
                machine.succeed("nft insert rule inet nixos-fw input tcp dport 4244 log prefix '\"probe-4244 \"' level info accept")
            for key, srv in servers.items():
                srv.succeed("kubectl -n kube-system delete pod -l k8s-app=hubble-relay --wait=false")
                srv.execute("timeout 200 kubectl -n kube-system rollout status deploy/hubble-relay --timeout=180s")
            time.sleep(30)
            relay_view("4244 accepted on every node")
            for machine in every:
                status, out = machine.execute("journalctl -k --no-pager -o cat | grep probe-4244 | grep -o -E 'IN=[^ ]* .*SRC=[^ ]* DST=[^ ]*' | sed -E 's/OUT=[^ ]* //; s/MAC=[^ ]* //' | sort | uniq -c | head -12")
                hfind(f"H who reaches {machine.name}:4244", "\n" + out)
            for _ in range(20):
                alpha.execute("kubectl exec pinger-a -- wget -qO- --timeout=3 http://global-web.default.svc.cluster.local >/dev/null 2>&1")
            relay = alpha.succeed("kubectl -n kube-system get svc hubble-relay -o jsonpath='{.spec.clusterIP}'").strip()
            status, out = alpha.execute(f"timeout 60 kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server {relay}:80 --last 400 -o json 2>&1 | grep -o '\"cluster_name\":\"[^\"]*\"' | sort | uniq -c")
            hfind("H flows seen through cluster A's Relay, by cluster", f"rc={status}\n{out}")
            ui = alpha.succeed("kubectl -n kube-system get svc hubble-ui -o jsonpath='{.spec.clusterIP}'").strip()
            hfind("H cluster A's UI", alpha.execute(f"curl -s -m 10 -o /dev/null -w '%{{http_code}}' http://{ui}/")[1])
        with subtest("M full-size pod packets over the WireGuard fabric (cilium#49915)"):
            for name, node, srv in (("mtu-a1", "alpha", alpha), ("mtu-a2", "beta", alpha), ("mtu-b1", "gamma", gamma)):
                srv.succeed(f"kubectl run {name} --image=nettool:probe --overrides='{{\"spec\":{{\"nodeName\":\"{node}\",\"terminationGracePeriodSeconds\":1}}}}'")
            alpha.wait_until_succeeds("kubectl wait --for=condition=Ready pod/mtu-a1 pod/mtu-a2 --timeout=30s", timeout=300)
            gamma.wait_until_succeeds("kubectl wait --for=condition=Ready pod/mtu-b1 --timeout=30s", timeout=300)
            hfind("M pod link MTU (mtu-a1)", alpha.execute("kubectl exec mtu-a1 -- ip -o link show eth0")[1])
            for machine in (alpha, beta):
                hfind(f"M fabric and Cilium device MTUs on {machine.name}", machine.execute("ip -o link | grep -E 'rf|cilium|lxc' | sed -E 's/.*: ([^:@]+)[@:].* mtu ([0-9]+).*/\\1 \\2/' | sort -u | head -12")[1])
            def ip_of(srv, pod, family):
                ips = json.loads(srv.succeed(f"kubectl get pod {pod} -o jsonpath='{{.status.podIPs}}'"))
                return next(entry["ip"] for entry in ips if (":" in entry["ip"]) == (family == 6))
            mtu = int(alpha.succeed("kubectl exec mtu-a1 -- cat /sys/class/net/eth0/mtu").strip())
            for target, srv in (("mtu-a2", alpha), ("mtu-b1", gamma)):
                for family in (4, 6):
                    ip = ip_of(srv, target, family)
                    header = 28 if family == 4 else 48
                    results = {}
                    for size in (mtu - header - 200, mtu - header - 20, mtu - header - 11, mtu - header - 10, mtu - header - 1, mtu - header):
                        status, _ = alpha.execute(f"kubectl exec mtu-a1 -- ping -{family} -M do -c 2 -W 2 -s {size} {ip}")
                        results[size + header] = "ok" if status == 0 else "LOST"
                    hfind(f"M mtu-a1 -> {target} IPv{family}, packet size (pod MTU {mtu})", results)
            print("PROBE_MTU_OK")
        print("PROBE_MESH_HUBBLE_OK")
      '';
  }
