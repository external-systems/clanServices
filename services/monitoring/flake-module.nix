{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {clanLib = inputs.clan-core.lib;};
  clanLib = inputs.clan-core.lib;
in {
  clan = {
    modules.monitoring = module;
    # what the server opens to a cluster's pods, and what it scrapes
    exportInterfaces.host_service = ../../lib/host-service-interface.nix;
  };

  perSystem = {pkgs, ...}: {
    checks.monitoring-tailnet = pkgs.runCommand "monitoring-tailnet-check" {nativeBuildInputs = [pkgs.python3];} ''
      cp ${./tailnet.py} tailnet.py
      cp ${./tests/test_tailnet.py} test_tailnet.py
      python3 -m unittest -v test_tailnet
      touch $out
    '';
    nix-unit.tests.monitoring = import ./tests/eval-tests.nix {
      inherit clanLib lib module;
      exportInterfaces = {
        host_service = ../../lib/host-service-interface.nix;
        node_transport = ../../lib/node-transport-interface.nix;
        kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
        tailnet = ../../lib/tailnet-interface.nix;
        router = ../router/router-interface.nix;
      };
    };
  };

  # Over the clan's tailnet, with an elastic worker (D284).
  clanTests.monitoring-tailnet = {
    imports = [./tests/vm/tailnet.nix];
    clan = {
      modules = {
        inherit (self.clan.modules) headscale k3s netif;
        monitoring = module;
      };
      inherit (self.lib) exportInterfaces;
    };
  };

  # People: the policy, the API's own gate, Kubernetes and Grafana (D301)
  clanTests.tailnet-people = {
    imports = [./tests/vm/people.nix];
    clan = {
      modules = {
        inherit (self.clan.modules) headscale k3s netif;
        monitoring = module;
      };
      inherit (self.lib) exportInterfaces;
    };
  };
}
