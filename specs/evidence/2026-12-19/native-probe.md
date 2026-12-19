# Native sites: the pod blocks of a node, and a machine that is no node

VM probe, 2026-12-19, on the remote builder. Main at `733c942`.

- Prototype: `native-probe.patch` (two suites, `native-probe-self` and
  `native-probe-allocator`). Raw lines: `native-probe-self.txt`,
  `native-probe-allocator.txt`.
- Setup: two k3s 1.36 nodes (`server`, `agent`) and one machine `mon`
  that is no node, on one LAN, IPv4 and ULA IPv6. The shipped Cilium
  1.20.5 manifest with `ipam=kubernetes`, both families required,
  `auto-direct-node-routes`, no tunnel, no masquerade agent, no
  kube-proxy.
- `self`: the allocator is off; each node writes `spec.podCIDRs` on its
  own Node with its kubelet identity.
- `allocator`: the allocator gives an IPv4 block; each node writes the
  annotation `network.cilium.io/ipv6-pod-cidr` on its own Node.

## Findings

| # | Finding | Variant | Result |
|---|---|---|---|
| 1 | k3s refuses an IPv4-only cluster range beside dual-stack Services ("must share the same IP version") | run 2 | proven |
| 2 | With a dual-stack cluster range the allocator gives each node both blocks, and Cilium uses the allocator's IPv6 block although the annotation is set | run 4 | proven |
| 3 | With an IPv4 block from the allocator and the annotation set, the Cilium agent never becomes ready: "required IPv6 PodCIDR not available" | allocator | proven (240 s and, one run before, 600 s) |
| 4 | A kubelet identity writes `spec.podCIDRs`, both families, on its own Node when the allocator is off | self | proven |
| 5 | A second write of `spec.podCIDRs` is refused: "may not change podCIDR except from \"\" to valid" | self | proven |
| 6 | A kubelet identity cannot read or write another Node | both | proven |
| 7 | Without its blocks the agent waits ("required IPv4 PodCIDR not available"); with them it becomes ready and uses exactly them (a /24 and a /80) | self | proven |
| 8 | Each node installs a route to the other node's block, both families, by itself | self | proven |
| 9 | A pod on another node sees the calling pod's own address, both families | self | proven |
| 10 | A dual-stack Service gets one address per family and reaches the pods | self | proven |
| 11 | A pod reaches `mon` only once `mon` has a route to the pod blocks; `mon` then sees the pod's own address, both families | self | proven |
| 12 | `mon` reaches a pod address when no policy forbids it | self | proven |
| 13 | One clusterwide policy (ingress from the entity `cluster` only) closes that; a pod, a node and the pod's way out to `mon` still work | self | proven |

## What it means

- The annotation form of `specs/native-sites.md` §3.2 does not work
  (2, 3). The node's blocks must be in `spec.podCIDRs`.
- A node can put them there by itself, with the identity it already
  has (4, 6). The block is then fixed for the life of the Node object
  (5).
- Direct node routes carry pods on one LAN with no FRR on a node
  (8, 9).
- A machine that is no node is outside for Cilium until a policy names
  it, and it needs a route to the pod blocks (11 to 13). In an `hcloud`
  site the network routes are that route; on a LAN the pods are hidden
  behind the node instead (not probed here).

## Not proven here

- Hetzner's cloud controller beside a Node with an IPv6 entry in
  `spec.podCIDRs` (a field check).
- A rule that derives an elastic node's IPv4 block without an
  allocator.
- Pods hidden behind the node toward a LAN machine; L2 announcements;
  a private LoadBalancer pool behind one route.
- Run 6 of `self` failed once on the route check right after the agent
  became ready. Run 7 waits for the route. Run 7 is the run recorded.
