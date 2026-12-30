# The org clan shell, imported next to org-pkgs/devenv by every clan repo
# (home, the infra clans):
#   imports: [org-pkgs/devenv, clanServices/devenv/clan]
#
#   clan ...               the clan CLI (the flake's packages.clan-cli,
#                          flakeModules.default) with the repo's root
#                          .env.schema loaded by `varlock run`: the sops
#                          admin key reaches clan only, one 1Password
#                          approval per call
#   deploy boot|switch <m> check the vars, ping, build, then change it: boot
#                          and reboot, or clan machines update (switch);
#                          check it runs the new system (deploy.sh).
#                          Tab completes the mode, then the machines
#
# On entry it builds clan-cli into $DEVENV_STATE/clan-cli and copies the
# repo's admin SSH public keys (keys/*.pub) to
# ~/.cache/org-clan-keys/<sha256 of the file>.pub with mode 0600, the
# name flakeModules.infra-clan writes into each deploy address: ssh
# ignores a key file others can read, and the 1Password agent holds more
# keys than sshd lets a client try, so every address names its one key.
# `check`, and with it the org pre-push hook, runs `clan vars check`.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.org.clan;
  clanCli = "${config.devenv.state}/clan-cli/bin/clan";
  op = ''if [ -x /run/wrappers/bin/op ]; then export PATH="/run/wrappers/bin:$PATH"; fi'';
in {
  options.org.clan = {
    varlock = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage "${inputs.org-pkgs}/pkgs/varlock/package.nix" {};
      defaultText = lib.literalMD "org-pkgs' `varlock`";
      description = "varlock for the `clan` script.";
    };
    keysDir = lib.mkOption {
      type = lib.types.str;
      default = "keys";
      description = "Directory (from the repo root) of the admin SSH public keys copied to ~/.cache/org-clan-keys on entry.";
    };
  };

  config = {
    packages = [cfg.varlock pkgs.jq pkgs.nixos-rebuild-ng];

    scripts = {
      clan = {
        description = "The clan CLI with the repo's .env.schema (the sops admin key) from 1Password (varlock run)";
        exec = ''
          ${op}
          exec ${cfg.varlock}/bin/varlock run -- ${clanCli} "$@"
        '';
      };
      deploy = {
        description = "deploy boot|switch <machine>...: per machine: check it is online (clan network ping), build it, then boot and reboot (boot) or clan machines update (switch), and check it runs the new system";
        exec = builtins.readFile ./deploy.sh;
      };
    };

    # Missing or stale clan vars fail `check`, and so the org pre-push
    # hook (`checks.clan-vars-present` only sees that the files exist).
    # One place: no hook of its own, which would run it a second time
    # on every push. An absolute path: agents push from a plain shell;
    # it needs no key.
    org.check.extraCommands = ["${clanCli} vars check"];

    enterShell = ''
      export CLAN_DIR="$DEVENV_ROOT"
      # clan-cli at the flake's clan-core pin; the out-link keeps it from
      # being garbage-collected.
      if nix build "$DEVENV_ROOT#clan-cli" --out-link "$DEVENV_STATE/clan-cli"; then
        if [ -n "''${BASH_VERSION:-}" ] && [ -f "$DEVENV_STATE/clan-cli/share/bash-completion/completions/clan" ]; then
          # shellcheck disable=SC1091
          source "$DEVENV_STATE/clan-cli/share/bash-completion/completions/clan"
          # Tab completes with the real binary, not the `clan` script:
          # argcomplete answers on fd 8, which `varlock run` does not
          # pass on, and the script would read 1Password on every Tab.
          _clan_complete() { _python_argcomplete "$DEVENV_STATE/clan-cli/bin/clan" "$2" "$3"; }
          complete -o nospace -o default -o bashdefault -F _clan_complete clan
        fi
        # Tab for `deploy`: the mode first, then the machines not yet
        # named. The names are the clan inventory's, evaluated once and
        # kept in $DEVENV_STATE until the flake or the fleet changes (the
        # first Tab after a change takes a few seconds).
        _deploy_complete() {
          local cur=''${COMP_WORDS[COMP_CWORD]} cache="$DEVENV_STATE/deploy-machines" stale=false f w names
          if [ "$COMP_CWORD" -eq 1 ]; then
            mapfile -t COMPREPLY < <(compgen -W "boot switch" -- "$cur")
            return
          fi
          for f in flake.nix flake.lock inventory.nix inventory.json fleet.nix machines; do
            if [ "$DEVENV_ROOT/$f" -nt "$cache" ]; then stale=true; fi
          done
          if $stale && nix eval --raw "$DEVENV_ROOT#clan.inventory.machines" --apply 'm: builtins.concatStringsSep " " (builtins.attrNames m)' >"$cache.new" 2>/dev/null; then
            mv "$cache.new" "$cache"
          fi
          names=" $(cat "$cache" 2>/dev/null) "
          for w in "''${COMP_WORDS[@]:2:COMP_CWORD-2}"; do
            names=''${names/ $w / }
          done
          mapfile -t COMPREPLY < <(compgen -W "$names" -- "$cur")
        }
        if [ -n "''${BASH_VERSION:-}" ]; then
          complete -F _deploy_complete deploy
        fi
      fi
      # Admin public keys where ssh accepts them (mode 0600), named by
      # their hash as the deploy addresses name them.
      if [ -d "$DEVENV_ROOT/${cfg.keysDir}" ]; then
        mkdir -p "$HOME/.cache/org-clan-keys"
        for key in "$DEVENV_ROOT/${cfg.keysDir}"/*.pub; do
          [ -e "$key" ] || continue
          install -m600 "$key" "$HOME/.cache/org-clan-keys/$(sha256sum "$key" | cut -d' ' -f1).pub"
        done
      fi
    '';

    # Secrets load through varlock (the scripts), not devenv's dotenv.
    dotenv.disableHint = true;
  };
}
