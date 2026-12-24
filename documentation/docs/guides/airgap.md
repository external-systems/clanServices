# Airgap operation

Airgap-ready is the tested default: every artifact a cluster needs is pinned
and local at boot.

## How it works

The artifact flake (`external-systems/pkgs`) is the only packaging input,
limited to the two contracts (D44):

- **Distro runtimes** — RKE2/k3s source-built at release tags, the last
  three Kubernetes minors each (D34).
- **Cilium** — the pinned chart plus its committed inflated base manifest,
  rendered with the canonical fleet profile at **update time** and committed
  as source next to the version pins (D26), plus the Cilium image airgap
  set.
- **CoreDNS and IfState** — the uniform DNS image and host-networking package
  overlay. Cilium and CoreDNS images have matching amd64/arm64 outputs for
  x86_64-linux and aarch64-linux (D62).
- **TopoLVM**, for a cluster that turns it on — the committed manifest
  variants, its one image, the `lvmd` package for the host, and the
  snapshot controller with its image (k3s).
- **Test fixtures** — go-httpbin, pinned and airgap-carried.

Consumers read committed files and published per-system outputs, so
clanServices evaluation never fetches and never uses import-from-derivation.
The artifact flake checks that each committed Cilium manifest equals a
fresh render and that the Cilium airgap set holds its images. The pinned
versions are in the versions table of
[Verified upstream facts](../reference/upstream-facts.md).

Day-2 software — Envoy Gateway, cert-manager, Flux, external-dns, Sealed
Secrets, CCMs — is **not** in the artifact flake. Pin and carry it in your
own GitOps repos and registries if you run airgapped.

## Operating airgapped

- Boot with the defaults: the distro runtime images and the artifact
  flake's digest-pinned Cilium image tarballs.
- `packages.images` replaces that set as a whole. A partial override is
  not a supported shape.
- Secrets work the same as online: clan vars for the bootstrap plane only.
  Sealed Secrets (with the offline public sealing cert) is a day-2 install
  you operate yourself. See [Secrets](secrets.md).

## Test fixtures

Airgap extends to the test rigs: go-httpbin is the one standard HTTP
workload, pinned and airgap-carried as a test-fixture artifact — never
third-party images.
