{
  inputs,
  lib,
  self,
  ...
}: let
  clanLib = inputs.clan-core.lib;
  module = lib.modules.importApply ./default.nix {
    inherit clanLib;
    traefikFor = system: inputs.org-pkgs.packages.${system}.traefik;
  };
in {
  clan = {
    modules.ingress = module;
    exportInterfaces = {
      ingress = ./ingress-interface.nix;
      ingress_backend = ./ingress-backend-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.ingress = import ./tests/eval-tests.nix {
      inherit clanLib lib module;
      inherit (self.lib) exportInterfaces;
      netifModule = self.clan.modules.netif;
    };
  };

  # Step 3 (specs/ingress.md §15): one instance, no cluster, on real
  # machines.
  clanTests.ingress-host = {
    imports = [./tests/vm/host.nix];
    clan = {
      inherit (self.lib) exportInterfaces;
      modules = {
        ingress = module;
        inherit (self.clan.modules) netif site;
      };
    };
  };
}
