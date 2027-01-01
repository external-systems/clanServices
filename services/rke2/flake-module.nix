{
  self,
  inputs,
  lib,
  ...
}: let
  module = lib.modules.importApply ./default.nix {inherit inputs;};
  clanLib = inputs.clan-core.lib;
in rec {
  clan = {
    modules.rke2 = module;
    exportInterfaces = {
      # D58/D72: the NEUTRAL node_transport schemaVersion 1 seam that a
      # native transport provider (routed-fabric, or any third-party
      # router) exports. rke2 consumes ONLY this export.
      node_transport = ../../lib/node-transport-interface.nix;
      kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
      tailnet = ../../lib/tailnet-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.rke2 = import ./tests/eval-tests.nix {
      inherit
        lib
        clanLib
        module
        inputs
        self
        ;
      inherit (clan) exportInterfaces;
    };
  };

  clanTests = {
    rke2-single = {
      imports = [./tests/vm/single.nix];
      inherit clan;
    };
    # The join cluster (a server and an agent of two machine classes)
    # on a dual-stack netif underlay, under the CIS profile (D78; the
    # former rke2-cis).
    rke2-join = {
      imports = [(import ./tests/vm/join.nix {inherit lib inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    # Hostile actors against the cluster: an outsider on the node LAN
    # and on a Cilium device LAN, fabric leaves outside the cluster
    # (client, member, admin), a pod, a local user, a cluster admin;
    # and the host services: a member that scrapes, pods that push to a
    # member and to a node (specs/kube.md, specs/host-services.md).
    # Every verdict has a positive control.
    # A Cilium patch upgrade under load, one node at a time, through the
    # proposed cilium.version (round 6).
    rke2-cilium-upgrade = {
      imports = [./tests/vm/upgrade.nix];
      inherit clan;
    };
    # A cluster on the clan's tailnet (specs/tailnet-services.md §5).
    rke2-tailnet-join = {
      imports = [(import ./tests/vm/tailnet-join.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The same under attack (§8).
    rke2-tailnet-hostile = {
      imports = [(import ./tests/vm/tailnet-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Cilium's HTTP and DNS rules on it (DP-K27).
    rke2-tailnet-l7 = {
      imports = [./tests/vm/tailnet-l7.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Three servers, the third added later, the first lost.
    rke2-tailnet-ha = {
      imports = [(import ./tests/vm/tailnet-ha.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Public addresses, with nodes that are entries (§6).
    rke2-tailnet-entry-node = {
      imports = [(import ./tests/vm/tailnet-entry-node.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Workers made from an image come and go (§9).
    rke2-tailnet-elastic = {
      imports = [(import ./tests/vm/tailnet-elastic.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A worker that boots the image file itself.
    rke2-tailnet-elastic-image = let
      suite =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    in {
      imports = [
        (import ./tests/vm/tailnet-elastic-image.nix {
          inherit lib;
          imageModule = inputs.org-pkgs.nixosModules.hcloud-image-build;
          configurationsOf = args:
            (inputs.clan-core.lib.clan (suite
              // args
              // {
                self = {};
                inventory = args.inventory // {meta = args.inventory.meta // {name = "suite";};};
                machines = lib.mapAttrs (_: _: {nixpkgs.hostPlatform = "x86_64-linux";}) args.inventory.machines;
              }))
            .config
            .nixosConfigurations;
        })
      ];
      clan = suite;
    };
    rke2-hostile = {
      imports = [./tests/vm/hostile.nix];
      inherit clan;
    };
    # Edge ECMP on the service code: a floating entry on two borders,
    # spread over the backends (specs/edge-ecmp.md).
    rke2-edge = {
      imports = [./tests/vm/edge.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif edge;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              edge = ../edge/edge-interface.nix;
            };
        };
    };
    rke2-ha = {
      imports = [./tests/vm/ha.nix];
      inherit clan;
    };
    # The state beacon and the init decider (D78): the same three
    # servers as rke2-ha; a wiped init server refuses, then rejoins.
    rke2-decider = {
      imports = [./tests/vm/decider.nix];
      inherit clan;
    };
    # The nodes' underlay is a netif link (the data-plane-netif suite
    # was folded in, D78).
    rke2-data-plane = {
      imports = [(import ./tests/vm/data-plane.nix {inherit inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    # ClusterMesh on three clusters: selective peers,
    # placement, ETP Local, Hubble (the former rke2-clustermesh
    # folded in).
    rke2-clustermesh-selective = {
      imports = [./tests/vm/clustermesh-selective.nix];
      inherit clan;
    };
  };
}
