# Elastic leaves

Autoscaled nodes that join the fabric and a cluster with a token.

- Status: **proposal, unproven, and replaced for Hetzner Cloud** by
  `specs/native-sites.md` (D129 to D139, 2026-12-18): a node there needs
  no fabric link. Kept for its facts and open questions. Nothing here
  is built. No VM ran any
  part of it. No clause of `specs/data-plane-contract.md` changes until
  a VM proves the part it needs.
- Date: 2026-12-15 (owner), with the owner's decisions of 2026-12-16
  (D115 to D120). Decisions: `specs/decisions.md` D105 to D120.
- Order of work (D114): this file, then a probe suite, then the
  contract's clauses, then the code.
- A sentence marked *(unverified)* is a claim nobody checked: not in a
  VM, not on a provider.

## 1. Why

The owner wants clusters that grow and shrink by themselves, with
Karpenter as the target (D112). A clan machine cannot do that: it has a
name in the inventory, clan vars, and a place in the fabric that
evaluation computes. An autoscaler makes servers nobody declared.

So there are two kinds of node (D109):

| Kind | What it is | How it changes |
| --- | --- | --- |
| Static | A clan machine: edge nodes, managers, base workers | Deployed and updated in place, as today |
| Elastic | An anonymous leaf from one NixOS image per node class. No clan vars | Replaced. Never updated in place |

The data plane does not change. The host WireGuard fabric stays the only
transport, node addresses stay fabric loopbacks, pod routes go by BGP
(D105). Only the way a leaf gets its links changes.

## 2. Words

| Word | Meaning |
| --- | --- |
| Site | One provider plus one network zone or region: Hetzner `eu-central` (hel1, fsn1, nbg1 together), one AWS region. A provider's private network cannot cross sites (D106). |
| Cluster | One per site. Clusters are joined by the ClusterMesh over the fabric (D106). |
| Edge node | A small public static node: fabric spine, edge border, NAT64 gateway. The only kind with a public IPv4 (D107, D108). |
| Manager | A server of the cluster. A private static leaf (D108). |
| Node class | One NixOS image and one address range for a group of elastic nodes. |
| Join token | The cluster's agent token. An elastic node gets it in the provider's user data (D111). |

## 3. The site an elastic leaf joins

Phase 1 (D114) builds this with static nodes only, with options that
exist today.

- Inside a site every fabric link runs over the provider's private
  network, in a range outside `10.0.0.0/8` (D107).
- Between sites, links run over public IPv6 between edge nodes.
- Every node has a public IPv6 address, inbound closed except what its
  role needs. It is for egress, SSH from the admin addresses and
  cross-site links.
- Hetzner's private network is IPv4-only, routed, source-checked, with
  MTU 1450 *(unverified: from Hetzner's documents, no field check)*.
  By DP-F16's rule the fabric link is then 1370 and the pod MTU at most
  1354 (limit L14).
- The ingress tier stays on static nodes. An elastic node is no edge
  backend at first (D109).

## 4. The join

The model is the one Cilium's own WireGuard uses, which the probe saw
work for a late joiner: a node publishes its key, its peers add it
(`specs/evidence/2026-12-15/run-a.md` P3). Here the fabric does it, not
Cilium.

1. The image boots. It holds FRR, the fabric's leaf configuration for
   its node class and the distro's agent. It holds no secret.
2. The node reads its user data: the join token, the addresses of its
   site's spines and the cluster's CA certificate (public, D117).
3. The node makes a WireGuard key pair. The private key never leaves
   it.
4. The node presents its public key and the token to each spine of its
   site, over the private network.
5. Each spine checks the token. It then adds one link for the node:
   one WireGuard interface with one peer (D47, D51), the peer's
   endpoint being the private address the request came from.
6. The node adds its end of each link. BFD and eBGP come up as on a
   static leaf.
7. The distro's agent joins the cluster through the local API front
   (`specs/kube.md` §7), with the same token.

The API front needs no secret (D117). Today every node's front checks
the servers with one shared client certificate, a clan var, and an
elastic node has no clan vars. Planned: the API server allows anonymous
requests on `/readyz`, `/livez` and `/healthz` only, so the front checks
`/readyz` with no certificate and still verifies the server against the
CA from user data. Fallback: no credentials, and `401` counts as alive
(alive, not ready). *(Unverified: RKE2's CIS profile may refuse
anonymous requests; the minimum Kubernetes version is to confirm.)*

Not designed yet:

- What a spine listens with for step 4, and who may reach it. It is a
  new listener on a spine, so it is a new boundary and needs a guard
  and a hostile proof.
- How a spine checks the token without holding more than a spine holds
  today (K1: a machine holds only the secrets its role reads).
- Whether a preshared key per link (D77) is possible when no clan var
  exists for the pair. A link without one is a weaker link.
- What the node may log about its user data.

## 5. Addresses and the AS number

A static member's loopbacks, link addresses, ports and AS number are
allocated by clan vars (D64). An elastic node has none. The owner's
rule (D116): they are allocated at run time, outside clan, and can
never collide.

- All of them are derived from the node's provider private IPv4
  address. No allocator, no state.
- That address is unique inside the site's network.
- The provider vouches for it: on a source-checked network a node cannot
  send from another node's private address *(unverified for a routed
  range; see §10)*.
- The private address is embedded in the fabric address, under a prefix
  that belongs to one node class: `<prefix of the class>::<a.b.c.d>`.
  A class has one prefix for loopbacks and one for link addresses.
- Clan vars never allocate from a class's prefix. So a static and an
  elastic address cannot be equal. D64 stays the rule for static
  members.
- A reused private address is safe. When the provider gives a dead
  node's address to a new server, the spine replaces the old link for
  that address, after the token check. The new node has a new key, so
  the old key opens nothing.
- Pod ranges are not derived: Cilium's operator gives them out per
  node, as today.
- AS number: a base plus the host part of the private address. To test
  as the simpler form: one AS number for all elastic leaves of a class.

Rejected:

| Way | Why not |
| --- | --- |
| An allocator on the spines | The spines must agree. A split can hand out one address twice. |
| A hash of the node's WireGuard key | A collision is unlikely, not impossible. |

Open: the exact bit layout per family (an IPv4 loopback cannot embed 32
bits; a class's IPv4 range must mirror the private subnet's host part);
whether the host part fits the 4-byte private AS space.

## 6. The link contract

Each link of an elastic leaf gets the link contract of a static
Kubernetes leaf (D73, `specs/routed-fabric.md`). The same three readers
use it: WireGuard's allowed addresses, FRR's filters, the nftables guard
table.

- Allowed from the node: its own derived loopbacks and its own pod
  blocks. Nothing else.
- Route limits per family stay hard (DP-F5).
- The node is a member with a leaf's rights: its own addresses only
  (contract §2). It is not trusted for another member's addresses.

What is new: consumers of the contract cannot list elastic nodes at
evaluation. So the Kubernetes BGP configuration and the node firewall
take **one address range per node class** instead of one row per node.

Open: a pod block is given out by Cilium's operator at run time. How a
spine learns which pod blocks belong to which elastic node, without
trusting the node's own word and without trusting CiliumNode (limit
L15), is not designed.

## 7. A node that goes away

- A spine removes a link that stays silent: no WireGuard handshake and
  no BGP session for a set time. Its routes are gone before that, by
  BFD.
- The provider's cloud controller deletes the Node object of a server
  that no longer exists at the provider (D115). Only its node lifecycle
  controller runs; its node, route and Service controllers stay off. It
  finds the server by the provider id the kubelet set at boot. This
  replaces a small controller of our own *(unverified: phase 3)*.
- An elastic node carries its infra stack's label at the provider, so a
  teardown check finds a node the autoscaler left behind (D112).

Open: the silence time; what the cloud controller's provider key may
do, and where it lives.

## 8. Trust

- The join token is the trust anchor (D111, limit L13). Whoever holds it
  and sits on the site's private network can join as a leaf.
- The token is in the provider's user data, which the metadata service
  serves. Pods must not reach the metadata service. DP-K17 promises
  that for static nodes; the proof on an elastic node, and for an IPv6
  metadata address, is owed.
- A stolen token gives a leaf's rights. It gives no other member's
  addresses, no spine's rights and no server's secrets.
- Rotating the token is the answer to a leak. How a running elastic
  node survives a rotation is not designed.
- Cilium's agent account may update every CiliumNode (limit L15,
  `specs/evidence/2026-12-15/run-a.md` P4x). The fabric must not read
  CiliumNode to decide what a node may send.

## 9. The autoscaler

- Where the parts come from (D118): the cloud controller is a pinned
  pkgs artifact that the kube services install with fixed flags.
  Karpenter is day-2 GitOps. The user data of an elastic node is
  rendered by the service: it holds the join protocol (§4, §5).
- All of it is off unless a cluster names its provider (D119). An
  on-prem cluster renders nothing of this file.
- Proof (D120): a CI check on the rendered manifest, VM tests with a
  fake provider, and scripted field checks on the terranix test stacks
  of external-systems/infrastructure, which agents may run
  (infrastructure D57).
- Karpenter is the target on both providers. Cluster Autoscaler is the
  simpler fallback (D112).
- An infra repo's tofu owns the envelope: network, firewall, image,
  credentials. The autoscaler owns the nodes.
- Hetzner: the community `karpenter-provider-hetzner` needs Hetzner's
  cloud controller *(unverified: read, not run)*. A cluster runs it in
  the narrow form of D115: the node lifecycle controller only. The same
  form is planned on AWS.
- AWS: nodes get an IAM role. Karpenter outside EKS, with static
  controller keys and an empty node role, is undocumented
  *(unverified)*.

## 10. Open questions

Each needs a probe or a field check before the design is fixed.

| # | Question | How to answer |
| --- | --- | --- |
| 1 | Does Hetzner accept a routed range (a loopback or pod range) as a packet source on a private network, or only the server's own private address? The fabric hides both inside WireGuard, so the proposal needs only the private address. | Field check, external-systems/infrastructure |
| 2 | Does each provider's cloud controller run with only the node lifecycle controller on (D115)? Does that controller act on a node whose kubelet is not in external mode and set its own provider id? Does anything overwrite the node address (the fabric loopback)? | Field check on a test cluster, per provider |
| 7 | Does every pinned Kubernetes minor, and RKE2 under its CIS profile, allow anonymous requests on the health paths only (D117)? | Probe suite on both distros |
| 3 | Do FRR dynamic neighbours (a listen range per node class) fit the fabric's hard route limits (DP-F5), BFD and the per-link session pinning (H20)? Or must a spine render one neighbour per joined node and reload? | Probe suite |
| 4 | Does Karpenter run on AWS outside EKS with static controller keys and an empty node role? | Field check |
| 5 | The spine's join listener: its guard, its rate limit, its hostile proof. | Probe suite, then a hostile suite |
| 6 | How many elastic links can one spine hold? The supported size today is about 30 adjacencies per machine (R10). | Probe suite |

## 11. What a proof must show

The probe prints `FINDING` lines; the real suite ends as verdicts with
controls (`specs/testing.md`).

- A node with the token joins a running fabric and cluster with no
  change on any other leaf.
- A node without the token, or with a wrong one, gets no link (control:
  the same node with the token gets one).
- A joined elastic node cannot send from another member's address or pod
  block (control: its own addresses pass).
- A node that vanishes loses its routes within the BFD bound, its link
  within the silence time and its Node object after that.
- A pod on an elastic node does not reach the metadata service (control:
  the node's host does).
- Every clause the hostile suites prove for a static leaf still holds
  with elastic leaves present.
