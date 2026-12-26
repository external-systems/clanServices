{
  inputs,
  self,
  lib,
  ...
}: let
  module = ./default.nix;
in {
  clan = {
    modules.wireguard-mesh = module;
    exportInterfaces.private_network = ../../lib/private-network-interface.nix;
  };

  perSystem = _: {
    nix-unit.tests.wireguard-mesh = import ./tests/eval-tests.nix {
      inherit module lib;
      inherit (self.lib) exportInterfaces;
      ingressModule = self.clan.modules.ingress;
      clanLib = inputs.clan-core.lib;
    };
  };

  # D226, D227: a hub, two peers behind a router, one the hub dials, and
  # `ingress` with its backends over the mesh
  clanTests.wireguard-mesh = {
    imports = [./tests/vm/default.nix];
    clan = {
      inherit (self.lib) exportInterfaces;
      modules = {
        wireguard-mesh = module;
        inherit (self.clan.modules) ingress netif;
      };
    };
  };
}
