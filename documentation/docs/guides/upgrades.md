# Upgrades

## Version policy: last three minors (D34)

The artifact flake (org-pkgs) packages the **last three Kubernetes minors
per distro**. Pins are release tags only; there are no locked-HEAD
constructors. Kubernetes minor parity across distros is enforced per
minor. Today's pins and their exact patches are in the versions table of
[Verified upstream facts](../reference/upstream-facts.md); a pin can
trail the newest upstream patch until pkgs bumps it.

## Upgrade cadence

Follow the upstream version-skew policy: upgrade servers first, then agents.
Kubelets may lag the apiserver by up to three minors — that asymmetry is
exactly why three minors are carried. Because three minors are always
available pinned, you can step a fleet through a skewed upgrade without
waiting on packaging.

## Support window

The default Kubernetes minor is **1.36**: the newest minor the pinned
Cilium (1.20, which lists 1.33 to 1.36) supports. A minor the pinned
Cilium does not list is refused at evaluation (R10); a default moves to
a newer minor only when a Cilium release lists it. Day-2 components
(Envoy Gateway and friends) carry their own matrices in your GitOps
repos.

## What upgrades are safe

- **Distro runtime upgrades.** Bump the artifact flake, rebuild, and roll the
  fleet servers-first per the skew policy. Its nixpkgs, package, overlay, and
  image updates publish independently; clanServices needs only a deliberate
  `nix flake update org-pkgs` lock refresh (then `sync-locks` in the same
  commit), not parallel packaging edits (D62, D66).
- **Cilium is always upgraded from Nix (D43).** pkgs bump, `nix flake
  update org-pkgs`, deploy. The clusterInit server's bootstrap unit
  applies the bundle on every deploy that changes it and prunes its own
  objects that left it. No GitOps tool takes Cilium over.
- **Cilium patch upgrades (D80).** pkgs ships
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
  change reaches the cluster and no drift is repaired until it is back.
  The guards hold: every other server restores a deleted or edited
  guard from the copy in `kube-system/clan-guards`, proves the guards and
  reports Cilium drift every 5 minutes.
- **Writer lost for good**: move `clusterInit = true` to another server
  and deploy every server, that one last.
    - If the old writer still runs, deploy it first: its units stop and
      release the writer Lease. Otherwise the new writer says
      `WRITER CONFLICT` and waits until the Lease expires (15 minutes).
    - Pick a server that is a Ready etcd member now
      (`kubectl get nodes` shows it Ready with the `etcd` role). It keeps
      its etcd data and stays a member: `cluster-init` and a missing
      `server:` are ignored once data exists. Every server writes the
      started mark after a good start (R8), so its init guard lets it
      start.
    - Never pick a server whose join failed. A failed join leaves
      `server/db/etcd` behind; with that directory and no `server:` the
      distro founds a second cluster.
    - A server with no etcd data cannot take the role on a live
      cluster: its init decider refuses to found while any member
      remembers the cluster.
- **Guard copy deleted** (a cluster admin removed
  `kube-system/clan-guards`): every server's guards unit fails with
  `GUARD COPY MISSING` until the writer applies again (its next repair
  tick, within 5 minutes). Restart the writer's
  `<distro>-<instance>-bootstrap-apply` unit to store it now.

See [Troubleshooting](../reference/troubleshooting.md) for each message.

Disruptive changes — pools, CIDRs, cluster ids, CA roots, mesh membership —
are reviewed operational changes, not incidental edits.

## Planned reboots

A reboot or shutdown through systemd (`reboot`, `poweroff`, a deploy that
reboots) moves the work away first and leaves nothing behind (DP-F22):

1. **The node cordons itself** as soon as logind announces the shutdown. A
   server uses the admin kubeconfig; an agent uses its kubelet's own
   credential, which may change its own Node object. No new pod lands on a
   node that is going away.
2. **The pods leave.** The kubelet's graceful node shutdown stops every pod
   (60 s, critical pods last); a server also drains itself.
3. **The boot uncordons the node** once it is Ready, only if it cordoned
   itself: a cordon you set by hand stays.
4. **Nothing is left behind.** A pod a shutting-down node refused or
   stopped stays as a Failed object; every 5 minutes one server deletes
   those its controller has already replaced
   (`<distro>-<instance>-shutdown-leftovers`, log line
   `SHUTDOWN LEFTOVERS DELETED`). A bare pod's record stays.

Proof: `<distro>-v6only`, phase "the agent's reboot leaves the cluster as it
was" (`REBOOT_CLEAN_OK`). Before the agent's own cordon, one reboot left
about 78 refused `cilium-operator` pods: the operator tolerates
`not-ready` nodes (it must, to bootstrap), so it kept landing on the node
that was going away.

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
