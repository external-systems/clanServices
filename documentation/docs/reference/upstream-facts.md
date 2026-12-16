# Verified upstream facts

Upstream behaviour that the specs depend on. Each fact was verified by
a probe or a VM suite; the place is named where it is known. Agents:
read the section of a component before changing code that touches it.

## Versions these facts hold for

The pins of today. `checks.version-gate` compares this table with the
packages the services run: a bump fails the check until someone reads
that component's facts again and writes the new version here. A fact
that names an older version was verified on that version.

| Component | Version |
| --- | --- |
| Linux | 6.18.66 |
| IfState | 2.5.4 |
| dhcpcd | 10.5.3 |
| FRR | 10.7.1 |
| nftables | 1.1.7 |
| Jool | 4.1.15 |
| Cilium | 1.20.5 |
| k3s | 1.36.7+k3s1 |
| rke2 | 1.36.7+rke2r1 |
| CoreDNS | 1.15.0 |
| CoreRAD | 1.4.0 |
| kea | 3.2.1 |
| HAProxy | 3.4.9 |
| iwd | 3.12 |
| NetworkManager | 1.58.1 |
| Headscale | 0.29.8 |
| Tailscale | 1.104.7 |
| attic | 0-unstable-2026-07-06 |

## Facts from the suites

- Headscale 0.29.8 takes a node's tags from its pre-auth key only: a
  join with a key (tagged or not) and `--advertise-tags` is refused
  ("requested tags [...] are invalid or not permitted",
  `hscontrol/state/state.go`; suite `attic`, 2026-12-16). A tagged node
  belongs to no user, so `<user>@` in a policy rule does not match it
  (AT03, AT04). An ephemeral node is deleted when it logs out (AT10).
- attic (0-unstable-2026-07-06) takes a client keypair at cache creation
  and on configure (`KeypairConfig::Keypair`, the Nix secret key format
  of `nix-store --generate-binary-cache-key`), so a cache's signing key
  can be a clan var (AT08). `atticadm make-token` needs only the token
  secret in the environment and a config with `database`, `storage` and
  `chunking` that it never opens. An anonymous pull of a private cache
  answers 401 (AT07).

- IfState 2.5.1 deletes every named network namespace it does not
  know, including the CNI's `cni-<uuid>` pod namespaces; the `cilium`
  registry owner claims `^cni-`. An address declared with a `scope`
  that the kernel does not keep (any IPv6 address) is deleted and
  re-added on every apply. `ifstatecli check` pads its columns, so a
  long object name leaves one space before its operation
  (`k3s-data-plane-netif`, 2026-11-17).
- IfState 2.5.1: `ifstatecli apply` fully reconciles declared objects;
  `ifstatecli check` is the dry run. Runtime `!include` keeps secrets out
  of the store. `KillMode=process` preserves hook daemons; global
  forwarding uses `sysctl_conf`. Package metadata is authoritative even
  though upstream 2.5.1 prints `ifstatecli 2.5.0`.
- Cilium 1.20: native routing delegates non-local pod traffic to the
  kernel FIB; off-L2 nodes therefore need FRR-distributed pod-pool routes.
  Multi-pool uses `CiliumPodIPPool` advertisements. ClusterMesh requires
  the same datapath, non-overlapping pod CIDRs, node connectivity, and
  native-routing CIDRs covering all meshed pods. Cilium has no BFD.
  LB IPAM allocates; delivery is separate. Node IPAM advertises node IPs
  for classless LoadBalancer Services; its ETP-Local EndpointSlice caveat
  affects only Cilium's own Gateway/Ingress (dummy Endpoints), which stay
  disabled (D1/D41). The chart ships no `crds/` dir.
- Cilium 1.20 metrics: `prometheus.enabled` adds `prometheus-serve-addr`
  (`:9962`), `controller-group-metrics`, the `prometheus.io` pod
  annotations and the agent's port; no Service and no `ServiceMonitor`
  unless `serviceMonitor.enabled`. The operator (9963) and Envoy (9964)
  serve metrics by default. All are host-network ports. With three
  nodes an agent exposes about 1,800 series, Envoy about 1,900, the
  leading operator about 1,000 (probe run V, 2026-12-03).
- FRR 10.7: one integrated `services.frr.config`; Zebra installs routes;
  eBGP ECMP needs `maximum-paths` and often multipath-relax; Cilium's
  loopback next hop needs reserved-range/martian handling and rewrite;
  FRR-FRR paths can use BFD. WireGuard ECMP requires one peer per
  interface and multiple interfaces, never overlapping peers on one
  interface. FRR 10.7.1 reload starts newly enabled daemons without
  restarting bgpd (probe-verified 2026-10-24).
- WireGuard (Linux 6.18): a packet that arrives from a peer with a
  source outside that peer's `allowed-ips` is dropped silently and
  counted only as an rx error of the interface (`ip -s link`); tcpdump
  on the interface never sees it. So an outside source crosses exactly
  the links whose ACL is 0/0. No routed-fabric link has one (D77). The
  only such link is the backend's end of an `edge` tunnel (`ei-*`): a
  client's address arrives there, and Cilium and the source filter judge
  it (DP-F26, DP-S1). The border's end of the same tunnel allows the
  backend's tunnel address and the entry ranges only, and counts any
  other source as an rx error (the WireGuard fact: `routed-fabric-transit`
  probe, round 60, 2026-11-26; T06).
- FRR 10.7.1 on NixOS: when `frr.conf` has a line vtysh rejects,
  `frrinit.sh reload` (the unit's `ExecReload`) logs
  "vtysh failed to process new configuration" and still exits 0. systemd
  logs "Reloaded FRRouting" and `switch-to-configuration` exits 0. FRR
  keeps the running config, bgpd and every session. A broken FRR config
  deploys green; only the journal shows it. nixpkgs has no build-time
  check (`k3s-v6only` (its FRR failure phases), `FRR_BAD_RELOAD_OK`); this repo adds one
  (`lib/frr-check.nix`).
- FRR 10.7.1: `vtysh --config_dir DIR --dryrun --inputfile FILE` runs
  in the Nix sandbox and exits non-zero on a line it rejects (2 for an
  unknown command, 4 for an incomplete one). It checks syntax only: a
  neighbor command for an undefined peer exits 0 (`checks.frr-conf`).
- FRR 10.7.1: bgpd aborts with `bgp_fsm.c:541: bgp_connect_timer():
  assertion (!connection->t_read) failed` when a neighbor's
  ConnectRetry timer expires while its DelayOpen timer runs. With
  `timers connect 5` beside `timers delayopen 5` both end together:
  seen in suite logs since 2026-11-18 (`rke2-clustermesh`,
  `netif-modes`, `k3s-clat`), about one boot in some dozens. watchfrr
  starts bgpd again, so most suites passed. This repo renders
  `timers connect 10` on every neighbor with DelayOpen. That guard is
  refuted: 9 aborts in 13 link cuts of 11 to 25 s, 0 without
  DelayOpen (`specs/evidence/2026-12-01/run-r.md`). The cause, in our
  reading of `bgp_fsm.c`: a TCP connect that completes with DelayOpen
  arms reads but leaves ConnectRetry running (RFC 4271 §8.2.2 says
  stop it). Still on FRR `master` on 2026-12-02. A draft upstream
  report, not filed: `specs/upstream-reports/frr-bgpd-delayopen-abort.md`.
- FRR 10.7.1 graceful restart: with `bgp graceful-restart` on both
  ends, a peer keeps the routes of a bgpd that was killed
  (`k3s-v6only` (its FRR failure phases)); with `neighbor … bfd
  check-control-plane-failure` a peer whose machine died is dropped
  when BFD fails, not after the restart time (`FRR_DEAD_NODE_OK`).
- FRR 10.7.1 graceful restart is reliable for bgpd alone. `systemctl
  restart frr` stops bfdd with bgpd, and with
  `check-control-plane-failure` the outcome at the peer is a race: in
  one run the leaf dropped the node's routes at once (0.0 s), as for a
  dead node; in the next it kept them stale for over 60 s. Every
  session and route comes back after the restart either way
  (`k3s-v6only` (its FRR failure phases), `FRR_FULL_RESTART_OK`). A
  switch to a generation with a changed valid `frr.conf` reloads FRR
  (nixpkgs `reloadIfChanged`): the bgpd PID and every session stay
  (`FRR_DEPLOY_RELOADS_OK`).
- FRR 10.7.1: watchfrr restarts a bgpd killed by SIGKILL; every
  session comes back without action (`k3s-v6only` (its FRR failure phases),
  `FRR_BGPD_CRASH_OK`).
- The bundle (D40, D43): `kubectl apply --server-side` with one field
  manager avoids CSA→SSA field-ownership friction, and an apply of an
  unchanged object writes nothing (the writer's repair timer relies on
  it); `cilium install` (CLI) auto-detects hidden values and skews cert
  generation — rejected as the bootstrap mechanism. (The former GitOps
  handoff is gone: D43.)
- dhcpcd 10.3.2: a DHCPv6 address socket is closed before it leaves the
  event loop (`ipv6_freeaddr`), so after a carrier change DHCPv4 or
  DHCPv6 does not recover (`eloop_event_add: No such file or directory`;
  upstream issue 596, fixed in 10.5.0). org-pkgs `overlays.ifstate`
  has upstream 10.5.2 as `pkgs.dhcpcd_latest`, which netif's dhcpcd
  units run; `pkgs.dhcpcd` stays 10.3.2 with the two fix commits,
  because 10.5 does not start under the stock NixOS `dhcpcd.service`
  (nixpkgs PR 562813). dhcpcd sets `addr_gen_mode` to 1 on
  every link it runs IPv6 on, `noipv6rs` or not; `ipv4only` avoids it.
  A broken networking package is fixed in pkgs, never here: the
  upstream release first, a patch second (`specs/netif.md` N30).
- dhcpcd does not remove an address it found already on the link when
  it exits; netif's unit flushes dynamic IPv4 addresses after every
  stop (`specs/netif.md` N31). A unit file's `WantedBy=<device>` did
  not start a service in the VM; udev `SYSTEMD_WANTS` does.
- systemd 262 and `switch-to-configuration`: a unit restarted for its
  `restartTriggers` (`netif-guard.service`) can start before the
  oneshot `ifstate.service` that a switch also starts; `After=` orders
  only jobs that are queued together. netif's guard therefore names the
  configuration each apply is of (`/run/netif-guard/applying`) and
  judges nothing else (`netif-guard`, round G11). A oneshot whose
  `ExecStart` fails skips `ExecStartPost` and runs `ExecStopPost` with
  `SERVICE_RESULT` other than `success` (`NETIF_GUARD_FAILED_APPLY_OK`).
  A start or restart of a unit that `Wants=` a oneshot without
  `RemainAfterExit` starts that oneshot again: a plain restart of a netif
  dhcpcd unit runs a new IfState apply; `systemctl restart
  --job-mode=ignore-requirements` does not (`netif-dhcp`,
  `NETIF_DHCP_GUARD_KEPT_OK`).
- IfState 2.5.1 `ifstatecli apply` runs `mount` for a configuration
  with a network namespace (`FileNotFoundError: 'mount'` without it);
  the NixOS unit puts `/run/wrappers` on its path, and netif's guard
  carries util-linux for its rollback (`netif-v6only`,
  `NETIF_V6ONLY_GUARD_OK`).
- IfState 2.5.1 ignores routes of `proto dhcp` (16) and `proto ra` (9)
  and dynamic addresses by default. `ifstatecli check` prints `ok`,
  `= <value>` or `orphan` for unchanged objects and exits 0 either
  way; tests use `tests/ifstate-noop.nix`.
- A test node that sends RAs must forward IPv6, or Linux hosts drop it
  as default router seconds after first use (`specs/netif.md` §7).
- nftables 1.1.6 (verified on that version; the pin is 1.1.7): a named set with `flags interval` refuses two
  elements that overlap (an address inside a prefix) with
  `conflicting intervals specified`; with `auto-merge` they load as one
  interval, and an anonymous set merges them by itself. A dynamic set
  takes `ip6 saddr & ffff:ffff:ffff:ffff::` as its key in `update`
  and in a lookup (`nft -c` in a user namespace, 2026-11-26;
  `nat-gateway` loads the rules, specs/gateway.md §17).
- Jool 4.1.15: `jool pool4 display --csv --no-headers` prints
  `Mark,Protocol,Address,Min port,Max port,Iterations,Iterations fixed`,
  one line per range; `jool bib display --csv --no-headers` one line per
  held transport address, so its line count is the ports in use; `jool
  stats display --all --csv` has `JSTAT_BIB_ENTRIES` and
  `JSTAT_SESSIONS` (`nat-gateway`, `NAT_GATEWAY_POOL4_OK`).
- k3s and RKE2 embedded etcd: by default the metrics port 2381 listens
  on loopback only; a peer that dials a server's node address on 2381
  gets "connection refused" while the server runs. clanServices binds it
  to loopback and the node's fabric addresses too (`etcd-arg
  listen-metrics-urls`, D97; probe 1206 P7). A k3s or RKE2 agent writes
  no kubeconfig of its own (`/etc/rancher/<distro>/<distro>.yaml` exists on
  servers only). Suites `<distro>-ha` and `<distro>-clustermesh-selective`,
  round G11.
- `nix fmt` is org-pkgs treefmt (alejandra and the org linters; see rule 2).
- rke2 v1.37.1: CA files written into the TLS directory of a running
  server (`/var/lib/rancher/rke2/server/tls`) change nothing at once: old
  client certificates keep working, the node stays Ready and HAProxy keeps
  the backend UP for minutes. The next start is fatal and crash-loops:
  "… newer than datastore and could cause a cluster outage. Remove the
  file(s) from disk and restart to be recreated from datastore." The
  datastore holds the CA set; rotation goes through
  `rke2 certificate rotate-ca` (probe `rke2-probe-pki-sync`, 2026-11-26;
  the assertion now lives in `rke2-single`).
- kubectl 1.36: `kubectl get -o json` leaves out `metadata.managedFields`
  unless `--show-managed-fields` is given, so a filter on the field
  manager sees nothing without it. The bootstrap prune (D40) passes it
  (`k3s-single`, 2026-11-26).

## Probe XDP of 2026-12-07

Throwaway suite `probe-xdp` (k3s-edge topology), branch
`probes-2026-12-07-xdp`. Evidence: `specs/evidence/2026-12-07/probe-xdp.md`,
runs 1 and 2. Cilium 1.20.5 (source read at `v1.20.5`), k3s 1.37.1,
Linux 6.18.59, netkit, KPR in SNAT mode, Maglev. Decision D99.

### Cilium 1.20.5: XDP acceleration

- `loadBalancer.acceleration` (`bpf-lb-acceleration`) attaches
  `cil_xdp_entry` to every link in `devices`. Cilium skips only its own
  `cilium_wg0`. `native` must attach everywhere: a link that refuses
  makes the agent fatal (`Failed to compile XDP program … operation not
  supported` on an `ei-*` WireGuard link; CrashLoopBackOff on every node,
  X9). An agent reports Ready before its loader fails (X5).
- `best-effort` skips the links that refuse; `testing-only` is generic
  XDP. In the probe `best-effort` attached to beta's virtio uplink only;
  alpha's `ei-self` veth stayed bare, though a veth takes driver XDP
  (X3, X6; reason not traced).
- In XDP an `externalTrafficPolicy: Local` Service is handed to tc
  untouched (`lb_punt_etp_local()`, `bpf/lib/lb.h`); only the
  source-range check and the wildcard drop run first. Edge ECMP was
  unchanged in every mode (X5 to X8).
- For eTP=Cluster (a ClusterIP with `bpf-lb-external-clusterip`) XDP
  translates the destination to the pod's address and passes a local
  backend up (XDP_PASS). The tcx destination guard then sees a pod
  address, not a Service address: an outsider was served through a
  Cilium-device uplink (X6: 7 of 20, X10: 10 of 20; XDP off: 0 of 20).
  The source deny sets and the pod guard still held (a forged pod
  source and an unlabelled pod: refused).
- A remote backend's packet is redirected to the route's link, here a
  WireGuard fabric link: `xdp_redirect_err … err=-95` and the request is
  lost (X6: 42 errors in one round).

### Linux 6.18: XDP by link kind

- Driver-mode XDP: virtio_net and veth attach; WireGuard and dummy
  refuse ("Underlying driver does not support XDP in native mode").
  Every kind takes generic XDP (X3).
- An XDP program of our own on a border's uplink (no Cilium device)
  dropped forged inside sources ahead of the nftables border guard (it
  counted 0) and left the VRF's ECMP and the client's address as they
  were (X4). XDP cannot forward into a WireGuard link (no XDP transmit).
- Cilium's driver table lists `igb` and `virtio_net` with native XDP;
  `r8169` is not listed (doc check).

## Probe round of 2026-12-06 (probe 1206)

Throwaway suites `probe-1206` (k3s), `probe-1206-rke2` and
`probe-mesh-hubble`. Evidence: `specs/evidence/2026-12-06/probe-1206.md`
(branch `probes-2026-12-06`), runs 1 to 8 and part B. Cilium 1.20.5,
k3s and rke2 1.37.1, Linux 6.18.59, netkit, BPF host routing,
`enable-bpf-tproxy: false`.

### Cilium 1.20.5: the L7 proxy on netkit

- Cilium refuses BPF TPROXY with netkit (cilium#39892) and refuses L7
  without `install-iptables-rules` or BPF TPROXY. With netkit the
  netfilter TPROXY path is the only L7 path (P4).
- Cilium writes its proxy rules with the iptables tools (nft backend).
  In the kernel they are nftables tables (`ip mangle`, `ip6 mangle`, …)
  with native expressions: `socket transparent 1`, `tproxy to :<port>`,
  `meta mark set 0x200`. No legacy x_tables (P4).
- With `enable-l7-proxy: true` and `external-envoy-proxy: true` Envoy
  runs as the `cilium-envoy` DaemonSet. It listens on 9964 (metrics,
  every address) and 9878 (loopback). A DNS rule refuses a name with
  `refused` (P1).
- A redirected packet carries mark `0x200` under mask `0xf00`, routes by
  `fwmark 0x200/0xf00 lookup 2004` (`local default dev lo`) and enters
  the input hook with the pod's destination port. A packet from the
  wire carries no skb mark; only Cilium's BPF sets it (P4, P8).
- On NixOS every connection an L7 rule selects times out: HTTP and DNS
  rules, both families, same node and across nodes. Two drops: the
  rpfilter (`fib saddr . mark … oif exists`; a local route gives no
  oif) and the input chain's drop policy. An exemption in rpfilter
  alone is not enough (run 3, run 4 L1, L2).
- One rule in each of `inet nixos-fw` rpfilter and input is enough:
  `meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept`.
  HTTP and DNS rules then work, both families, same node and across
  nodes (P9).
- Only `0x…0200` marks were seen (the port in the upper bits), never
  `0xa00` or `0xb00`. An ingress redirect arrives on the fabric link
  for a remote client and on `lxc…` for a local one; a DNS redirect on
  `lxc…`. A rule limited to pod links misses the cross-node case (P9).
- A forged mark: a pod with `NET_ADMIN` (only in a `privileged`
  namespace; `baseline` refuses it) that marks all its packets `0x200`
  shows `MARK=0x…0f01` (Cilium's own) on its node and no mark across
  nodes. Kubelet 10250 and 9963 stay closed, with the narrow exemption
  and with a broad one (P10).
- Without `dnsProxy.proxyPort` the DNS proxy takes a port the OS picks
  at each start, so no firewall rule or doc can name it (probe 1206).
  The profile pins 10094.
- Restarts: DNS (DNS rule) while the client node's agent restarts, 2 of
  275 lookups failed; HTTP (HTTP rule) while the server node's Envoy
  restarts, 0 of 277 (P9).
- RSS: cilium-agent 284 to 300 MB, cilium-envoy 47 to 51 MB (unchanged
  after 2000 L7 requests), cilium-operator 104 to 113 MB, hubble-relay
  42 MB (P9).

### Cilium 1.20.5: the bandwidth manager with L7 rules

- A pod with `egress-bandwidth` and `ingress-bandwidth` 10M, 12 MiB
  each way: no policy, an egress DNS rule and an egress HTTP rule all
  keep both limits (about 10 s each).
- An ingress L7 rule removes the pod's egress limit for the traffic
  Envoy answers: 0.37 s, as fast as a pod with no limit. The ingress
  limit holds (P3, P8).

### Cilium 1.20.5: Hubble

- The chart renders with `hubble.tls.auto.enabled=false` and
  `existingSecret` for the server and the Relay client: no keys in the
  manifest. The server certificate SAN is
  `*.<cluster-name>.hubble-grpc.cilium.io` (P2).
- The agent listens on `*:4244` (peer service) and `*:9965` (metrics,
  both families) (P2).
- Relay crash-loops while the node firewall drops a pod's connection
  to a node's 4244. With 4244 accepted a fresh Relay is ready in 12.6 s
  (P2).
- Mesh-wide with one CA per mesh group: the peer service announces the
  other cluster's nodes through ClusterMesh, and Relay dials their
  fabric addresses with TLS. Each cluster's Relay lists all four nodes
  and returns flows of both clusters. Sources on 4244 are the Relay pods
  of both clusters' pod ranges, over `lxc…` and fabric links (part B).
- The UI answers 200 on its ClusterIP; its backend talks to Relay
  without TLS (P2).
- An L7 flow shows the HTTP code. With `hubble-redact-http-urlquery`
  the URL carries no query value (P8).
- `httpV2` metrics: 370 series with `source_ip` and `destination_ip`,
  277 with workload labels only (two clients) (P9).

### Cilium 1.20.5: MTU (cilium#49915)

- Pod MTU 1404, WireGuard links 1420: `ping -M do` from a pod to a pod
  on another node passes every size up to 1404 in both families; 1405
  is refused. The bug (drops from the device MTU − 10) does not hit
  this MTU plan (runs 7, 8).

### k3s and rke2 1.37.1

- etcd: `etcd-arg` `listen-metrics-urls` and `listen-client-urls` with
  loopback plus the fabric IPv4 and IPv6 work on k3s and rke2; metrics
  answer in both families (P7).
- k3s `kube-apiserver-arg bind-address=<fabric4>` moves k3s's internal
  API port 6444 off loopback and breaks the server (run 1).
- k3s's own `bind-address: <fabric4>` gives 6443 on `127.0.0.1`, `::1`
  and the fabric IPv4, not the fabric IPv6 (run 1).
- rke2 `kube-apiserver-arg bind-address=<fabric4>` binds only the
  fabric IPv4; the local kubeconfig (`https://127.0.0.1:6443`) is
  refused and the server does not recover (run 2).
- `kubelet-arg address=<fabric4>`: 10250 comes back after 29.8 s on the
  fabric IPv4 only (no IPv6, no loopback), and `kubectl exec` to a pod
  on that node fails (P9).
- A client certificate of the cluster's client CA with a ClusterRole
  of `nodes/metrics` get and `nonResourceURLs: /metrics` get reads the
  kubelet's `/metrics`, `/metrics/cadvisor`, `/metrics/resource` and
  `/metrics/probes` (200) and the API server's `/metrics`; `/pods`,
  `/stats/summary`, pods, Secrets and nodes are 403. TLS verifies
  against `server-ca.crt`; the kubelet's serving certificate carries
  the fabric IPv4 and IPv6 (P5).
- The kubelet caches a denial: right after the binding it still says
  403; 45 s later it says 200 (runs 1, 2). Wait before a retry counts
  as a failure.
- Listeners on a node: kubelet 10250, Cilium 9962 to 9965 and 4244, a
  NodePort reservation by cilium-agent, BGP 179 on every address;
  etcd 2381 and 2382, controller-manager 10257, scheduler 10259 and
  kubelet healthz 10248 on loopback; etcd 2379 and 2380 on loopback and
  the fabric IPv4 (P6).

### systemd, Prometheus exporters

- systemd-resolved answers LLMNR on UDP and TCP 5355 on every address
  by default (P6). netif turns it off (N55).
- Alertmanager opens its cluster port 9094 (TCP and UDP) on every
  address by default (P6); `--cluster.listen-address=` turns it off.
- `prometheus-frr-exporter` 1.10.0: 98 series, BGP and BFD peers; it
  reads FRR's socket through the `frrvty` group. Its `ospf` collector
  logs an error at every scrape when no ospfd runs (P9).
- `prometheus-wireguard-exporter` 3.6.6: a handshake series per peer;
  labels carry the peer's public key and allowed IPs. It needs
  `CAP_NET_ADMIN` (P9).
- `prometheus-systemd-exporter` 0.7.0: 2578 series unfiltered (P9).

## Probe rounds of 2026-12-01 (round 5) and 2026-12-03 (runs W, X)

Evidence: `specs/evidence/2026-12-01/` (`run-g.md`, `run-h.md`,
`run-r.md`) and `specs/evidence/2026-12-03/` (`run-w.md`, `run-x.md`).

### Linux, nftables

- With `fib_multipath_hash_policy = 1` an ICMP error is hashed on its
  outer addresses and protocol: every error for one destination takes
  one path. Policy 0 hashes an error on the inner addresses (H6).
- A UDP socket bound to every address answers from the address the
  route picks, not from the address it was asked on (H1b).
- `notrack` in an own table at priority raw works beside Cilium's
  iptables rules and a VRF (G2).
- `dup to <address> device <link>` in prerouting copies an ICMP error
  into a WireGuard link of a VRF (H6).

### Cilium 1.20.3 to 1.20.5

- An ICMP "fragmentation needed" for a LoadBalancer address is not
  delivered to the backend pod (G4; issue 34380, open). IPv6 downloads
  complete.
- `enable-ip-masq-agent` needs ConfigMap `ip-masq-agent` mounted at
  `/etc/config`; without the mount the agent exits. The Helm value
  `ipMasqAgent.enabled` adds the mount (run B 4).
- `enable-masquerade-to-route-source` with BPF masquerade is a fatal
  configuration error (run B).
- `static-cnp-path` loads CiliumNetworkPolicy and
  CiliumClusterwideNetworkPolicy files from a directory and watches it.
  A missing directory or an unparsable file at agent start is fatal; a
  bad file written later is only logged (probe 2, run S 7).
- A ClusterIP answers a sender from outside the cluster only with
  `bpf-lb-external-clusterip: true` (run T).

### FRR 10.7.1

- `frr-reload.py --reload <file>` runs `vtysh write` after it applies
  any file other than `<confdir>/frr.conf`: the running config replaces
  `<confdir>/frr.conf`. A later reload of that path then applies nothing.
  A test that applies variants restores the rendered file after each one
  (`hostile-fabric` F31).
- zebra reverts an outside change to a kernel next-hop group that a
  route it knows uses: `Kernel updated a nexthop group with ID (…) that
  we are still using for a route, sending it back down` (H8). No helper
  can keep a resilient group beside it.
- zebra uses low next-hop ids. A helper that reuses one gets zebra's
  next hop, and a later delete removes zebra's. Use a high id range.
- `maximum-prefix <n> restart <m>` on one neighbour tears that session
  down alone and brings it back by itself (run X, H10).

### k3s and rke2 1.37.1

- rke2 has no flag that switches its helm controller off, and installs
  `rke2-gateway-api-crd`, `rke2-runtimeclasses`,
  `rke2-security-responder` and `rke2-snapshot-controller-crd` through
  it. With every packaged chart disabled it has nothing to act on (run
  W 2, 3).
- k3s keeps an embedded cloud controller add-on (`ccm`) and the
  `gateway-api-crd` and `runtimes` add-ons unless they are disabled (run
  W 1).
- Ignored keys, logged as `Unknown flag`: `disable-apiserver-lb` on a
  k3s server, `cluster-init` on rke2 (runs W 1, 2).
- Stopping `rke2-server` does not stop its API server: it is a static
  pod (run W).
- A ValidatingAdmissionPolicy that is listed proves nothing: with its
  binding deleted a forbidden object passes after 1.5 s (run W 2).

### Docker, Hetzner, the test driver

- Docker: a published port's reply is routed with the container's
  address; the address is rewritten after routing (H3).
- Hetzner Robot: a failover switch takes 90 to 110 s; a failover IP can
  move to any dedicated server in any location (provider docs).
- The NixOS test driver's `block()` cuts nothing on these clan test
  machines; use an nft drop table.

## Probe round of 2026-12-02 (round 6)

Evidence: `specs/evidence/2026-12-02/` (`run-up.md`, `run-k.md`,
`run-p.md`, `run-q.md`, `run-s.md`, `cilium-1.20.5.md`).

### Cilium 1.20.5

- A patch upgrade 1.20.3 → 1.20.5 under load, with the agents' images
  preloaded on every node before the manifest changes, costs 0 failed
  requests (outside, pod to pod, pod to ClusterIP), 18 of 18 long flows
  complete, and the pod guard holds through every agent restart
  (`k3s-cilium-upgrade` run 2).
- With airgap images, a node that does not hold the new release's images
  when the new manifest is applied cannot start its new agent
  (`ErrImagePull`); its old agent is already deleted, and its pods lose
  their network until the images arrive (`k3s-cilium-upgrade` run 1).
- The 1.20.3 chart renders `envoy-xds-mode: "ads"`; the 1.20.4 and
  1.20.5 charts render no key, and the agent then uses `split`. The
  switch during an upgrade cost no request (run 2).
- IPv4 path MTU discovery for a LoadBalancer entry is still broken
  (cilium#34380 open): 2 of 9 downloads through a 1300 byte hop. IPv6 9
  of 9. An MSS clamp at the border: 9 of 9 (`k3s-data-plane` K2).
- A packet for a host address that arrives on a Cilium device (an edge
  tunnel) reaches the host socket; the reply leaves by the routing rules
  (`k3s-data-plane` K3).
- When a LoadBalancer Service and a host socket use the same address and
  port, Cilium answers every request; the host socket gets none, also
  from the node itself (`k3s-data-plane` K4).
- A node's host reaches every port of every pod in its cluster, on its
  own node (`reserved:host`) and others (`remote-node`); a CCNP that
  denies only `world` admits it (`probe-host-services` P6).
- A pod's connection to a host address of a node of its own cluster
  keeps the pod's address (`probe-host-services` P1).

### k3s 1.37.1, rke2 1.37.1, Docker

- k3s and rke2 import new airgap tarballs that a NixOS switch links into
  the agent's images directory without a restart of the distro service
  (`k3s-cilium-upgrade`, `rke2-cilium-upgrade`).
- On an rke2 server under an upgrade, the new Cilium agent took about
  117 s to bring its BGP session to the local FRR back (k3s and rke2
  agents: under 60 s) (`rke2-cilium-upgrade`).
- Pod Security `baseline` refuses a `hostNetwork` pod in `default`;
  `kube-system` admits it (`probe-host-services` P6).
- Docker beside k3s and Cilium on one node: a container behind an entry
  address answered 6 of 6; the node stayed Ready, pods kept working;
  Docker's `FORWARD` policy stayed `ACCEPT` (`k3s-data-plane` K5, one
  try).

- A fabric member that is no node is `world` to Cilium (ipcache
  identity `world-ipv4`): a `ingressDeny: fromEntities: world` rule
  drops it at the pod's link (`drop (Policy denied by denylist)`). An
  earlier probe on 1.20.3 saw the opposite, likely upstream issue 49019
  (a restored endpoint loses label-selected rules, 1.20.2 to 1.20.4)
  (`probe-host-services` Q1).
- `ingressDeny: fromCIDRSet: 0.0.0.0/0 except <address>/32` (and the
  `::/0` twin) denies the world but not that address, which then gets
  its own identity (`cidr:<address>/32`) (`probe-host-services` Q2).
- A deny rule takes port ranges (`port` with `endPort`) and `icmps`;
  with `enableDefaultDeny` off for both directions it changes nothing
  else for the selected pods (`probe-host-services` Q3, Q4, Q8).
- `egressDeny` to the entities `host` and `remote-node` on one port
  stops a pod from reaching that port on its own node and on other
  nodes; a namespace label in the selector exempts a namespace
  (`probe-host-services` Q4).
- Kubelet readiness probes arrive as `host`: an `ingressDeny` from
  `host` on the probe's port makes the pod `Ready=False`
  (`probe-host-services` Q8).
- A pod's packet to an address outside `ipv4-native-routing-cidr` is
  masqueraded by the pod's own node with the address of the link it
  leaves by. The BPF ip-masq-agent with that range in
  `nonMasqueradeCIDRs` keeps the pod address (`probe-host-services` P2,
  Q5).
- A node's host reaches a ClusterIP with `bpf-lb-sock: false`
  (`probe-host-services` Q6).

- The policies of `static-cnp-path` (files on the node) hold with no API
  object, and from the first moment of an agent restart
  (`probe-host-services` S7, k3s and rke2).
- A namespace label that a policy selector reads takes about 20 s to
  take effect on that namespace's pods (`probe-host-services` S5).
- The BPF ip-masq-agent takes IPv6 ranges in `nonMasqueradeCIDRs`; pod
  traffic to other destinations is still masqueraded
  (`probe-host-services` S4).
- The API server reaches a pod on another node as `kube-apiserver`,
  which a deny from `remote-node` also matches (`probe-host-services`
  S8).
- A Service wins over a host socket on the same node address and port:
  a LoadBalancer port (Node IPAM hands out node addresses) and a
  nodePort, also on the node's own `127.0.0.1` (`probe-coexist` C4).
- A `ValidatingAdmissionPolicy` can refuse a Service by nodePort, by
  port and by the `lbipam.cilium.io/ips` annotation, and a pod by
  `hostPort` (`probe-coexist` C5).

### Docker 29.9.1 beside Kubernetes

- Docker enabled at boot on a kube node (k3s and rke2, a spine and a
  leaf): the node works. Docker's `FORWARD` policy stays `accept` when
  forwarding is already on (`probe-coexist` C0, C6).
- A published port is forwarded before the input hook: the NixOS
  firewall has no say, and the port answers on every address of the
  host (`probe-coexist` C1).
- The daemon setting `ip = "127.0.0.1"` makes a published port bind
  loopback unless the run names an address (`probe-coexist` C1).
- A container on the host network is a host socket: the NixOS firewall
  judges it (`probe-coexist` C1).
- Docker's automatic network pools start at `172.17.0.0/16` and go up
  one /16 per network. `docker network create --subnet` accepts a range
  that the host already routes elsewhere; the new connected route wins
  (`probe-coexist` C3).
- `fwd` is a keyword in nft: a chain cannot have that name.

### Prometheus 3.15.1

- An agent (`--agent`) in a pod with `remote_write` replays what it
  could not deliver: a 45 s outage of the receiver lost no sample
  (`probe-monitoring` M4).

### FRR 10.7.1

- As graceful-restart helper, FRR dropped a restarting peer's routes
  about 60 s after the session went down with `bgp graceful-restart
  stalepath-time 60`, although Cilium had advertised a restart time of
  120 s (timing in `rke2-cilium-upgrade`; our reading).
  With `stalepath-time 300` and a restart time of 300 s it kept them
  through a session that was down 119 s: 0 failed requests
  (`rke2-cilium-upgrade`, run UP 5).
- Without `timers delayopen`, BFD on edge sessions behind Cilium works:
  a hard-dead backend costs 1 failed request of 202, and no bgpd abort
  happened in the run (`k3s-data-plane` K1).

## Probe round of 2026-11-27 (SPEC.md round 61)

Verified on prototypes of the target design, in VM suites on the remote
builder. A suite named `*-probe-*` or `probe-*` was a throwaway probe;
its lines are in `specs/probes/2026-11-27/` (git commit `07b4427`).

### Cilium 1.20.3

- With BPF host routing (`Host: BPF`), a packet that arrives on a Cilium
  device for a pod on that node is delivered by `cil_from_netdev` at tcx
  ingress. It never enters netfilter: no nft rule, in any hook, sees it.
  A packet for a pod on another node, and a packet the node relays, go
  to the stack (`k3s-probe-net`; `k3s-hostile` K40a, K41).
- Cilium gives the identity `world` to every address that is no cluster
  node and no pod, a fabric member outside the cluster included. Cluster
  nodes are `remote-node` (`k3s-probe-net`).
- A CiliumClusterwideNetworkPolicy with only `ingressDeny: fromEntities:
  [world]` and `enableDefaultDeny.ingress: false` drops new connections
  from outside to the selected pods and leaves them default-allow for
  the rest. It is stateful. The selector keys `<label>` and
  `io.cilium.k8s.namespace.labels.<label>` match pod and namespace
  labels (`k3s-probe-net`; `<distro>-hostile` K05d, K11f).
- Without `bpf-lb-source-range-all-types=true`,
  `loadBalancerSourceRanges` guards the LoadBalancer address only; the
  Service's NodePort answers every source. With it, every front is
  guarded, in both families, with `externalTrafficPolicy` Cluster and
  Local (`k3s-probe-net`).
- Source ranges never restrict a host or a pod of the cluster: their
  connections are translated at `connect()` (`k3s-probe-net`).
- A LoadBalancer address is answered by the first Cilium node on the
  path, which also judges the source ranges. A front on a node without a
  backend forwards with its own address as source (`k3s-probe-net`).
- A LoadBalancer Service with a `loadBalancerClass` that no controller
  serves gets no address, and Cilium still serves its NodePort. `cilium
  clustermesh status` cannot read such a Service; `cilium-dbg status`
  can (`k3s-clustermesh-nodeport`, removed by D83; git keeps it).
- For some seconds after an agent restart a device may hand packets for
  local pods to the stack (`k3s-probe-net`).
- Cilium's BGP client to `::1:179` runs as root: a root-only output rule
  blocks an unprivileged user and keeps the session (`k3s-hostile` P6).
- Three `unreachable` routes for the fabric pools at a high metric do
  not disturb Cilium or node health (`k3s-data-plane`).
- With `bpf-lb-source-range-all-types=true`, a Service of type NodePort
  still answers every source: it cannot carry ranges, and Cilium has no
  other source check on a Service front (`k3s-probe-net`).
- A source inside a Service's ranges reaches an unlabelled backend
  through a front on a node without that backend, and is refused on the
  backend's own node: there the client source is kept and the pod policy
  judges it (`k3s-probe-net` `lb-unlabelled`; `<distro>-hostile` K11u).
- Pods of a ClusterMesh peer carry cluster identities, not `world`: a
  policy that denies `world` leaves the mesh working
  (`k3s-clustermesh-nodeport`, removed by D83; git keeps it).
- On a node with eBPF host routing, an nft input rule `iifname "clat0"
  ct state established,related accept` followed by a drop of IPv4 keeps
  the node's own IPv4 through the CLAT and pod egress working; a few
  packets (8 per node) arrive on `clat0` for no host flow and are
  dropped without harm (`k3s-clat`, `FINDING O7`).

### Kubernetes, k3s and rke2 1.37.1

- `spec.loadBalancerSourceRanges` and the annotation
  `service.beta.kubernetes.io/load-balancer-source-ranges` are refused
  on every Service type but LoadBalancer.
- ValidatingAdmissionPolicy and MutatingAdmissionPolicy are
  `admissionregistration.k8s.io/v1` and served by default on k3s and
  rke2. The CEL functions `isCIDR` and `cidr(a).containsCIDR(b)` work.
- A MutatingAdmissionPolicy cannot set `spec.loadBalancerSourceRanges`
  with `patchType: ApplyConfiguration` (atomic list); `patchType:
  JSONPatch` works.
- A Pod Security default is set with an AdmissionConfiguration file:
  k3s `kube-apiserver-arg: admission-control-config-file=<file>`, rke2
  `pod-security-admission-config-file: <file>`. The file must be a real
  file, not a link (`<distro>-hostile` K50–K53).
- The CA pin of a full token (`K10<pin>::<user>:<secret>`) is the
  SHA-256 of the served bundle only when it holds one certificate. For a
  chain it is the SHA-256 of the DER of the chain's root. A node with a
  pin that does not match trusts no root and stops at `/cacerts`
  (`k3s-probe-net`).
- Both distros take full tokens as `token-file` and `agent-token-file`
  on the founding server and on joiners.
- `config.yaml.d/*.yaml` beats `config.yaml`. A command-line flag beats
  both: the nixpkgs option `services.k3s.clusterInit` renders
  `--cluster-init`.
- rke2 does not know the keys `cluster-init` and
  `disable-helm-controller` (`Unknown flag … skipping`). An rke2 server
  founds a cluster when it has no `server:`. A k3s server does not know
  `disable-apiserver-lb`.
- A server whose etcd data is gone rejoins as a new member when it has
  `server:` set and its node object was deleted on a live server. With
  the old node object: `etcd cluster join failed: duplicate node name
  found`. The live servers remove the stale etcd member and the
  node-password secret with the node (`<distro>-probe-rejoin`).
- A join that fails leaves `server/db/etcd` behind. If that server then
  starts without `server:`, k3s starts an etcd for a new cluster
  (`k3s-probe-rejoin`).
- k3s: a joining server whose `server:` cannot be served yet (the
  founding server has not started) leaves no `server/db/etcd` behind, so
  its state beacon says `empty` and the founding server's decider
  founds; a wiped init server whose decider wrote the rejoin drop-in
  joins with the first cluster's data at its next start (`k3s-decider`,
  a phase-only run of round 70). rke2: NOT-RUN.
- An rke2 agent's tunnel to the servers (logs, exec) dials each server's
  node address on the port of the agent's `server:` URL
  (`rke2-hostile`).
- A host-network pod reads the node's `/etc/hosts`.
- rke2 with `--profile=cis` boots with Cilium from the bundle, runs etcd
  as the user `etcd`, and creates `default-network-policy` objects in
  `default`, `kube-public` and `kube-system` (`rke2-probe-cis`).
- A ValidatingAdmissionPolicy on Services also refuses an UPDATE of a
  Service that existed before the policy: old NodePort Services are
  frozen (`k3s-probe-net` phase E).
- A server with etcd data restarts cleanly whether the rejoin drop-in
  (`server:`, `cluster-init: false`) is in place or removed;
  `cluster-init: true` is ignored once data exists
  (`<distro>-probe-rejoin` P4c, P4d).
- With `services.k3s.clusterInit = false` and `cluster-init: true` in
  `config.yaml`, a k3s server founds a cluster (every k3s suite).
- The helm-controller runs on rke2 although `disable-helm-controller` is
  rendered (the key is unknown to rke2): `helm-install-rke2-…` pods
  exist (`rke2-probe-cis`).
- The kubelet port from servers only is enough for `kubectl logs` and
  `exec`; Cilium's health port 4240 from members only is enough for
  `Cluster health: N/N reachable` (`<distro>-hostile` K41, K42).
- rke2 with `--profile=cis` gives the API server its own audit flags
  (`--audit-log-path=<dataDir>/server/logs/audit.log`) and keeps our
  `--admission-control-config-file` (`rke2-probe-cis`).

### FRR 10.7.1 and its nixpkgs unit

- `neighbor X ttl-security hops 1` on an eBGP neighbor with `bfd` makes
  its BFD session multihop (`BFD: Type: multi hop`, UDP 4784, no
  interface, `minimum-ttl 1`). With 4784 closed BFD stays down while BGP
  is Established. Without it the session is single hop on 3784 with TTL
  255 (`probe-fabric-session`).
- With graceful restart, a second TCP connection to 179 from an
  Established peer's address restarts that session (`hostile-fabric`
  F23d).
- `frr.service` has `Restart=always`, `RestartSec=5`,
  `StartLimitBurst=3`, `StartLimitIntervalSec=180`. An `ExecStartPre`
  that fails at once ends in `start-limit-hit`; one that waits 80 s is
  retried forever (`hostile-fabric` F26, `probe-fabric-boot`).
- zebra with `-r`: the kernel keeps BGP routes when FRR stops or fails
  to start (`hostile-fabric`).
- zebra installs BGP routes with `set src <loopback>`. A spine that
  cannot forward a packet sends its ICMP error ("need to frag", "packet
  too big") from its loopback, in both families (`hostile-fabric` S03).
- `ttl-security hops 1` itself holds for BGP: a peer that sends BGP at
  TTL 64 gets no session. Graceful restart does not depend on it: after
  a full FRR restart the peer kept the route 9 to 20 of 20 s with or
  without it (`probe-fabric-session`).
- A locally originated `network` /32 of another member replaces the
  node's own learned route to that member. A test that hijacks must
  remove its `network` lines after the verdict.
- `peerUptimeEstablishedEpoch` is "now minus uptime" and moves by one
  second between reads. Compare session epochs with a tolerance.

### Jool 4.1.15

- In netfilter mode Jool translates with
  `net.ipv4.conf.all.forwarding=0` and
  `net.ipv6.conf.all.forwarding=0` in its namespace, NAT64 and SIIT
  (`nat-gateway`, `nat-gateway-hostile`).
- In Jool's namespace a netfilter base chain at prerouting priority 0
  sees only packets Jool did not translate; a chain at postrouting sees
  every translated packet. With both at `policy drop` and accepts for
  the translator's own sources no legitimate packet is dropped
  (`nat-gateway`: `guard-leftover` and `guard-leaving` are 0 after every
  traffic shape).
- With no instance in a namespace Jool hands every packet back to the
  kernel (`nat-gateway-hostile` N10, C06).
- On a full pool4 Jool drops a new flow in silence:
  `JSTAT_BIB6_NOT_FOUND` counts it, no ICMPv6 error is sent, the packet
  is not handed back (`nat-gateway-hostile` N16).
- `jool -i <instance> global update` takes `udp-timeout 0:05:00`,
  `icmp-timeout 0:01:00`, `address-dependent-filtering true`,
  `drop-externally-initiated-tcp true`, and can be run at every start.
- Jool SIIT translates an IPv4 packet whose source has no EAM entry
  with `pool6` as the prefix of both addresses
  (`pool6::<source>` to `pool6::<destination>`); the CLAT guard's
  `leaving` chain stops it (`k3s-clat`, round 65).
- `ct state != established,related` matches an `established` packet:
  `!=` with a flag list means "not every flag set". Write the states to
  match (`ct state new,invalid,untracked`) (`k3s-clat`, round 65).
- `nft log` inside a network namespace writes to the kernel log only
  with `net.netfilter.nf_log_all_netns=1` (`k3s-clat`, round 65).
- On a gateway that is a k3s node (Cilium 1.20.3, eBPF host routing,
  the uplink and the fabric links Cilium devices), an nft `dnat` at
  prerouting `dstnat` turns a query to an address inside `pool6`
  (routed into Jool's namespace) into one for a local listener: UDP and
  TCP, from another node's host and from its pod; the answer carries
  the `pool6` address (conntrack undoes the DNAT), and a stopped
  listener gives "connection refused" at once (probe P4,
  `nat-gateway-kube`, round 72; now the phase "G33").
- In every traffic shape of `nat-gateway` (TCP, UDP, ICMP, fragments, a
  1400 byte hop) Jool sent no ICMPv6 error of its own
  (`nat64-jool-error` 0). Path MTU discovery works because the path's
  ICMP errors are translated packets, with a source in `pool6` or pool4.
- A Jool SIIT instance translates in a namespace that has no IPv4
  default route; the on-link route to the host's end of the veth is
  enough (`nat-gateway` CLAT phases, `k3s-clat`).
- Jool SIIT translates an ICMPv6 admin-prohibited error whose source is
  outside `pool6` into an IPv4 ICMP error; a pod behind the CLAT gets
  "No route to host" at once (`k3s-clat`, `CLAT_PRIVATE_REFUSED_OK`).
- A `pool6` destination that embeds an address of the gateway host
  itself is translated and delivered to the host's INPUT chain on the
  veth, not forwarded; an input rule on `jool0` must refuse it
  (`nat-gateway`, `nat64-host`).
- In the host namespace Jool takes a packet in PREROUTING (priority
  -75) and emits the translated one in POSTROUTING: the input, forward
  and output chains never see it, and a forward policy of drop relays
  an undeclared source. In a namespace of its own the host's forward
  chain and conntrack see both sides (`nat-gateway`, the two "G2
  negative proof" phases).
- Jool does not translate packets the host itself generates: a CLAT
  host routes its IPv4 into a namespace (`nat-gateway`, CLAT phases).
- Jool refuses a `pool4` port range that overlaps the namespace's
  ephemeral ports (`ip_local_port_range`). `jool instance add` fails
  when the instance exists. A NAT64 instance's `pool6` cannot be
  updated, only replaced; a SIIT instance takes
  `jool_siit global update pool6` live (`nat-gateway`,
  `NAT_GATEWAY_RECONCILE_OK`).
- Jool SIIT drops fragmented ICMP (RFC 7915): an echo over 1232 bytes
  of payload through a CLAT gets no answer, because the gateway
  fragments the reply at `lowest-ipv6-mtu` 1280. TCP and UDP fragments
  pass (`nat-gateway`, the traffic shapes phase).
- A NAT64 gateway that returns after a reboot has no state: Jool drops
  the packets of an old flow without a reset, so the flow stalls
  (`nat-gateway-failover`).
- The nixpkgs module `networking.jool` creates instances in the host
  namespace only.

### nftables

- `ip6 daddr & ::ffff:ffff @set` (bitwise AND, then a lookup in an
  interval set of `ipv6_addr`) loads and matches the embedded IPv4
  address of an RFC 6052 /96 (`nat-gateway-hostile` N05, C01).
- Rulesets are per network namespace: a restart of `nftables.service`
  leaves a namespace's tables byte-equal (`nat-gateway`,
  `NAT_GATEWAY_GUARD_RESTARTS_OK`).
- A veth end in a quiet namespace receives multicast link chatter after
  boot (13 to 19 packets). `meta pkttype != host` matches it
  (`nat-gateway`).
- In one flood all echo requests are one conntrack flow: a rate limit
  behind `ct state established accept` never applies (`router`
  R20).
- `iifname vmap { "x" : goto c }`, wildcard names in anonymous sets, and
  a filter chain on `postrouting` in `inet` (it sees local packets) all
  load. A chain at `prerouting priority raw` counts before the NixOS
  reverse-path chain (`hostile-fabric`).
- `tcp option maxseg size set rt mtu` at `forward priority mangle` in an
  `inet` table clamps both families (`probe-transit-split` T07).
- A reload or restart of `nftables.service` resets no BGP or BFD session
  (`hostile-fabric` F27).
- At boot `nftables.service` is active before `ifstate.service` finishes
  and before FRR starts (`hostile-fabric` FINDING A4). A reload replaces
  each declared table in one transaction and leaves other tables
  (Cilium's) alone.
- A filter chain on `postrouting` also judges what the machine itself
  sends. A fabric member cannot play the outsider in a test: its own
  `egress` chain drops what it sends to a fabric address by the
  underlay.
- A forward chain at priority -10 in an `inet` table judges a fragmented
  IPv6 datagram as one reassembled packet when conntrack is loaded: 3000
  bytes in fragments move a counter by one (`nat-gateway-hostile` N15).
- Unsolicited IPv4 to a masqueraded address is not forwarded towards the
  masqueraded link: conntrack has no flow for it, so it never reaches a
  forward rule for `jool0` (`nat-gateway-hostile` N14;
  `nat64-unsolicited4` stays 0).
- The NixOS firewall's `forward-allow` chain accepts every ICMPv6 type
  before a rule in `extraForwardRules`: an allowlist there lets an
  undeclared source ping through a translator. It belongs in a table
  of its own, ahead of the firewall (`nat-gateway`, "G2 negative
  proof").
- nftables 1.1.7: `dnat ip6 prefix to ip6 daddr map { <a>/64 : <b>/64 }`
  rewrites a prefix and keeps the host part, statefully. A named map in
  that statement is a syntax error, so the rule is replaced as a whole
  (`router`, the G20 phase).
- A `reject` in the forward hook is routed by its destination. To send
  the error back out of the link the packet came from, reject on that
  link's `netdev` ingress (`router`, the egress source phase).

### IfState 2.5.1

- The built-in default `clear_tc: true` applies to declared interfaces
  too: a reapply sets the root qdisc of a declared link without a `tc`
  block back to the kernel's. With Cilium's bandwidth manager on, a
  fabric link's `fq` became `noqueue` (`nat-gateway-kube`, full run of
  2026-12-05). The first matching `parameters.defaults` entry wins, so a
  default with `clear_tc: false` for those links keeps it (netif N6).

- Routes with `type = "unreachable"` apply in the main table and in
  `namespaces.<ns>.routing.routes`; the metric key is `preference`; a
  reapply is a no-op (`nat-gateway`, `NAT_GATEWAY_IFSTATE_OK`;
  `k3s-data-plane`).
- A per-interface `sysctl.ipv4` takes `accept_redirects`,
  `secure_redirects`, `send_redirects`, `accept_source_route`,
  `arp_ignore`, `arp_announce`; `sysctl.ipv6` takes `accept_redirects`,
  `accept_source_route`, `accept_ra`, `autoconf`, `accept_ra_defrtr`,
  `accept_ra_pinfo`, `accept_ra_rt_info_max_plen`, `accept_ra_mtu`,
  `accept_ra_min_hop_limit`, `use_tempaddr`; a reapply with them changes
  nothing (`netif-hostile`, `netif`). A per-link `rp_filter = 0` reads 2
  afterwards (`hostile-fabric`).
- A WireGuard peer takes `preshared_key` with `!include`
  (`hostile-fabric` P3).
- A missing physical link is a warning and exit 0; a main-table route
  with `proto bgp` is left in place on an apply (`netif-transaction`,
  `netif-guard`).
- Route and interface ignores match with Python `re.match`: anchored at
  the start only. `eth1` also covers `eth10` and `eth1.20`; a selector
  for one link is the escaped name anchored at both ends (`^eth1$`)
  (the old `specs/netif.md` (git commit `07b4427`) N8).
- Every bridge gets a generated MAC (`build_iface_mac`, from the
  interface name), not its member's. It is stable on one machine and
  differed between two builds of the same VM (`netif-owners`).
- The orphan cleanup decides by interface name and namespace only; a
  port's bridge plays no part. The built-in ignores cover `docker0`,
  `br-<12 hex>` and `veth*`, not `podman0` and no namespace
  (`netif-owners`).
- The per-interface `sysctl.ipv6` schema rejects `ra_defrtr_metric`, so
  netif writes it before each apply.
- The nixpkgs module checks the settings against IfState's schema at
  build time and then turns `'!include …'` strings into the YAML tag.
  One included string inside `parameters.ignore.ifname` is valid at
  build time and a regex at run time. The included file must exist
  before any `ifstatecli` run, `check` included (`netif-owners`).
- `identify.parent_dev_name` of a virtio NIC is `virtio<N>`, where `N`
  counts every virtio device in probe order (disks too): adding a disk
  renumbers the NICs. A VLAN with id 0 is accepted and named
  `<parent>.0` (`gateway-wan`).

### Linux 6.18, systemd, udev

- With `net.ipv6.conf.all.forwarding=1` (a CLAT) a host forwards IPv6
  between all its links (`nat-gateway-hostile` C08, negative proof).
- With `arp_ignore = 0` a host answers ARP on its LAN NIC for an address
  of a dummy link; `arp_ignore = 1` stops that and keeps the NIC's own
  address answering (`hostile-fabric` F20).
- `ip link set <wireguard> down` flushes the link's IPv6 addresses; an
  IfState apply restores them.
- ECMP hashes on source and destination address by default: all flows
  between two members share one next hop.
- A new link takes every `net.ipv{4,6}.conf.default.*` value at creation
  (veth, bridge, bridge port, dummy, WireGuard). A link that existed
  before `default` was written keeps the old value (`netif-hostile`).
- With `accept_ra = 1` and `accept_ra_defrtr = 0`,
  `accept_ra_rt_info_max_plen = 0`, `accept_ra_mtu = 0`,
  `accept_ra_min_hop_limit = 64`, an advertisement gives the prefix and
  a SLAAC address and nothing else (`netif-hostile` H16).
- An IPv4 ICMP redirect whose inner packet matches a flow the host
  sent passes the NixOS firewall as related traffic; only
  `accept_redirects` then stops it. With the link's key at 1 and `all`
  at 0 the redirect moves the route (`ip route get` shows the new
  gateway): a host takes a redirect when `all` OR the link says 1
  (`netif-hostile` H05 control, round 64).
- An advertisement's route-information option installs nothing while
  `accept_ra_rt_info_max_plen` is 0 (the kernel default) and installs
  the route once the link's key is 64 (`netif-hostile` H04 control).
- systemd-sysctl: a glob key (`net.ipv4.conf.*.accept_redirects`) is
  applied to every link that exists when `systemd-sysctl.service` runs,
  and to each link that appears later (`99-systemd.rules` runs it on the
  `add` event) (`netif-hostile`).
- A oneshot unit without `RemainAfterExit` that `multi-user.target`
  wants is started again by every `switch-to-configuration
  switch|test`, changed or not; the switch waits for it and exits 4 when
  it fails (`netif-guard`, `netif-transaction`).
- A unit started with `--no-block` from inside `ifstate.service` (still
  activating at boot) runs at once; there is no ordering cycle as long
  as the started unit has no `After=ifstate.service` (`netif-transaction`).
- When a link is renamed after its `add` event, udev emits `move` with
  `KERNEL` equal to the new name. `systemd-escape --template=` gives a
  usable instance for a name with `-` (`netif-transaction`).
- NixOS `system.preSwitchChecks` runs before a `switch-to-configuration
  test` too and gets the action as `$2`; a failing check stops the
  switch before any unit is touched (`netif-modes`).
- `resolvectl default-route <link> no` takes effect at once and holds
  across a carrier flap of the link. Set back to `yes`, the link's DNS
  answers all names again within seconds (`netif-hostile` H18b).
- With `net.ipv6.conf.default.accept_ra = 0`, a Wi-Fi link under iwd
  (alone, or as NetworkManager's backend) still gets its IPv6 default
  route: iwd and NetworkManager handle router advertisements for their
  own links (`netif-modes`). A wired NetworkManager link with SLAAC is
  not tested.
- A tmpfiles `f` line never overwrites an existing file:
  `/run/netif/mode` keeps the content it got at boot across a
  `switch-to-configuration` (`netif-modes`).
- A link that exists before `systemd-sysctl` runs keeps the kernel's
  `accept_ra = 1`: `conf.default` does not reach it, and for IPv6
  `conf.all.accept_ra` has no effect on a link. Only a per-link write or
  a glob changes it (`netif-hostile` H20 control).
- A static IPv6 address on a link without carrier (a bridge with no
  port) stays `tentative`: duplicate address detection cannot end. That
  is not a fault of the address (`apply.py:168` accepts it; seen in the
  probe round, REFUTED 5; no suite marker).
- A spine keeps one conntrack entry per relayed one-way flow (2000
  flows, 2000 entries). `iifname { <fabric links> } fib daddr type !=
  local notrack` at `prerouting priority raw + 1` keeps the count at 0,
  and relayed pings, pod to pod and pod to a ClusterIP still work on a
  Cilium node (kube hostile FINDING P5). Not run on a NAT spine.
- The kernel never picks a scope-link address (a WireGuard transfer
  address) as the source for a routed destination. A test attacker must
  set its source by hand, or its packets leave with the underlay address
  and WireGuard drops them.
- On NixOS `nftables.service` is ordered before `network-pre.target` and
  `ifstate.service` after it, so the tables load before a link is
  configured (0.10 s to 0.16 s in five boots). `systemd-sysctl` turns
  forwarding on about 1.7 s before the tables load, while no link is
  configured (`router`, probe P5).
- systemd drops a path unit's event that fires while the triggered
  service still runs. The service must read the file again before it
  exits (`router`, the hook phase).
- A `systemctl restart` of a unit that is ordered after the caller
  never returns from inside the caller: use `--no-block` (`router`).
- A client keeps a retired IPv6 prefix preferred for its advertised
  lifetime and keeps using it as source. NetworkManager 1.58 follows a
  deprecation like the kernel client (`router`, the G22 phases).
- udev's `ID_PATH` names the PCI slot of every NIC, virtio included. A
  `.link` file with `Path=` renames the NIC before IfState runs, with
  systemd-networkd off (`netif`, `NETIF_MATCH_PATH_OK`).
- The kernel does not act on the RDNSS option of a router advertisement,
  and systemd-resolved reads no advertisements: RA-only DNS needs a
  daemon (`specs/netif.md` N39).
- systemd-resolved forgets a link's DNS servers when the link goes down
  and up; a writer must set them again (`netif-dhcp`,
  `NETIF_DHCP_DNS_FLAP_OK`).
- NixOS's udev rule writes `use_tempaddr` on every new link. With the
  default (2) it raced IfState's 0 on links IfState creates, and
  `ifstatecli check` saw a change; `networking.tempAddresses =
  "disabled"` makes both writers agree (`netif`, `gateway-wan`).

### dhcpcd 10.5.2 and radvd 2.21

- dhcpcd applies options it never requested when a server sends them:
  option 121 as routes, option 26 as the `mtu` attribute of every route
  of the lease (the link's MTU is not changed). `nooption <name>` stops
  them (`netif-hostile`).
- A `/32` lease with a router outside the subnet gets a host route to
  the router and the default route, without option 121; routes carry
  `proto dhcp` (`netif-transaction`).
- dhcpcd takes about 10 s from start to a bound lease with its default
  settings (it probes the offered address by ARP) (`netif-transaction`).
- radvd refuses an interface whose `MinRtrAdvInterval` is below 3 s or
  above 3/4 of `MaxRtrAdvInterval`: with `MaxRtrAdvInterval 4` alone it
  logs the error and sends nothing, and `systemctl start radvd` still
  succeeds. A rogue-RA fixture needs `MinRtrAdvInterval 3` and a control
  that the RA arrived (`netif-hostile`, `router` R15).
- With `nooption classless_static_routes` and a lease that carries both
  option 121 and option 3, dhcpcd installs the router of option 3
  (`netif-hostile` H18a).
- dhcpcd installs an unreachable route for the whole delegated prefix,
  so an unassigned subnet is refused without a rule. It refuses a
  subnet id that does not fit the delegation ("invalid prefix") and
  assigns nothing (`router`, the N16 and /64 phases).
- radvd 2.21 copies a lease's lifetimes into its advertisements: an old
  prefix dies with the lease, hours or days later (probe PR3; the
  router uses CoreRAD).
- Setting `script` replaces `dhcpcd-run-hooks`: no stock hook runs and
  `/etc/resolv.conf` is not touched. Without `noipv4ll` dhcpcd took a
  `169.254` address and a default route through it before the lease
  arrived (`netif-dhcp`).
- `nogateway` keeps the lease, its address and its classless routes and
  installs no default, also when the server sends a classless default
  (`netif-dhcp`, `NETIF_DHCP_DEFAULT_OK`).
- From 10.5 a released lease runs the script with reason `RELEASE`, not
  `STOP`, and the unprivileged control socket is gone. dhcpcd's own
  route for a delegated prefix is `unreachable <prefix> dev lo proto
  dhcp metric 1001`.

### CoreRAD 1.4.0, CoreDNS 1.14.7, kea 3.2.1

- CoreRAD with `prefix = "::/64"` advertises every /64 on the link, also
  one that arrives after it started. RDNSS, DNSSL and PREF64 reach the
  client (`router`, `ROUTER_RA_OK`).
- CoreRAD exits at start when its DNS server address is the wildcard
  `::` and the link's address is still tentative: name the address.
- Stopping CoreRAD sends a final advertisement with a zero lifetime:
  every client drops its default route at once. A SIGHUP restart keeps
  it (`router`).
- CoreRAD does nothing when the delegated prefix changes, and never
  marks the old prefix. A `deprecated` prefix needs a preferred
  lifetime above zero (1 s works); CoreRAD then counts it down
  (`router`, the G22 phases).
- Six restarts of CoreRAD in 10 s hit systemd's start limit and leave
  it down: the unit needs `StartLimitIntervalSec=0` (`router`).
- CoreDNS `hosts` keeps the records of a file that was deleted. A
  listener that must stop answering is stopped as a unit: the beacon
  is `BindsTo` its health check (first seen on the removed
  `gateway-nat64` fixture).
- kea DHCPv6, on a renew after its pool changed, sends the old prefix
  with both lifetimes 0 (`router`, the renew phase).

### clan vars

- A generator with `share = true` and a secret file, declared on two
  machines, deploys to those two only, under
  `/run/secrets/shared/<generator>/` (`hostile-fabric` P3).

### HAProxy

- HAProxy with `source <addr>` on a server line marks the backend `DOWN
  … Network is unreachable` while the address does not exist, and `UP`
  once it does, with no restart (`k3s-probe-net`, P7).

### iwd 3.12, NetworkManager 1.58, Tailscale, Docker and Podman

- iwd with `RoutePriorityOffset = 300` installs its IPv4 default
  (`proto dhcp`) and its IPv6 default (`proto ra`) at metric 307. iwd
  handles router advertisements itself and sets the link's `accept_ra`
  to 0 (`netif-modes`).
- NetworkManager's default `iwd-config-path = auto` writes each Wi-Fi
  profile to `/var/lib/iwd`, and NetworkManager lists networks iwd
  already knows: known networks are shared both ways between a
  NetworkManager mode and an iwd-only mode (`netif-modes`,
  `NETIF_WIFI_SHARED_OK`).
- Tailscale installs rules 5210, 5230, 5250 and 5270 (`lookup 52`) in
  both families, ahead of `main`: an accepted subnet route wins over a
  route in `main` for the same prefix. It installs no main-table default
  (`netif-owners`).
- Rootful Podman (netavark) puts each container in a named namespace
  `netns-<uuid>`; Docker's namespaces have no name. Docker turns IPv4
  forwarding on at run time and leaves IPv6 forwarding off
  (`netif-owners`).

## Stage-0 probes (2026-10-24 to 2026-11-17)

Upstream behaviour found by the first throwaway probes, before the
fabric and the IfState base existed. Each one is still relied on.

### FRR 10.7.1

- `frr-reload.py --test` exits 0 even when it prints a non-empty
  add/delete delta. A convergence check reads the output.
- A numbered peer needs `neighbor <addr> capability extended-nexthop`
  to carry IPv4 routes over an IPv6 session: FRR turns it on by itself
  only for interface (unnumbered) peers. Cilium's GoBGP always offers
  it. One Cilium BGP v2 session at `::1`, without `localPort`, then
  carries both families.
- `allow-reserved-ranges` is a global command; `bgp
  allow-martian-nexthop` goes inside `router bgp`.
- bgpd refuses `neighbor <own-address>`: a local Cilium peer works on
  the loopback `::1` only.
- Numbered IPv6 eBGP over a point-to-point WireGuard link needs an IPv6
  link-local address on the local interface. Without one bgpd logs
  `nexthop_set failed` and resets the session.
- Received IPv6 routes are installed through the peer's link-local
  next hop (`via fe80::… dev <wg>`), not the numbered transfer address.
- `set ipv6 next-hop <addr>` is an unknown command; the form is `set
  ipv6 next-hop global <addr>`.
- `ip protocol bgp route-map` and `ipv6 protocol bgp route-map` with
  `set src <address>` make Zebra install BGP routes with that preferred
  source, in both families.
- Zebra holds a locally originated Cilium route as an unselected BGP
  entry when Cilium's own kernel route is more specific. `show ip
  route` prints the route type before the prefix (`B>* <prefix>`).
- A running `frr.service` with Established sessions does not prove the
  whole config loaded: a rejected line shows only as `Unknown command`
  or `Configuration file ... processing failure` in the journal.

### Cilium 1.20.3

- With `defaultLBServiceIPAM=nodeipam` every Service without a class
  goes to Node IPAM, even when its labels match a pool. A pool draw
  needs the class `io.cilium/bgp-control-plane`; there is no class
  `io.cilium/lb-ipam`. The class asks for an address, not for an
  announcement. `bgpControlPlane.enabled=true` registers the class even
  when no BGP resource exists.
- The chart has no `installIptablesRules` value (setting it does
  nothing); the key is `extraConfig."install-iptables-rules"`. The agent
  exits at start when kube-proxy replacement or BPF masquerade is
  combined with `install-iptables-rules=false`. The L7 proxy needs it
  too on netkit (probe 1206, below).
- The kubelet creates `KUBE-FIREWALL`, `KUBE-IPTABLES-HINT` and
  `KUBE-KUBELET-CANARY` without kube-proxy.
- `nodePort.directRoutingDevice` alone is not enough: `cilium-config`
  must carry `direct-routing-device`, or the agent exits with `unable to
  determine direct routing device`. `cilium-config` is cluster-wide, so
  the device name must exist on every node.
- The chart renders `tunnel-protocol: "vxlan"` in native mode too. The
  key is inert; the proof of native mode is `routing-mode` and no
  `cilium_vxlan` device.
- Multi-pool announces each node's per-family allocation blocks (for
  example a /24 and a /64), not the pool CIDR and not `PodCIDR`.
- `cilium bgp peers` lists the sessions of every node of the cluster.
- `cilium status` can return while the agent DaemonSet is not rolled
  out; `kubectl rollout status daemonset/cilium` is the wait.
- The ClusterMesh certificate helper always adds `127.0.0.1` and `::1`
  as SANs; the local apiserver and etcd clients fail without them. The
  ClusterMesh etcd endpoint requires a client certificate
  (`tlsv13 alert certificate required` without one).
- A requested LoadBalancer address outside every pool block is not
  allocated; the other family's valid request still is.

### IfState 2.5.1

- A hook's `name` must equal its key under `parameters.hooks`, or the
  apply fails with `Hook ... is unknown!`.
- The structured global IPv4 forwarding sysctl fails (`reading sysctl
  ipv4/ip_forward failed`); global forwarding goes through
  `sysctl_conf`.

### WireGuard and Linux

- WireGuard overhead is 80 bytes over IPv4 and 96 over IPv6: a 1500
  underlay gives a dual-safe link MTU of 1404 (IPv4 ping payload 1376
  passes, 1377 fails; IPv6 1356 passes, 1357 fails).
- WireGuard GSO can hide the IPv6 MTU boundary; `ping -M do` shows it.
- The kernel rejects an IPv6 route whose next hop is a local address.
- `ip route show <prefix>` exits 0 with empty output when no route
  matches. A JSON multipath route has `.nexthops`; a single-path route
  has `.gateway`.
- `ip route get <dst> from <src> iif lo` can return `EHOSTUNREACH` for
  IPv4 while the path works; the lookup without `iif lo` is reliable.
- `wg show interfaces` prints one line; the fields of `wg show all
  latest-handshakes` are interface, peer key, timestamp.

### clan vars and kubectl

- A vars file with `deploy = false` does not exist on the machine; a
  generator's `$in` and `$out` exist only while it runs.
- `kubectl apply -f` refuses a bare JSON array; it takes multi-document
  YAML or a `v1/List`.

## Kubernetes: what a node's own identity may write

- The NodeRestriction admission plugin refuses a node identity
  (`system:node:<name>`) every Lease outside the namespace
  `kube-node-lease`: "can only access leases in the kube-node-lease
  namespace". A Role that names the Lease does not help: admission
  runs after authorization (the `floating-ip` suite's first boot).
- A ConfigMap is not restricted that way: with a Role that names it, a
  node reads and updates exactly that ConfigMap and no other (suite
  `floating-ip`, F01, F03). The `floating-ip` lock is such a ConfigMap.
- With the kubelet's graceful node shutdown a pod that was ended at a
  planned shutdown stays as `Failed` ("Pod was terminated in response
  to imminent node shutdown") until the pod garbage collector takes it.
  `cilium status` reports the old operator pod as an error until then
  (suite `k3s-modes`, the full run of part 2).

## Read in the sources for review 2026-12-08 (no suite yet)

Facts the G43 design (`specs/gateway.md`) rests on, read in the pinned
sources. `nat-gateway-hostile` N21 and `nat-gateway` (the pool4 phase)
are the suites that will prove them.

- Jool 4.1.15 (`src/common/constants.h`): `tcp-est-timeout` defaults to
  2 h, `tcp-trans-timeout` to 4 min, `udp-timeout` to 5 min,
  `icmp-timeout` to 1 min. When an established session times out Jool
  probes it and moves it to the transitory timer
  (`src/mod/common/db/bib/db.c`, `handle_probe`): an idle TCP mapping
  lives established + transitory.
- Jool 4.1.15: `JSTAT_BIB_ENTRIES` and `JSTAT_SESSIONS` are counters of
  the whole instance, every protocol together, kept up to date on every
  insert and removal (`db.c`). `jool stats display --all --csv
  --no-headers` prints them as `NAME,value`.
- nftables 1.1.7 (`src/rule.c`): a `ct timeout` object has a policy for
  TCP and UDP only. ICMP and ICMPv6 entries keep the sysctls
  `nf_conntrack_icmp_timeout` and `nf_conntrack_icmpv6_timeout`.
- nftables 1.1.7 accepts `ct state new add @set { ip6 saddr &
  ffff:ffff:ffff:ffff:: ct count over N } counter drop` on a set with
  `flags dynamic` and no timeout, and `ct timeout set "<name>"` in a
  forward chain (checked with `nft -c` in a user namespace).
- The `net.netfilter.nf_conntrack_*` sysctl keys exist only once
  `nf_conntrack` is loaded; `systemd-sysctl.service` runs after
  `systemd-modules-load.service`, so a module in `boot.kernelModules`
  gets its keys set at boot.
