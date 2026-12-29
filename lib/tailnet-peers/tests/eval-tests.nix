# lib/tailnet-peers evaluates to one daemon, and to nothing without a query.
{
  lib,
  pkgs,
}: let
  eval = module:
    (import (pkgs.path + "/nixos/lib/eval-config.nix") {
      system = null;
      modules = [
        ../default.nix
        {
          nixpkgs.hostPlatform = "x86_64-linux";
          system.stateVersion = "26.05";
        }
        module
      ];
    }).config;
  query.clanServices.tailnetPeers.queries.api.tags = ["tag:prod-server"];
  failed = config: lib.filter (lib.hasPrefix "tailnet-peers") (map (a: a.message) (lib.filter (a: !a.assertion) config.assertions));
in {
  test_offWithoutAQuery = {
    expr = (eval {}).systemd.services ? tailnet-peers;
    expected = false;
  };
  test_notBoundToTailscaled = let
    unit = (eval (query // {services.tailscale.enable = true;})).systemd.services.tailnet-peers;
  in {
    expr = {
      inherit (unit) wants after requires partOf bindsTo;
      type = unit.serviceConfig.Type;
    };
    expected = {
      wants = ["tailscaled.service"];
      after = ["tailscaled.service"];
      requires = [];
      partOf = [];
      bindsTo = [];
      type = "notify";
    };
  };
  test_needsATailnet = {
    expr = lib.length (failed (eval query));
    expected = 1;
  };
}
