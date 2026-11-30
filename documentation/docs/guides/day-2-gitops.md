# Day-2 GitOps

Everything in-cluster beyond the two contracts is yours: installed and owned
by your GitOps repos, never clan-rendered (D39). This page collects the
recipes. Each assumes the bootstrap bundle has run (D40) and your GitOps
controller of choice is installed by you.

## Take over the Cilium bundle

Copy the bootstrap bundle
(`/etc/clan-bootstrap/<instance>/bundle.yaml` on the `clusterInit`
machine) into your GitOps repo: it is the identical rendered manifest
set. A publish command is planned. Adopt it; the first reconcile is a no-op by
construction (identical bytes, one Nix source). Upgrades afterwards flow
pkgs bump → rebuild → republish → GitOps applies.

### With Flux

Point a Kustomization with prune on at the published set:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: cilium-bootstrap
  namespace: flux-system
spec:
  interval: 10m
  path: ./clusters/prod/bootstrap
  prune: true
  sourceRef:
    kind: GitRepository
    name: fleet
```

Flux prune garbage-collects only the Kustomization's own
`.status.inventory`, so adopting the pre-applied objects is safe.

### The off-ramp

Once your GitOps owns the set, stop the bootstrap oneshot from re-applying
on every boot and deploy: set `bootstrap.apply = false` on the cluster
instance. The bundle file stays at `/etc/clan-bootstrap/<instance>/bundle.yaml`
for reference; the systemd unit is removed, so the host neither applies nor
prunes anything after the handoff. Until then the unit prunes only objects
labelled `clan.lol/cluster=<instance>` that it applied itself.

### With Argo CD

Adopt by resource tracking: apply the published set through an Application
whose source is the same directory; Argo labels/annotates the existing
objects with its tracking metadata and takes ownership without recreating
them.

### HelmRelease variant

HelmRelease adoption of the bootstrap bundle is impossible — there is no
helm release storage to adopt. If you want HelmRelease ownership of Cilium,
bootstrap with plain `helm install` from the pinned chart yourself (the
Flux-maintainer-recommended pattern), then manage upgrades with a
HelmRelease. Do not use the `cilium` CLI: its environment-autodetected
values and cert-generation mode skew make parity fragile (D40).

## Envoy Gateway

Envoy Gateway is the recommended day-2 ingress/Gateway implementation
(D2 revoked as clan surface; the recipe survives). Install it from your
GitOps repo with the pinned chart of your choice, then:

- Run the data plane as a **DaemonSet** EnvoyProxy on labeled worker
  machines with `externalTrafficPolicy: Local` (the EG default). ETP Local
  is safe with Node IPAM: real backends produce real EndpointSlices, and the
  Cilium dummy-Endpoints caveat only affects Cilium's own Gateway/Ingress,
  which stay disabled (D1/D41).
- Draw addresses through pools: pin `io.cilium/bgp-control-plane` for every
  explicit pool draw so it bypasses the classless Node-IPAM default. The
  class selects LB-IPAM allocation; only `node-bgp` and `shared-bgp` pools
  are selected for BGP announcement. Add pool-label selectors or explicit
  `lbipam.cilium.io/ips` projections, on the EnvoyProxy `envoyService`
  labels/annotations — never annotate the controller-managed Service
  directly.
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
- **Custom CoreDNS config** — drop a `coredns-custom` ConfigMap in
  `kube-system` (the k3s convention): `*.override` keys import into the
  main `:53` server block, `*.server` keys add whole server blocks, and
  any other keys (zone files) mount read-only under `/etc/coredns/custom`.
  The clan-rendered CoreDNS imports it (D46 amended); clan never renders
  the ConfigMap. This customizes IN-CLUSTER DNS; member-facing naming is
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

## Floating-IP movers

Floating pools (D8) need a runtime controller that moves the address to one
machine at a time. The reference implementation is the
hcloud-ip-floater pattern — but the upstream project is effectively
unmaintained (last non-dependabot commit 2023), so treat it as a **fork
reference only**: fork it, pin it, own it. Clan asserts pool shape and
candidate coverage; failover timing is the controller's contract, including
its blackhole window.

## Stock Traefik via distroDefaults

If you want the distro's packaged defaults instead of the minimal base, set
`distroDefaults.enable = true` on the rke2/k3s service (D42). The distro's
own helm-controller then deploys stock Traefik (and optional Multus), and
you configure it through the distro's own HelmChartConfig surface — your
day-2 concern, not clan's. Traefik's classless LoadBalancer Service gets
node IPs from Node IPAM automatically; servicelb stays off in both modes.
Most fleets should leave `distroDefaults.enable = false` and run Envoy
Gateway via GitOps instead.

## Flux hub/spoke wiring

!!! warning "Status: planned (D43)"
    Decided, not built. Every cluster is standalone today; this is the target wiring.

On a hub/spoke control domain (D43), clan would render the
substrate: per-spoke namespace `gitops-spoke-<spoke>` on the hub holding
Secrets `kubeconfig` and `kubeconfig-readonly`, and in-spoke RBAC for group
`gitops-hub`. You install Flux on the hub only and wire every spoke-bound
object to the remote cluster:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: apps
  namespace: gitops-spoke-east
spec:
  interval: 10m
  path: ./clusters/east/apps
  prune: true
  kubeConfig:
    secretRef:
      name: kubeconfig
  sourceRef:
    kind: GitRepository
    name: fleet
```

Order the hub tree with `dependsOn` as **tenants → infra-controllers →
infra-configs → apps**, with per-spoke overlays under
`clusters/<spoke>/` — the flux2-hub-spoke-example convention. Spokes run no
Flux at all; the hub's controllers reconcile into them through the mirror
Service DNS name embedded in the kubeconfig. Use the
`kubeconfig-readonly` Secret for hub-resident tooling and AI agents that
need fleet-wide read access without admin keys (D38).
