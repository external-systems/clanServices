# Export interface `ingress` (specs/ingress.md §10.1): what an entry
# machine tells backends, the infra clan and other services. Every leaf
# has a default: the clan CLI deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
  strings = description:
    mkOption {
      type = types.listOf types.str;
      default = [];
      inherit description;
    };
  target = types.submodule {
    options = {
      kind = mkOption {
        type = types.enum ["node" "address"];
        default = "address";
        description = "`node`: the entry machine's own address. `address`: one written in the settings.";
      };
      address = mkOption {
        type = types.str;
        default = "";
        description = "The address, without a prefix length.";
      };
    };
  };
in {
  options = {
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
    tags = strings "What a backend may name instead of the instance.";
    hostnames = strings "Every hostname the instance serves: its own setting and its host backends', sorted.";
    dns = {
      zones = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            names = strings "Record names in the zone; `@` is the apex.";
            proxied = mkOption {
              type = types.bool;
              default = false;
              description = "The records go through the DNS provider's proxy.";
            };
          };
        });
        default = {};
        description = "The records of the infrastructure (D204). An infra clan writes them; `ingress` never does.";
      };
      targets = {
        ipv4 = mkOption {
          type = types.listOf target;
          default = [];
          description = "The A records' addresses on this machine.";
        };
        ipv6 = mkOption {
          type = types.listOf target;
          default = [];
          description = "The AAAA records' addresses on this machine.";
        };
      };
    };
  };
}
