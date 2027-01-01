{
  inputs,
  self,
  lib,
  ...
}: let
  module = ./default.nix;
in {
  clan.modules.mdmesh = module;

  perSystem = _: {
    nix-unit.tests.mdmesh = import ./tests/eval-tests.nix {
      inherit module lib;
      inherit (self.lib) exportInterfaces;
      inherit (self.clan.modules) ingress netif;
      clanLib = inputs.clan-core.lib;
    };
  };

  # specs/mdmesh.md: the entry on another machine than the containers
  clanTests.mdmesh = {
    imports = [./tests/vm/default.nix];
    clan = {
      inherit (self.lib) exportInterfaces;
      modules = {
        mdmesh = module;
        inherit (self.clan.modules) ingress netif;
        lan-network = lib.modules.importApply ../../tests/lan-network.nix {clanLib = inputs.clan-core.lib;};
      };
    };
  };
}
