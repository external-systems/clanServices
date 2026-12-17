# The list of export interfaces for consumers (lib/export-interfaces.nix)
# and the test that it is complete.
{
  flake-parts-lib,
  inputs,
  lib,
  self,
  ...
}: let
  exportInterfaces = import ../lib/export-interfaces.nix;
  # What clan-core itself declares: a clan with nothing in it.
  bare = inputs.clan-core.lib.clan {
    self = {};
    directory = ./.;
  };
in {
  # `flake.lib` has more than one writer (lib/kube-cluster adds
  # `fleetChecksModule`), so it needs a type that merges.
  options.flake = flake-parts-lib.mkSubmoduleOptions {
    lib = lib.mkOption {
      type = lib.types.lazyAttrsOf lib.types.raw;
      default = {};
      description = "Values this flake publishes for the clans that use its services.";
    };
  };

  config = {
    flake.lib = {inherit exportInterfaces;};

    perSystem = _: {
      nix-unit.tests.export-interfaces = {
        # Every interface a service of this flake registers is in the list,
        # and the list names nothing else.
        testListIsComplete = {
          expr = builtins.attrNames exportInterfaces;
          expected = builtins.attrNames (removeAttrs self.clan.exportInterfaces (builtins.attrNames bare.config.exportInterfaces));
        };
        # A consumer's clan takes the list as it is.
        testConsumerClanEvaluates = {
          expr = let
            consumer = inputs.clan-core.lib.clan {
              self = {};
              directory = ./.;
              inherit exportInterfaces;
            };
          in
            builtins.all (name: consumer.config.exportInterfaces ? ${name}) (builtins.attrNames exportInterfaces);
          expected = true;
        };
      };
    };
  };
}
