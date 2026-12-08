# Part 2: the implementation plan

Status: **building** (the owner's go: 2026-12-03). Decisions: §4. The
branch is `part2`; the contract's `Today` column says what has landed.

- Code today: main at `4214cb3` (Cilium 1.20.5, D80, D81, 59 suites).
- Work list: `specs/data-plane-contract.md` (clauses `DP-…`).
- Facts: `specs/review-2026-11-29.md`, `specs/review-2026-12-01.md`,
  `specs/evidence/` (six probe rounds, 32 probe branches).
- Designs: `specs/edge-ecmp.md`, `specs/host-services.md`,
  `specs/floating-ip.md`, `specs/use-cases.md`.

## 1. The outcomes this plan must keep true

These are the owner's words, collected from every round. Each slice in
§6 names the outcome it serves. A slice that serves none goes.

| # | Outcome | Measured by |
|---|---|---|
| O-1 | **Safe.** A packet's source proves who sent it. Closed by default. A missing guard closes the machine. | The hostile suites, each verdict with a control |
| O-2 | **Stable.** No daemon aborts. A restart, a reboot, an upgrade and a deploy lose nothing where a second path exists. A bad network change rolls back. | 0 aborts in every suite; drain and upgrade loops with 0 failed requests; the netif decision table |
| O-3 | **Efficient** (the owner's "performant"). Shortest path, no loop, one encryption, no overlay, no state on relays. | Hop matrix, do-not-fragment matrix, conntrack flat under relay |
| O-4 | **Usable.** Typed options only. A wrong fleet fails at evaluation with a clear message. No hatch that can turn a guard off. | nix-unit refusals; no free-form option left |
| O-5 | **Honest tests.** A pass means the behaviour ran. A partial run is partial. | `checks.contract`, the suite kernel, the runner |
| O-6 | **One design per topic.** Removed things are gone from code, specs and docs. | The deletion list of §6 slice 2 |
| O-7 | **Few VM runs.** Static gates per slice. One full run at the end. Only failed suites rerun. | The PR body |
| O-8 | Never deploy. Never push to main. `home` gets its own PR. | — |

## 2. The components and how they meet

### 2.1 The layers

```text
 day-2 (GitOps, not ours)   ingress, certs, Flux, CSI, external-dns, the push agent
 ─────────────────────────────────────────────────────────────────────────────────
 host services (new)        monitoring (Prometheus, Grafana, Alertmanager, node exporter)
                            floating-ip (decider + provider), later: edge host backends
 ─────────────────────────────────────────────────────────────────────────────────
 kube (k3s, rke2)           distro + etcd, HAProxy on loopback, the kubenix bundle,
                            Cilium (eBPF datapath, LB-IPAM, BGP, ClusterMesh, policies),
                            admission policies, the kube guard, the firewall matrix
 ─────────────────────────────────────────────────────────────────────────────────
 public entry (new)         edge ECMP: border VRF, edge tunnels, per-entry reply tables
 ─────────────────────────────────────────────────────────────────────────────────
 routed-fabric              WireGuard link per pair, FRR (bgpd, bfdd, zebra, staticd),
                            link contracts, the fabric guard, fabric-drain
 ─────────────────────────────────────────────────────────────────────────────────
 edge of a LAN / IPv4       router (zones, kea, CoreRAD, CoreDNS, NAT44)
                            nat-gateway (Jool NAT64 in a namespace) + CLAT on clients
 ─────────────────────────────────────────────────────────────────────────────────
 netif + modes              IfState (static), dhcpcd (leases, PD), iwd (Wi-Fi),
                            NetworkManager (desktop modes), resolved, the guard
 ─────────────────────────────────────────────────────────────────────────────────
 shared                     nftables tables, the forward table, the verifier and
                            lockdown, the tcx source filter, clan vars, exports
 beside all of it           remote-builder (Nix over ssh-ng); Tailscale (registry owner)
```

### 2.2 Each component: its job and who it talks to

| Component | Job | Owner (service) | Talks to |
|---|---|---|---|
| **IfState 2.5.1** | The only writer of static links, addresses, routes and rules. Also WireGuard links, VRFs, veths, namespaces. | netif (base), every service adds its own objects | The kernel. Other daemons' objects are named in the ownership registry so it leaves them alone |
| **dhcpcd** | DHCPv4, DHCPv6, prefix delegation on declared links | netif | Writes leases; netif's hook installs routes (host routes only, DP-N7) |
| **NetworkManager, iwd** | Desktop modes; Wi-Fi in every mode | modes, netif | Gets the same DHCP policy and per-link sysctls as IfState links (DP-N7, DP-N11) |
| **netif guard** | One network transaction: apply, verify, commit or roll back | netif | Proves the deploy link alone, other paths before and after (DP-N1 to N6) |
| **WireGuard** | One encrypted link per fabric pair. Also edge tunnels (outside sources) | routed-fabric, edge | AllowedIPs come from the link contract |
| **FRR bgpd** | Reachability: fabric loopbacks, pod blocks, Service VIPs, entry anchors | routed-fabric (the only owner of FRR text) | eBGP to each neighbour over its WireGuard link; one session to the local Cilium on `::1` |
| **FRR bfdd** | Fast failure detection on every fabric and edge session | routed-fabric | Timer profile `site` or `wan` |
| **FRR zebra, staticd** | Installs routes; per-entry reply tables; fail-closed floors | routed-fabric, edge | Zebra owns its next-hop groups (nothing else may edit them) |
| **Link contract** | One record per link: allowed sources and destinations | routed-fabric | Renders three things that must agree: WireGuard AllowedIPs, FRR prefix lists, nft sets (DP-F1) |
| **nftables** | The fabric guard, the kube guard, the firewall matrix, the forward table, the border guard, lockdown | each service its own table | Never sees a packet Cilium delivered first: hence the tcx filter |
| **tcx source filter** (new) | Drops inside sources on outside links, ahead of Cilium | kube (shared lib) | Reads the network header, so it works on Ethernet and WireGuard links (DP-S1) |
| **Verifier and lockdown** (new) | Notices a missing guard or filter, closes the machine, restores the guard | shared lib | Every service with a guard table registers it (DP-H3, DP-S5) |
| **k3s / rke2** | The Kubernetes distro. One implementation, two distro records | k3s, rke2 | etcd; the API through HAProxy on loopback; airgap images |
| **kubenix bundle** | The bootstrap manifests: Cilium, CoreDNS, policies | kube | Applied by every server, re-applied on a timer (DP-K10) |
| **Cilium datapath** | Pod networking, native routing, kube-proxy replacement, masquerade | kube | Devices from `node_transport`; pod MTU from the fabric link MTU |
| **Cilium LB-IPAM** | Hands out LoadBalancer addresses from pools. One owner per address and port | kube | Pools: fabric (private, default), public by label `clan.lol/pool` (DP-K21) |
| **Cilium BGP** | Announces pod blocks and VIPs to the node's own FRR | kube | FRR re-announces by the link contracts; ETP Local means only nodes with a backend announce |
| **Cilium policies** | The pod guard, scrape rules, egress denies. Deny rules only | kube | Files on every node (`static-cnp-path`) and API objects (DP-K1, K10) |
| **ip-masq-agent** (new) | Pods keep their address toward fabric members and mesh peers | kube | Fixes ClusterMesh (DP-K8) and pods to members (DP-K25) with one mechanism |
| **ClusterMesh** | Pods and Services across clusters | kube | Reached on a private fabric VIP or node port; never a cloud LB |
| **Admission policies** | Service sources, ETP Local, annotation allowlist, pool rules, host-port rules | kube | Mutating + validating; bound in every namespace |
| **HAProxy** | Each node reaches the API through its own loopback | kube | Lists every server |
| **Jool NAT64** | IPv4 reach for IPv6-only machines | nat-gateway | In its own namespace, born guarded, client allowlist inside (DP-G1, G3) |
| **CLAT + follower** | A client's IPv4 stack over IPv6; follows a live gateway by a beacon | nat-gateway | Three modes: own gateways, a provider's prefix, mapped (DP-G5) |
| **router** | Zones, DHCP (kea), RAs (CoreRAD), DNS (CoreDNS), NAT44, default deny between zones | router | Reads netif zones. `fabric = true` zones enter the fabric with a source check (DP-S2) |
| **edge** (new) | A public entry address spreads over every node with a ready backend, client address kept | edge (see decision P1) | Border: VRF, BGP over edge tunnels, L4 hash, border guard, notrack, MSS clamp, BFD. Backend: per-entry reply table |
| **floating-ip** (new) | Moves a provider's floating address to a healthy border | floating-ip | Kubernetes Lease lock; provider program (hcloud, hrobot, fake); exports the address to kube and edge |
| **host_service export** (new) | An app on a host says what it scrapes and what pods may reach | any app service | kube renders rows, policies and admission; the fabric renders routes |
| **monitoring** (new) | Prometheus, Alertmanager, Grafana, node exporters as systemd services | monitoring | First consumer of `host_service`. Push by default; direct pod scrape off by default |
| **Docker, Podman** | Containers beside all of this | not ours; we render guards | Host network for anything that talks inside; range check; our forward table |
| **remote-builder** | Remote Nix builds | remote-builder | Its own sshd per instance; no part of the data plane |
| **clan vars** | Bootstrap secrets only: CAs, tokens, WireGuard keys, builder keys | each service | Never in the store |
| **Exports** | How services meet: `node_transport`, `routed_fabric`, `kube_cluster`, `fabric_origin`, `floating_ip`, `host_service`, off-limits ranges | each service | One schema version each; every reader checks it (DP-E2) |

### 2.3 How a packet travels (the paths the suites must prove)

| Path | Hops | Guards on the way |
|---|---|---|
| Pod to pod, one node | Cilium only. Never leaves the node | — |
| Pod to pod, two nodes | Cilium → FRR route → WireGuard link → (spine) → WireGuard → Cilium | Link contracts; pod guard at the far pod. No overlay, one encryption per link |
| Fabric client to a private Service | Leaf → spine → node with a backend (ETP Local) | Routes by access level; Service source ranges; the client is its own source class |
| Outsider to a public Service | Provider → border uplink → VRF ECMP → edge tunnel → backend node's Cilium → pod. Reply: pod → `from <entry>` table → edge tunnel → border → provider | Border guard, notrack, MSS clamp, tcx filter on the edge tunnel, `clan.lol/outside=allow` on the backend |
| Outsider to anything else | Dropped at the first machine | Firewall matrix, kube guard, pod guard, tcx filter |
| Pod to the Internet (IPv4, IPv6-only node) | Cilium masquerade → node CLAT → NAT64 gateway | Pods cannot create translator state unless declared (DP-K7, G1) |
| Pod to a host service | Pod → (fabric) → host. Source = the pod's own address | Egress deny by namespace label; one firewall row on the host |
| Host scrapes pods | Member → fabric → pod | Pod routes for that member only; three deny rules together |
| Zone guest to a private Service | Zone link (a Cilium device on a kube router) → VIP | Zone source check; the Service names the zone |
| Deploy (SSH) | Underlay only, never a fabric address | The netif guard proves this link alone |

## 3. What part 2 builds

### 3.1 In scope

Every clause of the contract that is `broken`, `planned` or `built`
without proof, plus what the owner added later:

| Area | Clauses | New things |
|---|---|---|
| Sender truth | DP-S1 to S6 | The tcx filter, the border guard, the zone source check |
| Fabric | DP-F3 to F5, F9 to F11, F16, F18, F21, F22, F31 | Aggregates, stable list names, max-prefix, notrack relay, MTU −80, link-up reapply, `fabric-drain`, no DelayOpen |
| Edge ECMP for kube nodes | DP-F23 to F29, S6, L9 to L11 | Border, edge tunnels, reply tables, entry kinds `routed`, `floating`, `translated` |
| Kube packets and guards | DP-K1 to K25 (K26 withdrawn) | Policy files, ETP Local, LB-IPAM pools only, ip-masq-agent, typed options, verify step, drain |
| Host services | DP-K20, K24, K25; `host-services.md` §7 | The `host_service` export, admission rules, Docker and Podman rules |
| Monitoring | `host-services.md` §9 | The `monitoring` service |
| Floating address | DP-K22 | The `floating-ip` service |
| Routers and translators | DP-G1 to G5, G7, G8, K7, K23 | Allowlist, fixed ICMP id, born guarded, provider CLAT, WAN RA, deploy port |
| netif and modes | DP-N1 to N11 | Hybrid guard, pending marker, DNS in the bundle, NetworkManager policy |
| Forwarding hosts | DP-H1 to H3 | One forward table, the verifier |
| remote-builder | DP-B1 to B3 | Own sshd, trust modes, a slice, its first VM suite |
| Evaluation | DP-E1 to E3 | Exported fleet checks |
| Test honesty | DP-T1 to T7 | `checks.contract`, the suite kernel, daemon-abort check |
| Upgrade | R6-2 | `bootstrap-apply` after the image import |

### 3.2 Removed (code, specs, docs, suites)

Node IPAM · pool mode `external-class` · the node's own address as a
pool · `configOverrides` · `firewall.trust` · `distroDefaults` ·
`adjacencies.<r>.extraPrefixes` · `mesh.exposure = external-load-balancer`
and the two `-clustermesh-external` suites · the fabric border's
upstream BGP peers and owned prefixes (the tunnel stays as the edge
tunnel) · `timers delayopen` · the `gateway-dual-wan` suite · the
fixture CLAT and fixture translator · the "Kubernetes off" idea ·
`specs/target-design.md`, `specs/design-*.md`, `specs/probes/`,
`specs/probe-plan.md` (removed in slice 0) · about 170 code comments that cite old spec
sections (repointed to `DP-…`).

### 3.3 Not in part 2

| Item | Where it goes |
|---|---|
| Edge ECMP to systemd services and containers (`edge-ecmp.md` §9) | Its own round after part 2 (owner, O2) |
| The `home` change for remote-builder | Its own PR, by the owner's go. The PR body lists every home-side step |
| Control domain (D30, D38, D43), dual WAN (G16, G17), provider BGP entries | Stay `planned` |
| The FRR upstream report | The owner, later. No agent files, forks or posts |
| Headscale, NetBird, Pangolin services | Later consumers of `host_service` and `edge` |
| Field checks on real Hetzner machines | After the merge (§9) |

## 4. Decisions (owner, 2026-12-03)

All ten are decided. Nothing in this plan waits for an answer.

| # | Topic | Decision |
|---|---|---|
| P1 | Where edge ECMP lives | A new `edge` service now, roles `border` and `backend`. Kube nodes are its first backends. The later round adds host and container backends |
| P2 | One PR or two | One PR (O4). Fallback only if the three new services hold the rest back in the full run: they move to a second PR |
| P3 | Probes before the build | **Approved and run:** probes W and X (§7.1). Evidence: `specs/evidence/2026-12-03/run-w.md`, `run-x.md` |
| P4 | `floating-ip` without Kubernetes | Dropped. The lock is a Kubernetes Lease; the service needs a cluster |
| P5 | Suite evaluation before a merge | A local gate (`vm-test --check` on every suite, in the PR body). CI builds one minimal config per service |
| P6 | remote-builder | Untrusted by default, CI key off, own sshd on its own port, a slice. **No old behaviour is kept** (owner: "no need to preserve"): no `trusted` default, no alias for the old host key. The owner updates the client machines when the `home` PR merges |
| P7 | The helm controller | **Not used in any cluster. It stays disabled** (owner). k3s: off by its flag. rke2 cannot switch it off (§7.1, W1), so part 2 makes it inert there and proves it |
| P8 | Merging | Auto-merge is approved for the build phase, for `pkgs` and `clanServices`. Never a deploy |
| P9 | Probe branches | Deleted after the part 2 PR merges |
| P10 | Raw evidence on main | Reports, patches and raw lines all merge with the PR |

## 5. Before the clanServices PR: one pkgs PR (auto-merge approved)

| Change | For |
|---|---|
| Cilium profile: `ipMasqAgent.enabled` with its ConfigMap mount; `bpf.lbExternalClusterIP = true`; the `static-cnp-path` argument and its host path mount | DP-K8, K25, F21, K1, K10. The chart is never re-run in clanServices (D26), so these must be in the committed render |
| `vm-test` runner: a partial run (`VM_PHASES`) is recorded as partial; the phase filter survives a `try:` body | DP-T3 |
| `vm-test` runner: a limit on parallel evaluations (`--all` ran this 32 GiB workstation out of memory) | The one full run must not die in preparation |
| The previous Cilium release stays shipped beside the default | The upgrade suite (D81) |

Order: pkgs PR → merge queue → `nix flake update org-pkgs` and
`sync-locks` as the first commit of the clanServices branch.

## 6. The clanServices PR: slices

One branch `part2` from `origin/main`, one worktree. Each slice is one
or a few commits. Each slice ends with: `git add -A`, `fmt`, `check`,
`vm-test --check` on the suites it touched, and a build of their test
drivers (catches Python lint that `--check` misses). **No boots.**

Every slice changes spec, code, nix-unit, suites and `documentation/`
together.

| # | Slice | Clauses | Prototype to start from | Proof (suite or check) | Outcome |
|---|---|---|---|---|---|
| 0 | **Specs first.** Merge the spec restructure and evidence of branch `probes-2026-11-30` onto main (7 files conflict: `SPEC.md`, `AGENTS.md`, five doc pages). Port D80, D81 into `specs/decisions.md`. Apply the corrections of `review-2026-12-01.md` §4. Turn every "proposed" row into a decided one. Add DP-K24, K25. Add the upstream facts of §8 there. Drop the probe phases that came with the branch | all | the branch itself | `checks.spec-headings`, docs build | O-6 |
| 1 | **Test honesty.** One verdict and control kernel in `tests/suite-lib.nix`; a suite with zero verdicts or a failed control fails. Every suite fails on a daemon abort (FRR, Cilium agent, distro). `checks.contract`. Coverage counts test leaves. Version gate. One minimal config per service built in `checks` | DP-T1, T2, T4 to T7 | `2026-11-29/probe2-builder-tooling.patch` | A self-test suite; check self-tests | O-5 |
| 2 | **Deletions** (§3.2). Typed options replace `configOverrides` (`kubelet-arg`, `disable`, `kube-apiserver-arg` are the only keys in use) | DP-K12, K6, F9, N10, Q2, Q4, T8, T11, T14 | — | nix-unit: each removed option is refused | O-4, O-6 |
| 3 | **Shared guards.** The forward table from `forwardLinks`. The verifier loop and lockdown table (`RestartSec` ≥ 2 s; never stops sshd). The tcx source filter, built at Nix build time, network-header variant, counted by the verifier | DP-H1 to H3, S1, S5 | `2026-11-29/probe2-sender-truth.patch`; `st_tcx_net` on `probes-2026-12-01-g`; `run-j.patch` | `<distro>-hostile`, `hostile-fabric`, `hostile-router`, `nat-gateway-hostile` | O-1 |
| 4 | **Fabric.** No DelayOpen. Stable prefix-list names, edited in place. `maximum-prefix` per family. Unreachable aggregates and the egress set for the whole contract (IfState). `notrack` for relayed traffic. Fabric links exempt from reverse-path filtering. Eval assertions against underlay, endpoints and deploy targets. Routes by access level; `admin` gets Service CIDR routes. Link MTU = underlay − 80. Reapply one link on link up. `fabric-drain` (graceful-shutdown, 3 s, BFD admin down; `PartOf=frr.service`; `StartLimitIntervalSec=0`). Pod routes for named members | DP-F3 to F5, F9 to F11, F16, F18, F21, F22, F31, E3 | `probe2-fabric.patch`, `run-k`, `run-l`, `run-m`, `run-s`, `run-t` patches; `probes-2026-12-02-k` (`frr.nix`) | `routed-fabric` (cut-and-return loop, hop and do-not-fragment matrices, drain), `routed-fabric-fail-closed`, `hostile-fabric` | O-1, O-2, O-3 |
| 5 | **netif and modes.** Hybrid guard with "unchanged passes". Pending marker, rollback on SIGTERM, recovery at start. DNS in the bundle. Honest status words. Lease addresses as host routes; the hook installs the table default. NetworkManager: connection settings, the dispatcher hook for a default-owning link, per-link sysctls. The pre-switch check compares managers. Guard roles replace `required` | DP-N1 to N11 | `probe2-netif.patch`, `run-i`, `run-n`, `run-y` patches (`probes-2026-11-30-y`: `apply.py`, `host.nix`) | `netif-guard` (the decision table, every row a real switch), `netif-transaction`, `netif-dhcp`, `netif-hostile` in both modes, `netif-modes`; `checks.netif-guard-logic` | O-2, O-1 |
| 6 | **Router and translator.** Client allowlist inside the translator namespace; the health check gets its own source, one fixed ICMP id and its own pool range. Born guarded. The beacon answers the clients' prefix. `provider` CLAT mode; fixtures deleted. The router opens the real sshd ports on the deploy link; `deployZone`. `accept_ra_pinfo = 0` on a DHCPv6 WAN; zone table ahead of `main`. Zone source check. `fabric = true` zone links are Cilium devices on a kube router. Off-limits ranges exported | DP-G1 to G5, G7, G8, S2, K7, K23, Q5 | `probe2-gateway.patch`, `run-a`, `run-u` patches | `nat-gateway`, `nat-gateway-hostile`, `nat-gateway-failover`, `nat-gateway-kube`, `netif-v6only`, `<distro>-v6only`, `router`, `hostile-router`, `router-kube` (k3s and rke2) | O-1, O-2 |
| 7 | **Kube guards and packets.** The pod guard as a file on every node and as an API object. ETP Local by a mutating policy, required by a validating one. Source rules bound in every namespace. Annotation allowlist. Every server applies the bundle on its own deploy; a verify step proves the guards by a refused dry-run. Default ranges without the member list. LB-IPAM pools only; public pools by label; the pool rules. ip-masq-agent with the native ranges and fabric loopback pools. `admin` reaches ClusterIPs. Client and admin leaves as a Service source class. Metadata egress deny. No cloud flags; node name = machine name. No helm controller (P7): every packaged chart and add-on disabled on both distros, the `helm.cattle.io` refusal policy on rke2, `disable-cloud-controller` on k3s. The restore timer on every server (create what is absent, never update; it also re-judges Services and reports). `bootstrap-apply` after the image import. Kube drain: a logind delay inhibitor on servers, the kubelet's graceful shutdown on every node | DP-K1 to K5, K8 to K19, K21, S4, F19, F21, F22, R6-2 | `probe2-kube-guards.patch`, `run-b`, `run-f`, `run-l3`, `run-r`, `run-t`, `run-z` patches; `probes-2026-12-02-u` (`bootstrap.nix`, suite parameters `servers`, `rollback`) | `<distro>-hostile` (forged, cross-node, delete-each-guard, annotations, `kube-system`), `<distro>-single`, `-join` (two machine classes, late member), `-ha`, `-decider` (rke2 too), `-data-plane`, `-clustermesh*`, `-cilium-upgrade` (three servers, rollback), `rke2-v6only` (CIS profile) | O-1, O-2, O-4 |
| 8 | **Edge ECMP** (per P1). Border: uplink out of Cilium's devices, VRF, self link, BGP over edge tunnels with BFD and `maximum-prefix`, steering rules, unreachable entries, border guard, `notrack`, MSS clamp 1240 / 1220 with a per-entry option, proxy ARP/NDP for an on-link provider, masquerade for its own pods, drain covers the VRF instance. Backend: per-entry tables through the anchor, `from <entry>` rules, blackhole floor at distance 250. Entry kinds `routed`, `floating`, `translated` (the home prefix). Eval: no pool holds a node's own address; one owner per entry address and port | DP-F23 to F29, S6, K21 | `2026-12-01/run-e.patch`, `run-gh.patch`; `probes-2026-12-01-g` | New `<distro>-edge`: spread, client address, reply path against anti-spoofing, forged sources, conntrack flat, small-hop downloads, backend cut within the BFD bound, holder move, unused entry refused. The G7 cases in `<distro>-hostile` | O-1, O-2, O-3 |
| 9 | **floating-ip.** The service, the decider, the hcloud, hrobot and fake providers (one Python package), the `floating_ip` export, the provider contract test in `checks`. Health on a border: Ready and one ECMP path. `move` timeout over 110 s for Robot | DP-K22, L11 | `probes-2026-11-30-q` (`services/floating-ip/floating_ip/*.py`) | New `floating-ip` suite with the fake provider (crash, backend loss, partition, API outage, rollout); `checks.floating-ip-contract` | O-2 |
| 10 | **Host services.** The `host_service` export. Matrix rows. Eval errors (no fabric role, cluster ports, two owners). Two admission policies for host ports. The egress deny and the three scrape objects as files. Docker: daemon default bind, range check, our forward table. Podman: range check, forward table, eval error for a non-loopback publish. A guard unit on a timer for hand-made container networks (`run-x.md` H11) | DP-K20, K24, K25; `host-services.md` §3 to §8 | `run-q`, `run-s`, `run-v` patches; `probes-2026-12-03-v` (`probe-hs/*.py`) | New `<distro>-host-services`: run S's matrices as assertions, both families; `netif-containers` extended | O-1, O-4 |
| 11 | **monitoring.** Roles `server` and `target`. Listeners on the fabric loopback. Node exporters and Cilium metrics direct. Push for pods by default; direct pod scrape off by default (scrape token as a clan var, an API row). Grafana secrets as clan vars. A reference manifest for the in-cluster agent in the docs | `host-services.md` §9 | `probes-2026-12-03-v` (`monitoring.py`) | New `monitoring` suite: targets up, push survives an outage, nothing else reachable | O-4 |
| 12 | **remote-builder.** Own sshd per instance (own port, own key, `HostKeyAlias`); alias `<instance>-<server>`. Trust modes named. CI key off by default. A slice. Emulated systems without `kvm`. `nix.settings` with `mkDefault` | DP-B1 to B3, L5, L6 | `probe2-builder-tooling.patch` | New `remote-builder` suite: forged path refused, two instances beside the machine sshd, an honest build | O-1, O-2 |
| 13 | **Fleet checks.** Exported checks for every consumer; every reader checks its schema version | DP-E1, E2 | — | nix-unit | O-4 |
| 14 | **Gate and run** (§8) | — | — | — | O-7 |

Slice 2 as built: `configOverrides` (typed `kubelet.args` and
`apiServer.args` with a flag allowlist), `distroDefaults`, the ignored
distro keys, netif `firewall.trust`, `adjacencies.<r>.extraPrefixes`. A
deletion that is half of a rebuild goes with the slice that rebuilds the
same code, so nothing is touched twice: Node IPAM, `external-class`, the
node-address pools and `mesh.exposure = external-load-balancer` with
slice 7; the fabric border with slice 8; `timers delayopen` with slice
4; the fixture CLAT and translator with slice 6; the old section numbers
in code comments with slice 13.

Order rule: 0, 1, 2 first. Then 3. Slices 4 to 7 depend on 3 and are
built in this order because each consumes the one before (netif facts →
fabric → gateway → kube). Slice 8 needs 4 and 7. Slices 9 to 11 need 8
and 7. Slice 12 is independent.

## 7. Risks, said plainly

| Risk | What I do about it |
|---|---|
| **The fixes never ran together** (R5-10). Putting two together already found one hole (the filter on WireGuard links). The owner chose one run at the end and accepted the risk | Slices are ordered so each builds on the one before. Every suite uses the same kernel and fails on a daemon abort. Expect a fix-and-rerun loop on failed suites after the full run; I report the count |
| **Edge ECMP was proven as a test-script prototype**, not as service code rendered through IfState and FRR | The suite `<distro>-edge` repeats the probe's cases one to one. This is the slice most likely to need reruns |
| Mechanisms that had no VM fact | **Closed by probes W and X** (§7.1), except three with no unknown mechanism (two monitoring servers, the netif manager check DP-N9, a builder bound per instance): proven in the full run |
| The PR is very large (about 23,000 lines of service code and 25,000 of suites exist today; most files change) | One commit per slice with its own message, so the history reads slice by slice before the squash |
| Suite evaluation memory on this workstation | The runner limit in the pkgs PR; other sessions closed during the run |
| CI's `nix-unit` step is near its memory limit | New nix-unit tests stay cheap; if CI is killed, that is a pkgs CI change, not a skipped test |
| Three specs disagree after round 4 | Slice 0 fixes them before any code |

### 7.1 Probes W and X (2026-12-03, four boots, all recorded)

Evidence: `specs/evidence/2026-12-03/run-w.md`, `run-x.md`. Branches
`probes-2026-12-03-w` (from main) and `probes-2026-12-03-x`.

| Question | Result | Goes into |
|---|---|---|
| Why does the helm controller run? | Nobody chose it. k3s obeys `disable-helm-controller`. **rke2 has no such flag** (upstream drops it) and installs four of its own charts through the controller on our clusters today: `rke2-gateway-api-crd`, `rke2-runtimeclasses`, `rke2-security-responder`, `rke2-snapshot-controller-crd` | W1 |
| Can it be made inert on rke2? | **Yes, held.** (1) Disable every packaged chart: no HelmChart, no helm Job, no helm pod, cluster healthy. (2) An admission policy refuses every `helm.cattle.io` create and update, in every namespace and from rke2's own manifests directory; a delete still works. The controller process itself cannot be switched off in rke2: it has nothing to act on | slice 7 |
| The verify step (DP-K11) | Holds on both distros. A refused dry-run proves the guard; a listed policy does not | slice 7 |
| Every server restores a guard (DP-K10) | Holds, about 1 s, also with the init server away. **Design rule found:** a timer must only create what is absent. A full apply on a timer lets a server with the old bundle undo the new one during a rolling deploy (shown) | slice 7 |
| Services admitted while a guard was away (DP-K13) | A dry-run replace of every Service finds them. Defaults by range are admitted once the allowed set holds the fabric pools | slice 7 |
| `maximum-prefix` on edge sessions (R5-12) | Holds: a flooding backend is torn down alone, 0 of 128 requests failed, back by itself after a minute | slice 8 |
| A guard for container networks made by hand | Holds as detection for Docker and Podman. Docker events as a trigger are not proven: a timer | slice 10 |
| New: k3s keeps its embedded cloud controller add-on (`ccm`), `gateway-api-crd` and `runtimes` | Found in run W 1 | slice 7: `disable-cloud-controller` (DP-K16); the two plain add-ons disabled as well, so both distros ship no packaged add-on |
| New: two config keys are ignored (`disable-apiserver-lb` on a k3s server, `cluster-init` on rke2) | Found in runs W 1, 2 | slice 2: remove them; every suite fails on an "Unknown flag" line of the distro |

What the owner should know about "disabled" on rke2: the Gateway API
CRDs, the snapshot CRDs and the RuntimeClasses go away with the charts.
They become day-2: whoever installs a Gateway or a CSI snapshotter
brings its own CRDs.

## 8. The gate, the one full run, the PR

1. Every slice: `git add -A`, `fmt`, `check`, `vm-test --check <suite>`
   for touched suites, driver builds.
2. Before the run: `vm-test --check` on every suite, one process each.
3. One run: `vm-test --all --remote --rebuild --quiet` on euc-hel-0.
4. Failed suites only: fix, rerun alone. A pass after a failure beside
   others is `PASS(!)` and is reported as timing-sensitive.
5. The PR body: what ran, each result, every suite's verdict, the
   reruns, the home-side steps for remote-builder, the field checks.
6. `checks.contract` must show every clause `proven`, or a stated
   limit. A clause that stays `built` or `planned` is listed by name.
7. Merge: decision P8. Never a deploy.

Suites after part 2: 59 today, minus 3 (`gateway-dual-wan`, two
`-clustermesh-external`), plus 9 (`k3s-edge`, `rke2-edge`,
`k3s-host-services`, `rke2-host-services`, `floating-ip`, `monitoring`,
`remote-builder`, `router-kube-rke2`, the kernel self-test): 65.
`routed-fabric-transit` is rewritten for the edge tunnel or folded into
the edge suites.

## 9. After the merge

- The `home` PR for remote-builder (owner's go).
- Field checks on real machines: a Hetzner failover IP without the
  address on an interface; Hetzner's source filtering; a Cloud floating
  IP (routed or on-link); the real time of one Robot switch;
  `floating-ip-hcloud check` and one move; AT&T prefix delegation;
  jumbo frames; the CSI drivers without a CCM.
- The `edge` round for systemd and container backends.
- Delete the probe branches and worktrees (P9).
- Regression protection: the owner adds it when the design is frozen.
