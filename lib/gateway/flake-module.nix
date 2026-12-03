# lib/gateway: the private shared implementation of the router and
# nat-gateway services (specs/gateway.md G1): the modules are
# default.nix and its imports. This file registers the suites that still
# run on fixtures (dual WAN, the WAN link, IPv6-only hosts and clusters
# behind a provider's NAT64, the mapped CLAT alternative) and the
# <distro>-clat suites, which run on the services. The services' own suites are registered in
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
  v6only = distro: {
    imports = [(import ./tests/vm/v6only-join.nix {inherit lib inputs distro;})];
    clan = kube distro;
  };
  # mapped = false: the decided design of specs/gateway.md G5 (the CLAT
  # link is a Cilium device). true: the documented alternative.
  clat = distro: mapped: {
    imports = [
      (import ./tests/vm/kube-clat.nix {
        inherit inputs distro mapped;
        # the decided design runs on the services (§14.1 point 1); the
        # documented alternative keeps its fixtures
        service = !mapped;
      })
    ];
    clan =
      if mapped
      then kube distro
      else {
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
  # specs/gateway.md §17 (G2): the CLAT follower's rule, simulated on
  # the real script against a fake clock, beacons and Jool. Pure Python
  # in the build sandbox: no VM.
  perSystem = {pkgs, ...}: {
    checks.clat-follow = pkgs.runCommand "clat-follow-sim" {nativeBuildInputs = [pkgs.python3];} ''
      python3 ${./tests/clat-follow-sim.py} ${./clat-follow.py} | tee $out
      grep -x CLAT_FOLLOW_SIM_OK $out >/dev/null
    '';
  };

  clanTests = {
    k3s-v6only = v6only "k3s";
    rke2-v6only = v6only "rke2";
    k3s-clat = clat "k3s" false;
    rke2-clat = clat "rke2" false;
    k3s-clat-mapped = clat "k3s" true;
    # specs/gateway.md §14.5 point 5: a gateway that is a kube node
    nat-gateway-kube = {
      imports = [(import ./tests/vm/kube-gateway.nix {inherit inputs;})];
      inherit ((clat "k3s" false)) clan;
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
    # round 5: a throwaway probe (edge ECMP to host services)
    probe-edge-hosts.imports = [(import ./tests/vm/probe-edge-hosts.nix {inherit inputs;})];
    # round 5: a throwaway probe (FRR bgpd abort when a peer comes back)
    probe-bgp-return.imports = [(import ./tests/vm/probe-bgp-return.nix {inherit inputs lib;})];
    # round 6: a throwaway probe (pods reach host services, hosts scrape pods)
    probe-host-services.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "net";
      })
    ];
    probe-host-services-rke2.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "net";
        distro = "rke2";
      })
    ];
    probe-coexist.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "coexist";
      })
    ];
    probe-coexist-rke2.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "coexist";
        distro = "rke2";
      })
    ];
    probe-monitoring.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "monitoring";
      })
    ];
    probe-podman.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "podman";
      })
    ];
    probe-podman-rke2.imports = [
      (import ./tests/vm/probe-host-services.nix {
        inherit inputs lib;
        part = "podman";
        distro = "rke2";
      })
    ];
  };
}
