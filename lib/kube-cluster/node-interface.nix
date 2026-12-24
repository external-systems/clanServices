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

    # Rendered as the distro's `node-taint` (the kubelet's
    # --register-with-taints): applied when the node registers.
    nodeTaints = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            key = lib.mkOption {
              # a qualified name; the prefixes Kubernetes, the cloud
              # controllers and Cilium manage are refused (DP-K16: no
              # node keeps a cloud startup taint)
              type = lib.types.addCheck (lib.types.strMatching "([a-z0-9]([-a-z0-9.]*[a-z0-9])?/)?[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?") (
                key: !(lib.any (prefix: lib.hasPrefix prefix key) ["node.kubernetes.io/" "node.cloudprovider.kubernetes.io/" "node.cilium.io/" "node-role.kubernetes.io/"])
              );
              example = "CriticalAddonsOnly";
              description = "The taint key. Keys under `node.kubernetes.io/`, `node.cloudprovider.kubernetes.io/`, `node.cilium.io/` and `node-role.kubernetes.io/` are refused: their owners set and remove them.";
            };
            value = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "([A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?)?");
              default = null;
              example = "true";
              description = "The taint value; null for none.";
            };
            effect = lib.mkOption {
              type = lib.types.enum [
                "NoSchedule"
                "PreferNoSchedule"
                "NoExecute"
              ];
              description = "What the taint does to pods that do not tolerate it.";
            };
          };
        }
      );
      default = [];
      example = [
        {
          key = "CriticalAddonsOnly";
          value = "true";
          effect = "NoExecute";
        }
      ];
      description = ''
        Taints of this machine's Kubernetes node, rendered as
        `node-taint` (`key=value:Effect`). The kubelet sets them when the
        node registers; a later change does not touch a registered node
        (`kubectl taint` it, or delete the node object and restart the
        distro). The bundle's own pods (Cilium, CoreDNS) tolerate
        `CriticalAddonsOnly`; keep at least one node that takes ordinary
        pods.
      '';
    };

    # specs/topolvm.md §3: per machine, so it has a name of its own (a
    # role's settings and a machine's share one interface, D181)
    nodeDeviceClasses = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?");
      default = [];
      example = ["ssd" "thin"];
      description = ''
        The TopoLVM device classes this machine has, by their names in
        `storage.topolvm.deviceClasses`. The machine then runs `lvmd` as
        a systemd service and the TopoLVM node plugin; its volume group
        (and thin pool) must exist, made by the machine's own disko
        config. A machine that names none runs neither.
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
