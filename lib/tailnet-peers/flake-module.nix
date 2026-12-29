# tailnet-peers (lib/tailnet-peers): its unit tests and its VM suite.
{
  self,
  lib,
  ...
}: {
  clanTests.tailnet-peers = {
    imports = [./tests/vm/default.nix];
    clan = {
      inherit (self.lib) exportInterfaces;
      modules = {
        inherit (self.clan.modules) headscale;
        cluster-stub = ../../services/headscale/tests/cluster-stub.nix;
      };
    };
  };

  perSystem = {pkgs, ...}: {
    nix-unit.tests.tailnet-peers = import ./tests/eval-tests.nix {inherit lib pkgs;};

    checks.tailnet-peers = pkgs.runCommand "tailnet-peers-check" {nativeBuildInputs = [pkgs.python3];} ''
      cp ${./tailnet-peers.py} tailnet_peers.py
      cp ${./tests/test_tailnet_peers.py} test_tailnet_peers.py
      python3 -m unittest -v test_tailnet_peers
      touch $out
    '';
  };
}
