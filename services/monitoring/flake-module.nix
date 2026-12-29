{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {clanLib = inputs.clan-core.lib;};
  clanLib = inputs.clan-core.lib;
in {
  clan.modules.monitoring = module;

  perSystem = _: {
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

  # specs/host-services.md §9: the targets are up, pods push through an
  # outage, nothing else is reachable.
  clanTests.monitoring = {
    imports = [./tests/vm/default.nix];
    clan = {
      modules = {
        inherit (self.clan.modules) k3s;
        monitoring = module;
      };
      exportInterfaces = {
        host_service = ../../lib/host-service-interface.nix;
        node_transport = ../../lib/node-transport-interface.nix;
        kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
        tailnet = ../../lib/tailnet-interface.nix;
        router = ../router/router-interface.nix;
      };
    };
  };
}
