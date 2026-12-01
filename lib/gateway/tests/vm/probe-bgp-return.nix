# probe-bgp-return (round 5, a throwaway probe).
#
# FRR 10.7.1 bgpd aborts in bgp_connect_timer ("assertion
# (!connection->t_read) failed") when ConnectRetry expires while
# DelayOpen runs (documentation/docs/reference/upstream-facts.md). The
# repo renders `timers connect 10` beside `timers delayopen 5` to avoid
# it. Round 5 saw the abort anyway when a peer came back after an
# outage. This probe cuts a peer off again and again and counts.
#
# Three pairs, six eBGP sessions each, the fabric's neighbour lines:
#   A: timers connect 10, timers delayopen 5   (what the repo renders)
#   B: timers connect 10, no delayopen
#   C: timers connect 5,  no delayopen
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  sessions = lib.range 1 6;
  variants = {
    "1" = {
      connect = 10;
      delayopen = true;
    };
    "2" = {
      connect = 10;
      delayopen = false;
    };
    "3" = {
      connect = 5;
      delayopen = false;
    };
  };
  # side 0 is `a`, side 1 is `b`
  node = pair: side: {pkgs, ...}: let
    variant = variants.${toString pair};
    peerSide = 1 - side;
    asn = 65000 + pair * 10 + side;
    peerAsn = 65000 + pair * 10 + peerSide;
    neighbor = k: let
      peer = "10.9.${toString (pair * 10 + k)}.${toString peerSide}";
    in ''
      neighbor ${peer} remote-as ${toString peerAsn}
      neighbor ${peer} bfd
      neighbor ${peer} bfd profile site
      neighbor ${peer} bfd check-control-plane-failure
      neighbor ${peer} timers 3 9
      neighbor ${peer} timers connect ${toString variant.connect}
      ${lib.optionalString variant.delayopen "neighbor ${peer} timers delayopen 5"}
    '';
    activate = k: "neighbor 10.9.${toString (pair * 10 + k)}.${toString peerSide} activate";
  in {
    imports = [
      (import ../../../../tests/ifstate-vm.nix {
        inherit ifstateOverlay;
        addresses =
          ["192.168.1.${toString (pair * 10 + side + 1)}/24"]
          ++ map (k: "10.9.${toString (pair * 10 + k)}.${toString side}/31") sessions;
        withBase = true;
      })
    ];
    virtualisation = {
      cores = 1;
      memorySize = 1024;
    };
    environment = {
      systemPackages = [
        pkgs.jq
        pkgs.nftables
      ];
      etc."dead.nft".text = ''
        table inet dead {
          chain pre {
            type filter hook prerouting priority -500; policy accept;
            iifname "eth1" counter drop
          }
          chain post {
            type filter hook postrouting priority 500; policy accept;
            oifname "eth1" counter drop
          }
        }
      '';
    };
    networking.firewall.enable = false;
    services.frr = {
      bgpd.enable = true;
      bfdd.enable = true;
      config = ''
        frr defaults datacenter
        bfd
         profile site
         !
        !
        router bgp ${toString asn}
         bgp router-id 192.168.1.${toString (pair * 10 + side + 1)}
         bgp graceful-restart
         bgp graceful-restart preserve-fw-state
         bgp graceful-restart restart-time 60
         bgp graceful-restart stalepath-time 60
         bgp graceful-restart select-defer-time 0
         no bgp default ipv4-unicast
         no bgp ebgp-requires-policy
         ${lib.concatMapStringsSep "\n " neighbor sessions}
         address-family ipv4 unicast
          network 192.168.1.${toString (pair * 10 + side + 1)}/32
          ${lib.concatMapStringsSep "\n  " activate sessions}
         exit-address-family
      '';
    };
  };
in {
  name = "probe-bgp-return";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory.machines = {
      a1 = {};
      b1 = {};
      a2 = {};
      b2 = {};
      a3 = {};
      b3 = {};
    };
  };

  nodes = {
    a1 = node 1 0;
    b1 = node 1 1;
    a2 = node 2 0;
    b2 = node 2 1;
    a3 = node 3 0;
    b3 = node 3 1;
  };

  testScript = ''
    import time

    start_all()
    PAIRS = {
        "A connect 10, delayopen 5": (a1, b1),
        "B connect 10, no delayopen": (a2, b2),
        "C connect 5, no delayopen": (a3, b3),
    }


    def finding(key, detail):
        print(f"FINDING {key}: {detail}")


    def established(m):
        out = m.execute("vtysh -c 'show bgp summary json' 2>/dev/null | jq '[.ipv4Unicast.peers[]? | select(.state == \"Established\")] | length'")[1].strip()
        return int(out) if out.isdigit() else 0


    def aborts(m):
        out = m.execute("journalctl -u frr --no-pager -o cat | grep -c 'bgp_connect_timer(): assertion' || true")[1].strip()
        return int(out) if out.isdigit() else 0


    def state(m):
        return m.execute("vtysh -c 'show bgp summary' 2>/dev/null | awk '/^10\\.9\\./{print $10}' | sort | uniq -c | tr -s ' ' | tr '\\n' ';'")[1].strip()


    with subtest("every session comes up"):
        for name, (a, b) in PAIRS.items():
            a.wait_for_unit("frr.service")
            b.wait_for_unit("frr.service")
        for name, (a, b) in PAIRS.items():
            a.wait_until_succeeds("test $(vtysh -c 'show bgp summary json' | jq '[.ipv4Unicast.peers[] | select(.state == \"Established\")] | length') -eq 6", timeout=120)
            finding(f"S0 {name}", f"{established(a)} of 6 established; frr: " + a.succeed("vtysh -c 'show version' | head -n 1").strip())
        finding("S0 neighbour lines of pair A", a1.succeed("vtysh -c 'show running-config' | grep 'neighbor 10.9.11.1' | tr -s ' ' | tr '\\n' ';'").strip())
        finding("S0 neighbour lines of pair B", a2.succeed("vtysh -c 'show running-config' | grep 'neighbor 10.9.21.1' | tr -s ' ' | tr '\\n' ';'").strip())

    with subtest("probe R (round 5): a peer is cut off and comes back, again and again"):
        CUTS = [14, 11, 17, 13, 20, 16, 12, 19, 15, 22, 18, 14, 25, 16]
        total = {name: 0 for name in PAIRS}
        for i, cut in enumerate(CUTS, start=1):
            for name, (a, b) in PAIRS.items():
                b.succeed("nft -f /etc/dead.nft")
            time.sleep(cut)
            for name, (a, b) in PAIRS.items():
                b.succeed("nft delete table inet dead")
            started = time.time()
            back: dict[str, float | None] = {name: None for name in PAIRS}
            while time.time() - started < 40:
                for name, (a, b) in PAIRS.items():
                    if back[name] is None and established(a) == 6 and established(b) == 6:
                        back[name] = round(time.time() - started, 1)
                if all(v is not None for v in back.values()) and time.time() - started > 18:
                    break
                time.sleep(1)
            row = {}
            for name, (a, b) in PAIRS.items():
                now = aborts(a) + aborts(b)
                row[name] = {"all 6 back after s": back[name], "bgpd aborts this cycle": now - total[name], "aborts so far": now}
                total[name] = now
            finding(f"R cycle {i}, cut {cut} s", row)
            # a pair whose bgpd aborted needs its sessions back before the next cut
            for name, (a, b) in PAIRS.items():
                a.wait_until_succeeds("test $(vtysh -c 'show bgp summary json' | jq '[.ipv4Unicast.peers[] | select(.state == \"Established\")] | length') -eq 6", timeout=120)
        for name, (a, b) in PAIRS.items():
            finding(f"R total, {name}", f"{total[name]} bgpd aborts in {len(CUTS)} cuts; sessions now: a {state(a)} b {state(b)}")
            finding(f"R journal, {name}", a.execute("journalctl -u frr --no-pager -o cat | grep -E 'assertion|scheduled from|watchfrr.*(bgpd state|restart)' | tail -n 4 | cut -c1-160 | tr '\\n' ';'")[1].strip())

    print("PROBE_BGP_RETURN_OK")
  '';
}
