# The data plane contract

One file. Every promise the clan services make about packets, guards and
network changes is a clause here. A promise that is not a clause is not
promised.

- Date: 2026-12-05 (the round after review 2026-12-05). This file is ahead of the
  code: it states the TARGET, and says for each clause what is true today.
  Part 2 built it (its plan is in git, D161); a change that lands a
  clause changes its status here in the same commit.
- It is a living document. The owner changes it when a better design or
  a use case needs it. The safety behaviour itself never drops.
- Evidence of the review that wrote it: `specs/evidence/2026-11-29/`
  (the facts of two probe rounds on VMs).

## 1. How to read a clause

| Column | Meaning |
| --- | --- |
| Id | Stable. `DP-<area><n>`. Code comments, suites and docs cite it. Never reused. |
| Promise | The behaviour, in one or two sentences. What an actor can and cannot do. |
| Owner | The service or library that must keep it. |
| Mechanism | How the target design keeps it. A mechanism may change; the promise may not. |
| Today | The status at `4214cb3` (words below). |
| Proof | The suite verdict or the check that proves it. For a clause that is not proven: the proof part 2 must add. |

Status words:

| Word | Meaning |
| --- | --- |
| `proven` | A VM suite verdict or a static check proves the promise today. |
| `field-proven` | Planned word (D120): a field check on a real provider proves the promise. The clause names the check, its date and the clanServices commit, and points at external-systems/infrastructure `documentation/docs/field-checks.md`. No clause carries it yet, and `checks.contract` does not know it yet. |
| `built` | In code. Checked by eval or nix-unit only. No VM proof. |
| `planned` | Decided. Not in code. |
| `broken` | A VM probe showed the promise FAILS today. The review file has the evidence. |
| `fix-held` | Added to `broken` or `planned`: a prototype of the mechanism was probed on a VM and held, with its control. |
| `withdrawn` | The promise went with its mechanism. The row stays so the id is never reused. |

Rules for proofs (enforced by `checks.contract`, DP-T1):

1. Every clause names at least one proof, or one stated limit (§11).
2. A "cannot" proof (a hostile verdict) has a positive control in the
   same run: the same path works for the actor that is allowed.
3. A verdict id in a suite belongs to one clause. A verdict that no
   clause names fails the check.
4. A proof on a fixture is not a proof of a service. The suite must run
   the service's code.
5. `k3s` and `rke2` are proven separately where the mechanism differs.
6. Planned (D120): a clause about what a provider does (its API, its
   metadata service, its network) cannot be `proven` by a VM suite
   alone. A VM suite proves our side against a fake provider; the
   clause becomes `field-proven` by a scripted field check on a test
   stack of external-systems/infrastructure.

## 2. Actors

| Actor | Who | Trust |
| --- | --- | --- |
| Outsider | Any host on an underlay network, a LAN, the Internet, a WAN | None. |
| Tailnet machine | A machine of the clan's tailnet that is no node of the cluster | Its own addresses only, and what the tailnet's policy allows its tag. |
| Entry | A machine that takes a cluster's public addresses (`edge`) | Sends to the public addresses only (D275, D278). |
| Pod | A workload in a cluster | None by default. A pod is a source like any other. |
| Zone host | A host behind a `router` zone | Its zone's prefixes only. |
| Builder client | A machine or CI key allowed to build on a remote builder | Per trust domain (§9). |
| Operator | Holds deploy access or a cluster-admin kubeconfig | Trusted. Mistakes by the operator are caught at eval where possible (§10). |

## 3. Sender truth

The root finding of the review. On a Cilium device, eBPF delivers a
packet to a local pod before netfilter sees it, and Cilium decides who
the sender is by source address. So nft guards, and the tailnet's
policy on other machines, do not protect the first Cilium node.

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-S1 | A packet that arrives on a link that is no tailnet link, with a source inside the tailnet, a pod CIDR, or with one of the receiving host's own addresses as source, is dropped before any pod or guard sees it. Both families. | kube | An own tcx source filter, attached ahead of Cilium on every Cilium device outside the tailnet, of either link kind (Ethernet or WireGuard: the filter reads the network header). Deny set from the consumed contract. Built at Nix build time. The host's own addresses: on every link that is not inside, a source in the maps `own4`/`own6` (this host's addresses, from procfs at every apply and every full check, 3 s) is dropped and counted per link (`hits`: `<link> <count> own`); a DHCP address is covered within seconds; the unspecified address is never in them (R2). | `proven` on k3s and rke2 for a forged tailnet source (KH01); the mechanism is `proven` alone, both families, with a link's own allow set and for the host's own addresses (`guards` G07, G10 to G16) | `<distro>-tailnet-hostile` KH01: a forged tailnet source on the underlay reaches no port of the API; control: the forged packets arrive and are counted. `guards` G07, G10 to G13, G15, G16: each with a control on the same link. |
| DP-S2 | A zone host can only send with a source inside its zone's prefixes. | router | The router drops a packet from a zone link whose source is not routed back to that link (`fib saddr . iif oif missing`: the zone's static prefixes, its delegated /64, a routed subnet behind it). Exempt: the unspecified address (a DHCPv4 discover, duplicate address detection). | `proven` on a router (a source must be routed back to its zone link: `fib` check in prerouting raw) | `router` R13, R26 (hostile phases: judged on the counters of the zone source check and the hook's egress check, each with a control on the host's own source). |
| DP-S3 | Withdrawn (owner, T8, T25). The transit tunnel of the fabric border is gone; the edge tunnel replaces it. Its promise lives in DP-S6 (the border end) and DP-F26 (the backend end). | routed-fabric | none | `withdrawn` | none |
| DP-S4 | A pod cannot send with a source address that is not its own. | kube | Admission refuses the Cilium annotations that switch source verification off (DP-K4), also through `pods/status` and `namespaces/status` (`clan-status-annotations`: a changed annotation only). | `proven` on k3s at admission: a pod or a namespace with a Cilium annotation other than the pod pool choice is refused (K63). The packet proof (an annotated pod's forged packets) is not written: the annotation cannot be set any more. The status path is `built` (nix-unit `test_admissionHostPortsStatusHelm`; the probe of 2026-12-05 showed it open before) | `<distro>-guards` K63, K57 (`pods/status`, `namespaces/status`: an added annotation is refused; control: a status write with no Cilium change is admitted, the main resource still refuses). |
| DP-S5 | A source filter that is detached is first again within 2 s; one forced off its link within 5 s. One that cannot be attached keeps the machine locked down until it can (DP-H3). A link that appears while the filter is applied gets it in the next round, with its entries: an inside link is never filtered as an outside one (`checks.guards-source-filter`). On a Cilium node that lockdown closes the host only (L12). | kube | The filter is a pinned tcx `bpf_link` per link: a plain detach (`bpftool net detach`) is refused; detaching it means removing its pin, which the verifier sees by a stat every round (0.3 s); a link forced off with its pin left is seen by the full check every tenth round (3 s). The guard verifier counts the source filter as a guard: a link without it gets it at once, by an `apply` in the background (the tables are checked meanwhile). It keeps the result of the last filter check: a filter that cannot be attached (an apply ended and the check still fails, or 3 s passed) keeps the lockdown until a later check passes; the lockdown is lifted only when every guard table is there and that check passed (`specs/guards.md` §5). `clan-source-filter apply` holds a lock and first finishes a crashed apply (§4). A lockdown at every new link would drop BFD on the other links. | `built` on every kube node; the re-attach (G14), the stuck filter (G17), the lock (G18), the pinned link (G29) and the bounds with the verifier running (G19, G26) are `proven` alone (`guards`) | `guards` G14; G19 (the pin removed while the verifier runs: first again within 2 s, the forged source refused after); G26 (the link forced off, pin kept: within 5 s); G29 (a plain detach leaves the filter first); G17 (a filter that cannot be attached keeps the lockdown in 40 samples of 10 s, loaded once; control: it lifts once apply works); G18 (two applies at once both succeed, attached once). |
| DP-S6 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); a forged inside source is dropped at the entry (`k3s-tailnet-entry-node-hostile`). | edge | none | `withdrawn` | none |

## 4. Between machines

The transport is the clan's tailnet (D264 to D273, D300). What it
promises is in `specs/tailnet.md` and `specs/tailnet-services.md`, and
each promise there is a decision row with its suite. Most clauses below
belonged to the host fabric and are withdrawn; their ids stay taken.

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-F1 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; who may send what is the tailnet's policy and the node's guard (D266, D273). | routed-fabric | none | `withdrawn` | none |
| DP-F2 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no machine relays for another but an entry (D275). | routed-fabric | none | `withdrawn` | none |
| DP-F3 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; a tailnet address has one route, tailscale's. | routed-fabric | none | `withdrawn` | none |
| DP-F4 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; machines learn no routes from each other by BGP; an entry takes a cluster's public addresses only (D275). | routed-fabric | none | `withdrawn` | none |
| DP-F5 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no fabric session carries a cluster's addresses. | routed-fabric | none | `withdrawn` | none |
| DP-F6 | Withdrawn with the fabric border (T8). An unused entry address is DP-F25. | routed-fabric | none | `withdrawn` | none |
| DP-F7 | Withdrawn with the fabric border (T8). The path of outside traffic for an entry is DP-F23 and DP-F24. | routed-fabric | none | `withdrawn` | none |
| DP-F8 | Withdrawn with the fabric border (T8): no fabric machine has an upstream BGP peer. Provider BGP stays `planned` (option B of `specs/tailnet.md`). | routed-fabric | none | `withdrawn` | none |
| DP-F9 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no link contract exists. | routed-fabric | none | `withdrawn` | none |
| DP-F10 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no spine exists. | routed-fabric | none | `withdrawn` | none |
| DP-F11 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no fabric link exists. | routed-fabric | none | `withdrawn` | none |
| DP-F12 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no fabric FRR exists. | routed-fabric | none | `withdrawn` | none |

### 4.1 Efficiency (owner, 2026-11-30)

The owner's meaning of "performant" (`specs/use-cases.md` §1). Nothing
here is measured yet. Numbers from VMs on one host are relative only.

| Id | Clause | Owner | Mechanism | Status | Proof it needs |
| --- | --- | --- | --- | --- | --- |
| DP-F13 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; two machines of a tailnet talk directly, or through a relay (D270). | routed-fabric | none | `withdrawn` | none |
| DP-F14 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; tailscale picks the direct path. | routed-fabric | none | `withdrawn` | none |
| DP-F15 | Pod traffic between nodes is encrypted once, by the tailnet, and never encapsulated by Cilium: Cilium encryption off, native routing. | kube | Native routing only (D72). | `proven` on k3s and rke2 (K95) | `<distro>-single` K95: cilium-config sets neither `enable-wireguard` nor `enable-ipsec`. |
| DP-F16 | No fragmentation and no black hole by size: every path carries a full-size packet of the pod MTU. | netif, headscale, kube | The pod MTU follows the tailnet's MTU (`network.mtu`). | `built` (nix-unit `test_ciliumValuesMtu`). An underlay MTU below the real path is a black hole (stated limit) | nix-unit `test_ciliumValuesMtu`. Owed: a do-not-fragment matrix, pod to pod and client to Service, at the derived MTU. |
| DP-F17 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no fabric BGP exists. | routed-fabric | none | `withdrawn` | none |
| DP-F18 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no fabric path exists. | routed-fabric | none | `withdrawn` | none |
| DP-F19 | The fast path is in use on every node: Cilium BPF host routing, no fallback. A packet between two pods of one node never leaves it. | kube | The Cilium profile sets `enable-host-legacy-routing: false` explicitly and `cilium.helmValues` cannot turn it on; a datapath check on every node fails visibly when the agent does not run BPF host routing (D87). | `built`: the profile and the datapath check (nix-unit `test_ciliumDatapathProfile`); a probe boot of `rke2-single` (2026-12-05) reports BPF host routing. History: k3s probe (`2026-11-30/run-e.md`) | `<distro>-single` K93 (the datapath check succeeds and reports BPF host routing), K94 (netkit, the bandwidth manager with BBR). A capture cannot prove the fast path: a flow between two pods of one node stays on the node with any host routing, so the agent's own report is the proof. |
| DP-F20 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; no fabric exists to measure. | routed-fabric | none | `withdrawn` | none |
| DP-F21 | Withdrawn (D300): the host fabric (`routed-fabric`) is gone; access is a tag and a policy rule (D266), no route level. | routed-fabric | none | `withdrawn` | none |
| DP-F22 | A planned restart or reboot of a node moves its pods and its public addresses away first, when another node can take them. (T17, T18.) | kube, floating-ip, edge | Every node cordons itself on logind's PrepareForShutdown (a server with the admin kubeconfig, an agent with its kubelet's credential), a server also drains, the boot uncordons only by its own marker; a server deletes the Failed pods a shutdown left that a controller owns (`<prefix>-<instance>-shutdown-leftovers`, every 5 minutes on the kube-controller-manager Lease holder). `floating-ip` moves the address before the machine goes down. | `proven` on k3s and rke2: a worker that shuts down under load loses no request; on k3s the public addresses move within 5 s of a planned shutdown | `<distro>-tailnet-elastic` (`TAILNET_ELASTIC_OK`); `k3s-tailnet-floating-ip` (`TAILNET_FLOATING_IP_OK`); nix-unit `test_drainAndNodeName`. |
| DP-F23 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); an entry reaches every node with a ready backend: DP-K28. | edge | none | `withdrawn` | none |
| DP-F24 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); answers leave by the entry that holds the address (`<distro>-tailnet-entry-node`). | edge | none | `withdrawn` | none |
| DP-F25 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); its refusals are D275's. | edge | none | `withdrawn` | none |
| DP-F26 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); what the tunnel of an entry carries is D275's and D278's. | edge | none | `withdrawn` | none |
| DP-F27 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); an entry keeps its flows' paths on purpose (D298). | edge | none | `withdrawn` | none |
| DP-F28 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); the clamp is the entry's. | edge | none | `withdrawn` | none |
| DP-F29 | Withdrawn (D300): the roles `border` and `backend` of `edge` ran over the fabric. The role `entry` replaces them (D275, D278); a dead backend is DP-K28's. | edge | none | `withdrawn` | none |
| DP-F30 | Withdrawn (D300): a service on a machine that is no kube node is served by `ingress`, no edge tunnel. | edge | none | `withdrawn` | none |
| DP-F31 | No BGP daemon aborts when a peer is lost or comes back. | edge, kube | No `timers delayopen` on any neighbour. | `built`; every suite fails on a bgpd abort (DP-T7). History: 9 aborts in 13 cuts with it, 0 without (`2026-12-01/run-r.md`) | Every suite's end (DP-T7); `<distro>-tailnet-entry-node` cuts and returns an entry. |

## 5. Kube: packets

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-K1 | A pod refuses every sender that is no node of its cluster and no pod of its cluster, unless the pod or its namespace is labelled `clan.lol/outside=allow`, or `tailnet` for the tailnet's addresses only (D302). On every node, whichever node the packet entered by, by the pod's address and through a ClusterIP. A machine of the tailnet that is no node is refused like an outsider. | kube | The clusterwide policy `clan-outside-to-pods`, loaded from a file on every node (`static-cnp-path`) AND kept as an API object. It denies `world`. With DP-S1 and DP-K2 the sender Cilium sees is the true one. | `proven` on k3s and rke2 | `<distro>-tailnet-hostile` KH02 (the underlay does not reach a pod; control: its node does); `<distro>-tailnet-join` KT06 (a tailnet machine that is no member does not, also with the routes accepted; control: the server's node does); nix-unit `test_outsidePolicy`. |
| DP-K2 | A Service front never hides the sender. Every outside-facing Service (NodePort, LoadBalancer, `externalIPs`) uses `externalTrafficPolicy: Local`. | kube | A MutatingAdmissionPolicy defaults it; a ValidatingAdmissionPolicy requires it. Owner decision 2026-11-29. | `proven` on k3s: the mutating policy stores `Local`, also over an explicit `Cluster` (K60); the validating policy requires it | `<distro>-guards` K60; nix-unit `test_serviceSources`. |
| DP-K3 | Every Service front carries source ranges inside the allowed set: members, pod CIDRs, the operator's `serviceSources` list. In every namespace, `kube-system` included. No pod off the host network takes a `hostPort`, in any namespace. | kube | Admission policies `clan-service-sources` and `clan-host-ports-pods`, bound to every namespace. No namespace exemption. | `proven` on k3s, `kube-system` included; no namespace exemption exists. The `hostPort` refusal is `built` (nix-unit `test_admissionHostPortsStatusHelm`) | `<distro>-guards` K18, K55 (a `hostPort` refused in `kube-system` and in a privileged namespace; control: a host-network pod is admitted), K61; every bundle Service passes (the clusters start). |
| DP-K4 | A Service or pod annotation cannot change what the guards mean. | kube | Admission allowlists the Cilium annotation keys on Services (`service.cilium.io/*`, `lbipam.cilium.io/*`, `io.cilium/*`) and refuses the pod and namespace keys that switch source verification off; also through `services/status`, which may not change `clan.lol/pool` either. | `proven` on k3s for Services (K62: the deny switch, the type, an alias, an unknown key refused; allowlisted, foreign and look-alike keys admitted). Labels on a Service are not judged (stated limit). The status path is `built` (nix-unit `test_admissionHostPortsStatusHelm`) | `<distro>-guards` K62, K58 (`services/status`: a refused annotation and a pool-label change are refused; control: a status write with no change is admitted). |
| DP-K5 | A packet for the pod or Service CIDRs that arrives by a link that is no tailnet link, pod link, loopback or declared inside link is dropped and counted. | kube | The kube guard table (D74). | `built`. History: 0 of 19 IPv4 and 0 of 21 IPv6 packet kinds passed (the probe of 2026-11-29) | nix-unit `test_sharedGuards`. `<distro>-tailnet-hostile` sends such packets to a pod (DP-K1). |
| DP-K6 | A node port answers only the sources of the firewall matrix. No link is trusted. | kube, netif | `lib/kube-cluster/firewall.nix` (D76). netif `firewall.trust` is deleted. | `proven`. The option `firewall.trust`, which put an accept ahead of the whole matrix, is removed (slice 2) | `<distro>-guards` K20 to K24, K27, K41, K42; nix-unit: no option exists that trusts a link. |
| DP-K7 | Pods cannot use a router's non-fabric zones or any range another service marks as off limits. | kube, gateway | Every service whose table is a boundary exports "ranges pods must not reach". Kube renders them as an egress deny. A router's zones: the static networks are in the export; a zone's delegated /64 changes at run time, so on a router that is a kube node the prefix hook keeps a policy rule `from <the node's pod CIDR> to <the /64> prohibit`, which Cilium's FIB lookup and the kernel both honour (`specs/gateway.md` G44); pods of other nodes meet the router's forward chain. | `built`: the static networks of a router's zones (no suite) and the delegated /64 on a router that is a node. History: the delegated /64 was proven by a suite on the fabric (D300 removed it); the first design, a netdev egress chain, was broken: Cilium's redirect skips it | nix-unit `test_guardPolicies`, `test_hookStaticAndPods`; `checks.router-prefix`. |
| DP-K8 | ClusterMesh peers are connected: KVStoreMesh shows every peer ready. | kube | Peers dial the internal VIP, the only exposure (D83). A peer's KVStoreMesh pod keeps its own address toward that VIP: the BPF ip-masq-agent's `nonMasqueradeCIDRs` hold the native ranges, the fabric ranges and the VIP of every peer the cluster dials; the front's source ranges admit the peers' pod CIDRs. | `built`. No two clusters on a tailnet are linked yet (`specs/tailnet-services.md`): no transport carries a mesh today. History: proven on the fabric (2026-12-04, PR #58) | nix-unit `test_clustermeshPeerRendering`. Owed: a suite, with the mesh on the tailnet. |
| DP-K9 | A cluster node forwards only between declared link pairs (DP-H1). | kube | The shared forward table. | `built`: a node declares pods and the tailnet only (nix-unit `test_sharedGuards`). History: `fix-held` on k3s and rke2 (`2026-11-30/run-a.md`, `run-c.md`) | nix-unit `test_sharedGuards`; the mechanism alone is DP-H1. |
| DP-K29 | A private address answers no outsider; only the public pools do. (Review 2026-12-08 R4.) | kube, edge | An entry takes only the public pools' addresses, and the pool rules of the Service admission policy keep a requested address in the pool the Service names. | `proven` on k3s | `k3s-tailnet-entry-hostile` EH01: the public asks the entry for a pod, a ClusterIP and a node, and gets no answer; control: the packets arrived at the entry. |

## 6. Kube: the guards stay

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-K10 | The guards of §5 exist from the first pod on, on every node, and come back when deleted or edited. | kube | Pod guard: a file on every node (`static-cnp-path`). Every guard's API object is in the bundle that only the `clusterInit` server applies; that apply also stores the guard copy (`kube-system/clan-guards`). A timer on every server applies the copy again with server-side apply as `clan-bootstrap` (force): an absent guard is created, an edited one is put back (R20), and each one changed is logged (`GUARD RESTORED`); never from the server's own generation (D85). | `proven` on k3s and rke2 for the file guard (K65), the restore (K66, K67, K71) and the restore on a non-writer and with the writer down (K87 to K89, K96). The repair of an edited guard (R20) is `proven` on k3s and rke2 (K112: a binding edited to Warn is replaced whole by the next keeper run, the targeted VM runs of 2026-12-09; nix-unit `test_guardsKeeperWiring`) | `<distro>-guards` K65 (waits until every agent dropped the API rule), K66, K67, K71 (an object the copy lacks is not brought back from the node's own bundle; control: back in the copy, it is restored), K112 (a binding edited to `Warn` is put back by the next keeper run and logged; control: a run with nothing edited logs no restore); `<distro>-single` K96 (every keeper green after boot); `<distro>-decider` K87 (the writer crashed: a deleted CCNP and binding are restored by another server's keeper from the stored copy; control: both were gone), K88 (only the init server holds the bundle and the apply unit), K89 (every keeper green, also with the writer down); nix-unit `test_bootstrapBundleWiring`, `test_guardCopy`, `test_guardsKeeperWiring`. |
| DP-K11 | The guards are verified by behaviour, not by presence. A node whose guards do not hold reports failure. | kube | A verify step on every server: dry-run creates that each policy must refuse by name (a NodePort in `default` and in `kube-system`, a Cilium-annotated pod, a hostPort pod in `kube-system`, on rke2 a HelmChart) and an unranged `Cluster` LoadBalancer that must come back with the default ranges and `Local`. A missing guard copy fails too. | `proven` on k3s: with the binding gone and no way to restore it, the guards unit fails and says "GUARD DOES NOT HOLD" (K69); with its bundle it restores and succeeds. The other probes are `built` | `<distro>-guards` K69: the copy and a binding deleted, the unit fails with `GUARD COPY MISSING` and `GUARD DOES NOT HOLD`; control: after the writer's apply the copy is back and the unit succeeds. |
| DP-K12 | No option can turn a guard off by accident or as a side effect, and no option hands Cilium or the guards to day-2 tooling. | kube | `configOverrides` is deleted. Typed options cover the real needs (`kubelet-arg`, `disable`, `kube-apiserver-arg` are the only keys in use). R23 (owner, 2026-12-08): Cilium, its BGP and LB-IPAM objects and the guards are always Nix-owned; `bootstrap.apply` and `outsideIngress.policy` are deleted (D43). | `built`: `configOverrides`, `distroDefaults`, `nodePorts.admission`, `bootstrap.apply` and `outsideIngress.policy` are gone; every admission policy and the pod guard render with no option (nix-unit `test_serviceSources`, `test_outsidePolicy`, `test_noBootstrapOffRamp`, `test_writerAndRepair`); `kubelet.args` and `apiServer.args` take the flags of `lib/kube-cluster/flags.nix` only (nix-unit `test_noFreeFormDistroConfig`, `test_flagAllowlistsHoldNoGuardFlag`) | nix-unit: no free-form distro config and no off-ramp exist; each typed option is checked. |
| DP-K13 | A Service judged under an old member list, or admitted while a guard was away, is judged again. | kube | The default ranges list no member and no fabric range: the pod CIDRs only, so a join changes nothing. A member or a pod is translated at `connect()` and never judged by ranges; with the traffic policy Local no front forwards through another member. (Decided in the build: a fabric range in the defaults would admit every fabric member, also one outside the cluster, against K13.) Socket LB is explicit (`bpf-lb-sock: true`) and `cilium.helmValues` cannot turn it off. The guards unit re-judges every Service in one dry-run update and reports one that a validating policy refuses or whose `loadBalancerSourceRanges` or `externalTrafficPolicy` a mutating policy would change. | `proven` on k3s for the report (K68: a Service admitted while the binding was away is listed by the next run, not changed). The default ranges list no member (nix-unit, K18 control). The mutation case is `built` (nix-unit `test_guardCopy`). The late-member phase is not written | `<distro>-guards` K68, K59 (an unranged `Cluster` LoadBalancer admitted while the bindings were away is reported as a mutation and stored unchanged; control: it was admitted as asked); nix-unit `test_serviceSourcesFabricOrigin`. |
| DP-K14 | Exactly one cluster exists per instance. A server never founds a second one. Any Ready server can be made the `clusterInit` server. | kube | The init decider (D78): an etcd directory counts as data only after a good start of this server (the started mark), so a server whose join failed, made `clusterInit`, asks the members and never founds. Every server writes the started mark (R8), so a live member made `clusterInit` (the writer-lost runbook) starts. `data-dir` and `node-name` are not settable (DP-K12). | `proven` on k3s and rke2 (`<distro>-decider`). The mark on every server is `built` (nix-unit `test_writerAndRepair`) | `<distro>-decider` (`DECIDER_WIPED_INIT_REFUSES_OK`: a wiped init server refuses and makes no second etcd); nix-unit `test_writerAndRepair` (every server's distro unit writes the mark). |
| DP-K15 | The distro runs only what the contract names: no helm-controller work, no servicelb, no kube-proxy, no packaged add-on. | kube | Distro flags that the distro really reads; on rke2, which cannot switch the controller off, an empty chart set and an admission refusal; `clan-no-helm-charts` admits only the update of an object being deleted (finalizer removal). | `built`: every packaged add-on disabled on both distros; rke2 refuses `helm.cattle.io` objects by admission (`clan-no-helm-charts`). The finalizer exception is `built` (nix-unit `test_admissionHostPortsStatusHelm`) | nix-unit `test_distroRunsNoPackagedAddon`, `test_serviceSources`; `rke2-single` starts with the policy; `rke2-guards` K72 (a HelmChart made in the gap cannot be updated, its finalizer removal is admitted and the delete completes; control: a create is refused after restore). |

### 6.1 No cloud controller (owner, 2026-11-30)

Use cases U19 and U20 (`specs/netif.md` §2). The owner's rule: Cilium
and FRR always own routes and LoadBalancer Services. A cluster needs no
provider cloud controller manager (CCM). What the owner wants from a
cloud is its CSI driver (volumes), which is day-2 and runs without a
CCM. There is no `cloudController` option.

Planned change (owner, 2026-12-16; D115): a cluster may run its
provider's cloud controller with one controller on, the node lifecycle
controller. It deletes the Node object of a server that is gone. The
node, route and Service controllers stay off: Cilium and FRR still own
routes and LoadBalancer Services, and node addresses stay the fabric
loopbacks. The kubelet sets its own provider id and still never runs
with `cloud-provider=external`, so DP-K16's clause stays; its proof K90
(no cloud controller pod) changes when this is built. Unverified until
phase 3. Until then this section describes every cluster.

| Id | Clause | Owner | Mechanism | Status | Proof it needs |
| --- | --- | --- | --- | --- | --- |
| DP-K16 | No node waits for a cloud controller: the kubelet never runs with `cloud-provider=external`, and no node keeps a cloud startup taint. | kube | Both distros set `disable-cloud-controller` (rke2 too, D90) and pass the kubelet's `node-ip` themselves; no option sets a kubelet cloud flag. | `built`: no code sets a kubelet cloud flag and the flag allowlist refuses `cloud-provider` (nix-unit `test_noCloudController`, `test_distroRunsNoPackagedAddon`). The probe of 2026-12-05 found rke2's own cloud controller and `--cloud-provider=external`; a probe boot of `rke2-single` with the fix shows neither | `<distro>-single` K90 (no cloud-controller-manager pod), K91 (the kubelet runs without `--cloud-provider`; control: its `--node-ip` is read), K92 (no `node.cloudprovider.kubernetes.io/` taint; control: a probe taint is seen); nix-unit (`kubelet.args.cloud-provider` refused). |
| DP-K17 | A host-network pod on a cloud machine reaches the provider's link-local metadata address. Other pods do not. | netif, kube | The lease's route to the metadata address; guards admit it for the host only. | `proven` on k3s and rke2 | `<distro>-tailnet-hostile` KH04: the node reaches a fake metadata server on its uplink, a pod does not; control: the pod reaches another address of that machine, and is seen as its node. |
| DP-K18 | The Kubernetes node name equals the machine name, so a cloud driver can map a node to its instance. | kube | Node name rendered from the inventory. | `built`: `node-name` is the machine name, rendered (nix-unit `test_drainAndNodeName`) | nix-unit. |
| DP-K19 | Mixed clusters work: machines of several providers and bare metal in one cluster. A label tells a per-cloud driver where to run. | kube | `nodeLabels`, `region`, `zone` per machine; no cloud controller sets or removes them. | `built`. History: a cluster of two classes ran on k3s and rke2 (PRs #66, #67, #69; `2026-11-30/run-f.md`) | nix-unit `test_drainAndNodeName`. |
| DP-K20 | A typed scrape allowance (source machine, host ports) opens exactly those ports of every node's host for that machine, and nothing else; no machine that is no node reaches a pod (DP-K1). (T10.) | kube | Node firewall row, for the addresses of the machine's tag. No pod is opened (`specs/host-services.md` §3, owner 2026-12-05: pods push): the pod guard drops a machine that is no node (`world`) and has no exception for a scraper. | `proven` on k3s | `monitoring-tailnet` (`MONITORING_TAILNET_OK`: the server reads every target, no other tailnet machine does, and a server whose tag is gone is refused by the node itself); nix-unit `test_hostServiceGuards`. |
| DP-K21 | Every LoadBalancer address comes from an LB-IPAM pool with one owner per address and port (T14). A public pool only serves Services that name it (`clan.lol/pool`) and set `externalTrafficPolicy: Local`; a requested address lies in its pool (T16). No pool holds a node's own address. | kube | No Node IPAM. Pool `serviceSelector` by `clan.lol/pool`; a pool never gives out a CIDR's first or last address (`allowFirstLastIPs: No`, R38); only `kube-system/clustermesh-apiserver` may request the mesh VIP (B8); the pool rules in the Service admission policy; a Service in a public pool may take any source range. An eval assertion refuses a pool block that holds a node address; one owner per entry address and port is an eval assertion too. | `proven` on k3s: no Node IPAM (a Service without a pool gets no address); a requested address outside the pool or without a pool is refused (K64); eval refuses a pool block that holds a node address. A public pool's any-range allowance is `built` (nix-unit) | `<distro>-guards` K64; nix-unit `test_poolHoldsNodeAddress`, `test_serviceSources`. |
| DP-K22 | A floating address moves only to a healthy candidate, never has two holders, and stays put when the provider or the cluster cannot answer. During a move only one border draws the entry's replies. Healthy on a border: the node is Ready, the member is not drained, the provider's gateway on the uplink answers, and the entry has at least one ECMP path. The decider stays within its own budget of provider calls and holds no right beyond the anchor. (T24.) | floating-ip | `specs/floating-ip.md` §9: a lock in the cluster (a ConfigMap with a Lease's fields; the service needs a cluster, P4), health, hysteresis, a pluggable provider. The entry's anchor follows the provider. Every interval runs on the candidate's monotonic clock; a Lease expires on local observation (no change of it seen for `duration`), never by comparing the holder's clock; an unhealthy holder never moves an address; a held anchor is put back every tick; a failed move releases the entry only when no address of the instance points here; provider output that is no `{"target": …}` object is a provider error; the provider gets a deadline below the decider's timeout. The Lease's age is taken at the read, after the health check; one extra provider read at timeout + 10 s after acquiring and after each move; the anchor is staged during a move (DP-F24). A provider record per kind: Robot's timeout 150 s (below 130 an eval error), an hourly budget of reads and moves split over the candidates, a fenced border's checks back off to 15 minutes, a failing move backs off to the timeout. The decider is a `DynamicUser` unit with `CAP_NET_ADMIN` and `CAP_NET_RAW` only; the token and the node's identity are its unit credentials (`specs/floating-ip.md` §4, §9). | `proven` on k3s with the mock provider: the first healthy candidate takes the lock, moves the address and holds the entry; a second takes nothing; a rollout moves nothing; with the cluster down 45 s nothing moves and the address is served; with the holder unhealthy and the provider down nothing moves, and with the provider back it moves once to the healthy candidate; the old holder takes nothing back; after the holder's crash the other serves it. The provider contract: 22 cases against the mock (28 with the hcloud CLI). The decider's rules above are `built` (`checks.floating-ip-decider`, 30 cases with controls), and so are the staged anchor, the recheck, the Lease's age at the read, the health of the drain and the gateway, the budget and back-off (review 2026-12-08 R15, R17), and the sandbox (R34, nix-unit). The real APIs are a field check | `k3s-tailnet-floating-ip` (`TAILNET_FLOATING_IP_OK`: a quiet time, a rollout, an API outage of 45 s, a dead provider with an unhealthy holder, every candidate unhealthy, a planned shutdown, a crash); `checks.floating-ip-contract`, `checks.floating-ip-decider`; nix-unit `floating-ip` (`test_sandbox`, `test_config`, `test_assertions`). |
| DP-K23 | Withdrawn (D300): a router zone with `fabric = true` led into the fabric. A guest that needs a private service gets a tailnet client, or the service is public. | router, kube | none | `withdrawn` | none |
| DP-K24 | A pod reaches a host service only when the service's owner exported it for that cluster AND the pod's namespace carries the service's label. The service sees the pod's own address. | kube, the exporting service | The `host_service` export (`specs/host-services.md` §4, §8): one firewall row on the host for the cluster's pod CIDRs and the port (on a node: to its tailnet address only, DP-K20); in the cluster an egress deny for every namespace without `clan.lol/to-<name>=allow`, as a file on every node and as an API object. Two admission policies keep Services off exported host ports (§7.1). An exported endpoint gives what it names and no more: the monitoring endpoint is a write-only push front (`specs/host-services.md` §9.6), never Prometheus's API; it sets the pushing pod's own `cluster` label from its source address and caps the series. | `proven` on k3s: a pod of a labelled namespace pushes to the monitoring server over both families and the server sees the pod's own address; a pod without the label, and every other machine, does not reach it; the pushes of an outage arrive later | `monitoring-tailnet` (`MONITORING_TAILNET_OK`); nix-unit `test_hostServiceGuards`. |
| DP-K25 | A pod keeps its own address toward a machine of the tailnet and toward a mesh peer; toward the outside it is masqueraded as before. | kube | The BPF ip-masq-agent: `nonMasqueradeCIDRs` are the native ranges, the tailnet's ranges (both families) and the peers' mesh VIPs (DP-K8). Machines that pods push to accept the pod routes of the tailnet. One mechanism with DP-K8. | `proven` on k3s and rke2 | `<distro>-tailnet-join` KT05 (a pod sees the pod of another node at its own address, both families); `monitoring-tailnet` (`MONITORING_TAILNET_OK`: the server names the cluster by the pod's source address); nix-unit `test_ipMasqAgent`. |
| DP-K27 | Cilium's L7 policy rules (HTTP and DNS) work on every node, and the node firewall's exemption for them opens nothing to anyone else: a pod that forges the proxy mark reaches no closed host port. | kube | Cilium redirects an L7-selected connection with TPROXY (mark `0x200` under `0xf00`, a transparent socket; netkit refuses BPF TPROXY). The node firewall accepts exactly `meta mark and 0x00000f00 == 0x00000200 socket transparent 1` in `nixos-fw` rpfilter and input, on every link (a remote client's redirect arrives on a fabric link). A pod cannot set the mark the host sees: Cilium overwrites it, and `NET_ADMIN` needs a `privileged` namespace. IPv4 needs `src_valid_mark = 0`, which tailscaled would set to 1 (`specs/kube.md` §11.1). | `built`; probe 1206 P9, P10: L7 rules both families, same node and across nodes; a forged mark from a privileged pod reached neither 10250 nor 9963 | `<distro>-guards` K35 (an HTTP rule allows `/ok` and refuses `/deny`; a DNS rule resolves the allowed name only; control: without an L7 rule both pass), K36 (a privileged pod that marks its packets `0x200` reaches no closed host port; control: the port answers its node's scraper row); `<distro>-tailnet-l7` KL01 to KL05, KL07 and KL08 on the tailnet (control: with the setting on, IPv4 fails) |
| DP-K28 | A public LoadBalancer address is announced by every node with a ready backend and by no other; every entry gets one path per such node; a flow stays on one node; the backend sees the client's address; the path goes within seconds of its last backend. (R3, review 2026-12-08.) | kube, edge | Cilium's BGP control plane announces a Service address of a public pool to the entries from the nodes with a ready local backend only (`externalTrafficPolicy: Local`, DP-K2); the entry spreads flows with the L4 hash and keeps each flow's path (D298). | `proven` on k3s and rke2 | `<distro>-tailnet-entry-node` (`TAILNET_ENTRY_NODE_OK`); `k3s-tailnet-entry` (`TAILNET_ENTRY_OK`: the client's address is kept, a dead worker's requests go to the others, its return loses none). |
| DP-K30 | Cilium, its BGP and LB-IPAM objects and the guards are owned by Nix alone. A hand edit of one is reported by every server and put back by the writer within one repair interval; one writer at a time applies; a report never touches traffic or a deploy. (R23, owner 2026-12-08.) | kube | The `clusterInit` server applies the bundle at its start, on a deploy that changes it, and on a repair timer (5 min), with server-side apply and force; an unchanged apply changes nothing. A writer Lease (`kube-system/clan-writer-<instance>`, three intervals): the writer applies only while the Lease is free, expired or its own, else `WRITER CONFLICT`; it releases the Lease when its units stop. Every server's guards unit compares the safety keys of `cilium-config` and every BGP, LB-IPAM and pod pool object with the copy the writer stored (cluster against cluster, never the server's own generation), only while every live object carries the copy's bundle id, and reports `CILIUM DRIFT` when two runs in a row see it. No lockdown, no `OnFailure`, no `wantedBy`: the guards unit stays timer-only. | `proven` on k3s and rke2 (K108 to K111, the targeted VM runs of 2026-12-09; nix-unit `test_guardCopy`, `test_writerAndRepair`) | `<distro>-guards` K108 (an edited `cilium-config` key and an edited pool are reported by the keeper after two runs; control: two runs with nothing edited report nothing), K109 (the writer's repair unit puts both back and the next two runs report nothing), K110 (a repair with nothing changed leaves every agent pod as it was; control: the repair ran); `<distro>-decider` K111 (a second server made writer while the first holds the Lease applies nothing and says `WRITER CONFLICT`; control: once the Lease has expired it takes it and applies). |
| DP-K26 | Withdrawn (`specs/host-services.md` §6): a node's host cannot be narrowed toward its pods, kubelet probes come from `host`. Stated as a limit there. | kube | none | `withdrawn` | none |

Not provable in VMs (metadata services and cloud volumes exist only on
the real cloud). Needs a docs check per driver and a field test on one
machine per provider:

- The Hetzner, AWS, GCP and Azure CSI drivers run without their CCM.
- The Hetzner driver's label that keeps it off Robot machines.
- Azure: the node name must equal the VM name (DP-K18).
- AWS: the metadata hop limit lets the driver's pods reach it.

Stated cost of no CCM: the Node object of a deleted VM stays until an
operator removes it; no instance-type labels. D115 removes the first
cost where a cloud controller runs.

### 6.2 Cloud is additive (owner, 2026-12-16)

On-prem clusters are the baseline. Everything a cloud adds (a cloud
controller, a provider id, elastic nodes, the Karpenter piece) is off
unless a cluster names its provider (D119; proposed values `none`,
`hcloud`, `aws`, default `none`; the option does not exist yet). The
cloud controller is our artifact with fixed flags, never a day-2
recipe (D118). How a cloud promise is proven: D120.

| Id | Clause | Owner | Mechanism | Status | Proof it needs |
| --- | --- | --- | --- | --- | --- |
| DP-K30 | A cluster that names no provider runs nothing of a cloud and renders nothing of it: no cloud controller, no provider id, no elastic-node or Karpenter piece. Both distros work this way on any machine, and a cloud feature never changes this path. | kube | One provider option per cluster, default none (D119). Every cloud piece is rendered only under it. | `planned`: no option exists. Today no cluster can run a cloud piece at all (DP-K16, §6.1), so the baseline holds by absence. | A check on the rendered configuration and bundle of a cluster with no provider: nothing cloud-related in it. The `<distro>` suites keep running with no provider, as the default matrix. With a fake provider: the provider id comes from the metadata service, no cloud taint, the node address stays the fabric address. On the real providers: field checks (`field-proven`). |

## 7. Routers

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-G1 | Withdrawn (D149): NAT64, CLAT and Jool are removed; every machine is dual-stack. Was: Only declared clients create translator state. | nat-gateway | none | `withdrawn` | none |
| DP-G2 | Withdrawn (D149): NAT64, CLAT and Jool are removed; every machine is dual-stack. Was: A client cannot take a healthy gateway out of service. | nat-gateway | none | `withdrawn` | none |
| DP-G3 | Withdrawn (D149): NAT64, CLAT and Jool are removed; every machine is dual-stack. Was: The translator namespace is never up without its guard. | nat-gateway | none | `withdrawn` | none |
| DP-G4 | Withdrawn (D149): NAT64, CLAT and Jool are removed; every machine is dual-stack. Was: A CLAT client keeps IPv4 when a gateway withdraws. | nat-gateway | none | `withdrawn` | none |
| DP-G5 | Withdrawn (D149): NAT64, CLAT and Jool are removed; every machine is dual-stack. Was: One CLAT, two modes. | nat-gateway | none | `withdrawn` | none |
| DP-G6 | A router forwards only what its zones declare: zone to zone and WAN to zone are refused, both families, every packet kind. | router | The router's forward chain. | `proven`: zone to zone and WAN to zone are refused in both families (TCP scans, ping, a lone ACK, UDP, forged sources); each refusal moves a drop counter of the router, each has a control on an allowed path. History: probe, 0 of 41 hostile shapes | `router`: the zone phase that uses `refused()` ( silent drop and the chain's drop counter, one allowed and one refused flow per direction) and R05 to R08, R10 to R12, R14 (controls: the same scan finds the declared WAN port and the service pinhole; the same ping and capture work on an allowed path). |
| DP-G7 | A router cannot lock out its own deploy path. | router, netif | The router opens the real `services.openssh.ports` on the deploy link and asserts it. | `proven` | nix-unit `router.test_deployPath` (9 cases, `deployZone` for Q5); `router` (`ROUTER_DEPLOY_PATH_OK`): the deploy address answers on sshd's real port. |
| DP-G8 | A forged router advertisement on the WAN cannot move a zone's addresses to the WAN. | router, netif | `accept_ra_pinfo = 0` on a DHCPv6 WAN; zone prefixes in a table ahead of `main`. | `proven` (a DHCPv6 WAN takes no prefix from an advertisement; static zone prefixes in table 250 ahead of `main`) | `router` R25; nix-unit `test_zoneSourceAndWanAdvertisements`. |
| DP-G9 | A zone host's rogue advertisement or DHCP changes nothing on the router. | router | The router accepts no RA on zones. | `proven` for advertisements: a rogue RA on a zone link changes no route (every table, RA-learned ones included) and no address of the router. A rogue DHCP server is not attacked: a zone link with a static address runs no DHCP client | `router` R15 (controls: the view holds the router's RA-learned WAN default; the rogue RA is captured on the router's link and a listening neighbour's view shows the rogue prefix). |

## 8. Host networking (netif, modes)

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-N1 | A network change that breaks the deploy link is rolled back. Always, also on first boot, also when other links work. | netif | The guard proves the deploy link, and every link declared required, on its own. | `proven` | `netif-guard`: rows 1, 2, 1a, 3, 4, 5, 5o, 7 and the interrupted rows as real switches (H22, `NETIF_GUARD_*_OK`); rows 4u and 6 in `checks.netif-guard-logic`. |
| DP-N2 | A change does not break a path that worked before. A path that was already down does not block a deploy. | netif | Every other target is judged before and after. Roaming links are exempt. | `proven` | `netif-guard` D02 (a target that was down before does not block; one that worked must still work: the row 4 phase); `checks.netif-guard-logic`. |
| DP-N3 | A deploy that does not change the network never fails because of the network. | netif | An unchanged bundle is not re-judged (`unchanged-unproven`, exit 0). A retry timer re-proves after `undecided`. | `proven` | `netif-guard` D03 (a firewall-only deploy during an outage exits 0, `unchanged-unproven`), D04 and D05 (the retry round applies nothing in the fault and proves afterwards). |
| DP-N4 | The status tells the truth. A rollback that worked is reported as a rollback; a bad bundle is marked bad and not applied again. | netif | Verify after an unclean rollback; status `rolled-back-unclean`; `passed` separate from `good`. | `proven` for the status words (a new target that never answers is `rolled-back`, not `undecided`; `rolled-back-unclean` in `checks.netif-guard-logic`). Not built: a `passed` record separate from `good` (NETIF-9 stays open) | `netif-guard` (row 4 phases, `NETIF_GUARD_TARGET_OK`), `netif-transaction` (`NETIF_TRANSACTION_OK`); `checks.netif-guard-logic`. |
| DP-N5 | An interrupted change (stop, timeout, power loss) ends on the last good network. | netif | A pending marker written ahead; rollback on SIGTERM; recovery at the next start. | `proven` | `netif-guard` D07 (a stop mid-change: `interrupted-rolled-back`, the old network back), D08 (a kill: the marker stays, the retry round puts the last good network back). |
| DP-N6 | A rollback restores everything the change touched: links, routes, DNS. | netif | DNS is in the bundle. | `proven` | `netif-guard` D06: after a rollback resolved holds the last good network's server; control: the failed generation names another. |
| DP-N7 | A DHCP or RA server gives a machine an address and a gateway on its link, and nothing else: no route for other ranges, no DNS unless allowed, no smaller MTU, no wider subnet. In every mode. | netif, modes | IfState mode: the dhcpcd policy; lease addresses get host routes, not the lease's subnet. NetworkManager modes: the same policy as connection settings. | IfState modes `proven` (the lease mask too: host routes only, no opt-in). NetworkManager modes `built`: the connection settings, the dispatcher hook and explicit MTUs are rendered and unit-tested; their packet proof is the probes (`2026-11-30/run-i.md`, `run-n.md`), no suite boots a NetworkManager victim. Limit there: the lease's subnet stays a connected route | `netif-hostile` H09 to H13, H18, H24 (IfState mode); nix-unit `modes.netifRendering.test_networkManagerLinkPolicy`. |
| DP-N11 | Every link a NetworkManager mode declares carries the netif per-link baseline (`arp4`, the RA keys), as IfState links do. | netif, modes | Per-link `boot.kernel.sysctl` keys for the declared links: systemd-sysctl at boot, udev when a link appears; NetworkManager does not touch them. | `built` (`boot.kernel.sysctl` per declared link); packet proof in the probe only (`2026-11-30/run-y.md`) | nix-unit `test_networkManagerLinkPolicy`. No suite boots it yet. |
| DP-N8 | The DHCP lease path works on the service alone. | netif | The dhcpcd hook installs the table default. | `proven` | `netif-transaction` (`NETIF_TRANSACTION_BOOT_OK`): a DHCP link with its own table, no fixture route; the hook's default is in the table and the guard judges the lease path. |
| DP-N9 | One network manager per boot. A switch between managers needs a reboot. | modes | The pre-switch check compares managers, not mode names. | `built` (the pre-switch check compares the manager too) | nix-unit `test_networkManagerLinkPolicy` (the manager file and check); `netif-modes` proves the name half. |
| DP-N10 | The deploy link cannot be exempt from the guard, and no link can be trusted by the firewall. | netif | Guard roles replace `required`. `firewall.trust` is deleted. | `proven` for the firewall (nix-unit `test_noLinkIsTrusted`, `netif-hostile` scan). Guard roles `built`: the deploy link cannot be exempt (eval error), nix-unit `test_guardRoles` | nix-unit; `netif-hostile` (`NETIF_HOSTILE_OK`). |

## 9. Hosts that forward, and the builder

| Id | Promise | Owner | Mechanism | Today | Proof |
| --- | --- | --- | --- | --- | --- |
| DP-H1 | A machine that forwards does so only between declared link pairs. Default deny, both families. | shared library | One forward table from declared link groups and pairs, on every kube node, entry and router. | `built` on kube nodes and routers (`specs/guards.md` §3); the mechanism is `proven` alone (`guards` G01 to G04). History: `fix-held` on a kube spine and a router (`2026-11-30/run-c.md`) | `guards` G01 to G04; each area's hostile suite. |
| DP-H2 | Relayed and forwarded traffic is counted where it is dropped. Every drop rule has a counter and an attack that moves it. | all | Counters with stable comments. | `built` (eight gateway counters have no attack) | The hostile suites. |
| DP-H3 | A machine whose guard is gone closes within seconds and recovers by itself. A guard table emptied or changed in place is a guard that is gone. Never by stopping sshd. "Closes" means what passes netfilter: the host's sockets and host-routed traffic (L12). | shared library | A verifier loop: when a guard table is missing, or its content differs from the digest the last load of nftables.service recorded (chains, rules, static sets; handles, counters and dynamic set elements left out; compared every tenth round, 3 s), or the source filter is missing and cannot be attached, it loads a lockdown table (loopback, sshd's own ports, ICMPv6 pass; the ports are no option) and restores the guard. The lockdown stays while any cause stays. No unit is bound to `nftables.service`; it only records the digests after each load. An `apply` of the filter runs in the background, so the tables are checked meanwhile (R18). | `built` for every service with a guard table; the mechanism is `proven` alone (`guards` G20 to G24: a stop, a flush and a deleted table close within a second, SSH answers, sshd is never restarted); the filter cause (G17) is `proven` (the full VM runs of PRs #66, #67 and #69); a table changed in place (G25, G27) is `built`. History: `fix-held` on k3s and rke2 (`2026-11-30/run-j.md`) | `guards` G20 to G24; G25 (`nft flush table` of the forward table: locked down, refilled, lifted; control: a table left alone is not reloaded in 12 s); G27 (a rule added in place opens the closed port for under five seconds, then goes; control: it opened). No kube phase stops or flushes a guard yet. |
| DP-H4 | Host tuning cannot change what the Cilium datapath or a guard relies on. It sets no qdisc and no UDP GRO forwarding on a Cilium device, no qdisc on a link another owner shapes, and no forwarding, reverse-path, redirect or ARP sysctl; the data plane's promises hold with it on. | host-tuning | Evaluation errors against the kube service's qdisc claim (its `devices`) and every other owner's claim; a shaped link is claimed itself, so an IfState reapply keeps its CAKE (`specs/host-tuning.md` §3). | `proven`: the refusals by nix-unit; the reapply keeps the claimed CAKE and clears an unclaimed one (control). The kube suites do not run with tuning on since D300 | nix-unit `test_refusedOnCiliumDevice`, `test_refusedOnOwnedQdisc`; `host-tuning` HT20. |
| DP-B1 | A builder client cannot change what another client receives. | remote-builder | Trust domains are separate machines or separate stores. Inside a domain the mode is named: `trusted` or `untrusted` (ssh-ng only). The service admits the instance users to the daemon (`allowed-users`; a server must set its own list). The machine may not trust an untrusted instance's user another way (`trusted-users` with `*`, the user or its group) or relax the sandbox (eval assertions). The CI key is off by default; when on, it is one more key of the instance, with its trust. | `proven`: on an untrusted instance (the default) a forged output path is refused and the other client receives the honest build; a trusted instance takes it (control); the server signs what it builds. A trusted instance shares its server with no other; an untrusted one is trusted by no other setting and builds in the sandbox (eval assertions) | `remote-builder` B10, B11; nix-unit `test_trust`, `test_trustLeaks`, `test_allowedUsers`. |
| DP-B2 | The builder service does not touch the machine's own sshd or host keys. Two instances work side by side. | remote-builder | An own sshd per instance: own port, own key, `HostKeyAlias`. | `proven`: two instances and the machine sshd run side by side with three host keys; an instance key opens nothing on the machine sshd or on another instance; no command, no forwarding | `remote-builder` B01 to B06; nix-unit `test_ownSshdPerInstance`, `test_sshAlias`. |
| DP-B3 | A client build cannot starve the builder machine. | remote-builder | A slice with CPU weight and a memory limit. Emulated systems are not advertised with `kvm`. | `proven` for the memory limit: a build that eats memory is killed alone, the daemon and every sshd stay up, the next build works; an emulated system is offered without `kvm`. The CPU weight is `built` (a setting; measured on the prototype, `2026-11-29/probe2-builder-tooling.md` RB-4) | `remote-builder` B20 to B22; nix-unit `test_slice`, `test_sliceAcrossInstances`, `test_buildMachines`. |
| DP-B4 | An instance key speaks the Nix store protocol and nothing else: no password or keyboard login, no shell, no forwarding, no legacy algorithm. A compromise of the instance sshd stays inside its sandbox. | remote-builder | Every key line is `restrict,command="nix-daemon --stdio"` beside `ForceCommand`; extra keys are ed25519 without options (type check); post-quantum or x25519 key exchange, AEAD ciphers, ed25519 host and user keys; `LoginGraceTime 20`, `MaxAuthTries 3`, client-alive cut-off; a systemd sandbox (`ProtectSystem=strict`, `NoNewPrivileges`, a ten-capability bounding set, `@system-service` syscalls). Clients pin the host key with `StrictHostKeyChecking yes`. | `proven`: the instance sshd offers publickey only; a legacy key exchange, a non-AEAD cipher and a non-ed25519 host key are refused, the same client with modern algorithms gets through (controls); every key line is restricted and the unit runs sandboxed | `remote-builder` B07 to B09; nix-unit `test_sshdHardening`, `test_authorizedKeysRestricted`, `test_authorizedKeysChecked`, `test_sshdSandbox`. |

## 10. Mistakes caught at evaluation

| Id | Promise | Owner | Today | Proof |
| --- | --- | --- | --- | --- |
| DP-E1 | A fleet whose machines disagree (names, ids, CIDRs, schema versions, mesh groups) does not evaluate. For every consumer, not only this repo's test clan. | kube, all exporters | `built`: `lib.fleetChecksModule` is a flake output a fleet imports into its clan. It refuses duplicate cluster names and ids, overlapping CIDRs on one fabric (the mesh group, D84), duplicate Cilium ASNs, a node in two clusters, mixed schema versions, an entry address with two owners | nix-unit `test_fleetCheck*`. |
| DP-E2 | Every export and fact has one schema version, and every reader checks it. | all | `built`: version 1 everywhere. The fleet check `fleet-schema-versions` reads every export kind of this flake. No other reader checks on its own | nix-unit `test_fleetCheckSchemaAndEntries`. |
| DP-E3 | The deploy target is an underlay address that no VIP or zone change can capture. | netif, router | `built` in part (DP-G7) | nix-unit. |

## 11. Stated limits

A limit is a promise we do NOT make. Each is deliberate.

| Id | Limit | Why |
| --- | --- | --- |
| L1 | Withdrawn (D300): a spine could forge a member source. No machine relays in the tailnet; a relay (DERP) sees encrypted packets only. | |
| L2 | Whoever holds a cluster-admin kubeconfig can remove or edit the API-side guards and Cilium's objects until the next keeper run or writer repair (5 minutes). The node-side guards (DP-K10 file, DP-S1, DP-K5) stay. Deleting `kube-system/clan-guards` stops the restore and the drift report until the writer's next apply; every server's guards unit then fails loudly (`GUARD COPY MISSING`). | An admission policy cannot protect itself. |
| L3 | With `externalTrafficPolicy: Local`, a node without a backend has no front of its own. An entry (edge ECMP) reaches only nodes with a ready backend. | Owner decision: the sender is never hidden (DP-K2). Ingress controllers run on every node that should answer. |
| L4 | One IPv4 "fragmentation needed" that quotes no flow reaches a closed pod. | One sample in the probe; harmless; to be re-measured. |
| L5 | In untrusted builder mode a client cannot offload a build that needs something it built itself. | Signing by the client is trust (probe). |
| L6 | Instances of `remote-builder` on one machine share one store: the trust domain is the machine. | A store per instance was not probed. |
| L7 | Layer-2 attacks between hosts of one zone (rogue RA to a neighbour) are not stopped by the router. | A switch feature, not a router feature. |
| L8 | Member-facing cluster DNS, ingress, certificates and every other in-cluster product are day-2. | D39 to D45. |
| L9 | A change in an entry's backend set cuts some flows on backends that did not change. | FRR 10.7 has no resilient next-hop groups for BGP, and zebra reverts a helper's changes (`2026-12-01/run-h.md` H8). |
| L10 | A UDP answer larger than the smallest hop to its client is lost for an IPv4 pod behind an entry. | Cilium does not hand an ICMP error for a LoadBalancer address to the backend (issue 34380); no clamp exists for UDP. |
| L11 | A Hetzner Robot failover entry is down for about two minutes when its border dies. | The provider's switch takes 90 to 110 s. Whether `POST /failover` returns at once or after the switch is a field check: the new holder stages its anchor until `move` returns, and treats "returned" as "done" (DP-F24). |
| L12 | On a Cilium node the lockdown (DP-H3) closes host sockets and host-routed traffic only. While the source filter cannot be attached (DP-S5) the node is locked down, yet its pods, NodePorts and LoadBalancer addresses are open to forged inside sources. | Cilium serves them in eBPF at tcx before netfilter (`upstream-facts.md`; D69): there the source filter itself is the guard. Owner's choice (2026-12-05): a stated limit, no link-down fallback. The verifier journal says `guard missing (source filter)`. |
| L13 | Planned with elastic leaves (D110, D111; nothing is built): the cluster's agent token is the trust anchor of an elastic node. Whoever holds it and sits on the site's private network can join as a leaf, with a leaf's rights and no more (a member's "own addresses only", §2). | An elastic node has no clan vars, so the token in the provider's user data is all it can show. The provider's source check vouches for its private address; the link contract bounds what it may send. Pods are kept off the metadata service (DP-K17). |
| L14 | Withdrawn (D300) with the fabric's links. The tailnet's MTU is one setting of the instance (D267). | |
| L15 | Cilium's agent account may update every CiliumNode, not only its own node's. A node with root can try to change what the cluster believes about another node. | Upstream's ClusterRole names no resource (`specs/evidence/2026-12-15/run-a.md` P4x: the update was accepted and reverted within 20 s; one attempt, not a proof either way). The tailnet does not read CiliumNode: the source filter (DP-S1) and the node's guard judge packets. |

## 12. Test honesty

The contract is only as good as its proofs.

| Id | Promise | Owner | Today | Proof |
| --- | --- | --- | --- | --- |
| DP-T1 | `checks.contract` fails when a clause has no proof and no limit, when a suite verdict names no clause, when a hostile verdict group has no control, when a proof cell cites a verdict id that is not mapped to that clause, or when a `proven` clause has no mapped verdict and names no check. | this repo | `proven`: the check reads 227 verdict ids of 15 suite files against `tests/contract.nix`; 14 controls are still owed (listed there) | `checks.contract`; its self-test fails eleven wrong trees. |
| DP-T2 | One implementation of verdicts and controls. A suite that ran zero verdicts, or a control that failed or never ran, fails. | `tests/suite-lib.nix` | `proven`: one kernel in `tests/suite-lib.nix` at the top of every suite; the seven private copies are gone | `suite-kernel` (`SUITE_KERNEL_OK`). |
| DP-T3 | A partial run is recorded as partial, never as a pass. | this repo, pkgs runner | `proven`: the runner records `PARTIAL` (org-pkgs); the phase filter skips a body with a `try:` or a `finally:` | org-pkgs `checks.vm-test-runner`; `suite-kernel` under `VM_PHASES` (`SUITE_KERNEL_OK`; a partial run forgives only what a skipped phase holds). |
| DP-T4 | A service without tests, or with a mistyped test name, fails coverage. | this repo | `proven`: the test leaves are counted; a mistyped leaf is named | `checks.coverage`; nix-unit `coverage` (`test_problems`). |
| DP-T5 | Every suite evaluates before a change merges, and one minimal config per service is built by `checks`. | this repo, pkgs CI | `built`: one whole configuration per service evaluates clean inside `checks.nix-unit-<suite>` (`test_configClean`); suite evaluation is a local gate (owner, P5) | nix-unit `test_configClean` per service; `vm-test --check` on every suite, stated in the PR. |
| DP-T6 | Versions written in the upstream-facts page equal the pins. | this repo | `proven`: the versions table of the facts page equals the pins | `checks.version-gate`. |
| DP-T7 | A suite fails when a daemon aborted during its run (FRR, the Cilium agent, the distro). | `tests/suite-lib.nix` | `proven`: the suite end of every suite reads the journal and the Cilium container logs | `suite-kernel`: a unit killed with SIGABRT, an FRR assertion line, an FRR daemon's `Received signal` line, an `Unknown flag` line, a Go panic of the distro, a Cilium panic line with the container log prefix, Cilium's own `level=fatal` line and an FRR daemon's core dump (`systemd-coredump`) each fail the suite end, also when read on a machine right before it was stopped (`scan_before_stop`); `SUITE_KERNEL_OK`. |

## 13. Open decisions

Decided by the owner (2026-11-29):

| Topic | Decision |
| --- | --- |
| Scope of part 2 | Everything, in one PR, with as few full VM runs as possible. |
| Outside-facing Services | `externalTrafficPolicy: Local` (DP-K2, L3). |
| Sender truth | Probe all three options. Result: none of the three is the best; the own tcx filter is (DP-S1). |
| remote-builder | In scope. `home` gets its own PR afterwards. |
| Specs | Living. Restructured now (this branch). |
| Cloud controller (2026-11-30) | None. No `cloudController` option. Cilium owns routes and LoadBalancer Services always. Cloud CSI drivers are day-2 and run without a CCM. Mixed clusters are required (§6.1, U19, U20). |
| Use cases (2026-11-30) | Six, in `specs/use-cases.md`. A clause serves one of them or goes. |
| "Performant" | Means efficient: shortest path, no loops, no double work (§4.1). |
| Public ingress | Edge ECMP (T25; today the `entry`, `specs/tailnet-services.md` §6): an entry address spreads over every node with a ready backend, client address kept; `externalTrafficPolicy: Local`. Its own `edge` service (P1). Floating addresses are moved by `floating-ip`. |
| Fabric | One per clan. `client` and `admin` access both stay. |
| Modes | Reboot only. |
| Deleted | The fabric border's upstream BGP peers and owned prefixes (DP-F6 to DP-F8 and DP-S3 are `withdrawn`; its tunnel stays as the edge tunnel), the owned address block, `external-class`, ClusterMesh through a cloud load balancer, the history folder. Dual WAN is later, not deleted. |

Decided after round 5 (owner, 2026-12-02 and 2026-12-03). The questions
were O1 to O5 of the review of 2026-12-01 and P1 to P10 of the part 2
plan (both removed, D161; git keeps them). No row of this file waits for a decision.

| Topic | Decision |
| --- | --- |
| The MSS clamp (O1) | At the entry, sized from the tunnel's MTU. |
| Host and container backends (O2) | Wanted, in their own round after part 2 (DP-F30). |
| The bgpd abort (O3) | No `timers delayopen` (DP-F31). The upstream report is the owner's. |
| Build order (O4, P2) | One PR; slices are commits with static gates; one full VM run at the end. |
| Host services (O5) | Pods reach exported host services; hosts scrape node ports, never pods (DP-K20, DP-K24, DP-K25). |
| Edge ECMP (P1) | Its own `edge` service, role `entry` (D274). Kube nodes are the backends. |
| `floating-ip` (P4) | Needs a cluster: the lock is a Kubernetes Lease (DP-K22). |
| remote-builder (P6) | Untrusted by default, the CI key off, an own sshd. No old behaviour is kept. |
| The helm controller (P7) | Used in no cluster (DP-K15). |

Direction of 2026-12-15 (owner; `specs/decisions.md` D105 to D117;
the elastic leaves proposal is removed, D161). Every promise above stays; mechanisms change
for elastic leaves; no clause changes until a VM proves the proposal.

| Topic | Decision |
| --- | --- |
| Transport | The clan's tailnet only (D264, D300). Cilium encryption off, XDP off. |
| Clusters | One per site, joined by the ClusterMesh; Services local by default (D106). |
| Underlays | Whatever each machine has; the tailnet finds the path (D264). |
| Autoscaled nodes | Elastic leaves that join with the agent token; Karpenter is the target (D109 to D112). New stated limits: L13 to L15. |
| Cloud controller | Decided 2026-12-16 (D115): a cluster may run its provider's cloud controller with only the node lifecycle controller on. DP-K16's clause stays; §6.1 changes when a cluster proves it (phase 3). |
| Where cloud parts come from | The cloud controller is a pinned pkgs artifact that the kube services render, with fixed flags. Karpenter is day-2 GitOps; the user data of an elastic node is rendered by the service (D118). |
| Cloud is additive | Off unless a cluster names its provider. On-prem k3s and RKE2 are the baseline and the default test matrix (D119, DP-K30). |
| Proof of cloud promises | A CI check, VM tests with a fake provider, scripted field checks on the terranix test stacks; the status `field-proven` (D120). |
| Elastic addresses | Derived at run time from the provider's private address, under a prefix per elastic node group that clan vars never allocate from (D116). |
| API front health check | Anonymous `/readyz`, `/livez` and `/healthz` on the API server; no client certificate on any node (D117). |

Accepted by the owner on 2026-11-30 (as are T1 to T13, `specs/use-cases.md` §5):

| # | Question | Decision |
| --- | --- | --- |
| Q1 | netif guard rule | Hybrid: deploy and required links proven alone; other paths before and after; an unchanged bundle always passes (DP-N1 to DP-N3). Price: a real change during a deploy-side outage is refused. |
| Q2 | `configOverrides`, `firewall.trust` | Delete both. Typed options. No hatch. |
| Q3 | Builder trust per client class | `untrusted` for CI and for machines that do not build inputs themselves; `trusted` only inside one trust domain, named in the inventory. |
| Q4 | k3s Traefik under `distroDefaults.enable = true` | Drop `distroDefaults`. The stock Service breaks DP-K2 and DP-K3, and no suite proves the option. |
| Q5 | A deploy address the eval cannot map to a router link (DHCP address, DNS name) | Require a declared `deployZone`. |
| Q6 | Control domain (D30, D38, D43) | Written as built in the old spec; no code exists. Mark `planned`, out of part 2. (`cloudController` is dropped: §6.1.) |
| Q7 | rke2 `-decider` | Run it in part 2; it is `built` only. |
