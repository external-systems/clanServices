{
  inputs,
  self,
  lib,
  ...
}: let
  module = ./default.nix;
in {
  clan.modules.attic = module;

  perSystem = _: {
    nix-unit.tests.attic = import ./tests/eval-tests.nix {
      inherit module lib;
      clanLib = inputs.clan-core.lib;
    };
  };

  # D121 and D122 on real machines (specs/attic.md §8): the server joins
  # its own tailnet tagged, a CI node pushes, a client pulls, and the
  # CI tag reaches the cache port and nothing else.
  clanTests.attic = {
    imports = [./tests/vm/default.nix];
    clan = {
      inherit (self.lib) exportInterfaces;
      modules = {
        attic = module;
        inherit (self.clan.modules) headscale;
      };
    };
  };
}
