# Export interface `edge`: what an entry tells other services
# (specs/tailnet-services.md §6). The kube services read it: an entry's
# uplink is never a Cilium device. Every leaf has a default: the clan CLI
# deep-evaluates exports.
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
      description = "The cluster's instance. Its public pools are the addresses; they are declared nowhere else.";
    };
    uplink = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The link the provider delivers the addresses on: never a Cilium device.";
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
            default = "floating";
            description = "`floating`: the address may move between the candidates (`floating-ip`).";
          };
          candidates = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "The machines that may hold the address.";
          };
        };
      });
      default = {};
      description = "The addresses of the instance, by the cluster's name.";
    };
  };
}
