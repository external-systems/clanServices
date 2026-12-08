{
  self,
  inputs,
  lib,
  ...
}: let
  module = ./default.nix;
in {
  clan.modules.host-tuning = module;

  perSystem = _: {
    nix-unit.tests.host-tuning = import ./tests/eval-tests.nix {
      inherit module lib;
      clanLib = inputs.clan-core.lib;
    };
  };

  # DP-H4: the settings reach the kernel and the links, a shaped link
  # survives an IfState reapply, a hot-plugged link is tuned
  clanTests.host-tuning = {
    imports = [./tests/vm/default.nix];
    clan = {
      modules = {
        host-tuning = module;
        inherit (self.clan.modules) netif;
      };
      exportInterfaces.netif = ../netif/netif-interface.nix;
    };
  };
}
