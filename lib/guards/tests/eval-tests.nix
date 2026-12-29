# nix-unit tests of the shared guards module (lib/guards, specs/guards.md).
{
  lib,
  pkgs,
}: let
  eval = guards: evalWith guards {};
  evalWith = guards: extra:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../.
        extra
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
  # specs/host-services.md §7.2, §7.3: with Docker or Podman a
  # container network may start connections, and no pair leads into
  # one; Docker publishes on loopback by default; a declared container
  # that publishes wider is an eval error.
  test_containers = let
    docker = evalWith {} {virtualisation.docker.enable = true;};
    podman = evalWith {} {virtualisation.podman.enable = true;};
    wide = evalWith {} {
      virtualisation.docker.enable = true;
      virtualisation.oci-containers.containers = {
        open = {
          image = "x";
          ports = ["8080:80"];
        };
        local = {
          image = "x";
          ports = ["127.0.0.1:8081:80" "[::1]:8081:80"];
        };
      };
    };
  in {
    expr = {
      dockerOut = lib.any (lib.hasInfix ''iifname { "docker*", "br-*", "podman*" } counter accept comment "pair containers-anywhere"'') (rules docker);
      dockerIn = lib.any (line: lib.hasInfix "oifname" line && lib.hasInfix "docker" line) (rules docker);
      dockerBind = docker.virtualisation.docker.daemon.settings.ip;
      podmanOut = lib.any (lib.hasInfix ''pair containers-anywhere'') (rules podman);
      none = lib.any (lib.hasInfix "containers") (rules base);
      wide = failed wide != [] && lib.hasInfix "open: 8080:80" (builtins.head (failed wide)) && !(lib.hasInfix "local:" (builtins.head (failed wide)));
      clean = failed docker;
    };
    expected = {
      dockerOut = true;
      dockerIn = false;
      dockerBind = "127.0.0.1";
      podmanOut = true;
      none = false;
      wide = true;
      clean = [];
    };
  };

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
          zone = ["lan0"];
        };
        allow = [
          {
            from = "any";
            to = "zone";
          }
          {
            from = "zone";
            to = "any";
          }
        ];
      };
    }));
    expected = [
      ''oifname { "lan0" } counter accept comment "pair any-zone"''
      ''iifname { "lan0" } counter accept comment "pair zone-any"''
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

  # DP-H3 (R7): every load of the ruleset records the digests of the
  # guard tables (a failed record never fails the load), and the
  # verifier is still bound to nothing.
  test_verifierDigests = let
    unit = base.systemd.services.nftables.serviceConfig;
    record = "-${lib.getExe base.clanServices.guards.rendered.digest} record";
  in {
    expr = {
      startPost = lib.elem record unit.ExecStartPost;
      # after the ruleset is loaded, never before
      reloadLast = lib.last unit.ExecReload == record;
      # the tables the digests cover (read at eval: no build in nix-unit)
      inherit (base.clanServices.guards.rendered) tables;
      runtime = base.systemd.services.clan-guard-verifier.serviceConfig.RuntimeDirectory;
    };
    expected = {
      startPost = true;
      reloadLast = true;
      tables = ["inet kube-test" "inet clan-forward" "inet nixos-fw"];
      runtime = "clan-guard-verifier";
    };
  };

  # R31: a host role that forwards through links of its own gets a
  # group, no pair, and a warning until a pair names the group.
  test_hostRoleWarnings = let
    roles = evalWith {} {
      services.tailscale = {
        enable = true;
        useRoutingFeatures = "server";
      };
      virtualisation.libvirtd.enable = true;
      containers.web = {
        privateNetwork = true;
        config = {};
      };
    };
    named = evalWith {
      forward.allow = [
        {
          from = "libvirt";
          to = "anywhere";
        }
      ];
    } {virtualisation.libvirtd.enable = true;};
    ours = config: lib.filter (lib.hasPrefix "clanServices.guards") config.warnings;
  in {
    expr = {
      groups = lib.filterAttrs (name: _: lib.elem name ["tailscale" "libvirt" "nixos-containers" "anywhere"]) roles.clanServices.guards.forward.groups;
      pairs = roles.clanServices.guards.forward.allow;
      warned = map (w: builtins.head (builtins.match ".*the group '([a-z-]+)'.*" w)) (ours roles);
      quiet = ours named;
      pairRule = lib.any (lib.hasInfix ''iifname { "virbr*" } counter accept comment "pair libvirt-anywhere"'') (rules named);
      none = ours base;
    };
    expected = {
      groups = {
        tailscale = ["tailscale0"];
        libvirt = ["virbr*"];
        nixos-containers = ["ve-web"];
        anywhere = ["*"];
      };
      pairs = [];
      warned = ["tailscale" "libvirt" "nixos-containers"];
      quiet = [];
      pairRule = true;
      none = [];
    };
  };

  # DP-H3: a lockdown keeps the deploy path open: every port sshd
  # listens on, also one named only in a listen address. It is no
  # option: the deploy path is sshd's.
  test_lockdownKeepsDeployPorts = {
    expr = {
      plain = base.clanServices.guards.rendered.deployPorts;
      listen =
        (evalWith {} {
          services.openssh.listenAddresses = [
            {
              addr = "0.0.0.0";
              port = 2200;
            }
            {addr = "[::]";}
          ];
        })
        .clanServices
        .guards
        .rendered
        .deployPorts;
    };
    expected = {
      plain = [22 2222];
      listen = [22 2222 2200];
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
        admit = {
          eth1 = ["203.0.113.10/32" "203.0.113.10/32" "fe80::/10"];
          # a link named only here is filtered too
          eth2 = ["198.51.100.1/32"];
        };
        answering = ["eth2" "eth2"];
      };
    };
    inherit (config.clanServices.guards.rendered) filter;
  in {
    expr = {
      inherit (filter) links deny allow admit answering;
      unit = config.systemd.services ? clan-source-filter;
      first = lib.elem "network-pre.target" config.systemd.services.clan-source-filter.after;
    };
    expected = {
      links = ["eth1" "eth2"];
      deny = ["10.1.0.0/16" "fd10:1::/56"];
      allow.eth1 = ["10.1.9.0/24"];
      admit = {
        eth1 = ["203.0.113.10/32" "fe80::/10"];
        eth2 = ["198.51.100.1/32"];
      };
      answering = ["eth2"];
      unit = true;
      first = true;
    };
  };

  # DP-K1, DP-F21: the destination guard alone (inside links, no deny
  # set) brings the filter unit; the deny set is not required for it.
  test_destinationGuard = let
    config = eval {
      sourceFilter.guard = {
        links = ["wg0"];
        destinations = ["10.2.0.0/16" "fd10:2::/112"];
        sources = ["192.168.77.3/32"];
      };
    };
  in {
    expr = {
      inherit (config.clanServices.guards.rendered.filter) guard links;
      unit = config.systemd.services ? clan-source-filter;
      noDenyNeeded = failed config;
    };
    expected = {
      guard = {
        links = ["wg0"];
        destinations = ["10.2.0.0/16" "fd10:2::/112"];
        sources = ["192.168.77.3/32"];
      };
      links = [];
      unit = true;
      noDenyNeeded = [];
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
      # DP-F26: an empty admit list would take nothing
      admitEmpty = failed (eval {
        sourceFilter = {
          links = ["eth1"];
          deny = ["10.1.0.0/16"];
          admit.eth1 = [];
        };
      });
      answeringUnknown = failed (eval {
        sourceFilter = {
          links = ["eth1"];
          deny = ["10.1.0.0/16"];
          answering = ["eth1"];
        };
      });
      fine = failed base;
    };
    expected = {
      undefinedGroup = ["clanServices.guards: forward.allow names a group that forward.groups does not define: nowhere"];
      filterWithoutDeny = ["clanServices.guards: sourceFilter.links is set and sourceFilter.deny is empty: the filter would drop nothing"];
      admitEmpty = ["clanServices.guards: a link in sourceFilter.admit has no destinations: it would take nothing"];
      answeringUnknown = ["clanServices.guards: a link in sourceFilter.answering is not in sourceFilter.admit: it has no addresses to answer from"];
      fine = [];
    };
  };
}
