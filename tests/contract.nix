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
    "lib/kube-cluster/tests/vm/hostile.nix" = {
      "DP-H4" = ["HT30"];
      "DP-K6" = ["K01" "K02" "K03" "K04" "K08" "K09" "K10" "K13" "K20" "K21" "K22" "K23" "K24" "K27" "K41" "K42"];
      "DP-K1" = ["K05" "K06" "K11" "K80" "K81" "K82"];
      "DP-K5" = ["K07" "K40"];
      "DP-F21" = ["AL01" "AL02" "AL03" "K113"];
      "DP-K3" = ["K17" "K18" "K55" "K61"];
      "DP-K2" = ["K60"];
      "DP-K4" = ["K58" "K62"];
      "DP-S4" = ["K57" "K63"];
      "DP-K21" = ["K64"];
      "DP-K10" = ["K65" "K66" "K67" "K71" "K112"];
      "DP-K13" = ["K59" "K68"];
      "DP-K11" = ["K69"];
      "DP-K15" = ["K72"];
      "DP-S1" = ["K73" "K74" "K105"];
      "DP-S5" = ["K75"];
      "DP-F4" = ["K14" "K15" "K16" "K43"];
      "DP-K14" = ["K28"];
      "D63" = ["K44"];
      "D78" = ["K25" "K26" "K34" "K50" "K53" "K54"];
      "D35" = ["K30" "K31" "K32" "K33"];
      "DP-K20" = ["H01" "H02" "H03" "H04" "H05"];
      "DP-K24" = ["H10" "H12" "H13" "H14" "H20" "H21"];
      "DP-K25" = ["H11"];
      "DP-K27" = ["K35" "K36"];
      "D96" = ["K29" "K107"];
      "DP-K29" = ["K106"];
      "DP-K30" = ["K108" "K109" "K110"];
    };
    "lib/kube-cluster/tests/vm/tailnet-join.nix" = {
      "D272" = ["KT01" "KT04" "KT05" "KT07" "KT08"];
      "D273" = ["KT02" "KT03" "KT06"];
    };
    "lib/kube-cluster/tests/vm/tailnet-hostile.nix" = {
      "D273" = ["KH01" "KH02" "KH03" "KH04" "KH05" "KH06" "KH07" "KH08"];
      "D272" = ["KH09"];
    };
    "lib/kube-cluster/tests/vm/tailnet-l7.nix" = {
      "DP-K27" = ["KL01" "KL02" "KL03" "KL04" "KL05" "KL07" "KL08"];
      "D303" = ["KL09" "KL10" "KL11"];
    };
    "lib/kube-cluster/tests/vm/tailnet-entry-hostile.nix" = {
      "D275" = ["EH00" "EH01" "EH02" "EH03" "EH04" "EH05" "EH06" "EH07"];
    };
    "lib/kube-cluster/tests/vm/tailnet-entry-node-hostile.nix" = {
      "D278" = ["EN00" "EN01" "EN02" "EN03" "EN04" "EN05" "EN06" "EN07" "EN08"];
    };
    "lib/kube-cluster/tests/vm/tailnet-ha.nix" = {
      "D272" = ["KA01" "KA02" "KA03" "KA04"];
    };
    "lib/kube-cluster/tests/vm/native-hostile-lan.nix" = {
      "D178" = ["NS01" "NS02" "NS03" "NS04" "NS05" "NS06" "NS07" "NS08" "NS09" "NS10"];
    };
    "lib/kube-cluster/tests/vm/native-hostile-hcloud.nix" = {
      "D178" = ["NH01" "NH02" "NH03" "NH04" "NH05" "NH06" "NH07" "NH08" "NH09" "NH10" "NH11" "NH13" "NH14" "NH15"];
      "D232" = ["NH12"];
      "D260" = ["NH16" "NH17"];
    };
    "lib/kube-cluster/tests/vm/data-plane.nix" = {
      "DP-K28" = ["K100" "K101" "K102" "K103"];
      "DP-F5" = ["K104"];
      "DP-H4" = ["HT30"];
      "DP-K17" = ["K70"];
      "DP-F15" = ["K97"];
      "DP-F19" = ["K93"];
      "DP-K9" = ["K99"];
    };
    "lib/kube-cluster/tests/vm/selective.nix" = {
      "DP-K8" = ["CM01" "CM02" "CM03" "CM04"];
      "D12" = ["CM05"];
      "D96" = ["CM06"];
    };
    "lib/kube-cluster/tests/vm/single.nix" = {
      "DP-K16" = ["K90" "K91" "K92"];
      "DP-F19" = ["K93" "K94"];
      "DP-F15" = ["K95"];
      "DP-K10" = ["K96"];
      "D96" = ["K37"];
    };
    "lib/kube-cluster/tests/vm/ha.nix" = {
      "DP-K30" = ["K111"];
      "DP-K10" = ["K87" "K88" "K89"];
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
    "services/floating-ip/tests/vm/default.nix" = {
      "DP-K22" = ["F01" "F02" "F03" "F04" "F10" "F20" "F21" "F30" "F31" "F32" "F40" "F50" "F51" "F52" "F60"];
      "DP-F24" = ["F33"];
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
    "services/ingress/tests/vm/gitops.nix" = {
      "D221" = ["IO01" "IO02" "IO03" "IO04" "IO07" "IO08" "IO09" "IO10" "IO11" "IO12"];
      "D204" = ["IO13"];
      "D222" = ["IO05" "IO06"];
    };
    "services/wireguard-mesh/tests/vm/default.nix" = {
      "D223" = ["WM06"];
      "D226" = ["WM01" "WM02" "WM03" "WM04" "WM05" "WM07"];
      "D227" = ["WM08"];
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
    "services/ingress/tests/vm/crowdsec.nix" = {
      "D187" = ["IC01" "IC02" "IC03" "IC04" "IC05" "IC06" "IC07" "IC08" "IC10" "IC12"];
      "D259" = ["IC17" "IC18" "IC19" "IC20"];
      "D262" = ["IC21" "IC22" "IC24" "IC26"];
      "D263" = ["IC23" "IC25"];
      "D195" = ["IC09" "IC11" "IC13" "IC14" "IC15" "IC16"];
      "D285" = ["IC27" "IC28"];
    };
    "services/ingress/tests/vm/cluster-logs.nix" = {
      "D249" = ["IY04" "IY11" "IY13" "IY15" "IY16"];
      "D253" = ["IY01" "IY02" "IY03" "IY05" "IY06" "IY07" "IY08" "IY09" "IY10" "IY12" "IY14"];
    };
    "services/ingress/tests/vm/cdn.nix" = {
      "D187" = ["IX04" "IX05" "IX07" "IX14" "IX15"];
      "D194" = ["IX01" "IX02" "IX03" "IX06" "IX08" "IX09" "IX10" "IX11" "IX12" "IX13" "IX16" "IX17"];
    };
    "services/ingress/tests/vm/clusters.nix" = {
      "D208" = ["IK01" "IK02" "IK03" "IK04" "IK05" "IK13" "IK14" "IK16"];
      "D215" = ["IK06" "IK07" "IK08" "IK09" "IK10" "IK11" "IK12" "IK15"];
    };
    "services/ingress/tests/vm/certs.nix" = {
      "D210" = ["IR01" "IR07"];
      "D211" = ["IR02" "IR03" "IR04" "IR05" "IR06"];
      "D229" = ["IR08" "IR09"];
    };
    "services/ingress/tests/vm/edge.nix" = {
      "D232" = ["IB05" "IB06" "IB07"];
      "D256" = ["IB01" "IB02" "IB03" "IB04" "IB09" "IB10"];
    };
    "services/ingress/tests/vm/mtls.nix" = {
      "D194" = ["IM01" "IM04" "IM08"];
      "D198" = ["IM05" "IM06" "IM07"];
      "D205" = ["IM02" "IM03"];
    };
    "services/ingress/tests/vm/entry.nix" = {
      "D186" = ["IE08" "IE09" "IE10"];
      "D198" = ["IE24" "IE25" "IE29"];
      "D213" = ["IE20" "IE21" "IE23"];
      "D257" = ["IE22"];
      "D214" = ["IE18" "IE19"];
      "D232" = ["IE30"];
      "D193" = ["IE06" "IE07" "IE12"];
      "D206" = ["IE04"];
      "D208" = ["IE01" "IE02" "IE03" "IE11" "IE13" "IE14" "IE15" "IE16" "IE17"];
      "D210" = ["IE05" "IE26" "IE28"];
      "D211" = ["IE27"];
    };
    "services/ingress/tests/vm/l4.nix" = {
      "D206" = ["IL09" "IL10" "IL16"];
      "D209" = ["IL01" "IL02" "IL03" "IL04" "IL05" "IL06" "IL07" "IL08" "IL11" "IL12" "IL13" "IL14" "IL15"];
    };
    "services/ingress/tests/vm/instances.nix" = {
      "D203" = ["II01" "II02" "II03" "II04" "II05" "II06" "II07" "II08" "II09" "II10" "II11"];
    };
    "services/monitoring/tests/vm/default.nix" = {
      "DP-K20" = ["M01" "M13"];
      "DP-K24" = ["M02" "M03" "M10" "M11" "M12" "M14" "M15" "M16"];
      "D97" = ["M20" "M21" "M22" "M23" "M24" "M25"];
    };
    "lib/kube-cluster/tests/vm/edge.nix" = {
      "DP-H4" = ["HT30"];
      "DP-F23" = ["E01" "E02" "E03"];
      "DP-F24" = ["E10" "E11" "E12" "E13" "E14"];
      "DP-F25" = ["E20"];
      "DP-S6" = ["E30" "E31"];
      "DP-F26" = ["E32" "E70" "E71" "E72" "E73"];
      "DP-F27" = ["E40"];
      "DP-F28" = ["E50" "E51"];
      "DP-F29" = ["E60" "E61" "E62"];
      "DP-K29" = ["E80" "E81"];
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
    "services/routed-fabric/tests/vm/hostile.nix" = {
      "D63" = ["F01" "F02" "F03" "F04" "F23" "F24" "F34"];
      "DP-F1" = ["F05" "F06" "F07" "F08" "F09" "F11" "F17" "F18" "F19" "F25" "C01" "C02" "C03" "C04"];
      "D77" = ["F10" "P3" "Z1" "Z2" "Z3"];
      "DP-F4" = ["F12" "F13" "F14" "F15" "F16" "F22" "F31"];
      "DP-F2" = ["F30"];
      "DP-F5" = ["F32"];
      "D75" = ["F20"];
      "DP-F3" = ["F21"];
      "DP-F12" = ["F26"];
      "DP-H3" = ["F27" "F28" "F29"];
      "DP-F11" = ["S01"];
      "DP-F18" = ["S02"];
      "DP-F16" = ["S03"];
    };
    "services/routed-fabric/tests/vm/suite.nix" = {
      "DP-F13" = ["F40"];
      "DP-F18" = ["F41" "F42"];
      "DP-F10" = ["F43"];
      "DP-F22" = ["F44" "F45"];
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
    "services/routed-fabric/tests/vm/hostile.nix" = ["C01" "C02" "C03" "C04" "F04" "F27" "Z1" "Z3"];
  };
}
