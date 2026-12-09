{lib}: let
  gracefulRestartSeconds = import ./graceful-restart.nix;
  fabricLib = import ./fabric.nix {inherit lib;};
  # A route set: `hosts` exact host routes (/32, /128), `hostPools`
  # the pools whose host routes (/32, /128) are consumed by pool (SPEC.md
  # D77: a member that joins changes no other member's lists), `vips` host
  # routes out of LB pool blocks, `pods` per-node pod blocks
  # ({ cidr; mask; }: the block and the length of one node's route,
  # kube_cluster network.podMaskSizeV4/V6), `services` ClusterIP host
  # routes, `extra` exact prefixes an adjacency carries on purpose
  # (adjacencies.<remote>.extraAllowedIPs).
  emptyRoutes = {
    hosts = [];
    hostPools = [];
    vips = [];
    pods = [];
    services = [];
    extra = [];
  };

  isV6 = lib.hasInfix ":";

  byFamily = blocks: {
    v4 = builtins.filter (block: !(isV6 block)) blocks;
    v6 = builtins.filter isV6 blocks;
  };

  ofFamily = family: blocks:
    builtins.filter (
      block:
        if family == 4
        then !(isV6 block)
        else isV6 block
    )
    blocks;

  symbol = value: "rf_${builtins.substring 0 16 (builtins.hashString "sha256" value)}";

  # DP-F5: a neighbour cannot fill the route table. Every session has a
  # hard limit per family; past it the session is torn down alone and
  # comes back by itself after `limitRestartMinutes`. A fabric session's
  # limit comes from its contract (the adjacency's `prefixLimit`, counted
  # by routed-fabric). `routeLimit` is the limit of the node's own Cilium
  # session, per family (R1): the cluster's fabric-delivered addresses
  # and its public pools, each at most the fabric's budget (assertions),
  # plus the node's pod blocks. Past it only this node's Cilium session
  # goes down, never a fabric session.
  routeLimit = 2 * fabricLib.serviceRouteBudget + 64;
  limitRestartMinutes = 5;

  hostLength = family:
    if family == 4
    then 32
    else 128;

  # The host routes of a set, apart: one prefix-list per distinct host
  # set, shared by every session that carries it (R10).
  hostEntries = {
    routes,
    family,
  }: let
    len = toString (hostLength family);
  in
    map (block: "${block} ge ${len} le ${len}") (ofFamily family (routes.hosts ++ routes.hostPools or []));

  restEntries = {
    routes,
    family,
  }: let
    len = toString (hostLength family);
    pods = builtins.filter (pod: ofFamily family [pod.cidr] != []) routes.pods;
  in
    map (block: "${block} ge ${len} le ${len}") (ofFamily family routes.vips)
    ++ map (pod: "${pod.cidr} ge ${toString pod.mask} le ${toString pod.mask}") pods
    ++ map (block: "${block} ge ${len} le ${len}") (ofFamily family routes.services)
    ++ ofFamily family (routes.extra or []);

  prefixEntries = args: hostEntries args ++ restEntries args;

  command = family:
    if family == 4
    then "ip"
    else "ipv6";

  renderPrefixList = {
    name,
    entries,
    family,
  }:
    if entries == []
    then "${command family} prefix-list ${name} seq 5 deny any"
    else
      lib.concatStringsSep "\n" (
        lib.imap1 (
          index: entry: "${command family} prefix-list ${name} seq ${toString (index * 5)} permit ${entry}"
        )
        entries
      );

  mkPrefixList = {
    name,
    routes,
    family,
  }:
    renderPrefixList {
      inherit name family;
      entries = prefixEntries {inherit routes family;};
    };

  # DP-F4: a prefix-list has a STABLE name, the session's, and its
  # entries are edited in place. A name that changed with the content
  # made `frr-reload` take the `match` line out of the route-map before
  # it put the new one in; a route-map entry with no match line permits
  # everything (455 hijacked routes in 12 reloads, probe FAB-9). Never
  # set `bgp route-map delay-timer 0`: FRR then never re-applies a
  # changed policy.
  namedList = name: family: entries: {
    inherit name;
    text = renderPrefixList {inherit name family entries;};
  };

  setClauses = {
    family,
    nextHop ? null,
    noExport ? false,
  }:
    lib.optional (nextHop != null) " set ${
      if family == 4
      then "ip next-hop"
      else "ipv6 next-hop global"
    } ${nextHop}"
    ++ lib.optional noExport " set community no-export additive";

  mkRouteMap = {
    name,
    prefixList,
    family,
    nextHop ? null,
    # a leaf never passes on what it learned from the fabric: NO_EXPORT
    # keeps the route off every other (eBGP) session
    noExport ? false,
  }: ''
    route-map ${name} permit 10
     match ${command family} address prefix-list ${prefixList}
    ${lib.concatStringsSep "\n" (setClauses {inherit family nextHop noExport;})}
    exit
  '';

  # One direction of one session in one family: the host routes and the
  # rest in two prefix-lists of the session's own, one route-map entry
  # each. Both entries always exist, so a reload never adds or removes a
  # route-map entry: an empty list denies.
  mkPolicy = {
    name,
    routes,
    family,
    noExport ? false,
  }: let
    lists = [
      (namedList "${name}_h" family (hostEntries {inherit routes family;}))
      (namedList "${name}_r" family (restEntries {inherit routes family;}))
    ];
    sets = lib.concatStringsSep "\n" (setClauses {inherit family noExport;});
  in {
    inherit lists;
    text = lib.concatStrings (
      lib.imap1 (index: list: ''
        route-map ${name} permit ${toString (index * 10)}
         match ${command family} address prefix-list ${list.name}
        ${sets}
        exit
      '')
      lists
    );
  };

  # DP-F31: no `timers delayopen` on any neighbour. FRR 10.7.1 aborts
  # when ConnectRetry expires while DelayOpen runs (bgp_fsm.c
  # bgp_connect_timer, "assertion (!connection->t_read)"): 9 aborts in 13
  # peer returns with it, 0 without, and the sessions are back in 1.4 s
  # instead of 6.6 s (probe R, upstream-facts.md).
  mkNeighbor = {
    adjacency,
    localAsn,
  }: let
    name = symbol adjacency.key;
    policies = {
      in4 = mkPolicy {
        name = "${name}_rin4";
        routes = adjacency.import;
        family = 4;
        noExport = adjacency.leaf or false;
      };
      in6 = mkPolicy {
        name = "${name}_rin6";
        routes = adjacency.import;
        family = 6;
        noExport = adjacency.leaf or false;
      };
      out4 = mkPolicy {
        name = "${name}_rout4";
        routes = adjacency.export;
        family = 4;
      };
      out6 = mkPolicy {
        name = "${name}_rout6";
        routes = adjacency.export;
        family = 6;
      };
    };
    bgpTimers =
      if adjacency.timerProfile == "wan"
      then "10 30"
      else "3 9";
    mkAf = {
      family,
      peer,
      rmIn,
      rmOut,
    }: ''
      address-family ipv${toString family} unicast
       neighbor ${peer} activate
       neighbor ${peer} route-map ${rmIn} in
       neighbor ${peer} route-map ${rmOut} out
       neighbor ${peer} maximum-prefix ${toString adjacency.prefixLimit} restart ${toString limitRestartMinutes}
       ${lib.optionalString adjacency.nextHopSelf " neighbor ${peer} next-hop-self"}
      exit-address-family
    '';
  in {
    lists = lib.concatMap (policy: policy.lists) (builtins.attrValues policies);
    text = ''
      ${policies.in4.text}
      ${policies.in6.text}
      ${policies.out4.text}
      ${policies.out6.text}
      router bgp ${toString localAsn}
       neighbor ${adjacency.remote.ipv4} remote-as ${toString adjacency.remoteAsn}
       neighbor ${adjacency.remote.ipv4} description ${adjacency.key}
       neighbor ${adjacency.remote.ipv4} bfd
       neighbor ${adjacency.remote.ipv4} bfd profile ${adjacency.timerProfile}
       neighbor ${adjacency.remote.ipv4} bfd check-control-plane-failure
       neighbor ${adjacency.remote.ipv4} timers ${bgpTimers}
       neighbor ${adjacency.remote.ipv4} timers connect 10
       neighbor ${adjacency.remote.ipv6} remote-as ${toString adjacency.remoteAsn}
       neighbor ${adjacency.remote.ipv6} description ${adjacency.key}
       neighbor ${adjacency.remote.ipv6} bfd
       neighbor ${adjacency.remote.ipv6} bfd profile ${adjacency.timerProfile}
       neighbor ${adjacency.remote.ipv6} bfd check-control-plane-failure
       neighbor ${adjacency.remote.ipv6} timers ${bgpTimers}
       neighbor ${adjacency.remote.ipv6} timers connect 10
      ${mkAf {
        family = 4;
        peer = adjacency.remote.ipv4;
        rmIn = "${name}_rin4";
        rmOut = "${name}_rout4";
      }}
      ${mkAf {
        family = 6;
        peer = adjacency.remote.ipv6;
        rmIn = "${name}_rin6";
        rmOut = "${name}_rout6";
      }}
    '';
  };
  mkCilium = {
    localAsn,
    sourceAddresses,
    cluster,
    routes,
  }: let
    name = symbol "cilium:${cluster.name}";
    in4 = "${name}_in4";
    in6 = "${name}_in6";
    out4 = "${name}_out4";
    out6 = "${name}_out6";
    rmIn4 = "${name}_rin4";
    rmIn6 = "${name}_rin6";
    rmOut4 = "${name}_rout4";
    rmOut6 = "${name}_rout6";
  in ''
    ${mkPrefixList {
      name = in4;
      inherit routes;
      family = 4;
    }}
    ${mkPrefixList {
      name = in6;
      inherit routes;
      family = 6;
    }}
    ${mkPrefixList {
      name = out4;
      routes = emptyRoutes;
      family = 4;
    }}
    ${mkPrefixList {
      name = out6;
      routes = emptyRoutes;
      family = 6;
    }}
    ${mkRouteMap {
      name = rmIn4;
      prefixList = in4;
      family = 4;
      nextHop = sourceAddresses.ipv4;
    }}
    ${mkRouteMap {
      name = rmIn6;
      prefixList = in6;
      family = 6;
      nextHop = sourceAddresses.ipv6;
    }}
    ${mkRouteMap {
      name = rmOut4;
      prefixList = out4;
      family = 4;
    }}
    ${mkRouteMap {
      name = rmOut6;
      prefixList = out6;
      family = 6;
    }}
    router bgp ${toString localAsn}
     neighbor ::1 remote-as ${toString cluster.bgp.ciliumAsn}
     neighbor ::1 description cilium-${cluster.name}
     neighbor ::1 capability extended-nexthop
     neighbor ::1 timers 3 9
     neighbor ::1 timers connect 5
     address-family ipv4 unicast
      neighbor ::1 activate
      neighbor ::1 route-map ${rmIn4} in
      neighbor ::1 route-map ${rmOut4} out
      neighbor ::1 maximum-prefix ${toString routeLimit} restart ${toString limitRestartMinutes}
     exit-address-family
     address-family ipv6 unicast
      neighbor ::1 activate
      neighbor ::1 route-map ${rmIn6} in
      neighbor ::1 route-map ${rmOut6} out
      neighbor ::1 maximum-prefix ${toString routeLimit} restart ${toString limitRestartMinutes}
     exit-address-family
  '';
in rec {
  inherit
    byFamily
    emptyRoutes
    mkCilium
    mkNeighbor
    mkPrefixList
    limitRestartMinutes
    mkRouteMap
    prefixEntries
    routeLimit
    symbol
    ;

  mergeRoutes = routes: {
    hosts = lib.unique (lib.concatMap (route: route.hosts) routes);
    hostPools = lib.unique (lib.concatMap (route: route.hostPools or []) routes);
    vips = lib.unique (lib.concatMap (route: route.vips) routes);
    pods = lib.unique (lib.concatMap (route: route.pods) routes);
    services = lib.unique (lib.concatMap (route: route.services) routes);
    extra = lib.unique (lib.concatMap (route: route.extra or []) routes);
  };

  # Graceful restart (specs/gateway.md §16.3 point 2): a restart of bgpd
  # alone keeps this node's routes at its peers (they hold them as stale
  # for restart-time) and in its own kernel (zebra -r -K, set by
  # routed-fabric). A restart of all of FRR is not covered: bfdd goes
  # too, and whether the peers drop the node at once, as for a dead
  # node, or hold its routes stale is a race (upstream-facts.md, FRR). A deploy reloads FRR
  # and restarts nothing (nixpkgs `reloadIfChanged`).
  #
  # ECMP width: no `maximum-paths` line. FRR's default for eBGP is its
  # compile-time limit (nixpkgs `numMultipath`, 64), the widest spread:
  # every path already passed the same contract-filtered import, so a
  # smaller number only cuts an ECMP spread short (a shared-bgp VIP
  # announced by many nodes, D8) and protects nothing. FRR leaves a
  # default out of its running config, so a rendered `maximum-paths 64`
  # makes every reload's diff non-empty (routed-fabric suite, 2026-12-06).
  #
  # `stalepath-time` is one value with the Cilium session's restart
  # time (`gracefulRestartSeconds`, SPEC.md D80): FRR drops a
  # restarting peer's routes at the smaller of the peer's advertised
  # restart time and its own stale-path time. A fabric peer advertises
  # `restart-time 60`, so the fabric sessions keep 60 s.
  mkConfig = {
    routerId,
    sourceAddresses,
    localAsn,
    adjacencies,
    networks ? [],
    extraConfig ? "",
    drained ? false,
    # DP-K29: prefixes BGP carries but the kernel never gets (a public
    # pool: the edge sessions carry it, no fabric member routes it)
    noFib ? [],
  }: let
    noFibNetworks = byFamily noFib;
    noFibLines = family: list: let
      ip =
        if family == 4
        then "ip"
        else "ipv6";
      max =
        if family == 4
        then "32"
        else "128";
    in
      lib.optionalString (list != []) ''
        ${lib.concatImapStringsSep "\n" (index: prefix: "${ip} prefix-list rf_nofib${toString family} seq ${toString (5 * index)} permit ${prefix} le ${max}") list}
        route-map rf_source${toString family} deny 5
         match ${ip} address prefix-list rf_nofib${toString family}
        exit
      '';
    # DP-F22 persistent drain (routed-fabric `settings.drained`):
    # graceful-shutdown only, in the file, so a reload keeps it; every FRR
    # peer prefers the other paths with no rule of its own. BFD stays up:
    # admin down is for the seconds before FRR stops (`fabric-drain stop`,
    # R28).
    familyNetworks = byFamily networks;
    neighbors = map (adjacency: mkNeighbor {inherit adjacency localAsn;}) adjacencies;
    lists = lib.attrValues (
      lib.listToAttrs (
        map (list: lib.nameValuePair list.name list.text) (lib.concatMap (neighbor: neighbor.lists) neighbors)
      )
    );
  in ''
    frr defaults datacenter
    allow-reserved-ranges
    bfd
     profile site
     !
     profile wan
      detect-multiplier 5
      receive-interval 1000
      transmit-interval 1000
     !
    !
    ${noFibLines 4 noFibNetworks.v4}
    ${noFibLines 6 noFibNetworks.v6}
    ip prefix-list rf_source4 seq 5 permit any
    ipv6 prefix-list rf_source6 seq 5 permit any
    route-map rf_source4 permit 10
     match ip address prefix-list rf_source4
     set src ${sourceAddresses.ipv4}
    exit
    route-map rf_source6 permit 10
     match ipv6 address prefix-list rf_source6
     set src ${sourceAddresses.ipv6}
    exit
    ip protocol bgp route-map rf_source4
    ipv6 protocol bgp route-map rf_source6
    ${lib.concatStringsSep "\n" lists}
    router bgp ${toString localAsn}
     bgp router-id ${routerId}
     bgp graceful-restart
     bgp graceful-restart preserve-fw-state
     bgp graceful-restart restart-time 60
     bgp graceful-restart stalepath-time ${toString gracefulRestartSeconds}
     bgp graceful-restart select-defer-time 0
     ${lib.optionalString drained "bgp graceful-shutdown"}
     no bgp default ipv4-unicast
     bgp ebgp-requires-policy
     bgp bestpath as-path multipath-relax
     bgp allow-martian-nexthop
     use-underlays-nexthop-weight
     address-family ipv4 unicast
      ${lib.concatMapStringsSep "\n " (network: "network ${network}") familyNetworks.v4}
     exit-address-family
     address-family ipv6 unicast
      ${lib.concatMapStringsSep "\n " (network: "network ${network}") familyNetworks.v6}
     exit-address-family
    ${lib.concatMapStringsSep "\n" (neighbor: neighbor.text) neighbors}
    ${extraConfig}
  '';
}
