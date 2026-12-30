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
          inherit (self.clan.modules) edge headscale k3s netif site;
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
    # and with Envoy in a cluster, read from a machine outside it (D253)
    ingress-cluster-logs = suite ./tests/vm/cluster-logs.nix;
    # and with that cluster on the tailnet (D294)
    ingress-tailnet-logs = suite ./tests/vm/tailnet-logs.nix;
    # Step 7: TCP and UDP
    ingress-l4 = suite ./tests/vm/l4.nix;
    # Step 8: a cluster, from a machine that is no node of it
    ingress-entry = suite ./tests/vm/entry.nix;
    # Domains, namespaces and routes from GitOps (D221, D222)
    ingress-gitops = suite ./tests/vm/gitops.nix;
    # Step 10: as behind a CDN
    ingress-mtls = suite ./tests/vm/mtls.nix;
    ingress-cdn = suite ./tests/vm/cdn.nix;
    ingress-clusters = suite ./tests/vm/clusters.nix;
    # beside `edge`, on the servers that are its borders (D256)
    ingress-edge = suite ./tests/vm/edge.nix;
    # Step 9: cert-manager in that cluster
    ingress-certs = suite (import ./tests/vm/certs.nix {
      certManager = inputs.org-pkgs.lib.cert-manager.manifest;
      certManagerPins = (import (inputs.org-pkgs + "/pkgs/cert-manager/versions.nix")).images;
      certManagerImages = pkgs: inputs.org-pkgs.packages.${pkgs.stdenv.hostPlatform.system}.${inputs.org-pkgs.lib.cert-manager.airgapPackageName};
    });
  };
}
