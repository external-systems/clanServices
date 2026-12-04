# Network diagrams

How fleet network diagrams get their data: the `clan.networkFacts`
interface (D57, schemaVersion 1), with fabric topology facts in the
`leaf`/`spine` role names. Anything that draws diagrams, `nix-topology`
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
  exports — `netif` writes underlay/link facts, `routed-fabric` writes
  fabric facts, the distro services write k8s cluster facts. Wrappers and
  consumers only read; they never define or override the values. This
  complements the exports system; there is no second source of truth.
- **Complete build-time-declared topology and policy.** Node identity;
  `netif` links/interfaces/networks/addresses/gateways/routes/policy
  routes/MTU/DNS/firewall trust; fabric leaf/spine/access/border, stable
  loopbacks, per-adjacency WireGuard links, transfer prefixes, MTU,
  public endpoints, AllowedIPs, ASNs, upstreams, FRR prefix policy, and
  NAT/source-return intent; and k8s cluster identity, node membership,
  distros, CIDRs, pools, Node-IPAM facts, and API/mirror
  endpoints — as independent underlay, fabric, ClusterMesh, and
  control-domain graph facts. Member-facing private DNS is never rendered
  (day-2), so no private DNS facts exist.
- **Non-secret.** No private keys, certificates, tokens, kubeconfigs, or
  other secrets ever appear.
- **Declared configuration, not runtime state.** Dynamic DHCP/RA addresses,
  BGP-learned routes, live handshakes, reachability, and failures are not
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
(`lib/kube-cluster/network-facts.nix`) and netif, routed-fabric, the
gateway services and the cluster services write them; the guard tables
read `fabricInside` from them. No consumer wrapper and no diagram ships
in this repo. A VM suite that builds a diagram from the facts is planned.
