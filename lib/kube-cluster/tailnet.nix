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
  setOf = xs: "{ ${lib.concatStringsSep ", " xs} }";
  link = "tailscale0";
  # Tailscale's own ranges: true on its link only
  ranges = {
    v4 = "100.64.0.0/10";
    v6 = "fd7a:115c:a1e0::/48";
  };

  # rows: the matrix of ./firewall.nix. A row's classes `members` and
  # `servers` are sets filled at run time; `pods` and `meshPods` are the
  # ranges of `podSources`. A class this table does not know fails.
  mkGuardTable = {
    rows,
    podSources,
  }: let
    sourcesOf = key: class:
      if lib.elem class ["members" "servers"]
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
    set = name: type: "set ${name} { type ${type}; }";
  in ''
    ${set "members4" "ipv4_addr"}
    ${set "members6" "ipv6_addr"}
    ${set "servers4" "ipv4_addr"}
    ${set "servers6" "ipv6_addr"}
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
in {
  inherit link ranges;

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
  }: let
    nodes = lib.attrValues tags;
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
    grants = [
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
    ];
    routes = lib.genAttrs pods (_: nodes);
  };

  guardTable = mkGuardTable;

  mkNode = {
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
  }: let
    name = "${distroName}-${instanceName}";
    table = "kube-${instanceName}-tailnet";
    queries = {
      servers = "${name}-servers";
      members = "${name}-members";
    };
    haproxyConfig = "/run/${name}/haproxy.cfg";
    distroConfig = "/etc/rancher/${distroName}/config.yaml.d/50-tailnet-${instanceName}.yaml";
    program = pkgs.writers.writePython3 "tailnet-node" {flakeIgnore = ["E501"];} (builtins.readFile ./tailnet-node.py);
    settings = pkgs.writeText "${name}-tailnet-node.json" (builtins.toJSON {
      inherit isServer table haproxyConfig distroConfig ports;
      queries = lib.mapAttrs (_: query: "/run/tailnet-peers/${query}.json") queries;
      haproxyTemplate = pkgs.writeText "${name}-haproxy.cfg" haproxyTemplate;
      nft = lib.getExe pkgs.nftables;
      systemctl = "${pkgs.systemd}/bin/systemctl";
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
      # a reload makes the table anew, with empty sets
      nftables.serviceConfig.ExecReload = lib.mkAfter [run];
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
