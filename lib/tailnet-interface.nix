# Export interface `tailnet` (specs/tailnet-services.md §4): what a
# service needs from the clan's tailnet. The service that runs on the
# machines exports; `headscale` reads every export, gives the machines
# their tags and writes the one policy. Nobody writes a tag by hand.
#
# A machine exports its own `tags`, and may export the service's `grants`
# and `routes` beside them: equal rows of several machines are one row.
#
# An exported tag reaches what the grants name and nothing else. Every
# leaf has a default: the clan CLI deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
  tag = types.strMatching "tag:[a-z][a-z0-9-]*";
  strings = description:
    mkOption {
      type = types.listOf types.str;
      default = [];
      inherit description;
    };
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    tags = mkOption {
      type = types.listOf tag;
      default = [];
      example = ["tag:prod-server"];
      description = "Tags this machine carries.";
    };
    grants = mkOption {
      type = types.listOf (types.submodule {
        options = {
          src = strings "Who: tags, prefixes, and groups of people (`group:<name>`).";
          dst = strings "To whom: tags and prefixes.";
          ip = strings "What: `tcp:443`, `icmp:*`, or a protocol number such as `41:*`. `*` means TCP, UDP and ICMP only.";
        };
      });
      default = [];
      description = "Rows of the policy. What no row names is refused.";
    };
    people = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = {};
      example = {developer = ["dan"];};
      description = "The groups of people and their users. Only the `headscale` server exports it (D301).";
    };
    routes = mkOption {
      type = types.attrsOf (types.listOf tag);
      default = {};
      example = {"10.42.0.0/16" = ["tag:prod-server" "tag:prod-worker"];};
      description = "Prefixes, and the tags whose machines may announce them or a part of them.";
    };
  };
}
