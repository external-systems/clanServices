# rke2

The `rke2` clanService deploys RKE2 clusters. It is a thin distro layer:
bootstrap, TLS directory, and join semantics live here; everything shared
comes from the private library.

## What is rke2-specific

- **Pod Security `baseline` by default (D78).** Every namespace enforces
  `baseline` unless labelled; `kube-system` is exempt; a rotated
  `Metadata` audit log on every server.
- **CIS hardening (D25, planned as the default).** Today `profile = "cis"`
  is opt-in (`null` or `"cis"`, cluster-level); it maps to the nixpkgs
  `cisHardening`: protect-kernel-defaults, etcd user/group, CIS sysctls,
  the profile's default NetworkPolicies. Pod Security stays the clan
  file (`baseline`). The suite `rke2-join` runs it.
- **Distro-layer exception to the CNCF posture (D24).** rke2 is
  SUSE/Rancher-owned; k3s and the upstream `kubernetes` distro are the
  fully-CNCF paths.
- **Minimal base, always (D42, DP-K15).** RKE2's bundled Cilium is disabled in
  favor of the canonical upstream profile, and every packaged chart is
  off: no Traefik, no ingress-nginx, no metrics-server, no snapshot
  controller, no Gateway API CRDs, no RuntimeClasses. There is no option
  to turn one back on; they are day-2, and whoever installs them brings
  their own CRDs. RKE2 has no flag that switches its helm controller
  off: it is left with nothing to act on, and an admission policy
  refuses `helm.cattle.io` objects. Its cloud controller is off
  (`disable-cloud-controller`, DP-K16): no kubelet runs with
  `--cloud-provider=external`, and the service passes both node
  addresses itself (`node-ip`). LoadBalancer addresses come from
  Cilium LB-IPAM pools.
  Cluster DNS (D46): the uniform clan-rendered CoreDNS from the
  bootstrap bundle serves `cluster.local` — Service pinned to the derived
  clusterDNS IP, `coredns.rewrites` folded into its Corefile; the Corefile imports nothing. No
  private member-facing CoreDNS is rendered — member DNS
  is day-2 (D22 amended).
- **PKI sync is non-destructive**: a later, different CA set is staged, never copied into the live TLS directory.

## What is shared

Transport, the Cilium base, LB-IPAM pools/BGP/FRR,
ClusterMesh, the bootstrap bundle and its one writer (Cilium and the
guards stay Nix-owned, D43), secrets planes, assertions — all from the
shared library. Transport facts arrive **only** through the generic
`node_transport` export (schemaVersion 1); the service never branches on
fabric service names (D58). See [Architecture](../architecture/overview.md).

The entire day-1 in-cluster surface is delivered as one kubenix-rendered
bootstrap bundle, applied at boot, on each deploy that changes it and every 5 minutes (drift repair) via server-side apply on the `clusterInit`
machine (D40) — nothing is written to RKE2's watched manifests dir.

## Status

Proven by the suites `rke2-single`, `-join`, `-ha`, `-decider`,
`-data-plane`, `-hostile`, `-edge`, `-cilium-upgrade` and
`-clustermesh-selective`, with the CIS profile in `rke2-join`: bootstrap, `leaf`/`spine`
transport, the generic `node_transport` profile, full and selective
ClusterMesh, placement and the internal VIP. `vm-test --list` prints
every suite. Built: read-only `clan.networkFacts` (schemaVersion 1).
Planned: mirror Services (D30) and the read-only credential (D38). The
control domain is out of scope (D43). Every suite runs on
`routed-fabric` with native routing (D72). CIS hardening, the bootstrap bundle, and distro-specific bootstrap
behavior remain unchanged.

## Hardening

- **A machine holds only what its role reads.** An agent gets the agent
  token, never the server token (which joins the control plane); the
  ClusterMesh CA and keys stay on the `clusterInit` server.
- **The cluster ports by source, from one matrix (D76).** The API
  answers the members and the cluster's pods; the supervisor and Cilium's health port answer the members; the kubelet answers the
  servers (pods only with `firewall.kubeletFromPods`); etcd answers the
  servers. A pod reaches the API on a server and nothing else of a node.
  No link is trusted: not a fabric link, not Cilium's host links.
- **HAProxy on loopback (D76).** The fronts listen on `127.0.0.1` and
  `::1`; the kubeapi name resolves there. No other host and no pod
  reaches them. Every backend connection leaves from the node's fabric
  address.
  An agent's supervisor front has port 9345, the supervisor's own:
  the agent's tunnel (`kubectl logs`, `exec`) dials the servers on the
  port of its join URL.
- **A fabric, a site or a tailnet, exactly one (D76, D162, D272).** `network.fabric`
  names the routed fabric this page describes; `network.site` names a
  [site](site.md) instead (pods routed natively on its network, no
  FRR on a node; the kinds `lan` and `hcloud` are built, proven with
  k3s only); `network.tailnet` names the clan's tailnet instead, as on
  [k3s](k3s.md#on-the-tailnet). There are no
  manual addresses. The README quick start is a one-machine fabric, and
  a test evaluates it.
- **Pods and Services only over the fabric (D74).** The table
  `inet kube-<instance>` drops and counts a packet for the cluster's
  pod or Service CIDRs that arrives on any link but a fabric link, a
  pod link, loopback or a link its owner declared inside. A host on the
  node LAN that routes a pod address to a node gets nothing. Cilium
  hands a packet for a local pod past netfilter on its own devices;
  the clusterwide policy `clan-outside-to-pods` guards that path (D78).
- **Hostile suite.** `rke2-hostile` attacks the cluster as an outsider
  on the node LAN, as a fabric leaf outside the cluster, as a pod and
  as a local user. Every verdict has a positive control.
- **The init decider fails closed (D78).** Every member answers on a
  state beacon whether it remembers the cluster (`data`, `joined`,
  `empty`), also with its server stopped. A `clusterInit` server with no
  etcd data founds only when every other member says `empty`; it refuses
  when one remembers the cluster or stays silent for 300 s. A wiped init
  server rejoins: `kubectl delete node` on a live server, then
  `/var/lib/rancher/<distro>/server/rejoin-<instance>`.
  `/var/lib/rancher/<distro>/server/allow-new-cluster-<instance>` allows
  one founding start (`<distro>-decider`).
- **Exposure has two gates (D78).** A pod refuses the outside unless it
  or its namespace is labelled `clan.lol/outside=allow`; a Service front
  answers its `loadBalancerSourceRanges` only, and admission refuses a
  Service that would answer every source.
  Set the namespace label before its pods start: on running pods a node
  may take up to about 20 s to accept it, and refuses until then. Join tokens carry the CA pin.
- **Two servers are refused** (etcd needs both: worse than one); an even
  count above two warns. To replace a dead server of three, add the new
  one and remove the old in one commit. Half-explicit CIDR pairs, overlapping pod and
  service CIDRs, and an instance name that is no Cilium cluster name
  (32 characters at most) are eval errors. There is no free-form distro
  config: `kubelet.args` and `apiServer.args` take the allowlisted flags of
  `lib/kube-cluster/flags.nix` only (DP-K12).
- **HAProxy**: the stats page is read-only on loopback; the health check
  verifies the kubeapi FQDN.

## Two safety rules (2026-11-21)

- **NodePorts answer only on node addresses** (D69). Cilium serves a
  NodePort before the node's firewall. Without this rule every
  `LoadBalancer` Service opened a port on any outside-facing link
  Cilium is attached to.
- **CoreDNS copies never share a node** (D70) in a cluster of two or
  more machines. One dead node no longer takes cluster DNS with it.
