# Upstream references

The upstream facts behind the spec. Re-check these when versions move.

- **Cilium 1.20:** [native routing](https://docs.cilium.io/en/v1.20/network/concepts/routing/)
  delegates non-local pod traffic to the kernel; off-L2 nodes need a
  routing daemon. Multi-pool uses `CiliumPodIPPool` advertisements. BGP v2
  advertises pod pools and Service VIPs but is not the packet datapath.
- **Cilium ClusterMesh:** the
  [setup guide](https://docs.cilium.io/en/v1.20/network/clustermesh/setup/)
  is the primary source: clusters peer pairwise and symmetrically through
  per-remote clustermesh-apiserver connections, so selective peering and
  leaf isolation (unpeered clusters share no state and no pod routes) are
  upstream-supported behavior, not a custom deviation. Requirements stay:
  same datapath mode across the mesh (here always native, D72),
  non-overlapping pod CIDRs, node connectivity, and native-routing CIDRs
  covering all meshed pods.
  **Control-plane exposure is IPv4-only on the pinned profile:** the
  [v1.20.3 clustermesh-apiserver Deployment](https://github.com/cilium/cilium/blob/v1.20.3/install/kubernetes/cilium/templates/clustermesh-apiserver/deployment.yaml)
  embeds etcd with `--listen-client-urls=https://0.0.0.0:2379` (IPv4
  wildcard; `--advertise-client-urls=https://localhost:2379`) and the
  template exposes no dual-stack listener knob — so the round-17
  dual-stack control-plane VIP assumption is false. The contract pins ONE
  IPv4 VIP for internal exposure, selected nodes' stable IPv4 addresses
  for NodePort, and a DNS (A record) name for external exposure; cert
  SANs carry published IPv4/DNS endpoints plus the upstream-required
  loopbacks: the
  [v1.20.3 certificate helper](https://github.com/cilium/cilium/blob/v1.20.3/install/kubernetes/cilium/templates/clustermesh-apiserver/_helpers.tpl)
  always includes `127.0.0.1` and `::1` for local etcd clients. The
  ClusterMesh data plane stays dual-stack (D10/D60).
- **Cilium LB features:** LB IPAM allocates; BGP delivers. BGP announces
  only unset or `io.cilium/bgp-control-plane` classes. The ETP-Local
  dummy-Endpoints caveat affects only Cilium Gateway/Ingress, which are
  disabled. This project runs LB IPAM only (`defaultLBServiceIPAM =
  "lbipam"`, `nodeIPAM.enabled = false`, checked on the rendered
  ConfigMap; T14 superseded D41). `allowFirstLastIPs: "No"` keeps a
  pool's first and last address out of use (R38).
- **Cilium and Kubernetes:** Cilium 1.20 lists Kubernetes 1.33 to 1.36
  ([compatibility](https://docs.cilium.io/en/v1.20/network/kubernetes/compatibility/));
  the services refuse a minor it does not list (R10).
- **Cilium lifecycle:** the chart ships no `crds/` directory; the operator
  manages CRDs. Helm is the canonical install path. The `cilium` CLI's
  environment auto-detection is not the bootstrap mechanism.
- **FRR 10.7:** integrated `/etc/frr/frr.conf`, eBGP, explicit AF
  activation, prefix-lists/route-maps, maximum-prefix, `maximum-paths`,
  multipath-relax, BFD, and Zebra RIB-to-kernel installation. See the
  [FRR 10.7 documentation](https://docs.frrouting.org/en/frr-10.7/).
- **FRR topology facts:** route reflection is an iBGP mechanism only
  (RFC 4456; FRR's `route-reflector` config); eBGP has no route
  reflectors, so a routed spine is plain eBGP transit with `next-hop-self`
  toward leaves — which is why the round-15+ fabric forbids iBGP/RR
  outright and makes leaves non-transit by policy, not by omission.
- **FRR with Cilium:** `allow-reserved-ranges` and martian-next-hop
  handling are needed for loopback peering; rewrite Cilium's `::1` next hop
  to the stable node address. Cilium has no BFD, so local sessions use
  short timers while FRR-FRR paths use BFD.
- **NixOS FRR module:** one `services.frr.config`; no automatic firewall
  openings. FRR 10.7.1 reload starts newly enabled daemons while preserving
  bgpd (probe-verified). Preview with `frr-reload.py --test`; inspect its
  add/delete delta because a non-empty delta still exits zero.
- **WireGuard:** `AllowedIPs` is cryptokey routing, not a substitute for IP
  routing — and it is simultaneously an **inbound source ACL**: after a
  handshake, a peer may only send packets whose source IP lies in that
  peer's AllowedIPs (`wg(8)`, wireguard.com whitepaper). One peer per
  interface; ECMP works across interfaces, not across overlapping peers
  on one interface. This dual role is what makes the AllowedIPs =
  transit/source ACL contract enforceable at the crypto layer. The kernel
  module installs no routes at all (route installation is a userspace
  choice — wg-quick adds them, the clan renderer does not), which is why
  an external-transit 0.0.0.0/0 + ::/0 may sit in the crypto ACL while the
  RIB/FIB carries no default route.
- **Server-side apply:** `--force-conflicts` takes a field back from
  another field manager, which is how the bundle writer repairs a hand
  edit; an apply that changes nothing writes nothing.
- **Kubenix:** chart inflation at update time; typed-tree patching in
  clanServices without IFD.
- **Kubernetes:** aggregated `view` excludes Secrets; external CCM uses the
  uninitialized-taint flow; kubelet may lag apiserver by three minors.
- **RKE2:** `profile: cis`, PSA restricted, and host prerequisites.
- **hcloud-ip-floater:** the reference the `floating-ip` service
  replaced; upstream is effectively unmaintained.
- **go-httpbin:** the standard airgapped HTTP VM workload.
