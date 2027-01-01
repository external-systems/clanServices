# Cozystack on a native-routing Cilium: tenants without Kube-OVN

Two VM probes, 2026-12-19. Main at `733c942`. Cozystack v1.8.0
(source read at `32af68e`).

- Prototype: `cozystack-probe.patch` (it contains `native-probe.patch`
  and adds the suites `cozy-tenant-probe` and `cozy-hosted-probe`).
  Raw lines: `cozy-tenant-probe.txt`, `cozy-hosted-probe.txt`.
- Cluster in both: two k3s 1.36 nodes and one machine that is no node,
  the shipped Cilium 1.20.5 in Kubernetes IPAM mode, native routing,
  dual-stack, no tunnel, no kube-proxy, each node writing its own
  blocks (form A of `specs/native-sites.md` §3.2). No Kube-OVN, no
  MetalLB.
- `cozy-tenant-probe` (hermetic, on the remote builder): cozystack's
  tenant chart rendered for `isp-hosted`, only its Namespace and Cilium
  policy objects, applied by hand.
- `cozy-hosted-probe` (not hermetic: it pulls from the internet, so it
  ran with the test driver on the remote builder's KVM, telemetry
  off): the release's CRDs and hosted operator, the platform Package
  with variant `isp-hosted-slim`, cluster domain `cozy.local`, three
  tenants made through `apps.cozystack.io/v1alpha1` `Tenant`.

## Findings

| # | Finding | Result |
|---|---|---|
| 1 | The hosted variants install no CNI: the Package `cozystack.networking` runs variant `noop` | proven |
| 2 | `isp-hosted-slim` converges on NixOS with k3s and this Cilium: 22 of 22 HelmReleases ready about 7 minutes after the Package | proven |
| 3 | The tenant chart renders its Cilium policies on a hosted variant only when the Cilium kinds exist at render time; without them it renders none (`helm template`, both ways) | proven |
| 4 | A `Tenant` made through the API gets its namespace, 12 CiliumNetworkPolicy objects and two CiliumClusterwideNetworkPolicy objects; a nested tenant too | proven |
| 5 | A tenant reaches itself across nodes; two tenants do not reach each other, pod or Service, both families | proven, both probes |
| 6 | A parent reaches its child, the root reaches every tenant; a child does not reach its parent or the root | proven |
| 7 | A pod in a namespace of no tenant reaches a tenant pod; the tenant pod does not reach it | proven |
| 8 | A machine that is no node reaches a tenant pod's address, both families: the tenant policy allows ingress from `world` | proven |
| 9 | The gate of D132 written as an allow (ingress from `cluster`) does not close finding 8: it closes pods of no tenant only | proven |
| 10 | One clusterwide `ingressDeny` from `world` closes finding 8; the tenant still reaches itself and the machine | proven |
| 11 | A tenant pod reaches the machine with its own address, both families | proven |
| 12 | The operator installs its own Flux (flag `--install-flux`) and takes its packages from `--platform-source-url` | read, and seen running |

## What it means

- Cozystack's tenant isolation is Cilium policy. It needs no Kube-OVN
  and works on native routing with both families.
- On a native site with public IPv6 pods the gate must be a deny rule
  (8 to 10). D132 as written, an allow, would leave every tenant pod
  open.
- Cilium must be ready before the first tenant is made (3).
- Isolation stands on the sender's egress rules: a namespace of no
  tenant is trusted (7).

## What an air-gapped install must carry (`isp-hosted-slim`)

- The release's `cozystack-crds.yaml` and `cozystack-operator-hosted.yaml`.
- The packages artifact `cozystack-packages` in a registry of one's
  own, named by `--platform-source-url` (Flux pulls it from inside its
  pod, so a node mirror does not serve it).
- 21 images beside k3s' and Cilium's (`cozy-hosted-probe.txt`, lines
  `C9`): ten of cozystack (`cozystack-operator`, `-api`, `-controller`,
  `-scheduler`, `-ui`, `token-proxy`, `flux-plunger`,
  `flux-shard-operator`, `lineage-controller-webhook`,
  `objectstorage-controller`), five of Flux, four of cert-manager,
  `victoriametrics/operator`, `clastix/kubectl`.
- The release's `cozystack-images.txt` lists cozystack's own images
  only (62 for every variant); the others need mirrors.

## Not proven here

- An air-gapped install. This run pulled from the internet.
- A managed application, the dashboard, the ingress or a Gateway.
- Cozystack beside a Flux of one's own, or with `--install-flux=false`.
- `isp-hosted` (the full hosted variant), `isp-full-generic`, Kube-OVN,
  virtual machines, VPC subnets.
- Hetzner's cloud controller, Cluster Mesh or BGP beside cozystack.
