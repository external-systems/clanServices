# nix-unit eval tests. Every service and lib registers its suite in
# perSystem `nix-unit.tests.<name>`; they are exposed as
# `tests.systems.<system>` and run by `checks.nix-unit-<suite>`, one per suite.
{
  config,
  lib,
  flake-parts-lib,
  self,
  ...
}: {
  options.perSystem = flake-parts-lib.mkPerSystemOption {
    options.nix-unit.tests = lib.mkOption {
      type = lib.types.attrs;
      default = {};
      description = "nix-unit tests exposed for this system.";
    };
  };

  config = {
    flake.tests.systems = lib.mapAttrs (_: systemConfig: systemConfig.nix-unit.tests) config.allSystems;

    perSystem = {
      config,
      pkgs,
      ...
    }: let
      # nix-unit re-evaluates the flake in a network-less sandbox: every
      # locked input is passed as an --override-input store path. The
      # paths are walked from flake.lock, so new inputs need no edit here.
      lock = builtins.fromJSON (builtins.readFile ../flake.lock);
      # A node's inputs: strings name lock nodes, lists are follows (an
      # input path from the root), which the override of the target covers.
      ownInputs = node: lib.filterAttrs (_: isString) (lock.nodes.${node}.inputs or {});
      inherit (builtins) isString;
      # `dir` (a flake in a subdirectory) belongs to the flake reference:
      # fetchTree rejects it, so it goes back on the store path.
      sourceOf = locked:
        "${fetchTree (removeAttrs locked ["dir"])}"
        + lib.optionalString (locked ? dir) "?dir=${locked.dir}";
      overridesOf = prefix: node:
        lib.concatLists (lib.mapAttrsToList (name: child: let
          path = prefix ++ [name];
        in
          [
            {
              name = lib.concatStringsSep "/" path;
              value = sourceOf lock.nodes.${child}.locked;
            }
          ]
          ++ overridesOf path child) (ownInputs node));
      overrides = overridesOf [] lock.root;
      overrideArg = o: "--override-input ${lib.escapeShellArg o.name} ${lib.escapeShellArg o.value}";
      system = pkgs.stdenv.hostPlatform.system;
      # One derivation per suite: nix-unit evaluates on one thread, so
      # separate derivations let Nix run the suites in parallel.
      suiteCheck = suite:
        pkgs.runCommand "nix-unit-${suite}" {
          nativeBuildInputs = [pkgs.nix-unit];
        } ''
          export HOME="$(realpath .)"
          unset NIX_STORE
          export NIX_STORE_DIR=${builtins.storeDir}
          export NIX_REMOTE="$HOME/storedata"
          nix-unit \
            --show-trace \
            --extra-experimental-features "flakes pipe-operators" \
            --accept-flake-config \
            ${lib.concatMapStringsSep " \\\n  " overrideArg overrides} \
            --flake ${lib.escapeShellArg "${self}#tests.systems.${system}.${suite}"}
          touch $out
        '';
    in {
      checks = lib.mapAttrs' (suite: _: lib.nameValuePair "nix-unit-${suite}" (suiteCheck suite)) config.nix-unit.tests;
    };
  };
}
