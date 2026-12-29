{
  inputs,
  lib,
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
    tailnet = ../../lib/tailnet-interface.nix;
    fabric_origin = ../routed-fabric/fabric-origin-interface.nix;
  };
in {
  clan = {
    modules.edge = module;
    exportInterfaces.edge = ./edge-interface.nix;
  };

  perSystem = {pkgs, ...}: {
    checks.edge-flow-keeper = pkgs.runCommand "edge-flow-keeper-check" {nativeBuildInputs = [pkgs.python3 pkgs.python3Packages.flake8];} ''
      export FLOW_KEEPER=${./flow-keeper.py}
      # as writePython3 judges it
      flake8 --ignore=E501 "$FLOW_KEEPER"
      python3 ${./tests/test_flow_keeper.py} -v
      touch $out
    '';

    nix-unit.tests.edge = import ./tests/eval-tests.nix {
      inherit clanLib exportInterfaces lib module;
    };
  };
}
