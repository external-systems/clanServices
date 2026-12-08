# Kubernetes cluster clanServices

[![ci](https://img.shields.io/github/actions/workflow/status/external-systems/clanServices/ci.yml?branch=main&label=ci&logo=github)](https://github.com/external-systems/clanServices/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/external-systems/clanServices?label=release&color=d97757)](https://github.com/external-systems/clanServices/releases/latest)
[![docs](https://img.shields.io/website?url=https%3A%2F%2Fclanservices.external.systems%2F&label=docs&up_message=online&down_message=offline)](https://clanservices.external.systems/)
[![license](https://img.shields.io/github/license/external-systems/clanServices)](https://github.com/external-systems/clanServices/blob/main/LICENSE)
[![built with Nix](https://img.shields.io/badge/built_with-Nix-5277C3?logo=nixos&logoColor=white)](https://nixos.org)

You declare machines and cluster instances in one `inventory.nix`. You get
working, secure, interconnected Kubernetes clusters — rke2, k3s, or upstream
kubeadm — whose **bootstrap** and **data plane** are a verifiable contract.
Everything else in-cluster — ingress, certificates, storage, the GitOps
controller itself — is a documented day-2 pattern your GitOps repos own,
never something clan renders.

## The two contracts

- **Bootstrap contract — the cluster exists and is reachable.** Distro
  install/join for rke2, k3s, and (reserved) kubeadm `kubernetes`; cluster
  PKI with documented rotation runbooks; per-node HAProxy kubeapi HA with the
  join URL pointed at it; and one kubenix-rendered bootstrap bundle applied
  at boot, on each deploy that changes it and every 5 minutes, via server-side apply on
  the first server. Every namespace enforces Pod Security `baseline`;
  the RKE2 CIS profile is opt-in. A read-only kubeconfig for AI agents
  is planned (D38).
- **Data-plane contract — packets flow correctly.** Cilium-only networking
  (kube-proxy replacement, multi-pool pod IPAM, native routing only,
  D72), LB-IPAM pools for every LoadBalancer address (no Node IPAM), pools
  with BGP v2 and per-node FRR/Zebra, and a private routed fabric on by
  default (`routed-fabric` with `leaf`/`spine` topology and generic
  `node_transport` exports). IfState reconciles the static host network
  live. ClusterMesh supports selective peers and explicit exposure
  profiles, with one host WireGuard interface per fabric adjacency,
  in-cluster CoreDNS (`cluster.local` only; member DNS is day-2), and
  routed fleet access for Kubernetes and ordinary machines.

## Day 2 is yours

Clan never installs a GitOps controller. Every cluster is standalone.
Cilium, its BGP and LB-IPAM objects and the guards stay Nix-owned for the
cluster's whole life: the first server applies them and repairs drift
every 5 minutes (D43). Your GitOps owns everything else: Envoy Gateway,
cert-manager, external-dns, Sealed Secrets, storage, CSI drivers. The
recipes are in the [Day-2 GitOps guide](guides/day-2-gitops.md).

New here? [Your first fleet](guides/first-fleet.md) walks through one
inventory end to end, and [Troubleshooting](reference/troubleshooting.md)
is keyed by the messages the services print.

## What you also get

- **Secure by default.** Dual-stack everywhere, host WireGuard transport,
  secrets only through clan vars on the bootstrap plane — never in the Nix
  store.
- **Airgap-capable.** An artifact flake pins the distro runtimes (last three
  Kubernetes minors each), the Cilium chart with its committed inflated base
  manifest, and the test fixtures. Everything is local at boot.

## For engineers

The engineering version — thin distro services over a shared library, the
bootstrap bundle and its one writer, the transport profiles and the
FRR/native fabric, and the artifact flake — is in
[Architecture → Overview](architecture/overview.md). The decisions a
human must know are on the [Decisions](decisions/index.md) page. The
agent-facing contract is
[`specs/data-plane-contract.md`](https://github.com/external-systems/clanServices/blob/main/specs/data-plane-contract.md);
[SPEC.md](https://github.com/external-systems/clanServices/blob/main/SPEC.md)
in the repo root is its index.
