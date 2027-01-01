# lib/gateway: the private implementation of the router service
# (specs/gateway.md G1): the modules are default.nix and its imports.
# This file registers the suites that run beside the service's own
# (services/router): the WAN link on fixtures.
{
  inputs,
  lib,
  ...
}: let
  netif = lib.modules.importApply ../../services/netif/default.nix {
    ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  };
in {
  perSystem = {pkgs, ...}: {
    # specs/gateway.md G22, G44: the prefix hook's tables, rendered by the
    # real script from a sample configuration
    checks.router-prefix = pkgs.runCommand "router-prefix-check" {nativeBuildInputs = [pkgs.python3];} ''
      python3 ${./tests/router-prefix-check.py} ${./router-prefix.py} | tee $out
      grep -x ROUTER_PREFIX_CHECK_OK $out >/dev/null
    '';
  };

  clanTests = {
    gateway-wan = {
      imports = [./tests/vm/wan.nix];
      clan.modules.netif = netif;
    };
  };
}
