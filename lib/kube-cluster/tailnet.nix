# A cluster member on the clan's tailnet (specs/tailnet-services.md §5,
# §8). Headscale assigns the addresses, so nothing here holds one:
# `tailnet-peers` finds the members by tag, and ./tailnet-node.py writes
# what depends on them (the distro's drop-in, HAProxy's servers, the sets
# of the guard table).
#
# The guard table only drops: Headscale's policy is the first gate, this
# the second. Its sets are empty until the first answer, and an empty set
# lets nobody in.
{lib}: let
  limits = import ./limits.nix {inherit lib;};
  setOf = xs: "{ ${lib.concatStringsSep ", " xs} }";
  link = "tailscale0";
  # Tailscale's own ranges: true on its link only
  ranges = {
    v4 = "100.64.0.0/10";
    v6 = "fd7a:115c:a1e0::/48";
  };

  # rows: the matrix of ./firewall.nix. A row's classes `members` and
  # `servers` (and `scrapers`, `readers`, `people`) are sets filled at run time; `pods` and `meshPods` are the
  # ranges of `podSources`. A class this table does not know fails.
  mkGuardTable = {
    rows,
    podSources,
  }: let
    sourcesOf = key: class:
      if lib.elem class ["members" "servers" "scrapers" "readers" "people"]
      then "@${class}${lib.removePrefix "v" key}"
      else if lib.elem class ["pods" "meshPods"]
      then setOf podSources.${key}
      else throw "kube-cluster tailnet: the guard table knows no source class '${class}'";
    # a chain per row: any of its classes returns, the rest is dropped
    chain = row: ''
      chain row-${row.name} {
        ${lib.concatMapStringsSep "\n    " (class: "ip saddr ${sourcesOf "v4" class} return\n    ip6 saddr ${sourcesOf "v6" class} return") row.from}
        counter drop
      }
    '';
    jump = row: ''iifname "${link}" ${row.protocol or "tcp"} dport ${setOf (map toString row.ports)} jump row-${row.name}'';
    # `dynamic`: the guard verifier leaves their elements out (lib/guards)
    set = name: type: "set ${name} { type ${type}; flags dynamic; }";
  in ''
    ${set "members4" "ipv4_addr"}
    ${set "members6" "ipv6_addr"}
    ${set "servers4" "ipv4_addr"}
    ${set "servers6" "ipv6_addr"}
    ${lib.optionalString (lib.any (row: lib.elem "scrapers" row.from) rows) ''
      ${set "scrapers4" "ipv4_addr"}
      ${set "scrapers6" "ipv6_addr"}
    ''}
    ${lib.optionalString (lib.any (row: lib.elem "readers" row.from) rows) ''
      ${set "readers4" "ipv4_addr"}
      ${set "readers6" "ipv6_addr"}
    ''}
    ${lib.optionalString (lib.any (row: lib.elem "people" row.from) rows) ''
      ${set "people4" "ipv4_addr"}
      ${set "people6" "ipv6_addr"}
    ''}
    ${lib.concatMapStringsSep "\n" chain rows}
    chain origin {
      type filter hook prerouting priority raw; policy accept;
      iifname { "lo", "${link}" } accept
      ip saddr ${ranges.v4} counter drop comment "a tailnet source on another link"
      ip6 saddr ${ranges.v6} counter drop comment "a tailnet source on another link"
    }
    chain input {
      type filter hook input priority filter - 10; policy accept;
      ${lib.concatMapStringsSep "\n  " jump rows}
    }
  '';
  tableName = instanceName: "kube-${instanceName}-tailnet";
in {
  inherit link ranges tableName;

  # What a member's Cilium is told of the link: there is one, and no
  # address at evaluation.
  facts = {
    link,
    mtu,
  }: {
    directRoutingDevice = link;
    interfaces = [link];
    linkMtu = mtu;
    mtu = limits.podMtu mtu;
    # DP-S1: sources that are true on this link only
    insideRanges = lib.attrValues ranges;
  };

  tags = instanceName: {
    server = "tag:${instanceName}-server";
    worker = "tag:${instanceName}-worker";
  };

  # What a member asks of the tailnet's policy (lib/tailnet-interface.nix)
  export = {
    tags,
    isServer,
    kubeapiPort,
    # null: the distro has none
    supervisorPort,
    beaconPort,
    resolvedCidrs,
    # the groups of people that reach the API (D301)
    people ? [],
    # D302: the private pool's blocks; null: none
    privateBlocks ? null,
    # the people who reach it
    privateSources ? ["autogroup:member"],
  }: let
    nodes = lib.attrValues tags;
    private = lib.optionals (privateBlocks != null) privateBlocks;
    pods = [resolvedCidrs.podCIDRv4 resolvedCidrs.podCIDRv6];
    tcp = map (port: "tcp:${toString port}");
  in {
    tags = [
      (
        if isServer
        then tags.server
        else tags.worker
      )
    ];
    grants =
      lib.optional (people != []) {
        src = map (group: "group:${group}") people;
        dst = [tags.server];
        ip = tcp [kubeapiPort];
      }
      ++ [
        {
          src = nodes;
          dst = [tags.server];
          ip = tcp ([kubeapiPort] ++ lib.optional (supervisorPort != null) supervisorPort);
        }
        {
          src = [tags.server];
          dst = [tags.server];
          ip = tcp [2379 2380];
        }
        {
          src = [tags.server];
          dst = nodes;
          ip = tcp [10250 beaconPort];
        }
        {
          src = nodes;
          dst = nodes;
          ip = tcp [4240 4244] ++ ["icmp:*"];
        }
        # a pod asks the API and Hubble's peers with its own address
        {
          src = pods;
          dst = [tags.server];
          ip = tcp [kubeapiPort];
        }
        {
          src = pods;
          dst = nodes;
          ip = tcp [4244];
        }
        {
          src = nodes ++ pods;
          dst = pods;
          ip = ["*"];
        }
      ]
      # D302: every person's device, and no tagged machine: a node and a pod
      # reach a Service inside their own node
      ++ lib.optional (private != [] && privateSources != []) {
        src = privateSources;
        dst = private;
        ip = ["*"];
      };
    routes = lib.genAttrs (pods ++ private) (_: nodes);
  };

  guardTable = mkGuardTable;

  mkNode = {
    config,
    pkgs,
    instanceName,
    distroName,
    isServer,
    # the distro's unit on this machine
    runtimeUnit,
    rows,
    podSources,
    # HAProxy's configuration, with a line `@SERVERS_<name>@` per entry of
    # `ports`
    haproxyTemplate,
    ports,
    tags,
    # the tags of the machines that read this cluster's metrics
    scraperTags ? [],
    readerTags ? [],
    # the Headscale users of those groups
    people ? [],
    nodeName,
    dataDir,
    # D302: the private pool's blocks; null: none
    privateBlocks ? null,
  }: let
    # Two writers of the announced routes: each reads and writes under the
    # lock.
    hasPrivate = privateBlocks != null;
    routesLock = "/run/lock/${name}-routes";
    # The node's pod blocks become its subnet routes: Kubernetes gives the
    # blocks, tailscaled carries them, Headscale's policy approves them.
    # Other routes the machine announces stay. The blocks are kept on disk:
    # a node that boots while the API is down is reachable at once.
    podRoutes = pkgs.writeShellApplication {
      name = "${name}-pod-routes";
      runtimeInputs = [pkgs.kubectl pkgs.jq pkgs.coreutils config.services.tailscale.package] ++ lib.optional hasPrivate pkgs.util-linux;
      text = ''
        kept=/var/lib/${name}-pod-routes/blocks.json
        announce() {
          local routes${lib.optionalString hasPrivate "\n          exec 9>${routesLock}\n          flock -w 30 9"}
          # the routes that are no pod block of this cluster, and the blocks
          routes=$(tailscale debug prefs | jq -r --argjson blocks "$1" --argjson old "$2" \
            '((.AdvertiseRoutes // []) - $old + $blocks) | unique | join(",")')
          tailscale set --advertise-routes="$routes" --accept-routes --snat-subnet-routes=false
          echo "announced: $routes"${lib.optionalString hasPrivate "\n          exec 9>&-"}
        }
        old='[]'
        if [ -s "$kept" ]; then
          old=$(jq -ce . "$kept")
          announce "$old" '[]'
        else
          # a new node hears the others before it has blocks of its own
          tailscale set --accept-routes --snat-subnet-routes=false
        fi
        export KUBECONFIG=${dataDir}/agent/kubelet.kubeconfig
        until blocks=$(kubectl --request-timeout=10s get node "${nodeName}" -o json 2>/dev/null \
          | jq -ce '.spec.podCIDRs // [] | if length == 2 then . else error("no blocks yet") end' 2>/dev/null); do
          sleep 2
        done
        if [ "$blocks" != "$old" ]; then
          announce "$blocks" "$old"
          printf '%s\n' "$blocks" > "$kept.new"
          sync "$kept.new"
          mv "$kept.new" "$kept"
        fi
      '';
    };
    name = "${distroName}-${instanceName}";
    table = tableName instanceName;
    queries =
      {
        servers = "${name}-servers";
        members = "${name}-members";
      }
      // lib.optionalAttrs (scraperTags != []) {scrapers = "${name}-scrapers";}
      // lib.optionalAttrs (readerTags != []) {readers = "${name}-readers";}
      // lib.optionalAttrs (people != []) {people = "${name}-people";};
    haproxyConfig = "/run/${name}/haproxy.cfg";
    distroConfig = "/etc/rancher/${distroName}/config.yaml.d/50-tailnet-${instanceName}.yaml";
    program = pkgs.writers.writePython3 "tailnet-node" {flakeIgnore = ["E501"];} (builtins.readFile ./tailnet-node.py);
    settings = pkgs.writeText "${name}-tailnet-node.json" (builtins.toJSON {
      inherit isServer table haproxyConfig distroConfig ports;
      queries = lib.mapAttrs (_: query: "/run/tailnet-peers/${query}.json") queries;
      haproxyTemplate = pkgs.writeText "${name}-haproxy.cfg" haproxyTemplate;
      nft = lib.getExe pkgs.nftables;
      systemctl = "${pkgs.systemd}/bin/systemctl";
      haproxyReload = "${name}-haproxy.service";
    });
    run = pkgs.writeShellScript "${name}-tailnet-node" "exec ${program} ${settings}";
  in {
    clanServices.tailnetPeers.queries = {
      ${queries.servers} = {
        tags = [tags.server];
        inherit run;
      };
      ${queries.members} = {
        tags = [tags.server tags.worker];
        inherit run;
      };
      # nobody waits for a scraper or a reader
      "${name}-scrapers" = lib.mkIf (scraperTags != []) {
        tags = scraperTags;
        required = false;
        inherit run;
      };
      "${name}-readers" = lib.mkIf (readerTags != []) {
        tags = readerTags;
        required = false;
        inherit run;
      };
      "${name}-people" = lib.mkIf (people != []) {
        users = people;
        required = false;
        inherit run;
      };
    };

    # a link: the servers change without a deploy
    environment.etc."haproxy.cfg".source = lib.mkForce haproxyConfig;

    networking.nftables = {
      enable = true;
      tables.${table} = {
        family = "inet";
        content = mkGuardTable {inherit rows podSources;};
      };
    };

    systemd.services = {
      # Its order behind HAProxy makes the reload wait until HAProxy has
      # started. A change during a reload restarts this unit, so the last
      # file always counts.
      "${name}-haproxy" = {
        description = "Give HAProxy the servers of the tailnet";
        after = ["haproxy.service"];
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${config.systemd.package}/bin/systemctl reload-or-restart haproxy.service";
        };
      };
      "${name}-pod-routes" = {
        description = "Announce this node's pod blocks on the tailnet";
        wantedBy = ["multi-user.target"];
        # Every start of tailscaled starts tailscaled-set, which writes the
        # routes of the configuration: none, and none accepted. So go again
        # after each of them (`partOf` follows a restart, never a start),
        # and after a restart that may have met a new Node
        after = ["tailscaled.service" "tailscaled-set.service" "tailnet-peers.service"];
        partOf = ["tailscaled.service" "tailscaled-set.service" runtimeUnit];
        serviceConfig = {
          Type = "exec";
          RemainAfterExit = true;
          ExecStart = lib.getExe podRoutes;
          StateDirectory = "${name}-pod-routes";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      # D302: the private Services with a pod on this node. A server also
      # announces the whole pool, so a packet for an address nobody serves
      # ends here and never leaves a client by its own uplink.
      "${name}-private-routes" = lib.mkIf hasPrivate {
        description = "Announce the private Services of this node on the tailnet";
        wantedBy = ["multi-user.target"];
        after = ["tailscaled.service" "tailscaled-set.service" "${name}-pod-routes.service" runtimeUnit];
        # a reboot moves the pods away first, and this unit follows them
        before = ["${name}-drain.service"];
        # as the pod routes above
        partOf = ["tailscaled.service" "tailscaled-set.service"];
        path = [pkgs.kubectl config.services.tailscale.package config.systemd.package];
        environment = {
          KUBECONFIG = "${dataDir}/agent/kubelet.kubeconfig";
          LOCK = routesLock;
          BLOCKS = lib.concatStringsSep "," privateBlocks;
          WHOLE_POOL = lib.optionalString isServer "1";
        };
        serviceConfig = {
          ExecStart = "${pkgs.writers.writePython3 "private-routes" {flakeIgnore = ["E501"];} (builtins.readFile ./private-routes.py)} \"${nodeName}\"";
          Restart = "always";
          RestartSec = 2;
          TimeoutStopSec = 20;
        };
      };
      # a load makes the table anew, with empty sets. At boot there is no
      # answer yet and nothing to fill; the firewall never fails by it.
      nftables.serviceConfig = {
        ExecStartPost = lib.mkAfter ["-${run}"];
        ExecReload = lib.mkAfter ["${run}"];
      };
      # its addresses, its servers and its guard come from the peers
      ${lib.removeSuffix ".service" runtimeUnit} = {
        after = ["tailnet-peers.service"];
        # not `requires`: a restart of the finder must not stop the cluster.
        # Without its address the unit fails and is tried again.
        wants = ["tailnet-peers.service"];
        serviceConfig.ExecStartPre = lib.mkBefore ["${pkgs.coreutils}/bin/test -s ${distroConfig}"];
      };
      haproxy = {
        after = ["tailnet-peers.service"];
        wants = ["tailnet-peers.service"];
      };
    };
  };
}
