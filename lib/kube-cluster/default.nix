{lib}: let
  # Stable cluster-id derivation (§6.2): sha256(instanceName), first 8 hex
  # chars as a 32-bit int, mod 127, +1 → 1–127. Pure Nix, no IFD.
  # Collisions between two instances' resolved ids are an eval error
  # (fleet-wide check, fleet-checks.nix); explicit cilium.id pins escape it.
  hashCiliumId = instanceName: 1 + lib.mod (lib.fromHexString (lib.substring 0 8 (builtins.hashString "sha256" instanceName))) 127;

  # The resolved cilium id: explicit cilium.id wins; null → hashed default.
  resolveCiliumId = {
    instanceName,
    settings,
  }:
    if settings.cilium.id != null
    then settings.cilium.id
    else hashCiliumId instanceName;

  clusterInterface = import ./cluster-interface.nix;
  nodeInterface = import ./node-interface.nix;

  cidrLib = import ./cidr.nix {inherit lib;};
  bgp = import ./bgp.nix {inherit lib;};
  transport = import ./transport.nix {inherit lib;};
  tailnet = import ./tailnet.nix {inherit lib;};
  devices = import ./devices.nix {inherit lib;};
  hostServices = import ./host-services.nix {inherit lib;};
  mesh = import ./mesh.nix {inherit lib;};
  cilium = import ./cilium.nix {inherit lib cidrLib;};
  assertFns = import ./assertions.nix {inherit lib hashCiliumId;};
  bundle = import ./bundle.nix {inherit lib;};
  bootstrap = import ./bootstrap.nix {inherit lib;};
  haproxy = import ./haproxy.nix {inherit lib;};
  firewall = import ./firewall.nix {inherit lib;};
  nixos = import ./nixos.nix {inherit lib;};
  podBlocks = import ./pod-blocks.nix {inherit lib;};
  topolvm = import ./topolvm.nix {inherit lib;};
  vars = import ./vars.nix {inherit lib;};
  ingress = import ./ingress.nix {inherit lib;};
  developers = import ./developers.nix {inherit lib;};
  fleetChecks = import ./fleet-checks.nix {inherit lib;};

  # §6.11 manifest labels: on every clan-rendered object, never in
  # selectors. bundle.nix adds clan.lol/config-hash per object at the end
  # of the render.
  mkManifestLabels = {
    instanceName,
    component ? "bootstrap",
  }: {
    "app.kubernetes.io/managed-by" = "clan";
    "clan.lol/kube-cluster" = "core-component";
    "clan.lol/cluster" = instanceName;
    "clan.lol/component" = component;
  };

  # Resolve the full pool set for a cluster (D8): the declared pools
  # plus extraPools, pre-resolved additions (the fabric pool, D10 — see
  # resolveDataPlane). Returns an attrset: pool name -> { blocks, public,
  # serviceSelector }.
  resolvePools = {
    settings,
    extraPools ? {},
  }:
    lib.mapAttrs (name: pool: {
      inherit (pool) blocks;
      public = pool.public or false;
      # DP-K21: a Service draws from a pool by naming it
      serviceSelector."clan.lol/pool" = name;
    }) (settings.pools // extraPools);

  # The data plane in one resolution seam (D9/D10/D19/D49/D55): shared by
  # both distro services and the eval tests so the bundle, the assertions,
  # and the export all see the same facts. The host routing stack is owned
  # by routed-fabric (D19) — this seam renders ONLY the Cilium-side BGP v2
  # resources and publishes the facts routed-fabric consumes.
  #
  # members: [ { machineName, ... } ] (the cluster's member machines with
  # known addresses). Returns:
  #   asns              — { cilium } (deterministic private 32-bit, or
  #                       pinned); the node side is the fabric's ASN
  #   fabricPool        — the fabric pool attrset (D10, always rendered)
  #   privatePool       — the pool of the tailnet's people (D302), or null
  #   effectivePools    — settings.pools + the fabric pool + privatePool
  #   sharedBgpPoolNames
  #   bgpBundle         — mkBundle's bgp param (the plane is always on)
  #   exportFacts       — the kube_cluster export's bgp/fabric subtrees
  resolveDataPlane = {
    instanceName,
    settings,
    ciliumId,
    members,
    hostAsns ? {},
  }: let
    asns = bgp.resolveBgpAsns {inherit instanceName settings;};
    fabricPool = bgp.mkFabricPool {inherit instanceName ciliumId settings;};
    privatePool =
      if settings.privatePool.enable
      then bgp.mkPrivatePool {inherit ciliumId settings;}
      else null;
    derivedPools = lib.listToAttrs (map (pool: lib.nameValuePair pool.name pool) ([fabricPool] ++ lib.optional (privatePool != null) privatePool));
    effectivePools = settings.pools // derivedPools;
    sharedBgpPools = lib.filterAttrs (_: p: p.delivery == "shared-bgp") effectivePools;
    nodeBgpPools = lib.filterAttrs (_: p: p.delivery == "node-bgp") effectivePools;
    sharedBgpPoolNames = builtins.attrNames sharedBgpPools;
    nodeBgpPoolOwners = lib.mapAttrs (_: pool: pool.owner) nodeBgpPools;
  in {
    inherit
      asns
      fabricPool
      privatePool
      derivedPools
      effectivePools
      sharedBgpPoolNames
      ;

    bgpBundle = {
      inherit
        asns
        hostAsns
        sharedBgpPoolNames
        nodeBgpPoolOwners
        ;
      members = map (m: m.machineName) members;
    };

    exportFacts = {
      bgp.ciliumAsn = asns.cilium;
      fabric = {
        ipv4Block = builtins.elemAt fabricPool.blocks 0;
        ipv6Block = builtins.elemAt fabricPool.blocks 1;
      };
    };
  };
in {
  inherit
    hashCiliumId
    resolveCiliumId
    resolveDataPlane
    ;

  # BGP v2 / local-router derivation helpers (D9/D10).
  inherit bgp;

  # The generic node_transport consumer (D58) and the ClusterMesh
  # placement/exposure resolution (D60).
  inherit transport tailnet mesh;
  # specs/site.md §4.2: the pod blocks a node of an `hcloud` site writes
  # itself (D148).
  inherit podBlocks;
  # specs/ingress.md §10.2: what an `ingress` instance on this cluster needs.
  inherit ingress;
  # D301: people who work on the apps, and not on the cluster.
  inherit developers;
  # specs/topolvm.md: TopoLVM's options, lvmd config, checks and objects.
  inherit topolvm;
  # SPEC.md D71: the Cilium devices beyond the transport, rendered from facts.
  inherit devices;
  # specs/host-services.md: the `host_service` exports of one cluster.
  inherit hostServices;

  interfaces = {
    cluster = clusterInterface;
    node = nodeInterface;
  };

  render = {
    inherit (cilium) mkCiliumValues resolveCidrs;
    inherit
      (bundle)
      mkBundle
      mkGuardPolicies
      guardPolicyObject
      guardCopy
      ciliumDrift
      mutatedFields
      mkLBService
      normalizeDoc
      ;
    inherit (haproxy) mkHaproxyConfig;
    firewallMatrix = firewall.matrix;
    renderFirewallMatrix = firewall.renderMatrix;
    inherit (firewall) hostPolicy;
    inherit mkManifestLabels resolvePools;
  };

  assertions = {
    inherit (assertFns) mkClusterAssertions mkClusterWarnings mkPoolAssertions mkBgpAsnAssertions;
  };

  # The distro flags an operator may set (DP-K12).
  flags = import ./flags.nix;

  # Bootstrap-apply oneshot fragment (D40, the clusterInit server) + the
  # guards keeper (DP-K10, every server) + the ClusterMesh secrets-apply
  # oneshot (D60) + the image digest-alias oneshot (offline digest-pinned
  # references, D26/D40 airgap).
  inherit (bootstrap) mkBootstrapApply mkGuardsKeeper mkHubblePeers mkShutdownLeftovers mkClustermeshSecretsApply mkHubbleSecretsApply mkTopolvmSecretsApply mkImageDigestAliases;

  # What the servers do for workers outside the inventory.
  elastic = import ./elastic.nix {};

  # Vars generators (bare generator attrsets — the distro service merges
  # them into clan.core.vars.generators, gated by role as documented in
  # vars.nix).
  inherit vars;

  # NixOS fragment builders (PKI sync).
  inherit nixos;

  # Fleet-wide assertions (§6.2): mkFleetChecks computes the clan.checks
  # attrset from the kube_cluster exports; fleetChecksModule is a
  # clan-class module wiring them into a clan evaluation
  # (`clan.imports = [ kube.fleetChecksModule ]`). clustersOf is the shared
  # export-tree helper (also used by the distro services for ClusterMesh
  # peer resolution, D60).
  inherit (fleetChecks) mkFleetChecks fleetChecksModule clustersOf;
}
