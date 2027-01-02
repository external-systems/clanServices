# Export interface `ingress_backend` (specs/ingress.md §7.1; D190, D212):
# what a service on a machine asks an `ingress` instance to front. Any
# clan service may declare it; `ingress` reads it and never knows a
# backend by name. Every leaf has a default: the clan CLI
# deep-evaluates exports. `ingress` turns a missing value into an
# evaluation error.
{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    opensPorts = mkOption {
      type = types.bool;
      default = false;
      description = "The service opens the ports of its endpoints for the entry machines itself (`services/ingress/consumer.nix`). False: the role `backend` does.";
    };
    byTag = mkOption {
      type = types.bool;
      default = false;
      description = "On the clan's tailnet the ports open for the entry machines by their tag, and the policy names them (specs/ingress.md §7.3): the entry machines then carry it.";
    };
    endpoints = mkOption {
      type = types.attrsOf (types.submodule (import ./endpoint-options.nix {inherit lib;}));
      default = {};
      description = "What this machine asks to have fronted, by name.";
    };
  };
}
