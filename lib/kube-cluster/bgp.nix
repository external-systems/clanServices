# BGP v2 resource rendering (D9 revised round 14/15) and the private fleet
# fabric (D10).
#
# Topology (D9/D48/D55): Cilium's BGP control plane originates pod-pool and
# authorized Service routes and dials OUT to the node's ONE host FRR over a
# single node-local `::1` session carrying BOTH address families (no
# localPort — Cilium listens on no :179; hold 9 / keepalive 3 / connect
# retry 5 because Cilium has no BFD). FRR — rendered and owned exclusively
# by routed-fabric (D19) — accepts the session with `neighbor ::1 capability
# extended-nexthop`, rewrites the loopback next hop to the node's stable
# fabric address, and exchanges filtered routes across the fabric. The
# distro services NEVER render a routing stack; they publish the facts
# routed-fabric consumes (kube_cluster export) and these Cilium-side CRs.
# Cilium agents never peer with each other. Public addresses reach a
# cluster through the `edge` service (specs/edge-ecmp.md), never by BGP.
#
# Determinism (D9): one deterministic private 32-bit Cilium-side ASN per
# cluster (RFC 6996 range 4200000000–4294967294) hashed from the instance
# name. The node side is the fabric's own ASN (node_transport `asn`).
# Router ids: Cilium's default allocation (the node's IPv4 address).
{lib}: let
  gracefulRestartSeconds = import ./graceful-restart.nix;
  # First 8 hex chars of sha256(s) as a 32-bit int (same scheme as the
  # cilium id hash in default.nix; pure Nix, no IFD).
  hash32 = s: lib.fromHexString (lib.substring 0 8 (builtins.hashString "sha256" s));

  asnBase = 4200000000;
  asnSpan = 4294967294 - asnBase; # 94967294 values

  mergeAttrs = items: lib.foldl' (acc: item: acc // item) {} items;
in rec {
  # D9: one deterministic private 32-bit Cilium-side ASN per cluster.
  # Derivation: sha256("kube-cluster-bgp-cilium:<instance>"), first 8 hex
  # chars as u32, mapped into 4200000000..4294967293 by modulo.
  hashBgpAsns = instanceName: {
    cilium = asnBase + lib.mod (hash32 "kube-cluster-bgp-cilium:${instanceName}") asnSpan;
  };

  # Resolved ASNs: an explicit pin wins over the hashed default — the
  # escape hatch for a fleet-wide ASN collision (fleet-asserted),
  # parallel to the cilium.id pin (§6.2).
  resolveBgpAsns = {
    instanceName,
    settings,
  }: {
    cilium =
      if settings.bgp.ciliumASN != null
      then settings.bgp.ciliumASN
      else (hashBgpAsns instanceName).cilium;
  };

  # Fabric pool blocks (D10): RFC1918 + ULA derived from the resolved
  # cilium id (overridable). 172.16.<id>.0/24 sits inside 172.16.0.0/12 for
  # every legal id (1–255) and is disjoint from the id-derived pod/service
  # space (10/8 + fd10::/16) and the mesh hash space (192.168/16 +
  # fd77::/16); non-overlap with explicit pod/service CIDR overrides is
  # eval-asserted (assertions.nix reservedCidrs).
  fabricBlocks = {
    ciliumId,
    settings,
  }: {
    v4 =
      if settings.fabric.ipv4Block != null
      then settings.fabric.ipv4Block
      else "172.16.${toString ciliumId}.0/24";
    v6 =
      if settings.fabric.ipv6Block != null
      then settings.fabric.ipv6Block
      else "fd11:${toString ciliumId}::/120";
  };

  # Well-known internal VIP inside the fabric IPv4 block: the D10-locked
  # host offset 79 (0x79) is the clustermesh-apiserver's pinned VIP (D60,
  # IPv4 only; see mesh.nix meshVips). No CoreDNS VIP is pinned or rendered
  # (member-facing DNS is wholly day-2, D22 amended / D10 round 17).
  #
  # Capacity rule (D10 round 17): the IPv4 block MUST hold at least 128
  # addresses (host offset 79 contained) — prefix /25 or shorter; the old
  # offset-53 / 64-address rule is retired.

  fabricPoolName = instanceName: "${instanceName}-fabric";

  # The default private fabric pool (D10): one cluster-global shared-bgp
  # pool per cluster, always rendered (D83).
  mkFabricPool = {
    instanceName,
    ciliumId,
    settings,
  }: let
    blocks = fabricBlocks {inherit ciliumId settings;};
  in {
    name = fabricPoolName instanceName;
    blocks = [
      blocks.v4
      blocks.v6
    ];
    serviceSelector."clan.lol/pool" = fabricPoolName instanceName;
    delivery = "shared-bgp";
    owner = null;
  };

  # The pool of the tailnet's people (D302). It rides no BGP session: each
  # node announces its addresses to the tailnet (./private-routes.py).
  # Cluster ids 1 to 63 have a /16 above the ids' pod and Service ranges.
  privatePoolName = "private";
  privatePoolMaxId = 63;
  mkPrivatePool = {
    ciliumId,
    settings,
  }: {
    name = privatePoolName;
    blocks = [
      (
        if settings.privatePool.ipv4Block != null
        then settings.privatePool.ipv4Block
        # an id without a range of its own is an eval error (assertions.nix)
        else "10.${toString (128 + lib.min ciliumId privatePoolMaxId)}.0.0/16"
      )
      (
        if settings.privatePool.ipv6Block != null
        then settings.privatePool.ipv6Block
        else "fd12:${toString ciliumId}::/112"
      )
    ];
    delivery = "tailnet";
  };

  # One configuration for every node of the cluster, whatever its name: a
  # node outside the inventory gets its session too. Each node's own FRR
  # (lib/public-entry) takes the public addresses and nothing else.
  mkSharedBgpResources = {
    instanceName,
    asns,
    nodeAsn,
    sharedBgpPoolNames,
    manifestLabels,
  }: let
    name = "${instanceName}-node";
    labels = manifestLabels // {"clan.lol/bgp-advertisement" = name;};
    selector = {
      metadata.labels = labels;
      spec.advertisements = [
        {
          advertisementType = "Service";
          service.addresses = ["LoadBalancerIP"];
          selector.matchExpressions = [
            {
              key = "clan.lol/pool";
              operator = "In";
              values = sharedBgpPoolNames;
            }
          ];
        }
      ];
    };
  in {
    ciliumBGPAdvertisements.${name} = selector;
    ciliumBGPPeerConfigs.${name} = {
      metadata.labels = manifestLabels;
      spec = {
        timers = {
          holdTimeSeconds = 9;
          keepAliveTimeSeconds = 3;
          connectRetryTimeSeconds = 5;
        };
        gracefulRestart = {
          enabled = true;
          restartTimeSeconds = gracefulRestartSeconds;
        };
        families =
          map (afi: {
            inherit afi;
            safi = "unicast";
            advertisements.matchLabels."clan.lol/bgp-advertisement" = name;
          })
          ["ipv4" "ipv6"];
      };
    };
    ciliumBGPClusterConfigs.${name} = {
      metadata.labels = manifestLabels;
      spec.bgpInstances = [
        {
          inherit name;
          localASN = asns.cilium;
          peers = [
            {
              name = "frr";
              peerASN = nodeAsn;
              peerAddress = "::1";
              peerConfigRef.name = name;
            }
          ];
        }
      ];
    };
  };

  # The BGP v2 resource set (D9 revised), always rendered: every cluster
  # has its shared-bgp fabric pool (D83). Returns kubenix typed-tree fragments
  # (custom types registered in bundle.nix).
  #
  # ONE node-local `::1` session per node (no localPort, both AFs, D55);
  # advertisements: the local CiliumPodIPPool allocations (REQUIRED for
  # native routing — FRR distributes remote pod-pool routes, D49/D13) plus
  # the pool VIPs of the BGP-delivered pools (shared-bgp: every healthy
  # eligible node; node-bgp: owner-only by pool serviceSelector + ETP
  # Local). A ClusterIP is never announced one by one: an `admin` leaf
  # gets each Service CIDR as one prefix from the fabric (T19, DP-F21).
  mkBgpResources = {
    instanceName,
    asns,
    # machine -> the node ASN its Cilium dials (the fabric's allocation)
    hostAsns,
    # [ machineName ] — one CiliumBGPClusterConfig per node (overlapping
    # node selectors are rejected by Cilium, so we never share one).
    members,
    # names of the cluster's shared-bgp pools (advertised VIP sources)
    sharedBgpPoolNames,
    # owners of the cluster's node-bgp pools (D8)
    nodeBgpPoolOwners ? {},
    # false on a site: no CiliumPodIPPool exists there (Kubernetes
    # IPAM), and the only peer is an edge backend's FRR, which takes
    # the entry addresses and nothing else
    podPools ? true,
    manifestLabels,
  }: let
    nodeAdvertLabel = m: {"clan.lol/bgp-advertisement-node" = m;};
    commonAdvertisements = mergeAttrs (
      map (
        m: let
          labels = manifestLabels // nodeAdvertLabel m;
        in
          lib.optionalAttrs podPools {
            # Native routing requires every node's local pool allocations.
            "${instanceName}-${m}-pod-pools" = {
              metadata.labels = labels;
              spec.advertisements = [
                {
                  advertisementType = "CiliumPodIPPool";
                  selector.matchLabels."clan.lol/cluster" = instanceName;
                }
              ];
            };
          }
          // {
            "${instanceName}-${m}-service-vips" = {
              metadata.labels = labels;
              spec.advertisements = [
                {
                  advertisementType = "Service";
                  service.addresses = ["LoadBalancerIP"];
                  selector.matchExpressions = [
                    {
                      key = "clan.lol/pool";
                      operator = "In";
                      values = sharedBgpPoolNames;
                    }
                  ];
                }
              ];
            };
          }
      )
      members
    );
    ownerAdvertisements = mergeAttrs (
      map (
        m: let
          ownerPools = lib.filterAttrs (_: owner: owner == m) nodeBgpPoolOwners;
        in
          lib.optionalAttrs (ownerPools != {}) {
            "${instanceName}-${m}-node-vips" = {
              metadata.labels = manifestLabels // nodeAdvertLabel m;
              spec.advertisements = [
                {
                  advertisementType = "Service";
                  service.addresses = ["LoadBalancerIP"];
                  selector.matchExpressions = [
                    {
                      key = "clan.lol/pool";
                      operator = "In";
                      values = builtins.attrNames ownerPools;
                    }
                  ];
                }
              ];
            };
          }
      )
      members
    );
  in {
    ciliumBGPPeerConfigs = lib.listToAttrs (
      map (m: {
        name = "${instanceName}-${m}-frr";
        value = {
          metadata.labels = manifestLabels;
          spec = {
            timers = {
              holdTimeSeconds = 9;
              keepAliveTimeSeconds = 3;
              connectRetryTimeSeconds = 5;
            };
            # specs/gateway.md §16.3 point 1: a restart of the Cilium
            # agent keeps forwarding (eBPF), so FRR keeps the node's
            # routes while the session is away instead of withdrawing
            # them everywhere. FRR is a graceful-restart helper by
            # default. The time is FRR's `stalepath-time` too
            # (`graceful-restart.nix`, SPEC.md D80).
            gracefulRestart = {
              enabled = true;
              restartTimeSeconds = gracefulRestartSeconds;
            };
            families = [
              {
                afi = "ipv4";
                safi = "unicast";
                advertisements.matchLabels = nodeAdvertLabel m;
              }
              {
                afi = "ipv6";
                safi = "unicast";
                advertisements.matchLabels = nodeAdvertLabel m;
              }
            ];
          };
        };
      })
      members
    );

    ciliumBGPClusterConfigs = lib.listToAttrs (
      map (m: {
        name = "${instanceName}-${m}";
        value = {
          metadata.labels = manifestLabels;
          spec = {
            nodeSelector.matchLabels."kubernetes.io/hostname" = m;
            bgpInstances = [
              {
                name = "${instanceName}-frr";
                localASN = asns.cilium;
                peers = [
                  {
                    name = "frr";
                    peerASN = hostAsns.${m};
                    peerAddress = "::1";
                    peerConfigRef.name = "${instanceName}-${m}-frr";
                  }
                ];
              }
            ];
          };
        };
      })
      members
    );

    ciliumBGPAdvertisements = commonAdvertisements // ownerAdvertisements;
  };
}
