# One whole machine configuration per service evaluates clean (DP-T5):
# no failed assertion and no dangerous warning. nix-unit reads option
# values one at a time, so a service whose NixOS module trips an
# assertion of its own, or sets an option that no longer has an effect,
# passes every other test. Each service's eval-tests.nix has one
# `test_configClean` over the machines of its fixture.
#
#   (import ../../../tests/config-clean.nix {inherit lib;}) [alpha beta]
#
# returns `{ expr; expected = []; }`: the messages that must not be
# there. Two assertions of a bare machine are left out: the fixtures
# declare no root file system and no boot loader.
{lib}: let
  bare = [
    "does not specify your root file system"
    "to make the system bootable"
  ];
  # The org's dangerous evaluation warnings (org-pkgs evalWarnings.deny):
  # configuration that is silently ignored, removed or insecure.
  deny = [
    "no longer has any effect"
    "has no effect"
    "has been removed"
    "is insecure"
    "known vulnerabilities"
  ];
  has = patterns: message: lib.any (pattern: lib.hasInfix pattern message) patterns;
  problemsOf = config:
    lib.filter (message: !has bare message) (map (a: a.message) (lib.filter (a: !a.assertion) config.assertions))
    ++ map (message: "warning: ${message}") (lib.filter (has deny) config.warnings);
in
  configs: {
    expr = lib.concatMap problemsOf configs;
    expected = [];
  }
