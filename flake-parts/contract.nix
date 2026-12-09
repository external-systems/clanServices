# checks.contract (DP-T1): the contract, the suite files and
# tests/contract.nix agree. The check reads text; no suite is evaluated
# and nothing boots. It runs its own self-test first: each dishonest
# shape must fail.
{
  config,
  lib,
  ...
}: {
  perSystem = {pkgs, ...}: {
    checks.contract =
      pkgs.runCommand "contract" {
        nativeBuildInputs = [pkgs.python3];
        tree = lib.fileset.toSource {
          root = ../.;
          fileset = lib.fileset.unions [
            (lib.fileset.fileFilter (file: file.hasExt "md") ../specs)
            (lib.fileset.fileFilter (file: file.hasExt "nix") ../services)
            (lib.fileset.fileFilter (file: file.hasExt "nix") ../lib)
            (lib.fileset.fileFilter (file: file.hasExt "nix") ../tests)
          ];
        };
        map = builtins.toJSON (import ../tests/contract.nix);
        suites = builtins.toJSON (builtins.attrNames config.clanTests);
        passAsFile = ["map" "suites"];
        script = ../tests/contract-check.py;
      } ''
        check() { python3 "$script" --root "$1" --map "$2" --suites "$suitesPath"; }

        # the real tree
        check "$tree" "$mapPath"

        # the self-test: each change must fail, with its own message
        expect() { # expect <name> <message> : run on ./t and ./map.json
          if check t map.json > out.txt 2>&1; then
            echo "self-test '$1': the check PASSED a tree that is wrong" >&2
            exit 1
          fi
          grep -F -- "$2" out.txt > /dev/null || {
            echo "self-test '$1': failed without the message '$2':" >&2
            cat out.txt >&2
            exit 1
          }
          echo "self-test ok: $1"
        }
        fresh() {
          rm -rf t
          cp -r "$tree" t
          chmod -R u+w t
          cp "$mapPath" map.json
        }
        suite=services/netif/tests/vm/guard.nix

        fresh
        echo '# verdict("Q99 a verdict nobody mapped", True)' >> t/$suite
        expect "a verdict that no clause names" "id(s) that no clause names"

        fresh
        sed -i 's/control("H21 /observe_only("H21 /' t/$suite
        expect "a verdict that lost its control" "without a positive control are ['H21']"

        fresh
        python3 -c 'import json; m = json.load(open("map.json")); m["pendingControls"]["services/netif/tests/vm/guard.nix"] = ["H22"]; json.dump(m, open("map.json", "w"))'
        expect "an id listed as owing a control that has one" "pendingControls lists ['H22']"

        fresh
        python3 -c 'import json; m = json.load(open("map.json")); m["verdicts"]["services/netif/tests/vm/guard.nix"] = {"DP-S3": ["H21", "H22"]}; json.dump(m, open("map.json", "w"))'
        expect "a verdict mapped to a withdrawn clause" "DP-S3 is withdrawn"

        fresh
        python3 -c 'import json; m = json.load(open("map.json")); m["verdicts"]["services/netif/tests/vm/guard.nix"] = {"DP-N1": ["H21", "H22", "H77"]}; json.dump(m, open("map.json", "w"))'
        expect "a mapped id the suite no longer has" "id(s) the file no longer has: ['H77']"

        fresh
        sed -i 's/hostile_finish(/never_judged(/' t/$suite
        expect "verdicts that are never judged" "never calls hostile_finish()"

        # three clauses that are wrong, added to the real contract
        fresh
        echo '| DP-Z1 | a promise | nobody | none | `proven` | `k3s-no-such-suite` |' >> t/specs/data-plane-contract.md
        expect "a proven clause whose suite does not exist" "DP-Z1: \`proven\` by suite k3s-no-such-suite, which is not registered"

        fresh
        echo '| DP-Z2 | a promise | nobody | none | `built` | none |' >> t/specs/data-plane-contract.md
        expect "a clause without a proof" "DP-Z2: no proof"

        fresh
        echo '| DP-Z3 | a promise | nobody | none | fine | `guards` |' >> t/specs/data-plane-contract.md
        expect "a clause without a status word" "DP-Z3: no status word"

        fresh
        echo '| DP-Z4 | a promise | nobody | none | `built` | `guards` G14, Q98 |' >> t/specs/data-plane-contract.md
        expect "a proof cell that cites a verdict mapped to another clause" "DP-Z4: its proof cites verdict id(s) that no suite file maps to it in tests/contract.nix: ['G14', 'Q98']"

        fresh
        echo '| DP-Z5 | a promise | nobody | none | `proven` | `guards` |' >> t/specs/data-plane-contract.md
        expect "a proven clause with no mapped verdict and no check" "DP-Z5: \`proven\`, and no suite verdict is mapped to it"

        # the stronger citations (review 2026-12-08, R26)
        fresh
        echo '| DP-Z6 | a promise | nobody | none | `built` | `guards` HT99. |' >> t/specs/data-plane-contract.md
        expect "a multi-letter id at the end of a sentence that no file maps" "DP-Z6: its proof cites verdict id(s) that no suite file maps to it in tests/contract.nix: ['HT99']"

        fresh
        echo '| DP-Z7 | a promise | nobody | none | `built` | `guards` (`NO_SUCH_MARKER_OK`) |' >> t/specs/data-plane-contract.md
        expect "a marker no suite file prints" "DP-Z7: its proof cites marker(s) that no suite file prints: ['NO_SUCH_MARKER_OK']"

        fresh
        echo '| DP-Z8 | a promise | nobody | none | `proven` | nix-unit; `guards`: stop and flush. |' >> t/specs/data-plane-contract.md
        expect "a proven proof cell that names a suite by a phrase only" "DP-Z8: its proof names suite(s) ['guards'] and cites no verdict id and no *_OK marker"

        fresh
        echo '| DP-Z9 | a promise | nobody | none | `built`; its phase waits for the full VM run of this round | `guards` G14 |' >> t/specs/data-plane-contract.md
        expect "a Today cell that waits for a run" "DP-Z9: its Today cell waits for a run"

        touch $out
      '';
  };
}
