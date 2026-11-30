{
  inputs,
  lib,
  ...
}: let
  module = lib.modules.importApply ./default.nix {
    ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  };
  clanLib = inputs.clan-core.lib;
in rec {
  clan = {
    modules.netif = module;
    exportInterfaces.netif = ./netif-interface.nix;
  };

  perSystem = {pkgs, ...}: {
    # specs/netif.md N51: the decision table of netif-apply, pure Python
    # in the build sandbox: no network, no VM.
    checks.netif-guard-logic = pkgs.runCommand "netif-guard-logic" {nativeBuildInputs = [pkgs.python3];} ''
      python3 ${./tests/apply-test.py} ${./apply.py} | tee $out
      grep -x NETIF_GUARD_LOGIC_OK $out >/dev/null
    '';
    nix-unit.tests.netif = import ./tests/eval-tests.nix {
      inherit
        module
        clanLib
        lib
        ;
      inherit (clan) exportInterfaces;
    };
  };

  clanTests = {
    netif = {
      imports = [./tests/vm/default.nix];
      inherit clan;
    };
    netif-dhcp = {
      imports = [./tests/vm/dhcp.nix];
      inherit clan;
    };
    netif-hotplug = {
      imports = [./tests/vm/hotplug.nix];
      inherit clan;
    };
    netif-guard = {
      imports = [./tests/vm/guard.nix];
      inherit clan;
    };
    netif-hostile = {
      imports = [./tests/vm/hostile.nix];
      inherit clan;
    };
    netif-transaction = {
      imports = [./tests/vm/transaction.nix];
      inherit clan;
    };
    netif-match = {
      imports = [./tests/vm/match.nix];
      inherit clan;
    };
    netif-containers = {
      imports = [./tests/vm/containers.nix];
      inherit clan;
    };
    netif-vmhost = {
      imports = [./tests/vm/vmhost.nix];
      inherit clan;
    };
    netif-probe-guard = {
      imports = [./tests/vm/probe-guard.nix];
      inherit clan;
    };
    netif-registry = {
      imports = [./tests/vm/registry.nix];
      inherit clan;
    };
  };
}
