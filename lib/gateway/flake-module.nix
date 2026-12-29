# lib/gateway: the private implementation of the router service
# (specs/gateway.md G1): the modules are default.nix and its imports.
# This file registers the suites that run beside the service's own
# (services/router): the WAN link on fixtures, and a router that is a
# kube node.
{
  inputs,
  lib,
  self,
  ...
}: let
  kube = distro: {
    modules.${distro} = lib.modules.importApply (../../services + "/${distro}/default.nix") {inherit inputs;};
    exportInterfaces = {
      node_transport = ../node-transport-interface.nix;
      kube_cluster = ../kube-cluster/kube-cluster-interface.nix;
      tailnet = ../tailnet-interface.nix;
    };
  };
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
    # specs/gateway.md G25: a router that is a kube node (the home box)
    router-kube = {
      imports = [(import ./tests/vm/kube-router.nix {inherit inputs;})];
      clan = {
        modules =
          (kube "k3s").modules
          // {
            inherit (self.clan.modules) netif router;
          };
        exportInterfaces =
          (kube "k3s").exportInterfaces
          // {
            netif = ../../services/netif/netif-interface.nix;
            router = ../../services/router/router-interface.nix;
            fabric_origin = ../../services/routed-fabric/fabric-origin-interface.nix;
          };
      };
    };
    gateway-wan = {
      imports = [./tests/vm/wan.nix];
      clan.modules.netif = netif;
    };
  };
}
