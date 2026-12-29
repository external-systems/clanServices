# What every clan repo (home, the infra clans) shares on the flake side
# (clanServices.flakeModules.default):
#   clan.exportInterfaces     the interfaces the services here export
#   clan.checks               the fleet checks computed from the exports
#   packages.clan-cli         the repo's own clan-core pin (its input
#                             `clan-core`), with the org nix; the devenv
#                             module clanServices/devenv/clan builds it
#                             for the `clan` script
#   checks.machine-<name>     every machine's system (org.clan.machineChecks):
#                             CI proves each builds before a merge
#   checks.clan-core-pin      the repo's clan-core is the one
#                             clanServices locks and tests against
# Import next to inputs.clan-core.flakeModules.default.
{
  config,
  inputs,
  lib,
  self,
  ...
}: let
  # The clan-core clanServices locks, read from its own flake.lock: the
  # repo's lock may hold another one, so the inputs alone cannot tell.
  servicesLock = lib.importJSON ../flake.lock;
  tested = servicesLock.nodes.${servicesLock.nodes.${servicesLock.root}.inputs.clan-core}.locked;
in {
  options.org.clan.machineChecks = lib.mkEnableOption "checks.machine-<name>: every machine's system built by `nix flake check`. Right for a few small servers (an infra clan); a fleet of desktops builds a lot";

  config.clan = {
    imports = [(import ../lib/kube-cluster {inherit lib;}).fleetChecksModule];
    exportInterfaces = import ../lib/export-interfaces.nix;
  };

  config.perSystem = {
    inputs',
    pkgs,
    system,
    ...
  }: {
    # clan-core pins a nix for its own CI timing that the org nixpkgs
    # may have removed: use the default nix instead.
    packages.clan-cli =
      (inputs'.clan-core.packages.clan-cli.override {inherit (pkgs) nix;}).overrideAttrs
      (old: {
        # Structured attributes keep list items apart, so split
        # clan-core's combined --unset arguments for makeWrapper.
        makeWrapperArgs =
          lib.concatMap (
            arg:
              if lib.hasPrefix "--unset " arg
              then lib.splitString " " arg
              else [arg]
          )
          old.makeWrapperArgs;
      });

    checks = lib.mkMerge [
      # clan-core and clanServices move together: a clan-core that
      # clanServices never tested fails here, not on a machine.
      {
        clan-core-pin = pkgs.runCommand "clan-core-pin" {} (
          if tested.narHash == inputs.clan-core.narHash
          then ''touch "$out"''
          else ''
            echo ${lib.escapeShellArg "This flake locks another clan-core than its clanServices input tests against (${tested.rev or tested.url or tested.narHash}). Set `clan-core.follows = \"clanServices/clan-core\"` and run `nix flake update clanServices`."} >&2
            exit 1
          ''
        );
      }
      (lib.mkIf config.org.clan.machineChecks (
        lib.mapAttrs' (name: machine: lib.nameValuePair "machine-${name}" machine.config.system.build.toplevel)
        (lib.filterAttrs (_: machine: machine.pkgs.stdenv.hostPlatform.system == system) (self.nixosConfigurations or {}))
      ))
    ];
  };
}
