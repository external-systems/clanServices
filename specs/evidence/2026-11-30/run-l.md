# Run L (round 2): pod MTU black hole, pod egress masquerade

- Branch `probes-2026-11-30-l` (from `probes-2026-11-30-de`). Suite
  `k3s-data-plane`; the E14 phase is replaced by `probe L13/L4`.
  Cilium 1.20.3, native routing, BPF host routing, pod MTU 1404, fabric
  link MTU 1404, underlay 1500.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (611 s) | raw: `run-l-1.txt` |
| 2 | **passed** (635 s) | raw: `run-l-2.txt`; probe code `run-l.patch` |
| 3 | **passed** (628 s) | probe 2 fix candidate (LB-IPAM ownership). Raw: `run-l-3.txt`; probe code `run-l3.patch` |

### Probe 13 leftover: the real limit is 10 bytes below the pod MTU (VERIFIED-VM)

Largest packet with do-not-fragment that arrives (binary search, 2 pings each):

| Path | v4 | v6 |
|---|---|---|
| alpha host -> pod on beta | **1394** | **1394** |
| beta host -> pod on alpha | **1394** | - |
| alpha client pod -> pod on beta | **1394** | **1394** |
| beta client pod -> alpha host (fabric address) | **1394** | **1394** |
| alpha host -> local pod (same node) | 1404 | - |
| alpha host -> beta host (fabric, control) | 1404 | - |
| alpha client pod -> router (eth1, MTU 1500, masqueraded) | 1404 | - |

- Every MTU is 1404 (eth0 in the pod, lxc, cilium_host, the fabric link);
  no route carries an `mtu` lock other than the pod's default route (1404).
- A 1404-byte request from alpha's host reaches beta's fabric link (captured
  on both ends). No ICMP error comes back to alpha (black hole). beta's
  Cilium counts `FIB lookup failed` drops (57, EGRESS).
- So a packet that Cilium's BPF host routing sends from a pod out of the
  fabric link (requests from a pod, replies from a pod) is dropped when it
  is larger than 1394, 10 bytes under the link MTU. Host-routed and local
  paths carry 1404. TCP works (GSO segments pass; run E: a 1 MB body
  arrives); full-size UDP and ICMP from or to a remote pod vanish.
- Run 2: where Cilium drops it (`cilium-dbg monitor -t drop`), fix 1
  (fabric link MTU 1420, pod MTU 1404), fix 2 (pod MTU 1394).

### Probe 4 leftover: pod egress masquerade with the BPF ip-masq-agent (VERIFIED-VM): holds

`nonMasqueradeCIDRs`: pod CIDRs, the fabric loopback pool (both families).
Source seen at the receiver:

| From alpha's pod to | today | ip-masq-agent |
|---|---|---|
| the router (outside, v4) | 192.168.1.1 (node, masqueraded) | 192.168.1.1 (masqueraded) |
| the router (outside, v6) | 2001:db8:1::1 (masqueraded) | 2001:db8:1::1 (masqueraded) |
| beta's fabric address (v4, v6) | pod address | pod address |
| a pod on beta | pod address | pod address |

- Controls with the agent: pod to pod (v4, v6), beta host to alpha's pod:
  all True. The `ipmasq` map holds exactly the configured prefixes plus
  the link-local ranges.
- DP-K8 fix (run B): pods keep their address inside the contract and are
  still masqueraded to the outside. Closed.

### Probe 13 (run 2): the drop point and the fix (VERIFIED-VM): fix 1 HELD

- `cilium-dbg monitor -t drop` on beta during a 1404-byte ping from alpha's
  host to the pod: `drop (FIB lookup failed, 8) ... file bpf_lxc.c:1654 ...
  10.1.0.222 -> 192.168.77.1 icmp EchoReply` (3 of 3). The request arrives;
  the pod's REPLY is dropped by Cilium's FIB lookup on its way out of the
  fabric link (an MTU check that is 10 bytes stricter than the link).
- **Fix 1: fabric link MTU 1420** (the WireGuard maximum over a 1500
  underlay with an IPv6 outer header), pod MTU stays 1404: every path
  carries **1404** in both families (host to remote pod, pod to pod, pod to
  remote host). 1 MB TCP pod to pod and host to pod: whole.
- Fix 2 (Cilium `mtu` 1394, agents restarted, client pods recreated):
  `cilium_host` 1394, limit 1394 on every path, but my read of the new
  pod's eth0 showed 1500 (the namespace entered is in doubt): inconclusive,
  not needed.
- Design input: the fabric link MTU is the underlay MTU minus 80 (the
  WireGuard worst case), and the pod MTU is at least 10 below it (16 here).
  DP-F16 host to remote pod: `fix-held`.

### Probe 2 fix candidate (run 3): LB-IPAM keeps one owner per address and port (VERIFIED-VM)

Services in the `k3s-fabric` pool asking for an address by annotation:

| Service | Asked | Result |
|---|---|---|
| l2a | .95, port 80 | 172.16.1.95, `satisfied` |
| l2b | .95, port 80, no sharing key | none: `already_allocated` |
| l2c | .95, port 81, no sharing key | none: `already_allocated` |
| l2d | .96, port 90, key k1 | 172.16.1.96 |
| l2e | .96, port 91, key k1 | 172.16.1.96 (shared, other port) |
| l2f | .96, port 90, key k1 | none: `already_allocated_incompatible_service ... same port and protocol` |

- After an agent restart every Service keeps exactly the same result: the
  owner does not flip (Node IPAM's front did, run J3).
- The refusal is visible on the Service (a condition), not only a warning in
  the agent log.
- Reach from the router was not shown (False for all three: the router has
  no route to these fabric-pool VIPs in this fixture); the ownership is.
- Fix for probe 2: Services get their address from LB-IPAM pools (one owner
  per address, sharing only with a key and on other ports), never two
  classless Services on the node addresses. Node IPAM keeps the collision.
