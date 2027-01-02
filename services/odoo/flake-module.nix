{
  inputs,
  lib,
  self,
  ...
}: let
  clanLib = inputs.clan-core.lib;
  module = lib.modules.importApply ./default.nix {
    inherit clanLib;
    packagesFor = system: {
      "19" = inputs.org-pkgs.packages.${system}.odoo19;
      "20" = inputs.org-pkgs.packages.${system}.odoo20;
    };
  };
  modules = {
    odoo = module;
    inherit (self.clan.modules) headscale ingress monitoring netif;
  };
  suite = file: {
    imports = [file];
    clan = {
      inherit (self.lib) exportInterfaces;
      inherit modules;
    };
  };
in {
  clan.modules.odoo = module;

  perSystem = _: {
    nix-unit.tests.odoo = import ./tests/eval-tests.nix {
      inherit clanLib lib modules;
      inherit (self.lib) exportInterfaces;
    };
  };

  clanTests = {
    # specs/odoo.md §7: two instances, the entry on another machine of the
    # tailnet, CrowdSec and monitoring
    odoo = suite ./tests/vm/default.nix;
    # entry and both series on one machine; updates, refusals, a restore
    odoo-single = suite ./tests/vm/single.nix;
  };
}
