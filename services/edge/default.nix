# The `edge` clan service (specs/tailnet-services.md §6; DP-F23 to DP-F29,
# DP-S6): a public address lands on one machine, the entry, and the entry
# spreads each connection over every node of a cluster with a ready pod.
# The client's address is kept and the replies leave by the entry.
#
# One role, `entry`. The nodes of the cluster have no role here: they find
# the entries by tag (lib/public-entry).
_: {
  clanLib,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
in {
  _class = "clan.service";
  manifest = {
    name = "edge";
    description = "The public addresses of a cluster on machines of the clan, spread over its nodes, the client address kept";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["kube_cluster" "private_network"];
      # it asks the tailnet for its tag and its grants
      out = ["edge" "tailnet"];
    };
  };

  roles.entry = {
    description = "Takes the public addresses of a cluster and spreads each connection over its nodes";
    interface.options = {
      cluster = mkOption {
        type = types.str;
        example = "prod";
        description = "The cluster's instance (`k3s` or `rke2`). The addresses are the blocks of its pools with `public = true`.";
      };
      uplink = mkOption {
        type = types.strMatching "[^[:space:]/:|]{1,15}";
        description = "The link the provider delivers the public addresses on.";
      };
    };
    perInstance = args: import ./entry.nix ({inherit clanLib lib;} // args);
  };
}
