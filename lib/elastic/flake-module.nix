_: {
  perSystem = {pkgs, ...}: {
    checks.elastic = pkgs.runCommand "elastic-check" {nativeBuildInputs = [pkgs.python3 pkgs.python3Packages.flake8];} ''
      export ELASTIC=${./elastic.py}
      # as writePython3 judges it
      flake8 --ignore=E501 "$ELASTIC"
      python3 ${./tests/test_elastic.py} -v
      touch $out
    '';
  };
}
