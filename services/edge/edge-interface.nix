# Export interface `edge`: what an edge border or backend tells other
# services (specs/edge-ecmp.md). The kube services read it: a backend's
# edge tunnels are Cilium devices, a border's uplink never is. Every
# leaf has a default: the clan CLI deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    cluster = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "On an entry of a cluster on the tailnet: the cluster's instance. Its public pools are the addresses; they are declared nowhere else.";
    };
    border = mkOption {
      type = types.bool;
      default = false;
      description = "The machine holds entry addresses.";
    };
    kind = mkOption {
      type = types.str;
      default = "ecmp";
      description = "The instance's entry kind (D172): `ecmp` (the uplink is steered into the edge VRF and an entry is spread over the backends) or `local` (the uplink is a Cilium device and the holder serves with its own pods).";
    };
    uplink = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A border's uplink: the link the provider delivers the entries on. With the kind `ecmp` never a Cilium device; with `local` always one.";
    };
    backendAsn = mkOption {
      type = types.nullOr types.int;
      default = null;
      description = "On a backend that is a node of a site: the AS number of the BGP instance `edge` runs there. The node's Cilium dials it at `::1` and announces the entry addresses of its ready pods. Null on a routed-fabric member (the fabric's instance, `node_transport.asn`).";
    };
    sessionSources = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "On a backend: the addresses its borders speak BGP (TCP 179) and BFD (UDP 3784) from, on its edge tunnels. A host policy of the node names them (D173).";
    };
    gateway4 = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A border's IPv4 gateway on the uplink.";
    };
    gateway6 = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A border's IPv6 gateway on the uplink.";
    };
    ciliumLinks = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "A backend's edge tunnels (and a border's self link): Cilium serves the entries on them.";
    };
    entries = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          addresses = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "The entry's prefixes.";
          };
          kind = mkOption {
            type = types.str;
            default = "routed";
            description = "`routed`, `floating` or `translated`.";
          };
          candidates = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "The borders that may hold the entry.";
          };
          anchors = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "The entry's anchor addresses (one per family): its holder announces them, every backend's reply table points at them.";
          };
        };
      });
      default = {};
      description = "The entries of the instance, by name.";
    };
  };
}
