# The option reference of every clan service (documentation/docs/reference/options/):
# one page per service, a table per role, and an index of every service
# and role. The pages come from the option declarations themselves, the
# way clan-core documents its own services (`clanLib.evalService`, each
# role's `interface`, nixosOptionsDoc), so they cannot drift:
#   nix run .#options-docs      write the pages into the tree
#   checks.options-docs         fails when the committed pages differ
# The pages are committed: an option change shows in the PR's diff, and
# GitHub and the live preview read them.
{
  lib,
  self,
  inputs,
  ...
}: let
  target = "documentation/docs/reference/options";
in {
  perSystem = {pkgs, ...}: let
    inherit (inputs.clan-core) clanLib;
    services =
      lib.mapAttrs (
        name: module: let
          evaluated = clanLib.evalService {
            modules = [module];
            prefix = [];
          };
        in {
          description = evaluated.config.manifest.description or "";
          # the service's own page, where there is one
          page =
            if builtins.pathExists (self + "/documentation/docs/services/${name}.md")
            then "../../services/${name}.md"
            else null;
          roles =
            lib.mapAttrs (
              _role: value: "${(pkgs.nixosOptionsDoc {
                inherit ((lib.evalModules {modules = [value.interface];})) options;
                # declarations name store paths: left out, so a page
                # changes only when an option does
                transformOptions = option: option // {declarations = [];};
                warningsAreErrors = true;
              }).optionsJSON}/share/doc/nixos/options.json"
            )
            evaluated.config.roles;
        }
      )
      self.clan.modules;
    manifest = pkgs.writeText "options-docs.json" (builtins.toJSON services);
    pages = pkgs.runCommand "options-docs" {nativeBuildInputs = [pkgs.python3];} ''
      python3 ${./options-docs/render.py} ${manifest} $out
    '';
  in {
    packages.options-docs = pages;

    apps.options-docs = {
      type = "app";
      program = lib.getExe (pkgs.writeShellApplication {
        name = "options-docs";
        runtimeInputs = [pkgs.coreutils pkgs.git];
        text = ''
          root=$(git rev-parse --show-toplevel)
          rm -rf "$root/${target}"
          mkdir -p "$root/${target}"
          cp --no-preserve=mode ${pages}/*.md "$root/${target}/"
          echo "options-docs: wrote the pages of ${pages} to ${target}"
        '';
      });
      meta.description = "Write the option reference of every clan service into documentation/";
    };

    checks.options-docs = pkgs.runCommand "options-docs-fresh" {nativeBuildInputs = [pkgs.diffutils];} ''
      if ! diff -ru ${self}/${target} ${pages} > diff.txt; then
        cat diff.txt
        echo "checks.options-docs: the option reference is out of date; run: nix run .#options-docs" >&2
        exit 1
      fi
      touch $out
    '';
  };
}
