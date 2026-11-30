{
  inputs,
  lib,
  self,
  ...
}: let
  module = lib.modules.importApply ./default.nix {
    ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  };
  clanLib = inputs.clan-core.lib;
in rec {
  clan = {
    modules.routed-fabric = module;
    exportInterfaces = {
      node_transport = ../../lib/node-transport-interface.nix;
      netif = ../netif/netif-interface.nix;
      kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
      routed_fabric = ./routed-fabric-interface.nix;
      fabric_origin = ./fabric-origin-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.routed-fabric = import ./tests/eval-tests.nix {
      inherit
        clanLib
        inputs
        lib
        module
        self
        ;
      inherit (clan) exportInterfaces;
    };
  };

  clanTests = {
    # the fabric on a netif underlay (round 69 folded
    # `routed-fabric-netif` in)
    routed-fabric = {
      imports = [./tests/vm/default.nix];
      clan = clan // {modules = clan.modules // {inherit (self.clan.modules) netif;};};
    };
    # D77: transit tunnels, T00..T08 (owner O1)
    routed-fabric-transit = {
      imports = [./tests/vm/transit.nix];
      inherit clan;
    };
    # D73: a hostile actor against the guard and the link contracts
    hostile-fabric = {
      imports = [./tests/vm/hostile.nix];
      inherit clan;
    };
    # D75: a member that boots without its guard runs no FRR and holds
    # no BGP route; FRR starts by itself when the guard loads
    probe-fabric-a = {
      imports = [./tests/vm/probe-a.nix];
      inherit clan;
    };
    probe-fabric-b = {
      imports = [./tests/vm/probe-b.nix];
      inherit clan;
    };
    probe-fabric-eval = {
      imports = [./tests/vm/probe-eval.nix];
      clan = clan // {modules = clan.modules // {inherit (self.clan.modules) netif;};};
    };
    routed-fabric-fail-closed = {
      imports = [./tests/vm/fail-closed.nix];
      inherit clan;
    };
  };
}
