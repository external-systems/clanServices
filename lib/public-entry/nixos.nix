# A machine's part in a cluster's public addresses over the tailnet
# (specs/tailnet-services.md §6). `edge` sets `entry`; `k3s` sets `node` on
# every node of a cluster with a public pool, so a node needs no setting of
# its own. A machine may be both.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  entry = import ./default.nix {inherit lib;};
  c = entry.constants;
  cfg = config.clanServices.publicEntry;
  both = cfg.entry && cfg.node;
  # the links that carry tunnelled packets
  tunnels = [c.tunnel] ++ lib.optionals cfg.node c.replyLinks;
  quoted = names: setOf (map (name: ''"${name}"'') names);
  tailnetLink = "tailscale0";
  table = "public-entry";
  frrConfig = "/run/public-entry/frr.conf";
  preferences = [79 80 81 90 91 5280 5281];
  stateFile = "/run/public-entry/state";
  isV6 = lib.hasInfix ":";
  setOf = values: "{ ${lib.concatStringsSep ", " values} }";
  perFamily = render: let
    v4 = builtins.filter (pool: !(isV6 pool)) cfg.pools;
    v6 = builtins.filter isV6 cfg.pools;
  in
    lib.concatStringsSep "\n      " (lib.optional (v4 != []) (render "ip" (setOf v4)) ++ lib.optional (v6 != []) (render "ip6" (setOf v6)));

  python = name: file: pkgs.writers.writePython3 name {flakeIgnore = ["E501"];} (builtins.readFile file);
  settings = pkgs.writeText "public-entry.json" (builtins.toJSON {
    inherit (cfg) name entry node pools podRanges uplink;
    inherit (c) tunnel replyLinks replyTable selfReplyTable selfLink selfCiliumLink selfHop selfHopPeer selfSource4 selfSource6 tailnet6 entryAsnBase;
    mtu = entry.innerMtu cfg.tailnetMtu;
    inherit preferences table frrConfig;
    query = "/run/tailnet-peers/${table}.json";
    entryQuery = "/run/tailnet-peers/${table}-entries.json";
    inherit stateFile;
    applied = "/run/public-entry/applied";
    drained = "/run/public-entry/drained";
    lock = "/run/public-entry/lock";
    vtysh = "${config.services.frr.package or pkgs.frr}/bin/vtysh";
    nft = lib.getExe pkgs.nftables;
    systemctl = "${pkgs.systemd}/bin/systemctl";
    frrTemplate = pkgs.writeText "public-entry-frr.conf" (entry.frrHeader
      + (
        if both
        then entry.bothFrr {inherit (cfg) pools ciliumAsn;}
        else if cfg.entry
        then entry.entryFrr {inherit (cfg) pools;}
        else entry.nodeFrr {inherit (cfg) pools ciliumAsn;}
      ));
  });
  run = pkgs.writeShellScript "public-entry" ''
    export PATH=${lib.makeBinPath [pkgs.iproute2]}
    exec ${python "public-entry" ./public-entry.py} ${settings}
  '';
  # tailnet-peers hands over the file of the query, which the program knows
  entryTool = pkgs.writeShellScriptBin "edge-entry" ''
    export PATH=${lib.makeBinPath [pkgs.iproute2]}
    exec ${python "public-entry" ./public-entry.py} ${settings} "''${@:-status}"
  '';

  # D288: the kubelet stops the pods at a shutdown without a word to the
  # API, so Cilium announces them to the end, and graceful restart keeps
  # its routes after that. A preference and no withdrawal (D234): the last
  # node left still gets the traffic. The next boot serves again.
  drainWatch = pkgs.writeShellApplication {
    name = "public-entry-drain-watch";
    runtimeInputs = [pkgs.systemd pkgs.coreutils];
    text = ''
      drain() {
        ${lib.getExe entryTool} drain || return
        echo drained
        # for the entries to move
        sleep 3
      }
      echo armed
      while read -r line; do
        case "$line" in
          *true*)
            drain || echo "FRR took no drain: the shutdown goes on" >&2
            exit 0
            ;;
        esac
      done < <(busctl monitor --system --json=short --match "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForShutdown'")
    '';
  };

  keeperSettings = pkgs.writeText "flow-keeper.json" (builtins.toJSON {
    inherit (cfg) pools;
    uplinks = [cfg.uplink];
    table = c.keeperTable;
    pref = c.keeperPref;
    idleSeconds = 20;
    inherit (c) selfHop;
    inherit tailnetLink;
  });
  keeper = "${python "flow-keeper" ../../services/edge/flow-keeper.py} ${keeperSettings}";
in {
  imports = [../guards ../ownership.nix ../tailnet-peers];

  options.clanServices.publicEntry = {
    name = mkOption {
      type = types.str;
      default = "";
      description = "The cluster's instance: what `edge-entry` calls the addresses.";
    };
    entry = mkOption {
      type = types.bool;
      default = false;
      description = "The public addresses arrive here.";
    };
    node = mkOption {
      type = types.bool;
      default = false;
      description = "The machine's pods serve the public addresses.";
    };
    pools = mkOption {
      type = types.listOf types.str;
      default = [];
      # an entry that is a node hears of them twice
      apply = lib.unique;
      description = "The cluster's public addresses (CIDRs, both families).";
    };
    podRanges = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "The cluster's pod ranges (a node).";
    };
    nodeTags = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "The tags of the cluster's nodes (an entry).";
    };
    entryTag = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The tag of the cluster's entries (a node).";
    };
    ciliumAsn = mkOption {
      type = types.nullOr types.int;
      default = null;
      description = "The AS number of the cluster's Cilium (a node).";
    };
    tailnetMtu = mkOption {
      type = types.int;
      default = 1360;
      description = "The MTU of the tailnet's link.";
    };
    uplink = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The link the public addresses arrive on (an entry).";
    };
  };

  config = lib.mkIf (cfg.entry || cfg.node) {
    environment.systemPackages = lib.optional cfg.entry entryTool;
    clanServices = {
      # Made at run time, by no netif: a reapply of the network would
      # delete every one of them (D293). `ip6tnl0` comes with the module
      # of the tunnels.
      networking.owners.public-entry = {
        interfaces = map (name: "^${name}") ([c.tunnel c.selfLink c.selfCiliumLink "ip6tnl0"] ++ c.replyLinks);
        tables = [c.replyTable c.selfReplyTable c.keeperTable];
        rulePriorities = preferences ++ [c.keeperPref];
        # FRR enters 169.254.0.1 here for an IPv4 route over an IPv6 hop
        neighbours = lib.optional (cfg.uplink != null) "^${lib.escapeRegex cfg.uplink}$";
      };
      # without an answer no public address is served; the cluster starts
      # anyway. The first names who may use the tunnel.
      tailnetPeers.queries = {
        ${table} = {
          tags = lib.optionals cfg.entry cfg.nodeTags ++ lib.optional cfg.node cfg.entryTag;
          inherit run;
          required = false;
        };
        "${table}-entries" = lib.mkIf cfg.node {
          tags = [cfg.entryTag];
          inherit run;
          required = false;
        };
      };
      guards =
        {
          enable = true;
          tables = ["inet ${table}"];
        }
        // lib.optionalAttrs cfg.entry {
          forwarding = {
            ipv4 = true;
            ipv6 = true;
          };
          forward = {
            groups = {
              public-uplink = [cfg.uplink];
              public-tunnel = tunnels ++ lib.optional both c.selfLink;
              public-own = lib.mkIf both [c.selfLink];
            };
            allow =
              # its own pods' answers, by the entry that holds the addresses
              lib.optional both {
                from = "public-own";
                to = "public-tunnel";
              }
              ++ [
                {
                  from = "public-uplink";
                  to = "public-tunnel";
                }
                {
                  from = "public-tunnel";
                  to = "public-uplink";
                }
              ];
          };
        }
        # ahead of Cilium, which takes a packet before nftables sees it:
        # the tunnel reaches the public addresses and nothing else. The
        # requests of an entry arrive on its reply device, and on an entry
        # other nodes' replies beside them.
        // lib.optionalAttrs cfg.node {
          sourceFilter = {
            admit = lib.genAttrs tunnels (_: cfg.pools);
            answering = lib.optionals both tunnels;
            # Cilium is not on this link, and names of the inside are
            # refused on it all the same
            links = lib.optional both cfg.uplink;
          };
        };
    };

    services.frr = {
      bgpd.enable = true;
      bfdd.enable = true;
      # a link: entries come and go without a deploy
      configFile = frrConfig;
    };

    boot.kernel.sysctl = lib.mkIf cfg.entry {
      # One connection stays on one node, through whichever entry it comes
      # (D298): the same seed on all of them, for both families, and
      # policy 3. Policy 1 takes a hash the network card or receive
      # steering made, with a key of that machine.
      "net.ipv4.fib_multipath_hash_seed" = entry.hashSeed cfg.name;
      "net.ipv4.fib_multipath_hash_policy" = 3;
      "net.ipv6.fib_multipath_hash_policy" = 3;
      # addresses, protocol and ports
      "net.ipv4.fib_multipath_hash_fields" = 55;
      "net.ipv6.fib_multipath_hash_fields" = 55;
    };

    networking = {
      # Its own pods' packets come from an address of this machine. The
      # reverse-path check passes no such source, on any link, and drops it
      # without a word.
      firewall.extraReversePathFilterRules = lib.mkIf both ''
        iifname "${c.selfLink}" ip saddr ${c.selfSource4} accept
        iifname "${c.selfLink}" ip6 saddr ${c.selfSource6} accept
      '';
      firewall.extraInputRules = ''
        iifname "${tailnetLink}" meta l4proto { 4, 41 } accept comment "public-entry: tunnelled packets, judged by the table ${table}"
        iifname "${tailnetLink}" tcp dport 179 accept
        iifname "${tailnetLink}" udp dport 3784 accept
      '';
      nftables = {
        enable = true;
        tables.${table} = {
          family = "inet";
          # WireGuard proves who sent the outer packet. Nothing proves the
          # inner one, so each side takes only what the other may send.
          content = ''
            set peers6 { type ipv6_addr; flags dynamic; }
            chain peers {
              type filter hook input priority filter - 10; policy accept;
              meta l4proto { 4, 41 } iifname != "${tailnetLink}" counter drop comment "a tunnelled packet from outside the tailnet"
              iifname "${tailnetLink}" meta l4proto { 4, 41 } ip6 saddr != @peers6 counter drop
              iifname "${tailnetLink}" meta l4proto { 4, 41 } meta nfproto ipv4 counter drop
              iifname "${tailnetLink}" tcp dport 179 meta nfproto ipv4 counter drop
              iifname "${tailnetLink}" tcp dport 179 ip6 saddr != @peers6 counter drop
              iifname "${tailnetLink}" udp dport 3784 meta nfproto ipv4 counter drop
              iifname "${tailnetLink}" udp dport 3784 ip6 saddr != @peers6 counter drop
            }
            ${lib.optionalString cfg.entry ''
              chain replies {
                type filter hook prerouting priority raw; policy accept;
                ${perFamily (family: pools: ''iifname "${cfg.uplink}" ${family} daddr ${pools} notrack'')}
                ${lib.optionalString both (perFamily (family: pools: ''iifname "${c.selfLink}" ${family} saddr ${pools} notrack accept''))}
                iifname != ${quoted tunnels} accept
                ${perFamily (family: pools: "fib daddr type != local ${family} saddr ${pools} notrack accept")}
                ${lib.optionalString both (perFamily (family: pools: "${family} daddr ${pools} notrack accept"))}
                counter drop comment "no reply of a public address, or meant for this machine"
              }
              chain requests {
                type filter hook forward priority filter - 10; policy accept;
                ${lib.optionalString both ''
                ip daddr ${c.selfSource4} ct state != { established, related } counter drop comment "only answers to the pods"
                ip6 daddr ${c.selfSource6} ct state != { established, related } counter drop comment "only answers to the pods"
              ''}
                oifname != ${quoted tunnels} accept
                ${perFamily (family: pools: "${family} daddr ${pools} accept")}
                ${lib.optionalString both (perFamily (family: pools: "${family} saddr ${pools} accept"))}
                counter drop comment "no public address"
              }
              ${lib.optionalString both ''
                chain own-pods {
                  type nat hook postrouting priority srcnat; policy accept;
                  oifname "${cfg.uplink}" ip saddr ${c.selfSource4} masquerade
                  oifname "${cfg.uplink}" ip6 saddr ${c.selfSource6} masquerade
                }
              ''}
            ''}
          '';
        };
      };
    };

    # `floating-ip` is no root. Who may talk to FRR may also say who holds
    # the addresses, and nothing more: root applies what that asks for.
    systemd.tmpfiles.rules = lib.mkIf cfg.entry [
      "d /run/public-entry 0755 root root -"
      "f ${stateFile} 0660 root frrvty - unset"
      "f /run/public-entry/lock 0660 root frrvty -"
    ];
    systemd.paths.public-entry-apply = lib.mkIf cfg.entry {
      description = "Somebody said who holds the public addresses";
      wantedBy = ["multi-user.target"];
      pathConfig.PathChanged = stateFile;
    };

    systemd.services = {
      public-entry-apply = lib.mkIf cfg.entry {
        description = "Apply who holds the public addresses";
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = run;
        };
      };
      # a load makes the table anew, with an empty set
      nftables.serviceConfig = {
        ExecStartPost = lib.mkAfter ["-${run}"];
        ExecReload = lib.mkAfter ["${run}"];
      };
      frr = {
        # NixOS starts FRR before `network.target`. A node's FRR waits for
        # the tailnet, and tailscaled for the network: a cycle, which
        # systemd breaks by not starting tailscaled at all.
        before = lib.mkForce [];
        after = ["network.target" "tailnet-peers.service"];
        wants = ["tailnet-peers.service"];
        startLimitIntervalSec = lib.mkForce 0;
      };
      # Its order behind FRR makes the reload wait until FRR has started. A
      # change during a reload restarts this, so the last file always counts.
      public-entry-frr = {
        description = "Give FRR the entries of the tailnet";
        after = ["frr.service"];
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${config.systemd.package}/bin/systemctl reload-or-restart frr.service";
        };
      };
      public-entry-drain-watch = lib.mkIf cfg.node {
        description = "Move public traffic to the other nodes when a shutdown begins (a delay inhibitor)";
        wantedBy = ["multi-user.target"];
        after = ["frr.service"];
        serviceConfig = {
          ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=shutdown --mode=delay --who=public-entry-drain --why=drain ${lib.getExe drainWatch}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      public-entry-flows = lib.mkIf cfg.entry {
        description = "Keep long connections on their node (flow keeper)";
        wantedBy = ["multi-user.target"];
        after = ["frr.service"];
        path = [pkgs.iproute2];
        # a restart keeps the rules, or every connection would move twice
        stopIfChanged = false;
        startLimitIntervalSec = 60;
        startLimitBurst = 10;
        onFailure = ["public-entry-flows-release.service"];
        serviceConfig = {
          ExecStart = "${keeper} run";
          Restart = "always";
          RestartSec = 1;
        };
      };
      # it failed for good: FRR's own routes carry the traffic
      public-entry-flows-release = lib.mkIf cfg.entry {
        description = "Give the public addresses back to FRR's own routes";
        path = [pkgs.iproute2];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${keeper} release";
        };
      };
    };
  };
}
