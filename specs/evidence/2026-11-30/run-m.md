# Run M (round 2): access levels, the client source class, the scrape allowance

> Corrected 2026-12-02 (`../2026-12-02/run-q.md` Q1): on Cilium 1.20.5
> the pod guard DOES drop a fabric leaf that is no node. Probe 23's
> verdict below ("the guard does not refuse a fabric leaf") was
> measured on 1.20.3 and is likely upstream issue 49019. Its own
> control failed the same way. The routes and contracts still stand.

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
| 2 | M23b stopped on my helper (it assumed every leaf attaches to alpha) | raw: `run-m-2.txt` |
| 3 | M23c ran; no pod reached | raw: `run-m-3.txt` |
| 4 | M23c with a capture at the member | raw: `run-m-4.txt`: the SYN left with the link address (198.19.190.17): my hand-made route had no `src`. Probe defect |
| 5 | M23c with `src` = the loopback | raw: `run-m-5.txt` |
| 6 | M23c with a port rule in the spine's link contract | raw: `run-m-6.txt`; whole probe code `run-m.patch` |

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
  fabric leaf is `world`. (Corrected by run 5: with routes, the guard does
  not refuse a fabric leaf at all; see the verdict below.)
- An allow policy that selects pods (my row) turns on default deny for them:
  pod-to-pod broke (control False). Probe defect, and a design fact: the
  row must never be an allow policy on its own.
- Pods push to the member's loopback (9091): True today.
- Run 2: the routes and both link contracts layer by layer, a labelled
  control pod, the guard rewritten with an exception.

### Probe 23 verdict (runs 5, 6): the scrape allowance (VERIFIED-VM): fix HELD

member leaf xmember -> pods on beta; curl rc 0 = answered, 7 = reached and
refused, 28 = dropped:

| Layer added | labelled pod 8080 | unlabelled pod 8080 | unlabelled pod 8081 |
|---|---|---|---|
| today (no route) | 7 (no route) | 7 | 7 |
| leaf: route to the pod CIDR with the loopback as source, WireGuard allowed-ips, leaf source contract | 28 | 28 | 28 |
| + spine: the pod CIDR in the destination contract of the member's link | **0** | **0** | 7 |
| + spine: in that link's chain, toward pods only `tcp dport 8080` | **0** | **0** | **28** |

- The reply comes from the pod address (capture at the member, run 5).
- With routes and contracts, the pod guard `clan-outside-to-pods`
  (`ingressDeny: world`) does not refuse a non-node fabric leaf, unlabelled
  pod included: the same as UC6's "pods accept members". So routes plus the
  spine's link contract are the access gate (run G proved the spine
  enforces it), and the named ports belong in the link contract, not in the
  pod guard. A guard rewrite with a CIDR exception changed nothing (runs 3
  to 5; in run 5 the rewrite was still in place 30 s later).
- Port rule: 8081 dropped (counter 4), ICMP to the pod dropped, 8080 answers.
- Control (run 5): the client leaf, given the same hand-made layers, reaches
  the unlabelled pod too: without the routes and the spine contract (its
  level) it reaches nothing.
- Pods push to the member's loopback (9091): True in every run.
- Design input for T10: a scrape row renders (1) routes for that member to
  the named pod CIDRs, sourced from its loopback, (2) its WireGuard
  allowed-ips and leaf contract, (3) the spine's destination contract, and
  (4) a port filter in the spine's link chain; plus the node firewall row
  (run H: 10250, 9100 on the nodes).
