{
  description = "External Systems clan services: k3s, rke2, headscale, netif, modes, edge, ingress, monitoring, router, remote-builder";

  inputs = {
    # Shared-input and artifact authority: nixpkgs, flake-parts and
    # import-tree, the IfState and Kubernetes overlays, the committed
    # Cilium base manifest and per-system airgap image tarballs (D62).
    # Named org-pkgs, never pkgs: `pkgs` is the nixpkgs package set.
    org-pkgs.url = "github:external-systems/pkgs";
    nixpkgs.follows = "org-pkgs/nixpkgs";
    flake-parts.follows = "org-pkgs/flake-parts";
    import-tree.follows = "org-pkgs/import-tree";

    # The org's one clan-core pin: home and the infra clans follow it
    # (`clan-core.follows = "clanServices/clan-core"`). An exact revision,
    # so `nix flake update` cannot move it: a bump is a new revision here
    # and a run of the VM suites.
    clan-core = {
      url = "https://git.clan.lol/clan/clan-core/archive/0838d09589a0babaeeaab9a1103c159c49a80486.tar.gz";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "org-pkgs/treefmt-nix";
      };
    };

    # Kubenix renders the bootstrap bundle (D26 layer 2): the committed base
    # manifest is imported as source (pure Nix YAML subset parser, zero IFD)
    # into the typed resource tree; per-cluster variation merges on top.
    # Helm inflation (renderChart) is never used here — update-time only,
    # in the artifact flake.
    kubenix = {
      url = "github:hall/kubenix/6a37ce99125b068a7da9eb7bebd29898ed043eb5";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "org-pkgs/treefmt-nix";
        import-tree.follows = "import-tree";
      };
    };
  };

  outputs = inputs:
    inputs.flake-parts.lib.mkFlake {inherit inputs;} {
      # Exposes debug.options / currentSystem.options, which nixd
      # (.vscode/settings.json) reads for flake-parts option hints.
      debug = true;

      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      imports = [
        # treefmt, docs + slides, VM tests and the vm-test runner,
        # lock-sync: everything from pkgs.
        inputs.org-pkgs.flakeModules.default
        inputs.clan-core.flakeModules.default
        (inputs.import-tree ./flake-parts)
        # Service and lib directories mix flake-parts modules with plain
        # Nix (service modules, tests, fixtures), so they keep explicit
        # flake-module.nix entry points instead of import-tree.
        ./services/flake-module.nix
        ./lib/kube-cluster/flake-module.nix
        ./lib/gateway/flake-module.nix
        ./lib/tailnet-peers/flake-module.nix
        ./lib/public-entry/flake-module.nix
        ./lib/elastic/flake-module.nix
        ./lib/guards/flake-module.nix
      ];
    };
}
