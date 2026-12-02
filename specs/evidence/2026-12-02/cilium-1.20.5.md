# Cilium 1.20.4 and 1.20.5: what changed for us (round 6, W2)

Read on 2026-12-02. Sources: the GitHub release notes of
[v1.20.4](https://github.com/cilium/cilium/releases/tag/v1.20.4)
(2026-10-23) and
[v1.20.5](https://github.com/cilium/cilium/releases/tag/v1.20.5)
(2026-11-17), the PR bodies linked below, the 1.20.5
`Documentation/operations/upgrade.rst`, and a diff of the committed
manifests `manifests/cilium/1.20.3.yaml` and `1.20.5.yaml` in pkgs
(PR external-systems/pkgs#50).

A release note is a claim. "claimed upstream" means read, not run. A
line says VERIFIED-VM only where a round-6 suite ran it (`run-up.md`,
`run-k.md`).

Newest stable on 2026-12-02: 1.20.5. 1.21 exists only as
`1.21.0-pre.0` to `pre.4`; not adopted.

## 1. Fixes that touch our design

Our profile (pkgs `values.nix`): KPR, native routing, multi-pool, BPF
masquerade, `install-iptables-rules: false`, host firewall off,
`bpf-lb-sock: false`, L7 proxy on (standalone Envoy DaemonSet), BGP
control plane, Node IPAM and LB-IPAM, ClusterMesh with KVStoreMesh,
static CNP path. No WireGuard in Cilium (our WireGuard is FRR's
per-pair links), no IPsec, no L2 announcements, no Gateway API.

| Release | Upstream PR | Fix | Touches us? | Status |
|---|---|---|---|---|
| 1.20.5 | [49091](https://github.com/cilium/cilium/pull/49091) (issue [49019](https://github.com/cilium/cilium/issues/49019)) | After an agent restart, restored endpoints could get only the rules with a wildcard selector (`endpointSelector: {}`); every label-selected CNP and CCNP was missing. Affects 1.20.2 to 1.20.4. | **Yes, safety.** The pod guard `clan-outside-to-pods` (DP-K1) selects by label. If a restored endpoint loses it, an outside sender may reach an unlabelled pod after an agent restart. Round 5 G8 saw no failed requests at restart but did not test the guard then. The upgrade suite asserts the guard at every agent restart. | claimed upstream; see `run-up.md` |
| 1.20.5 | [49942](https://github.com/cilium/cilium/pull/49942) | A Service that asks for a frontend before the old owner releases it stayed unprogrammed (no retry). | Yes: Node IPAM and LB-IPAM address moves; K4 (one address, two claimants). | claimed upstream |
| 1.20.5 | [49936](https://github.com/cilium/cilium/pull/49936) | Removing a backend from one Service terminated sockets that another Service still used. | Low: `bpf-lb-sock: false`, so socket LB and its socket termination are off. | claimed upstream |
| 1.20.5 | [47641](https://github.com/cilium/cilium/pull/47641) | A client that reuses the source port of a closed NodePort or HostPort connection to a local backend timed out (stale reverse NAT). | Yes: NodePort fronts with ETP Local (DP-K2); our probes count conntrack by source port. | claimed upstream |
| 1.20.5 | [49373](https://github.com/cilium/cilium/pull/49373) | BPF map entries leaked for NodePort Services whose external and internal traffic policies differ. | Yes: every outside Service is ETP Local (DP-K2) with ITP Cluster. | claimed upstream |
| 1.20.5 | [48919](https://github.com/cilium/cilium/pull/48919) | Stale load balancer data stayed after a failed BPF reconcile when the Service changed before the retry. | Yes, any Service. | claimed upstream |
| 1.20.5 | [49459](https://github.com/cilium/cilium/pull/49459) | Wrong checksums in ICMP errors Cilium generates (the "no backend" unreachable replies). | Small: our clients get correct "no backend" errors. Not the PMTU path (issue 34380). | claimed upstream |
| 1.20.4 | [48819](https://github.com/cilium/cilium/pull/48819) | Outer ICMP checksum wrong on SNAT of ICMP and SCTP error packets that quote ICMP or SCTP (IPv4). | Small: BPF masquerade of ICMP errors about pings. TCP and UDP quotes were already right. | claimed upstream |
| 1.20.5 | [49430](https://github.com/cilium/cilium/pull/49430) | An egress rule `toServices` + `toPorts` allowed every destination on those ports when the Service did not exist. | No rule of ours uses `toServices` (DP-K7 and DP-K17 use CIDR deny rules). A day-2 policy could; note for GitOps. | claimed upstream |
| 1.20.5 | [49699](https://github.com/cilium/cilium/pull/49699) | DNS egress policy could deny after a destination's identity changed. | No: no FQDN policy in the contract. | claimed upstream |
| 1.20.5 | [49418](https://github.com/cilium/cilium/pull/49418) | Multi-pool IPAM spread pod addresses over several CIDRs instead of filling the oldest first. | Yes: multi-pool. Nodes may now hold fewer allocation blocks; FRR announces fewer per-node blocks (upstream fact "Multi-pool announces each node's per-family allocation blocks"). | claimed upstream |
| 1.20.5 | [49857](https://github.com/cilium/cilium/pull/49857) | The operator waits 30 minutes (was 3) before releasing an IP. | Multi-pool: a released block stays announced longer. Harmless. | claimed upstream |
| 1.20.5 | [48385](https://github.com/cilium/cilium/pull/48385) | The operator exits when its controller manager fails, instead of running with stopped controllers. | Yes: fail loud, then restarted by Kubernetes. | claimed upstream |
| 1.20.5 | [47712](https://github.com/cilium/cilium/pull/47712) | CiliumCIDRGroup update now sets the resource version. | Only if a day-2 owner uses CIDR groups. | claimed upstream |
| 1.20.4 | [48938](https://github.com/cilium/cilium/pull/48938) | LB-IPAM sharing index not updated on a Service upsert with unchanged allocations. | Low: no shared LB addresses in the contract. | claimed upstream |
| 1.20.4 | [48897](https://github.com/cilium/cilium/pull/48897) | Envoy xDS listener handling across restoration, address changes and rejected updates. | Yes: Envoy runs (L7 proxy on), restored at every agent restart. | claimed upstream |
| 1.20.4 | security | Go 1.26.10: the compromised eMudhra intermediate CA certificates are no longer trusted (CVE-2026-111943). | Yes: every image. Reason enough to leave 1.20.3. | claimed upstream |
| 1.20.5 | [49266](https://github.com/cilium/cilium/pull/49266) | NOTRACK iptables rules for tunnel traffic scoped to local addresses. | No: `install-iptables-rules: false`, native routing. | n/a |
| both | WireGuard (48664), IPsec (49245, 49883, 49827, 49446), ENI and Azure IPAM, L2 announcements (49645, 48138), Gateway API (49525, 49504, 49354), Hubble (49712, 49427, 46585), bandwidth manager (49653) | — | No: features we do not run. | n/a |

Searched and not found in either release: tcx, netkit, DSR, Maglev,
`static-cnp-path`, ip-masq-agent, KVStoreMesh, host firewall, source
ranges, admission, BGP control plane.

## 2. Our open Cilium issues

| Issue | State on 2026-12-02 | In 1.20.5? |
|---|---|---|
| [cilium#34380](https://github.com/cilium/cilium/issues/34380): ICMP frag-needed from the world for a LoadBalancer VIP never reaches the pod (DP-F28, L10, R5-4) | open | **not fixed**. The fix PR [46993](https://github.com/cilium/cilium/pull/46993) ("Handle fragmentation needed / packet too big for Layer 4 Services") is open, not merged. The MSS clamp (review O1) stays needed. Round 6 K2 measures it on 1.20.5. |
| Upstream fact "For some seconds after an agent restart a device may hand packets for local pods to the stack" | — | unclear. Nothing in the notes names it. 49091 is about policy, not delivery. |
| Upstream fact "A LoadBalancer Service with a `loadBalancerClass` that no controller serves ... `cilium clustermesh status` cannot read such a Service" | — | not fixed (nothing in the notes). |
| Upstream fact "`cilium status` can return while the agent DaemonSet is not rolled out" | — | not fixed (nothing in the notes); the upgrade suite waits with `kubectl rollout status`. |
| DP-K rows marked `broken` (K1 to K23) | — | none depends on a Cilium bug. Each is a design gap of ours with a fix that held (admission, static CNP, firewall matrix, ip-masq-agent). DP-K8 (ClusterMesh needs ip-masq-agent) is Cilium behaviour by design, unchanged. |
| New: issue 49019 (restored endpoints lose label-selected rules) | closed by 49091, in 1.20.5 | **fixed upstream**. It may have touched DP-K1 on 1.20.3; see section 1. |

## 3. Changed defaults, options and CRDs (1.20.3 → 1.20.5)

The two committed manifests differ in 165 diff lines: the chart label,
image references, config checksums and the two lines below.

| Object | Key | 1.20.3 | 1.20.5 | Meaning |
|---|---|---|---|---|
| ConfigMap `cilium-config` | `envoy-xds-mode` | `"ads"` | (absent) | The agent defaults a missing key to `split`. The 1.20.3 chart set `ads` for new 1.20 installs; from 1.20.4 the chart's default is null ("Cilium Agent defaults missing option to `split` to keep upgrades in the legacy mode", chart `values.yaml` `envoy.xdsMode`). So our upgrade switches Envoy from ADS to split xDS. |
| ConfigMap `cilium-envoy-config` | `bootstrap-config.json` | `dynamicResources.adsConfig` + `cdsConfig.ads` / `ldsConfig.ads` | `cdsConfig.apiConfigSource` and `ldsConfig.apiConfigSource` (gRPC to `xds-grpc-cilium`) | The Envoy side of the same switch. The Envoy DaemonSet must restart with the new bootstrap; a mixed agent/Envoy pair runs during the rollout. |

No other ConfigMap key, no RBAC rule, no CRD and no Helm value of our
profile changed. The chart ships no CRDs (the operator installs them).

Proposal for the owner (not done): pin `envoy.xdsMode` in pkgs
`values.nix` so a chart default never flips it again. `split` keeps
1.20.5's behaviour; `ads` keeps 1.20.3's. The upgrade suite shows
whether the flip costs anything.

## 4. Upgrade notes (1.20 docs)

- Upstream's answer to "the new image is not on the node yet" is the
  **pre-flight** DaemonSet (`preflight.enabled=true`): it pre-pulls the
  new image on every node before the agents roll. Without it an agent
  can sit in `ErrImagePull`. Our nodes are airgapped (no registry), so
  pre-pulling means: the next release's tarballs are on the node before
  the manifest changes. See `run-up.md` for whether this bites.
- Patch upgrades inside a minor need no `upgradeCompatibility`.
- Rollback: `kubectl rollout undo daemonset/cilium`. Not tested (no
  downgrade test in this round).
