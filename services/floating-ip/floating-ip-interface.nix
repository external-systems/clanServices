# Export interface `floating_ip`: what a floating-ip candidate tells
# other services (specs/floating-ip.md §3, DP-K22). The kube services
# read it: the instance's Lease and the nodes that may hold it. Every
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
    lease = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The name of the instance's Lease in `kube-system`.";
    };
    candidates = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "The machines that may hold the address.";
    };
    gateway = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The `site` instance whose links to other sites move with this instance's holder (specs/site.md §5, D163); null: none.";
    };
  };
}
