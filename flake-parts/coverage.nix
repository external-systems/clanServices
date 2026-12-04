# Every clan service in `clan.modules` has a nix-unit suite in
# `tests.systems.<system>.<moduleName>` that RUNS tests (DP-T4): the check
# counts the test leaves, so an empty suite and a mistyped test name
# fail. The counting is tests/coverage-lib.nix; its self-test is the
# nix-unit suite `coverage`.
{
  lib,
  self,
  ...
}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    coverage = import ../tests/coverage-lib.nix {inherit lib;};
  in {
    nix-unit.tests.coverage = import ../tests/coverage-tests.nix {inherit lib;};

    checks.coverage = let
      services = builtins.attrNames self.clan.modules;
      tests = self.tests.systems.${system};
      problems = coverage.problems services tests;
    in
      if problems != []
      then
        throw ''
          checks.coverage on ${system}:
          ${lib.concatMapStringsSep "\n" (line: "  - ${line}") problems}

          Every service in `clan.modules` needs nix-unit tests registered at
          `tests.systems.${system}.<moduleName>` (perSystem
          `nix-unit.tests.<moduleName>` in the service's flake-module.nix;
          services/netif is an example). A test is an attribute set with
          `expr` and `expected` whose name starts with `test`.
        ''
      else
        pkgs.runCommand "service-test-coverage-${system}"
        {
          covered = lib.concatMapStringsSep "\n" (name: "  - ${name}: ${toString (coverage.report tests.${name}).count} tests") services;
        }
        ''
          echo "All ${toString (builtins.length services)} clan services have nix-unit tests on ${system}:"
          echo "$covered"
          touch $out
        '';
  };
}
