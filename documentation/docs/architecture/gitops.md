# GitOps

Clan renders and keeps the day-1 in-cluster surface: Cilium, its BGP and
LB-IPAM objects, the clan CoreDNS and the guards. **These stay Nix-owned
for the cluster's whole life** (D43, owner decision 2026-12-08): many of
their values come from Nix (CIDRs, ASNs, devices, MTU, the tailnet's ranges,
pools, the static policy path), so no GitOps tool takes them over and no
option hands them away. **Clan never installs a GitOps controller**:
which tool you run (Flux, Argo CD, anything else) for the day-2 products
is your repo's decision. The recipes are in the
[Day-2 GitOps guide](../guides/day-2-gitops.md).

## The bootstrap bundle (D40, D85)

The whole day-1 in-cluster surface is ONE kubenix-rendered manifest set
per cluster: Cilium, pools, BGP resources, ClusterMesh config, clan
CoreDNS (cluster-local), the admission and network policies, the
ip-masq-agent ConfigMap and the guard copy. A systemd oneshot on the
`clusterInit` server, the one writer
(`<distro>-<instance>-bootstrap-apply`), applies it:

- at every start of that server;
- on every deploy that changes the bundle;
- on a **repair timer** (`<distro>-<instance>-bootstrap-repair`, every
  5 minutes).

Each apply waits for apiserver health, applies the non-CR documents with
`kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap`,
waits until the Cilium CRDs are `Established`, then applies the custom
resources.

Properties of the mechanism:

- **Never the distro manifests dir.** Nothing goes into a distro's
  manifests directory, and there is no helm-controller.
- **Idempotent.** An unchanged apply changes nothing: no agent restarts.
- **Repairs drift.** A hand edit of an object the bundle sets is put
  back within one repair tick (force). Do not manage these objects from
  GitOps: the writer wins every 5 minutes.
- **Follows the deploy.** A deploy that changes the bundle (a new pool, a
  new mesh peer, a Cilium setting) re-runs the unit; the server keeps
  running. A regenerated ClusterMesh certificate re-runs the mesh secrets
  unit, which rolls the ClusterMesh apiserver once.
- **Prunes only its own objects.** After a successful apply the unit
  deletes an object that carries `clan.lol/cluster=<instance>`, has a
  `clan-bootstrap` managed-fields entry, and is no longer in the bundle. A
  hand-made object, or one another manager owns alone, stays.
- **Fails visibly.** Retries grow from 10 s to 2 min, at most 12 starts an
  hour; then the unit stays `failed` (`systemctl --failed`).
- **One writer.** Only the `clusterInit` server holds the bundle. No other
  server can write an older generation over a newer one.
- **The writer Lease.** The writer holds
  `kube-system/clan-writer-<instance>` (three repair intervals) and
  renews it at each apply. While another server holds it, the unit logs
  `WRITER CONFLICT` and applies nothing. Its units release the Lease when
  they stop. So a move of `clusterInit` has one writer at a time: deploy
  the old init server first.
- **Guards kept from the cluster's copy.** The bundle carries
  `kube-system/clan-guards`: every admission policy and binding, the
  guard policies' API objects, and (key `cilium.json`) the safety keys of
  `cilium-config` and the spec of every BGP, LB-IPAM and pod pool object.
  A guards timer on every server, the writer included, every 5 minutes:
    - puts back a missing or edited guard from the copy (`GUARD RESTORED`);
    - proves each policy by a refused dry-run (`GUARD DOES NOT HOLD` if
      one does not refuse);
    - compares Cilium's live objects with the copy, cluster against
      cluster, and reports `CILIUM DRIFT` when two runs in a row see a
      difference; only the writer repairs it, and the report touches no
      traffic and fails no deploy;
    - reports every Service today's rules would not admit;
    - reports the admin certificate 30 days before it expires.

  The writer being down stops no guard.

There is no off-ramp: `bootstrap.apply` and `outsideIngress.policy` do not
exist (DP-K12).

## What GitOps owns

GitOps owns the day-2 products (D39 to D45): ingress and the Gateway API,
certificates, external-dns, Sealed Secrets, storage, virtualization,
provider CSI drivers, your applications. It must not manage an object
the bundle sets (labelled `clan.lol/cluster=<instance>`): the writer puts
it back, and the guards report the difference.

Rejected alternatives (D40):

- `cilium install` CLI: hidden environment-autodetected values make
  parity with Nix fragile, with documented crash-loop migrations and
  cert-generation mode skew.
- Rancher helm-controller: used in no cluster (D42, DP-K15): off on k3s,
  left with nothing to act on rke2.
- A GitOps handoff of the bundle (D43): the values come from Nix, so a
  copy in a GitOps repo would drift from the inventory.

## No control domain

Hub and spoke clusters are out of scope (D43). See
[Multi-cluster](multi-cluster.md#no-control-domain).

## Rendering pipeline (D26)

Rendering is two layers. **Layer 1 — base inflation (artifact flake, update
time):** the atomic updater renders the pinned Cilium chart with the
canonical fleet-uniform profile via `helm template` semantics and **commits**
the rendered manifest into the pkgs repo next to the version pins,
regenerated and reviewed like `versions.nix`. Consumers read committed
source files — zero import-from-derivation (IFD) anywhere in clanServices
evaluation. **Layer 2 — per-cluster composition (clanServices, pure eval):**
kubenix imports the base manifest and applies cluster variation by Nix
module merging over the typed resource tree — cluster name/id, pod CIDRs,
LB IPAM, mesh peers land in the `cilium-config` ConfigMap and sibling CRs,
never in re-run helm values. Fleet-uniform knobs stay frozen in layer 1 by
design; post-merge validation rejects overrides that violate invariants.

This keeps cold-store `nix flake check --no-build` green and makes inflation
diffs ordinary reviewable git diffs.

Every clan-rendered manifest carries labels (managed-by, instance,
component, config-hash, never in selectors), so you can always tell what
clan owns from what GitOps owns. The config-hash is the bundle id the
drift report matches against the copy.
