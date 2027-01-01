{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {clanLib = inputs.clan-core.lib;};
in {
  clan = {
    modules.router = module;
    exportInterfaces = {
      router = ./router-interface.nix;
      fabric_origin = ../../lib/fabric-origin-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.router = import ./tests/eval-tests.nix {
      inherit module lib;
      clanLib = inputs.clan-core.lib;
      netifModule = self.clan.modules.netif;
      exportInterfaces = {
        netif = ../netif/netif-interface.nix;
        router = ./router-interface.nix;
        fabric_origin = ../../lib/fabric-origin-interface.nix;
      };
    };
  };

  # The service on the router of gateway-router: the same proofs on the
  # code a machine runs (specs/gateway.md §8, G1), then the hostile
  # phases on the same boot (§8.3).
  clanTests.router = {
    imports = [./tests/vm/default.nix];
    clan = {
      modules = {
        router = module;
        inherit (self.clan.modules) netif;
      };
      exportInterfaces = {
        netif = ../netif/netif-interface.nix;
        router = ./router-interface.nix;
        fabric_origin = ../../lib/fabric-origin-interface.nix;
      };
    };
  };
}
