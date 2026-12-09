# lib/gateway: the private shared implementation of the router and
# nat-gateway services (specs/gateway.md G1): the modules are
# default.nix and its imports. This file registers the suites that still
# run on fixtures (the WAN link, IPv6-only hosts and clusters behind a
# provider's NAT64) and the <distro>-clat suites, which run on the
# services. The services' own suites are registered in
# services/nat-gateway and services/router.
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
    };
  };
  # the join cluster on an IPv6-only netif underlay (the former
  # <distro>-join folded in; rke2 under the CIS profile, the former
  # rke2-cis; k3s with the FRR failure phases last, the former
  # k3s-frr-failure)
  v6only = distro: {
    imports = [(import ./tests/vm/v6only-join.nix {inherit lib inputs distro;})];
    clan = {
      modules = (kube distro).modules // {inherit (self.clan.modules) netif;};
      exportInterfaces = (kube distro).exportInterfaces // {netif = ../../services/netif/netif-interface.nix;};
    };
  };
  # specs/gateway.md G5: the CLAT link is a Cilium device; the services
  # render everything (G1)
  clat = distro: {
    imports = [(import ./tests/vm/kube-clat.nix {inherit inputs distro;})];
    clan = {
      modules =
        (kube distro).modules
        // {
          inherit (self.clan.modules) netif nat-gateway;
        };
      exportInterfaces =
        (kube distro).exportInterfaces
        // {
          netif = ../../services/netif/netif-interface.nix;
          nat_gateway = ../../services/nat-gateway/nat-gateway-interface.nix;
        };
    };
  };
  netif = lib.modules.importApply ../../services/netif/default.nix {
    ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  };
in {
  # specs/gateway.md §4.2: the CLAT follower's rule, simulated on
  # the real script against a fake clock, beacons and Jool. Pure Python
  # in the build sandbox: no VM.
  perSystem = {pkgs, ...}: {
    checks.clat-follow = pkgs.runCommand "clat-follow-sim" {nativeBuildInputs = [pkgs.python3];} ''
      python3 ${./tests/clat-follow-sim.py} ${./clat-follow.py} | tee $out
      grep -x CLAT_FOLLOW_SIM_OK $out >/dev/null
    '';
    # specs/gateway.md G22, G44: the prefix hook's tables, rendered by the
    # real script from a sample configuration
    checks.router-prefix = pkgs.runCommand "router-prefix-check" {nativeBuildInputs = [pkgs.python3];} ''
      python3 ${./tests/router-prefix-check.py} ${./router-prefix.py} | tee $out
      grep -x ROUTER_PREFIX_CHECK_OK $out >/dev/null
    '';
  };

  clanTests = {
    k3s-v6only = v6only "k3s";
    rke2-v6only = v6only "rke2";
    k3s-clat = clat "k3s";
    rke2-clat = clat "rke2";
    # specs/gateway.md §3.1: a gateway that is a kube node
    nat-gateway-kube = {
      imports = [(import ./tests/vm/kube-gateway.nix {inherit inputs;})];
      inherit ((clat "k3s")) clan;
    };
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
    netif-v6only = {
      imports = [./tests/vm/v6only-host.nix];
      clan.modules.netif = netif;
    };
    gateway-wan = {
      imports = [./tests/vm/wan.nix];
      clan.modules.netif = netif;
    };
  };
}
