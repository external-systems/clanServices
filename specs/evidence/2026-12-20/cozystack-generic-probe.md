# Cozystack v1.8.0 on NixOS: air-gapped install and the full generic variant

Date: 2026-12-20. Tree: `main` at 733c942 plus `cozy-lab.patch` (the
probes; not in the tree). Builder: euc-hel-0. Files beside this one:

- `cozy-airgap-probe.txt`: findings of the hermetic run.
- `cozy-lab-full.txt`, `cozy-lab-full-state.txt`,
  `cozy-lab-full-round3.txt`: findings and state of the lab.
- `cozy-lab.patch`: both probes, the pinned image list
  (`cozy-airgap/images.nix`), the fetcher and the lab suite.
- `lab.sh`: runs a command on a machine of a running lab.

## 1. `isp-hosted-slim`, air-gapped, in a hermetic VM test

Suite `cozy-airgap-probe`, `vm-test --remote`, passed in 815 s. No
internet in the VM (the suite asserts it).

- 22 OCI objects are Nix fixed-output fetches (`skopeo copy --all
  --preserve-digests` into the `dir:` form): 21 images and the
  `cozystack-packages` artifact, each pinned by digest.
- A `docker-registry` on the server, with a test CA, is seeded from them
  at boot. The nodes use it as a mirror of `ghcr.io`, `quay.io` and
  `docker.io` (`registries.yaml`).
- The operator runs with `--platform-source-url=oci://<registry>/…` and
  `--platform-source-cert-secret`. Nothing else changes.
- Result: 22 of 22 HelmReleases ready, tenants through the API, the
  same isolation matrix as with the internet (2026-12-19).
- Memory, two nodes: cozystack's pods use about 650 MiB (Flux 343,
  `cozy-system` 190, cert-manager 74, the rest under 50). The server's
  used memory rose from 1591 MB to 2922 MB.

## 2. `isp-full-generic` on NixOS and k3s (lab, with the internet)

Suite `cozy-lab-full`, run by its driver on the builder's KVM. Two
nodes (16 GB and 12 GB), one router that is no node. k3s 1.36 with no
CNI, no kube-proxy, cluster domain `cozy.local`.

Converged: 98 of 98 HelmReleases, every Package ready, both nodes Ready
about 13 minutes after boot. Kube-OVN 1.17.4 (Geneve), Cilium 1.20.2
chained (`generic-veth`, kube-proxy replacement), Multus, MetalLB with
FRR-K8s, LINSTOR, KubeVirt. The server used 9.1 GB of memory, 19 GB of
disk; 106 distinct images.

What NixOS had to add beside cozystack's documented requirements:

| Need | Why | Found by |
|---|---|---|
| modules `openvswitch`, `geneve`, `vport_geneve`, `br_netfilter` loaded by NixOS | cozystack turns Kube-OVN's module handling off | set up front |
| `/lib/modules` as a link to the system's modules | charts mount it | set up front |
| DRBD 9 from Nix (`kernelPackages.drbd`, 9.3.4), loaded with `usermode_helper=disabled` | LINSTOR's loader cannot build here, and refuses a host-loaded DRBD without the parameter | run 2: satellite in `CrashLoopBackOff` |
| a directory `/usr/src` | the satellite mounts it as an existing directory | run 2: `FailedMount` |
| containerd `device_ownership_from_security_context = true` (a drop-in in k3s' `config-v3.toml.d`) | KubeVirt's importer opens a block device as a non-root user | run 2: `Permission denied` |
| iSCSI, multipath, NFS client, LVM thin, the sysctls of the docs | documented | set up front |
| the test driver's state on real disk (`XDG_RUNTIME_DIR`) | VM disks filled a 13 GB tmpfs | run 1: I/O errors |

The last three NixOS lines were set by hand in the lab, then written
into the suite; the suite was built (lint) but not run again.

Nothing needed a change in cozystack. `/opt/cni/bin` and `/etc/cni/net.d`
are created by the charts; k3s without flannel reads them.

Proven in the lab, through cozystack's API unless stated:

- Tenants `a` and `b`: 12 CiliumNetworkPolicy objects each and two
  clusterwide ones. a to a across nodes: yes. a to b, b to a: no.
- `Postgres` with two replicas on the `replicated` class: running,
  volumes on DRBD, UpToDate on both nodes.
- `VMDisk` from an HTTP image, `VMInstance`: the VM runs (nested KVM),
  answers ping from its tenant, not from another tenant.
- Live migration of that VM from `server` to `agent`: succeeded, same
  address.
- `VirtualPrivateCloud` with one subnet: Kube-OVN made a VPC and a
  subnet; a second VM got an interface in it (172.16.0.2) beside its
  default one.
- MetalLB in BGP mode to the router (FRR, AS 64999): two sessions, each
  LoadBalancer address with two equal-cost paths. TCP and UDP from the
  router reached the backends on both nodes, with
  `externalTrafficPolicy` `Cluster` and `Local`.
- ICMP echo to a LoadBalancer address: no answer.
- The router has no route to a pod address: pods are reached through
  Services only.
- Pod MTU 1400 on a 1500 link.
- FRR-K8s runs `bgpd` and `zebra` in the host network on every node (no
  listener on port 179; vty on 127.0.0.1:2601 and 2605).

Not proven: an air-gapped full variant (the 106 image references are in
`cozy-lab-full-state.txt`), ZFS pools, a managed Kubernetes cluster,
throughput, IPv6, Kube-OVN's VLAN underlay, more than two nodes, a
reboot of a node, upgrades.

## 3. A node as the edge router (lab, second run)

File `cozy-lab-edge.txt`. Same lab; the node `server` also runs a host
FRR (NixOS `services.frr`, AS 65000), the router `mon` is the upstream
(AS 64999), MetalLB speaks as AS 64512.

How cozystack uses FRR: only through MetalLB. Its MetalLB chart turns
FRR-K8s on: a DaemonSet in the host network of every node with its own
`zebra` and `bgpd` (`bgpd -p 0`: it never listens, it only dials out).
MetalLB writes one `FRRConfiguration` object per node from the
`BGPPeer` and `BGPAdvertisement` objects. Cozystack creates no pool, no
peer and no advertisement itself. Cilium's BGP is off; Kube-OVN's BGP
speaker is not installed.

Findings:

- A host FRR and FRR-K8s run side by side on one node. The host `bgpd`
  owns port 179; both write routes into the same kernel table.
- One peer cannot hold two sessions with one node address. While the
  host FRR had a session to the upstream, MetalLB's session from the
  same node to the same upstream stayed `Active`; it came up when the
  host FRR's session was removed.
- Case A, MetalLB on the edge node alone speaks upstream (`BGPPeer` with
  a node selector): TCP and UDP reach pods on both nodes through the
  edge node. A pod on the edge node sees the client's address; a pod on
  another node sees the edge node's address. A Service with
  `externalTrafficPolicy: Local` whose pods are only on other nodes is
  not announced and not reachable.
- Case B, MetalLB on every node peers with the host FRR on the edge
  node, and the host FRR speaks upstream: both sessions come up, also
  the one inside the edge node. The host FRR takes the other node's
  routes (3 prefixes) and none from its own node's MetalLB (0 prefixes:
  the next hop is its own address). All three addresses answer, also
  the `Local` Service on the other node, with the client's address
  kept. On one LAN the upstream gets the other node as next hop and
  sends there directly.
- Case C, a hand-written `FRRConfiguration` with `toReceive`: the
  selected node learned exactly the allowed prefix from the upstream
  into its kernel table, beside MetalLB's own configuration.
- ICMP echo to a LoadBalancer address: no answer, in every case.

Meaning for a design: BGP peering is declarative already. A service
renders `BGPPeer`, `BGPAdvertisement`, `IPAddressPool` and, for routes
a node must learn, `FRRConfiguration`. A node that is border and
Kubernetes node at once needs one rule: per upstream peer, exactly one
of its two BGP daemons speaks. With case B the border's own pods are
reached through the other nodes only.

Not proven: an upstream on another network (next hop rewritten to the
border), two borders with ECMP between them, BFD, IPv6, the WireGuard
fabric beside it.

## 4. Node addresses for Services: Node IPAM, node-subnet pools, NAT64 (lab, runs 3 to 5)

File `cozy-lab-nodeipam-nat64.txt`. `isp-full-generic`, Cilium chained
behind Kube-OVN, tested from the router that is no node.

- The platform renders the `cozystack.networking` Package. A value
  patched into it (`cilium.nodeIPAM.enabled: true`) stayed, and Cilium
  rolled out with it.
- Node IPAM (`loadBalancerClass: io.cilium/node`): with policy
  `Cluster` the Service's status holds every node's address, with
  `Local` only the address of the node with a pod. TCP and UDP answer
  on them.
- A MetalLB pool carved from a subnet that is routed to one node, with
  no advertisement: two Services pinned to that node, one address each,
  both on port 80, both answer; UDP too.
- A Service that asks for IPv6 is refused by the API ("IPv6: not
  configured on this cluster"). Cilium runs with `enable-ipv6=false`.
- Traffic that enters a node from a device Cilium does not list, with a
  source address Cilium does not know, reaches LoadBalancer addresses,
  Node IPAM addresses and pod addresses. It does not reach ClusterIPs
  (`bpf-lb-external-clusterip=false`).
- NAT64 with tayga 0.9.6 on a node: a /96 of a /64 routed to that node,
  Services with addresses from a private pool. From the router over
  IPv6: TCP and UDP to `<the /96>::<Service IPv4>` answer, for a
  `Local` Service on the translating node and for a `Cluster` Service
  with its pod on the other node. The pod on the translating node sees
  an address of tayga's pool (one per client); the pod on the other
  node sees the translating node's address.
- NAT64 with Jool 4.1.15 (kernel module from Nix) in the node's main
  network namespace: nothing answers. The translated packet is routed
  by the node's table (to the default route) and never passes Cilium's
  load balancing.
- Jool in its own network namespace behind a veth pair, a route for the
  /96 into it: TCP and UDP answer, `Local` and `Cluster`. Every client
  appears to the pod as the namespace's one IPv4 address.
- ICMP echo to a Service address is not answered, over IPv4 or
  through the translator.

Not proven: BGP for a /96 that no node owns, a translator on every
node, DNS records for the translated addresses, PROXY protocol in
front, throughput, the home-lab case of a delegated prefix.

## 5. One IPv6 prefix over BGP in front of an IPv4-only cluster (lab, run 6)

File `cozy-lab-floating-v6.txt`. `isp-full-generic`; the router `mon`
plays a provider's edge. A prefix that no node owns, `2001:db8:f00::/56`;
both nodes run Jool in its own namespace for the same /96 of it; one
Service with the private address 10.200.0.17 and a pod on each node.

- An `FRRConfiguration` with `prefixes` and `toAdvertise`, over an IPv6
  session with hold time 9 s: both nodes announce the /56, the router
  holds two equal paths and installs a multipath route.
- 40 of 40 TCP connections answered, UDP too. Both translators carried
  traffic (about half each); both pods served.
- Creating the translator's namespace with `ip netns add` on a running
  node stopped pod creation: Multus and then Kube-OVN's node agent
  failed with `unknown FS magic on /var/run/netns/...`. Restarting both
  DaemonSets' pods cured it. The first `ip netns add` remounts
  `/run/netns`; the namespace must exist before the cluster starts.
- A node off the LAN: its path left the router after the hold time;
  connections then failed only while the Service still listed the pod
  on the lost node.
- A node whose translator is dead but whose BGP is up: the router kept
  both paths and half of the connections were lost. FRR-K8s runs with
  `no bgp network import-check`, so a prefix in an `FRRConfiguration`
  is announced whether a route for it exists or not.
- The host FRR (import check on by default) with `network <the /96>`:
  the router lost the /96 within 6 s of the translator's link going
  down and got it back when the route returned.
- An IPv6 address on a link is flushed when the link goes down; the
  route into the translator needs it back before it can be re-added.
- A test artefact, not a finding about the design: rounds that reused
  the same client ports within seconds lost connections; with fresh
  ports the same setup answered 40 of 40.

Meaning: the path works, with ECMP at the provider's edge. Two rules
for a build: the translator's namespace is made at boot, before k3s;
and the prefix is announced by something that follows the translator's
route (a host FRR, or a watchdog that removes a per-node
`FRRConfiguration`).

Not proven: throughput, a provider's real edge and its peer limits,
long-lived connections across a path change, ICMP errors and path MTU
through the translator, a stateless mapping that keeps one address per
client.
