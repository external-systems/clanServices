# Run R (round 3): public node-address pools, admission rules, node drain (T14 to T16, T18; probes A, B, N, K)

- Branch `probes-2026-11-30-r` (from `probes-2026-11-30-l`). Suite
  `k3s-data-plane`; the L13/L4 phase is replaced by `probe R`. alpha
  (server, spine), beta (agent, leaf), the router (an outsider on the
  LAN, a BGP peer of both). Prototype `run-r.patch`.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed in probe R (883 s): K7's wait (200 s) was too short | raw: `run-r-1.txt`. A2, B, A3 not results (the Services had no source range for the router: the default ranges exclude outsiders; sshd not running) |
| 2 | failed in probe R (1050 s): K7's loop did not finish in 420 s | raw: `run-r-2.txt`. A1, A2, A3, B, K0 to K6 are results |
| 3 | **passed** (603 s) | raw: `run-r-3.txt`. A4, K7, K8, K9 |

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

## Probe A and B (run 2): node-address pools, reach from outside (VERIFIED-VM)

The Services carry `loadBalancerSourceRanges` = the router (an outsider).

| Shape | Result |
|---|---|
| Per-node pool `pn-beta` (beta's underlay /32 and /128), one Service per node | `192.168.1.2`, `2001:db8:1::2`; router reaches both, **origin kept** (`192.168.1.3`, `2001:db8:1::3`). A second Service, same sharing key, port 8081: shares, reached |
| alpha's address with no Service on it | not answered (host port, node firewall) |
| One pool `public-nodes` with every node's underlay addresses (no other pool overlaps), one Service | gets all four addresses; router reaches each, origin kept. Port 443 with the same key: shares. Port 80 again: `already_allocated_incompatible_service ... same port and protocol`. No key: `already_allocated` |

- Both shapes work. One address can live in one pool only (run 1:
  `PoolConflict`), so a cluster picks per address: per-node pools or one
  shared pool.

## Probe A3 (run 2): a Service on a node address takes host ports (VERIFIED-VM): gap proven, T16 rule 2 needed

| Port on beta's own address | Without a Service | With a LoadBalancer Service on it |
|---|---|---|
| 22 (no sshd in the VM) | no answer | **httpbin answers** |
| 10250 (kubelet; the node firewall refuses the underlay) | dropped (`000`) | **httpbin answers the outsider**: Cilium's datapath runs before the node firewall |
| 10250 from alpha (the cluster's own kubelet traffic) | kubelet | **broken** (TLS error: the Service took the port) |

- So a Service on a node address can hijack SSH, the kubelet, the API and
  BGP, bypassing the node firewall. The admission rule (T16 rule 2, probe
  N) is required, not optional.

## Probe A3b (run 2): any-source public Services (VERIFIED-VM): new gap

- `loadBalancerSourceRanges: [0.0.0.0/0, ::/0]` on a public Service is
  refused by today's policy (`clan-service-sources`: "every
  loadBalancerSourceRanges entry must lie inside the cluster's allowed
  sources"). A Service open to the internet cannot be admitted. Run 3
  tests a per-pool allowance.

## Probe A4 (run 3): any-source public Services, a per-pool allowance (VERIFIED-VM): fix HELD

Prototype: the last check of `clan-service-sources` gets one more
branch: a Service whose `clan.lol/pool` names a public pool may carry any
range.

| Case | Result |
|---|---|
| public pool, `[0.0.0.0/0, ::/0]`, today's policy | refused |
| public pool, `[0.0.0.0/0, ::/0]`, prototype | admitted; gets all four node addresses |
| private fabric pool, `[0.0.0.0/0, ::/0]`, prototype | **still refused** |
| router (an outsider) -> `192.168.1.1:80`, `[2001:db8:1::2]:80` | answered, origin kept (`192.168.1.3`, `2001:db8:1::3`) |
| a fabric member (alpha's pod) -> `192.168.1.2:80` | answered |

Design input (T16): the admission policy lets a Service in a public pool
take any source range (0.0.0.0/0, ::/0); everything else keeps today's
allowed set. With rules 1 and 2 (`Local`, no host ports) that is the
whole public-Service policy.

## Probe K7/K8 (run 3): stopping a node's FRR (VERIFIED-VM)

Router -> `172.16.1.80` (ETP Local, a backend on both nodes, ECMP at the
router), a request every 0.1 s with a 1 s limit:

| Action on beta | failed requests |
|---|---|
| graceful-shutdown, then FRR stopped 15 s, then started | **0** |
| FRR stopped 15 s without graceful-shutdown (control) | **0** |
| nothing (baseline) | 0 |

- Cilium on beta keeps serving the VIP on eth1 while beta's FRR is down:
  the datapath does not depend on FRR, and the router's BFD drops beta's
  next hop within its bound. For a VIP with a backend on several nodes a
  node's FRR restart costs nothing; graceful shutdown moves traffic
  before anything stops (K4).
- Runs 1 and 2's K7 timeouts were my loop (a wait that counted the wrong
  lines and too short a limit), not a gap.
