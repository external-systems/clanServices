# Which network an entry machine and a backend meet on
# (specs/ingress.md §7.2; D218, D223). Both sides read it, so the address
# that is dialled and the port that is opened are of one network.
{
  clanLib,
  lib,
}: let
  isV6 = lib.hasInfix ":";
  plain = address: builtins.head (lib.splitString "/" address);
  known = builtins.filter (address: address != null);
  quoted = lib.concatMapStringsSep ", " (x: "'${x}'");
  set = list: "{ ${lib.concatStringsSep ", " list} }";
  ofMachine = exports: machineName: clanLib.selectExports (scope: scope.machineName == machineName) exports;

  # The first tier that holds a shared network decides.
  tiers = ["site" "fabric" "vpn"];

  # The networks a machine is in. One instance is one network.
  networksOf = exports: machineName:
    lib.concatLists (lib.mapAttrsToList (key: value: let
      name = (clanLib.parseScope key).instanceName;
      transport = value.node_transport or {};
      site = transport.site or null;
      cloud = site != null && site.kind == "hcloud";
      vpn = value.private_network or {};
    in
      lib.optional (known [(transport.ipv4 or null) (transport.ipv6 or null)] != []) {
        inherit name;
        inherit (transport) ipv4;
        # a cloud site's IPv6 address is the public one
        ipv6 =
          if cloud
          then null
          else transport.ipv6;
        hostname = null;
        kind =
          if site == null
          then "fabric"
          else "site";
        interfaces =
          if site == null
          then builtins.attrNames (transport.interfaces or {})
          else lib.optional (transport.directRoutingDevice != "") transport.directRoutingDevice;
      }
      ++ lib.optional ((vpn.interface or "") != "") {
        inherit name;
        inherit (vpn) ipv4 ipv6 hostname;
        kind = "vpn";
        interfaces = [vpn.interface];
      }) (ofMachine exports machineName));

  # The IPv6 addresses a machine may send from beside those: with
  # several, Linux picks one.
  otherSenders = exports: machineName:
    builtins.filter (a: isV6 a && !lib.hasPrefix "fe80:" (lib.toLower a)) (map plain (
      lib.concatMap (value: lib.concatMap (link: link.addresses) (builtins.attrValues (value.netif.links or {})))
      (builtins.attrValues (ofMachine exports machineName))
    ));

  # Where `from` reaches `to`: the two ends of one network, the address
  # to dial, or the problem.
  between = exports: {
    from,
    to,
    network ? null,
  }: let
    here = networksOf exports from;
    there = networksOf exports to;
    named = name: builtins.filter (n: n.name == name);
    shared = builtins.filter (n: lib.any (m: m.name == n.name && m.kind == n.kind) here) there;
    wanted =
      if network == null
      then shared
      else named network shared;
    tier = lib.findFirst (kind: lib.any (n: n.kind == kind) wanted) null tiers;
    found = builtins.filter (n: n.kind == tier) wanted;
    names = lib.unique (map (n: n.name) found);
    target = builtins.head found;
    own = lib.findFirst (n: n.name == target.name && n.kind == target.kind) null here;
    address =
      if own.ipv4 != null && target.ipv4 != null
      then target.ipv4
      else if own.ipv6 != null && target.ipv6 != null
      then target.ipv6
      else target.hostname;
    missing = builtins.filter (m: named network (networksOf exports m) == []) [from to];
    problem =
      if network != null && missing != []
      then "names the network '${network}', which ${quoted missing} is not in"
      else if found == []
      then "shares no private network with '${from}', so it has no address this one can dial: put both in a `site` or in one VPN, or set its `address`"
      else if builtins.length names > 1
      then "shares the networks ${quoted names} with '${from}': name one in its `network`"
      else if address == null
      then "has no address on the network '${target.name}' in a family '${from}' has there"
      else null;
  in {
    inherit problem;
    own =
      if problem == null
      then own
      else null;
    target =
      if problem == null
      then target
      else null;
    address =
      if problem == null
      then address
      else null;
  };

  protocolOf = e:
    if e.protocol == "udp"
    then "udp"
    else "tcp";

  # Who may reach an endpoint's port, as nftables matches: the entry
  # machines, on the interface of the network they come over. A network
  # whose addresses are known at run time only (a tailnet) is matched by
  # its interface: its own policy says who is on it.
  admits = exports: machineName: others: e: let
    onInterface = network: lib.optionalString (network.interfaces != []) "iifname ${set (map (i: "\"${i}\"") network.interfaces)} ";
    bySource = prefix: sources:
      lib.concatMap (family: let
        list = lib.unique (builtins.filter (a: isV6 a == (family == "ip6")) sources);
      in
        lib.optional (list != []) "${prefix}${family} saddr ${set list} ") ["ip" "ip6"];
    of = other: let
      met = between exports {
        from = other;
        to = machineName;
        inherit (e) network;
      };
      sources = known [met.own.ipv4 met.own.ipv6] ++ lib.optionals (met.own.kind == "site" && met.own.ipv6 != null) (otherSenders exports other);
      # `address` says where to dial and not over what
      anywhere = lib.concatMap (n: known [n.ipv4 n.ipv6]) (networksOf exports other);
    in
      if e.address != null && e.network == null
      then bySource "" (anywhere ++ lib.optionals (anywhere != []) (otherSenders exports other))
      else if met.problem != null
      then []
      else if sources == []
      then [(onInterface met.target)]
      else bySource (onInterface met.target) sources;
  in
    lib.unique (lib.concatMap of others);
in {
  inherit between protocolOf;

  # A backend's firewall: `endpoints` on `machine`, dialled from the
  # entry machines `others`. `sources` are more senders, on any link.
  opening = {
    exports,
    machine,
    others,
    endpoints,
    name,
    sources ? [],
  }: let
    opened = lib.optionals (others != []) endpoints;
    more = lib.concatMap (family: let
      list = builtins.filter (a: isV6 a == (family == "ip6")) sources;
    in
      lib.optional (list != []) "${family} saddr ${set list} ") ["ip" "ip6"];
    port = e: "${protocolOf e} dport ${toString e.port}";
    rowsOf = e: map (match: "${match}${port e} accept") (lib.unique (admits exports machine others e ++ more));
    rows = lib.unique (lib.concatMap rowsOf opened);
    closed = builtins.filter (e: rowsOf e == []) opened;
  in {
    inherit rows closed;
    # By the endpoints, not by the rows: an address may come from a clan
    # var, and whether nftables is on may not wait for one.
    networking = lib.mkIf (opened != []) {
      firewall.extraInputRules = lib.concatStringsSep "\n" rows;
      nftables = {
        enable = lib.mkDefault true;
        # Before any port mapping: Docker forwards a published port past
        # the input rules, for everybody. One table for all instances: two
        # may front one port from two machines (D256), so nothing is
        # dropped before every accept was asked.
        tables.ingress-backends = {
          family = "inet";
          content = lib.mkMerge [
            ''
              # ${name}
              chain entries-only {
                type filter hook prerouting priority mangle; policy accept;
                iifname "lo" accept
                ct direction reply accept
                fib daddr type != local accept
                ${lib.concatStringsSep "\n  " rows}
              }
            ''
            (lib.mkAfter ''
              # ${name}
              chain entries-only {
                type filter hook prerouting priority mangle; policy accept;
                ${lib.concatStringsSep "\n  " (lib.unique (map (e: "${port e} counter drop") opened))}
              }
            '')
          ];
        };
      };
    };
  };
}
