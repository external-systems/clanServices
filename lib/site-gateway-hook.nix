# The seam between `site` and `floating-ip` on one machine (specs/site.md
# §5, D163): what the holder of a cloud site's links does when the
# decider names it. `site` sets it on a gateway of an `hcloud` site;
# `floating-ip` reads it for the instance whose `gateway` names the
# site. A path and ranges only: no secret.
{lib, ...}: {
  options.clanServices.siteGateway = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule {
      options = {
        hook = lib.mkOption {
          type = lib.types.str;
          description = "The program that holds and releases the site's links on this machine: `hold`, `stage`, `release`.";
        };
        routes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          description = "The ranges of the linked sites: the provider's route for each points at the holder.";
        };
      };
    });
    default = {};
    internal = true;
    description = "The links of a cloud site that move with a `floating-ip` holder, by site instance.";
  };
}
