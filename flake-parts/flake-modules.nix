# What a clan repo (home, the infra clans) imports from here. Its shell
# half is devenv/clan (devenv.yaml: `clanServices/devenv/clan`).
{inputs, ...}: {
  imports = [inputs.flake-parts.flakeModules.flakeModules];

  flake.flakeModules = {
    # Every clan repo: the export interfaces and fleet checks of the
    # services here, clan-cli, checks.clan-core-pin, machine checks.
    default = ../flakeModules/clan.nix;
    # Infra clans: the clan from the fleet and facts of org-pkgs'
    # flakeModules.terranix. Brings `default`.
    infra-clan = ../flakeModules/infra-clan.nix;
  };
}
