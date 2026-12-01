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
    # probes D and E (2026-11-30): two sites, one spine each
    probe-paths-d = {
      imports = [(import ./tests/vm/probe-paths.nix "d")];
      inherit clan;
    };
    probe-paths-d2 = {
      imports = [(import ./tests/vm/probe-paths.nix "d2")];
      inherit clan;
    };
    probe-paths-e = {
      imports = [(import ./tests/vm/probe-paths.nix "e")];
      inherit clan;
    };
    probe-paths-k = {
      imports = [(import ./tests/vm/probe-paths.nix "k")];
      inherit clan;
    };
    probe-paths-s = {
      imports = [(import ./tests/vm/probe-paths.nix "s")];
      inherit clan;
    };
    probe-paths-s2 = {
      imports = [(import ./tests/vm/probe-paths.nix "s2")];
      inherit clan;
    };
    probe-paths-e2 = {
      imports = [(import ./tests/vm/probe-paths.nix "e2")];
      inherit clan;
    };
    probe-paths-f = {
      imports = [(import ./tests/vm/probe-paths.nix "f")];
      inherit clan;
    };
    probe-paths-s3 = {
      imports = [(import ./tests/vm/probe-paths.nix "s3")];
      inherit clan;
    };
    # D75: a member that boots without its guard runs no FRR and holds
    # no BGP route; FRR starts by itself when the guard loads
    routed-fabric-fail-closed = {
      imports = [./tests/vm/fail-closed.nix];
      inherit clan;
    };
  };
}
