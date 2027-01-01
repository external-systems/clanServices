# Eval assertions (§6.12). mkClusterAssertions covers cluster shape;
# mkPoolAssertions covers the D8 pool model plus the D9/D10 BGP/fabric
# coupling; mkBgpAsnAssertions covers the D9 node-ASN/Cilium-ASN eBGP
# invariant.
{
  lib,
  hashCiliumId,
}: let
  cidr = import ./cidr.nix {inherit lib;};
  fabricLib = import ./fabric.nix {inherit lib;};
  bgpLib = import ./bgp.nix {inherit lib;};
  podMask = import ./pod-mask.nix;

  prefixLen = block: builtins.fromJSON (builtins.elemAt (lib.splitString "/" block) 1);
in {
  mkClusterAssertions = {
    instanceName,
    roleMembers,
    settings,
    # machine name -> the member's resolved node_transport facts (null:
    # the member has no export from network.fabric)
    transportFacts,
    # [ { name, settings } ] — the fully merged per-machine settings of
    # every cluster member, name = "<role>/<machine>" (for the parity
    # check across all machines of all roles).
    roleSettings ? [],
    # K-A8: the distro's own cluster-level options (rke2: `profile`),
    # checked for parity beside the shared ones
    extraClusterLevel ? [],
    # the resolved pod/service CIDRs (cilium.nix resolveCidrs), for the
    # overlap and prefix-length checks; null skips them
    resolvedCidrs ? null,
  }: let
    serverMembers = lib.filter (m: m.role == "server") roleMembers;
    serverCount = builtins.length serverMembers;

    # K6: a CIDR family pair is explicit as a whole or derived as a whole
    # (one explicit family would leave the other null).
    halfPair = a: b: (a == null) != (b == null);
    resolvedList = lib.optionals (resolvedCidrs != null) (
      lib.filter (c: c.cidr != null) [
        {
          name = "pod IPv4";
          cidr = resolvedCidrs.podCIDRv4;
        }
        {
          name = "pod IPv6";
          cidr = resolvedCidrs.podCIDRv6;
        }
        {
          name = "service IPv4";
          cidr = resolvedCidrs.serviceCIDRv4;
        }
        {
          name = "service IPv6";
          cidr = resolvedCidrs.serviceCIDRv6;
        }
      ]
    );
    cidrOverlaps =
      lib.concatMap (
        a:
          map (b: "${a.name} ${a.cidr} overlaps ${b.name} ${b.cidr}") (
            lib.filter (b: a.name < b.name && cidr.overlap a.cidr b.cidr) resolvedList
          )
      )
      resolvedList;
    # Cilium's pod pool hands every node one pod block (pod-mask.nix,
    # bundle.nix mkPodIPPoolResource maskSize), so the pod CIDRs must be
    # at least that large.
    podMaskViolations = lib.optionals (resolvedCidrs != null) (
      lib.optional (
        resolvedCidrs.podCIDRv4 != null && prefixLen resolvedCidrs.podCIDRv4 > podMask.ipv4
      ) "pod IPv4 ${resolvedCidrs.podCIDRv4} is smaller than the per-node /${toString podMask.ipv4}"
      ++ lib.optional (
        resolvedCidrs.podCIDRv6 != null && prefixLen resolvedCidrs.podCIDRv6 > podMask.ipv6
      ) "pod IPv6 ${resolvedCidrs.podCIDRv6} is smaller than the per-node /${toString podMask.ipv6}"
    );
    clusterInitMembers = lib.filter (m: m.settings.clusterInit) serverMembers;

    # The members' node addresses come from the fabric's node_transport
    # export (D72: the fabric is the only transport; manual addresses
    # were removed in round 67, D76). A member without an export has
    # none; the assertion below names it.
    memberAddrs =
      map (
        m: let
          facts = transportFacts.${m.machineName} or null;
        in
          if facts == null
          then {}
          else facts
      )
      roleMembers;
    memberIpv4s = map (a: a.ipv4 or null) memberAddrs;
    memberIpv6s = map (a: a.ipv6 or null) memberAddrs;

    # Resolved id per member (explicit pin or the hashed default); the
    # whole cluster must resolve to ONE id — a per-member pin drift
    # would split CIDRs/DNS/HAProxy ports across the fleet.
    idOf = s:
      if (s.cilium.id or null) != null
      then s.cilium.id
      else hashCiliumId instanceName;
    resolvedId = idOf settings;
    memberId = m: idOf m.settings;

    membersMissingFacts =
      lib.filter (
        m: (transportFacts.${m.machineName} or null) == null
      )
      roleMembers;

    # Invariant 7: topology overrides must be non-empty (null = the
    # instance-name default, applied at render).
    memberTopology = m: m.settings.topology or {};
    emptyTopology =
      lib.filter (
        m: (memberTopology m).region or null == "" || (memberTopology m).zone or null == ""
      )
      roleMembers;

    # Cross-role parity: the cluster-level option groups must be
    # identical on every machine of every role, otherwise the bundle,
    # the per-member exports, and the assertions disagree silently.
    clusterLevelOf = rs:
      lib.getAttrs [
        "cilium"
        "pools"
        "bgp"
        "fabric"
        "privatePool"
        "mesh"
        "domain"
        "coredns"
        "firewall"
        "serviceSources"
        "podSecurity"
        "audit"
        "storage"
      ]
      rs
      // lib.getAttrs (lib.filter (n: rs ? ${n}) extraClusterLevel) rs
      // {
        networkFabric = rs.network.fabric or null;
        networkSite = rs.network.site or null;
        networkTailnet = rs.network.tailnet or null;
        nativeRouting = [(rs.network.nativeRoutingCIDRv4 or null) (rs.network.nativeRoutingCIDRv6 or null)];
      };
    roleDrift =
      if builtins.length roleSettings < 2
      then []
      else let
        first = clusterLevelOf (builtins.head roleSettings).settings;
      in
        lib.filter (r: clusterLevelOf r.settings != first) (lib.drop 1 roleSettings);
  in
    [
      {
        assertion = builtins.length clusterInitMembers == 1;
        message = "kube-cluster/${instanceName}: exactly one server must set clusterInit = true (found ${toString (builtins.length clusterInitMembers)})";
      }
      {
        # K11: the instance name is Cilium's cluster-name
        assertion = builtins.match "[a-z0-9]([-a-z0-9]{0,30}[a-z0-9])?" instanceName != null;
        message = "kube-cluster/${instanceName}: the instance name is the Cilium cluster name: at most 32 characters, lower-case letters, digits and '-', starting and ending with a letter or digit";
      }
      {
        # K7: two etcd voters need both for quorum, so losing either stops
        # the cluster: worse than one
        assertion = serverCount != 2;
        message = "kube-cluster/${instanceName}: two servers is refused: etcd needs both for quorum, so the loss of either stops the cluster. Use one server or three (make the second machine an agent)";
      }
      {
        assertion = !(halfPair settings.network.podCIDRv4 settings.network.podCIDRv6);
        message = "kube-cluster/${instanceName}: set network.podCIDRv4 and network.podCIDRv6 together, or neither (both are derived from cilium.id)";
      }
      {
        assertion = !(halfPair settings.network.serviceCIDRv4 settings.network.serviceCIDRv6);
        message = "kube-cluster/${instanceName}: set network.serviceCIDRv4 and network.serviceCIDRv6 together, or neither (both are derived from cilium.id)";
      }
      {
        assertion = cidrOverlaps == [];
        message = "kube-cluster/${instanceName}: the pod and service CIDRs must not overlap: ${lib.concatStringsSep "; " cidrOverlaps}";
      }
      {
        assertion = podMaskViolations == [];
        message = "kube-cluster/${instanceName}: ${lib.concatStringsSep "; " podMaskViolations}";
      }
      {
        assertion =
          builtins.length (lib.unique (lib.filter (x: x != null) memberIpv4s))
          == builtins.length (lib.filter (x: x != null) memberIpv4s);
        message = "kube-cluster/${instanceName}: every cluster member needs a unique IPv4 address";
      }
      {
        assertion =
          builtins.length (lib.unique (lib.filter (x: x != null) memberIpv6s))
          == builtins.length (lib.filter (x: x != null) memberIpv6s);
        message = "kube-cluster/${instanceName}: every cluster member needs a unique IPv6 address";
      }
      {
        assertion = lib.all (r: r != "" && !lib.hasInfix "\n" r) settings.coredns.rewrites;
        message = "kube-cluster/${instanceName}: every coredns.rewrites entry must be a single non-empty line";
      }
      {
        # §6.2: explicit ids above 127 cannot derive v4 CIDRs (the /8
        # overflows), so both v4 CIDRs must be pinned explicitly.
        assertion =
          settings.cilium.id
          == null
          || settings.cilium.id <= 127
          || (settings.network.podCIDRv4 != null && settings.network.serviceCIDRv4 != null);
        message = "kube-cluster/${instanceName}: cilium.id ${
          toString (settings.cilium.id or 0)
        } is above 127 — set network.podCIDRv4 and network.serviceCIDRv4 explicitly (the derived 10.<2id-1>/10.<2id> space overflows the /8)";
      }
      {
        assertion = lib.all (m: memberId m == resolvedId) roleMembers;
        message = "kube-cluster/${instanceName}: all members must resolve the same cilium.id (resolved here: ${toString resolvedId}); check for per-member cilium.id drift";
      }
      {
        assertion = membersMissingFacts == [];
        message = "kube-cluster/${instanceName}: these members have no node_transport export from ${
          if (settings.network.tailnet or null) != null
          then "network.tailnet (give them the role `client` of that headscale instance)"
          else if (settings.network.site or null) != null
          then "network.site (give them the role `node` of that site instance)"
          else "network.fabric (add them to that routed-fabric instance)"
        }: ${
          lib.concatMapStringsSep ", " (m: m.machineName) membersMissingFacts
        }";
      }
      {
        assertion = emptyTopology == [];
        message = "kube-cluster/${instanceName}: topology.region/zone must be non-empty when set (null defaults to the instance name, invariant 7): ${
          lib.concatMapStringsSep ", " (m: m.machineName) emptyTopology
        }";
      }
    ]
    # D49: the pod and Service CIDRs (explicit or derived) lie inside
    # the native-routing CIDRs; outside them Cilium would masquerade
    # pod traffic toward the cluster's own and its peers' pods
    ++ lib.concatMap (
      check: let
        value =
          if resolvedCidrs == null
          then null
          else resolvedCidrs.${check.cidr};
        native = settings.network.${check.native};
      in
        lib.optional (value != null && !(cidr.contains native value)) {
          assertion = false;
          message = "kube-cluster/${instanceName}: network.${check.cidr} ${value} must lie inside network.${check.native} ${native} (D49); set network.${check.cidr} inside it";
        }
    ) [
      {
        cidr = "podCIDRv4";
        native = "nativeRoutingCIDRv4";
      }
      {
        cidr = "serviceCIDRv4";
        native = "nativeRoutingCIDRv4";
      }
      {
        cidr = "podCIDRv6";
        native = "nativeRoutingCIDRv6";
      }
      {
        cidr = "serviceCIDRv6";
        native = "nativeRoutingCIDRv6";
      }
    ]
    ++ [
      {
        # Cluster-level settings are one logical cluster configuration:
        # they must be identical on every machine of every role
        # (server/agent), otherwise the bundle, the per-member exports,
        # and the assertions disagree silently.
        assertion = roleDrift == [];
        message = "kube-cluster/${instanceName}: cluster-level settings must be identical across all machines — drifted member(s): ${
          lib.concatStringsSep ", " (map (r: r.name) roleDrift)
        } (set cilium/pools/bgp/fabric/privatePool/mesh/domain/coredns/firewall/serviceSources/podSecurity/audit/network.fabric/network.site/network.nativeRoutingCIDRv4/v6${lib.concatMapStrings (n: "/${n}") extraClusterLevel} uniformly on every machine of every role)";
      }
    ];

  # K7: an even number of etcd voters above two tolerates no more
  # failures than one voter less. A list of warning strings.
  mkClusterWarnings = {
    instanceName,
    roleMembers,
  }: let
    serverCount = builtins.length (lib.filter (m: m.role == "server") roleMembers);
  in
    lib.optional (serverCount > 2 && lib.mod serverCount 2 == 0)
    "kube-cluster/${instanceName}: ${toString serverCount} servers tolerate the loss of no more servers than ${toString (serverCount - 1)} would; an odd number of servers is the etcd norm";

  # D8 pool assertions, including the fabric pool (D10) and the BGP
  # coupling (§6.12: BGP only for node-bgp/shared-bgp pools, and those pools
  # require BGP). members: [ { machineName, ipv4, ipv6 } ].
  # nodeAddresses: every address a member holds itself (node addresses,
  # underlay addresses), as CIDRs: no pool block may hold one (DP-K21).
  # ciliumId: the RESOLVED id (fabric blocks derive from it).
  # reservedCidrs: pod/service CIDRs — no pool block may overlap them.
  mkPoolAssertions = {
    instanceName,
    settings,
    members,
    ciliumId,
    reservedCidrs ? [],
    nodeAddresses ? [],
  }: let
    memberNames = map (m: m.machineName) members;

    fabricPool = bgpLib.mkFabricPool {inherit instanceName ciliumId settings;};
    privatePool = bgpLib.mkPrivatePool {inherit ciliumId settings;};
    effectivePools = settings.pools // {${fabricPool.name} = fabricPool;} // lib.optionalAttrs settings.privatePool.enable {${privatePool.name} = privatePool;};

    declaredPools =
      lib.mapAttrsToList (name: p: {
        inherit name;
        inherit (p) blocks delivery;
        owner = p.owner or null;
      })
      effectivePools;

    allBlocks = lib.concatMap (p: p.blocks) declaredPools;
    # DP-K21: a Service on a node's own address takes the node's ports
    # (SSH, the kubelet, the API) past its firewall
    holdsNodeAddress = lib.concatMap (block: map (address: "${block} holds ${address}") (builtins.filter (address: cidr.overlap block address) nodeAddresses)) allBlocks;
    overlapping = cidr.anyOverlap allBlocks;

    # No pool block (declared or fabric) may overlap the cluster's
    # pod/service CIDRs.
    reservedOverlap =
      lib.concatMap (
        b:
          map (r: {
            block = b;
            reserved = r;
          }) (builtins.filter (r: cidr.overlap b r) reservedCidrs)
      )
      allBlocks;

    # D8: node-bgp pools are owner-only — the owner must be declared and
    # must be a cluster member.
    nodeBgpPools = lib.filter (p: p.delivery == "node-bgp") declaredPools;
    nodeBgpBadOwner =
      lib.filter (
        p: (p.owner or null) == null || !(lib.elem p.owner memberNames)
      )
      nodeBgpPools;

    # The fabric IPv4 block must hold the internal ClusterMesh VIP at
    # host offset 79 (D60): at least 128 addresses (prefix /25 or
    # shorter). The VIP is IPv4 only, so the IPv6 block has no size rule.
    fabricV4Ok = prefixLen (builtins.elemAt fabricPool.blocks 0) <= 25;

    # DP-F5, R1: the fabric counts at most `serviceRouteBudget` routes
    # per cluster and family. The pools whose addresses BGP carries
    # (shared-bgp, node-bgp) may hold no more, so no number of
    # LoadBalancer Services can push a fabric session past its limit.
    # Public pools reach the fabric never (edge), but the node's own
    # Cilium session carries them too: the same bound.
    budget = fabricLib.serviceRouteBudget;
    bgpPools = lib.filter (p: p.delivery == "shared-bgp" || p.delivery == "node-bgp") declaredPools;
    isPublic = p: effectivePools.${p.name}.public or false;
    addressesOf = v6: pools: lib.foldl' builtins.add 0 (map (fabricLib.blockSize budget) (builtins.filter (block: lib.hasInfix ":" block == v6) (lib.concatMap (p: p.blocks) pools)));
    overBudget = lib.concatMap (
      kind: let
        pools = builtins.filter (p: isPublic p == (kind == "public")) bgpPools;
      in
        lib.concatMap (v6: let
          n = addressesOf v6 pools;
        in
          lib.optional (n > budget) "${kind} IPv${
            if v6
            then "6"
            else "4"
          } pools hold more than ${toString budget} addresses (${lib.concatMapStringsSep ", " (p: p.name) pools})")
        [false true]
    ) ["fabric" "public"];
  in [
    {
      assertion = !settings.privatePool.enable || ciliumId <= bgpLib.privatePoolMaxId || settings.privatePool.ipv4Block != null;
      message = "kube-cluster/${instanceName}: cilium.id ${toString ciliumId} is above ${toString bgpLib.privatePoolMaxId} and has no range of its own for the private pool (D302): set privatePool.ipv4Block, or pin cilium.id";
    }
    {
      assertion = !settings.privatePool.enable || !(settings.pools ? ${bgpLib.privatePoolName});
      message = "kube-cluster/${instanceName}: pools.${bgpLib.privatePoolName} is the name of the pool `privatePool` makes (D302): give the declared pool another name";
    }
    {
      assertion = overBudget == [];
      message = "kube-cluster/${instanceName}: ${lib.concatStringsSep "; " overBudget}; the fabric carries at most ${toString budget} LoadBalancer routes per cluster and family (DP-F5): every address of these pools can become one route on every fabric session, and past the limit FRR tears the sessions down. Use smaller blocks (an IPv6 /118 holds ${toString budget})";
    }
    {
      assertion = overlapping == [];
      message = "kube-cluster/${instanceName}: overlapping pool blocks: ${
        lib.concatMapStringsSep ", " (p: "${p.a} ~ ${p.b}") overlapping
      }";
    }
    {
      assertion = reservedOverlap == [];
      message = "kube-cluster/${instanceName}: pool blocks overlap the cluster's pod/service CIDRs: ${
        lib.concatMapStringsSep ", " (x: "${x.block} ~ ${x.reserved}") reservedOverlap
      }";
    }
    {
      assertion = holdsNodeAddress == [];
      message = "kube-cluster/${instanceName}: a pool block holds a node's own address (${lib.concatStringsSep "; " holdsNodeAddress}): a Service there would take the node's own ports past its firewall. Give the pool addresses no machine holds (DP-K21)";
    }
    {
      # D8: node-bgp pools need exactly one owner and it must be a member.
      assertion = nodeBgpBadOwner == [];
      message = "kube-cluster/${instanceName}: node-bgp pools need an owner that is a cluster member (D8 owner-only delivery): ${
        lib.concatMapStringsSep ", " (
          p: "${p.name} (owner: ${
            if (p.owner or null) == null
            then "null"
            else p.owner
          })"
        )
        nodeBgpBadOwner
      }";
    }
    {
      assertion = fabricV4Ok;
      message = "kube-cluster/${instanceName}: the fabric pool IPv4 block must have at least 128 addresses (/25 or shorter): the internal ClusterMesh apiserver VIP lives at host offset 79 (D60)";
    }
  ];

  # D9 (round 22 PR review): the fabric-allocated node ASNs (the
  # node_transport export's `asn`, RFC 6996 private range) and the cluster's
  # Cilium ASN (the same private space — the §6.2 hash or a bgp.ciliumASN
  # pin) must differ on every member. An equality makes the Cilium→FRR
  # `::1` session accidental iBGP instead of eBGP (D9). The BGP plane is
  # always on (every cluster has its fabric pool, D83).
  mkBgpAsnAssertions = {
    instanceName,
    ciliumAsn,
    hostAsns,
    # the routed-fabric instance (network.fabric), for the remedy
    fabric,
  }: let
    colliding = lib.filterAttrs (_: asn: asn == ciliumAsn) hostAsns;
    collidingMachines = builtins.attrNames colliding;
  in [
    {
      assertion = colliding == {};
      message = "kube-cluster/${instanceName}: fabric node ASN ${toString ciliumAsn} allocated to machine(s) ${
        lib.concatStringsSep ", " collidingMachines
      } equals the cluster's Cilium BGP ASN — the Cilium→FRR session would be accidental iBGP, not eBGP (both sides draw from the RFC 6996 private range). Fix: pin bgp.ciliumASN to a different ASN, or run: ${
        lib.concatMapStringsSep ", " (
          m: "clan vars generate ${m} --generator routed-fabric-${fabric}-asn --regenerate"
        )
        collidingMachines
      }";
    }
  ];
}
