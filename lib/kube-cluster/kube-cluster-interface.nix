# The kube_cluster custom export interface (SPEC §6.2; schemaVersion 1
# since the H9 reset). Published per cluster member machine by both
# distro services (rke2/k3s); consumed by the fleet checks (§6.2
# inventory-wide assertions), ClusterMesh peers (mesh.exposure.vip4),
# routed-fabric (route-policy bounds) and edge. It carries only the
# facts a consumer reads.
#
# Every option carries a default (the clan CLI deep-evaluates the exports
# tree during `clan machines install/update` — an undefined leaf explodes
# mid-deploy). No secrets: only facts derivable from the inventory and
# the consumed node_transport exports.
{lib, ...}: let
  t = lib.types;
  podMask = import ./pod-mask.nix;
in {
  options = {
    schemaVersion = lib.mkOption {
      type = t.ints.positive;
      default = 1;
      description = "Schema version of this export. Reset to 1 for the first frozen design (round 73, H9); bumped on a breaking change.";
    };

    name = lib.mkOption {
      type = t.str;
      default = "";
      description = "Cluster name (= the clan instance name).";
    };

    apiPort = lib.mkOption {
      type = t.port;
      default = 6443;
      description = "The API server's port on every server (the monitoring server reads `/metrics` there, D97).";
    };

    ciliumId = lib.mkOption {
      type = t.nullOr (t.ints.between 1 255);
      default = null;
      description = "The resolved Cilium cluster id (explicit pin or hashed default).";
    };

    network = {
      fabric = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The routed-fabric instance the cluster's nodes are members of; null when the cluster names a site.";
      };
      site = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The site instance the cluster's nodes are nodes of (specs/site.md); null when the cluster names a fabric.";
      };
      podCIDRv4 = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "Resolved IPv4 pod CIDR.";
      };
      podCIDRv6 = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "Resolved IPv6 pod CIDR.";
      };
      podMaskSizeV4 = lib.mkOption {
        type = t.ints.between 1 32;
        default = podMask.ipv4;
        description = "Prefix length of the IPv4 pod block each node gets (the CiliumPodIPPool maskSize): the length of its pod route on the fabric.";
      };
      podMaskSizeV6 = lib.mkOption {
        type = t.ints.between 1 128;
        default = podMask.ipv6;
        description = "Prefix length of the IPv6 pod block each node gets (the CiliumPodIPPool maskSize): the length of its pod route on the fabric.";
      };
      serviceCIDRv4 = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "Resolved IPv4 service CIDR.";
      };
      serviceCIDRv6 = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "Resolved IPv6 service CIDR.";
      };
      nativeRoutingCIDRv4 = lib.mkOption {
        type = t.str;
        default = "10.0.0.0/8";
        description = "Cilium's IPv4 native-routing CIDR (D49). One value per mesh group (fleet-asserted).";
      };
      nativeRoutingCIDRv6 = lib.mkOption {
        type = t.str;
        default = "fd10::/16";
        description = "Cilium's IPv6 native-routing CIDR (D49). One value per mesh group (fleet-asserted).";
      };
    };

    # D54: null = full peering among the clusters of one fabric; an
    # explicit list names selective (symmetric, non-transitive) peers.
    # D60: the internal VIP peers dial rides the mesh subtree.
    mesh = {
      group = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The mesh group a cluster on a site names (D166): the sites of one group are linked by their gateways. null on a fabric, and for a cluster linked to no other site.";
      };
      peers = lib.mkOption {
        type = t.nullOr (t.listOf t.str);
        default = null;
        description = ''
          Explicit ClusterMesh peers (cluster instance names). null = full
          peering among the clusters of the same fabric. Peering bounds the
          automatic cross-cluster pod/Service route policy; explicit peers
          must be symmetric and on the same fabric (fleet-asserted).
        '';
      };
      maxConnectedClusters = lib.mkOption {
        type = t.enum [
          255
          511
        ];
        default = 255;
        description = ''
          Cilium maxConnectedClusters. MUST be identical across every
          cluster of one fabric (fleet-asserted, D60).
        '';
      };
      exposure = {
        vip4 = lib.mkOption {
          type = t.nullOr t.str;
          default = null;
          description = ''
            The pinned internal IPv4 VIP (host offset 79 of the
            <instance>-fabric pool, class io.cilium/bgp-control-plane,
            explicit lbipam.cilium.io/ips projection; D60, D83). Peers
            dial https://<vip4>:2379; no DNS is needed internally.
          '';
        };
      };
    };

    # The cluster's members: their names (routed-fabric, edge) and node
    # IPv4 addresses (a peer's ClusterMesh front admits them).
    members = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            ipv4 = lib.mkOption {
              type = t.nullOr t.str;
              default = null;
              description = "The member's node IPv4 (from the node_transport export).";
            };
            server = lib.mkOption {
              type = t.bool;
              default = false;
              description = "The member is a server (runs etcd and the API server; the monitoring server reads them there).";
            };
          };
        }
      );
      default = {};
      description = "The cluster's member machines and their node IPv4 addresses.";
    };

    # Pool handoff facts (D8): consumed by routed-fabric
    # service. Every pool is declared (or the fabric pool) and carries
    # its delivery mode (DP-K21: no per-machine pool of node addresses).
    pools = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            delivery = lib.mkOption {
              type = t.enum [
                "node-bgp"
                "shared-bgp"
                "tailnet"
              ];
              default = "shared-bgp";
              description = "Delivery mode: how traffic reaches pool addresses + failure semantics (D8).";
            };
            owner = lib.mkOption {
              type = t.nullOr t.str;
              default = null;
              description = "The machine that owns a node-bgp pool (D8 owner-only delivery); null for non-node-bgp pools.";
            };
            blocks = lib.mkOption {
              type = t.listOf t.str;
              default = [];
              description = "Address inventory: CIDR blocks served by this pool.";
            };
            public = lib.mkOption {
              type = t.bool;
              default = false;
              description = "The pool's addresses are reached from outside the fabric (an edge entry). The fabric carries no route to them.";
            };
          };
        }
      );
      default = {};
      description = "Resolved LB-IPAM pool handoff facts (phase-3 pools resolution) for routed-fabric.";
    };

    # BGP plane facts (D9 revised): consumed by routed-fabric (the host FRR
    # terminates the Cilium `::1` sessions and exchanges filtered routes
    # across the fabric), by edge, and by the fleet checks (ASN collision).
    # The plane is always on: every cluster has its fabric pool (D83).
    bgp = {
      ciliumAsn = lib.mkOption {
        type = t.nullOr t.ints.positive;
        default = null;
        description = "The Cilium-side ASN (deterministic private 32-bit per cluster, or pinned).";
      };
    };

    # Private fleet fabric facts (D10 round 17): the fabric pool carrying
    # the internal ClusterMesh IPv4 VIP. Member-facing DNS is day-2 (D22).
    fabric = {
      ipv4Block = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The fabric pool's IPv4 block (must hold host offset 79 — at least 128 addresses).";
      };
      ipv6Block = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The fabric pool's IPv6 block.";
      };
    };
  };
}
