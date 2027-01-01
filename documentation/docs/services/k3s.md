# k3s

The `k3s` clanService deploys k3s clusters. Like `rke2`, it is a thin distro
layer over the shared library; only bootstrap, TLS directory, and join
semantics are distro-specific here.

## What is k3s-specific

- **CNCF distro path (D24).** k3s is a CNCF project, so a k3s cluster with
  all defaults is a fully-CNCF cluster.
- **Pod Security `baseline` by default (D78).** Every namespace enforces
  `baseline` unless labelled, as on rke2; `kube-system` is exempt; a
  rotated `Metadata` audit log on every server. There is no CIS profile
  off RKE2.
- **Secrets encrypted at rest** (`secrets-encryption: true` on every
  server), as rke2 does by default.
- **Init-only PKI seeding** plus native replication.
- **Minimal base, always (D42, DP-K15).** Every packaged add-on of k3s
  is off: no helm controller, no cloud controller, no Traefik, no
  servicelb, no local-storage, no metrics-server, no distro CoreDNS, no
  Gateway API CRDs, no RuntimeClasses. There is no option to turn one
  back on; they are day-2, and whoever installs them brings their own
  CRDs. LoadBalancer addresses come from Cilium LB-IPAM pools. Cluster
  DNS is the uniform clan-rendered CoreDNS from the bootstrap bundle
  (D46): same Corefile, same image, same behavior on every distro, with
  `coredns.rewrites` folded in. Its Corefile imports nothing. No
  private member-facing CoreDNS is rendered — member DNS is day-2
  (D22 amended).

- **TopoLVM, when the cluster names it (D155, D171).** Node-local
  volumes on an LVM volume group, with `lvmd` as a systemd unit on the
  host, thick and thin classes, expansion, snapshots and clones, and a
  choice of how a node is scored by free space. Off by default; proven
  on k3s only (`k3s-topolvm`, `k3s-topolvm-extender`). See
  [TopoLVM volumes](../guides/topolvm.md).

## What is shared

Transport, the Cilium base, LB-IPAM pools/BGP/FRR,
ClusterMesh, the bootstrap bundle and its one writer (Cilium and the
guards stay Nix-owned, D43), secrets planes, assertions — all from the
shared library. Transport facts arrive **only** through the generic
`node_transport` export (schemaVersion 1); the service never branches on
fabric service names (D58). See [Architecture](../architecture/overview.md).

The entire day-1 in-cluster surface is delivered as one kubenix-rendered
bootstrap bundle, applied at boot, on each deploy that changes it and every 5 minutes (drift repair) via server-side apply on the `clusterInit`
machine (D40) — nothing is written to the k3s manifests dir.

## Status

Proven by the suites `k3s-single`, `-join`, `-ha`, `-decider`,
`-data-plane`, `-hostile`, `-edge`, `-cilium-upgrade` and
`-clustermesh-selective`, with `k3s-modes` and the FRR failure phases in `k3s-join`: bootstrap, `leaf`/`spine`
transport, the generic `node_transport` profile, full and selective
ClusterMesh, placement and the internal VIP. `vm-test --list` prints
every suite. Built: read-only `clan.networkFacts` (schemaVersion 1).
Planned: mirror Services (D30) and the read-only credential (D38). The
control domain is out of scope (D43). Every suite runs on
`routed-fabric` with native routing (D72). The canonical dual-shape remains kamrui-h1: a single-node k3s
cluster holding the routed-fabric `spine` topology role with
`access = "admin"` (D56, D59).

## On the tailnet

A cluster can use the clan's [tailnet](headscale.md) as its only
transport (D272, D273). It names the `headscale` instance, and every node
is a client of it:

```nix
inventory.instances = {
  uplink = {
    module = { input = "clanServices"; name = "netif"; };
    roles.default.machines.s0.settings.links.wan = {
      interface = "eth0";
      dhcp.ipv4 = true;
    };
  };
  k3s = {
    module = { input = "clanServices"; name = "k3s"; };
    roles.server.settings.network.tailnet = "tailnet";   # the headscale instance
    roles.server.machines.s0.settings.clusterInit = true;
    roles.agent.settings.network.tailnet = "tailnet";
  };
};
```

- **No address is written down.** Headscale assigns them, and each node
  finds the others by tag. A new server or worker needs no deploy on the
  machines that are there.
- **Every node names its uplink in [netif](netif.md).** Pods leave by it
  behind their node's address. Without it they would reach nothing
  outside, so the evaluation refuses the node.
- **Every node needs a DNS server.** CoreDNS asks the servers its node
  has, and exits when there is none: then no name resolves in the
  cluster. The node itself still resolves names (systemd-resolved has
  fallback servers), which hides the cause. With `headscale`'s default
  (`overrideLocalDns = true`) MagicDNS is that server. With split DNS,
  give the link `nameservers` or DHCP.
- **Two gates** stand before a node's Kubernetes ports: Headscale's
  policy by tag, and a table of the host that lets in only the nodes it
  found by tag.
- **One cluster is one trust zone.** A worker that somebody took over can
  claim the address of a pod on another node and get its traffic.
- **Public addresses** need an `entry` machine and a pool with
  `public = true`: see [edge](edge.md#on-the-tailnet). A node needs no
  setting for it.
- `rke2` takes `network.tailnet` too.

The suites `k3s-tailnet-join`, `k3s-tailnet-hostile`, `k3s-tailnet-l7`,
`k3s-tailnet-ha` and `k3s-tailnet-entry` prove it.

### Elastic workers

Workers that come and go, made from one image (D280). Servers, workers and
entries get no deploy when one joins or leaves.

The image is a machine of the clan with the role `elastic`. It holds no
secret and no name:

```nix
tailnet.roles.client.machines.worker-image.settings.elastic = true;
k3s.roles.elastic = {
  settings.network.tailnet = "tailnet";
  machines.worker-image = {};
};
```

Its image file for Hetzner Cloud comes from org-pkgs' module, beside the
machine's own system. In a flake output of the clan's repo:

```nix
(self.nixosConfigurations.worker-image.extendModules {
  modules = [
    inputs.org-pkgs.nixosModules.hcloud-image-build
    {hcloudImage.metadata.enable = false;}
  ];
}).config.system.build.hcloudImage
```

- Upload it under its own name: `nixos-image-hcloud-upload --name
  worker-image <directory> x86`. It is a snapshot, about 1.1 GB.
- **The cluster must know the name of its network card.** Cilium has one
  list of devices for all nodes. `netif` names the card in the machine
  `worker-image` like on every node; build image and cluster from one
  inventory.
- It starts with BIOS and UEFI, and its disk grows at the first boot.
- A new image changes no worker that runs: replace them one by one.

Each machine needs user data of its own. The key works once and for an
hour, and so does the token:

```sh
ssh <headscale server> headscale-tailnet-key worker-image \
  | ssh <cluster server> k3s-k3s-user-data > user-data.json
```

- Give the file to the provider as the user data of **one** new machine,
  then delete it. It is a secret.
- **Its name** is the cluster's name and its id at the provider. The
  metadata service is Hetzner Cloud's; `clanServices.elastic.metadata`
  names another.
- **It carries** the label `clan.lol/elastic=true`.
- **A pod that serves the public address** needs a `preStop` pause of 5 s
  (`lifecycle.preStop.sleep.seconds`), on every node and at every rollout:
  the entry hears a moment later that the pod stops, and sends to it until
  then. Without the pause a request can get lost.
- **On shutdown** it moves its pods away first, for `elastic.drainTimeout`
  seconds at most (600), and respects a PodDisruptionBudget: an app with
  one keeps running, also when all its pods are on that worker. A provider
  that cuts the power sooner wins.
- **When it is gone**, a server deletes its Node after
  `elastic.nodeTimeout` seconds (600), and Headscale forgets it after
  `ephemeralTimeout`. After a crash that time starts up to 16 minutes
  late: a dead machine closes no connection, and the kernel of the
  Headscale server waits that long. It then only stays in the list; its
  routes went within a second.

The suites `k3s-tailnet-elastic` and `k3s-tailnet-elastic-image` (the image
file itself) prove it.

## Hardening

- **A machine holds only what its role reads.** An agent gets the agent
  token, never the server token (which joins the control plane); the
  ClusterMesh CA and keys stay on the `clusterInit` server.
- **The cluster ports by source, from one matrix (D76).** The API
  answers the members and the cluster's pods; Cilium's health port answer the members; the kubelet answers the
  servers (pods only with `firewall.kubeletFromPods`); etcd answers the
  servers. A pod reaches the API on a server and nothing else of a node.
  No link is trusted: not a fabric link, not Cilium's host links.
- **HAProxy on loopback (D76).** The fronts listen on `127.0.0.1` and
  `::1`; the kubeapi name resolves there. No other host and no pod
  reaches them. Every backend connection leaves from the node's fabric
  address.
- **A fabric, a site or a tailnet, exactly one (D76, D162, D272).** `network.fabric`
  names the routed fabric this page describes; `network.site` names a
  [site](site.md) instead (pods routed natively on its network, no
  FRR on a node; the kinds `lan` and `hcloud` are built). There are no
  manual addresses. The README quick start is a one-machine fabric, and
  a test evaluates it.
- **On a site: the same gates on the site's links, and Cilium's host
  firewall in audit mode (D151, D178).** The matrix above holds on the
  node link (on an `hcloud` site: IPv4 on the private card, IPv6 on the
  public card), a filter drops forged senders on the link they can
  arrive on, and every node loads one Cilium host policy made from the
  same matrix. `firewall.hostPolicy` is `audit` (default: Cilium logs,
  nftables is the gate), `enforce` or `off`. The limits are on the
  [site](site.md) page. `k3s-native-hostile-lan` and
  `k3s-native-hostile-hcloud` prove it.
- **Pods and Services only over the fabric (D74).** The table
  `inet kube-<instance>` drops and counts a packet for the cluster's
  pod or Service CIDRs that arrives on any link but a fabric link, a
  pod link, loopback or a link its owner declared inside. A host on the
  node LAN that routes a pod address to a node gets nothing. Cilium
  hands a packet for a local pod past netfilter on its own devices;
  the clusterwide policy `clan-outside-to-pods` guards that path (D78).
- **Hostile suite.** `k3s-hostile` attacks the cluster as an outsider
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
