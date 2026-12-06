# Probe 1206 (2026-12-06): facts for the next round

Throwaway suites `probe-1206` (k3s) and `probe-1206-rke2`, branch
`probes-2026-12-06`, never merged. Raw FINDING lines: `run-1-*.txt` to
`run-4-k3s.txt` beside this file. Cilium 1.20.5, k3s/rke2 1.37.1,
kernel 6.18.59, netkit, BPF host routing, `enable-bpf-tproxy: false`.

Runs:
- 1: k3s + rke2. P1, P5–P7 valid; P2–P4 lost to a `timeout KUBECONFIG=…` bug.
- 2: k3s + rke2. P1–P5, kubelet and API binds.
- 3: k3s. L7 diagnosis; stopped when flushing `nixos-fw rpfilter` kept its drop policy.
- 4: k3s. Mark exemptions, Hubble L7 flows, bandwidth with L7.

## Cilium's L7 proxy as shipped (P1)

- `enable-l7-proxy: true`, `external-envoy-proxy: true`: Envoy runs as
  the `cilium-envoy` DaemonSet. `tofqdns-dns-reject-response-code: refused`.
- Envoy listens on 9964 (metrics, `0.0.0.0` and `::`) and 9878 (loopback).

## L7 rules on netkit (P4, P8)

- Cilium writes its proxy rules with the iptables tools (nft backend).
  In the kernel they are nftables tables (`ip mangle`, `ip6 mangle`, …)
  with native expressions: `socket transparent 1`, `tproxy to :<port>`,
  `meta mark set 0x200`. No legacy x_tables ruleset.
- As rendered, every connection an L7 rule selects times out: HTTP
  rules (ingress, egress), DNS rules, both families, same node and
  across nodes. Plain L3/L4 works. The `tproxy` rules count the packets
  (run 3: HTTP 24, DNS 8), so the redirect happens and a later drop
  stops them.
- Exempting Cilium's proxy marks in `inet nixos-fw rpfilter`
  (`meta mark and 0xf00 == { 0x200, 0xa00, 0xb00 } accept`) is not
  enough alone (L1: still all time out; the rule counts packets).
- Adding `meta mark and 0xf00 == 0x200 accept` in `inet nixos-fw input`
  makes L7 work (L2):
  - HTTP rule `GET /ok` from the client: `/ok` 200; `/deny` refused
    (Hubble records `code 403`); both families, same node and across nodes;
  - DNS rule `matchName web.default.svc.cluster.local`: the name
    resolves; `kubernetes.default…` is refused.
- Cause: a redirected packet carries mark 0x200, routes by
  `fwmark 0x200/0xf00 lookup 2004` (`local default dev lo`), and enters
  the input hook with the pod's destination port. NixOS's rpfilter
  (`fib saddr . mark … oif exists`, a local route gives no oif) and the
  input chain's drop policy both drop it. A packet from the wire carries
  no skb mark; only Cilium's BPF sets it.
- Cilium refuses BPF TPROXY with netkit (`pkg/datapath/connector/config.go`,
  cilium#39892) and refuses L7 without `install-iptables-rules` or BPF
  TPROXY (`daemon/cmd/daemon_main.go`). With netkit the netfilter TPROXY
  path is the only one.

## Bandwidth limits (P3, P8)

Pod `bw` with `egress-bandwidth` and `ingress-bandwidth` 10M; 12 MiB:

| bw's policy | bw serves (bw egress) | bw downloads (bw ingress) |
|---|---|---|
| none | 10.7 s (limited) | 9.4 s (limited) |
| egress DNS rule | 10.7 s (limited) | 9.6 s (limited) |
| egress HTTP rule (to web) | 10.6 s (limited) | 9.4 s (limited, through Envoy) |
| ingress HTTP rule | **0.37 s (not limited)** | 9.4 s (limited) |
| control, no limit | 0.42 s | |

An egress DNS or HTTP rule kept both limits in this run. An ingress L7
rule removed the pod's egress limit for the traffic Envoy answers.

## Hubble (P2, P8)

- The chart (1.20.5) renders with `hubble.tls.auto.enabled=false` and
  `existingSecret` for the server and the Relay client: no keys in the
  manifest. Server certificate SAN `*.<cluster-name>.hubble-grpc.cilium.io`.
- The agent listens on `*:4244` (peer service) and `*:9965` (metrics).
- Relay crash-loops as rendered: the node firewall drops a pod's
  connection to a node's 4244. With 4244 accepted on the nodes a fresh
  Relay is ready in 12.6 s and lists both nodes.
- The UI answers 200 on its ClusterIP; the backend talks to Relay
  without TLS.
- Metrics on 9965 answer in both families (30 `hubble_` series at once).
- An L7 flow appears in Hubble with the HTTP code. With
  `hubble-redact-http-urlquery` the URL carries no query value.
- From the monitoring host: 9962 answers (a row exists); 4244, 9963,
  9964, 9965 do not (no row).

## Tier B: the monitoring host's metrics certificate (P5)

A client certificate `O=clan-monitoring, CN=clan-monitoring` signed by
`<data-dir>/server/tls/client-ca`, a ClusterRole with `nodes/metrics`
get and `nonResourceURLs: /metrics` get:

- kubelet over the fabric, IPv4 and IPv6: `/metrics`, `/metrics/cadvisor`,
  `/metrics/resource`, `/metrics/probes` 200; `/pods`, `/stats/summary` 403;
  1863 `container_` series from cAdvisor.
- The kubelet caches a denial: right after the binding it still says 403
  (run 1); 45 s later 200 (run 2).
- API server: `/metrics` and `/livez` 200; `/api/v1/pods`, `secrets`,
  `nodes` 403.
- TLS verifies against `<data-dir>/server/tls/server-ca.crt` for both.
  The kubelet's serving certificate (issuer `<distro>-server-ca`) carries
  the fabric IPv4 and IPv6 addresses.
- From the monitoring host both are closed today (no row).

## Listeners (P6, run 1)

Wildcard on cluster nodes: kubelet 10250, Cilium 9962, 9963 (operator),
9964 (Envoy), 4244, 9965, a NodePort reservation by cilium-agent
(31734 / 32737), BGP 179, LLMNR 5355 (systemd-resolved). k3s 6443 (its
supervisor); rke2 6443 (kube-apiserver) and 9345 (supervisor).
Fabric only: node exporter 9100, Cilium health 4240, 9443.
Loopback: etcd 2381/2382, controller-manager 10257, scheduler 10259,
kubelet healthz 10248, containerd 10010, HAProxy fronts, FRR vty ports.
etcd: 2379 and 2380 on loopback and the fabric IPv4 (no IPv6).
Monitoring host: Alertmanager's cluster port 9094 (TCP and UDP) on all
addresses; the rest on the fabric loopback.

## Binds (P7)

- etcd: `etcd-arg` `listen-metrics-urls` and `listen-client-urls` with
  loopback plus the fabric IPv4 and IPv6 work on k3s and rke2 (metrics
  answer over both families: 835 / 800 `etcd_` series).
- k3s `kube-apiserver-arg bind-address=<fabric4>` moves k3s's internal
  API port 6444 off loopback and breaks the server (run 1).
- k3s's own `bind-address: <fabric4>` gives 6443 on `127.0.0.1`, `::1`
  and the fabric IPv4 (no fabric IPv6); kubelet proxying failed right
  after (502 to beta's kubelet, see next point).
- rke2 `kube-apiserver-arg bind-address=<fabric4>` binds only the fabric
  IPv4; the local kubeconfig (`https://127.0.0.1:6443`) is refused and
  the server does not recover (run 2).
- `kubelet-arg address=<fabric4>` on an agent: no 10250 listener seen
  right after the restart and exec to a pod on it failed (502). Not
  settled: the check ran before the kubelet was back.

## NixOS exporters (eval)

`services.prometheus.exporters.frr` (9342, reads FRR's socket through the
`frrvty` group), `.wireguard` (9586, `CAP_NET_ADMIN`), `.systemd` (9558).

## Round 2 (runs 5–8, part B)

Runs: 5 (k3s, P9), 6 (k3s, P10 forged mark), 7–8 (k3s, P11 MTU; run 7's
`-M do` pings used busybox ping and are void), B (`probe-mesh-hubble`:
the k3s-clustermesh suite plus Hubble).

### The exact proxy-mark exemption (P9)

- One rule in each of `inet nixos-fw rpfilter` and `input` is enough:
  `meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept`.
  HTTP rule (`/ok` 200, `/deny` refused) and DNS rule (allowed name
  resolves, other refused), both families, same node and across nodes.
- Logged proxy-marked packets (prerouting/input): marks `0x…0200` only
  (the port in the upper bits); `0xa00`/`0xb00` never seen. Ingress
  redirects arrive on the fabric link (`rf…`) for a remote client and on
  `lxc…` for a local one; DNS redirects on `lxc…`. A rule limited to pod
  links would miss the cross-node case.

### A forged mark (P10)

- Pod Security `baseline` (the cluster default) refuses `NET_ADMIN`.
- In a namespace labelled `pod-security.kubernetes.io/enforce=privileged`
  a pod with `NET_ADMIN` marks all its packets `0x200` in its own netns.
  The host sees `MARK=0x…0f01` (Cilium's own) on the same node and no
  mark across nodes. Kubelet 10250 and 9963 stay closed with no
  exemption, the narrow one and the broad one.

### Availability and resources (P9)

- DNS (DNS rule) while the Cilium agent on the client's node restarts:
  2 of 275 lookups (0.2 s apart) failed.
- HTTP (HTTP rule) while Envoy on the server's node restarts: 0 of 277
  short requests failed.
- RSS: cilium-agent 284–300 MB, cilium-envoy 47–51 MB (unchanged after
  2000 L7 requests), cilium-operator 104–113 MB, hubble-relay 42 MB.

### Hubble metrics (P9)

- With `source_ip`/`destination_ip` in `httpV2`: 370 series, 64
  `hubble_http*`. Workload labels only: 277 and 15 (two clients).

### Tier A exporters (P9, on a fabric spine)

- `prometheus-frr-exporter` (1.10.0): 98 series, BGP and BFD peers; its
  `ospf` collector logs an error each scrape (no ospfd).
- `prometheus-wireguard-exporter` (3.6.6): handshakes per peer; labels
  carry the peer public key and allowed IPs.
- `prometheus-systemd-exporter` (0.7.0): 2578 series unfiltered.

### Kubelet address (P9)

- `kubelet-arg address=<fabric4>`: 10250 back after 29.8 s on the
  fabric IPv4 only (no IPv6, no loopback); `kubectl exec` to a pod on
  that node then failed.

### Mesh-wide Hubble with one CA (part B)

- Without a row for 4244 neither cluster's Relay starts.
- With 4244 accepted on every node, each cluster's Relay lists all four
  nodes (`k3s-a/alpha`, `k3s-a/beta`, `k3s-b/gamma`, `k3s-b/delta`):
  the peer service announces the other cluster's nodes through
  ClusterMesh; Relay dials their fabric addresses with TLS.
- Sources seen on 4244: the Relay pods' own addresses from both
  clusters' pod ranges, over `lxc…` (same node) and fabric links.
- Cluster A's Relay returned flows of both clusters (1395 `k3s-a`,
  621 `k3s-b`); the UI answers 200.

### Full-size pod packets over WireGuard (P11, cilium#49915)

- Pod MTU 1404, WireGuard links 1420, `cilium_host` 1404.
- `ping -M do` from a pod on beta to a pod on alpha: every size up to
  1404 passes, IPv4 and IPv6; 1405 is refused. 12 MiB TCP in 0.34 s.
  The bug (drops from the device MTU − 10) does not hit this MTU plan.
