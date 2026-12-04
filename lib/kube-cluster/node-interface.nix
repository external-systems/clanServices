{lib, ...}: {
  options = {
    # Mode scoping (specs/netif.md N4), the same setting on every
    # networking and cluster service.
    modes = (import ../mode-scope.nix {inherit lib;}).option;

    clusterInit = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Bootstrap the cluster. Exactly one server-role member per
        cluster must set this.
      '';
    };

    nodeLabels = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = ''
        Extra Kubernetes node labels for this machine, rendered as
        key=value strings.
      '';
    };

    # Topology labels (invariant 7): rendered as
    # topology.kubernetes.io/region|zone node labels. null (default) =
    # the cluster's instance name; a per-machine string overrides; the
    # empty string is an eval error.
    topology = {
      region = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "hel1";
        description = ''
          This machine's topology.kubernetes.io/region label. null
          defaults to the cluster's instance name; empty string is
          rejected at eval.
        '';
      };
      zone = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "hel1-dc2";
        description = ''
          This machine's topology.kubernetes.io/zone label. null defaults
          to the cluster's instance name; empty string is rejected at
          eval.
        '';
      };
    };
  };
}
