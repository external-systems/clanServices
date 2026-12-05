{
  inputs,
  lib,
  ...
}: let
  module = ./default.nix;
in {
  clan.modules.remote-builder = module;

  perSystem = _: {
    nix-unit.tests.remote-builder = import ./tests/eval-tests.nix {
      inherit module lib;
      clanLib = inputs.clan-core.lib;
    };
  };

  # DP-B1 to DP-B4 on real machines: the forged path, two instances
  # beside the machine sshd, the hardened sshd, the slice.
  clanTests.remote-builder = {
    imports = [./tests/vm/default.nix];
    clan.modules.remote-builder = module;
  };
}
