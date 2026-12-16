# The attic suite reads two of the tokens the owner would hand out
# (never deployed in a fleet).
{lib, ...}: {
  clan.core.vars.generators.attic-cache-tokens.files = lib.genAttrs ["ci-public" "pull-private"] (_: {deploy = lib.mkForce true;});
}
