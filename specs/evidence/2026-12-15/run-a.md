# Run A (2026-12-15): Cilium's own WireGuard on a source-checked IPv4 private network

Facts only. No clause, decision or service changed. The question (owner):
inside one cloud provider, can the nodes sit on the provider's private
network, let Cilium encrypt (`encryption.type=wireguard`) and take new
nodes at run time with a join token only? What is on the wire?

- Throwaway suites `probe-cilium-wg` (P1 to P4), `probe-cilium-wg-lb`
  (P5, P6) and `probe-cilium-wg-v4nodes` (P1 on nodes that are IPv4-only
  for k3s too). Never merged: the suite is `run-a.patch` (applies to main
  at `35e7198`; five files, the state of run 4).
- **A plain NixOS test, not the clan kube service.** The kube services
  assert a fabric (`lib/kube-cluster/assertions.nix`: every member needs
  a `node_transport` export), so the probe runs k3s directly with the
  org's pinned Cilium chart and images. The chart is rendered at build
  time with the org profile (`org-pkgs pkgs/cilium/values.nix`) plus the
  overrides below; no clan vars, no FRR on the nodes, no guards, node
  firewall off (the gateway is the judge).
- Versions: Cilium 1.20.5 (chart and images of the org pin), k3s
  v1.36.7+k3s1, Linux 6.18.66, wireguard-tools v1.0.20260223, FRR on the
  gateway only (P6). Ran on euc-hel-0 (`vm-test <suite> --remote`).
- Raw lines: `run-a-<run>-<suite>.txt` (`FINDING` blocks with the
  command and its output). `FINDING <phase> on the wire` is the gateway's
  capture: every packet it received, by link, sender, receiver and kind.

## Topology

| VM | Underlay | Role |
| --- | --- | --- |
| `gw` | `10.0.0.1/32` on four point-to-point links (one per node), `198.51.100.1/24` to `outside` | The provider network: forwards IPv4 only; the judge |
| `n1` | `10.0.0.2/32` on `eth1`, default route through `10.0.0.1` | k3s server |
| `n2`, `n3` | `10.0.0.3/32`, `10.0.0.4/32` | k3s agents |
| `n4` | `10.0.0.5/32` | k3s agent, stopped until P3 |
| `outside` | `198.51.100.10/24` | A client behind the gateway |

- A node reaches every other node only through `gw`. Underlay MTU 1450.
- `gw` drops and counts in nftables (prerouting, before routing):
  - `spoof_<node>`: a packet from a node's link whose source is not that
    node's own address;
  - `unknown_dst`: an IPv4 packet to an address the network has no node
    for (a pod address);
  - `v6_routed`: an IPv6 packet that is not link-local.
- `tcpdump -ni any` on `gw` records every packet, also the dropped ones.
- Pods `10.41.0.0/16` and `fd10:41::/56`, Services `10.42.0.0/16` and
  `fd10:42::/112`. Multi-pool IPAM was feasible: one `default` pool, a
  `/24` and a `/64` per node.
- Workloads: go-httpbin (`web`) and a shell pod (`sh`) on every node, a
  hostNetwork shell pod, one backend `only3` on n3 behind NodePort 30080
  (`externalTrafficPolicy: Cluster`) and 30081 (`Local`).

## Cilium values

The org profile unchanged (kube-proxy replacement, `routingMode=native`,
`autoDirectNodeRoutes=false`, `ipam.mode=multi-pool`, dual-stack, BPF
masquerade with the ip-masq-agent, BPF host routing
(`bpf.hostLegacyRouting=false`), netkit, Maglev, BGP control plane on)
plus:

```nix
{
  cluster = { name = "probe"; id = 21; };
  k8sServiceHost = "10.0.0.2"; k8sServicePort = 6443;
  devices = "eth1"; nodePort.directRoutingDevice = "eth1";
  encryption = { enabled = true; type = "wireguard"; nodeEncryption = false; };
  ipam.operator.autoCreateCiliumPodIPPools.default = {
    ipv4 = { cidrs = [ "10.41.0.0/16" ]; maskSize = 24; };
    ipv6 = { cidrs = [ "fd10:41::/56" ]; maskSize = 64; };
  };
  operator.replicas = 1;
  extraConfig.install-iptables-rules = "true"; # the profile's boolean, as a string
  hubble.enabled = false; clustermesh.useAPIServer = false; # no certificates in the probe
  envoy.enabled = false; l7Proxy = false;                   # not part of the question
}
```

Variants on top (a full render each, then every agent restarted):

| Name | Values |
| --- | --- |
| `nodeenc` | `encryption.nodeEncryption=true` |
| `nodeenc-all` | `nodeenc` and `extraConfig.node-encryption-opt-out-labels="probe.invalid/no-node-encryption=true"` (a selector that matches no node) |
| `xdp-native-snat` | `loadBalancer.acceleration=native` |
| `dsr` | `loadBalancer.mode=dsr`, `loadBalancer.dsrDispatch=opt` |
| `xdp-native-dsr` | both |

The ip-masq-agent ConfigMap: A `nonMasqueradeCIDRs = 10.0.0.0/8, fd10::/16`
(the repo's shape: the nodes are inside), B `10.41.0.0/16, fd10:41::/56`
(pods only).

## Runs

| Run | Suites | State | Result |
| --- | --- | --- | --- |
| 1 | wire, lb | IPv4 node-ip, dual-stack cluster CIDRs | No cluster: k3s is fatal (`run-a-1.txt`, S1) |
| 2 | all three | Nodes get a ULA and a dual-stack node-ip | No cluster: `kubectl apply` refuses the manifest (S2). Log not kept |
| 3 | all three | Fixed. `nodeEncryption` off as the base. No IPv6 route on the nodes | Complete. `run-a-3-*.txt` |
| 4 | all three | The patch: an IPv6 default route on the nodes; round E (`nodeenc-all`) and P3, P4 in that state; the lb suite starts and stays in `nodeenc-all` | Complete. `run-a-4-*.txt` |

Every run 3 and run 4 build ended with exit 0, which means only that
the script reached its end: the script records, it does not assert.

## Setup findings (before any verdict)

- **S1. k3s refuses dual-stack cluster CIDRs on an IPv4-only node.**
  `level=fatal msg="Error: cluster-cidr: [10.41.0.0/16 fd10:41::/56] and
  node-ip: [10.0.0.2], must share the same IP version (IPv4, IPv6 or
  dual-stack)"`. Two ways out, both run:
  - a ULA `/128` per node on `eth1` (`fd00:10::N`) and
    `--node-ip=<v4>,<v6>` (suites wire and lb). The address never works
    across the IPv4-only network;
  - IPv4-only CIDRs in k3s; Cilium alone gives the pods IPv6
    (`probe-cilium-wg-v4nodes`). The agents start (ready after 42 s),
    the pods get both addresses and the API lists both. Cilium then
    writes the same IPv6 `InternalIP` `fc00::10ca:1` into every
    CiliumNode. Services are IPv4-only there (not tested further).
- **S2. The chart writes `extraConfig` as it is.** The profile's
  `install-iptables-rules = true` renders a boolean and `kubectl apply`
  answers `ConfigMap in version "v1" cannot be handled as a ConfigMap:
  json: cannot unmarshal bool into Go struct field ConfigMap.data of type
  string`. The repo's bundle renderer hides this; a plain
  `helm template | kubectl apply` of the profile does not work.
- **S3. Pod IPv6 across nodes needs an IPv6 route on the node.** See P1.

## P1. Pod to pod across nodes, both families: PASS, with one condition

Condition: the node has an IPv6 route that covers the other nodes' pod
blocks (S3). No pod route exists on the underlay in any run (`gw`:
`ip route` lists the four node addresses and the outside network only).

Run 4, wire (`nodeEncryption` off; 3 pairs, 2 families, ping `-s 1000`
and HTTP):

```
FINDING P1: every test worked: True (12/12) ...
FINDING P1: pod to pod v4: echo size 1000: clear ICMP packets on the wire {};
  WireGuard packets of length 1072 {n2>n3: 3, n3>n2: 3, n3>n1: 3, n1>n3: 3, n1>n2: 3, n2>n1: 3}
FINDING P1: pod to pod v6: echo size 1000: clear ICMP packets on the wire {};
  WireGuard packets of length 1088 {same six pairs: 3 each}
FINDING P1: gw drop counters (delta): {'spoof_n1': 0, 'spoof_n2': 0, 'spoof_n3': 0, ..., 'v6_routed': 22, 'unknown_dst': 1}
```

- Every pod packet on `gw` is UDP/51871 between two node addresses, IPv4
  outside, both families inside. No pod address on the wire as a source:
  the spoof counters stay 0.
- **Not every packet on the wire is WireGuard in this state.** Also
  there, in clear: node to node traffic (API tcp/6443, cilium-health
  tcp/4240 and ICMP), and Cilium's own health probes from a node to
  another node's health endpoint (a pod address as destination: 1
  `unknown_dst` here, 22 in run 3) and, with ULA node addresses, IPv6
  health probes (`v6_routed` 22). The gateway drops those. With
  `nodeenc-all` from the start (run 4, lb, P1) the capture holds
  WireGuard and link-local neighbour discovery only: `WireGuard 101 ...
  with an unknown or IPv6 address 0`, every drop counter 0.
- Without an IPv6 route (run 3, both node shapes): IPv4 6 of 6, IPv6 0
  of 6. Nothing IPv6 reached `gw`, as WireGuard or clear. On the node:
  `ip route get <pod of n3>` → `RTNETLINK answers: Network is
  unreachable`. `cilium-dbg monitor --type drop` showed no drop for it
  (`run-a-4-v4nodes.txt`, P1).
- The control (`run-a-4-v4nodes.txt`, P1 then P1b): on the same cluster,
  after `ip -6 neigh replace fe80::1 lladdr <gw MAC> dev eth1 nud
  permanent; ip -6 route replace default via fe80::1 dev eth1` on every
  node, IPv6 is 6 of 6 and the WireGuard packets of length 1088 appear.
  `gw` has no such address there and forwards no IPv6. In the wire and
  lb suites `gw` owns `fe80::1` and the route is static.

`cilium-dbg encrypt status` and `wg show cilium_wg0` (n1, run 4):

```
Encryption: Wireguard
Interface: cilium_wg0
     Public key: ...
     Number of peers: 2
interface: cilium_wg0
  listening port: 51871
  fwmark: 0xe00
peer: ...
  endpoint: 10.0.0.3:51871
  allowed ips: 10.0.0.3/32, fd00:10::3/128, 10.41.2.0/24, fd10:41:0:2::/64, <every pod address of n2 as /32 and /128>
peer: ...
  endpoint: 10.0.0.4:51871
  allowed ips: 10.0.0.4/32, fd00:10::4/128, 10.41.1.0/24, fd10:41:0:1::/64, <...>
```

- Peers: one per other node, endpoint the node's IPv4 address. Allowed
  IPs: the node's addresses, its multi-pool blocks (both families) and
  each pod address. The public key is the annotation
  `network.cilium.io/wg-pub-key` of the CiliumNode.
- MTU: the pod link has 1450 (the underlay's), the pod's default routes
  carry `mtu 1355`, `cilium_wg0` has 1355. Largest do-not-fragment
  packet pod to pod: **1355 bytes in both families** (`-s 1327` IPv4,
  `-s 1307` IPv6); one byte more: `ping: sendmsg: Message too long`.

What this means: Cilium's WireGuard carried dual-stack pods over an
IPv4-only network that checks sources, with no pod route on that
network. Two things had to be added by hand: an IPv6 node address for
k3s (or IPv4-only CIDRs in k3s), and an IPv6 route on the node that
points at the Cilium device. With `nodeEncryption` off the nodes still
send clear traffic to pod addresses (health probes) that such a network
drops.

## P2. Paths that involve a node

Four rounds on one cluster (run 4, wire; rounds A to C gave the same
results in run 3). "clear, dropped" names the counter that took it.

| Path (from n2 unless said) | A: off, masq A | B: off, masq B | C: `nodeenc` | E: `nodeenc-all` |
| --- | --- | --- | --- | --- |
| pod → pod of n3 (P1) | WireGuard, works | same | same | same |
| pod → node n3 (ICMP, kubelet 10250) | **FAIL**: clear, pod source, `spoof_n2` | **FAIL**, same | WireGuard, works | WireGuard, works |
| pod → node n1 (ICMP) | **FAIL**, `spoof_n2` | **FAIL** | **FAIL**: clear, pod source, `spoof_n2` | WireGuard, works |
| pod → API (`10.0.0.2:6443` and ClusterIP `10.42.0.1:443`) | **FAIL**, `spoof_n2` | **FAIL** | **FAIL**, `spoof_n2` | works (HTTP 401) |
| node → pod of n3 (ICMP, HTTP) | **FAIL**: clear to the pod address, `unknown_dst` | **FAIL** | WireGuard, works; the pod sees `10.0.0.3` | same |
| node → pod of n1 | **FAIL**, `unknown_dst` | **FAIL** | **FAIL**: request in WireGuard, the reply clear with the pod source, `spoof_n1` | WireGuard, works |
| node n1 → pod of n3 | **FAIL**, `unknown_dst` | **FAIL** | **FAIL**: request in WireGuard, reply clear, `spoof_n3` | HTTP works; the ICMP round lost its 3 replies (below) |
| hostNetwork pod → pod of n3 | **FAIL** | **FAIL** | works, the pod sees `10.0.0.3` | works |
| node → node n3, node → node n1 | clear, works | clear, works | n3: WireGuard; n1: clear; both work | WireGuard, works |
| kubelet → API, API → kubelet (`kubectl exec`, `logs`, nodes Ready) | clear tcp/6443, works | same | n1's side clear, works | works; WireGuard (below) |

Judging lines (round A; `?(10.41.2.33)` is the pod on n2):

```
GW-SPOOF in=eth2 ?(10.41.2.33) > n1(10.0.0.2) TCP/6443: 8
GW-SPOOF in=eth2 ?(10.41.2.33) > n3(10.0.0.4) TCP/10250: 4
GW-NODST in=eth2 n2(10.0.0.3) > ?(10.41.1.36) TCP/8080: 8
FINDING P2-A: pod n2 -> node n3: echo size 600: clear ICMP packets on the wire {'?(pod)>n3(10.0.0.4)': 3}; WireGuard packets of length 672 {}
FINDING P2-A: gw drop counters (delta): {'spoof_n2': 18, 'v6_routed': 28, 'unknown_dst': 36, ...}
```

- Round B changes nothing. `cilium-dbg bpf ipmasq list` shows the new
  list (`10.41.0.0/16`, `fd10:41::/56`), and the pod's packet to a node
  still leaves with the pod's address: the masquerade is not applied
  toward a node of the cluster.
- Round C: `encrypt status` on every node, the status line `Encryption:
  Wireguard [NodeEncryption: Enabled, ...]`. Everything between n2 and
  n3 is WireGuard. **n1 is left out**: the others send to n1's node
  address in clear (pod source included, so it is dropped), and a pod of
  n1 answers a node in clear. n1 itself does encrypt toward pods of the
  others (`WireGuard packets of length 752 {'n1>n3': 3}`). n1 carries
  the label `node-role.kubernetes.io/control-plane=true`.
- Round E: 15 of 16 tests work. `gw totals: WireGuard 402, clear between
  known addresses 47, with an unknown or IPv6 address 3`.
  - The one failure: ICMP from n1 to the pod of n3, less than a minute
    after the switch. The requests were WireGuard, the 3 replies left n3 clear
    with the pod's source (`spoof_n3` +3). HTTP on the same path, seconds
    later, worked. Not repeated later in that suite: **open whether it is
    a transient of the switch.**
  - Clear tcp/6443 in that capture: 36 packets (28 from n3, 23 of them
    empty), against about 100 per direction and node before.
  - Where the cluster started in `nodeenc-all` (run 4, lb): no clear
    packet between node addresses in the P1 capture and none between
    nodes in the first P5 round; every drop counter 0 in both.
  - The capture shows 4 non-first IP fragments of UDP between node
    addresses (`ip-proto-17`), one per direction of two pairs. Not
    traced. Node traffic is sized for the 1450 underlay; a WireGuard
    packet around it would exceed 1450.

What this means: with Cilium's defaults for WireGuard (`nodeEncryption`
off) a pod reached no node and no node reached a pod of another node on
this network: the API was unreachable from pods on other nodes
(CoreDNS, operators and any controller would sit behind that; the probe
runs no CoreDNS). `nodeEncryption=true` repaired it between workers
only; the control-plane exception kept every path to and from n1
broken. With the exception removed the cluster worked and the wire was
WireGuard. That setting is not the chart's default and the probe set it
through `extraConfig`.

## P3. A late joiner: PASS

n4 exists in the test and is started after P2 with the same agent
configuration as n2 and n3 (server URL, join token). Nothing on n1 to n3
is touched. Polled every 2 s; times from the VM's start (its shell
answered after 8 to 9 s).

| Milestone | Run 3 (`nodeEncryption` off) | Run 4 (`nodeenc-all`) |
| --- | --- | --- |
| Node n4 Ready | 44 s | 42 s |
| n1, n2, n3 each list n4 as a peer (endpoint `10.0.0.5:51871`) | 44 s | 42 s |
| n4 lists 3 peers | 44 s | 42 s |
| Pods `web` and `sh` run on n4 | 71 s | 71 s |
| pod n4 ↔ pod n2, IPv4 (ping both ways, HTTP) | works | works |
| pod n4 ↔ pod n2, IPv6 | fails (no IPv6 route, S3) | works |

```
FINDING P3: pod n4 <-> pod n2 v4: echo size 1000: clear ICMP packets on the wire {}; WireGuard packets of length 1072 {'n4>n2': 6, 'n2>n4': 6}
FINDING P3: pod n4 <-> pod n2 v6: ... WireGuard packets of length 1088 {'n4>n2': 6, 'n2>n4': 6}
FINDING P3: gw totals: WireGuard 167, clear between known addresses 2, with an unknown or IPv6 address 0
FINDING P3: gw drop counters (delta): all 0
```

- CiliumNode n4 after the join: pool `default` with `10.41.3.0/24` and
  `fd10:41:0:3::/64`.
- The peer appeared on all three older nodes in the same poll as Ready.
- Defect of the probe: the milestone "CiliumNode n4 has pod blocks"
  fired at 8 s on kubectl's not-found text. Ignore that line. The
  "k3s agent active" line (8 s) says only that the unit was started.

What this means: a node joined a running cluster with the token alone,
got its blocks from the operator and was in every other node's peer
list without any change on them, in about 35 s after its boot, also
when every node encrypts node traffic. One join per run, a 4-node
cluster, no load.

## P4. Sender truth: PASS

n2 acts as a compromised node. `forge.py` (in the patch) hands a
finished UDP packet to a link through an `AF_PACKET` socket: no route
lookup, no local source check. The target is a UDP socket inside the
`web` pod on n1 (`sink.py` in the pod's network namespace). 3 packets
per case. Run 4 (state `nodeenc-all`); run 3 gave the same results.

| Case | Link | Source | Received by the pod | n1 `cilium_wg0` rx frame errors | `gw` |
| --- | --- | --- | --- | --- | --- |
| Control | `cilium_wg0` | n2's own pod (IPv4, IPv6) | **3 of 3** each | +0 | nothing |
| Forged | `cilium_wg0` | a pod of n3 (IPv4, IPv6) | **0 of 3** each | +3 each | nothing |
| Forged | `cilium_wg0` | an unused address of n3's block (IPv4, IPv6) | 0 of 3 each | +3 each | nothing |
| Forged | `cilium_wg0` | n3's node address | 0 of 3 | +3 | nothing |
| Control | `cilium_wg0` | n2's node address | 3 of 3 | +0 | nothing |
| Forged | `eth1` | a pod of n3 (IPv4, IPv6) | 0 of 3 each | +3 each | no counter moved |
| Control | `eth1` | n2's own pod | 3 of 3 | +0 | no counter moved |
| Forged | `eth1` | n3's node address, to n1's node address | 0 of 3 | +0 | `spoof_n2` +3 |

- The forged packets through `cilium_wg0` were sent (`sent 3 of 3`),
  encrypted with n2's key and refused on n1 by WireGuard: the source is
  not in n2's allowed IPs.
- A packet with a pod address put on `eth1` did not reach `gw` in clear
  in either case: the counters of `gw` did not move, and n1's frame
  errors rose by 3 for the forged one. Read: Cilium's program on `eth1`
  sent it into WireGuard, where the same check applied. The capture was
  not open during P4, so this is read from the counters.
- P4x (run 4, last phase): the agent's service account may update every
  CiliumNode (`kubectl auth can-i update ciliumnodes/n3
  --as=system:serviceaccount:kube-system:cilium` → `yes`; the ClusterRole
  rule: `ciliumnodes, ciliumnodes/status: get, update`, no resource
  names). As that account, n2's CiliumNode was replaced with a pod
  address of n3 (`/32`) added to its allocated blocks: `replaced`,
  rc 0. For 20 s n1's allowed IPs kept that address under n3's peer;
  the object then showed the original blocks again; the forged packet
  was still refused (frame errors +3) and the real pod on n3 still
  answered. **One attempt on one field: this does not prove that the
  CiliumNode cannot be used to widen a node's allowed IPs.**

What this means: a node with root could not make another node accept a
packet with a source outside its own addresses and blocks, in either
family, through the tunnel or beside it. The check is WireGuard's
allowed-IPs list on the receiver, per node: n2 can still forge any
address of its own block. On the underlay the gateway's source check
took a forged node address.

## P5. North-south and XDP

- **virtio-net in these VMs takes native XDP with WireGuard on.** The
  agents start (ready after 13 s, 0 restarts):
  `level=info msg="Determined final XDP mode" ... accelarationMode=native
  mode=xdpdrv`, `msg="Program attached using bpf_link" ...
  progName=cil_xdp_entry`. `cilium-dbg status --verbose`: `XDP
  Acceleration: Native`. `bpftool net show dev eth1`: `xdp: eth1(3)
  driver id 904`. `best-effort` was NOT RUN (native attached).
- Calls from `outside` (198.51.100.10). "origin" is what the backend saw.

| Call | Mode | Run 3: `nodeEncryption` off | Run 4: `nodeenc-all` |
| --- | --- | --- | --- |
| n2:30080 (Cluster, backend on n3) | no XDP, SNAT | **FAIL**: n2 sends clear to the pod address, `unknown_dst` | **PASS**: the leg n2→n3 is WireGuard; origin `10.0.0.3` (client address lost) |
| same | XDP native, SNAT | FAIL, same | **FAIL**: clear `n2(10.0.0.3) > 10.41.1.65 tcp/8080`, 20 packets, `unknown_dst` |
| same | XDP native, DSR (opt) | FAIL: clear with the client's source, `spoof_n2` 20 | **FAIL**, same |
| same | no XDP, DSR (opt) | FAIL, `spoof_n2` 20 | **FAIL**: clear `outside > 10.41.1.65 tcp/8080` from n2's link, `spoof_n2` 20 |
| n1:30080 | every mode | as n2 | as n2 (PASS only without XDP and with SNAT, origin `10.0.0.2`) |
| n3:30080 (Cluster, backend local) | every mode | PASS, origin `198.51.100.10` | PASS, origin `198.51.100.10` |
| n3:30081 (Local, called on n3) | every mode | PASS, origin `198.51.100.10` | PASS, origin `198.51.100.10` |
| n2:30081 (Local, no backend there) | every mode | refused (curl rc 7) | refused |

The control and the key case (run 4):

```
FINDING P5-noxdp-snat: packets of 1200 bytes or more (the POST bodies):
  {'outside>n2 TCP/30080': 2, 'n2>n3 WireGuard UDP/51871': 2, 'n3>n2 WireGuard UDP/51871': 5, 'n2>outside TCP/30080': 3, ...}
FINDING P5-noxdp-snat: gw drop counters (delta): all 0
FINDING P5-xdp-native-snat gw drop log: GW-NODST in=eth2 n2(10.0.0.3) > ?(10.41.1.65) TCP/8080: 20
```

- With XDP the forwarded leg left n2 untouched by WireGuard, also with
  node encryption on.
- With DSR the forwarded leg kept the client's address as its source and
  was not encrypted, with or without XDP. No DSR reply was ever seen: no
  request reached the backend. Dispatch `opt` only; `geneve` and `ipip`
  NOT RUN.
- LoadBalancer Services: see P6.

What this means: on this network a NodePort was served only by a node
that holds a backend (the client's address kept), or by another node
without XDP, with SNAT and with node encryption on every node (the
client's address replaced by the node's). XDP acceleration and DSR each
put a packet on the wire that the network drops. In the VMs XDP is
testable for behaviour; nothing here measures speed.

## P6. BGP with WireGuard on: PASS for the sessions, FAIL for reaching the address under the strict source check

A minimal FRR on `gw` (AS 64512), one `CiliumBGPClusterConfig` for all
nodes (AS 64513, peer `10.0.0.1`), an LB-IPAM pool `203.0.113.0/28`, two
LoadBalancer Services on `only3`. `gw` was told that the pool exists
(its destination set). Both runs.

```
FINDING P6: gw (FRR, AS 64512): 3 sessions Established after 3 s
 *>  203.0.113.1/32   10.0.0.4      0 64513 i          (lb-local: n3 only)
 *>  203.0.113.2/32   10.0.0.3      0 64513 i          (lb-cluster: all three, ECMP)
 *=                   10.0.0.2
 *=                   10.0.0.4
```

| Round | `gw` accepts from a node | lb-local (`Local`) | lb-cluster (`Cluster`) |
| --- | --- | --- | --- |
| strict | its own address only | **FAIL** (curl rc 28) | **FAIL** |
| routed | also the pool as a source | PASS, origin `198.51.100.10` | PASS; run 4: origin `10.0.0.3`, the leg n2→n3 WireGuard |
| via-n2 (run 4: a static route on `gw` to n2) | as routed | PASS | PASS, origin `10.0.0.3`, leg WireGuard |

- strict: the request arrives, the reply leaves the node with the
  LoadBalancer address as its source and is dropped: `GW-SPOOF in=eth3
  ?(203.0.113.1) > outside(198.51.100.10)`; `spoof_n3` 60 (run 3),
  `spoof_n2` 41 and `spoof_n3` 19 (run 4).
- In run 3 (`nodeEncryption` off) every lb-cluster call of the routed
  round happened to take n3 (the local backend): the forwarded leg was
  not exercised there.
- The BGP sessions run node to gateway in clear (tcp/179), node
  addresses only.

What this means: Cilium's BGP control plane advertised LB-IPAM
addresses to a peer on the underlay while WireGuard encryption was on.
A client reached them only when the network also accepted the
LoadBalancer address as a source from the nodes. Under the rule "only
the node's own address" no LoadBalancer address answers, with or
without BGP. Whether a real provider network accepts a routed range as
a source was not tested (no cloud access in this probe).

## Not run, defects, open points

- `loadBalancer.acceleration=best-effort`; DSR with `geneve` or `ipip`
  dispatch; IPv6 Services and IPv6 north-south; `nodeEncryption=true`
  with masquerade B (run 3 ran it as round D with the results of round
  C; dropped in run 4); the L7 proxy, Hubble and ClusterMesh with
  encryption (all off here); rke2; more than one server; a rolling
  change from the fabric shape.
- No real provider: the gateway models the two rules the owner stated
  (reach others through a gateway, drop foreign sources). Anything else
  a provider network does is not in this probe.
- The repo's guards (source filter, kube guard, node firewall) are not
  in the probe. Nothing here says how they behave with Cilium's
  WireGuard.
- Open: the three clear ICMP replies of round E (transient or not); the
  UDP fragments under node encryption; why `cilium_wg0` and the pod
  routes have 1355 (the underlay minus 95); P4x beyond one attempt.
- Timings are VM timings on a shared builder, polled every 2 s.
- Run 2's log was overwritten by run 3; its error line is quoted in S2.
