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

  # R31: host roles that forward through links of their own. The
  # forward table drops their traffic until a pair names their group
  # (default deny, DP-H1): each gets a group, and a warning while no pair
  # names it.
  tailscaleRouting = (config.services.tailscale.enable or false) && lib.elem (config.services.tailscale.useRoutingFeatures or "none") ["server" "both"];
  containerLinks = lib.unique (lib.mapAttrsToList (
    name: container:
      if container.hostBridge or null != null
      then container.hostBridge
      else "ve-${name}"
  ) (lib.filterAttrs (_: container: container.privateNetwork or false) (config.containers or {})));
  hostRoles = lib.filter (role: role.on) [
    {
      on = tailscaleRouting;
      group = "tailscale";
      links = [(config.services.tailscale.interfaceName or "tailscale0")];
      what = "Tailscale routing (services.tailscale.useRoutingFeatures)";
    }
    {
      on = config.virtualisation.libvirtd.enable or false;
      group = "libvirt";
      links = ["virbr*"];
      what = "libvirtd";
    }
    {
      on = config.virtualisation.incus.enable or false;
      group = "incus";
      links = ["incusbr*"];
      what = "Incus";
    }
    {
      on = containerLinks != [];
      group = "nixos-containers";
      links = containerLinks;
      what = "NixOS containers with privateNetwork";
    }
  ];
  named = group: lib.any (pair: pair.from == group || pair.to == group) cfg.forward.allow;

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
    allow = lib.mapAttrs (_: lib.unique) (lib.filterAttrs (link: _: lib.elem link filterSets.links) cfg.sourceFilter.allow);
    admit = lib.mapAttrs (_: lib.unique) cfg.sourceFilter.admit;
    answering = lib.unique cfg.sourceFilter.answering;
    guard = {
      links = lib.unique cfg.sourceFilter.guard.links;
      destinations = lib.unique cfg.sourceFilter.guard.destinations;
      sources = lib.unique cfg.sourceFilter.guard.sources;
    };
  };
  filterConfig = pkgs.writeText "clan-source-filter.json" (builtins.toJSON (filterSets // {object = "${filterObject}";}));
  filterTool = pkgs.writers.writePython3Bin "clan-source-filter" {flakeIgnore = ["E501"];} (builtins.readFile ./source-filter.py);

  # DP-H3 (R7): a guard table that is there but emptied or changed in
  # place (`nft flush table`, a deleted rule or chain, a changed policy)
  # is a guard that is gone. Its digest: the table, its chains and rules
  # and its static sets, with handles, counters, quota and `last` use
  # left out, and the elements of a dynamic set (a meter) too, with their
  # number (nftables 1.1.7 writes `count` for a set that holds elements:
  # traffic would read as an edit, VM run 2026-12-08).
  digestFilter = pkgs.writeText "clan-guard-digest.jq" ''
    [.nftables[]
     | select(has("table") or has("chain") or has("rule") or has("set") or has("map") or has("flowtable"))
     | walk(if type == "object" then del(.handle, .packets, .bytes, .used, .used_unit) else . end)
     | if (has("set") or has("map")) and (((.set // .map).flags // []) | (if type == "string" then [.] else . end) | any(. == "dynamic" or . == "timeout"))
       then del(.set.elem, .map.elem, .set.count, .map.count) else . end]
  '';
  referenceFile = "/run/clan-guards/reference";
  digestTool = pkgs.writeShellApplication {
    name = "clan-guard-digest";
    runtimeInputs = [pkgs.nftables pkgs.jq pkgs.coreutils];
    text = ''
      # One line per guard table: "<family> <name> <digest>", or
      # "<family> <name> missing". `record` writes them as the reference
      # the verifier compares with: nftables.service runs it after every
      # load, so a deploy that changes a table changes the reference too.
      digests() {
        local table json
        for table in ${lib.escapeShellArgs guardTables}; do
          # shellcheck disable=SC2086
          if json=$(nft -j list table $table 2>/dev/null); then
            printf '%s %s\n' "$table" "$(jq -cS -f ${digestFilter} <<<"$json" | sha256sum | cut -c1-16)"
          else
            printf '%s missing\n' "$table"
          fi
        done
      }
      if [ "''${1:-}" = record ]; then
        mkdir -p "$(dirname ${referenceFile})"
        digests >${referenceFile}.tmp
        mv ${referenceFile}.tmp ${referenceFile}
      else
        digests
      fi
    '';
  };

  verifier = pkgs.writeShellApplication {
    name = "clan-guard-verifier";
    runtimeInputs = [pkgs.nftables pkgs.coreutils pkgs.systemd digestTool] ++ lib.optionals filterOn [filterTool pkgs.bpftools];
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

      # The content of every guard table against the digests its last
      # load recorded (R7). `changed` names a table whose rules differ;
      # while one does it is compared every round, else every tenth.
      changed=""
      compare() {
        changed=""
        local now
        if [ ! -s ${referenceFile} ]; then
          # no load recorded one since boot: what is there now is it
          clan-guard-digest record
          return 0
        fi
        now=$(clan-guard-digest)
        [ "$now" != "$(<${referenceFile})" ] || return 0
        # a load records its digests just after it: look again
        sleep 0.5
        now=$(clan-guard-digest)
        [ "$now" != "$(<${referenceFile})" ] || return 0
        local -a seen recorded
        local i
        mapfile -t seen <<<"$now"
        mapfile -t recorded <${referenceFile}
        for i in "''${!seen[@]}"; do
          if [ "''${seen[$i]}" != "''${recorded[$i]:-}" ]; then
            changed=''${seen[$i]% *}
            return 0
          fi
        done
        changed="the list of guard tables"
      }

      # The result of the last source filter check: a failed filter keeps
      # the machine locked until a later check passes (DP-S5).
      filter_ok=1
      tick=0
      ${lib.optionalString filterOn ''
        # The filter (R18): each link that exists has its pinned tcx link
        # (a stat a round, no fork); the full check (the link's info and
        # one bpftool run) every tenth round, and every round while the
        # filter fails. `apply` runs in the background, so the tables are
        # checked meanwhile.
        links=(${lib.escapeShellArgs (filterSets.links ++ filterSets.guard.links)})
        pins=/sys/fs/bpf/clan-source-filter/links
        done_file=/run/clan-guard-verifier/apply.done
        failing=0
        applying=0
        started=0
        pinned() {
          local link
          for link in "''${links[@]}"; do
            if [ -e "/sys/class/net/$link" ] && [ ! -e "$pins/$link" ]; then
              return 1
            fi
          done
          return 0
        }
        filter() {
          local now=''${EPOCHREALTIME/[.,]/} ended=0
          if [ "$applying" = 1 ] && [ -e "$done_file" ]; then
            applying=0
            ended=1
          fi
          # a missing pin is a failed check: no program start for it
          if pinned; then
            if [ $((tick % 10)) != 1 ] && [ "$failing" = 0 ] && [ "$applying" = 0 ]; then
              return 0
            fi
            if clan-source-filter check ${filterConfig} >/dev/null 2>&1; then
              if [ "$failing" != 0 ]; then
                echo "source filter attached again"
              fi
              failing=0
              filter_ok=1
              return 0
            fi
          fi
          if [ "$failing" = 0 ]; then
            failing=$now
          fi
          # A link that came up, or a filter that was detached: attach
          # at once, in the background; again at most every two seconds.
          if [ "$applying" = 0 ] && [ $((now - started)) -ge 2000000 ]; then
            rm -f "$done_file"
            { clan-source-filter apply ${filterConfig} || true; touch "$done_file"; } &
            applying=1
            started=$now
          fi
          # The machine closes when an apply ended and the filter is still
          # not first, or after three seconds (an apply that waits for
          # the lock).
          if [ "$ended" = 1 ] || [ $((now - failing)) -ge 3000000 ]; then
            filter_ok=0
          fi
        }
      ''}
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
        if [ -z "$reason" ] && { [ -n "$changed" ] || [ $((tick % 10)) = 6 ]; }; then
          compare
        fi
        ${lib.optionalString filterOn "filter"}
        if [ -n "$reason" ]; then
          lock "table $reason"
          restore systemctl reload-or-restart nftables.service
        elif [ -n "$changed" ]; then
          lock "table $changed changed"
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
        An exact host entry (/32, /128) also passes before the rule on
        the host's own addresses (an edge border's self link carries
        the address of its other end); a wider range does not.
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

    sourceFilter.answering = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["pe0"];
      description = ''
        Links of `admit` that also take a packet whose source is an
        admitted address, unless it goes to an address of `deny` or to
        one of the machine's own: a tunnel that carries requests to the
        addresses and replies from them.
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

    forwarding = {
      ipv4 = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether the machine forwards IPv4. Every service that needs it
          says so here: NixOS takes one definition of a sysctl key, so two
          services on one machine (a router that is an edge border)
          cannot each write the key. It holds without `enable`.
        '';
      };
      ipv6 = mkOption {
        type = types.bool;
        default = false;
        description = "Whether the machine forwards IPv6. As `forwarding.ipv4`.";
      };
    };

    rendered = mkOption {
      type = types.raw;
      internal = true;
      readOnly = true;
      description = "What the verifier checks, the filter loads and a lockdown keeps open, for tests: `tables`, `filter`, `deployPorts`.";
    };
  };

  config = lib.mkMerge [
    # The one writer of the forwarding sysctls. What may be forwarded is
    # the forward table's and each service's own guard's question.
    {
      boot.kernel.sysctl = lib.mkMerge [
        (lib.mkIf cfg.forwarding.ipv4 {"net.ipv4.conf.all.forwarding" = 1;})
        (lib.mkIf cfg.forwarding.ipv6 {"net.ipv6.conf.all.forwarding" = 1;})
      ];
    }
    (lib.mkIf cfg.enable {
      # Docker and Podman on a machine with guards (specs/host-services.md
      # §7.2, §7.3). A container network may start a connection to any
      # link; no pair leads INTO one, so a published port is closed to
      # every other link, also one published by hand on every address.
      # The machine's own sockets still reach its containers (output, not
      # forward).
      clanServices.guards.forward = lib.mkMerge [
        (lib.mkIf (dockerOn || podmanOn) {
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
        })
        (lib.mkIf (hostRoles != []) {
          groups = lib.listToAttrs (map (role: lib.nameValuePair role.group role.links) hostRoles) // {anywhere = ["*"];};
        })
      ];
      warnings = map (role: "clanServices.guards: ${role.what} is on, and no clanServices.guards.forward.allow pair names the group '${role.group}' (${lib.concatStringsSep ", " role.links}): the forward table drops what it forwards (default deny, DP-H1). To let it reach out, add { from = \"${role.group}\"; to = \"anywhere\"; }; replies pass on their own.") (lib.filter (role: !(named role.group)) hostRoles);
      # A published port binds loopback unless the container says
      # otherwise (Docker's own default is every address).
      virtualisation.docker.daemon.settings.ip = lib.mkIf dockerOn (lib.mkDefault "127.0.0.1");

      clanServices.guards.rendered = {
        tables = guardTables;
        filter = filterSets;
        inherit deployPorts;
        digest = digestTool;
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
          assertion = lib.all (link: cfg.sourceFilter.admit ? ${link}) cfg.sourceFilter.answering;
          message = "clanServices.guards: a link in sourceFilter.answering is not in sourceFilter.admit: it has no addresses to answer from";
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

      # `clan-guard-digest record`: a guard table changed on purpose (a
      # test's control, a debug session) becomes the reference, or the
      # verifier puts the table back within seconds (R7)
      environment.systemPackages = [digestTool] ++ lib.optionals filterOn [filterTool pkgs.bpftools];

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
            # the background apply's end marker
            RuntimeDirectory = "clan-guard-verifier";
          };
          unitConfig.StartLimitIntervalSec = 0;
        };

        # R7: every load of the ruleset records the digests of the guard
        # tables it loaded; the verifier compares the tables with them. A
        # failed record never fails the load.
        nftables = lib.mkIf config.networking.nftables.enable {
          serviceConfig = {
            ExecStartPost = ["-${lib.getExe digestTool} record"];
            ExecReload = lib.mkAfter ["-${lib.getExe digestTool} record"];
          };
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
    })
  ];
}
