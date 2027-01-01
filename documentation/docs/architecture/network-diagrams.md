# Network diagrams

How fleet network diagrams get their data: the `clan.networkFacts`
interface (D57, schemaVersion 1). Anything that draws diagrams, `nix-topology`
included, is **consumer-owned** and lives outside this flake.

## The seam: `clan.networkFacts`

ClanServices exposes a **dependency-free, versioned, JSON-serializable,
non-secret, per-node network-facts NixOS interface** at
`clan.networkFacts`. Option leaves carry defaults so deep evaluation never
breaks, and the current schema is version 1.

The contract:

- **Producer-owned, actually read-only.** Leaves use NixOS
  `readOnly = true`. The service owning each fact populates it from the
  **same resolved configuration** used for functional networking and
  exports — `netif` writes the node identity (its links are in the
  `netif` export and `clanServices.netif.links`), the distro services write k8s cluster facts. Wrappers and
  consumers only read; they never define or override the values. This
  complements the exports system; there is no second source of truth.
- **What is known at build time.** Node identity; which links are inside
  the cluster's network; what the machine forwards; and the cluster's
  identity, members, distro, CIDRs, pools and API endpoint. A tailnet
  address is known at run time only and is never in here.
- **Non-secret.** No private keys, certificates, tokens, kubeconfigs, or
  other secrets ever appear.
- **Declared configuration, not runtime state.** Dynamic DHCP/RA addresses,
  tailnet addresses, BGP-learned routes, reachability, and failures are not
  build-time certainties: the interface represents declared mode/intent and
  never invents values. The contract is 100% accurate for declared
  build-time configuration — nothing more.

## What clanServices does not do

ClanServices must **not** depend on `nix-topology`, import its modules, set
its `topology.*` options, render icons/SVGs, or own diagram packages.
Diagram generation is a consumer concern; this flake stops at the facts.

## The consumer-owned wrapper

A consumer that wants diagrams supplies its own wrapper:

- it adds the `nix-topology` input/overlay/flake module/NixOS module
  itself;
- it translates `clan.networkFacts` into `topology.*` settings;
- it may expose `packages.<diagram>` or `topology.<system>.config.output`
  from its own flake.

Nothing in that wrapper feeds back into functional networking — it is a
rendering of facts, one direction only.

## Status

**Built (D57, schemaVersion 1).** The options exist
(`lib/kube-cluster/network-facts.nix`) and netif, the router
and the cluster services write them; the guard tables
read `fabricInside` from them. No consumer wrapper and no diagram ships
in this repo. A VM suite that builds a diagram from the facts is planned.
