# The shared guards (lib/guards): their nix-unit tests and their VM suite.
{lib, ...}: {
  clanTests.guards = ./tests/vm/default.nix;

  perSystem = {pkgs, ...}: {
    nix-unit.tests.guards = import ./tests/eval-tests.nix {inherit lib pkgs;};
  };
}
