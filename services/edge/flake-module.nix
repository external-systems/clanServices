{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {
    ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  };
  clanLib = inputs.clan-core.lib;
  exportInterfaces = {
    edge = ./edge-interface.nix;
    node_transport = ../../lib/node-transport-interface.nix;
    kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
    fabric_origin = ../routed-fabric/fabric-origin-interface.nix;
  };
in {
  clan = {
    modules.edge = module;
    exportInterfaces.edge = ./edge-interface.nix;
  };

  perSystem = _: {
    nix-unit.tests.edge = import ./tests/eval-tests.nix {
      inherit clanLib lib module;
      inherit (self.clan.modules) netif nat-gateway;
      exportInterfaces =
        exportInterfaces
        // {
          netif = ../netif/netif-interface.nix;
          nat_gateway = ../nat-gateway/nat-gateway-interface.nix;
        };
    };
  };
}
