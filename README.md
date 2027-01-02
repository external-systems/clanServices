# External Systems clanServices

[![ci](https://img.shields.io/github/actions/workflow/status/external-systems/clanServices/ci.yml?branch=main&label=ci&logo=github)](https://github.com/external-systems/clanServices/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/external-systems/clanServices?label=release&color=d97757)](https://github.com/external-systems/clanServices/releases/latest)
[![docs](https://img.shields.io/website?url=https%3A%2F%2Fclanservices.external.systems%2F&label=docs&up_message=online&down_message=offline)](https://clanservices.external.systems/)
[![license](https://img.shields.io/github/license/external-systems/clanServices)](https://github.com/external-systems/clanServices/blob/main/LICENSE)
[![built with Nix](https://img.shields.io/badge/built_with-Nix-5277C3?logo=nixos&logoColor=white)](https://nixos.org)

The canonical home for External Systems' custom [clan services](https://clan.lol/docs/26.05/guides/services/intro-to-services-revised).
This is a standalone flake: consumers do not need to depend on `clan-community`.
Services may still be proposed upstream to `clan-community` as focused, reviewable changes.

## Services

- [k3s](services/k3s/README.md): k3s Kubernetes cluster
- [rke2](services/rke2/README.md): RKE2 Kubernetes cluster
- [netif](services/netif/README.md): inventory-owned, multi-instance host links and static routes rendered by IfState
- [remote-builder](services/remote-builder/README.md): a Nix remote builder
  served over `ssh-ng`, with pinned host keys for its clients (D65)
- [router](services/router/README.md): the edge of a LAN with one WAN: zones,
  NAT44, DHCPv4, router advertisements, a resolver per zone (`specs/gateway.md`)
- [modes](services/modes/README.md): network modes per machine (`specs/netif.md` N24)
- [edge](services/edge/README.md): public addresses on entry machines, spread
  over the nodes of a cluster with the client's address kept
  (`specs/tailnet-services.md` §6)
- [floating-ip](services/floating-ip/README.md): moves a provider's
  floating address to a healthy entry (`specs/floating-ip.md`)
- [monitoring](services/monitoring/README.md): a metrics server and its
  targets, over the tailnet (`specs/host-services.md`)
- [headscale](services/headscale/README.md): the clan's tailnet, the one
  network between its machines: self-hosted Tailscale, its relays, and a
  policy made from the inventory (`specs/headscale.md`, `specs/tailnet.md`)
- [attic](services/attic/README.md): a Nix binary cache on the tailnet only,
  for CI and the fleet (`specs/attic.md`, D122)
- [mdmesh](services/mdmesh/README.md): an Android device manager for tests
  and demos, behind `ingress` (`specs/mdmesh.md`, D212)
- [odoo](services/odoo/README.md): Odoo, any number of instances, behind
  `ingress` with CrowdSec (`specs/odoo.md`, D316)
- [host-tuning](services/host-tuning/README.md): sysctls, IRQs, governor
  and per-link tuning per machine (`specs/host-tuning.md`, D101)
- [kube-cluster](lib/kube-cluster/README.md): private distro-neutral implementation shared by k3s and RKE2

[SPEC.md](SPEC.md) is the index of the specification. The promises the
services make are one file, [the data plane contract](specs/data-plane-contract.md):
each promise is a clause with its status today and its proof. The current
design of each area is one file under `specs/`; history is in
git (git commit `07b4427` holds the old files). `documentation/` (the MkDocs site and the deck) is the
human record; edit both together.

The machines of a clan reach each other over its tailnet (`headscale`,
D300). Cilium routes pods natively over it, without a tunnel of its own.
Static host networking is rendered by IfState 2.5.x through `netif` and
reconciles without a reboot.

Breaking renames and renderer changes ship without migration shims — there are no external
consumers or deployments. Round 13's scope remains: everything else in-cluster is a documented
day-2 GitOps pattern, never clan-rendered; member-facing private DNS is wholly day-2.

## Usage

Add this repository as a flake input and follow its `clan-core`, the revision
its VM suites run against:

```nix
{
  inputs = {
    clanServices.url = "github:external-systems/clanServices";
    clan-core.follows = "clanServices/clan-core";
  };
}
```

`clan-core` is pinned to one exact revision in `flake.nix`, and moves only by
an edit there.

The locked transitive `external-systems/pkgs` input (named `org-pkgs`) supplies nixpkgs,
flake-parts, runtime packages, overlays, and airgap artifacts; consumers do
not need to declare it. Its overlays are re-exported unchanged as
`clanServices.overlays` (`default`, `kubernetes`, `ifstate`, ...). To use a different
artifact repository, or to share one with your own flake, declare it and set
`clanServices.inputs.org-pkgs.follows = "org-pkgs";`.

Instantiate a service in the clan inventory (a whole fleet, worked
through: [Your first fleet](documentation/docs/guides/first-fleet.md)):

```nix
clan.inventory.instances.<instance-name> = {
  module.name = "rke2";
  module.input = "clanServices";
  roles.<role>.machines.<machine-name> = { };
};
```

Run `clan vars generate <machine>` after adding a machine to an instance.

## Development

Each service lives under `services/<name>/` with its module, flake-parts registration, README, and tests. Shared cluster behavior lives under `lib/kube-cluster/`. Service directories are auto-discovered; there is no central registration list.

Needs Nix and devenv. The shell (`devenv allow` once per checkout) has the
org scripts:

```bash
fmt                      # treefmt: alejandra + org linters
check                    # nix flake check: static gates, eval tests, docs
docs-build               # static docs to ./result-docs; open index.html from disk
devenv up                # live docs on :8981 and slides on :8982
vm-test --list           # every VM suite (specs/testing.md counts them)
vm-test --check <suite>  # evaluates and fits the caps; boots nothing
vm-test <suite> --remote --quiet  # one suite on the remote builder; prints the summary
vm-test --summary <suite>  # the last run's summary (subtests, failures)
vm-test --all --remote --rebuild --quiet  # every suite, side by side, fresh
```

`checks` is static-only (eval tests, coverage, formatting, lock sync, docs),
so a full `nix flake check` is safe and required. VM suites live under
`legacyPackages.x86_64-linux.vmTests.<suite>`, never in `checks` or CI. They
boot whole clusters, so they run on the remote builder (euc-hel-0): `--all`
runs as many side by side as fit the `vmTests.parallel` budget, largest
first, and reruns a suite that failed under load alone (`PASS(!)` when it
then passes); `--serial` runs one at a time. A `CACHED` result booted
nothing; `--rebuild` boots it again. Each suite's log, summary and result
land in `.vm-tests/<suite>/`. The pinned
artifact flake supplies distro runtimes, IfState, the committed Cilium
manifest, per-system Cilium/CoreDNS airgap images, and test fixtures.
