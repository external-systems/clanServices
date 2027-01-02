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
    modules.k3s = module;
    exportInterfaces = {
      kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
      tailnet = ../../lib/tailnet-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.k3s = import ./tests/eval-tests.nix {
      inherit
        lib
        clanLib
        module
        self
        inputs
        ;
      inherit (clan) exportInterfaces;
    };
  };

  clanTests = {
    # A cluster on the clan's tailnet (specs/tailnet-services.md §5):
    # addresses found at run time, and a tailnet machine that is no member.
    k3s-tailnet-join = {
      imports = [(import ./tests/vm/tailnet-join.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Its guards under attack (§8).
    k3s-tailnet-hostile = {
      imports = [(import ./tests/vm/tailnet-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Cilium's HTTP and DNS rules on it (DP-K27).
    k3s-tailnet-l7 = {
      imports = [./tests/vm/tailnet-l7.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # `host-tuning` on its nodes (DP-H4).
    k3s-tailnet-tuned = {
      imports = [./tests/vm/tailnet-tuned.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale host-tuning netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Three servers, the third added later, the first lost.
    k3s-tailnet-ha = {
      imports = [(import ./tests/vm/tailnet-ha.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Public addresses: an entry spreads them over the nodes (§6).
    k3s-tailnet-entry = {
      imports = [(import ./tests/vm/tailnet-entry.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The same with nodes that are entries, and the addresses move.
    k3s-tailnet-entry-node = {
      imports = [(import ./tests/vm/tailnet-entry-node.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # `floating-ip` tells the entries who holds the addresses.
    k3s-tailnet-floating-ip = {
      imports = [(import ./tests/vm/tailnet-floating-ip.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge floating-ip headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The pool of the tailnet's people (D302).
    k3s-tailnet-private = {
      imports = [(import ./tests/vm/tailnet-private.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Workers made from an image come and go, and nobody is told (§9).
    k3s-tailnet-elastic = {
      imports = [(import ./tests/vm/tailnet-elastic.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A worker that boots the image file itself.
    k3s-tailnet-elastic-image = let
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
    # Their tunnel under attack (§8).
    k3s-tailnet-entry-hostile = {
      imports = [(import ./tests/vm/tailnet-entry-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The same for a machine that is an entry and a node.
    k3s-tailnet-entry-node-hostile = {
      imports = [(import ./tests/vm/tailnet-entry-node-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A cluster of one server; the bundle, the PKI, DNS and the datapath.
    k3s-single = {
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
    k3s-decider = {
      imports = [(import ./tests/vm/decider.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A Cilium patch upgrade under load, one node at a time.
    k3s-cilium-upgrade = {
      imports = [(import ./tests/vm/upgrade.nix {inherit lib inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # TopoLVM (specs/topolvm.md §8). A cluster scores nodes by free space
    # in one way (D175), so there are two suites of one body: the
    # scheduler's `StorageCapacityScoring` gate, and the TopoLVM scheduler
    # with the pod webhook.
    k3s-topolvm = {
      imports = [./tests/vm/topolvm.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    k3s-topolvm-extender = {
      imports = [./tests/vm/topolvm-extender.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A cluster that exists in one mode of its machine only (specs/netif.md
    # N4, U2).
    k3s-modes = {
      imports = [(import ./tests/vm/modes.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale modes netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # What a pod, a user, an admin and a local user may not do; the guards
    # come back when deleted or edited (specs/kube.md).
    k3s-guards = {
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
