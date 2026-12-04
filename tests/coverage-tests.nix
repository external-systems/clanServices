# The self-test of `checks.coverage` (tests/coverage-lib.nix, DP-T4).
{lib}: let
  coverage = import ./coverage-lib.nix {inherit lib;};
  leaf = {
    expr = 1;
    expected = 1;
  };
  tests = {
    good.group.test_one = leaf;
    good.test_two = leaf;
    empty = {};
    typo.group.tset_one = leaf;
    half = {
      test_one = leaf;
      tets_two = leaf;
    };
    helper.not_a_service.chekc = leaf;
  };
in {
  test_countsLeavesAtAnyDepth = {
    expr = (coverage.report tests.good).count;
    expected = 2;
  };
  test_emptySuiteCountsZero = {
    expr = coverage.report tests.empty;
    expected = {
      count = 0;
      mistyped = [];
    };
  };
  test_mistypedLeafIsNamed = {
    expr = coverage.report tests.typo;
    expected = {
      count = 0;
      mistyped = ["group.tset_one"];
    };
  };
  test_problems = {
    expr = coverage.problems ["good" "empty" "typo" "half" "absent"] tests;
    expected = [
      "empty: its nix-unit suite runs no test"
      "typo: its nix-unit suite runs no test"
      "typo: `group.tset_one` has expr and expected, and nix-unit skips it: the name must start with `test`"
      "half: `tets_two` has expr and expected, and nix-unit skips it: the name must start with `test`"
      "absent: no nix-unit suite"
      "helper: `not_a_service.chekc` has expr and expected, and nix-unit skips it: the name must start with `test`"
    ];
  };
  test_goodFleetHasNoProblem = {
    expr = coverage.problems ["good"] {inherit (tests) good;};
    expected = [];
  };
}
