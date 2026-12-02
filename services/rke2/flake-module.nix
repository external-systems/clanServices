{
  self,
  inputs,
  lib,
  ...
}: let
  module = lib.modules.importApply ./default.nix {inherit inputs;};
  clanLib = inputs.clan-core.lib;
in rec {
  clan = {
    modules.rke2 = module;
    exportInterfaces = {
      # D58/D72: the NEUTRAL node_transport schemaVersion 1 seam that a
      # native transport provider (routed-fabric, or any third-party
      # router) exports. rke2 consumes ONLY this export.
      node_transport = ../../lib/node-transport-interface.nix;
      kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.rke2 = import ./tests/eval-tests.nix {
      inherit
        lib
        clanLib
        module
        inputs
        self
        ;
      inherit (clan) exportInterfaces;
    };
  };

  clanTests = {
    rke2-single = {
      imports = [./tests/vm/single.nix];
      inherit clan;
    };
    # The nodes' underlay is a netif link (the join-netif suite was
    # folded in, D78).
    rke2-join = {
      imports = [./tests/vm/join.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    # Hostile actors against the cluster: an outsider on the node LAN,
    # a fabric leaf outside the cluster, a pod, a local user
    # (specs/design-kube.md §6). Every verdict has a positive control.
    # A Cilium patch upgrade under load, one node at a time, through the
    # proposed cilium.version (round 6).
    rke2-cilium-upgrade = {
      imports = [./tests/vm/upgrade.nix];
      inherit clan;
    };
    # PROBE (round 6, run U): three servers, then a rollback
    rke2-cilium-upgrade-ha-rollback = {
      imports = [
        ({
          lib,
          inputs,
          ...
        }:
          import ../../lib/kube-cluster/tests/vm/upgrade.nix {
            inherit lib inputs;
            distro = "rke2";
            servers = 3;
            rollback = true;
          })
      ];
      inherit clan;
    };
    rke2-cilium-upgrade-rollback = {
      imports = [
        ({
          lib,
          inputs,
          ...
        }:
          import ../../lib/kube-cluster/tests/vm/upgrade.nix {
            inherit lib inputs;
            distro = "rke2";
            rollback = true;
          })
      ];
      inherit clan;
    };
    rke2-hostile = {
      imports = [./tests/vm/hostile.nix];
      inherit clan;
    };
    rke2-ha = {
      imports = [./tests/vm/ha.nix];
      inherit clan;
    };
    # The state beacon and the init decider (D78): the same three
    # servers as rke2-ha; a wiped init server refuses, then rejoins.
    # The hardening profile (D78): the join cluster with profile = "cis".
    rke2-cis = {
      imports = [./tests/vm/cis.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    rke2-decider = {
      imports = [./tests/vm/decider.nix];
      inherit clan;
    };
    # The nodes' underlay is a netif link (the data-plane-netif suite
    # was folded in, D78).
    rke2-data-plane = {
      imports = [(import ./tests/vm/data-plane.nix {inherit inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    rke2-clustermesh = {
      imports = [./tests/vm/clustermesh.nix];
      inherit clan;
    };
    # ClusterMesh with node-port exposure (D60), native routing.
    rke2-clustermesh-nodeport = {
      imports = [./tests/vm/clustermesh-nodeport.nix];
      inherit clan;
    };
    rke2-clustermesh-external = {
      imports = [./tests/vm/clustermesh-external.nix];
      inherit clan;
    };
    rke2-clustermesh-selective = {
      imports = [./tests/vm/clustermesh-selective.nix];
      inherit clan;
    };
  };
}
