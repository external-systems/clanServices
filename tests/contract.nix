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
      "DP-S1" = ["G07" "G10" "G11" "G12" "G13" "G15" "G16"];
      "DP-S5" = ["G14" "G17" "G18" "G19" "G26" "G29"];
      "DP-H3" = ["G20" "G21" "G22" "G23" "G24" "G25" "G27"];
    };
    "lib/tailnet-peers/tests/vm/default.nix" = {
      "D271" = ["TP01" "TP02" "TP03" "TP04" "TP05" "TP06"];
    };
    "lib/kube-cluster/tests/vm/guards.nix" = {
      "DP-K6" = ["K20" "K21" "K22" "K23" "K24" "K27" "K41" "K42"];
      "DP-K3" = ["K18" "K55" "K61"];
      "DP-K2" = ["K60"];
      "DP-K4" = ["K58" "K62"];
      "DP-S4" = ["K57" "K63"];
      "DP-K21" = ["K64"];
      "DP-K10" = ["K65" "K66" "K67" "K71" "K112"];
      "DP-K13" = ["K59" "K68"];
      "DP-K11" = ["K69"];
      "DP-K15" = ["K72"];
      "DP-K14" = ["K28"];
      "D78" = ["K25" "K26" "K34" "K50" "K53" "K54"];
      "D35" = ["K30" "K31" "K32" "K33"];
      "DP-K27" = ["K35" "K36"];
      "D96" = ["K29" "K107"];
      "DP-K30" = ["K108" "K109" "K110"];
    };
    "lib/kube-cluster/tests/vm/tailnet-join.nix" = {
      "D272" = ["KT01" "KT04" "KT07" "KT08"];
      "DP-K25" = ["KT05"];
      "D273" = ["KT02" "KT03"];
      "DP-K1" = ["KT06"];
    };
    "lib/kube-cluster/tests/vm/tailnet-hostile.nix" = {
      "D273" = ["KH03" "KH05" "KH06" "KH07" "KH08"];
      "DP-S1" = ["KH01"];
      "DP-K1" = ["KH02"];
      "DP-K17" = ["KH04"];
      "D272" = ["KH09"];
    };
    "lib/kube-cluster/tests/vm/tailnet-l7.nix" = {
      "DP-K27" = ["KL01" "KL02" "KL03" "KL04" "KL05" "KL07" "KL08"];
      "D303" = ["KL09" "KL10" "KL11"];
    };
    "lib/kube-cluster/tests/vm/tailnet-entry-hostile.nix" = {
      "DP-K29" = ["EH01"];
      "D275" = ["EH00" "EH02" "EH03" "EH04" "EH05" "EH06" "EH07"];
    };
    "lib/kube-cluster/tests/vm/tailnet-entry-node-hostile.nix" = {
      "D278" = ["EN00" "EN01" "EN02" "EN03" "EN04" "EN05" "EN06" "EN07" "EN08"];
    };
    "lib/kube-cluster/tests/vm/tailnet-ha.nix" = {
      "D272" = ["KA01" "KA02" "KA03" "KA04"];
    };
    "lib/kube-cluster/tests/vm/decider.nix" = {
      "DP-K10" = ["K87" "K88" "K89"];
      "DP-K30" = ["K111"];
    };
    "lib/kube-cluster/tests/vm/single.nix" = {
      "DP-K16" = ["K90" "K91" "K92"];
      "DP-F19" = ["K93" "K94"];
      "DP-F15" = ["K95"];
      "DP-K10" = ["K96"];
      "D96" = ["K37"];
    };
    "services/host-tuning/tests/vm/default.nix" = {
      "DP-H4" = ["HT01" "HT02" "HT03" "HT04" "HT05" "HT06" "HT07" "HT08" "HT09" "HT10" "HT11" "HT12" "HT13" "HT20"];
    };
    "services/remote-builder/tests/vm/default.nix" = {
      "DP-B2" = ["B01" "B02" "B03" "B04" "B05" "B06"];
      "DP-B1" = ["B10" "B11"];
      "DP-B3" = ["B20" "B21" "B22"];
      "DP-B4" = ["B07" "B08" "B09"];
    };
    "services/attic/tests/vm/default.nix" = {
      "D121" = ["AT01" "AT02" "AT03" "AT04" "AT10"];
      "D122" = ["AT05" "AT06" "AT07" "AT08" "AT09" "AT15"];
      "D127" = ["AT11" "AT12" "AT13" "AT14"];
      "D276" = ["AT16"];
    };
    "services/headscale/tests/vm/default.nix" = {
      "D102" = ["HS01" "HS02" "HS03" "HS04" "HS05" "HS06" "HS07" "HS08"];
      "D123" = ["HS09"];
      "D124" = ["HS10"];
      "D125" = ["HS11"];
      "D126" = ["HS12" "HS13"];
    };
    "services/headscale/tests/vm/nginx.nix" = {
      "D128" = ["HN01" "HN02" "HN03" "HN04" "HN05" "HN06"];
    };
    "services/headscale/tests/vm/policy.nix" = {
      "D266" = ["HP01" "HP02" "HP03" "HP04" "HP05"];
      "D267" = ["HP06" "HP07"];
    };
    "services/headscale/tests/vm/down.nix" = {
      "D268" = ["HD01" "HD02" "HD03" "HD04" "HD06"];
      "D269" = ["HD05"];
      "D296" = ["HD07"];
    };
    "services/headscale/tests/vm/relays.nix" = {
      "D267" = ["HR04" "HR05"];
      "D270" = ["HR01" "HR02" "HR03"];
    };
    "services/headscale/tests/vm/state.nix" = {
      "D265" = ["HS14" "HS15" "HS16"];
    };
    "services/headscale/tests/vm/ingress.nix" = {
      "D196" = ["HI04"];
      "D212" = ["HI01" "HI02" "HI03" "HI05"];
    };
    "services/headscale/tests/vm/front.nix" = {
      "D196" = ["HF04"];
      "D212" = ["HF01" "HF02" "HF03" "HF05" "HF06"];
      "D187" = ["HF15" "HF16"];
      "D285" = ["HF07" "HF08" "HF09" "HF10" "HF12" "HF13"];
      "D286" = ["HF11" "HF14"];
    };
    "services/ingress/tests/vm/networks.nix" = {
      "D218" = ["IW03"];
      "D223" = ["IW01" "IW02" "IW04" "IW05"];
    };
    "services/ingress/tests/vm/host.nix" = {
      "D208" = ["IG05" "IG06" "IG07" "IG08" "IG09" "IG10" "IG14" "IG15" "IG16" "IG17" "IG18" "IG19" "IG20" "IG21" "IG22" "IG23"];
      "D214" = ["IG24" "IG25" "IG26" "IG27" "IG28"];
      "D211" = ["IG01" "IG02" "IG03" "IG04" "IG29"];
      "D212" = ["IG11"];
      "D213" = ["IG12" "IG13"];
      "D228" = ["IG30" "IG31" "IG32"];
      "D258" = ["IG33"];
    };
    "services/mdmesh/tests/vm/default.nix" = {
      "D212" = ["MD01" "MD02" "MD03" "MD04" "MD05" "MD06" "MD07" "MD08" "MD09" "MD10" "MD11" "MD12" "MD13"];
      "D261" = ["MD14" "MD15" "MD16" "MD17" "MD18" "MD19"];
    };
    "services/odoo/tests/vm/default.nix" = {
      "D315" = ["OD03" "OD04" "OD05" "OD16" "OD17" "OD18" "OD21"];
      "D316" = ["OD01" "OD02" "OD06" "OD07" "OD08" "OD09" "OD10" "OD11" "OD12" "OD13" "OD14" "OD15" "OD19" "OD20" "OD22"];
    };
    "services/odoo/tests/vm/single.nix" = {
      "D316" = ["OS01" "OS02" "OS03" "OS04" "OS05" "OS06" "OS07" "OS08" "OS09" "OS10" "OS11" "OS12" "OS13" "OS14" "OS15"];
    };
    "services/ingress/tests/vm/crowdsec.nix" = {
      "D187" = ["IC01" "IC02" "IC03" "IC04" "IC05" "IC06" "IC07" "IC08" "IC10" "IC12"];
      "D259" = ["IC17" "IC18" "IC19" "IC20"];
      "D262" = ["IC21" "IC22" "IC24" "IC26"];
      "D263" = ["IC23" "IC25"];
      "D195" = ["IC09" "IC11" "IC13" "IC14" "IC15" "IC16"];
      "D285" = ["IC27" "IC28"];
    };
    "services/ingress/tests/vm/cdn.nix" = {
      "D187" = ["IX04" "IX05" "IX07" "IX14" "IX15"];
      "D194" = ["IX01" "IX02" "IX03" "IX06" "IX08" "IX09" "IX10" "IX11" "IX12" "IX13" "IX16" "IX17"];
    };
    "services/ingress/tests/vm/l4.nix" = {
      "D206" = ["IL09" "IL10" "IL16"];
      "D209" = ["IL01" "IL02" "IL03" "IL04" "IL05" "IL06" "IL07" "IL08" "IL11" "IL12" "IL13" "IL14" "IL15"];
    };
    "services/ingress/tests/vm/instances.nix" = {
      "D203" = ["II01" "II02" "II03" "II04" "II05" "II06" "II07" "II08" "II09" "II10" "II11"];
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
      "N55" = ["H25"];
    };
    "services/router/tests/vm/default.nix" = {
      "G29" = ["R01" "R02" "R03" "R04" "R17" "R19" "R20"];
      "DP-G6" = ["R05" "R06" "R07" "R08" "R10" "R11" "R12" "R14"];
      "DP-S2" = ["R13" "R26"];
      "DP-G8" = ["R25"];
      "DP-G9" = ["R15"];
      "G22" = ["R18" "R23" "R24"];
    };
  };

  pendingControls = {
    "services/netif/tests/vm/hostile.nix" = ["H13"];
  };
}
