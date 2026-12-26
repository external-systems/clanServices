{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {clanLib = inputs.clan-core.lib;};
  clanLib = inputs.clan-core.lib;
  exportInterfaces = {
    ingress = ../ingress/ingress-interface.nix;
    floating_ip = ./floating-ip-interface.nix;
    edge = ../edge/edge-interface.nix;
    netif = ../netif/netif-interface.nix;
    node_transport = ../../lib/node-transport-interface.nix;
    kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
    fabric_origin = ../routed-fabric/fabric-origin-interface.nix;
  };
in {
  clan = {
    modules.floating-ip = module;
    exportInterfaces.floating_ip = ./floating-ip-interface.nix;
  };

  perSystem = {pkgs, ...}: {
    nix-unit.tests.floating-ip = import ./tests/eval-tests.nix {
      inherit clanLib lib module exportInterfaces;
      edgeModule = self.clan.modules.edge;
    };
    # with an entry machine outside the cluster (D219)
    nix-unit.tests.floating-ip-ingress = import ./tests/ingress-eval-tests.nix {
      inherit clanLib lib module;
      inherit (self.lib) exportInterfaces;
      ingressModule = self.clan.modules.ingress;
    };

    # The provider contract (specs/floating-ip.md §5): every command and
    # failure case of both built-in providers against the mock API.
    # Anyone who writes a provider runs the same test.
    checks.floating-ip-contract =
      pkgs.runCommand "floating-ip-contract" {
        nativeBuildInputs = [pkgs.python3];
      } ''
        python3 ${./floating_ip/contract_test.py} ${./floating_ip} | tee $out
      '';

    # The decider's rules (specs/floating-ip.md §4) against a fake
    # world: the anchor is put back every tick, a failed move keeps an
    # entry another address still needs, bad provider output backs off,
    # the Lease expires on the candidate's own clock, an unhealthy holder
    # never moves. Each case with its control.
    checks.floating-ip-decider =
      pkgs.runCommand "floating-ip-decider" {
        nativeBuildInputs = [pkgs.python3];
      } ''
        python3 ${./floating_ip/decider_test.py} ${./floating_ip} | tee $out
      '';
  };

  # DP-K22 on real machines, with the mock provider: a rollout and an
  # outage of the cluster or the provider move nothing; an unhealthy or
  # dead holder loses the address to a healthy candidate.
  clanTests.floating-ip-ingress = {
    imports = [./tests/vm/ingress.nix];
    clan = {
      inherit (self.lib) exportInterfaces;
      modules = {
        inherit (self.clan.modules) k3s netif site ingress;
        floating-ip = module;
      };
    };
  };
  clanTests.floating-ip = {
    imports = [./tests/vm/default.nix];
    clan = {
      modules = {
        inherit (self.clan.modules) k3s netif edge;
        floating-ip = module;
      };
      inherit exportInterfaces;
    };
  };
}
