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
    border = mkOption {
      type = types.bool;
      default = false;
      description = "The machine holds entry addresses.";
    };
    uplink = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A border's uplink: the link the provider delivers the entries on. Never a Cilium device.";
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
