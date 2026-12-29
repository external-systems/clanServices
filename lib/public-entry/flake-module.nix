_: {
  perSystem = {pkgs, ...}: {
    checks.public-entry = pkgs.runCommand "public-entry-check" {nativeBuildInputs = [pkgs.python3 pkgs.python3Packages.flake8];} ''
      export PUBLIC_ENTRY=${./public-entry.py}
      # as writePython3 judges it
      flake8 --ignore=E501 "$PUBLIC_ENTRY"
      python3 ${./tests/test_public_entry.py} -v
      touch $out
    '';
  };
}
