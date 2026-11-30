# Run B: rke2 lifecycle (probes 3 and 4)

- Branch `probes-2026-11-30-b` (from `data-plane-contract` + `2026-11-29/probe2-kube-guards.patch`).
- Suites: `rke2-decider` (stock, first boot ever), `rke2-probe-mesh-cis`
  (ClusterMesh, both clusters `profile = "cis"`, phase `probe B4`).
- Probe 4 fix under test: fix 2, `enable-masquerade-to-route-source = true`
  (the listed address becomes true). Fallback in the same run: fix A
  (admit the fabric link range), only if fix 2 fails.

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1 | `rke2-probe-mesh-cis` | probe defect, no VM booted | driver lint F541 (an f-string with no placeholder). Not a result. Fixed in `0868a04`+1. |
| 2 | `rke2-decider` | **passed** (1369 s, script 495 s), rke2 v1.37.1+rke2r1 | first boot ever; every phase green (raw: `run-b-decider-1.txt`) |

### Probe 3 verdict: VERIFIED-VM, holds

`rke2-decider` passes on its first boot, under load beside two other suites.
Every decider phase holds on rke2: each member's beacon answers `data` (a
stopped server too); a member that remembers the cluster refuses; silent
members make it wait for the deadline and refuse; all-empty founds; the
found marker allows one start; a wiped init server refuses, then rejoins
once its node is deleted. Kube §9.1 is proven on both distros.
| 3 | `rke2-probe-mesh-cis` | failed (2522 s); probe ran, then the stock phase "cross-cluster pod ping" timed out | the cluster was broken by fix 2 (below). Raw: `run-b-mesh-2.txt` |

### Probe 4, run 3 facts (VERIFIED-VM, rke2 + CIS profile, Cilium 1.20.3)

- CIS boots both clusters; nodes Ready, BGP, mTLS VIPs, peering on both sides.
- MESH-1 reproduces under CIS: KVStoreMesh `0/1 remote clusters ready` on both
  sides ("Waiting for initial connection"), while `cilium clustermesh status`
  says "All 2 nodes connected" (the agents dial etcd directly).
- Cause, again: `drop (Denied by LB src range check) ... 198.19.x.x -> 172.16.x.79:2379`.
  The peer VIP is routed `via <fabric link> src 192.168.77.x`, yet the pod's
  SYN leaves with the fabric LINK address (BPF masquerade picks the egress
  interface address).
- **Fix 2 REFUTED, and destructive**: `enable-masquerade-to-route-source = true`
  makes every new agent exit: `level=fatal ... BPF masquerading to route
  source (--enable-masquerade-to-route-source="true") currently not supported
  with BPF-based masquerading (--enable-bpf-masquerade="true")`. Agents in
  CrashLoopBackOff; fix A could not be judged on the broken cluster.
  Upstream fact for `upstream-facts.md` (Cilium).
- Next (run 4): fix 3 = Cilium's BPF ip-masq-agent with `nonMasqueradeCIDRs`
  = pod CIDRs + the fabric pool range, so a pod keeps its pod address to a
  peer's fabric VIP (pod CIDRs are already in D78's ranges). Fix A fallback.
| 4 | `rke2-probe-mesh-cis`, fix 3 | failed (2487 s), probe defect | I set `enable-ip-masq-agent` without mounting its ConfigMap: agents exit `failed to start ip-masq-agent: failed to add "/etc/config" dir to fsnotify watcher: no such file or directory`. The Helm value `ipMasqAgent.enabled` adds that mount; a config key alone does not. Not a result for fix 3. Raw: `run-b-mesh-4.txt` |
| 5 | `rke2-probe-mesh-cis`, fix 3 with the ConfigMap mounted | failed (1349 s) at the stock "cross-cluster pod ping" (the CIS profile's default network policy, KUBE-6) | raw: `run-b-mesh-5.txt` |

### Probe 4, run 5: fix 3 makes the address true; a policy then denies by identity

- ip-masq-agent on (`nonMasqueradeCIDRs` 10.0.0.0/8, 172.16.0.0/12; agent
  list shows those plus link-local): every agent Running.
- **KVStoreMesh connects**: alpha after 0.3 s, gamma after 6.1 s;
  `1/1 remote clusters ready | rke2-b: ready, 2 nodes, 8 endpoints,
  6 identities`.
- Minutes later both sides are `0/1 ... Waiting for initial connection` again
  (`1 reconnections`). The drops changed kind: no more `LB src range check`;
  now `drop (Policy denied) ... identity 132608->106495:
  10.3.1.231 -> 10.1.0.198:2379` (the peer's KVStoreMesh pod, by its pod
  address, to the local clustermesh-apiserver pod).
- Reading: with the pod address kept, the Service's ranges admit it; once
  the mesh has synced the peer's identities, the source is a REMOTE identity,
  and the clustermesh-apiserver's policy (CIDR-based) does not admit it.
  Fix 3 needs the identity rule beside it (admit the peer cluster's
  `k8s-app=clustermesh-apiserver` by `io.cilium.k8s.policy.cluster`), which
  run 1 of 2026-11-29 could not show (the source was a link address then).
- Run 6: fix 3 + the identity rule, then a 3-minute hold check.
