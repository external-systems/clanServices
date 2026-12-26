{
  inputs,
  self,
  lib,
  ...
}: let
  module = ./default.nix;
in {
  clan = {
    modules.headscale = module;
    exportInterfaces.private_network = ../../lib/private-network-interface.nix;
  };

  perSystem = _: {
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
    # D212: Headscale behind an `ingress` instance on another machine
    headscale-ingress = {
      imports = [./tests/vm/ingress.nix];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules = {
          headscale = module;
          inherit (self.clan.modules) ingress netif site;
        };
      };
    };
  };
}
