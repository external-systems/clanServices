# Day-2 GitOps

Everything in-cluster beyond the two contracts is yours: installed and owned
by your GitOps repos, never clan-rendered (D39). This page collects the
recipes. Each assumes the bootstrap bundle has run (D40) and your GitOps
controller of choice is installed by you.

## What stays Nix-owned

Cilium, its BGP and LB-IPAM objects, the clan CoreDNS and the guards are
always Nix-owned (D43). The `clusterInit` server applies them and repairs
them every 5 minutes; there is no handoff and no option that hands them
away. So in your GitOps repo:

- Do not copy, adopt or patch an object labelled
  `clan.lol/cluster=<instance>` (the bundle's label). The writer puts it
  back within one repair tick, and every server's guards unit reports a
  Cilium difference as `CILIUM DRIFT`.
- Change Cilium, a pool, a mesh peer or a guard in the inventory, then
  deploy (the `clusterInit` server last). See
  [GitOps](../architecture/gitops.md) and [Upgrades](upgrades.md).
- Your own network policies are yours: the guards are the only
  clan-rendered ones (D1).

## Envoy Gateway

Envoy Gateway is the recommended day-2 ingress/Gateway implementation
(D2 revoked as clan surface; the recipe survives). Install it from your
GitOps repo with the pinned chart of your choice, then:

- Run the data plane as a **DaemonSet** EnvoyProxy on labeled worker
  machines with `externalTrafficPolicy: Local` (the EG default). ETP Local
  is safe with LB IPAM: real backends produce real EndpointSlices, and the
  Cilium dummy-Endpoints caveat only affects Cilium's own Gateway/Ingress,
  which stay disabled (D1). The backend pods need the label
  `clan.lol/outside=allow` to take traffic from outside the cluster.
- Draw addresses through pools: put the label `clan.lol/pool: <pool>`
  and the class `io.cilium/bgp-control-plane` on the EnvoyProxy
  `envoyService` (labels and `loadBalancerClass`), never on the
  controller-managed Service directly. A Service that names no pool gets
  no address (DP-K21). A requested address (`lbipam.cilium.io/ips`) must
  lie in the named pool.
- Keep **one proxy implementation per IP:port**. SNI demuxes TCP/443
  (terminate, passthrough, mTLS) on one address, but QUIC terminate and QUIC
  passthrough never share an address — raw UDP has no demux key. Give a
  QUIC-passthrough listener its own VIP.

The wildcard target of the `<instance>.<meta.domain>` private zone (D22) is
whatever proxy you install here. The zone, its VIP, and member DNS itself
are day-2 (D22 amended 2026-10-25): the MVP serves members routes only, and
from day 2 you publish member names with external-dns (below).

## cert-manager, external-dns, Sealed Secrets

All three are ordinary GitOps-managed installs:

- **cert-manager** — install from your repo; issue whatever in-cluster
  certificates you need. Clan renders no certificates beyond the bootstrap
  plane.
- **Custom CoreDNS config** — the clan-rendered CoreDNS owns its Corefile
  and imports nothing (D46): aliases go in `coredns.rewrites`. Other
  in-cluster zones need a DNS server of your own. Member-facing naming is
  still the external-dns path below (D22 deferred).
- **external-dns** — deploy per cluster against authoritative providers
  only (GoDaddy, Cloudflare, RFC2136). Provider credentials are Secrets in
  your GitOps repo (sealed), never clan vars. Member-facing private naming
  (D22, deferred from the MVP) is delivered here: external-dns publishes
  the instance/svc/pod names your fabric members resolve; ClusterMesh
  covers in-mesh service reachability between clusters.
- **Sealed Secrets** — install the controller from your repo and own the
  **sealing-key custody yourself** (D35 revised): back up the keypair
  history in your own secret store, retain old keys so existing
  SealedSecrets keep decrypting across rotation. Seal with `kubeseal`
  against the cluster's public cert, commit the SealedSecret, let GitOps
  apply it. The unsealed Secret exists only inside the cluster.

## Cloud volumes (CSI) and provider CCMs

A cluster needs no provider cloud controller manager (CCM), and there is
no `cloudController` option. Cilium and FRR own routes and LoadBalancer
Services. Do not start the kubelet with `cloud-provider=external`: with
no CCM, every node would stay tainted.

Planned for autoscaled clusters, not built (decisions D115, D118,
D119): a cluster that names its provider gets that provider's CCM from
the kube service itself, with only its node lifecycle controller on.
It is never a recipe for your GitOps repo: do not deploy a CCM
yourself. Karpenter will be a recipe here; the user data of its nodes
will come from the service. A cluster that names no provider, the
default, runs nothing of this.

Volumes on a node's own disk are not day-2: the kube services render
TopoLVM, with `lvmd` on the host, when a cluster turns it on (D155):
[TopoLVM volumes](topolvm.md).

What you usually want from a cloud is its volumes. Deploy the provider's
CSI driver from your GitOps repo. The Hetzner, AWS, GCP and Azure drivers
read the machine's id and zone from the metadata service and call the
cloud API with a credential you give them. They do not need the CCM.

!!! warning "Status: not field-tested"
    No VM suite can prove this: metadata services and cloud volumes exist
    only on the real cloud. Test one machine per provider first.

- **Mixed clusters:** run the driver's node plugin only on that cloud's
  machines. Label them with `nodeLabels` and select on the label. Hetzner
  Robot machines cannot attach Cloud volumes.
- **Node names:** the node name equals the machine name. Azure needs it
  to equal the VM name.
- **AWS:** the metadata hop limit must let the driver's pods reach it.
- **The cost of no CCM:** the Node object of a deleted VM stays until you
  delete it, and nodes get no instance-type label. `region` and `zone`
  set the topology labels.

## Floating addresses

A floating address is not a pool and not day-2: it is an `edge` entry
moved between borders by the `floating-ip` clan service (D8, DP-K22).
See [floating-ip](../services/floating-ip.md) and
[edge](../services/edge.md).

## Ingress is yours to pick

No packaged ingress runs: k3s's Traefik and rke2's ingress-nginx and
Traefik charts are disabled, with no option to turn them back on (D42,
DP-K15). Install the ingress you want from your GitOps repo, with its
own CRDs (the Gateway API CRDs are not shipped either). The recommended
shape is Envoy Gateway on the Gateway API.

