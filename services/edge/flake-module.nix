{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {};
  clanLib = inputs.clan-core.lib;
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
      inherit clanLib lib module;
      exportInterfaces = import ../../lib/export-interfaces.nix;
      headscaleModule = self.clan.modules.headscale;
    };
  };
}
