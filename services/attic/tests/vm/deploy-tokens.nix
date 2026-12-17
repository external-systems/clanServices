# The attic suite reads three of the tokens the owner would hand out
# (never deployed in a fleet).
{lib, ...}: {
  clan.core.vars.generators.attic-cache-tokens.files = lib.genAttrs ["ci-public" "pull-private" "dev"] (_: {deploy = lib.mkForce true;});
}
