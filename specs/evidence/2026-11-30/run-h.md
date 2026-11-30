# Run H: modes and monitoring (probes 22 and 23)

- Branch `probes-2026-11-30-h` (from `data-plane-contract`). Prototype of T9:
  `lib/kube-cluster/service.nix` sets `everyMode = null` (a server may have a
  "Kubernetes off" mode). New part `kubeoff` of `ha.nix`, suite
  `k3s-kubeoff`: three servers; gamma gets modes `default` and `kubeoff`
  (k3s only in `default`); `zmon`, a fabric member leaf that is no node.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe defect, failed at the first H23 step (161 s script) | the stand-in node exporter used `python3`, which the kube nodes lack. Fixed (socat) |
| 2 | **passed** (376 s script) | raw: `run-h-2.txt`. H22 found a lockout (below); H23 push check had a probe defect (zmon's own firewall closed 9091) |

### Probe 22 (run 2): the cluster side holds; the machine LOCKS ITSELF OUT

- Cluster with gamma (a server) in `kubeoff`: alpha and beta keep quorum:
  `gamma NotReady`, a write and a read work, a new pod schedules. Back in the
  default mode gamma is Ready after 21 s; all three Ready.
- gamma in `kubeoff` holds nothing of the cluster: no k3s or haproxy unit, no
  `cilium_*`/`lxc*` link, no BPF program on a link, 0 CILIUM/KUBE iptables
  rules, no pod route; nft tables `nixos-fw` and `routed-fabric-mesh` only.
- **But gamma is unreachable** in `kubeoff`: alpha cannot ping its underlay
  or fabric address, nor reach its SSH port. Cause, from gamma's boot log:
  1. the kube service is out of scope, so `users.users.haproxy` is gone
     (`removing user 'haproxy'`);
  2. its vars stay in every mode (N4), one owned by `haproxy:haproxy`:
     `chown: invalid user: 'haproxy:haproxy'` →
     `Activation script snippet 'setupSecrets' failed (1)`;
  3. the step aborts for EVERY secret, so the fabric WireGuard key is never
     written: `ifstatecli: Config include file
     /run/secrets/per-machine/gamma/routed-fabric-mesh-adj-...-key/privatekey
     failed: No such file or directory`;
  4. IfState refuses the whole configuration (`status=3/NOTIMPLEMENTED`):
     eth1 never gets its address. The deploy link is down too.
- Two design faults: (a) a mode-scoped service's secret owners must exist in
  every mode (or its vars move out of the always set with their owners);
  (b) one missing fabric key takes the whole network down, deploy link
  included (DP-N1 spirit: the deploy link must not depend on fabric secrets).
- Run 3 tests fix (a) as a prototype (the haproxy user and group in every
  mode).

### Probe 23 (run 2): today nothing; the allowance opens what it names

| zmon (fabric member, not a node) reaches | today | allowance (zmon -> 10250, 9100) |
|---|---|---|
| kubelet 10250 on alpha, beta, gamma | False | **True** |
| node metrics 9100 on alpha, beta, gamma | False | **True** |
| API 6443 on alpha (control) | False | False |
| etcd 2379 on alpha (control) | False | False |
| pod metrics port 9090 | False | False (zmon has no route to pods: `member` access) |
| a pod pushes to zmon:9091 | False | False (probe defect: zmon's firewall) |

- The allowance as one nft row per node (`iifname "rf*" ip saddr <zmon>
  tcp dport { 10250, 9100 } accept`) opens exactly the named ports.
- To scrape pods, the allowance also needs routes to the pod CIDR for that
  member (and the pod guard); `member` access sends none. Run 3 tests a
  forced route through the spine.
| 3 | failed in the stock phase "ifstate, haproxy and the runtime up" (600 s timeout), beside two other suites | every node's k3s exits `failed to validate token: failed to get CA certs` (247 times): the cluster never formed; no probe phase ran. Run 2 passed the same phase on the same base. Rerun ALONE before it counts (rule). Raw: `run-h-3.txt` |
| 4 | run 3 again, ALONE on euc-hel-0 | failed the same way (642 s): `failed to get CA certs` from `https://kubeapi-k3s.test.clan:7443/cacerts`, the cluster never formed | **same error twice: stop.** The fix (a) prototype (an explicit `users.users.haproxy` on gamma) breaks the bootstrap; cause not isolated. Raw: `run-h-4.txt`; prototype `run-h.patch` |

### Probe 22 verdict: VERIFIED-VM; a lockout gap; fix NOT proven

- Holds: the cluster survives a server in "Kubernetes off" (quorum 2 of 3,
  writes, reads, scheduling), the node is clean of kube state in that mode,
  and it rejoins Ready 21 s after booting back (run 2).
- **Gap**: the machine is unreachable in that mode, deploy link included:
  a scoped-out service removes its secret owner, `setupSecrets` aborts for
  every secret, the fabric key is missing, IfState refuses the whole
  configuration (run 2, cause proven from the boot log).
- Fix (a) as hand-declared user: breaks the cluster's bootstrap (runs 3, 4).
  Better candidates for part 2: vars of a mode-scoped service owned by root
  (or by a user created in every mode by the service itself, not by the
  nixpkgs module); and IfState's include of a fabric key must not take down
  the underlay (fabric links in their own transaction, or the deploy link
  outside it).

### Probe 23 verdict: VERIFIED-VM (run 2)

- Today a non-node member reaches nothing of the cluster (pods, kubelets,
  node metrics); pods do not reach it either (that check had a defect).
- A typed allowance as one nft row per node opens exactly the named ports
  (10250, 9100 on all three nodes); 6443 and 2379 stay closed.
- Pods are out of reach for a `member` leaf: no route (§7.1); the allowance
  must also grant routes to the pod CIDR for that member and a pod-guard row
  (T10 design input). The forced-route check of run 3 did not run.
