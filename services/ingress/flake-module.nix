{
  inputs,
  lib,
  self,
  ...
}: let
  clanLib = inputs.clan-core.lib;
  module = lib.modules.importApply ./default.nix {
    inherit clanLib;
    traefikFor = system: inputs.org-pkgs.packages.${system}.traefik;
    inherit (inputs.org-pkgs.lib) ipSets;
    pluginFor = system: inputs.org-pkgs.packages.${system}.traefik-plugin-crowdsec-bouncer;
    rulesFor = system: inputs.org-pkgs.packages.${system}.crowdsec-rules;
  };
in {
  clan = {
    modules.ingress = module;
    exportInterfaces = {
      # the addresses on a LAN: `ingress` is what reads them
      node_transport = ../../lib/node-transport-interface.nix;
      ingress = ./ingress-interface.nix;
      ingress_backend = ./ingress-backend-interface.nix;
      ingress_logs = ./ingress-logs-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.ingress = import ./tests/eval-tests.nix {
      inherit clanLib lib module;
      inherit (self.lib) exportInterfaces;
      netifModule = self.clan.modules.netif;
    };
  };

  # Step 3 (specs/ingress.md §15): one instance, no cluster, on real
  # machines.
  clanTests = let
    suite = file: {
      imports = [file];
      clan = {
        inherit (self.lib) exportInterfaces;
        modules = {
          ingress = module;
          inherit (self.clan.modules) headscale k3s netif;
          lan-network = lib.modules.importApply ../../tests/lan-network.nix {clanLib = inputs.clan-core.lib;};
        };
      };
    };
  in {
    ingress-host = suite ./tests/vm/host.nix;
    # Which network a backend is reached over (D223)
    ingress-networks = suite ./tests/vm/networks.nix;
    # Step 6: two instances that share the machine only
    ingress-instances = suite ./tests/vm/instances.nix;
    # and CrowdSec over two entry machines, its Local API on a third
    ingress-crowdsec = suite ./tests/vm/crowdsec.nix;
    # and with Envoy in a cluster on the tailnet (D253, D294)
    ingress-tailnet-logs = suite ./tests/vm/tailnet-logs.nix;
    # Step 7: TCP and UDP
    ingress-l4 = suite ./tests/vm/l4.nix;
    # Step 10: as behind a CDN
    ingress-cdn = suite ./tests/vm/cdn.nix;
  };
}
