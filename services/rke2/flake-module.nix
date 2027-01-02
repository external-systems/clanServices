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
    # `host-tuning` on its nodes (DP-H4).
    rke2-tailnet-tuned = {
      imports = [./tests/vm/tailnet-tuned.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale host-tuning netif;};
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
    # A cluster of one server; the bundle, the PKI, DNS and the datapath.
    rke2-single = {
      imports = [(import ./tests/vm/single.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The state beacon and the init decider (D78): a wiped init server
    # refuses, then rejoins.
    rke2-decider = {
      imports = [(import ./tests/vm/decider.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A Cilium patch upgrade under load, one node at a time.
    rke2-cilium-upgrade = {
      imports = [(import ./tests/vm/upgrade.nix {inherit lib inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # What a pod, a user, an admin and a local user may not do; the guards
    # come back when deleted or edited (specs/kube.md).
    rke2-guards = {
      imports = [./tests/vm/guards.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
  };
}
