# Fleet-wide (inventory-wide) assertions (SPEC §6.2, D16/D33), computed
# from the kube_cluster exports — the one place cross-service checks can
# live, since a service's perInstance/perMachine only sees its own
# instances. mkFleetChecks maps the exports tree to a clan.checks-style
# attrset; fleetChecksModule wires it into a clan evaluation as a
# clan-class module (`clan.imports = [ kube.fleetChecksModule ]` — or
# `imports = [ ... ]` in a clanLib.clan call). Scope keys are only ever
# read through clanLib.parseScope, never hand-parsed.
#
# Every check names the offending instances/machines in its message.
{lib}: let
  cidr = import ./cidr.nix {inherit lib;};

  # Unique cluster entries keyed "service:instance", from the exports
  # tree. Every member machine of a cluster publishes the same
  # kube_cluster facts (per-member scopes), so the first scope's value
  # carries the cluster-level fields.
  clustersOf = clanLib: exports: let
    scoped = lib.filterAttrs (_: v: v.kube_cluster or null != null) exports;
    parsed =
      lib.mapAttrsToList (
        scope: value: let
          s = clanLib.parseScope scope;
        in {
          inherit (s) serviceName instanceName machineName;
          key = "${s.serviceName}:${s.instanceName}";
          cluster = value.kube_cluster;
        }
      )
      scoped;
  in
    lib.foldl' (
      acc: entry:
        if acc ? ${entry.key}
        then
          acc
          // {
            ${entry.key} =
              acc.${entry.key}
              // {
                machines = acc.${entry.key}.machines ++ [entry.machineName];
              };
          }
        else
          acc
          // {
            ${entry.key} = {
              inherit (entry) serviceName instanceName;
              machines = [entry.machineName];
              inherit (entry) cluster;
            };
          }
    ) {}
    parsed;

  # Pairwise combinations of a list.
  pairs = xs:
    if builtins.length xs < 2
    then []
    else
      lib.concatMap (
        i:
          map (j: {
            fst = builtins.elemAt xs i;
            snd = builtins.elemAt xs j;
          }) (lib.range (i + 1) (builtins.length xs - 1))
      ) (lib.range 0 (builtins.length xs - 2));

  # D54: the mesh group of a cluster is the fabric instance it consumes:
  # the clusters of one fabric mesh (fully, or by selective peers).
  # A cluster on a site (specs/site.md) is a group of its own: a site
  # holds one cluster, and nothing meshes two sites yet.
  fabricOf = c: let
    network = c.cluster.network or {};
  in
    if (network.fabric or null) != null
    then network.fabric
    else if (network.site or null) != null
    then "site:${network.site}"
    else "";

  # The peering edge view used by the symmetry check: an explicit peer
  # list names edges; null = full peering with every cluster of the
  # fabric.
  peerEdge = a: b:
    if (a.cluster.mesh.peers or null) == null
    then true
    else lib.elem b.cluster.name (a.cluster.mesh.peers or []);
in rec {
  inherit clustersOf;

  mkFleetChecks = clanLib: exports: let
    clusters = lib.attrValues (clustersOf clanLib exports);

    # DP-E1, DP-E2: every export this flake's services write has one
    # schema version, and a fleet that mixes versions (machines built
    # from two revisions of the services) does not evaluate.
    schemaVersions = {
      kube_cluster = 1;
      node_transport = 1;
      netif = 1;
      router = 1;
      fabric_origin = 1;
      edge = 1;
      floating_ip = 1;
      site_gateway = 1;
      host_service = 1;
      ingress = 1;
    };
    wrongVersions = lib.concatLists (
      lib.mapAttrsToList (
        scope: value:
          lib.concatLists (
            lib.mapAttrsToList (
              kind: fabricVersion: let
                found = (value.${kind} or {}).schemaVersion or null;
                # a machine of a site exports version 2, with `site`
                # set; a routed-fabric member version 1, without
                # (specs/site.md §4.1)
                wanted =
                  if kind == "node_transport" && ((value.${kind} or {}).site or null) != null
                  then 2
                  else fabricVersion;
              in
                # R27: an export without a version is wrong too
                lib.optional (builtins.isAttrs (value.${kind} or null) && found != wanted) "${scope}: ${kind} has schema version ${
                  if found == null
                  then "none"
                  else toString found
                }, this revision reads ${toString wanted}"
            )
            schemaVersions
          )
      ) (clanLib.selectExports (_: true) exports)
    );

    # specs/edge-ecmp.md §9.1, DP-K21: an entry address has one owner
    # in the fleet (two edge instances must not hold overlapping
    # entries).
    edgeEntries = lib.unique (
      lib.concatLists (
        lib.mapAttrsToList (
          scope: value:
            lib.concatLists (
              lib.mapAttrsToList (name: entry:
                map (address: {
                  instance = (clanLib.parseScope scope).instanceName;
                  inherit name address;
                })
                entry.addresses)
              # a cluster on the tailnet declares its addresses in its pools
              (lib.optionalAttrs ((value.edge.cluster or null) == null) ((value.edge or {}).entries or {}))
            )
        ) (clanLib.selectExports (_: true) exports)
      )
    );
    edgeOverlaps = lib.filter (p: p.fst.instance != p.snd.instance && cidr.overlap p.fst.address p.snd.address) (pairs edgeEntries);

    # R16 (DP-K21, specs/edge-ecmp.md §10): an entry and the public pool
    # of its backends' cluster are one address space, declared twice.
    # Every entry prefix lies in a public pool block of a cluster with a
    # backend of the instance (else no backend announces it); every
    # public pool block lies in an entry of an edge instance with a
    # backend in that cluster (else its Services get addresses nobody
    # reaches).
    edgeBackends = lib.foldl' (acc: item: acc // {${item.instance} = lib.unique ((acc.${item.instance} or []) ++ [item.machine]);}) {} (
      lib.concatLists (
        lib.mapAttrsToList (
          scope: value: let
            s = clanLib.parseScope scope;
          in
            # the entry kind `local` has no backend role: the border
            # that holds an entry serves it with its own pods (D172)
            lib.optional ((value.edge.ciliumLinks or []) != [] || ((value.edge.kind or "ecmp") == "local" && (value.edge.border or false))) {
              instance = s.instanceName;
              machine = s.machineName;
            }
        ) (lib.filterAttrs (_: value: (value.edge or null) != null) (clanLib.selectExports (_: true) exports))
      )
    );
    entriesOf = instance: lib.unique (map (entry: entry.address) (builtins.filter (entry: entry.instance == instance) edgeEntries));
    publicBlocks = c: lib.concatLists (lib.mapAttrsToList (_: pool: lib.optionals (pool.public or false) (pool.blocks or [])) (c.cluster.pools or {}));
    clustersOfEdge = instance: builtins.filter (c: lib.any (machine: lib.elem machine c.machines) (edgeBackends.${instance} or [])) clusters;
    edgeInstances = lib.unique (map (entry: entry.instance) edgeEntries);
    entryWithoutPool =
      lib.concatMap (
        instance: let
          blocks = lib.concatMap publicBlocks (clustersOfEdge instance);
        in
          map (address: "edge/${instance} entry ${address} lies in no public pool of a cluster of its backends") (
            builtins.filter (address: !(lib.any (block: cidr.contains block address) blocks)) (entriesOf instance)
          )
      )
      edgeInstances;
    # A cluster on the tailnet declares its addresses once, in the pool,
    # and an entry names the cluster (specs/tailnet-services.md §6).
    clustersWithEntry = builtins.filter (name: name != null) (map (value: value.edge.cluster or null) (lib.attrValues (clanLib.selectExports (_: true) exports)));
    poolWithoutEntry =
      lib.concatMap (
        c: let
          entries = lib.concatMap entriesOf (builtins.filter (instance: lib.elem c (clustersOfEdge instance)) edgeInstances);
        in
          map (block: "${c.serviceName}/${c.instanceName} public pool block ${block} lies in no entry of an edge instance with a backend in the cluster") (
            builtins.filter (block: !(lib.any (address: cidr.contains address block) entries)) (publicBlocks c)
          )
      )
      (builtins.filter (c: !(lib.elem c.instanceName clustersWithEntry)) clusters);

    # specs/site.md §7, "One cluster per site" (D106)
    bySite = lib.groupBy (c: c.cluster.network.site) (builtins.filter (c: (c.cluster.network.site or null) != null) clusters);
    crowdedSites = lib.filterAttrs (_: cs: builtins.length cs > 1) bySite;

    # 1. Duplicate cluster names across instances/services (the cluster
    # name = instance name must be fleet-unique, §6.2).
    byName = lib.groupBy (c: c.cluster.name) clusters;
    duplicateNames = lib.filterAttrs (_: cs: builtins.length cs > 1) byName;

    # 2. Resolved cilium id collisions (hashed defaults make these
    # possible; the escape is an explicit cilium.id pin).
    byId = lib.groupBy (c: toString c.cluster.ciliumId) clusters;
    duplicateIds = lib.filterAttrs (_: cs: builtins.length cs > 1) byId;

    # 3. Same fabric ⇒ pairwise non-overlapping pod AND service CIDRs
    # (D33: the clusters of one fabric share a routed trust domain).
    byGroup = lib.groupBy fabricOf clusters;
    cidrOverlaps = lib.concatMap (
      groupClusters:
        lib.filter (
          p: let
            a = p.fst.cluster.network;
            b = p.snd.cluster.network;
            overlapPair = x: y: x != null && y != null && cidr.overlap x y;
          in
            overlapPair a.podCIDRv4 b.podCIDRv4
            || overlapPair a.podCIDRv6 b.podCIDRv6
            || overlapPair a.serviceCIDRv4 b.serviceCIDRv4
            || overlapPair a.serviceCIDRv6 b.serviceCIDRv6
        ) (pairs groupClusters)
    ) (lib.attrValues byGroup);

    # D302: one tailnet carries every cluster's private pool, pods and
    # Services, so a private block is nobody else's.
    privateOf = c: (c.cluster.pools.private or {delivery = null;});
    privateBlocks = c: lib.optionals ((privateOf c).delivery or null == "tailnet") (privateOf c).blocks;
    allBlocks = c: let
      n = c.cluster.network;
    in
      builtins.filter (block: block != null) [n.podCIDRv4 n.podCIDRv6 n.serviceCIDRv4 n.serviceCIDRv6]
      ++ lib.concatMap (pool: pool.blocks or []) (lib.attrValues (c.cluster.pools or {}));
    meets = xs: ys: lib.any (x: lib.any (cidr.overlap x) ys) xs;
    privateOverlaps = lib.filter (p: meets (privateBlocks p.fst) (allBlocks p.snd) || meets (privateBlocks p.snd) (allBlocks p.fst)) (pairs clusters);

    # 4. Node-in-two-clusters (D16), INCLUDING across distro services:
    # a machine exporting kube_cluster under two cluster keys.
    machineClusters =
      lib.foldl' (
        acc: c:
          lib.foldl' (
            acc2: m:
              acc2
              // {
                ${m} = (acc2.${m} or []) ++ ["${c.serviceName}/${c.instanceName}"];
              }
          )
          acc
          c.machines
      ) {}
      clusters;
    doubleClaimed = lib.filterAttrs (_: ks: builtins.length (lib.unique ks) > 1) machineClusters;

    # 5. BGP ASN collisions (D9): the hashed per-cluster Cilium-side
    # ASNs must be unique fleet-wide (the escape hatch is the
    # bgp.ciliumASN pin): a collision breaks AS_PATH loop detection
    # between two clusters. The node ASNs are the fabric's, unique per
    # fabric. Defensive `or null` keeps hand-built export trees (tests)
    # evaluable.
    asnClaims =
      map (c: {
        asn = c.cluster.bgp.ciliumAsn or null;
        who = "${c.serviceName}/${c.instanceName} (cilium)";
      })
      clusters;
    byAsn = lib.groupBy (x: toString x.asn) (builtins.filter (x: x.asn != null) asnClaims);
    duplicateAsns = lib.filterAttrs (_: xs: builtins.length (lib.unique (map (x: x.who) xs)) > 1) byAsn;

    # 6. ClusterMesh group uniformity (D60): identical
    # maxConnectedClusters and native-routing CIDRs (D49: a peer's pods
    # lie in the native ranges, so they are never masqueraded toward
    # each other) across the clusters of one fabric.
    uniform = c: {
      maxConnectedClusters = c.mesh.maxConnectedClusters or 255;
      nativeRoutingCIDRv4 = c.network.nativeRoutingCIDRv4 or "10.0.0.0/8";
      nativeRoutingCIDRv6 = c.network.nativeRoutingCIDRv6 or "fd10::/16";
    };
    groupUniformity = lib.concatMap (
      groupClusters:
        lib.filter (
          p: uniform p.fst.cluster != uniform p.snd.cluster
        ) (pairs groupClusters)
    ) (lib.attrValues byGroup);

    # 7. Selective ClusterMesh peers (D54/D60): explicit peers must
    # resolve to clusters of the same fabric and be symmetric (A↔B). Full
    # peering (null) covers every cluster of the fabric, so an explicit
    # edge toward a full-peering cluster is consistent iff the reverse
    # holds.
    peerProblems =
      lib.concatMap (
        c: let
          explicit = c.cluster.mesh.peers or null;
          peers' =
            if explicit == null
            then []
            else explicit;
          group = fabricOf c;
          groupClusters =
            lib.filter (
              o: o.cluster.name != c.cluster.name && fabricOf o == group
            )
            clusters;
          knownNames = map (o: o.cluster.name) clusters;
          unknown = lib.filter (n: !(lib.elem n knownNames)) peers';
          wrongGroup =
            lib.filter (
              n: !(lib.elem n (map (o: o.cluster.name) groupClusters)) && lib.elem n knownNames
            )
            peers';
          # only a cluster this one names must name it back (A and C may
          # each name B alone)
          asymmetric = lib.filter (o: lib.elem o.cluster.name peers' && !(peerEdge o {cluster.name = c.cluster.name;})) groupClusters;
        in
          lib.optionals (explicit != null) (
            map (n: {
              cluster = "${c.serviceName}/${c.instanceName}";
              problem = "unknown peer '${n}' (no kube_cluster export with that name)";
            })
            unknown
            ++ map (n: {
              cluster = "${c.serviceName}/${c.instanceName}";
              problem = "peer '${n}' is not on fabric '${group}' (selective peers are same-trust-domain only, D54)";
            })
            wrongGroup
            ++ map (o: {
              cluster = "${c.serviceName}/${c.instanceName}";
              problem = "selective peer '${o.cluster.name}' does not peer back (symmetric selective peers, D54/D60)";
            })
            asymmetric
          )
      )
      clusters;

    # 8. Pinned internal ClusterMesh IPv4 VIP collisions (D60): every
    # cluster's offset-79 VIP must be fleet-unique (explicit fabric block
    # overrides can collide across clusters).
    vipClaims =
      lib.concatMap (
        c: let
          e = c.cluster.mesh.exposure or {};
        in
          lib.optionals (e.vip4 or null != null) [
            {
              vip = e.vip4;
              cluster = "${c.serviceName}/${c.instanceName}";
            }
          ]
      )
      clusters;
    byVip = lib.groupBy (x: x.vip) vipClaims;
    vipCollisions =
      lib.filterAttrs (
        _: xs: builtins.length (lib.unique (map (x: x.cluster) xs)) > 1
      )
      byVip;
  in {
    fleet-schema-versions = {
      assertion = wrongVersions == [];
      message = "clanServices fleet check: exports of another schema version (DP-E2): ${lib.concatStringsSep "; " wrongVersions}. Every machine of the fleet must be built from one revision of the services";
    };

    edge-entry-one-owner = {
      assertion = edgeOverlaps == [];
      message = "clanServices fleet check: an entry address has two owners (DP-K21): ${
        lib.concatMapStringsSep "; " (p: "${p.fst.instance}/${p.fst.name} ${p.fst.address} and ${p.snd.instance}/${p.snd.name} ${p.snd.address}") edgeOverlaps
      }";
    };

    edge-entry-public-pool = {
      assertion = entryWithoutPool ++ poolWithoutEntry == [];
      message = "clanServices fleet check: an edge entry and a public pool disagree (R16; specs/edge-ecmp.md §10): ${lib.concatStringsSep "; " (entryWithoutPool ++ poolWithoutEntry)}. Declare each public block once as an entry and once as a public pool of the backends' cluster";
    };

    kube-cluster-unique-names = {
      assertion = duplicateNames == {};
      message = "kube-cluster fleet check: duplicate cluster names (cluster name = instance name must be fleet-unique): ${
        lib.concatStringsSep "; " (
          lib.mapAttrsToList (
            name: cs: "'${name}' claimed by ${lib.concatMapStringsSep ", " (c: "${c.serviceName}/${c.instanceName}") cs}"
          )
          duplicateNames
        )
      }";
    };

    kube-cluster-one-cluster-per-site = {
      assertion = crowdedSites == {};
      message = "kube-cluster fleet check: a site holds one cluster (specs/site.md §7, D106): ${
        lib.concatStringsSep "; " (
          lib.mapAttrsToList (
            site: cs: "site '${site}' is named by ${lib.concatMapStringsSep ", " (c: "${c.serviceName}/${c.instanceName}") cs}"
          )
          crowdedSites
        )
      }";
    };

    kube-cluster-unique-cilium-ids = {
      assertion = duplicateIds == {};
      message = "kube-cluster fleet check: resolved cilium.id collision (pin cilium.id explicitly on all but one claimant): ${
        lib.concatStringsSep "; " (
          lib.mapAttrsToList (
            id: cs: "id ${id} claimed by ${lib.concatMapStringsSep ", " (c: "${c.serviceName}/${c.instanceName}") cs}"
          )
          duplicateIds
        )
      }";
    };

    kube-cluster-meshed-cidr-overlap = {
      assertion = cidrOverlaps == [];
      message = "kube-cluster fleet check: overlapping pod/service CIDRs between clusters of one fabric (D33): ${
        lib.concatMapStringsSep "; " (
          p: "${p.fst.serviceName}/${p.fst.instanceName} ~ ${p.snd.serviceName}/${p.snd.instanceName}"
        )
        cidrOverlaps
      }";
    };

    kube-cluster-private-pool-overlap = {
      assertion = privateOverlaps == [];
      message = "kube-cluster fleet check: a private pool overlaps a range of another cluster (D302; set privatePool.ipv4Block and ipv6Block, or pin cilium.id): ${
        lib.concatMapStringsSep "; " (p: "${p.fst.serviceName}/${p.fst.instanceName} ~ ${p.snd.serviceName}/${p.snd.instanceName}") privateOverlaps
      }";
    };

    kube-cluster-node-in-two-clusters = {
      assertion = doubleClaimed == {};
      message = "kube-cluster fleet check: one cluster per node (D16) — machines claimed by multiple clusters: ${
        lib.concatStringsSep "; " (
          lib.mapAttrsToList (
            machine: ks: "${machine} ← ${lib.concatStringsSep ", " (lib.unique ks)}"
          )
          doubleClaimed
        )
      }";
    };

    kube-cluster-unique-bgp-asns = {
      assertion = duplicateAsns == {};
      message = "kube-cluster fleet check: BGP ASN collision (D9 — pin bgp.ciliumASN on all but one cluster claimant): ${
        lib.concatStringsSep "; " (
          lib.mapAttrsToList (
            asn: xs: "ASN ${asn} claimed by ${lib.concatStringsSep ", " (lib.unique (map (x: x.who) xs))}"
          )
          duplicateAsns
        )
      }";
    };

    kube-cluster-mesh-group-uniformity = {
      assertion = groupUniformity == [];
      message = "kube-cluster fleet check: the clusters of one fabric must share maxConnectedClusters (D60) and network.nativeRoutingCIDRv4/v6 (D49): ${
        lib.concatMapStringsSep "; " (
          p: "${p.fst.serviceName}/${p.fst.instanceName} ~ ${p.snd.serviceName}/${p.snd.instanceName} (${
            builtins.toJSON {
              fst = uniform p.fst.cluster;
              snd = uniform p.snd.cluster;
            }
          })"
        )
        groupUniformity
      }";
    };

    kube-cluster-mesh-peers = {
      assertion = peerProblems == [];
      message = "kube-cluster fleet check: ClusterMesh peer problems (D54/D60): ${
        lib.concatMapStringsSep "; " (p: "${p.cluster}: ${p.problem}") peerProblems
      }";
    };

    kube-cluster-mesh-vip-collisions = {
      assertion = vipCollisions == {};
      message = "kube-cluster fleet check: pinned internal ClusterMesh VIP collision (offset 79, D60): ${
        lib.concatStringsSep "; " (
          lib.mapAttrsToList (
            k: xs: "${k} claimed by ${lib.concatMapStringsSep ", " (x: x.cluster) xs}"
          )
          vipCollisions
        )
      }";
    };
  };

  fleetChecksModule = {
    config,
    clanLib,
    ...
  }: {
    checks = mkFleetChecks clanLib config.exports;
  };
}
