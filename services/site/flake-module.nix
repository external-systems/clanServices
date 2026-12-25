{
  self,
  inputs,
  lib,
  ...
}: let
  module = lib.modules.importApply ./default.nix {
    ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  };
in rec {
  clan = {
    modules.site = module;
    exportInterfaces = {
      node_transport = ../../lib/node-transport-interface.nix;
      netif = ../netif/netif-interface.nix;
      site_gateway = ../../lib/site-gateway-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.site = import ./tests/eval-tests.nix {
      inherit module lib self;
      clanLib = inputs.clan-core.lib;
      exportInterfaces = clan.exportInterfaces // {edge = ../edge/edge-interface.nix;};
    };
  };

  # The site's VM suites are the clusters that run on it: `k3s-native-lan`
  # and `k3s-native-hcloud`
  # (services/k3s/flake-module.nix; specs/site.md §9).
}
