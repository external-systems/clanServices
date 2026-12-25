{
  inputs,
  lib,
  self,
  ...
}: let
  clanLib = inputs.clan-core.lib;
  module = lib.modules.importApply ./default.nix {inherit clanLib;};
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
}
