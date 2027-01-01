{
  lib,
  inputs,
  ...
}: let
  kube = import ./default.nix {inherit lib;};
in {
  # Fleet-wide kube-cluster assertions (§6.2): computed from the
  # kube_cluster exports as clan.checks. Vacuous for this flake's own
  # (inventory-less) clan; consumers wire the same module into their clan
  # (`clan.imports`), and the eval-test throwaway clans import it too.
  clan.imports = [kube.fleetChecksModule];

  # DP-E1: the same checks for every consumer: flakeModules.default
  # wires them in, or without flake-parts:
  #   clan.imports = [inputs.clanServices.lib.fleetChecksModule];
  flake.lib.fleetChecksModule = kube.fleetChecksModule;

  perSystem = {pkgs, ...}: {
    nix-unit.tests.kube-cluster = import ./tests/eval-tests.nix {
      inherit lib inputs pkgs;
    };

    checks.kube-tailnet-node = pkgs.runCommand "kube-tailnet-node-check" {nativeBuildInputs = [pkgs.python3];} ''
      export TAILNET_NODE=${./tailnet-node.py}
      python3 ${./tests/test_tailnet_node.py} -v
      touch $out
    '';
    checks.kube-private-routes = pkgs.runCommand "kube-private-routes-check" {nativeBuildInputs = [pkgs.python3];} ''
      export PRIVATE_ROUTES=${./private-routes.py}
      python3 ${./tests/test_private_routes.py} -v
      touch $out
    '';
  };
}
