# The shared guards (specs/data-plane-contract.md DP-H1, DP-H3, DP-S1,
# DP-S5). One NixOS module for every service that has a guard:
#
#   the forward table   `inet clan-forward`: a machine forwards only
#                       between declared link pairs. Default deny, both
#                       families. Each service names its link groups and
#                       the pairs it needs; its own table judges the rest.
#   the source filter   a tcx program, FIRST on the ingress of every link
#                       that carries outside senders: a packet whose
#                       source is an inside address is dropped before
#                       Cilium or netfilter sees it.
#   the verifier        a loop that notices a missing guard table or a
#                       missing source filter, closes the machine with a
#                       lockdown table and puts the guard back. Nothing is
#                       bound to nftables.service, and sshd is never
#                       stopped.
#
# A service turns the module on (`enable`), registers its guard tables
# (`tables`), its links (`forward.groups`, `forward.allow`) and, on a
# machine with outside links beside Cilium, the source filter.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) types mkOption;
  cfg = config.clanServices.guards;

  quoted = (import ../nft.nix {inherit lib;}).nameSet;
  group = name: lib.unique (cfg.forward.groups.${name} or []);

  # one rule per declared pair whose two groups hold a link
  pairs = lib.unique (map (pair: {inherit (pair) from to;}) cfg.forward.allow);
  # A group that holds "*" is every link: nft takes no all-wildcard
  # name, so that side of the rule has no match.
  side = keyword: names:
    if lib.elem "*" names
    then ""
    else "${keyword} ${quoted names} ";
  pairRules =
    lib.concatMap (
      pair:
        lib.optional (group pair.from != [] && group pair.to != [])
        ''${side "iifname" (group pair.from)}${side "oifname" (group pair.to)}counter accept comment "pair ${pair.from}-${pair.to}"''
    )
    pairs;

  dockerOn = config.virtualisation.docker.enable or false;
  podmanOn = config.virtualisation.podman.enable or false;
  # "<name>: <port spec>" of every declared container port that is not
  # published on loopback
  publishedWide = lib.concatLists (
    lib.mapAttrsToList (
      name: container:
        map (port: "${name}: ${port}") (
          builtins.filter (port: !(lib.hasPrefix "127." port || lib.hasPrefix "[::1]:" port)) (container.ports or [])
        )
    ) (config.virtualisation.oci-containers.containers or {})
  );

  forwardTable = "clan-forward";
  lockdownTable = "clan-lockdown";
  # The deploy path stays open in a lockdown: every port sshd listens on.
  deployPorts = lib.unique (
    config.services.openssh.ports
    ++ lib.filter (port: port != null) (map (listen: listen.port or null) config.services.openssh.listenAddresses)
  );
  # The NixOS firewall's table is a guard on every machine: it stays on
  # in every service (G25).
  guardTables = lib.unique (
    cfg.tables
    ++ ["inet ${forwardTable}"]
    ++ lib.optional (config.networking.firewall.enable && config.networking.nftables.enable) "inet nixos-fw"
  );

  lockdownRules = pkgs.writeText "clan-lockdown.nft" ''
    table inet ${lockdownTable}
    delete table inet ${lockdownTable}
    table inet ${lockdownTable} {
      chain input {
        type filter hook input priority -450; policy drop;
        iifname "lo" accept
        ${lib.optionalString (deployPorts != []) "tcp dport { ${lib.concatMapStringsSep ", " toString deployPorts} } accept"}
        meta l4proto ipv6-icmp accept
        counter drop comment "lockdown input"
      }
      chain forward {
        type filter hook forward priority -450; policy drop;
        counter drop comment "lockdown forward"
      }
    }
  '';

  filterOn = filterSets.links != [] || cfg.sourceFilter.guard.links != [];
  filterObject = pkgs.runCommand "clan-source-filter.o" {nativeBuildInputs = [pkgs.llvmPackages.clang-unwrapped];} ''
    clang -O2 -g -target bpf -I${pkgs.libbpf}/include -I${pkgs.linuxHeaders}/include -c ${./source-filter.bpf.c} -o $out
  '';
  filterSets = {
    # a link with an admit list is an outside link: the filter is on it
    links = lib.unique (cfg.sourceFilter.links ++ builtins.attrNames cfg.sourceFilter.admit);
    deny = lib.unique cfg.sourceFilter.deny;
    allow = lib.mapAttrs (_: lib.unique) (lib.filterAttrs (link: _: lib.elem link cfg.sourceFilter.links) cfg.sourceFilter.allow);
    admit = lib.mapAttrs (_: lib.unique) cfg.sourceFilter.admit;
    guard = {
      links = lib.unique cfg.sourceFilter.guard.links;
      destinations = lib.unique cfg.sourceFilter.guard.destinations;
      sources = lib.unique cfg.sourceFilter.guard.sources;
    };
  };
  filterConfig = pkgs.writeText "clan-source-filter.json" (builtins.toJSON (filterSets // {object = "${filterObject}";}));
  filterTool = pkgs.writers.writePython3Bin "clan-source-filter" {flakeIgnore = ["E501"];} (builtins.readFile ./source-filter.py);

  verifier = pkgs.writeShellApplication {
    name = "clan-guard-verifier";
    runtimeInputs = [pkgs.nftables pkgs.coreutils pkgs.systemd] ++ lib.optionals filterOn [filterTool pkgs.bpftools];
    text = ''
      # The guard tables that must exist, as "family name".
      wanted=(${lib.escapeShellArgs guardTables})

      # One nft call a round: `have` lists the tables, `reason` names a
      # missing guard table (empty while every one is there). Matching is
      # done in the shell: no fork per table.
      have=""
      reason=""
      look() {
        reason=""
        if ! have=$(nft list tables 2>/dev/null); then
          reason="nft does not answer"
          return 0
        fi
        local table
        for table in "''${wanted[@]}"; do
          if [[ $'\n'"$have"$'\n' != *$'\n'"table $table"$'\n'* ]]; then
            reason=$table
            return 0
          fi
        done
        return 0
      }
      locked() { [[ $'\n'"$have"$'\n' == *$'\n'"table inet ${lockdownTable}"$'\n'* ]]; }
      lock() { locked || { nft -f ${lockdownRules} && echo "guard missing ($1): lockdown loaded"; }; }
      unlock() { if locked; then nft delete table inet ${lockdownTable} && echo "guards back: lockdown lifted"; fi; }

      last=0
      restore() {
        # at most one restore every five seconds: a guard that cannot
        # come back leaves the machine locked, not in a reload loop
        [ $((EPOCHSECONDS - last)) -ge 5 ] || return 0
        last=$EPOCHSECONDS
        "$@" || true
      }

      # The result of the last source filter check: a failed filter keeps
      # the machine locked until a later check passes (DP-S5).
      filter_ok=1
      tick=0
      while true; do
        tick=$((tick + 1))
        look
        # A restart of nftables.service leaves no table for a moment: look
        # twice, 0.2 s apart, before the machine is closed. A lockdown
        # drops BFD on every link, so it is for a guard that stays away.
        if [ -n "$reason" ]; then
          sleep 0.2
          look
        fi
        ${lib.optionalString filterOn ''
        # the filter check starts a program: every third round, and in the
        # first, so a restarted loop never lifts a filter lockdown unchecked
        if [ $((tick % 3)) = 1 ]; then
          if clan-source-filter check ${filterConfig} >/dev/null 2>&1; then
            filter_ok=1
          # A link that came up, or a filter that was detached: attach at
          # once. Only when that fails the machine closes.
          elif clan-source-filter apply ${filterConfig} && clan-source-filter check ${filterConfig} >/dev/null; then
            echo "source filter attached again"
            filter_ok=1
          else
            filter_ok=0
          fi
        fi
      ''}
        if [ -n "$reason" ]; then
          lock "table $reason"
          restore systemctl reload-or-restart nftables.service
        elif [ "$filter_ok" = 0 ]; then
          lock "source filter"
        else
          unlock
        fi
        sleep 0.3
      done
    '';
  };
in {
  options.clanServices.guards = {
    enable = lib.mkEnableOption "the shared guards: the forward table and the guard verifier";

    tables = mkOption {
      type = types.listOf (types.strMatching "(inet|ip|ip6) [A-Za-z0-9_-]+");
      default = [];
      example = ["inet routed-fabric-fleet"];
      description = ''
        The guard tables of this machine, as `<family> <name>`. Each
        service adds its own. While one is missing the verifier closes
        the machine and reloads nftables (DP-H3).
      '';
    };

    forward = {
      groups = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = {};
        example = {
          pods = ["lxc*" "cilium*"];
          fabric = ["rf0123456789abc"];
        };
        description = ''
          Named link groups (nft interface names; a trailing `*` is a
          wildcard, and `"*"` alone is every link). Several services may
          add links to one group.
        '';
      };
      allow = mkOption {
        type = types.listOf (types.submodule {
          options = {
            from = mkOption {
              type = types.str;
              description = "The group a packet arrives by.";
            };
            to = mkOption {
              type = types.str;
              description = "The group it leaves by.";
            };
          };
        });
        default = [];
        description = ''
          The link pairs between which this machine forwards (DP-H1). A
          pair is one direction. Replies to a forwarded flow pass.
          Everything else is dropped and counted. A service's own table
          still judges what passes here.
        '';
      };
    };

    sourceFilter = {
      links = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Links that carry outside senders beside Cilium (exact names):
          the source filter is attached first on their ingress (DP-S1).
          A link that does not exist yet gets it when it appears.
        '';
      };
      deny = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Source ranges no outside sender may claim (CIDRs, both
          families): the fabric pools, the pod CIDRs, the fabric origins.
        '';
      };
    };

    sourceFilter.allow = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = {};
      example = {"br-guest" = ["192.168.10.0/24"];};
      description = ''
        Per link: sources that are at home on that link and pass there,
        though `deny` names them (a router's fabric zone sends from its
        own origin on its zone link, DP-S2). Looked up before `deny`.
      '';
    };

    sourceFilter.admit = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = {};
      example = {"ei-0123456789" = ["203.0.113.10/32" "10.250.0.1/32"];};
      description = ''
        Per link: the only destinations the link takes (CIDRs, both
        families). The filter is attached to the link (it joins `links`).
        Any other destination is dropped and counted on the link, ahead
        of Cilium, which would hand a packet to a pod's
        own address straight to the pod (an edge tunnel carries outside
        sources to entry addresses only, DP-F26).
      '';
    };

    # The destination guard (DP-K1, DP-F21): part of the same program, so
    # it runs ahead of Cilium too.
    sourceFilter.guard = {
      links = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Inside links (exact names, a fabric link) the program is also
          attached to, for the destination guard only: the deny sets do
          not apply there. The guard also holds on `sourceFilter.links`.
        '';
      };
      destinations = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["10.2.0.0/16" "fd10:2::/112"];
        description = ''
          Guarded destinations (CIDRs, both families): on every link the
          program is on, a packet to one of them passes only from
          `sources`, and is dropped and counted otherwise. Used for a
          cluster's Service CIDRs, which Cilium answers ahead of netfilter.
        '';
      };
      sources = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "The sources that may reach `destinations` (exact addresses or CIDRs).";
      };
    };

    rendered = mkOption {
      type = types.raw;
      internal = true;
      readOnly = true;
      description = "What the verifier checks, the filter loads and a lockdown keeps open, for tests: `tables`, `filter`, `deployPorts`.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Docker and Podman on a machine with guards (specs/host-services.md
    # §7.2, §7.3). A container network may start a connection to any
    # link; no pair leads INTO one, so a published port is closed to
    # every other link, also one published by hand on every address.
    # The machine's own sockets still reach its containers (output, not
    # forward).
    clanServices.guards.forward = lib.mkIf (dockerOn || podmanOn) {
      groups = {
        containers = ["docker*" "br-*" "podman*"];
        anywhere = ["*"];
      };
      allow = [
        {
          from = "containers";
          to = "anywhere";
        }
      ];
    };
    # A published port binds loopback unless the container says
    # otherwise (Docker's own default is every address).
    virtualisation.docker.daemon.settings.ip = lib.mkIf dockerOn (lib.mkDefault "127.0.0.1");

    clanServices.guards.rendered = {
      tables = guardTables;
      filter = filterSets;
      inherit deployPorts;
    };

    assertions = [
      {
        # specs/host-services.md §7.2: a declared container publishes
        # on loopback, or runs with the host's network and is then a
        # host socket that every gate judges
        assertion = publishedWide == [];
        message = "clanServices.guards: these declared containers publish a port on an address that is not loopback: ${lib.concatStringsSep ", " publishedWide}. On a machine with guards a published port is closed to other links anyway. Publish on 127.0.0.1 or [::1], or give the container the host's network ('--network=host') and export it as a host service";
      }
      {
        assertion = lib.all (pair: cfg.forward.groups ? ${pair.from} && cfg.forward.groups ? ${pair.to}) cfg.forward.allow;
        message = "clanServices.guards: forward.allow names a group that forward.groups does not define: ${
          lib.concatStringsSep ", " (lib.unique (lib.concatMap (pair: lib.filter (name: !(cfg.forward.groups ? ${name})) [pair.from pair.to]) cfg.forward.allow))
        }";
      }
      {
        assertion = lib.all (cidrs: cidrs != []) (builtins.attrValues cfg.sourceFilter.admit);
        message = "clanServices.guards: a link in sourceFilter.admit has no destinations: it would take nothing";
      }
      {
        assertion = cfg.sourceFilter.links == [] || cfg.sourceFilter.deny != [];
        message = "clanServices.guards: sourceFilter.links is set and sourceFilter.deny is empty: the filter would drop nothing";
      }
    ];

    networking.nftables.enable = lib.mkDefault true;
    networking.nftables.tables.${forwardTable} = {
      family = "inet";
      content = ''
        chain forward {
          type filter hook forward priority filter - 10; policy drop;
          ct state established,related counter accept comment "replies"
          ${lib.concatStringsSep "\n    " pairRules}
          counter drop comment "forward: no declared pair"
        }
      '';
    };

    environment.systemPackages = lib.optionals filterOn [filterTool pkgs.bpftools];

    systemd.services = {
      # No unit is bound to nftables.service (DP-H3): a stop, a flush or
      # a deleted table is seen here within a second.
      clan-guard-verifier = {
        description = "Close the machine while a guard is missing, and put the guard back";
        wantedBy = ["multi-user.target"];
        after = ["nftables.service"];
        # A changed table list or lockdown must reach the running loop.
        restartTriggers = [verifier];
        # the lockdown table, if loaded, stays over a restart: the new
        # loop lifts it when the guards are there
        serviceConfig = {
          ExecStart = lib.getExe verifier;
          Restart = "always";
          RestartSec = 2;
        };
        unitConfig.StartLimitIntervalSec = 0;
      };

      clan-source-filter = lib.mkIf filterOn {
        description = "Attach the source filter ahead of Cilium (DP-S1)";
        wantedBy = ["multi-user.target"];
        after = ["network-pre.target" "ifstate.service"];
        path = [pkgs.bpftools];
        restartTriggers = [filterConfig];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe filterTool} apply ${filterConfig}";
        };
      };
    };
  };
}
