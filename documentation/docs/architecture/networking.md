# Networking

A clan has one network between its machines: its **tailnet**, run by the
clan's own Headscale. Kubernetes nodes, entries, monitoring and the
admins' laptops are all clients of it.

| Layer | Service | What it does |
| --- | --- | --- |
| Host links | `netif` | Addresses, routes, DNS and Wi-Fi of every machine |
| Between machines | `headscale` | The tailnet: encrypted, one address per machine, one policy |
| Pods and Services | `k3s`, `rke2` | Cilium with native routing over the tailnet |
| Public addresses | `edge`, `floating-ip` | An entry machine spreads a public address over the nodes |
| HTTP on a host | `ingress` | Traefik for the services of machines |

There is no other transport and no option that chooses one. The designs
are `specs/tailnet.md` and `specs/tailnet-services.md`; the services that
did this before are gone (D300) and stay in git history.

## Host links: `netif`

`netif` declares the host network in the inventory: one instance per
segment (a LAN, a public uplink), with defaults and overrides per machine
and link. Links may be physical, VLAN, bond or bridge, with DHCP, router
advertisements or static addresses. IfState renders them and changes them
live, as one transaction: a generation whose gateways do not answer is
rolled back. See [netif](../services/netif.md).

A Kubernetes node names its uplink there. Pods leave the cluster by it,
behind their node's address.

## Between machines: the tailnet

- **One Headscale per clan**, on a machine outside every cluster
  (`headscale`, role `server`). It hands out the addresses and the policy.
- **Traffic goes directly** between two machines, encrypted with
  WireGuard. With no direct path it goes through a relay of the clan
  (role `relay`). Tailscale's public relays are off.
- **No address is written down.** A machine finds its peers by tag when it
  runs (`tailnet-peers`). A new node needs no deploy on the others.
- **The policy is generated.** Each service exports its tags and what they
  may reach; everything else is refused (D266).
- **The MTU** is 1360, one value for the whole tailnet (`mtu` of the role
  `client`, D267). With an entry 1320 is the smallest that works.
- **When Headscale is down**, running machines keep talking, and a
  rebooted one comes back with its cached map when a relay runs on another
  machine (D268). Joining and policy changes wait.

Machines keep their public SSH port. The tailnet is never the only way to
repair a machine.

## The cluster on the tailnet

A cluster names its tailnet in `network.tailnet`. Then:

- a node's address is its tailnet address, IPv4 and IPv6;
- a node announces its own pod blocks as routes of the tailnet; the
  cluster's tags approve them;
- HAProxy on loopback reaches the servers it found by tag;
- two gates stand before a node's Kubernetes ports: the tailnet's policy,
  and a table of the host that knows the nodes by tag;
- etcd stays inside one site: k3s does not support it across sites.

One cluster is one trust zone: a worker that somebody took over can claim
the address of a pod on another node.

## Native-routed Cilium

Cilium is networking, L7 policy and Hubble (D1).

**One profile (D95).** The pkgs profile (`pkgs/cilium/values.nix` in
org-pkgs) holds every static Cilium value. clanServices adds only
per-cluster facts:

- cluster name and id, the API endpoint;
- `devices`, the direct routing device, NodePort addresses, MTU;
- the native-routing CIDRs;
- operator replicas and `clustermesh.maxConnectedClusters`.

`cilium.helmValues` may name only those keys. Any other key is an eval
error. The bundle check (`validateBundle`) reads every promise back
from the rendered `cilium-config`, so a pkgs change that breaks one
fails at eval.

**What the profile runs:**

- kube-proxy replacement with socket LB, `routing-mode: native`;
- BPF host routing (set explicitly; `enable-host-legacy-routing: false`);
- netkit pod devices; BPF TPROXY off (netkit refuses it);
- the bandwidth manager with BBR;
- pod blocks from the Node object (`ipam: kubernetes`), one per family;
  dual-stack; BPF masquerade;
- Maglev and PMTU discovery;
- connection tracking with a jiffies clock and per-CPU table pools, the
  tables sized from 1 % of the node's memory (D100; set at cluster
  creation);
- no XDP acceleration (D99): the tailnet's link takes no driver XDP;
- LB-IPAM only: there is no Node IPAM, every LoadBalancer address comes
  from a pool;
- no VXLAN or Geneve.

**L7 policy, east-west only (D1).** The L7 proxy stays on: HTTP and DNS
policy rules go through Envoy, which runs as its own DaemonSet.

- Envoy rolls one node at a time, drains for 15 s and has a memory
  limit.
- The DNS proxy listens on a fixed port, 10094.
- North-south L7 is never Cilium's: Gateway API, the ingress
  controller, CiliumEnvoyConfig and L7 Service load balancing are off.
  Envoy Gateway does that on day 2.
- With netkit the L7 redirect is netfilter TPROXY. The node firewall
  needs one exemption for it (DP-K27, see Firewall posture).

**Hubble (D96).** Hubble, Relay and UI are always on, mesh-wide.

- TLS from clan vars: one Hubble CA per mesh group
  (`kube-hubble-ca-<group>`). Per cluster a server certificate (SAN
  `*.<cluster>.hubble-grpc.cilium.io`) and Relay's client certificate
  (`kube-hubble-<cluster>`).
- The clusterInit server applies them as Secrets
  `hubble-server-certs` and `hubble-relay-client-certs` before the
  bundle.
- Each cluster's Relay reads every node of its mesh group: every node
  opens TCP 4244 to the pod ranges of the group's clusters.
- The UI has no auth. It stays a ClusterIP Service; expose it on day 2
  through Envoy Gateway with auth.
- Flows drop the URL query, user info, `Authorization` and `Cookie`.
- Metrics on 9965 carry workload labels only, no IP labels.

**Bandwidth limits** are day-2 pod annotations
(`kubernetes.io/egress-bandwidth`, `kubernetes.io/ingress-bandwidth`).
A namespace-wide limit is a MutatingAdmissionPolicy that sets them.
One trap: an ingress L7 rule on a pod removes that pod's egress limit
for the traffic Envoy answers (probe 1206). An egress HTTP or DNS rule
keeps both limits.

Every node runs a datapath check (a timer, every five minutes). It reads
what the Cilium agent runs from its API socket and fails with
`DATAPATH CHECK FAILED` when host routing fell back to legacy, socket LB
is off, or the datapath mode, bandwidth manager or CT clock differ from the
profile. Netkit needs Linux 6.7 or newer (an evaluation error
otherwise); the pinned NixOS kernel is 6.18.

`auto-direct-node-routes` is false: tailscaled installs the routes to the
other nodes' pod blocks.

The native-routing CIDRs (`network.nativeRoutingCIDRv4/v6`, default
`10.0.0.0/8` and `fd10::/16`) cover every pod and Service CIDR of the
clusters that are meshed: an evaluation error otherwise. Change them when
an uplink uses 10/8, and set the pod and Service CIDRs inside. An address
of a `netif` link inside them is an evaluation error, since pods would
reach that network unmasqueraded (R25).

## LoadBalancer arbitration

- **Every LoadBalancer address comes from an LB-IPAM pool.** There is no
  Node IPAM. A Service that names no pool gets no address; it still has a
  NodePort for its source ranges. (Node IPAM let two Services own one
  node address and port, and a Service on a node address took the node's
  own ports past its firewall.)
- **A Service draws from a pool** by the label `clan.lol/pool: <pool name>`
  and the class `io.cilium/bgp-control-plane`. The class requests an
  address, not an announcement: only public pools are announced, to the
  cluster's entries. `io.cilium/lb-ipam` is not a Cilium-handled class.
- **No pool holds a node's own address** (a build error), and a requested
  address must lie in the pool the Service names (admission). Only
  `kube-system/clustermesh-apiserver` may request the internal mesh VIP
  (B8).
- **A pool never gives out a CIDR's first or last address** (R38): no
  network address and no IPv6 subnet-router anycast address.
- **At most 1024 addresses per family** in a cluster's private pools
  together (`<cluster>-fabric` included), and again in its public pools
  together (R1): every address in use is one route. More is an evaluation
  error. The blocks of `<cluster>-fabric` are `172.16.<id>.0/24` and
  `fd11:<id>::/120`.
- **`externalTrafficPolicy` is `Local`** on every LoadBalancer: admission
  sets it. A front never hides the sender.

Public exposure uses **explicit pools** marked `public = true`: only a
Service in such a pool may take a source range outside the cluster's
allowed sources. `edge` brings its addresses in (DP-K29). Nothing is
published by itself. Cilium's LB-IPAM hands out the addresses; servicelb
stays disabled.

## Delivery

One delivery exists, `shared-bgp`: every node with a ready backend
announces the address, and the entries spread the connections over them.
`externalTrafficPolicy: Local` takes a node out when its last backend goes.

A floating address is no delivery mode: the `floating-ip` service moves it
between the entries of the cluster (DP-K22).

Every cluster also has the private pool `<cluster>-fabric`. Its name is
older than the tailnet and stays, because live clusters have it. Host
offset `0x79` in it is the ClusterMesh apiserver's IPv4 address (D60).
The tailnet carries no route to a private pool: an admin reaches such a
Service through the API (`kubectl port-forward`) or on a public address
with source ranges.

## DNS

`cluster.local` is never served outside the cluster. Machines of the
tailnet have names in MagicDNS (`<machine>.<baseDomain>`).

## Firewall posture

The host firewall is **nftables** (D55): kube-proxy is replaced by Cilium
(kube-proxy off). The pkgs profile sets `install-iptables-rules=true`:
kube-proxy replacement, BPF masquerade and the L7 proxy's TPROXY rules
need it. Cilium writes them with `iptables-nft`, so they are native
nftables tables in the kernel. Legacy iptables and kube-proxy rules
remain forbidden.

The L7 proxy needs one exemption in the node firewall (DP-K27). A
redirected connection carries Cilium's proxy mark, routes through table
2004 to `lo`, and enters the input hook with the pod's destination
port. NixOS's rpfilter and the input chain's drop policy would drop it.
So both `nixos-fw` rpfilter and input accept exactly:

```text
meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept
```

- On every link: a remote client's redirect arrives on the tailnet's link.
- A pod cannot forge the mark the host sees: Cilium overwrites it, and
  `NET_ADMIN` needs a `privileged` namespace. The hostile suites prove
  it (K35, K36).

Hubble's peer port 4244 opens to the pod ranges of the mesh group only
(row `hubble`). The metrics ports (9962 to 9965, etcd's 2381) open to
a monitoring server's row only.

Public ports open only where a Service or a host service opens them. BGP
and BFD are open on the tailnet only, between the nodes and the entries of
one cluster. The tailnet is no trust zone: its policy and the table of each
host open ports by tag. The suites assert what works and what stays closed
(`<distro>-tailnet-hostile`, `<distro>-tailnet-entry-node-hostile`).
