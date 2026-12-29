_: {
  perSystem = {pkgs, ...}: {
    checks.public-entry = pkgs.runCommand "public-entry-check" {nativeBuildInputs = [pkgs.python3];} ''
      export PUBLIC_ENTRY=${./public-entry.py}
      python3 ${./tests/test_public_entry.py} -v
      touch $out
    '';
  };
}
