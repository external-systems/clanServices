# The `edge` clan service (specs/edge-ecmp.md; DP-F23 to DP-F29, DP-S6):
# a public address lands on one machine, the border, and the border
# spreads each connection over every node with a ready backend. The
# client's address is kept and the replies leave by the border.
#
# Roles:
#   border   holds entry addresses. A VRF `edge` with one edge tunnel
#            per backend (`eo-<hash>`), BGP in the VRF, the steering
#            rules, the border guard, no connection tracking for entry
#            traffic, the MSS clamp.
#   backend  a kube node that may serve entries. One edge tunnel per
#            border (`ei-<hash>`, a Cilium device), a table per entry
#            whose default is the entry's anchor, the rules that send
#            replies from an entry address back to its holder.
#
# A border that is a kube node holds both roles: its own pods join its
# ECMP set over a veth self link (`eo-self` in the VRF, `ei-self` a
# Cilium device).
#
# The service owns its tunnels, sessions, tables and rules. It needs
# FRR on every machine: a backend is a `routed-fabric` member (its BGP
# instance announces the entry addresses its own Cilium announced).
# One instance per machine (asserted): the link names are fixed.
{ifstateOverlay}: {
  clanLib,
  lib,
  ...
}: let
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  ip = import ../../lib/ip.nix {inherit lib;};
  baseline = import ../../lib/sysctl-baseline.nix;
  inherit (lib) mkOption types;

  isV6 = lib.hasInfix ":";
  v4Of = builtins.filter (value: !(isV6 value));
  v6Of = builtins.filter isV6;
  hashOf = builtins.hashString "sha256";
  # a stable number below `modulus` from a name: allocations that do not
  # move when another machine or entry is added
  hashInt = text: modulus: lib.mod (lib.fromHexString (builtins.substring 0 7 (hashOf text))) modulus;
  sizeOf = prefix: let
    parsed = cidr.parse prefix;
  in
    if parsed.family == 4
    then parsed.end - parsed.start + 1
    else 4294967296;
  # the number of addresses of an entry prefix, for the prefix limits
  hostsOf = prefix: let
    length = lib.toInt (lib.last (lib.splitString "/" prefix));
    bits =
      (
        if isV6 prefix
        then 128
        else 32
      )
      - length;
  in
    if bits > 12
    then 4096
    else ip.pow2 bits;
  # An IPv6 address the way the kernel and FRR print it (RFC 5952): a
  # config line that differs from FRR's own spelling is taken out and put
  # back on every reload.
  short6 = address: let
    groups = (cidr.parse "${address}/128").start;
    hex = map (group: lib.toLower (lib.toHexString group)) groups;
    zerosAt = index:
      if index < 8 && builtins.elemAt groups index == 0
      then 1 + zerosAt (index + 1)
      else 0;
    best =
      lib.foldl' (
        found: index:
          if zerosAt index > found.length
          then {
            start = index;
            length = zerosAt index;
          }
          else found
      ) {
        start = 0;
        length = 0;
      } (lib.range 0 7);
  in
    if best.length < 2
    then lib.concatStringsSep ":" hex
    else "${lib.concatStringsSep ":" (lib.take best.start hex)}::${lib.concatStringsSep ":" (lib.drop (best.start + best.length) hex)}";
  quoted = names: "{ ${lib.concatMapStringsSep ", " (name: ''"${name}"'') names} }";
  setOf = values: "{ ${lib.concatStringsSep ", " values} }";

  entryOptions = {
    options = {
      addresses = mkOption {
        type = types.listOf ip.types.cidr;
        example = ["203.0.113.10/32" "2001:db8:1::100/120"];
        description = "The entry's addresses: prefixes the provider routes to the border. A Kubernetes LB-IPAM pool with `public = true` holds the same blocks.";
      };
      kind = mkOption {
        type = types.enum ["routed" "floating" "translated"];
        default = "routed";
        description = ''
          How the entry reaches a border (specs/edge-ecmp.md §3).
          `routed`: the provider routes it to one border for good.
          `floating`: the provider routes it to the current holder;
          `edge-entry hold <name>` and `release <name>` on a border say
          who that is (the `floating-ip` service calls them).
          `translated`: `public6` arrives at the border and is rewritten
          to `addresses`, a private prefix of the same length (a home
          ISP prefix).
        '';
      };
      public6 = mkOption {
        type = types.nullOr ip.types.ipv6Cidr;
        default = null;
        description = "For `translated`: the public IPv6 prefix that is rewritten to the entry's one IPv6 prefix.";
      };
      mss4 = mkOption {
        type = types.ints.between 536 1460;
        default = 1240;
        description = "The largest TCP segment of an IPv4 connection to this entry (DP-F28). The default works behind any hop of 1280 bytes.";
      };
      mss6 = mkOption {
        type = types.ints.between 1220 1440;
        default = 1220;
        description = "The largest TCP segment of an IPv6 connection to this entry (DP-F28).";
      };
      table = mkOption {
        type = types.nullOr (types.ints.between 1 4294967295);
        default = null;
        description = "The entry's reply table on the backends. Null derives one from the entry's name.";
      };
    };
  };

  sharedOptions = {
    endpoint = mkOption {
      type = types.nullOr ip.types.address;
      default = null;
      description = "The underlay address the other end of an edge tunnel dials. Null takes the machine's routed-fabric endpoint.";
    };
    mtu = mkOption {
      type = types.ints.between 1280 9000;
      default = 1420;
      description = "The MTU of this machine's edge tunnels: its underlay MTU minus 80.";
    };
  };

  borderInterface = {
    options =
      sharedOptions
      // {
        uplink = mkOption {
          type = types.strMatching "[^[:space:]/:|]{1,15}";
          description = "The link the provider delivers the entries on. It is never a Cilium device, so no other member of a cluster may have a default-route link of the same name.";
        };
        gateway4 = mkOption {
          type = types.nullOr ip.types.ipv4;
          default = null;
          description = "The provider's IPv4 gateway on the uplink: replies of IPv4 entries leave there.";
        };
        gateway6 = mkOption {
          type = types.nullOr ip.types.ipv6;
          default = null;
          description = "The provider's IPv6 gateway on the uplink.";
        };
        entries = mkOption {
          type = types.attrsOf (types.submodule entryOptions);
          default = {};
          description = "The entries this border may hold, by name. An entry on several borders is declared the same on each (set it on the role).";
        };
        asn = mkOption {
          type = types.nullOr (types.ints.between 1 4294967295);
          default = null;
          description = "The AS number of the border's edge BGP instance. Null derives a private one from the machine's name. It differs from every backend's.";
        };
        tunnelPool4 = mkOption {
          type = ip.types.ipv4Cidr;
          default = "10.250.0.0/16";
          description = "The IPv4 range of this border's edge tunnels: one /31 per backend, derived from the two names.";
        };
        tunnelPool6 = mkOption {
          type = ip.types.ipv6Cidr;
          default = "fd00:250::/64";
          description = "The IPv6 range of this border's edge tunnels: one /126 per backend.";
        };
        anchorPool4 = mkOption {
          type = ip.types.ipv4Cidr;
          default = "10.251.0.0/24";
          description = "The IPv4 range of the entry anchors: one address per entry, announced by its holder. The same on every border.";
        };
        anchorPool6 = mkOption {
          type = ip.types.ipv6Cidr;
          default = "fd00:251::/64";
          description = "The IPv6 range of the entry anchors.";
        };
        table = mkOption {
          type = types.ints.between 1 4294967295;
          default = 4300;
          description = "The route table of the VRF `edge`. The entries' reply tables are derived above it.";
        };
        portBase = mkOption {
          type = types.port;
          default = 52000;
          description = "The first of 4000 UDP ports the edge tunnels of this border take theirs from.";
        };
        maximumPaths = mkOption {
          type = types.ints.between 1 64;
          default = 16;
          description = "The most backends one entry address is spread over.";
        };
      };
  };

  backendInterface = {
    options =
      sharedOptions
      // {
        asn = mkOption {
          type = types.nullOr (types.ints.between 1 4294967295);
          default = null;
          description = "The AS number of this machine's BGP instance. Null takes the routed-fabric one (the usual case).";
        };
      };
  };

  mk = {
    instanceName,
    roles,
    machine,
    exports,
    mkExports,
    role,
  }: let
    borders = builtins.attrNames (roles.border.machines or {});
    backends = builtins.attrNames (roles.backend.machines or {});
    borderSettings = name: roles.border.machines.${name}.settings;
    backendSettings = name: roles.backend.machines.${name}.settings;
    isBorder = lib.elem machine.name borders;
    isBackend = lib.elem machine.name backends;
    # A machine with both roles renders the parts both need once, in
    # its border module.
    primary = role == "border" || !isBorder;

    exportsOf = name: builtins.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports);
    transportOf = name: let
      found = builtins.filter (value: (value.node_transport or null) != null && (value.node_transport.asn or null) != null) (exportsOf name);
    in
      if found == []
      then null
      else (builtins.head found).node_transport;
    clusters = lib.unique (
      map (value: {
        inherit (value.kube_cluster) name;
        inherit (value.kube_cluster.network) podCIDRv4 podCIDRv6 serviceCIDRv4 serviceCIDRv6;
        members = builtins.attrNames (value.kube_cluster.members or {});
        ciliumAsn = value.kube_cluster.bgp.ciliumAsn or null;
      }) (builtins.filter (value: (value.kube_cluster or null) != null && (value.kube_cluster.name or null) != null) (lib.concatMap exportsOf (lib.unique (borders ++ backends))))
    );
    clustersOf = name: builtins.filter (cluster: lib.elem name cluster.members) clusters;

    hostOfEndpoint = endpoint:
      if endpoint == null
      then null
      else if lib.hasPrefix "[" endpoint
      then builtins.head (builtins.match "\\[(.*)]:[0-9]+" endpoint)
      else builtins.head (lib.splitString ":" endpoint);
    settingsOf = name:
      if lib.elem name borders
      then borderSettings name
      else backendSettings name;
    underlayOf = name: let
      own = (settingsOf name).endpoint;
      transport = transportOf name;
    in
      if own != null
      then own
      else if transport != null
      then hostOfEndpoint (transport.endpoint or null)
      else null;
    fabricAsnOf = name: let
      transport = transportOf name;
    in
      if (backendSettings name).asn != null
      then (backendSettings name).asn
      else if transport != null
      then transport.asn
      else null;
    borderAsnOf = name:
      if (borderSettings name).asn != null
      then (borderSettings name).asn
      else 4210000000 + hashInt "${instanceName}:${name}:asn" 80000000;

    # --- one edge tunnel (or the self link) of a border and a backend ---
    pair = border: backend: let
      key = "${instanceName}:${border}:${backend}";
      short = builtins.substring 0 10 (hashOf key);
      settings = borderSettings border;
      self = border == backend;
      slot4 = hashInt key (sizeOf settings.tunnelPool4 / 2);
      slot6 = hashInt "${key}:6" 1000000000;
      start4 = (cidr.parse settings.tunnelPool4).start;
    in {
      inherit border backend key self;
      eo =
        if self
        then "eo-self"
        else "eo-${short}";
      ei =
        if self
        then "ei-self"
        else "ei-${short}";
      border4 = cidr.v4ToString (start4 + 2 * slot4);
      backend4 = cidr.v4ToString (start4 + 2 * slot4 + 1);
      border6 = short6 (cidr.addressAtV6 settings.tunnelPool6 (4 * slot6 + 1));
      backend6 = short6 (cidr.addressAtV6 settings.tunnelPool6 (4 * slot6 + 2));
      port = settings.portBase + hashInt "${key}:port" 4000;
      mtu = lib.min settings.mtu (settingsOf backend).mtu;
      borderAsn = borderAsnOf border;
      backendAsn = fabricAsnOf backend;
      pskGenerator = "edge-${instanceName}-psk-${short}";
    };
    # the pairs this machine is the border end of, and the backend end of
    borderPairs = lib.optionals isBorder (map (pair machine.name) backends);
    backendPairs = lib.optionals isBackend (map (border: pair border machine.name) borders);
    tunnelsOut = builtins.filter (p: !p.self) borderPairs;
    tunnelsIn = builtins.filter (p: !p.self) backendPairs;
    selfPair = lib.findFirst (p: p.self) null borderPairs;

    # --- the entries: the union over the borders ---
    reference =
      if borders == []
      then null
      else borderSettings (builtins.head borders);
    entryNames = lib.unique (lib.concatMap (name: builtins.attrNames (borderSettings name).entries) borders);
    entries =
      map (
        name: let
          candidates = builtins.filter (border: (borderSettings border).entries ? ${name}) borders;
          declared = (borderSettings (builtins.head candidates)).entries.${name};
          size4 = sizeOf reference.anchorPool4;
        in
          declared
          // {
            inherit name candidates;
            v4 = v4Of declared.addresses;
            v6 = v6Of declared.addresses;
            anchor4 = cidr.addressAt reference.anchorPool4 (1 + hashInt "${instanceName}:${name}" (size4 - 2));
            anchor6 = short6 (cidr.addressAtV6 reference.anchorPool6 (1 + hashInt "${instanceName}:${name}:6" 1000000000));
            table =
              if declared.table != null
              then declared.table
              else reference.table + 1 + hashInt "${instanceName}:${name}:table" 600;
            # an entry held for good needs no one to say so
            static = declared.kind != "floating";
          }
      )
      entryNames;
    ownEntries = builtins.filter (entry: lib.elem machine.name entry.candidates) entries;
    entryRanges = lib.concatMap (entry: entry.addresses) entries;
    # tracked entries: the prefix rewrite of a `translated` entry needs
    # connection tracking, everything else passes without
    statelessRanges = lib.concatMap (entry: entry.addresses) (builtins.filter (entry: entry.kind != "translated") ownEntries);
    ownRanges = lib.concatMap (entry: entry.addresses) ownEntries;
    publicRanges = lib.concatMap (entry: lib.optional (entry.kind == "translated" && entry.public6 != null) entry.public6) ownEntries;

    # --- what counts as inside (DP-S6): no sender on an uplink may
    # claim one of these, and a reply from an entry to one of these is
    # not the border's to carry
    tunnelRanges = lib.unique (lib.concatMap (border: [(borderSettings border).tunnelPool4 (borderSettings border).tunnelPool6]) borders);
    anchorRanges = lib.optionals (reference != null) [reference.anchorPool4 reference.anchorPool6];
    insideRanges = lib.unique (
      lib.concatMap (
        name: let
          transport = transportOf name;
        in
          lib.optionals (transport != null) (transport.insideRanges or [])
      ) (lib.unique (borders ++ backends))
      ++ lib.concatMap (cluster: builtins.filter (value: value != null) [cluster.podCIDRv4 cluster.podCIDRv6 cluster.serviceCIDRv4 cluster.serviceCIDRv6]) clusters
      ++ tunnelRanges
      ++ anchorRanges
    );

    vrf = "edge";
    holdLink = "eo-hold";
    keyGenerator = "edge-${instanceName}-key";
    # a border's own pods leave through the self link
    selfTable =
      if reference == null
      then 0
      else reference.table + 700;

    # --- FRR ---
    hostLength = prefix:
      if isV6 prefix
      then "128"
      else "32";
    prefixList = name: familyName: ranges: suffix:
      if ranges == []
      then "${familyName} prefix-list ${name} seq 5 deny any"
      else
        lib.concatStringsSep "\n" (
          lib.imap1 (
            index: range: "${familyName} prefix-list ${name} seq ${toString (index * 5)} permit ${range}${
              if lib.hasSuffix "/${hostLength range}" range
              then ""
              else suffix range
            }"
          )
          ranges
        );
    lists = lib.concatStringsSep "\n" [
      (prefixList "EDGE-VIP4" "ip" (v4Of entryRanges) (_: " ge 32"))
      (prefixList "EDGE-VIP6" "ipv6" (v6Of entryRanges) (_: " ge 128"))
      (prefixList "EDGE-ANC4" "ip" (v4Of anchorRanges) (_: " ge 32"))
      (prefixList "EDGE-ANC6" "ipv6" (v6Of anchorRanges) (_: " ge 128"))
    ];
    limit4 = lib.max 1 (lib.foldl' (sum: range: sum + hostsOf range) 0 (v4Of entryRanges));
    limit6 = lib.max 1 (lib.foldl' (sum: range: sum + hostsOf range) 0 (v6Of entryRanges));
    borderFrr = let
      settings = borderSettings machine.name;
      neighbours = lib.concatMapStringsSep "\n" (p: ''
        neighbor ${p.backend4} remote-as ${toString p.backendAsn}
        neighbor ${p.backend4} timers 3 9
        neighbor ${p.backend4} bfd
        neighbor ${p.backend6} remote-as ${toString p.backendAsn}
        neighbor ${p.backend6} timers 3 9
        neighbor ${p.backend6} bfd'')
      borderPairs;
      activate = address: which: limit: ''
        neighbor ${address} activate
         neighbor ${address} route-map EDGE-IN${which} in
         neighbor ${address} route-map EDGE-OUT${which} out
         neighbor ${address} maximum-prefix ${toString limit} restart 1'';
    in ''
      ${lists}
      route-map EDGE-IN4 permit 10
       match ip address prefix-list EDGE-VIP4
      exit
      route-map EDGE-IN6 permit 10
       match ipv6 address prefix-list EDGE-VIP6
      exit
      route-map EDGE-OUT4 permit 10
       match ip address prefix-list EDGE-ANC4
      exit
      route-map EDGE-OUT6 permit 10
       match ipv6 address prefix-list EDGE-ANC6
      exit
      router bgp ${toString (borderAsnOf machine.name)} vrf ${vrf}
       bgp router-id ${(builtins.head borderPairs).border4}
       no bgp default ipv4-unicast
       bgp bestpath as-path multipath-relax
       ${lib.replaceStrings ["\n"] ["\n "] neighbours}
       address-family ipv4 unicast
        maximum-paths ${toString settings.maximumPaths}
        redistribute connected route-map EDGE-OUT4
        ${lib.concatMapStringsSep "\n  " (p: activate p.backend4 "4" limit4) borderPairs}
       exit-address-family
       address-family ipv6 unicast
        maximum-paths ${toString settings.maximumPaths}
        redistribute connected route-map EDGE-OUT6
        ${lib.concatMapStringsSep "\n  " (p: activate p.backend6 "6" limit6) borderPairs}
       exit-address-family
      exit
    '';
    # A backend announces an entry address only when its own Cilium
    # announced it (a ready local backend, `externalTrafficPolicy:
    # Local`): the AS path of the local Cilium session.
    ownAsn = fabricAsnOf machine.name;
    localPaths = let
      asns = lib.unique (builtins.filter (asn: asn != null) (map (cluster: cluster.ciliumAsn) (clustersOf machine.name)));
    in
      lib.imap1 (index: asn: "bgp as-path access-list EDGE-LOCAL seq ${toString (index * 5)} permit ${
        if asn == ownAsn
        then "^$"
        else "^${toString asn}$"
      }") (
        if asns == []
        then [ownAsn]
        else asns
      );
    backendFrr = let
      activate = address: which: ''
        neighbor ${address} activate
         neighbor ${address} route-map EDGEB-IN${which} in
         neighbor ${address} route-map EDGEB-OUT${which} out'';
      neighbours = lib.concatMapStringsSep "\n" (p: ''
        neighbor ${p.border4} remote-as ${toString p.borderAsn}
        neighbor ${p.border4} timers 3 9
        neighbor ${p.border4} bfd
        neighbor ${p.border6} remote-as ${toString p.borderAsn}
        neighbor ${p.border6} timers 3 9
        neighbor ${p.border6} bfd'')
      backendPairs;
    in ''
      ${lib.optionalString (!isBorder) lists}
      ${lib.concatStringsSep "\n" localPaths}
      route-map EDGEB-IN4 permit 10
       match ip address prefix-list EDGE-ANC4
      exit
      route-map EDGEB-IN6 permit 10
       match ipv6 address prefix-list EDGE-ANC6
      exit
      route-map EDGEB-OUT4 permit 10
       match ip address prefix-list EDGE-VIP4
       match as-path EDGE-LOCAL
      exit
      route-map EDGEB-OUT6 permit 10
       match ipv6 address prefix-list EDGE-VIP6
       match as-path EDGE-LOCAL
      exit
      router bgp ${toString ownAsn}
       ${lib.replaceStrings ["\n"] ["\n "] neighbours}
       address-family ipv4 unicast
        ${lib.concatMapStringsSep "\n  " (p: activate p.border4 "4") backendPairs}
       exit-address-family
       address-family ipv6 unicast
        ${lib.concatMapStringsSep "\n  " (p: activate p.border6 "6") backendPairs}
       exit-address-family
      exit
      ${lib.concatMapStringsSep "\n" (
          entry:
          # DP-F25: with no holder a backend sends nothing. The floor
          # is FRR's, at distance 250: a kernel route would win.
            lib.optionalString (entry.v4 != []) ''
              ip route 0.0.0.0/0 blackhole 250 table ${toString entry.table}
              ip route 0.0.0.0/0 ${entry.anchor4} table ${toString entry.table}
            ''
            + lib.optionalString (entry.v6 != []) ''
              ipv6 route ::/0 blackhole 250 table ${toString entry.table}
              ipv6 route ::/0 ${entry.anchor6} table ${toString entry.table}
            ''
        )
        entries}
    '';

    # --- the border's own table (DP-S6, DP-F27, DP-F28) ---
    borderTable = let
      settings = borderSettings machine.name;
      # A packet that arrives on a link of the VRF is seen with the
      # VRF device as its input link in the later hooks: both names.
      eoNames = map (p: p.eo) borderPairs ++ [vrf];
      match4 = lib.optionalString (v4Of ownRanges != []);
      arriving6 = v6Of (statelessRanges ++ publicRanges);
    in ''
      chain guard {
        type filter hook prerouting priority -310; policy accept;
        ${match4 ''iifname "${settings.uplink}" ip daddr ${setOf (v4Of ownRanges)} ip saddr ${setOf (v4Of (insideRanges ++ ownRanges))} counter drop comment "border guard"''}
        ${lib.optionalString (v6Of (ownRanges ++ publicRanges) != []) ''iifname "${settings.uplink}" ip6 daddr ${setOf (v6Of (ownRanges ++ publicRanges))} ip6 saddr ${setOf (v6Of (insideRanges ++ ownRanges ++ publicRanges))} counter drop comment "border guard"''}
      }
      chain untracked {
        type filter hook prerouting priority raw; policy accept;
        ${lib.optionalString (v4Of statelessRanges != []) ''
        iifname "${settings.uplink}" ip daddr ${setOf (v4Of statelessRanges)} counter notrack comment "entry in"
        iifname ${quoted eoNames} ip saddr ${setOf (v4Of statelessRanges)} counter notrack comment "entry out"''}
        ${lib.optionalString (v6Of statelessRanges != []) ''
        iifname "${settings.uplink}" ip6 daddr ${setOf (v6Of statelessRanges)} counter notrack comment "entry in"
        iifname ${quoted eoNames} ip6 saddr ${setOf (v6Of statelessRanges)} counter notrack comment "entry out"''}
      }
      chain clamp {
        type filter hook forward priority mangle; policy accept;
        ${lib.concatMapStringsSep "\n  " (
          entry:
            lib.optionalString (entry.v4 != []) ''
              iifname "${settings.uplink}" ip daddr ${setOf entry.v4} tcp flags syn tcp option maxseg size > ${toString entry.mss4} counter tcp option maxseg size set ${toString entry.mss4}
              oifname "${settings.uplink}" ip saddr ${setOf entry.v4} tcp flags syn tcp option maxseg size > ${toString entry.mss4} counter tcp option maxseg size set ${toString entry.mss4}
            ''
            + lib.optionalString (entry.v6 != []) ''
              iifname "${settings.uplink}" ip6 daddr ${setOf entry.v6} tcp flags syn tcp option maxseg size > ${toString entry.mss6} counter tcp option maxseg size set ${toString entry.mss6}
              oifname "${settings.uplink}" ip6 saddr ${setOf entry.v6} tcp flags syn tcp option maxseg size > ${toString entry.mss6} counter tcp option maxseg size set ${toString entry.mss6}
            ''
        )
        ownEntries}
      }
      chain rewrite {
        type nat hook prerouting priority dstnat; policy accept;
        ${lib.concatMapStringsSep "\n  " (
          entry:
            lib.optionalString (entry.kind == "translated" && entry.public6 != null)
            ''iifname "${settings.uplink}" ip6 daddr ${entry.public6} counter dnat ip6 prefix to ip6 daddr map { ${entry.public6} : ${builtins.head entry.v6} }''
        )
        ownEntries}
      }
      chain own-pods {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "${settings.uplink}" ip saddr ${settings.tunnelPool4} counter masquerade comment "the border's own pods"
        oifname "${settings.uplink}" ip6 saddr ${settings.tunnelPool6} counter masquerade comment "the border's own pods"
      }
      # ${toString (builtins.length arriving6)} IPv6 ranges arrive on the uplink
    '';
  in {
    exports = mkExports {
      edge = {
        schemaVersion = 1;
        border = isBorder;
        backend = isBackend;
        uplink =
          if isBorder
          then (borderSettings machine.name).uplink
          else null;
        # the links Cilium serves entries on
        ciliumLinks = lib.optionals isBackend (map (p: p.ei) backendPairs);
        entries = lib.listToAttrs (map (entry: {
            inherit (entry) name;
            value = {inherit (entry) addresses kind candidates;};
          })
          entries);
      };
    };

    nixosModule = {
      config,
      pkgs,
      ...
    }: let
      settings = borderSettings machine.name;
      linkSysctl = {
        ipv4 = baseline.everyLink4;
        ipv6 = baseline.everyLink6 // {accept_ra = 0;};
      };
      privateKey = "!include ${config.clan.core.vars.generators.${keyGenerator}.files.privatekey.path}";
      publicKeyOf = name:
        lib.trim (
          clanLib.getPublicValue {
            generator = keyGenerator;
            machine = name;
            file = "publickey";
            flake = config.clan.core.settings.directory;
            default = throw "edge/${instanceName}: missing public key of '${name}' (${keyGenerator}); run: clan vars generate ${name} --generator ${keyGenerator}";
          }
        );
      pskOf = p: "!include ${config.clan.core.vars.generators.${p.pskGenerator}.files.psk.path}";
      endpointOf = name: port: let
        host = underlayOf name;
      in
        if host == null
        then null
        else if isV6 host
        then "[${host}]:${toString port}"
        else "${host}:${toString port}";
      tunnel = {
        p,
        name,
        remote,
        addresses,
        allowed,
        master ? null,
      }: {
        inherit name;
        value = {
          inherit addresses;
          link =
            {
              kind = "wireguard";
              state = "up";
              inherit (p) mtu;
            }
            // lib.optionalAttrs (master != null) {inherit master;};
          sysctl = linkSysctl;
          wireguard = {
            private_key = privateKey;
            listen_port = p.port;
            peers.${publicKeyOf remote} =
              {
                allowedips = allowed;
                preshared_key = pskOf p;
                persistent_keepalive_interval = 15;
              }
              // lib.optionalAttrs (endpointOf remote p.port != null) {endpoint = endpointOf remote p.port;};
          };
        };
      };
      borderInterfaces =
        {
          ${vrf}.link = {
            kind = "vrf";
            state = "up";
            vrf_table = settings.table;
          };
          # the anchors of the entries this border holds: BGP announces
          # what is on this link
          ${holdLink} = {
            addresses = lib.concatMap (entry: lib.optional (entry.v4 != []) "${entry.anchor4}/32" ++ lib.optional (entry.v6 != []) "${entry.anchor6}/128") (builtins.filter (entry: entry.static) ownEntries);
            link = {
              kind = "dummy";
              state = "up";
              master = vrf;
            };
          };
        }
        // lib.listToAttrs (map (p:
          tunnel {
            inherit p;
            name = p.eo;
            remote = p.backend;
            master = vrf;
            addresses = ["${p.border4}/31" "${p.border6}/126" "fe80::1/64"];
            # the backend's tunnel address and replies from an entry
            allowed = ["${p.backend4}/32" "${p.backend6}/128"] ++ entryRanges;
          })
        tunnelsOut)
        // lib.optionalAttrs (selfPair != null) {
          "eo-self" = {
            addresses = ["${selfPair.border4}/31" "${selfPair.border6}/126"];
            link = {
              kind = "veth";
              peer = "ei-self";
              state = "up";
              master = vrf;
            };
            sysctl = linkSysctl;
          };
          "ei-self" = {
            addresses = ["${selfPair.backend4}/31" "${selfPair.backend6}/126"];
            link = {
              kind = "veth";
              peer = "eo-self";
              state = "up";
            };
            sysctl = linkSysctl;
          };
        };
      backendInterfaces = lib.listToAttrs (map (p:
        tunnel {
          inherit p;
          name = p.ei;
          remote = p.border;
          addresses = ["${p.backend4}/31" "${p.backend6}/126" "fe80::2/64"];
          # any client's address arrives here; Cilium and the source
          # filter judge it (DP-F26, DP-S1)
          allowed = ["0.0.0.0/0" "::/0"];
        })
      tunnelsIn);

      borderRoutes =
        lib.optional (settings.gateway4 != null) {
          to = "0.0.0.0/0";
          via = settings.gateway4;
          dev = settings.uplink;
          onlink = true;
          inherit (settings) table;
        }
        ++ lib.optional (settings.gateway6 != null) {
          to = "::/0";
          via = settings.gateway6;
          dev = settings.uplink;
          onlink = true;
          inherit (settings) table;
        }
        # DP-F25: an entry address nobody serves is refused at once
        ++ map (range: {
          to = range;
          type = "unreachable";
          preference = 4294967000;
          inherit (settings) table;
        })
        ownRanges
        ++ lib.optionals (selfPair != null) [
          # the border's uplink is no Cilium device: its pods' first
          # hop to the outside is the self link, with a gateway (a veth
          # has neighbours)
          {
            to = "0.0.0.0/0";
            via = selfPair.border4;
            dev = "ei-self";
            table = selfTable;
          }
          {
            to = "::/0";
            via = selfPair.border6;
            dev = "ei-self";
            table = selfTable;
          }
        ];
      borderRules =
        map (range: {
          priority = 900;
          iif = settings.uplink;
          to = range;
          inherit (settings) table;
        })
        ownRanges
        # replies to the border's own pods (masqueraded at the uplink):
        # into the VRF before the `local` rule
        ++ [
          {
            priority = 50;
            iif = settings.uplink;
            to = settings.tunnelPool4;
            inherit (settings) table;
          }
          {
            priority = 50;
            iif = settings.uplink;
            to = settings.tunnelPool6;
            inherit (settings) table;
          }
        ]
        ++ lib.optionals (selfPair != null) (
          lib.concatMap (cluster:
            map (range: {
              priority = 951;
              from = range;
              table = selfTable;
            }) (builtins.filter (value: value != null) [cluster.podCIDRv4 cluster.podCIDRv6])) (clustersOf machine.name)
        );
      # DP-F24: a reply from an entry address leaves by the entry's
      # holder. Traffic to an inside address stays on the main table.
      backendRules =
        map (range: {
          priority = 940;
          to = range;
          table = 254;
        })
        insideRanges
        ++ lib.concatMap (entry:
          map (range: {
            priority = 950;
            from = range;
            inherit (entry) table;
          })
          entry.addresses)
        entries;

      entryTool = pkgs.writeShellApplication {
        name = "edge-entry";
        runtimeInputs = [pkgs.iproute2 pkgs.gnugrep pkgs.coreutils];
        text = ''
          # hold | release | status <entry>: whether this border
          # announces the entry's anchor (specs/edge-ecmp.md §5)
          action=''${1:-status}
          entry=''${2:-}
          case "$entry" in
          ${lib.concatMapStrings (entry: ''
              ${entry.name})
                anchor4=${lib.optionalString (entry.v4 != []) entry.anchor4}
                anchor6=${lib.optionalString (entry.v6 != []) entry.anchor6}
                kind=${entry.kind}
                ;;
            '')
            ownEntries}
            "")
              ${lib.concatMapStringsSep "\n    " (entry: ''"$0" status ${entry.name}'') ownEntries}
              exit 0
              ;;
            *)
              echo "edge-entry: '$entry' is no entry of this border" >&2
              exit 2
              ;;
          esac
          held() {
            { [ -z "$anchor4" ] || ip -4 -o addr show dev ${holdLink} | grep -F " $anchor4/32" >/dev/null; } \
              && { [ -z "$anchor6" ] || ip -6 -o addr show dev ${holdLink} | grep -F " $anchor6/128" >/dev/null; }
          }
          case "$action" in
            status)
              if held; then echo "$entry held"; else echo "$entry released"; fi
              ;;
            hold)
              [ -z "$anchor4" ] || ip addr replace "$anchor4/32" dev ${holdLink}
              [ -z "$anchor6" ] || ip -6 addr replace "$anchor6/128" dev ${holdLink} nodad
              echo "$entry held"
              ;;
            release)
              if [ "$kind" != floating ]; then
                echo "edge-entry: '$entry' is $kind: this border holds it for good" >&2
                exit 2
              fi
              [ -z "$anchor4" ] || ip addr del "$anchor4/32" dev ${holdLink} 2>/dev/null || true
              [ -z "$anchor6" ] || ip -6 addr del "$anchor6/128" dev ${holdLink} 2>/dev/null || true
              echo "$entry released"
              ;;
            *)
              echo "usage: edge-entry status|hold|release <entry>" >&2
              exit 2
              ;;
          esac
        '';
      };
      # with the VRF device: see the border's table
      eoNames = map (p: p.eo) borderPairs ++ [vrf];
      eiNames = map (p: p.ei) backendPairs;
      ports = lib.unique (map (p: p.port) (tunnelsOut ++ tunnelsIn));
      sessionRules = lib.concatMapStrings (
        p: let
          rule = link: remote4: local4: remote6: local6: ''
            iifname "${link}" ip saddr ${remote4} ip daddr ${local4} tcp dport 179 accept
            iifname "${link}" ip saddr ${remote4} ip daddr ${local4} udp dport 3784 accept
            iifname "${link}" ip6 saddr ${remote6} ip6 daddr ${local6} tcp dport 179 accept
            iifname "${link}" ip6 saddr ${remote6} ip6 daddr ${local6} udp dport 3784 accept
          '';
        in
          lib.optionalString (p.border == machine.name) (rule p.eo p.backend4 p.border4 p.backend6 p.border6 + rule vrf p.backend4 p.border4 p.backend6 p.border6)
          + lib.optionalString (p.backend == machine.name) (rule p.ei p.border4 p.backend4 p.border6 p.backend6)
      ) (lib.unique (borderPairs ++ backendPairs));
      allPairs = lib.concatMap (border: map (pair border) backends) borders;
      duplicates = values: lib.unique (builtins.filter (value: lib.count (other: other == value) values > 1) values);
      tableList = map (entry: entry.table) entries;
    in {
      imports = [
        (import ../../lib/ifstate.nix {inherit ifstateOverlay;})
        ../../lib/frr-check.nix
        ../../lib/guards
      ];

      config = lib.mkMerge [
        (lib.mkIf primary {
          assertions = [
            {
              assertion = borders != [];
              message = "edge/${instanceName}: no machine holds the role 'border'";
            }
            {
              assertion = lib.all (name: fabricAsnOf name != null) backends;
              message = "edge/${instanceName}: these backends are no routed-fabric member and set no 'asn': ${lib.concatStringsSep ", " (builtins.filter (name: fabricAsnOf name == null) backends)}. A backend announces its entry addresses from its fabric BGP instance";
            }
            {
              assertion = duplicates (map (p: p.border4) allPairs) == [] && duplicates (map (p: p.border6) allPairs) == [];
              message = "edge/${instanceName}: two edge tunnels derive the same address (${lib.concatStringsSep ", " (duplicates (map (p: p.border4) allPairs))}). Give one border another 'tunnelPool4' and 'tunnelPool6'";
            }
            {
              assertion = duplicates (map (p: p.port) (builtins.filter (p: !p.self && (p.border == machine.name || p.backend == machine.name)) allPairs)) == [];
              message = "edge/${instanceName}: two edge tunnels of '${machine.name}' derive the same UDP port. Give one border another 'portBase'";
            }
            {
              assertion = duplicates tableList == [] && !(lib.elem selfTable tableList) && lib.all (table: !(lib.elem table ip.reservedPolicyTables)) tableList;
              message = "edge/${instanceName}: two entries derive the same reply table, or a reserved one (${lib.concatMapStringsSep ", " toString (duplicates tableList)}). Set 'entries.<name>.table' on one";
            }
            {
              assertion = duplicates (lib.concatMap (entry: lib.optional (entry.v4 != []) entry.anchor4) entries) == [];
              message = "edge/${instanceName}: two entries derive the same anchor address. Rename one, or widen 'anchorPool4'";
            }
            {
              assertion = lib.all (border: let s = borderSettings border; in s.anchorPool4 == reference.anchorPool4 && s.anchorPool6 == reference.anchorPool6 && s.table == reference.table) borders;
              message = "edge/${instanceName}: 'anchorPool4', 'anchorPool6' and 'table' must be the same on every border (set them on the role)";
            }
            {
              assertion = lib.all (entry: lib.all (border: (borderSettings border).entries.${entry.name} == (borderSettings (builtins.head entry.candidates)).entries.${entry.name}) entry.candidates) entries;
              message = "edge/${instanceName}: an entry is declared differently on two borders. Declare a shared entry on the role";
            }
            {
              assertion = lib.all (entry: entry.kind == "floating" || builtins.length entry.candidates == 1) entries;
              message = "edge/${instanceName}: a 'routed' or 'translated' entry belongs to one border (${lib.concatMapStringsSep ", " (entry: entry.name) (builtins.filter (entry: entry.kind != "floating" && builtins.length entry.candidates > 1) entries)}). Only a 'floating' entry moves";
            }
            {
              assertion = lib.all (entry: entry.kind != "translated" || (entry.public6 != null && builtins.length entry.v6 == 1 && entry.v4 == [] && lib.last (lib.splitString "/" entry.public6) == lib.last (lib.splitString "/" (builtins.head entry.v6)))) entries;
              message = "edge/${instanceName}: a 'translated' entry has 'public6' and exactly one IPv6 prefix of the same length in 'addresses'";
            }
            {
              assertion = lib.all (entry: entry.kind == "translated" || entry.public6 == null) entries;
              message = "edge/${instanceName}: 'public6' is for a 'translated' entry only";
            }
            {
              # DP-K21: one owner per entry address
              assertion = cidr.anyOverlap entryRanges == [] || !(cidr.anyOverlap entryRanges);
              message = "edge/${instanceName}: two entries overlap";
            }
            {
              assertion = lib.all (range: lib.all (inside: !(cidr.overlap range inside)) insideRanges) entryRanges;
              message = "edge/${instanceName}: an entry address lies inside a fabric, pod, Service, tunnel or anchor range";
            }
            {
              assertion = !isBorder || lib.all (entry: (entry.v4 == [] || settings.gateway4 != null) && (entry.v6 == [] || settings.gateway6 != null)) ownEntries;
              message = "edge/${instanceName}: border '${machine.name}' holds an entry of a family whose uplink gateway ('gateway4', 'gateway6') is not set: its replies could not leave";
            }
          ];

          clan.core.vars.generators =
            {
              ${keyGenerator} = {
                files.privatekey = {
                  owner = "root";
                  group = "root";
                  mode = "0400";
                  restartUnits = ["ifstate.service"];
                };
                files.publickey = {
                  secret = false;
                  deploy = false;
                };
                runtimeInputs = [pkgs.wireguard-tools];
                script = ''
                  wg genkey > "$out"/privatekey
                  wg pubkey < "$out"/privatekey > "$out"/publickey
                '';
              };
            }
            // lib.listToAttrs (map (p: {
              name = p.pskGenerator;
              value = {
                share = true;
                files.psk = {
                  owner = "root";
                  group = "root";
                  mode = "0400";
                  restartUnits = ["ifstate.service"];
                };
                runtimeInputs = [pkgs.wireguard-tools];
                script = ''
                  wg genpsk > "$out"/psk
                '';
              };
            }) (tunnelsOut ++ tunnelsIn));

          services.frr = {
            bgpd.enable = true;
            bfdd.enable = true;
            config = lib.mkAfter (lib.optionalString isBorder borderFrr + lib.optionalString isBackend backendFrr);
          };

          # The static routes of the reply tables are FRR's (zebra);
          # the l3mdev rule is the unit's below; a floating entry's
          # anchor comes and goes with `edge-entry`.
          clanServices.networking.owners.edge = {
            routes = map (table: {inherit table;}) (lib.optionals isBackend tableList);
            rulePriorities = lib.optionals isBorder [1 1000];
            addresses = lib.optionals isBorder (
              lib.concatMap (entry: lib.optional (entry.v4 != []) "${entry.anchor4}/32" ++ lib.optional (entry.v6 != []) "${entry.anchor6}/128") (builtins.filter (entry: !entry.static) ownEntries)
            );
          };

          networking = {
            ifstate.settings = {
              interfaces = lib.optionalAttrs isBorder borderInterfaces // lib.optionalAttrs isBackend backendInterfaces;
              routing = {
                routes = lib.optionals isBorder borderRoutes;
                rules = lib.optionals isBorder borderRules ++ lib.optionals isBackend backendRules;
              };
            };
            nftables.enable = true;
            nftables.tables.edge = lib.mkIf isBorder {
              family = "inet";
              content = borderTable;
            };
            firewall = {
              allowedUDPPorts = ports;
              extraInputRules = sessionRules;
              # Entry traffic is judged by the border guard, the
              # WireGuard ACL and the source filter, not by a
              # reverse-path lookup: its reply path is a policy table
              # the strict check does not model (specs/edge-ecmp.md §4
              # item 6).
              extraReversePathFilterRules =
                lib.optionalString (isBorder && v4Of ownRanges != []) ''
                  iifname "${settings.uplink}" ip daddr ${setOf (v4Of ownRanges)} accept
                  iifname ${quoted eoNames} ip saddr ${setOf (v4Of ownRanges)} accept
                ''
                + lib.optionalString (isBorder && v6Of (ownRanges ++ publicRanges) != []) ''
                  iifname "${settings.uplink}" ip6 daddr ${setOf (v6Of (ownRanges ++ publicRanges))} accept
                  iifname ${quoted eoNames} ip6 saddr ${setOf (v6Of ownRanges)} accept
                ''
                + lib.optionalString (isBackend && v4Of entryRanges != []) ''
                  iifname ${quoted eiNames} ip daddr ${setOf (v4Of entryRanges)} accept
                ''
                + lib.optionalString (isBackend && v6Of entryRanges != []) ''
                  iifname ${quoted eiNames} ip6 daddr ${setOf (v6Of entryRanges)} accept
                '';
            };
          };

          boot.kernel.sysctl = lib.mkIf isBorder {
            # one flow stays on one backend (DP-F23)
            "net.ipv4.fib_multipath_hash_policy" = 1;
            "net.ipv6.fib_multipath_hash_policy" = 1;
            "net.ipv4.conf.all.forwarding" = 1;
            "net.ipv6.conf.all.forwarding" = 1;
          };
          clan._networkFacts.forwarding = lib.mkIf isBorder true;

          clanServices.guards = lib.mkIf isBorder {
            enable = true;
            tables = ["inet edge"];
            forward = {
              groups = {
                edge-uplink = [settings.uplink];
                edge-tunnels = eoNames;
              };
              allow = [
                {
                  from = "edge-uplink";
                  to = "edge-tunnels";
                }
                {
                  from = "edge-tunnels";
                  to = "edge-uplink";
                }
              ];
            };
          };

          environment.systemPackages = lib.optional isBorder entryTool;

          systemd.services = lib.mkIf isBorder {
            # The VRF's `l3mdev` rule ahead of the `local` rule (Cilium
            # moves that one to 100): the self link's session and its
            # traffic are looked up in the VRF's table, not delivered
            # over `lo` (specs/edge-ecmp.md §4 item 4). IfState's rule
            # schema has no `l3mdev` key.
            edge-l3mdev = {
              description = "edge: the VRF rule ahead of the local table";
              wantedBy = ["multi-user.target"];
              after = ["ifstate.service"];
              before = ["frr.service"];
              path = [pkgs.iproute2 pkgs.gnugrep];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = ''
                for family in -4 -6; do
                  ip "$family" rule show pref 1 | grep l3mdev >/dev/null || ip "$family" rule add pref 1 l3mdev
                done
              '';
            };
          };
        })
      ];
    };
  };

  perInstanceFor = role: {
    instanceName,
    roles,
    machine,
    exports,
    mkExports,
    ...
  }:
    mk {inherit instanceName roles machine exports mkExports role;};
in {
  _class = "clan.service";
  manifest = {
    name = "edge";
    description = "Edge ECMP: public entry addresses spread over every node with a ready backend, the client address kept";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = [
        "node_transport"
        "kube_cluster"
      ];
      out = ["edge"];
    };
  };

  roles.border = {
    description = "Holds entry addresses and spreads their connections over the backends";
    interface = borderInterface;
    perInstance = perInstanceFor "border";
  };
  roles.backend = {
    description = "A kube node that serves entries through the borders";
    interface = backendInterface;
    perInstance = perInstanceFor "backend";
  };

  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = _: let
      memberships = builtins.filter (
        instanceName: let
          instance = instances.${instanceName};
        in
          (instance.roles.border.machines or {}) ? ${machine.name} || (instance.roles.backend.machines or {}) ? ${machine.name}
      ) (builtins.attrNames instances);
    in {
      assertions = [
        {
          assertion = builtins.length memberships <= 1;
          message = "edge: machine '${machine.name}' is in more than one edge instance (${lib.concatStringsSep ", " memberships}); the edge links have fixed names";
        }
      ];
    };
  };
}
