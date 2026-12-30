# Export interface `ingress_logs` (specs/ingress.md §9.1; D253): a machine
# outside a cluster that reads the logs of proxies in it. The cluster's
# servers give it an identity for that and nothing else, and let it in at
# the API port.
{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options = {
    tag = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The reader's tag, for a cluster on a tailnet: it knows no address of it.";
    };
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    instance = mkOption {
      type = types.str;
      default = "";
      description = "The instance's name.";
    };
    cluster = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The kube instance whose proxies it reads. Null: none.";
    };
    namespaces = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "The namespaces it may read pods and their logs in.";
    };
  };
}
