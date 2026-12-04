# nix-unit tests of the shared guards module (lib/guards, specs/guards.md).
{
  lib,
  pkgs,
}: let
  eval = guards:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../.
        {
          system.stateVersion = lib.trivial.release;
          networking.nftables.enable = true;
          services.openssh.ports = [22 2222];
          clanServices.guards = {enable = true;} // guards;
        }
      ];
    }).config;
  base = eval {
    tables = ["inet kube-test"];
    forward = {
      groups = {
        pods = ["cilium*" "lxc*"];
        fabric = ["rf0" "rf1"];
        # a group with no link renders no rule
        outside = [];
      };
      allow = [
        {
          from = "pods";
          to = "fabric";
        }
        {
          from = "fabric";
          to = "pods";
        }
        {
          from = "pods";
          to = "outside";
        }
      ];
    };
  };
  rules = config: lib.filter (line: line != "") (map lib.trim (lib.splitString "\n" config.networking.nftables.tables.clan-forward.content));
  failed = config: map (a: a.message) (lib.filter (a: !a.assertion && lib.hasPrefix "clanServices.guards" a.message) config.assertions);
in {
  # DP-H1: default deny; one counted rule per declared pair that has
  # links on both sides; replies pass; the drop is counted.
  test_forwardTable = {
    expr = rules base;
    expected = [
      "chain forward {"
      "type filter hook forward priority filter - 10; policy drop;"
      ''ct state established,related counter accept comment "replies"''
      ''iifname { "cilium*", "lxc*" } oifname { "rf0", "rf1" } counter accept comment "pair pods-fabric"''
      ''iifname { "rf0", "rf1" } oifname { "cilium*", "lxc*" } counter accept comment "pair fabric-pods"''
      ''counter drop comment "forward: no declared pair"''
      "}"
    ];
  };

  # "*" is every link: nft takes no all-wildcard name, so that side of
  # the rule has no interface match.
  test_anyLinkGroup = {
    expr = builtins.filter (lib.hasInfix "pair ") (rules (eval {
      forward = {
        groups = {
          any = ["*"];
          translator = ["jool0"];
        };
        allow = [
          {
            from = "any";
            to = "translator";
          }
          {
            from = "translator";
            to = "any";
          }
        ];
      };
    }));
    expected = [
      ''oifname { "jool0" } counter accept comment "pair any-translator"''
      ''iifname { "jool0" } counter accept comment "pair translator-any"''
    ];
  };

  # A machine that declares no pair forwards nothing.
  test_noPairForwardsNothing = {
    expr = rules (eval {});
    expected = [
      "chain forward {"
      "type filter hook forward priority filter - 10; policy drop;"
      ''ct state established,related counter accept comment "replies"''
      ''counter drop comment "forward: no declared pair"''
      "}"
    ];
  };

  # DP-H3: the verifier runs without a start limit and is bound to
  # nothing; the service's table, the forward table and the NixOS
  # firewall are verified; without a filter link there is no filter unit.
  test_verifier = let
    unit = base.systemd.services.clan-guard-verifier;
  in {
    expr = {
      restart = {inherit (unit.serviceConfig) Restart RestartSec;};
      limit = unit.unitConfig.StartLimitIntervalSec;
      bound = unit.bindsTo ++ unit.requires ++ unit.partOf;
      inherit (base.clanServices.guards.rendered) tables;
      filterUnit = base.systemd.services ? clan-source-filter;
    };
    expected = {
      restart = {
        Restart = "always";
        RestartSec = 2;
      };
      limit = 0;
      bound = [];
      tables = ["inet kube-test" "inet clan-forward" "inet nixos-fw"];
      filterUnit = false;
    };
  };

  # DP-S1: with a link to filter, the unit and the tool exist, and the
  # allow sets of links that are not filtered are left out.
  test_sourceFilter = let
    config = eval {
      sourceFilter = {
        links = ["eth1"];
        deny = ["10.1.0.0/16" "fd10:1::/56"];
        allow = {
          eth1 = ["10.1.9.0/24"];
          eth9 = ["10.1.8.0/24"];
        };
      };
    };
    inherit (config.clanServices.guards.rendered) filter;
  in {
    expr = {
      inherit (filter) links deny allow;
      unit = config.systemd.services ? clan-source-filter;
      first = lib.elem "network-pre.target" config.systemd.services.clan-source-filter.after;
    };
    expected = {
      links = ["eth1"];
      deny = ["10.1.0.0/16" "fd10:1::/56"];
      allow.eth1 = ["10.1.9.0/24"];
      unit = true;
      first = true;
    };
  };

  # Mistakes fail the evaluation.
  test_assertions = {
    expr = {
      undefinedGroup = failed (eval {
        forward.allow = [
          {
            from = "pods";
            to = "nowhere";
          }
        ];
        forward.groups.pods = ["lxc*"];
      });
      filterWithoutDeny = failed (eval {sourceFilter.links = ["eth1"];});
      noDeployPort = failed (eval {lockdown.tcpPorts = [];});
      fine = failed base;
    };
    expected = {
      undefinedGroup = ["clanServices.guards: forward.allow names a group that forward.groups does not define: nowhere"];
      filterWithoutDeny = ["clanServices.guards: sourceFilter.links is set and sourceFilter.deny is empty: the filter would drop nothing"];
      noDeployPort = ["clanServices.guards: lockdown.tcpPorts is empty: a lockdown would cut the deploy path (DP-H3)"];
      fine = [];
    };
  };
}
