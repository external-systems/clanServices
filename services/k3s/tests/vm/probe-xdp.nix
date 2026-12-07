# Probe XDP (2026-12-07): can XDP acceleration serve this data plane?
# Throwaway: branch `probes-2026-12-07-xdp`, never merged. The report is
# specs/evidence/2026-12-07/probe-xdp.md.
#
# The k3s-edge topology and its first two phases (the cluster, the edge
# sessions, the spread of DP-F23) unchanged, then:
#
#   X1 the links: kind, driver, Cilium's devices, XDP off
#   X2 an eTP=Cluster frontend (a ClusterIP, external) through beta's
#      uplink, a Cilium device: who serves, with XDP off
#   X3 which link kinds take XDP in driver mode (gamma: virtio, WireGuard,
#      dummy, VRF, veth)
#   X4 a prototype border guard in XDP on the holder's uplink
#   X5 Cilium `bpf-lb-acceleration: native`
#   X6 `best-effort`: where it attaches, the edge spread, the ClusterIP
#   X7 `testing-only` (generic XDP on every device)
#   X8 back to `disabled`
{
  lib,
  inputs,
  nodes,
  ...
}: let
  base = import ../../../../lib/kube-cluster/tests/vm/edge.nix {
    inherit lib inputs nodes;
    distro = "k3s";
  };
  fixtures = import ../../../../lib/kube-cluster/tests/vm/data-plane-fixtures.nix {
    inherit lib inputs;
    distro = "k3s";
  };
  # the base script up to its third phase
  head = builtins.head (lib.splitString "    with subtest(\"DP-F24: replies leave by the holder" base.testScript);
  objects = pkgs:
    pkgs.runCommand "probe-xdp-objects" {nativeBuildInputs = [pkgs.llvmPackages.clang-unwrapped];} ''
      mkdir $out
      clang -O2 -g -target bpf -I${pkgs.linuxHeaders}/include -c ${./probe-xdp-pass.c} -o $out/pass.o
      clang -O2 -g -target bpf -I${pkgs.linuxHeaders}/include -c ${./probe-xdp-guard.c} -o $out/guard.o
    '';
  tools = {pkgs, ...}: {
    environment.systemPackages = [pkgs.bpftools pkgs.ethtool pkgs.jq];
    environment.etc."xdp".source = objects pkgs;
    boot.kernel.sysctl."kernel.bpf_stats_enabled" = 1;
  };
  clusterIP = builtins.toJSON {
    apiVersion = "v1";
    kind = "Service";
    metadata.name = "cip";
    spec = {
      selector.app = "web";
      ports = [
        {
          port = 80;
          targetPort = 8080;
          protocol = "TCP";
        }
      ];
    };
  };
  gammaOut = builtins.filter (lib.hasPrefix "eo-") (builtins.attrNames nodes.gamma.networking.ifstate.settings.interfaces);
in
  base
  // {
    name = "probe-xdp";
    nodes =
      lib.mapAttrs (
        name: node:
          if name == "provider"
          then node
          else {
            imports =
              [node tools]
              ++ lib.optional (name == "alpha") {environment.etc."edge/cip.json".text = clusterIP;};
          }
      )
      base.nodes;
    testScript =
      head
      + ''
            with subtest("X1: the links, their drivers and Cilium's devices, XDP off"):
                expect_daemon_abort(r"(?i)xdp")
                GAMMA_OUT = ${builtins.toJSON gammaOut}

                def cilium_pod(node):
                    return alpha.succeed(f"{KUBECTL} -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName={node} -o jsonpath='{{.items[0].metadata.name}}'").strip()

                def agent(node, cmd):
                    return alpha.execute(f"{KUBECTL} -n kube-system exec {cilium_pod(node)} -c cilium-agent -- {cmd}", timeout=120)

                def links(machine):
                    observe(f"{machine.name}: links (name driver arphrd)", machine,
                        "for d in $(ls /sys/class/net); do printf '%s %s %s\\n' $d \"$(ethtool -i $d 2>/dev/null | sed -n 's/^driver: //p')\" $(cat /sys/class/net/$d/type); done")

                def xdp_links(machine, label):
                    observe(f"{label} {machine.name}: links with XDP", machine, "ip -d link show | grep -E 'prog/xdp|xdpgeneric|xdpdrv| xdp ' -B1 | grep -vE '^--$' ; bpftool net show | sed -n '/^xdp:/,/^tc:/p'")

                def xdp_runs(machine, label):
                    observe(f"{label} {machine.name}: XDP programs and their run counts", machine,
                        "bpftool -j prog show | jq -c '.[] | select(.type == \"xdp\") | {id, name, run_cnt}'")

                def offloads(machine, link, label):
                    observe(f"{label} {machine.name}: offloads of {link}", machine,
                        f"ethtool -k {link} | grep -E 'rx-checksumming|tcp-segmentation-offload|generic-receive|large-receive|rx-gro-hw|rx-gro-list|rx-udp-gro'; ethtool -l {link} | tail -5")

                def status(label):
                    for node in ("alpha", "beta"):
                        code, out = agent(node, "cilium-dbg status --verbose")
                        lines = [line for line in out.splitlines() if "XDP" in line or "Devices" in line or "KubeProxyReplacement" in line or "Mode:" in line]
                        print(f"FINDING {label} {node}: cilium-dbg status: rc={code}")
                        print("\n".join(lines))

                def spread(label):
                    for tag, url, source in (("v4", URL4, C4), ("v6", URL6, C6)):
                        served = by_node(requests(url, 30, source))
                        origin = provider.execute(f"curl -s -m 3 --interface {source} {url}/ip")[1]
                        print(f"FINDING {label} edge {tag}: {served}; origin {origin.strip()!r}")

                def agents_ready(limit):
                    return seconds_until(alpha,
                        f"test $({KUBECTL} -n kube-system get pods -l k8s-app=cilium -o json | jq '[.items[] | select(.metadata.deletionTimestamp == null) | select(any(.status.conditions[]?; .type == \"Ready\" and .status == \"True\"))] | length') -eq 2",
                        limit=limit)

                def acceleration(mode):
                    alpha.succeed(f"{KUBECTL} -n kube-system patch configmap cilium-config --type merge -p '{{\"data\":{{\"bpf-lb-acceleration\":\"{mode}\"}}}}'")
                    alpha.succeed(f"{KUBECTL} -n kube-system delete pods -l k8s-app=cilium --wait=false")
                    time.sleep(5)

                def agent_logs(label):
                    for node in ("alpha", "beta"):
                        pod = cilium_pod(node)
                        observe(f"{label} {node}: agent pod", alpha, f"{KUBECTL} -n kube-system get pod {pod} -o wide")
                        observe(f"{label} {node}: agent XDP log lines", alpha,
                            f"({KUBECTL} -n kube-system logs {pod} -c cilium-agent --previous --tail=400 2>/dev/null; {KUBECTL} -n kube-system logs {pod} -c cilium-agent --tail=400) | grep -iE 'xdp|level=fatal' | cut -c1-400 | tail -25")

                for machine in (alpha, beta, gamma):
                    links(machine)
                observe("cilium-config: devices and the load-balancer keys", alpha,
                    f"{KUBECTL} -n kube-system get configmap cilium-config -o json | jq -r '.data | to_entries[] | select(.key | test(\"devices|direct-routing|bpf-lb|node-port|nodeport|routing-mode|kube-proxy|xdp|datapath-mode|enable-wireguard\")) | \"\\(.key)=\\(.value)\"'")
                status("X1")
                for machine in (alpha, beta):
                    xdp_links(machine, "X1")
                offloads(beta, "eth1", "X1")
                observe("X1 alpha: kernel", alpha, "uname -r")
                print("PROBE_X1_OK")

            with subtest("X2: an eTP=Cluster frontend through beta's uplink (a Cilium device), XDP off"):
                alpha.succeed(f"{KUBECTL} apply -f /etc/edge/cip.json")
                CIP = alpha.succeed(f"{KUBECTL} get svc cip -o jsonpath='{{.spec.clusterIP}}'").strip()
                pod_alpha = alpha.succeed(f"{KUBECTL} get pods -l app=web --field-selector spec.nodeName=alpha -o jsonpath='{{.items[0].status.podIP}}'").strip()

                def cluster_ip(label):
                    provider.succeed(f"ip route replace {CIP}/32 via {UNDERLAY['beta']} dev eth1")
                    try:
                        served = by_node(requests(f"http://{CIP}", 20, C4))
                        print(f"FINDING {label} ClusterIP {CIP} from the outside through beta's uplink: {served}")
                        for forged in (pod_alpha, "10.250.9.9"):
                            provider.succeed(f"ip addr add {forged}/32 dev lo")
                            code, out = provider.execute(f"curl -s -m 3 --interface {forged} http://{CIP}/hostname")
                            provider.succeed(f"ip addr del {forged}/32 dev lo")
                            print(f"FINDING {label} ClusterIP from the forged inside source {forged}: rc={code} {out.strip()[:120]!r}")
                    finally:
                        provider.succeed(f"ip route del {CIP}/32 via {UNDERLAY['beta']} dev eth1")

                cluster_ip("X2")
                print("PROBE_X2_OK")

            with subtest("X3: which link kinds take XDP in driver mode"):
                gamma.succeed("ip link add vx0 type veth peer name vx1 && ip link set vx0 up && ip link set vx1 up")
                for link in ["up0", *GAMMA_OUT, "vx0"]:
                    for mode in ("xdpdrv", "xdpgeneric"):
                        gamma.succeed("rm -f /sys/fs/bpf/xdp-pass; bpftool prog load /etc/xdp/pass.o /sys/fs/bpf/xdp-pass type xdp")
                        code, out = gamma.execute(f"bpftool net attach {mode} pinned /sys/fs/bpf/xdp-pass dev {link} 2>&1")
                        shown = gamma.execute(f"bpftool net show dev {link} | grep -A2 '^xdp:' | tail -n +2")[1].strip()
                        gamma.execute(f"bpftool net detach {mode} dev {link}")
                        gamma.succeed("rm -f /sys/fs/bpf/xdp-pass")
                        kind = gamma.succeed(f"ip -d -j link show dev {link} | jq -r '.[0].linkinfo.info_kind // \"none\"'").strip()
                        print(f"FINDING X3 {link} ({kind}) {mode}: rc={code} {out.strip()[:160]!r} attached: {shown!r}")
                offloads(gamma, "up0", "X3 (after the attach and detach)")
                for border in (gamma,):
                    up = seconds_until(border, "vtysh -c 'show bgp vrf edge summary json' | jq -e '[.ipv4Unicast.peers[], .ipv6Unicast.peers[]] | all(.state == \"Established\")'", limit=120)
                    print(f"FINDING X3 gamma's edge sessions after the attaches: up after {up} s")
                print("PROBE_X3_OK")

            with subtest("X4: a prototype border guard in XDP on the holder's uplink"):
                offloads(alpha, "up0", "X4 before")
                alpha.succeed("bpftool prog load /etc/xdp/guard.o /sys/fs/bpf/xdp-guard type xdp && bpftool net attach xdpdrv pinned /sys/fs/bpf/xdp-guard dev up0")
                offloads(alpha, "up0", "X4 with the guard")
                up = seconds_until(alpha, f"test $(ip -j route show vrf edge {V4} | jq '.[0].nexthops | length') -ge 2", limit=120)
                print(f"FINDING X4 alpha's two paths back after the attach: {up} s")
                MAP = alpha.succeed("bpftool -j prog show pinned /sys/fs/bpf/xdp-guard | jq -r '.map_ids[0]'").strip()

                def guard_counts():
                    raw = json.loads(alpha.succeed(f"bpftool -j map dump id {MAP}"))
                    counts = []
                    for entry in raw:
                        values = entry.get("formatted", entry).get("values", [])
                        counts.append(sum(v.get("value", 0) for v in values if isinstance(v.get("value"), int)))
                    return counts

                nft_before = drops(alpha, "inet edge", "border guard")
                xdp_before = guard_counts()
                pod4 = alpha.succeed(f"{KUBECTL} get pods -l app=web --field-selector spec.nodeName=beta -o jsonpath='{{.items[0].status.podIP}}'").strip()
                for source in (pod4, "192.168.77.2", "10.250.9.9"):
                    provider.succeed(f"ip addr add {source}/32 dev lo")
                    provider.execute(f"for i in 1 2 3; do curl -s -m 2 -o /dev/null --interface {source} {URL4}/hostname; done")
                    provider.succeed(f"ip addr del {source}/32 dev lo")
                xdp_after = guard_counts()
                nft_after = drops(alpha, "inet edge", "border guard")
                print(f"FINDING X4 forged inside sources: XDP counters (dropped, passed, other) {xdp_before} -> {xdp_after}; nft border guard {nft_before} -> {nft_after}")
                spread("X4 with the XDP guard")
                print(f"FINDING X4 XDP counters after the real clients: {guard_counts()}")
                alpha.succeed("bpftool net detach xdpdrv dev up0 && rm -f /sys/fs/bpf/xdp-guard")
                seconds_until(alpha, f"test $(ip -j route show vrf edge {V4} | jq '.[0].nexthops | length') -ge 2", limit=120)
                print("PROBE_X4_OK")

            with subtest("X5: Cilium bpf-lb-acceleration native"):
                acceleration("native")
                ready = agents_ready(240)
                print(f"FINDING X5 native: both agents ready after {ready} s (None: never in 240 s)")
                agent_logs("X5")
                for machine in (alpha, beta):
                    xdp_links(machine, "X5")
                spread("X5 (agents restarting)")
                print("PROBE_X5_OK")

            with subtest("X6: Cilium bpf-lb-acceleration best-effort"):
                acceleration("best-effort")
                ready = agents_ready(420)
                print(f"FINDING X6 best-effort: both agents ready after {ready} s")
                agent_logs("X6")
                status("X6")
                for machine in (alpha, beta):
                    xdp_links(machine, "X6")
                offloads(beta, "eth1", "X6")
                xdp_runs(beta, "X6 before the edge requests")
                xdp_runs(alpha, "X6 before the edge requests")
                spread("X6")
                xdp_runs(beta, "X6 after the edge requests")
                xdp_runs(alpha, "X6 after the edge requests")
                beta.execute("mountpoint -q /sys/kernel/tracing || mount -t tracefs nodev /sys/kernel/tracing; cd /sys/kernel/tracing && echo 1 > events/xdp/xdp_redirect_err/enable && echo 1 > events/xdp/xdp_exception/enable && echo > trace")
                cluster_ip("X6")
                observe("X6 beta: XDP redirect errors and exceptions during the ClusterIP round", beta,
                    "cd /sys/kernel/tracing && grep -cE 'xdp_redirect_err|xdp_exception' trace; grep -E 'xdp_redirect_err|xdp_exception' trace | tail -4")
                xdp_runs(beta, "X6 after the ClusterIP round")
                observe("X6 beta: Cilium's drop and forward counters", alpha,
                    f"{KUBECTL} -n kube-system exec {cilium_pod('beta')} -c cilium-agent -- cilium-dbg bpf metrics list | grep -viE ' 0 +0 *$' | head -40")
                print("PROBE_X6_OK")

            with subtest("X7: Cilium bpf-lb-acceleration testing-only (generic XDP)"):
                acceleration("testing-only")
                ready = agents_ready(420)
                print(f"FINDING X7 testing-only: both agents ready after {ready} s")
                agent_logs("X7")
                status("X7")
                for machine in (alpha, beta):
                    xdp_links(machine, "X7")
                spread("X7")
                xdp_runs(beta, "X7 after the edge requests")
                cluster_ip("X7")
                print("PROBE_X7_OK")

            with subtest("X8: back to disabled"):
                acceleration("disabled")
                ready = agents_ready(420)
                print(f"FINDING X8 disabled: both agents ready after {ready} s")
                status("X8")
                for machine in (alpha, beta):
                    xdp_links(machine, "X8")
                offloads(beta, "eth1", "X8")
                spread("X8")
                cluster_ip("X8")
                print("PROBE_X8_OK")

            # Run 2: what native really does, and what best-effort picks
            with subtest("X9: native, watched for three minutes"):
                def node_view(label):
                    for machine in (alpha, beta):
                        observe(f"{label} {machine.name}: Cilium's own XDP header", machine,
                            "grep -rhs -E 'XDP (devices|mode)' /var/run/cilium/state 2>/dev/null | sort | uniq -c")
                        observe(f"{label} {machine.name}: the agent's XDP lines (crictl)", machine,
                            "id=$(k3s crictl ps -a --name cilium-agent -q | head -1); echo container $id; k3s crictl logs $id 2>&1 | grep -iE 'xdp|fatal' | cut -c1-500 | tail -20")
                        observe(f"{label} {machine.name}: links with XDP", machine, "ip -d link show | grep -E 'prog/xdp' -B3 | grep -E '^[0-9]+:|prog/xdp'")

                acceleration("native")
                for step in range(9):
                    time.sleep(20)
                    observe(f"X9 native +{(step + 1) * 20} s: agents", alpha, f"{KUBECTL} -n kube-system get pods -l k8s-app=cilium -o wide --no-headers")
                status("X9")
                node_view("X9")
                spread("X9 (agents in native)")
                print("PROBE_X9_OK")

            with subtest("X10: best-effort, the devices it picks, the destination guard and the pod guard"):
                acceleration("best-effort")
                ready = agents_ready(420)
                print(f"FINDING X10 best-effort: both agents ready after {ready} s")
                status("X10")
                node_view("X10")
                alpha.succeed(
                    f"{KUBECTL} run plain --image=${fixtures.httpbinImageRef} --restart=Never --overrides='{{\"spec\":{{\"nodeName\":\"beta\"}}}}'"
                    f" && {KUBECTL} wait --for=condition=Ready pod/plain --timeout=300s"
                    f" && {KUBECTL} expose pod plain --name cip-plain --port 80 --target-port 8080"
                )
                PLAIN = alpha.succeed(f"{KUBECTL} get svc cip-plain -o jsonpath='{{.spec.clusterIP}}'").strip()
                for mode in ("best-effort", "disabled"):
                    if mode == "disabled":
                        acceleration("disabled")
                        print(f"FINDING X10 disabled: agents ready after {agents_ready(420)} s")
                    provider.succeed(f"ip route replace {PLAIN}/32 via {UNDERLAY['beta']} dev eth1 && ip route replace {CIP}/32 via {UNDERLAY['beta']} dev eth1")
                    plain = [provider.execute(f"curl -s -m 3 -o /dev/null -w '%{{http_code}}' --interface {C4} http://{PLAIN}/hostname")[1].strip() for _ in range(10)]
                    web = by_node(requests(f"http://{CIP}", 20, C4))
                    provider.succeed(f"ip route del {PLAIN}/32 via {UNDERLAY['beta']} dev eth1 && ip route del {CIP}/32 via {UNDERLAY['beta']} dev eth1")
                    print(f"FINDING X10 {mode}: an unlabelled pod's ClusterIP from the outside through beta's uplink: {plain}")
                    print(f"FINDING X10 {mode}: the labelled web ClusterIP from the outside: {web}")
                print("PROBE_X10_OK")

        # a probe judges nothing: the base phases' facts are printed, then dropped
        for item in _SUITE_FACTS:
            print(f"FINDING base fact: {item}")
        _SUITE_VERDICTS.clear()
        _SUITE_CONTROLS.clear()
        _SUITE_FACTS.clear()
        print("PROBE_XDP_OK")
      '';
  }
