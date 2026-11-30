# Run M (round 2): access levels, the client source class, the scrape allowance

- Branch `probes-2026-11-30-m` (from `probes-2026-11-30-g`). Suite
  `probe-clients` (k3s-data-plane + leaves xmember, xclient, xadmin; the
  roaming machines removed, probe 20 is done). Prototype `run-m.patch`:
  - routed-fabric `consumptionRoutes`: a kube node gets every VIP; `client`
    and `admin` get the fabric pools' VIPs only; `member` none (§7.1).
  - kube `serviceSources.allowed` += the fabric's client and admin leaves
    (their `routed_fabric` export, /32 and /128), not member leaves.
- The stock phases after the probe fail in this fixture (derived devices,
  as in run G): not results.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe phases ran; stock phase failed after them (expected) | raw: `run-m-1.txt`. M23 not a result: my allow policy turned on default deny and broke its own control |

### Probe 21: VIP routes per level with the prototype (VERIFIED-VM): fix HELD

| | member | client | admin |
|---|---|---|---|
| BGP routes v4 | loopbacks only | + `172.16.1.79`, `.80`, `.90` (fabric pool) | + pod blocks |
| BGP routes v6 | loopbacks only | + `fd11:1::80` | + pod blocks |
| node loopback | True | True | True |
| private LB VIP | False | **True** | **True** |
| pod on beta | False | False | True |
| ClusterIP, API 6443 | False | False | False |

- The node-bgp VIP (`192.0.2.130`) no longer reaches client or admin.
- member with a FORCED route to the private VIP: False (its WireGuard
  allowed-ips hold only the fabric ranges, so the reply is dropped).

### Probe 21: the client source class (VERIFIED-VM): fix HELD

- Admission with the prototype: a Service whose ranges are the client and
  admin leaf /32s is **accepted**; the member leaf /32 is **refused**; the
  whole leaf /24 is **refused**. The rendered allowed set is node
  addresses, pod CIDRs, the two leaf addresses (both families) and the
  fabric origin.
- With it, the client and admin leaves reach the private LoadBalancer (the
  table above). Answer to owner question 1, as probed: `client` and `admin`
  leaves are a Service source class of their own (exact /32 and /128 from
  the inventory); `member` leaves are not.

### Probe 23 (run 1): facts, no verdict

- The guard `clan-outside-to-pods` is `ingressDeny: fromEntities world`
  (default deny off). A deny beats any allow in Cilium, and a non-node
  fabric leaf is `world`. So a scrape row cannot be a second allow policy:
  the guard itself must leave the scraper out, and deny its other ports.
- An allow policy that selects pods (my row) turns on default deny for them:
  pod-to-pod broke (control False). Probe defect, and a design fact: the
  row must never be an allow policy on its own.
- Pods push to the member's loopback (9091): True today.
- Run 2: the routes and both link contracts layer by layer, a labelled
  control pod, the guard rewritten with an exception.
