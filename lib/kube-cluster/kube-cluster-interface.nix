# The kube_cluster custom export interface (SPEC §6.2; schemaVersion 1
# since the H9 reset). Published per cluster member machine by both
# distro services (rke2/k3s); consumed by the fleet checks (§6.2
# inventory-wide assertions), edge, ingress and monitoring. It carries
# only the facts a consumer reads.
#
# Every option carries a default (the clan CLI deep-evaluates the exports
# tree during `clan machines install/update` — an undefined leaf explodes
# mid-deploy). No secrets: only facts derivable from the inventory.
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
        description = "Prefix length of the IPv4 pod block each node gets (Kubernetes' node-cidr-mask-size): the length of its pod route on the tailnet.";
      };
      podMaskSizeV6 = lib.mkOption {
        type = t.ints.between 1 128;
        default = podMask.ipv6;
        description = "Prefix length of the IPv6 pod block each node gets (Kubernetes' node-cidr-mask-size): the length of its pod route on the tailnet.";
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
        description = "Cilium's IPv4 native-routing CIDR (D49). One value per clan (fleet-asserted).";
      };
      nativeRoutingCIDRv6 = lib.mkOption {
        type = t.str;
        default = "fd10::/16";
        description = "Cilium's IPv6 native-routing CIDR (D49). One value per clan (fleet-asserted).";
      };
    };

    # D54: null = full peering among the clusters of the clan; an
    # explicit list names selective (symmetric, non-transitive) peers.
    # D60: the internal VIP peers dial rides the mesh subtree.
    mesh = {
      peers = lib.mkOption {
        type = t.nullOr (t.listOf t.str);
        default = null;
        description = ''
          Explicit ClusterMesh peers (cluster instance names). null = every
          cluster of the clan. Explicit peers must be symmetric
          (fleet-asserted).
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
          cluster of the clan (fleet-asserted, D60).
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

    # The cluster's members (edge, monitoring, ingress).
    members = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            ipv4 = lib.mkOption {
              type = t.nullOr t.str;
              default = null;
              description = "An address known at evaluation. null: known at run time only, as on the tailnet.";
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
      description = "The cluster's member machines.";
    };

    # Every pool, declared and derived (edge, floating-ip, the fleet checks).
    pools = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            delivery = lib.mkOption {
              type = t.enum [
                "shared-bgp"
                "tailnet"
              ];
              default = "shared-bgp";
              description = "Delivery mode: how traffic reaches pool addresses + failure semantics (D8).";
            };
            blocks = lib.mkOption {
              type = t.listOf t.str;
              default = [];
              description = "Address inventory: CIDR blocks served by this pool.";
            };
            public = lib.mkOption {
              type = t.bool;
              default = false;
              description = "The pool's addresses are reached from outside the tailnet, through an entry of `edge`.";
            };
          };
        }
      );
      default = {};
      description = "The cluster's LB-IPAM pools.";
    };

    # BGP facts, for the fleet checks (ASN collision).
    bgp = {
      ciliumAsn = lib.mkOption {
        type = t.nullOr t.ints.positive;
        default = null;
        description = "The Cilium-side ASN (deterministic private 32-bit per cluster, or pinned).";
      };
    };

    # The private pool that carries the internal ClusterMesh IPv4 VIP (D10).
    fabric = {
      ipv4Block = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The private pool's IPv4 block (must hold host offset 79 — at least 128 addresses).";
      };
      ipv6Block = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "The private pool's IPv6 block.";
      };
    };
  };
}
