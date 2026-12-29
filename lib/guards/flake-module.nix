# The shared guards (lib/guards): their nix-unit tests and their VM suite.
{lib, ...}: {
  clanTests.guards = ./tests/vm/default.nix;

  perSystem = {pkgs, ...}: {
    nix-unit.tests.guards = import ./tests/eval-tests.nix {inherit lib pkgs;};

    checks.guards-source-filter = pkgs.runCommand "guards-source-filter-check" {nativeBuildInputs = [pkgs.python3];} ''
      export SOURCE_FILTER=${./source-filter.py}
      python3 ${./tests/test_source_filter.py} -v
      touch $out
    '';
  };
}
