# What `checks.coverage` counts (DP-T4). nix-unit runs the attributes
# whose name starts with `test`, at any depth. So an empty set, and a
# set whose tests are all mistyped (`tset_x`), run nothing and pass:
# "0/0 successful". This counts the leaves instead.
#
# A leaf is an attribute set with `expr` and `expected`. `count` is the
# number of leaves nix-unit will run; `mistyped` lists the leaves it
# will skip because their name does not start with `test`.
{lib}: rec {
  isLeaf = value: builtins.isAttrs value && value ? expr && value ? expected;
  leaves = path: value:
    if isLeaf value
    then [path]
    else if builtins.isAttrs value
    then lib.concatLists (lib.mapAttrsToList (name: leaves (path ++ [name])) value)
    else [];
  runs = path: path != [] && lib.hasPrefix "test" (lib.last path);
  report = suite: let
    all = leaves [] suite;
  in {
    count = lib.length (lib.filter runs all);
    mistyped = map (lib.concatStringsSep ".") (lib.filter (path: !runs path) all);
  };
  # One line per problem: a service with no suite, a suite that runs
  # nothing, a leaf that will never run.
  problems = services: tests:
    lib.concatMap (
      service:
        if !(tests ? ${service}) || !builtins.isAttrs tests.${service}
        then ["${service}: no nix-unit suite"]
        else let
          found = report tests.${service};
        in
          lib.optional (found.count == 0) "${service}: its nix-unit suite runs no test"
          ++ map (name: "${service}: `${name}` has expr and expected, and nix-unit skips it: the name must start with `test`") found.mistyped
    )
    services
    # a mistyped leaf fails wherever it is, also in a suite of no service
    ++ lib.concatLists (lib.mapAttrsToList (name: suite:
        lib.optionals (!lib.elem name services && builtins.isAttrs suite)
        (map (leaf: "${name}: `${leaf}` has expr and expected, and nix-unit skips it: the name must start with `test`") (report suite).mistyped))
      tests);
}
