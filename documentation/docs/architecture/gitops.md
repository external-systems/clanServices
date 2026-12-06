# GitOps

Clan renders the day-1 in-cluster surface exactly once and then stops.
**Clan never installs a GitOps controller** — which tool you run (Flux,
Argo CD, anything else) and how it is installed is your repo's decision.
This page covers the delivery mechanism and the handoff; the recipes are in
the [Day-2 GitOps guide](../guides/day-2-gitops.md).

## The bootstrap bundle (D40)

The whole day-1 in-cluster surface is ONE kubenix-rendered manifest set per
cluster — Cilium, pools, ClusterMesh config, clan CoreDNS (cluster-local),
the admission and network policies. A systemd oneshot on the `clusterInit` machine, the one
writer, applies it at every start of that server and again on every deploy that changes the bundle: wait
for apiserver health, apply the non-CR documents with
`kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap`,
wait until the Cilium CRDs are `Established`, then apply the custom
resources.

Properties of the mechanism:

- **Never the distro manifests dir.** Nothing host-resident tracks or
  redeploys in-cluster state; `clan machines update` never churns the
  cluster.
- **Idempotent.** Server-side apply is a no-op when cluster state matches
  the bundle.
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
- **Guards kept from the cluster's copy.** The bundle carries
  `kube-system/clan-guards`: every admission policy and binding and the
  guard policies' API objects, as applied. A timer on every server
  creates a guard that is absent from that copy, proves each policy by a
  refused dry-run and reports every Service today's rules would not
  admit. The writer being down stops no guard.
- **Off-ramp.** `bootstrap.apply = false` removes both units once your
  GitOps owns the set. From then on nothing is applied, pruned or
  restored from the host.

## Day-2 adoption: the handoff

The rendered set is the file `/etc/clan-bootstrap/<instance>/bundle.yaml`
on the `clusterInit` machine; you copy it into your GitOps repo (a
publish command is planned). Your GitOps
adopts it — Flux as a Kustomization with prune on, Argo CD via resource
tracking — and the **first reconcile is a no-op by construction**: identical
bytes, one Nix source, so there is no dataplane flap and no values-parity
problem. Thereafter your GitOps owns upgrades: pkgs bump → rebuild →
republish → GitOps applies — and prunes.

Adoption is safe by upstream design: Flux prune garbage-collects only the
Kustomization's own `.status.inventory`, so pre-applied objects are adopted,
not deleted; SSA bootstrap (`--server-side`) avoids client-side-apply
field-ownership friction; and the Cilium chart ships no `crds/` directory —
the operator manages CRDs at runtime — so manifest rendering loses nothing
and no Helm hooks are needed.

Rejected alternatives (D40):

- `cilium install` CLI — hidden environment-autodetected values make
  HelmRelease parity fragile, with documented crash-loop migrations and
  cert-generation mode skew.
- Rancher helm-controller — used in no cluster (D42, DP-K15): off on k3s,
  left with nothing to act on rke2.
- HelmRelease adoption of the bundle — impossible without helm release
  storage. If you want HelmRelease ownership, bootstrap Cilium yourself with
  plain `helm install` from the pinned chart (the Flux-maintainer-recommended
  pattern); that variant is documented in the day-2 guide.

## Publish freshness

Planned: a **publish-freshness gate** (the published manifest set must
equal a fresh render) as a CI check. Nothing in this repo publishes the
set or checks its freshness today.

## The control domain (planned)

Hub and spoke clusters (D43, D30, D38) are decided and not built. See
[Multi-cluster](multi-cluster.md#the-control-domain-planned).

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
component, config-hash — never in selectors), so you can always tell what
clan owns from what GitOps owns.
