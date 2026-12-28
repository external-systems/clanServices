# Docs site and deck (org-pkgs flakeModules.docs): only what differs from
# the org defaults.
{self, ...}: {
  perSystem.docs = {
    repo = "clanServices";
    settings = {
      site_name = "External Systems — Kubernetes cluster clanServices";
      site_description = "Declare machines in one inventory file and get secure, interconnected Kubernetes clusters.";
      nav = [
        {Home = "index.md";}
        {Presentation = "presentation.md";}
        {"Use cases" = "use-cases.md";}
        {
          Architecture = [
            {Overview = "architecture/overview.md";}
            {Networking = "architecture/networking.md";}
            {Multi-cluster = "architecture/multi-cluster.md";}
            {"Routed fabric" = "architecture/routed-fabric.md";}
            {"Data plane contract" = "architecture/data-plane-contract.md";}
            {"Shared guards" = "architecture/guards.md";}
            {"Network diagrams" = "architecture/network-diagrams.md";}
            {GitOps = "architecture/gitops.md";}
            {Security = "architecture/security.md";}
          ];
        }
        {
          "Host networking (netif)" = [
            {Overview = "netif/index.md";}
            {"What netif is responsible for" = "netif/responsibility.md";}
            {"Use cases" = "netif/use-cases.md";}
            {"Modes and reboots" = "netif/modes.md";}
            {Wi-Fi = "netif/wifi.md";}
            {"Ownership and VPNs" = "netif/ownership.md";}
            {"Home router" = "netif/router.md";}
            {Glossary = "netif/glossary.md";}
          ];
        }
        {
          Router = [
            {Overview = "gateway/index.md";}
            {"Home and on-prem router" = "gateway/router.md";}
            {"Exposing services" = "gateway/exposure.md";}
          ];
        }
        {Decisions = [{"Decision record" = "decisions/index.md";}];}
        {
          Services = [
            {Overview = "services/index.md";}
            {rke2 = "services/rke2.md";}
            {k3s = "services/k3s.md";}
            {"kubernetes (upstream, reserved)" = "services/kubernetes.md";}
            {netif = "services/netif.md";}
            {routed-fabric = "services/routed-fabric.md";}
            {site = "services/site.md";}
            {edge = "services/edge.md";}
            {floating-ip = "services/floating-ip.md";}
            {monitoring = "services/monitoring.md";}
            {headscale = "services/headscale.md";}
            {wireguard-mesh = "services/wireguard-mesh.md";}
            {attic = "services/attic.md";}
            {mdmesh = "services/mdmesh.md";}
            {remote-builder = "services/remote-builder.md";}
            {host-tuning = "services/host-tuning.md";}
          ];
        }
        {
          Guides = [
            {"Your first fleet" = "guides/first-fleet.md";}
            {"Clan repos" = "guides/clan-repos.md";}
            {"Day-2 GitOps" = "guides/day-2-gitops.md";}
            {"Airgap operation" = "guides/airgap.md";}
            {Upgrades = "guides/upgrades.md";}
            {"TopoLVM volumes" = "guides/topolvm.md";}
            {Secrets = "guides/secrets.md";}
          ];
        }
        {
          Reference = [
            {Glossary = "reference/glossary.md";}
            {Testing = "reference/testing.md";}
            {Troubleshooting = "reference/troubleshooting.md";}
            {"Upstream references" = "reference/upstream.md";}
            {"Verified upstream facts" = "reference/upstream-facts.md";}
            # generated: `nix run .#options-docs` (flake-parts/options-docs.nix)
            {
              Options =
                [{"All services" = "reference/options/index.md";}]
                ++ map (name: {${name} = "reference/options/${name}.md";}) (builtins.attrNames self.clan.modules);
            }
          ];
        }
      ];
    };
    slides = {
      title = "Kubernetes cluster clanServices";
      # This deck's own blocks (kinds, levels, cols), after the org style.
      extraHead = ''<link rel="stylesheet" href="custom.css" />'';
    };
  };
}
