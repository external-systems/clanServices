{
  inputs,
  self,
  lib,
  ...
}: let
  module = lib.modules.importApply ./default.nix {
    headscaleModule = inputs.org-pkgs.nixosModules.headscale_0_30;
  };
in {
  clan = {
    modules.headscale = module;
    exportInterfaces = {
      private_network = ../../lib/private-network-interface.nix;
      tailnet = ../../lib/tailnet-interface.nix;
    };
  };

  perSystem = {pkgs, ...}: {
    checks.headscale-relay-admission = pkgs.runCommand "headscale-relay-admission-check" {nativeBuildInputs = [pkgs.python3];} ''
      RELAY_ADMISSION=${./relay_admission.py} python3 ${./tests/test_relay_admission.py}
      touch $out
    '';
    checks.headscale-names = pkgs.runCommand "headscale-names-check" {nativeBuildInputs = [pkgs.python3];} ''
      NAMES=${./names.py} python3 ${./tests/test_names.py}
      touch $out
    '';
    nix-unit.tests.headscale = import ./tests/eval-tests.nix {
      inherit module lib;
      inherit (self.lib) exportInterfaces;
      ingressModule = self.clan.modules.ingress;
      clanLib = inputs.clan-core.lib;
    };
  };

  # D102 on real machines (specs/headscale.md §8): Headscale serving its
  # own TLS, the join, the tailnet, a subnet router behind the guards,
  # MagicDNS.
  clanTests = {
    headscale = {
      imports = [./tests/vm/default.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules.headscale = module;
      };
    };
    # D128: Headscale behind the machine's nginx, another site beside it
    headscale-nginx = {
      imports = [./tests/vm/nginx.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules.headscale = module;
      };
    };
    # D266, D267: the policy from the services' exports, the key command,
    # the MTU and a relay
    headscale-policy = {
      imports = [./tests/vm/policy.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules = {
          headscale = module;
          cluster-stub = ./tests/cluster-stub.nix;
        };
      };
    };
    # D268: the tailnet without its Headscale
    tailnet-headscale-down = {
      imports = [./tests/vm/down.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules.headscale = module;
      };
    };
    # D270: two relays, one of them on chosen addresses
    headscale-relays = {
      imports = [./tests/vm/relays.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules.headscale = module;
      };
    };
    # D265: clan-core's borgbackup takes and restores the server's state
    headscale-state = {
      imports = [./tests/vm/state.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules = {
          headscale = module;
          borgbackup = "${inputs.clan-core}/clanServices/borgbackup";
        };
      };
    };
    # D212: Headscale behind an `ingress` instance on another machine
    headscale-ingress = {
      imports = [./tests/vm/ingress.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules = {
          headscale = module;
          inherit (self.clan.modules) ingress netif;
          lan-network = lib.modules.importApply ../../tests/lan-network.nix {clanLib = inputs.clan-core.lib;};
        };
      };
    };
    # D285, D286: on one machine, with CrowdSec's bans for SSH too
    headscale-front = {
      imports = [./tests/vm/front.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules = {
          headscale = module;
          inherit (self.clan.modules) ingress netif;
          lan-network = lib.modules.importApply ../../tests/lan-network.nix {clanLib = inputs.clan-core.lib;};
        };
      };
    };
  };
}
