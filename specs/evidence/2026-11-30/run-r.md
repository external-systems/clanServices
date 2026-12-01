# Run R (round 3): public node-address pools, admission rules, node drain (T14 to T16, T18; probes A, B, N, K)

- Branch `probes-2026-11-30-r` (from `probes-2026-11-30-l`). Suite
  `k3s-data-plane`; the L13/L4 phase is replaced by `probe R`. alpha
  (server, spine), beta (agent, leaf), the router (an outsider on the
  LAN, a BGP peer of both). Prototype `run-r.patch`.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed in probe R (883 s): K7's wait (200 s) was too short | raw: `run-r-1.txt`. A2, B, A3 not results (the Services had no source range for the router: the default ranges exclude outsiders; sshd not running) |
| 2 | running | per-node pools by hand, the router as source, host ports on a node pool, K7/K8 timelines |

## Probe N: the admission rules (VERIFIED-VM, run 1): fix HELD

A prototype ValidatingAdmissionPolicy (CEL), the shape part 2 renders:

| Case | Expected | Result |
|---|---|---|
| public pool, `externalTrafficPolicy: Cluster` | refuse | refused: "a Service in a public pool must set externalTrafficPolicy: Local" |
| public pool, `Local` | admit | admitted |
| `node-bgp` public pool, `Cluster` | refuse | refused |
| private fabric pool, `Cluster` | admit | admitted |
| node-address pool, port 22 / 6443 / 179 | refuse | refused: "must not take a host port" |
| private fabric pool, port 22 | admit | admitted (not node addresses) |
| requested address outside the pool / of another pool / not an IP | refuse | refused: "a requested address must lie in the pool the Service names" |
| addresses inside the pool | admit | admitted |
| an address but no pool label | refuse | refused |
| UPDATE: an admitted Service to `Cluster` / adding port 22 | refuse | both refused |
| UPDATE: label a private `Cluster` Service into a public pool | refuse | refused |

`typeChecking` of the policy: no warnings.

## Probe A (run 1): node-address pools

- A per-node pool holding the node's underlay addresses: a Service asking
  for them gets `192.168.1.2` and `2001:db8:1::2` (`satisfied`); a second
  Service with the same sharing key on another port shares them. Cilium
  programs the frontend `192.168.1.2:80/TCP LoadBalancer`.
- **A pool that overlaps another is refused**: `PoolConflict ... range
  '192.168.1.1 - 192.168.1.1' overlaps range ... from IP Pool 'alpha'`.
  Services asking that pool's addresses get `pool_selector_mismatch`. So
  one address lives in exactly one pool: per-node pools OR one shared
  "public nodes" pool, never both.

## Probe K (run 1): drain and the VIP

`172.16.1.80` (`shared-bgp`, ETP Local, a backend on both nodes), seen by
the router (ECMP over alpha and beta):

| Step on beta | router's route | requests lost |
|---|---|---|
| `kubectl cordon` | unchanged (ECMP both) | - |
| `kubectl drain` (DaemonSets stay) | unchanged | - |
| label `node.kubernetes.io/exclude-from-external-load-balancers` | **unchanged**: Cilium 1.20.3's BGP ignores the label | - |
| FRR `bgp graceful-shutdown` on beta, no rule on the router | **via alpha only** | **0 of 40** |
| undo | ECMP both again | 0 of 40 |

- The node's own FRR carries Cilium's routes, so the node's graceful
  shutdown drains its VIPs too. Kubernetes drain moves pods only.
- K7 (graceful shutdown, then stop beta's FRR): run 1's wait timed out;
  run 2 measures it.
