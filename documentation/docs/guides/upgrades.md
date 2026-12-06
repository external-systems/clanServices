# Upgrades

## Version policy: last three minors (D34)

The artifact flake packages the **last three Kubernetes minors per distro**,
latest patch each. Pins are release tags only; there are no locked-HEAD
constructors. Kubernetes minor parity across distros is enforced per minor.

## Upgrade cadence

Follow the upstream version-skew policy: upgrade servers first, then agents.
Kubelets may lag the apiserver by up to three minors — that asymmetry is
exactly why three minors are carried. Because three minors are always
available pinned, you can step a fleet through a skewed upgrade without
waiting on packaging.

## Support window

Planned: an evaluation **warning** (not a failure) when a pinned Kubernetes
minor is ahead of the support matrix of the pinned Cilium. Today you
check that your component versions line up before upgrading the
fleet. Day-2 components (Envoy Gateway and friends) carry their own
matrices in your GitOps repos.

## What upgrades are safe

- **Distro runtime upgrades.** Bump the artifact flake, rebuild, and roll the
  fleet servers-first per the skew policy. Its nixpkgs, package, overlay, and
  image updates publish independently; clanServices needs only a deliberate
  `nix flake update org-pkgs` lock refresh (then `sync-locks` in the same
  commit), not parallel packaging edits (D62, D66).
- **Cilium upgrades after handoff.** pkgs bump → rebuild → republish →
  GitOps applies (D40). Before the handoff the clusterInit server's
  bootstrap unit re-applies the bundle on every deploy that changes it
  and prunes its own objects that left it; post adoption
  (`bootstrap.apply = false`) your GitOps owns the bundle's lifecycle (a
  publish-freshness CI gate is planned).
- **Cilium patch upgrades before handoff (D80).** pkgs ships
  several Cilium releases side by side. Set `cilium.version` on the
  instance (one of `lib.cilium.versions`; the default is the newest), then
  deploy **every machine except the clusterInit server first**, and the
  clusterInit server **last**. An agent's deploy only stages the new
  airgap images; the clusterInit server's deploy applies the new manifest
  and the whole cluster rolls. The other order breaks an airgapped
  cluster: the new manifest reaches nodes without the new images
  (`ErrImagePull`; a node's pods lose their network until it is deployed).
  `<distro>-cilium-upgrade` proves the order. The suite follows pkgs:
  it upgrades from the release just below the pkgs default to the
  default. When pkgs ships a new default, run the suite before you
  deploy: it then tests exactly the step you are about to take.
- **Any bundle change: deploy the clusterInit server last.** The
  clusterInit server is the bundle's only writer (D40). Its deploy
  applies the new bundle, prunes what left it and stores the new guard
  copy. Every other server only keeps the guards from that copy, so
  deploying them first changes nothing in the cluster.
- **Day-2 component upgrades.** Entirely your GitOps repos' concern — pin,
  review, roll out.
- **Base upgrades preserve operator CRDs.**

## The bundle writer

- **Writer down** (the clusterInit server is off or broken): no bundle
  change reaches the cluster until it is back. The guards hold: every
  other server restores a deleted guard from the copy in
  `kube-system/clan-guards` and proves the guards every 5 minutes.
- **Writer lost for good**: move `clusterInit = true` to another server
  and deploy every server, that one last.
    - Pick a server that is a Ready etcd member now
      (`kubectl get nodes` shows it Ready with the `etcd` role). It keeps
      its etcd data and stays a member: `cluster-init` and a missing
      `server:` are ignored once data exists.
    - Never pick a server whose join failed. A failed join leaves
      `server/db/etcd` behind; with that directory and no `server:` the
      distro founds a second cluster.
    - A server with no etcd data cannot take the role on a live
      cluster: its init decider refuses to found while any member
      remembers the cluster.
- **Guard copy deleted** (a cluster admin removed
  `kube-system/clan-guards`): every server's guards unit fails with
  `GUARD COPY MISSING` until the writer applies again. Restart the
  writer's `<distro>-<instance>-bootstrap-apply` unit to store it now.

Disruptive changes — pools, CIDRs, cluster ids, CA roots, mesh membership —
are reviewed operational changes, not incidental edits.

## Cluster ids

`cilium.id` is nullable and defaults to a stable hash of the instance
name mapped into 1–127. To keep a running cluster's id when its instance
is renamed, pin the id (and CIDRs) the cluster actually runs:

```nix
roles.server.settings.cilium.id = 1; # the id this cluster booted with
```

The resolved id drives the pod/service CIDRs, clusterDNS, and the HAProxy
kubeapi/supervisor ports (`7442 + id`, `+1000`), so an unpinned upgrade
re-derives all of them — a disruptive change for a running cluster. An
explicit id above 127 additionally requires explicit
`network.podCIDRv4` + `network.serviceCIDRv4` (the derived
`10.<2id-1>`/`10.<2id>` space overflows the /8). A resolved-id collision
between two cluster instances is an eval error naming both claimants; pin
one of them explicitly.
