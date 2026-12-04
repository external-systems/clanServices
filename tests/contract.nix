# The link between the suites and the contract (DP-T1). `checks.contract`
# reads this file, the suite files and the specs; nothing here boots.
#
# verdicts.<suite file>.<clause> = [ids]
#   Every id a `verdict`, `control` or `fact` key of that file starts with
#   (without its variant: "K05o" is "K05") belongs to ONE clause: a `DP-…`
#   clause of specs/data-plane-contract.md, or a decision row of
#   specs/decisions.md (D…), specs/netif.md (N…) or specs/gateway.md (G…).
#   A new verdict needs a line here, or the check fails.
#
# pendingControls.<suite file> = [ids]
#   Verdict ids that have no positive control yet. The list must equal
#   what the file really lacks: an id that gains a control must leave the
#   list. The suite passes the same list to `hostile_finish`. The part 2
#   gate wants every list empty (a positive "can" proof becomes a `fact`,
#   a "cannot" proof gets its control).
{
  verdicts = {
    "lib/guards/tests/vm/default.nix" = {
      "DP-H1" = ["G01" "G02" "G03" "G04"];
      "DP-S1" = ["G10" "G11" "G12" "G13" "G15" "G16"];
      "DP-S5" = ["G14"];
      "DP-H3" = ["G20" "G21" "G22" "G23" "G24"];
    };
    "lib/kube-cluster/tests/vm/hostile.nix" = {
      "DP-K6" = ["K01" "K02" "K03" "K04" "K08" "K09" "K10" "K13" "K20" "K21" "K22" "K23" "K24" "K27" "K41" "K42"];
      "DP-K1" = ["K05" "K06" "K11"];
      "DP-K5" = ["K07" "K12" "K40"];
      "DP-K3" = ["K17" "K18" "K61"];
      "DP-K2" = ["K60"];
      "DP-K4" = ["K62"];
      "DP-S4" = ["K63"];
      "DP-K21" = ["K64"];
      "DP-K10" = ["K65" "K66" "K67"];
      "DP-K13" = ["K68"];
      "DP-K11" = ["K69"];
      "DP-F4" = ["K14" "K15" "K16" "K43"];
      "DP-K14" = ["K28"];
      "D63" = ["K44"];
      "D78" = ["K25" "K26" "K34" "K50" "K51" "K52" "K53" "K54"];
      "D35" = ["K30" "K31" "K32" "K33"];
    };
    "lib/kube-cluster/tests/vm/data-plane.nix" = {
      "DP-K17" = ["K70"];
    };
    "services/remote-builder/tests/vm/default.nix" = {
      "DP-B2" = ["B01" "B02" "B03" "B04" "B05" "B06"];
      "DP-B1" = ["B10" "B11"];
      "DP-B3" = ["B20" "B21" "B22"];
    };
    "services/floating-ip/tests/vm/default.nix" = {
      "DP-K22" = ["F01" "F02" "F03" "F10" "F20" "F21" "F30" "F31" "F32" "F40"];
    };
    "lib/kube-cluster/tests/vm/host-services.nix" = {
      "DP-K20" = ["H01" "H02" "H03" "H04" "H05"];
      "DP-K24" = ["H10" "H12" "H13" "H14" "H20" "H21"];
      "DP-K25" = ["H11"];
    };
    "services/monitoring/tests/vm/default.nix" = {
      "DP-K20" = ["M01" "M13"];
      "DP-K24" = ["M02" "M03" "M10" "M11" "M12" "M14"];
    };
    "lib/kube-cluster/tests/vm/edge.nix" = {
      "DP-F23" = ["E01" "E02" "E03"];
      "DP-F24" = ["E10" "E11" "E12" "E13"];
      "DP-F25" = ["E20"];
      "DP-S6" = ["E30" "E31"];
      "DP-F26" = ["E70" "E71" "E72" "E73"];
      "DP-F27" = ["E40"];
      "DP-F28" = ["E50" "E51"];
      "DP-F29" = ["E60" "E61"];
    };
    "services/nat-gateway/tests/vm/default.nix" = {
      "G4" = ["N01" "N02" "N03"];
      "G27" = ["N04" "N05" "N07" "N08" "N09" "N13" "N14" "N15" "C01" "C02"];
      "G26" = ["N06" "N10" "N11" "N12" "N17" "C06"];
      "DP-G1" = ["N18" "N19"];
      "DP-G2" = ["N16" "N20"];
      "G23" = ["C04"];
      "G28" = ["C08"];
    };
    "services/netif/tests/vm/guard.nix" = {
      "DP-N1" = ["H21" "H22"];
      "DP-N2" = ["D02"];
      "DP-N3" = ["D03" "D04" "D05"];
      "DP-N5" = ["D07" "D08"];
      "DP-N6" = ["D06"];
    };
    "services/netif/tests/vm/hostile.nix" = {
      "N46" = ["H01"];
      "N54" = ["H14"];
      "N48" = ["H02" "H03" "H04" "H15" "H16" "H23"];
      "DP-N7" = ["H09" "H10" "H11" "H12" "H13" "H18" "H24"];
      "N47" = ["H05" "H06" "H07" "H08" "H20"];
      "N53" = ["H19"];
    };
    "services/routed-fabric/tests/vm/hostile.nix" = {
      "D63" = ["F01" "F02" "F03" "F04" "F23" "F24"];
      "DP-F1" = ["F05" "F06" "F07" "F08" "F09" "F11" "F17" "F18" "F19" "F25" "C01" "C02" "C03" "C04"];
      "D77" = ["F10" "P3" "Z1" "Z2" "Z3"];
      "DP-F4" = ["F12" "F13" "F14" "F15" "F16" "F22"];
      "D75" = ["F20"];
      "DP-F3" = ["F21"];
      "DP-F12" = ["F26"];
      "DP-H3" = ["F27" "F28" "F29"];
      "DP-F11" = ["S01"];
      "DP-F18" = ["S02"];
      "DP-F16" = ["S03"];
    };
    "services/routed-fabric/tests/vm/transit.nix" = {
      "DP-F1" = ["T08"];
      "DP-F24" = ["T00"];
      "DP-F23" = ["T01"];
      "DP-S6" = ["T02" "T03" "T04"];
      "DP-F25" = ["T05"];
      "DP-F26" = ["T06"];
      "DP-F28" = ["T07"];
    };
    "services/router/tests/vm/hostile.nix" = {
      "G29" = ["R01" "R02" "R03" "R04" "R17" "R19" "R20"];
      "DP-G6" = ["R05" "R06" "R07" "R08" "R10" "R11" "R12" "R14"];
      "DP-S2" = ["R13" "R26"];
      "DP-G8" = ["R25"];
      "DP-G9" = ["R15"];
      "G22" = ["R18" "R23" "R24"];
    };
  };

  pendingControls = {
    "lib/kube-cluster/tests/vm/hostile.nix" = ["K41" "K42" "K50" "K53" "K54"];
    "services/nat-gateway/tests/vm/default.nix" = ["C01" "C02" "C04" "C06" "N01" "N02" "N03" "N04" "N05" "N06" "N07" "N08" "N09" "N10" "N11" "N12" "N13" "N14" "N15" "N16" "N17"];
    "services/netif/tests/vm/hostile.nix" = ["H13"];
    "services/routed-fabric/tests/vm/hostile.nix" = ["C01" "C02" "C03" "C04" "F04" "F27" "Z1" "Z3"];
    "services/routed-fabric/tests/vm/transit.nix" = ["T00" "T01" "T02" "T03" "T04" "T05" "T06" "T07" "T08"];
    "services/router/tests/vm/hostile.nix" = ["R01" "R02" "R03" "R04" "R05" "R06" "R07" "R08" "R10" "R11" "R12" "R13" "R14" "R15"];
  };
}
