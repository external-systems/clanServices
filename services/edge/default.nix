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
# FRR on every machine. A backend is a `routed-fabric` member (the
# fabric's BGP instance announces the entry addresses its own Cilium
# announced) or a node of a `site` (specs/site.md): there no fabric
# runs an FRR, so the service renders the backend's BGP instance itself,
# with an AS number of its own (D179).
# One instance per machine (asserted): the link names are fixed.
#
# The entry kind (`entryKind`, D172) is the instance's: `ecmp` is all of
# the above. `local` builds no tunnel, VRF, session or table: the uplink
# stays a Cilium device and the holder of a floating address serves it
# with its own pods (specs/edge-ecmp.md §11).
{ifstateOverlay}: {
  clanLib,
  lib,
  ...
}: let
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  ip = import ../../lib/ip.nix {inherit lib;};
  wireguard = import ../../lib/wireguard.nix;
  slots = import ../../lib/slots.nix {inherit lib;};
  frr = import ../../lib/kube-cluster/frr.nix {inherit lib;};
  podBlocks = import ../../lib/kube-cluster/pod-blocks.nix {inherit lib;};
  inherit (lib) mkOption types;

  isV6 = lib.hasInfix ":";
  v4Of = builtins.filter (value: !(isV6 value));
  v6Of = builtins.filter isV6;
  hashOf = builtins.hashString "sha256";
  # a stable number below `modulus` from a name
  inherit (slots) hashInt;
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

  # Fixed allocations (they are no options: nothing needs another
  # value). Each takes its hashed slot or the next free one
  # (`lib/slots.nix`): a hash collision never fails; it may move the
  # values of its probed run, which the large pools keep rare. An
  # entry's `slot` pins its anchor and table.
  # The IPv4 and IPv6 ranges of the edge tunnels: one /31 and one /126
  # per border and backend, derived from the two names.
  tunnelPool4 = "10.250.0.0/16";
  tunnelPool6 = "fd00:250::/64";
  # The ranges of the entry anchors: one address per entry, announced
  # by its holder. The last /24 of the IPv4 pool holds the borders'
  # router ids, never an anchor.
  anchorPool4 = "10.251.0.0/16";
  anchorPool6 = "fd00:251::/64";
  # anchors 10.251.0.1 to 10.251.254.0 (`addressAt (1 + slot)`)
  anchorSlots = 254 * 256;
  routerIdBase = "10.251.255.0";
  # The route table of the VRF `edge` and the self link's (5000).
  vrfTable = 4300;
  # The entries' reply tables: 2^20 ids from 2^28, far above every
  # reserved table and the self link's (table ids are 32 bits).
  replyTableBase = 268435456;
  replyTableSlots = 1048576;
  # The edge tunnels take their UDP ports from 52000 to 55999.
  portBase = 52000;
  # The most backends one entry address is spread over.
  maximumPaths = 16;
  # A machine outside the fabric: a common underlay of 1500 minus 80.
  defaultMtu = 1420;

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
      allow = mkOption {
        type = types.nullOr (types.listOf (types.submodule {
          options = {
            protocol = mkOption {
              type = types.enum ["tcp" "udp" "sctp" "icmp" "icmpv6" "esp" "gre"];
              description = "The protocol.";
            };
            ports = mkOption {
              type = types.listOf types.port;
              default = [];
              description = "The destination ports (`tcp`, `udp`, `sctp`). Empty: every port of the protocol.";
            };
          };
        }));
        default = null;
        example = [
          {
            protocol = "tcp";
            ports = [80 443];
          }
          {
            protocol = "udp";
            ports = [443];
          }
        ];
        description = ''
          What the border lets through to this entry from the uplink,
          without state (DP-F27): every other packet is dropped on the
          border before it enters a tunnel. ICMP errors (unreachable,
          too big, time exceeded, parameter problem) always pass: path
          MTU discovery needs them. Null: everything passes (the
          backends' Cilium and guards still judge it).
        '';
      };
      slot = mkOption {
        type = types.nullOr (types.ints.between 0 (anchorSlots - 1));
        default = null;
        description = "Pins the entry's anchor (`10.251.0.0/16`, `fd00:251::/64`) and reply table to this slot, so adding or removing other entries never moves them. Null: a slot hashed from the name (it may move when a colliding entry is added or removed).";
      };
    };
  };

  sharedOptions = {
    endpoint = mkOption {
      type = types.nullOr ip.types.address;
      default = null;
      description = "The underlay address the other end of an edge tunnel dials. Null takes the machine's routed-fabric endpoint, or on a site its node address (the IPv4 address on the site's node link: a tunnel between two machines of a site stays on the site's own network).";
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
        entryKind = mkOption {
          type = types.enum ["ecmp" "local"];
          default = "ecmp";
          description = ''
            How an entry is served (specs/edge-ecmp.md §11, D172). The
            same on every border of the instance, and a machine is in
            one instance: a node never has both kinds.
            `ecmp`: the uplink is no Cilium device; it is steered into
            the VRF `edge` and every connection is spread over the
            backends' edge tunnels.
            `local`: the uplink stays a Cilium device and the border
            that holds an entry serves it with its own pods
            (`externalTrafficPolicy: Local`). No tunnel, no VRF, no BGP
            and no role `backend`; with no ready pod on the holder a
            connection is refused at once.
          '';
        };
        spread = mkOption {
          type = types.enum ["even" "local-first"];
          default = "even";
          description = ''
            How the border that holds an entry of kind `ecmp` picks a
            backend (specs/edge-ecmp.md §4 item 16, D251).
            `even`: every backend with a ready pod gets an equal share
            of the connections, the border's own included.
            `local-first`: the border's own ready pod gets all of them,
            over no tunnel. With none, or while the border drains, the
            other backends share them evenly. For a network that
            carries tunnels badly. A border that is no backend has no
            pod of its own and spreads evenly.
          '';
        };
      };
  };

  backendInterface.options =
    sharedOptions
    // {
      asn = mkOption {
        type = types.nullOr (types.ints.between 1 4294967295);
        default = null;
        description = "The AS number of the backend's own BGP instance, on a node of a site: no fabric runs an FRR there, so `edge` renders the instance that takes the entry addresses from the node's Cilium and announces them to the borders. Null derives a private one from the machine's name. It differs from every border's and from the cluster's Cilium AS number. A routed-fabric member's instance is the fabric's: setting this there is an eval error.";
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
    # D172: the instance's entry kind (asserted equal on every border)
    entryKind =
      if borders == []
      then "ecmp"
      else (borderSettings (builtins.head borders)).entryKind;
    local = entryKind == "local";
    # A machine with both roles renders the parts both need once, in
    # its border module.
    primary = role == "border" || !isBorder;

    exportsOf = name: builtins.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports);
    transportsOf = name: map (value: value.node_transport) (builtins.filter (value: (value.node_transport or null) != null) (exportsOf name));
    firstOrNull = list:
      if list == []
      then null
      else builtins.head list;
    # a routed-fabric member's transport (D58, schema version 1): it has
    # the AS number of the member's fabric BGP instance
    fabricOf = name: firstOrNull (builtins.filter (transport: (transport.asn or null) != null) (transportsOf name));
    # a site machine's transport (specs/site.md §4.1, schema version 2)
    siteOf = name: firstOrNull (builtins.filter (transport: (transport.asn or null) == null && (transport.site or null) != null) (transportsOf name));
    transportOf = name:
      if fabricOf name != null
      then fabricOf name
      else siteOf name;
    # A backend on a site: the service runs its BGP instance (no fabric
    # does), and the node's own pods have the sources the site gives.
    ownsFrr = name: lib.elem name backends && fabricOf name == null;
    clusters = lib.unique (
      map (value: {
        inherit (value.kube_cluster) name;
        inherit (value.kube_cluster.network) podCIDRv4 podCIDRv6 serviceCIDRv4 serviceCIDRv6;
        members = builtins.attrNames (value.kube_cluster.members or {});
        ciliumAsn = value.kube_cluster.bgp.ciliumAsn or null;
      }) (builtins.filter (value: (value.kube_cluster or null) != null && (value.kube_cluster.name or null) != null) (lib.concatMap exportsOf (lib.unique (borders ++ backends))))
    );
    clustersOf = name: builtins.filter (cluster: lib.elem name cluster.members) clusters;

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
      else if transport == null
      then null
      # a site: the node address on the node link, never the public one
      # (`endpoint`): a tunnel between two machines of a site stays on
      # the site's own network (D179)
      else if fabricOf name == null
      then transport.ipv4 or null
      else transport.endpoint or null;
    # The AS number of a backend's BGP instance: the fabric's on a
    # routed-fabric member, the service's own on a node of a site.
    derivedBackendAsn = name: 4210000000 + hashInt "${instanceName}:${name}:backend-asn" 80000000;
    backendAsnOf = name: let
      fabric = fabricOf name;
      own = (backendSettings name).asn;
    in
      if fabric != null
      then fabric.asn
      else if siteOf name == null
      then null
      else if own != null
      then own
      else derivedBackendAsn name;
    # The MTU of a machine's edge tunnels: its underlay MTU minus 80. A
    # fabric member: the MTU of its fabric loopback (node_transport),
    # which is that already. A site machine: the node link's MTU minus
    # 80 (the tunnels run on the node link).
    mtuOf = name: let
      transport = transportOf name;
      linkMtu = (transport.interfaces.${transport.directRoutingDevice or ""} or {}).mtu or null;
    in
      if transport == null || linkMtu == null
      then defaultMtu
      else if fabricOf name == null
      then linkMtu - 80
      else linkMtu;
    borderAsnOf = name:
      if (borderSettings name).asn != null
      then (borderSettings name).asn
      else 4210000000 + hashInt "${instanceName}:${name}:asn" 80000000;
    # The border's BGP router id: its own slot in the last /24 of the
    # anchor pool, probed over the borders' names (`lib/slots.nix`). A
    # backend that comes or goes never changes it (a new router id
    # resets every session of the instance); a new border whose hash
    # collides may move the ids of its probed run.
    routerIdSlots = slots.allocate {
      keys = borders;
      size = 254;
      hashKey = name: "${instanceName}:${name}:router-id";
    };
    routerIdOf = name: cidr.v4ToString ((cidr.parse "${routerIdBase}/24").start + 1 + routerIdSlots.${name});

    # --- one edge tunnel (or the self link) of a border and a backend ---
    pair = border: backend: let
      key = pairKeyOf border backend;
      short = builtins.substring 0 10 (hashOf key);
      self = border == backend;
      slot4 = tunnel4Slots.${key};
      slot6 = tunnel6Slots.${key};
      start4 = (cidr.parse tunnelPool4).start;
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
      border6 = short6 (cidr.addressAtV6 tunnelPool6 (4 * slot6 + 1));
      backend6 = short6 (cidr.addressAtV6 tunnelPool6 (4 * slot6 + 2));
      port =
        if self
        then null
        else portBase + portSlots.${key};
      mtu = lib.min (mtuOf border) (mtuOf backend);
      borderAsn = borderAsnOf border;
      backendAsn = backendAsnOf backend;
      pskGenerator = "edge-${instanceName}-psk-${short}";
    };
    # the pairs this machine is the border end of, and the backend end of
    borderPairs = lib.optionals isBorder (map (pair machine.name) backends);
    backendPairs = lib.optionals isBackend (map (border: pair border machine.name) borders);
    tunnelsOut = builtins.filter (p: !p.self) borderPairs;
    tunnelsIn = builtins.filter (p: !p.self) backendPairs;
    selfPair = lib.findFirst (p: p.self) null borderPairs;

    # --- the entries: the union over the borders ---
    entryNames = lib.unique (lib.concatMap (name: builtins.attrNames (borderSettings name).entries) borders);

    # --- the slots: each value its hashed slot or the next free one ---
    pairKeyOf = border: backend: "${instanceName}:${border}:${backend}";
    pairList = lib.concatMap (border: map (backend: {inherit border backend;}) backends) borders;
    pairKeys = map (p: pairKeyOf p.border p.backend) pairList;
    tunnel4Slots = slots.allocate {
      keys = pairKeys;
      size = sizeOf tunnelPool4 / 2;
    };
    tunnel6Slots = slots.allocate {
      keys = pairKeys;
      size = 1000000000;
      hashKey = key: "${key}:6";
    };
    # a port is taken per machine: a tunnel's port is free on both ends
    portSlots = slots.allocate {
      keys = map (p: pairKeyOf p.border p.backend) (builtins.filter (p: p.border != p.backend) pairList);
      size = 4000;
      hashKey = key: "${key}:port";
      groupsOf = key: lib.attrByPath [key] [] pairEnds;
    };
    pairEnds = lib.listToAttrs (map (p: lib.nameValuePair (pairKeyOf p.border p.backend) [p.border p.backend]) pairList);
    # an entry's `slot` pins its anchors and table
    declaredOf = name: (borderSettings (builtins.head (builtins.filter (border: (borderSettings border).entries ? ${name}) borders))).entries.${name};
    entryPins = lib.filterAttrs (_: slot: slot != null) (lib.genAttrs entryNames (name: (declaredOf name).slot));
    entrySlots = size: suffix:
      slots.allocate {
        keys = entryNames;
        inherit size;
        hashKey = name: "${instanceName}:${name}${suffix}";
        pinned = entryPins;
      };
    anchor4Slots = entrySlots anchorSlots "";
    anchor6Slots = entrySlots 1000000000 ":6";
    tableSlots = entrySlots replyTableSlots ":table";
    entries =
      map (
        name: let
          candidates = builtins.filter (border: (borderSettings border).entries ? ${name}) borders;
          declared = declaredOf name;
        in
          declared
          // {
            inherit name candidates;
            v4 = v4Of declared.addresses;
            v6 = v6Of declared.addresses;
            anchor4 = cidr.addressAt anchorPool4 (1 + anchor4Slots.${name});
            anchor6 = short6 (cidr.addressAtV6 anchorPool6 (1 + anchor6Slots.${name}));
            table = replyTableBase + tableSlots.${name};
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
    tunnelRanges = lib.optionals (borders != []) [tunnelPool4 tunnelPool6];
    anchorRanges = lib.optionals (borders != []) [anchorPool4 anchorPool6];
    # D77: the networks a fabric member originates (a router's fabric
    # zones). Every fabric origin of the clan: a home LAN source never
    # arrives from a provider's uplink.
    fabricOrigins = lib.unique (
      lib.concatMap (value: value.fabric_origin.prefixes or []) (
        builtins.attrValues (clanLib.selectExports (_: true) exports)
      )
    );
    ownNodeRanges6 = let
      own = siteOf machine.name;
      link =
        if own == null
        then null
        else own.site.nodeLink6 or null;
    in
      if link == null
      then []
      else link.ranges;
    insideRanges = lib.unique (
      lib.concatMap (
        name: let
          transport = transportOf name;
        in
          lib.optionals (transport != null) (transport.insideRanges or [])
      ) (lib.unique (borders ++ backends))
      ++ lib.concatMap (cluster: builtins.filter (value: value != null) [cluster.podCIDRv4 cluster.podCIDRv6 cluster.serviceCIDRv4 cluster.serviceCIDRv6]) clusters
      ++ fabricOrigins
      # the other nodes of this machine's own `hcloud` site and their IPv6
      # pods (D260): they lie behind the nodes' link, never the uplink
      ++ ownNodeRanges6
      ++ tunnelRanges
      ++ anchorRanges
    );

    # The sources this machine's own pods have. On a site whose IPv6 pods
    # are public (kind `hcloud`, D148) that is the /80 numbered 1 of the
    # node's own /64, never the cluster's IPv6 range (it holds no pod
    # there, D177).
    ownSite = siteOf machine.name;
    publicPods6 =
      if ownSite != null && fabricOf machine.name == null && (ownSite.site.prefix6 or null) != null
      then podBlocks.block6 ownSite.site.prefix6
      else null;
    ownPodSources = lib.unique (lib.concatMap (cluster:
      builtins.filter (value: value != null) [
        cluster.podCIDRv4
        (
          if publicPods6 != null
          then publicPods6
          else cluster.podCIDRv6
        )
      ]) (clustersOf machine.name));

    vrf = "edge";
    holdLink = "eo-hold";
    # a floating entry's anchor while its new holder waits for the
    # provider (DP-F24): announced with a longer AS path
    stageLink = "eo-stage";
    # a floating entry's anchor on a holder that gave up its lock
    # (D235): between a held one and a staged one
    yieldLink = "eo-yield";
    # how an address of the anchor pools starts, as `ip addr` prints it
    anchorPrefix4 = "10.251.";
    anchorPrefix6 = "fd00:251:";
    keyGenerator = "edge-${instanceName}-key";
    # a border's own pods leave through the self link
    selfTable = vrfTable + 700;
    # The self link's backend end: the address the border's own pods
    # leave with (Cilium masquerades to it). The steering of replies
    # (pref 50) and the uplink masquerade name it alone.
    selfSources = lib.optionals (selfPair != null) ["${selfPair.backend4}/32" "${selfPair.backend6}/128"];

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
    # One BGP session (and one BFD session) per edge tunnel, on its IPv4
    # addresses, carrying both families: an IPv6 route's next hop is the
    # tunnel's IPv6 address and its link-local one, as with a session of
    # its own, so no installed route changes (specs/edge-ecmp.md §10).
    borderFrr = let
      ownAsn' = toString (borderAsnOf machine.name);
      neighbours =
        lib.concatMapStringsSep "\n" (p: ''
          neighbor ${p.backend4} remote-as ${toString p.backendAsn}
          neighbor ${p.backend4} timers 3 9
          neighbor ${p.backend4} bfd'')
        borderPairs;
      # `local-first`: the self link's routes win while they are there.
      # A local preference and no weight: a drain (graceful-shutdown)
      # lowers it to 0, a weight would outlive it.
      localFirst = selfPair != null && (borderSettings machine.name).spread == "local-first";
      activate = p: which: limit: let
        address = p.backend4;
        self = lib.optionalString (p.self && localFirst) "-SELF";
      in ''
        neighbor ${address} activate
         neighbor ${address} route-map EDGE-IN${which}${self} in
         neighbor ${address} route-map EDGE-OUT${which} out
         neighbor ${address} maximum-prefix ${toString limit} restart 1'';
    in ''
      ${lists}
      ${lib.optionalString localFirst ''
        route-map EDGE-IN4-SELF permit 10
         match ip address prefix-list EDGE-VIP4
         set local-preference 200
        exit
        route-map EDGE-IN6-SELF permit 10
         match ipv6 address prefix-list EDGE-VIP6
         set local-preference 200
        exit
      ''}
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
      ! DP-F24: an anchor on the stage link is announced with a longer AS
      ! path: while the old holder still announces it, no backend sends
      ! a reply here (the provider still routes the entry there)
      route-map EDGE-ANCHOR4 permit 5
       match ip address prefix-list EDGE-ANC4
       match interface ${stageLink}
       set as-path prepend ${ownAsn'} ${ownAsn'} ${ownAsn'}
      exit
      route-map EDGE-ANCHOR4 permit 6
       match ip address prefix-list EDGE-ANC4
       match interface ${yieldLink}
       set as-path prepend ${ownAsn'}
      exit
      route-map EDGE-ANCHOR4 permit 10
       match ip address prefix-list EDGE-ANC4
      exit
      route-map EDGE-ANCHOR6 permit 5
       match ipv6 address prefix-list EDGE-ANC6
       match interface ${stageLink}
       set as-path prepend ${ownAsn'} ${ownAsn'} ${ownAsn'}
      exit
      route-map EDGE-ANCHOR6 permit 6
       match ipv6 address prefix-list EDGE-ANC6
       match interface ${yieldLink}
       set as-path prepend ${ownAsn'}
      exit
      route-map EDGE-ANCHOR6 permit 10
       match ipv6 address prefix-list EDGE-ANC6
      exit
      router bgp ${ownAsn'} vrf ${vrf}
       bgp router-id ${routerIdOf machine.name}
       no bgp default ipv4-unicast
       bgp bestpath as-path multipath-relax
       ${lib.replaceStrings ["\n"] ["\n "] neighbours}
       address-family ipv4 unicast
        maximum-paths ${toString maximumPaths}
        redistribute connected route-map EDGE-ANCHOR4
        ${lib.concatMapStringsSep "\n  " (p: activate p "4" limit4) borderPairs}
       exit-address-family
       address-family ipv6 unicast
        maximum-paths ${toString maximumPaths}
        redistribute connected route-map EDGE-ANCHOR6
        ${lib.concatMapStringsSep "\n  " (p: activate p "6" limit6) borderPairs}
       exit-address-family
      exit
    '';
    # A backend announces an entry address only when its own Cilium
    # announced it (a ready local backend, `externalTrafficPolicy:
    # Local`): the AS path of the local Cilium session.
    ownAsn = backendAsnOf machine.name;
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
    # A backend on a site: the whole BGP instance is the service's (on a
    # fabric routed-fabric renders it). The same config a fabric member
    # runs, without a fabric adjacency: the node's Cilium dials `::1`
    # and may announce the entry addresses and nothing else, and zebra
    # keeps them out of the kernel (DP-K29).
    ownCluster = firstOrNull (builtins.filter (cluster: cluster.ciliumAsn != null) (clustersOf machine.name));
    siteFrr = let
      sourceAddresses = {inherit (ownSite) ipv4 ipv6;};
    in
      frr.mkConfig {
        routerId = ownSite.ipv4;
        inherit sourceAddresses;
        localAsn = ownAsn;
        adjacencies = [];
        noFib = entryRanges;
        extraConfig = frr.mkCilium {
          localAsn = ownAsn;
          inherit sourceAddresses;
          cluster = {
            inherit (ownCluster) name;
            bgp.ciliumAsn = ownCluster.ciliumAsn;
          };
          routes = frr.emptyRoutes // {vips = entryRanges;};
        };
      };
    backendFrr = let
      activate = address: which: ''
        neighbor ${address} activate
         neighbor ${address} route-map EDGEB-IN${which} in
         neighbor ${address} route-map EDGEB-OUT${which} out'';
      neighbours =
        lib.concatMapStringsSep "\n" (p: ''
          neighbor ${p.border4} remote-as ${toString p.borderAsn}
          neighbor ${p.border4} timers 3 9
          neighbor ${p.border4} bfd'')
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
        ${lib.concatMapStringsSep "\n  " (p: activate p.border4 "6") backendPairs}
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
      # DP-F27: an entry's allowlist, without state. The chain is named
      # by a hash: an entry's name is free text.
      allowChain = entry: "allow-${builtins.substring 0 10 (hashOf "${instanceName}:${entry.name}")}";
      allowed = builtins.filter (entry: entry.allow != null) ownEntries;
      # what arrives on the uplink for the entry (a translated entry:
      # its public prefix, before the rewrite)
      arriving6 = entry:
        if entry.kind == "translated" && entry.public6 != null
        then [entry.public6]
        else entry.v6;
      allowJumps =
        lib.concatMapStringsSep "\n  " (
          entry:
            lib.concatStringsSep "\n  " (
              lib.optional (entry.v4 != []) ''iifname "${settings.uplink}" ip daddr ${setOf entry.v4} jump ${allowChain entry}''
              ++ lib.optional (arriving6 entry != []) ''iifname "${settings.uplink}" ip6 daddr ${setOf (arriving6 entry)} jump ${allowChain entry}''
            )
        )
        allowed;
      allowChains =
        lib.concatMapStrings (entry: let
          whole = map (rule: rule.protocol) (builtins.filter (rule: rule.ports == []) entry.allow);
          ported = lib.concatMap (rule: map (port: "${rule.protocol} . ${toString port}") rule.ports) entry.allow;
        in ''
          chain ${allowChain entry} {
            icmp type { destination-unreachable, time-exceeded, parameter-problem } return
            icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem } return
            ${lib.optionalString (whole != []) "meta l4proto ${setOf (lib.unique whole)} return"}
            ${lib.optionalString (ported != []) "meta l4proto . th dport ${setOf (lib.unique ported)} return"}
            counter drop comment "entry ${entry.name}: not allowed"
          }
        '')
        allowed;
    in ''
      chain guard {
        type filter hook prerouting priority -310; policy accept;
        ${match4 ''iifname "${settings.uplink}" ip daddr ${setOf (v4Of ownRanges)} ip saddr ${setOf (v4Of (insideRanges ++ ownRanges))} counter drop comment "border guard"''}
        ${lib.optionalString (v6Of (ownRanges ++ publicRanges) != []) ''iifname "${settings.uplink}" ip6 daddr ${setOf (v6Of (ownRanges ++ publicRanges))} ip6 saddr ${setOf (v6Of (insideRanges ++ ownRanges ++ publicRanges))} counter drop comment "border guard"''}
        ${allowJumps}
      }
      ${allowChains}
      chain uplink-new {
        type filter hook forward priority filter; policy accept;
        # DP-F26: the uplink opens no connection to a tunnel address
        # (the pref-50 steering carries only replies to the border's
        # own pods, de-masqueraded and tracked)
        iifname "${settings.uplink}" ip daddr ${tunnelPool4} ct state new counter drop comment "uplink to tunnel"
        iifname "${settings.uplink}" ip6 daddr ${tunnelPool6} ct state new counter drop comment "uplink to tunnel"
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
      ${lib.optionalString (selfPair != null) ''
        chain own-pods {
          type nat hook postrouting priority srcnat; policy accept;
          oifname "${settings.uplink}" ip saddr ${selfPair.backend4} counter masquerade comment "the border's own pods"
          ${lib.optionalString (publicPods6 == null) ''oifname "${settings.uplink}" ip6 saddr ${selfPair.backend6} counter masquerade comment "the border's own pods"''}
        }
      ''}
    '';
    ecmpModule = {
      config,
      pkgs,
      ...
    }: let
      settings = borderSettings machine.name;
      inherit (wireguard) linkSysctl;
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
            vrf_table = vrfTable;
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
          # a floating entry's anchor before the provider confirms a move
          # here (`edge-entry stage`): announced with a longer AS path
          ${stageLink}.link = {
            kind = "dummy";
            state = "up";
            master = vrf;
          };
          # and after its holder gave it up (`edge-entry yield`)
          ${yieldLink}.link = {
            kind = "dummy";
            state = "up";
            master = vrf;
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
          table = vrfTable;
        }
        ++ lib.optional (settings.gateway6 != null) {
          to = "::/0";
          via = settings.gateway6;
          dev = settings.uplink;
          onlink = true;
          table = vrfTable;
        }
        # DP-F25: an entry address nobody serves is refused at once
        ++ map (range: {
          to = range;
          type = "unreachable";
          preference = 4294967000;
          table = vrfTable;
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
          table = vrfTable;
        })
        ownRanges
        # replies to the border's own pods (masqueraded at the uplink to
        # the self link's address): into the VRF before the `local` rule
        ++ map (to: {
          priority = 50;
          iif = settings.uplink;
          inherit to;
          table = vrfTable;
        })
        selfSources
        ++ lib.optionals (selfPair != null) (
          map (range: {
            priority = 951;
            from = range;
            table = selfTable;
          })
          ownPodSources
          # The host's own address towards the pods (Cilium's router
          # address) lies in the same range. Without this rule a
          # connection from the host to a pod of its own leaves through
          # the self link as soon as the kernel looks its path up again.
          ++ map (range: {
            priority = 940;
            to = range;
            table = 254;
          }) (lib.subtractLists insideRanges ownPodSources)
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
          # hold | yield | stage | release | status <entry>: whether this border
          # announces the entry's anchor (specs/edge-ecmp.md §5). `stage`
          # announces it with a longer AS path: while the provider still
          # routes the entry to the old holder, every reply keeps going
          # there (DP-F24); `hold` once the provider points here. `yield`
          # is the old holder's: preferred to a staged one, and beaten by
          # the new holder's `hold` at once (D235).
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
          on() {
            { [ -z "$anchor4" ] || ip -4 -o addr show dev "$1" | grep -F " $anchor4/32" >/dev/null; } \
              && { [ -z "$anchor6" ] || ip -6 -o addr show dev "$1" | grep -F " $anchor6/128" >/dev/null; }
          }
          # put the anchors on one link, then take them off the others:
          # the entry is announced all along
          move() {
            [ -z "$anchor4" ] || ip addr replace "$anchor4/32" dev "$1"
            [ -z "$anchor6" ] || ip -6 addr replace "$anchor6/128" dev "$1" nodad
            for link in ${holdLink} ${stageLink} ${yieldLink}; do
              [ "$link" = "$1" ] || off "$link"
            done
          }
          off() {
            [ -z "$anchor4" ] || ip addr del "$anchor4/32" dev "$1" 2>/dev/null || true
            [ -z "$anchor6" ] || ip -6 addr del "$anchor6/128" dev "$1" 2>/dev/null || true
          }
          # Every anchor this border may hold now. An address of the
          # anchor pools on one of the three links that is none of them
          # is stale (a deploy moved an entry's anchor, or removed the
          # entry): its announcement would draw another entry's replies.
          current=" ${lib.concatMapStringsSep " " (entry: lib.concatStringsSep " " (lib.optional (entry.v4 != []) "${entry.anchor4}/32" ++ lib.optional (entry.v6 != []) "${entry.anchor6}/128")) ownEntries} "
          reconcile() {
            for link in ${holdLink} ${stageLink} ${yieldLink}; do
              ip -o addr show dev "$link" | while read -r _ _ _ address _; do
                case "$address" in
                  ${anchorPrefix4}* | ${anchorPrefix6}*)
                    case "$current" in
                      *" $address "*) ;;
                      *)
                        echo "edge-entry: removing the stale anchor $address from $link" >&2
                        ip addr del "$address" dev "$link" 2>/dev/null || true
                        ;;
                    esac
                    ;;
                esac
              done
            done
          }
          floating() {
            if [ "$kind" != floating ]; then
              echo "edge-entry: '$entry' is $kind: this border holds it for good" >&2
              exit 2
            fi
          }
          case "$action" in
            status)
              if on ${holdLink}; then
                echo "$entry held"
              elif on ${stageLink}; then
                echo "$entry staged"
              elif on ${yieldLink}; then
                echo "$entry yielding"
              else
                echo "$entry released"
              fi
              ;;
            hold)
              # idempotent: the decider calls it every tick
              move ${holdLink}
              reconcile
              echo "$entry held"
              ;;
            stage)
              floating
              move ${stageLink}
              reconcile
              echo "$entry staged"
              ;;
            yield)
              floating
              move ${yieldLink}
              reconcile
              echo "$entry yielding"
              ;;
            release)
              floating
              off ${holdLink}
              off ${stageLink}
              off ${yieldLink}
              echo "$entry released"
              ;;
            *)
              echo "usage: edge-entry status|hold|yield|stage|release <entry>" >&2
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
          # one session per tunnel, on its IPv4 addresses (both families)
          rule = link: remote4: local4: ''
            iifname "${link}" ip saddr ${remote4} ip daddr ${local4} tcp dport 179 accept
            iifname "${link}" ip saddr ${remote4} ip daddr ${local4} udp dport 3784 accept
          '';
        in
          lib.optionalString (p.border == machine.name) (rule p.eo p.backend4 p.border4 + rule vrf p.backend4 p.border4)
          + lib.optionalString (p.backend == machine.name) (rule p.ei p.border4 p.backend4)
      ) (lib.unique (borderPairs ++ backendPairs));
      allPairs = lib.concatMap (border: map (pair border) backends) borders;
      duplicates = values: lib.unique (builtins.filter (value: lib.count (other: other == value) values > 1) values);
      tableList = map (entry: entry.table) entries;
      # an equal AS number turns an edge session into iBGP
      thisBorderAsn = borderAsnOf machine.name;
      asnClashes = lib.unique (
        builtins.filter (name: backendAsnOf name == thisBorderAsn) backends
        ++ map (cluster: "cluster ${cluster.name}") (builtins.filter (cluster: cluster.ciliumAsn == thisBorderAsn) clusters)
      );
      # the backends that are neither a fabric member nor a site machine
      homeless = builtins.filter (name: backendAsnOf name == null) backends;
      # a backend whose BGP instance is the service's needs the one
      # cluster whose Cilium dials it
      clusterless = builtins.filter (name: ownsFrr name && siteOf name != null && builtins.length (builtins.filter (cluster: cluster.ciliumAsn != null) (clustersOf name)) != 1) backends;
      misplacedAsn = builtins.filter (name: fabricOf name != null && (backendSettings name).asn != null) backends;
      # the session to `::1` would become iBGP, and the as-path list
      # that tells the local Cilium's routes apart would match nothing
      ciliumClashes = builtins.filter (name: ownsFrr name && lib.any (cluster: cluster.ciliumAsn == backendAsnOf name) (clustersOf name)) backends;
      # A site's node link carries the cluster: it stays a Cilium
      # device and can be no border's uplink.
      nodeLinkUplinks = builtins.filter (name: siteOf name != null && fabricOf name == null && (siteOf name).directRoutingDevice or null == (borderSettings name).uplink) borders;
      inPools = address: address != null && !(isV6 address) && lib.any (pool: cidr.contains pool "${address}/32") [tunnelPool4 anchorPool4];
      shadowed = builtins.filter (name: inPools (underlayOf name) || inPools ((transportOf name).ipv4 or null)) (lib.unique (borders ++ backends));
      mixedKinds = builtins.filter (name: (borderSettings name).entryKind != entryKind) borders;
      # DP-F28: a clamp above the tunnel would need path MTU discovery,
      # which an IPv4 pod does not get (specs/edge-ecmp.md §7)
      tunnelMtu = lib.foldl' lib.min 65535 (map (p: p.mtu) tunnelsOut);
      mssTooBig = builtins.filter (entry: entry.mss4 > tunnelMtu - 40 || entry.mss6 > tunnelMtu - 60) ownEntries;
      pinList = builtins.attrValues entryPins;
      portless = ["icmp" "icmpv6" "esp" "gre"];
      # this machine's BGP instance is rendered here (a node of a site)
      siteBackend = ownsFrr machine.name && ownSite != null && ownCluster != null && homeless == [];
      # DP-F22 (D234): this backend asks its borders to prefer the
      # others. BGP graceful-shutdown is a preference, not a withdrawal:
      # the last backend left still gets the traffic. The next start of
      # FRR serves again. Three seconds for the borders to move.
      drain = pkgs.writeShellApplication {
        name = "edge-drain";
        runtimeInputs = [pkgs.frr pkgs.coreutils];
        text = ''
          vtysh -c 'configure terminal' -c 'router bgp ${toString ownAsn}' -c 'bgp graceful-shutdown'
          echo drained
          sleep 3
        '';
      };
      drainWatch = pkgs.writeShellApplication {
        name = "edge-drain-watch";
        runtimeInputs = [pkgs.systemd];
        text = ''
          echo armed
          while read -r line; do
            case "$line" in
              *true*)
                ${lib.getExe drain} || echo "FRR took no drain: the shutdown goes on" >&2
                exit 0
                ;;
            esac
          done < <(busctl monitor --system --json=short --match "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForShutdown'")
        '';
      };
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
              assertion = borders == [] || backends != [];
              message = "edge/${instanceName}: no machine holds the role 'backend'. A border spreads its entries over the backends' edge tunnels: give the instance at least one backend (a border that is a kube node may be its own)";
            }
            {
              assertion = !isBorder || asnClashes == [];
              message = "edge/${instanceName}: the border '${machine.name}' has AS number ${toString thisBorderAsn}, the same as ${lib.concatStringsSep ", " asnClashes}. An edge session would become iBGP: set another 'asn' on the border";
            }
            {
              assertion = !isBorder || mssTooBig == [];
              message = "edge/${instanceName}: the MSS of ${lib.concatMapStringsSep ", " (entry: "'${entry.name}'") mssTooBig} exceeds the border's smallest edge tunnel (MTU ${toString tunnelMtu}: 'mss4' at most ${toString (tunnelMtu - 40)}, 'mss6' at most ${toString (tunnelMtu - 60)}; DP-F28)";
            }
            {
              assertion = duplicates pinList == [];
              message = "edge/${instanceName}: two entries pin the same 'slot' (${lib.concatMapStringsSep ", " toString (duplicates pinList)})";
            }
            {
              assertion = lib.all (entry: entry.allow == null || entry.allow != []) entries;
              message = "edge/${instanceName}: an entry's 'allow' is an empty list, which would refuse every packet. Leave it null to allow everything";
            }
            {
              assertion = lib.all (entry: entry.allow == null || lib.all (rule: !(lib.elem rule.protocol portless) || rule.ports == []) entry.allow) entries;
              message = "edge/${instanceName}: an 'allow' rule names ports for a protocol without ports (${lib.concatStringsSep ", " portless})";
            }
            {
              assertion = homeless == [];
              message = "edge/${instanceName}: these backends are neither a routed-fabric member nor a machine of a site: ${lib.concatStringsSep ", " homeless}. A backend announces its entry addresses from a BGP instance: the fabric's, or on a site the one this service renders, and both read the machine's node_transport export";
            }
            {
              assertion = clusterless == [];
              message = "edge/${instanceName}: these backends on a site are no member of exactly one cluster: ${lib.concatStringsSep ", " clusterless}. A backend serves an entry with its cluster's pods, and its Cilium announces the entry addresses to the BGP instance this service renders (the role 'host' of a site runs no pod)";
            }
            {
              assertion = misplacedAsn == [];
              message = "edge/${instanceName}: 'asn' is set on the backend(s) ${lib.concatStringsSep ", " misplacedAsn}, routed-fabric members: their BGP instance and its AS number are the fabric's. Remove 'asn' (it names the instance this service renders on a node of a site)";
            }
            {
              assertion = ciliumClashes == [];
              message = "edge/${instanceName}: the backend(s) ${lib.concatStringsSep ", " ciliumClashes} have the AS number of their cluster's Cilium. The session between the two would become iBGP: set another 'asn' on the backend, or another 'bgp.ciliumASN' on the cluster";
            }
            {
              assertion = nodeLinkUplinks == [];
              message = "edge/${instanceName}: the uplink of ${lib.concatStringsSep ", " nodeLinkUplinks} is its site's node link. That link carries the cluster's own traffic and stays a Cilium device; an entry arrives on another link (the public one of an 'hcloud' site)";
            }
            {
              assertion = shadowed == [];
              message = "edge/${instanceName}: the underlay or node address of ${lib.concatStringsSep ", " shadowed} lies inside ${tunnelPool4} or ${anchorPool4}, the fixed ranges of the edge tunnels and anchors: the tunnel routes would shadow it. Use another address for the machine";
            }
            {
              assertion = mixedKinds == [];
              message = "edge/${instanceName}: 'entryKind' differs between the borders (${lib.concatStringsSep ", " mixedKinds} against '${entryKind}' on ${builtins.head borders}). One instance has one entry kind (D172): set it on the role";
            }
            {
              assertion = duplicates (map (p: p.border4) allPairs) == [] && duplicates (map (p: p.border6) allPairs) == [];
              message = "edge/${instanceName}: two edge tunnels derive the same address (${lib.concatStringsSep ", " (duplicates (map (p: p.border4) allPairs))}). The slot allocator (lib/slots.nix) is broken";
            }
            {
              assertion = duplicates (map (p: p.port) (builtins.filter (p: !p.self && (p.border == machine.name || p.backend == machine.name)) allPairs)) == [];
              message = "edge/${instanceName}: two edge tunnels of '${machine.name}' derive the same UDP port. The slot allocator (lib/slots.nix) is broken";
            }
            {
              assertion = duplicates tableList == [] && !(lib.elem selfTable tableList) && lib.all (table: !(lib.elem table ip.reservedPolicyTables)) tableList;
              message = "edge/${instanceName}: two entries derive the same reply table, or a reserved one (${lib.concatMapStringsSep ", " toString (duplicates tableList)}). The slot allocator (lib/slots.nix) is broken";
            }
            {
              assertion = duplicates (lib.concatMap (entry: lib.optional (entry.v4 != []) entry.anchor4) entries) == [];
              message = "edge/${instanceName}: two entries derive the same anchor address. The slot allocator (lib/slots.nix) is broken";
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
              assertion = cidr.anyOverlap entryRanges == [];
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
            {${keyGenerator} = wireguard.keyPairGenerator pkgs;}
            // lib.listToAttrs (map (p: {
              name = p.pskGenerator;
              value = wireguard.pskGenerator pkgs;
            }) (tunnelsOut ++ tunnelsIn));

          services.frr = {
            bgpd.enable = true;
            bfdd.enable = true;
            # as a fabric member's (specs/gateway.md §16.3): zebra leaves
            # its routes in the kernel when it stops
            zebra.extraOptions = lib.mkIf siteBackend ["-r" "-K120"];
            config = lib.mkAfter (lib.optionalString siteBackend siteFrr + lib.optionalString isBorder borderFrr + lib.optionalString isBackend backendFrr);
          };

          # The static routes of the reply tables are FRR's (zebra);
          # the l3mdev rule is the unit's below; a floating entry's
          # anchor comes and goes with `edge-entry`.
          clanServices.networking.owners.edge = {
            routes = map (table: {inherit table;}) (lib.optionals isBackend tableList);
            rulePriorities = lib.optionals isBorder [1 100 1000];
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
              # Rendered only when another service filters forwarding (a
              # router on a border): the NixOS forward chain has a
              # policy of drop, so it accepts what the shared forward
              # table let pass between the uplink and the edge tunnels.
              # It is not the allowlist.
              extraForwardRules = lib.optionalString isBorder ''
                iifname "${settings.uplink}" oifname ${quoted eoNames} accept comment "edge: entry in"
                iifname ${quoted eoNames} oifname "${settings.uplink}" accept comment "edge: entry out"
              '';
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
                # The border's own IPv6 pods leave through the self link
                # with their public address (no masquerade, D174): the
                # VRF's table has no route back to them, the main one has.
                + lib.optionalString (isBorder && selfPair != null && publicPods6 != null) ''
                  iifname ${quoted ["eo-self" vrf]} ip6 saddr ${publicPods6} accept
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
          };
          clan._networkFacts.forwarding = lib.mkIf isBorder true;

          clanServices.guards = lib.mkMerge [
            # DP-F26: a backend's edge tunnel, and the self link's
            # backend end, take the entry addresses and their own
            # addresses only, ahead of Cilium: a packet sent into a tunnel
            # to a pod's own address never reaches the pod, labelled for
            # the outside or not. IPv6 link-local and multicast stay open
            # for the link. The kube guards put the filter on these links.
            {sourceFilter.admit = lib.listToAttrs (map (p: lib.nameValuePair p.ei (entryRanges ++ ["${p.backend4}/32" "${p.backend6}/128" "fe80::/10" "ff00::/8"])) backendPairs);}
            # the self link joins two ends inside this host: its border
            # end's addresses are own addresses that are at home there
            (lib.mkIf (selfPair != null) {sourceFilter.allow.${selfPair.ei} = ["${selfPair.border4}/32" "${selfPair.border6}/128"];})
            # The border end of an edge tunnel is at home on that tunnel
            # (BGP and BFD come from it), also where a site's own range
            # holds the tunnel pool and is a source no outside link may
            # carry (an `hcloud` network of 10.0.0.0/8).
            (lib.mkIf (siteBackend && tunnelsIn != []) {sourceFilter.allow = lib.listToAttrs (map (p: lib.nameValuePair p.ei ["${p.border4}/32" "${p.border6}/128"]) tunnelsIn);})
            (lib.mkIf isBorder {
              enable = true;
              tables = ["inet edge"];
              forwarding = {
                ipv4 = true;
                ipv6 = true;
              };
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
            })
          ];

          environment.systemPackages = lib.optional isBorder entryTool;

          systemd.services = lib.mkMerge [
            (lib.mkIf siteBackend {
              frr = {
                after = ["ifstate.service"];
                # DP-F18: FRR is always retried
                startLimitIntervalSec = lib.mkForce 0;
              };
              # A restart of FRR alone; on a fabric `fabric-drain` does it.
              # Not restarted by a deploy, whose stop would drain in the
              # middle of a switch (as fabric-drain.service).
              edge-drain = {
                description = "edge: move entry traffic to the other backends before FRR stops (DP-F22)";
                wantedBy = ["multi-user.target" "frr.service"];
                after = ["frr.service"];
                partOf = ["frr.service"];
                restartIfChanged = false;
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = "${pkgs.coreutils}/bin/true";
                  ExecStop = lib.getExe drain;
                  TimeoutStopSec = 15;
                };
              };
            })
            # At a planned shutdown the kubelet stops the pods, Cilium
            # among them, about a minute before systemd stops FRR, and
            # graceful restart keeps Cilium's routes that long: the
            # borders went on sending to pods that were gone. So the
            # drain starts with the shutdown itself (D234).
            (lib.mkIf isBackend {
              edge-drain-watch = {
                description = "edge: move entry traffic to the other backends when a shutdown begins (a delay inhibitor)";
                wantedBy = ["multi-user.target"];
                after = ["frr.service"];
                serviceConfig = {
                  ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=shutdown --mode=delay --who=edge-drain --why=drain ${lib.getExe drainWatch}";
                  Restart = "on-failure";
                  RestartSec = 5;
                };
              };
            })
            (lib.mkIf isBorder {
              # The VRF's `l3mdev` rule ahead of the `local` rule, and the
              # `local` rule at 100 (D174): the self link's session and
              # its traffic are looked up in the VRF's table, not
              # delivered over `lo` (specs/edge-ecmp.md §4 item 4). A
              # Cilium profile with the L7 proxy moves `local` to 100
              # itself; the native one leaves it at 0, and the VRF then
              # drops the self link's ARP answer and the masqueraded
              # packets of the border's own pods. The rule is added as the
              # kernel's own (protocol `kernel`): IfState leaves those
              # alone. IfState's rule schema has no `l3mdev` key.
              edge-l3mdev = {
                description = "edge: the VRF rule ahead of the local table, the local rule at 100";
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
                    ip "$family" rule show pref 100 | grep 'lookup local' >/dev/null || ip "$family" rule add pref 100 lookup local protocol kernel
                    ip "$family" rule del pref 0 lookup local 2>/dev/null || true
                  done
                '';
              };
            })
          ];
        })
      ];
    };
    # --- the entry kind `local` (specs/edge-ecmp.md §11, D172) ---
    # Nothing is built on the host: the uplink is a Cilium device, and
    # Cilium serves an entry address there for the pods of the node the
    # provider routes it to (`externalTrafficPolicy: Local`); the reply
    # leaves by the same link (the main table's default route). What
    # stays: the declaration of the entries (the export: the cluster's
    # public pool and `floating-ip` read it), the checks, and
    # `edge-entry`, which `floating-ip` calls and which has nothing to
    # announce here.
    localModule = {pkgs, ...}: let
      mixedKinds = builtins.filter (name: (borderSettings name).entryKind != entryKind) borders;
      noCluster = builtins.filter (name: clustersOf name == []) borders;
      unbuilt = builtins.filter (entry: entry.kind == "translated" || entry.allow != null) entries;
      entryTool = pkgs.writeShellApplication {
        name = "edge-entry";
        text = ''
          # hold | yield | stage | release | status <entry>: with the entry kind
          # `local` a border announces nothing. Who serves an entry is
          # the provider's routing alone, so every action succeeds and
          # changes nothing (`floating-ip` calls them as on an `ecmp`
          # border).
          action=''${1:-status}
          entry=''${2:-}
          case "$entry" in
            ${lib.concatMapStringsSep " | " (entry: entry.name) ownEntries}) ;;
            "")
              ${lib.concatMapStringsSep "\n    " (entry: ''"$0" status ${entry.name}'') ownEntries}
              exit 0
              ;;
            *)
              echo "edge-entry: '$entry' is no entry of this border" >&2
              exit 2
              ;;
          esac
          case "$action" in
            status) echo "$entry local" ;;
            hold) echo "$entry held" ;;
            stage) echo "$entry staged" ;;
            yield) echo "$entry yielding" ;;
            release) echo "$entry released" ;;
            *)
              echo "usage: edge-entry status|hold|yield|stage|release <entry>" >&2
              exit 2
              ;;
          esac
        '';
      };
    in {
      config = lib.mkIf primary {
        assertions = [
          {
            assertion = backends == [];
            message = "edge/${instanceName}: the entry kind 'local' has no role 'backend' (${lib.concatStringsSep ", " backends}): the border that holds an entry serves it with its own pods, and no tunnel is built (D172). Use the entry kind 'ecmp' to spread an entry over backends";
          }
          {
            assertion = mixedKinds == [];
            message = "edge/${instanceName}: 'entryKind' differs between the borders (${lib.concatStringsSep ", " mixedKinds} against '${entryKind}' on ${builtins.head borders}). One instance has one entry kind (D172): set it on the role";
          }
          {
            assertion = noCluster == [];
            message = "edge/${instanceName}: with the entry kind 'local' these borders are no member of a cluster: ${lib.concatStringsSep ", " noCluster}. Only the holder's own pods serve an entry";
          }
          {
            assertion = unbuilt == [];
            message = "edge/${instanceName}: the entry kind 'local' has no border table: 'allow' and the kind 'translated' are not built for it (${lib.concatMapStringsSep ", " (entry: entry.name) unbuilt})";
          }
          {
            assertion = lib.all (entry: entry.kind == "floating" || builtins.length entry.candidates == 1) entries;
            message = "edge/${instanceName}: a 'routed' entry belongs to one border (${lib.concatMapStringsSep ", " (entry: entry.name) (builtins.filter (entry: entry.kind != "floating" && builtins.length entry.candidates > 1) entries)}). Only a 'floating' entry moves";
          }
          {
            assertion = lib.all (entry: lib.all (border: (borderSettings border).entries.${entry.name} == (borderSettings (builtins.head entry.candidates)).entries.${entry.name}) entry.candidates) entries;
            message = "edge/${instanceName}: an entry is declared differently on two borders. Declare a shared entry on the role";
          }
          {
            # DP-K21: one owner per entry address
            assertion = cidr.anyOverlap entryRanges == [];
            message = "edge/${instanceName}: two entries overlap";
          }
          {
            assertion = lib.all (range: lib.all (inside: !(cidr.overlap range inside)) (lib.subtractLists (tunnelRanges ++ anchorRanges) insideRanges)) entryRanges;
            message = "edge/${instanceName}: an entry address lies inside a fabric, site, pod or Service range";
          }
        ];
        environment.systemPackages = lib.optional isBorder entryTool;
      };
    };
  in {
    exports = mkExports {
      edge = {
        schemaVersion = 1;
        border = isBorder;
        kind = entryKind;
        # the AS number Cilium dials at `::1` on a backend whose BGP
        # instance is the service's (a node of a site)
        backendAsn =
          if !local && ownsFrr machine.name
          then backendAsnOf machine.name
          else null;
        # who speaks BGP and BFD to this backend on its edge tunnels:
        # the border ends (a host policy names them, D173)
        sessionSources = lib.optionals (!local) (map (p: "${p.border4}/32") backendPairs);
        uplink =
          if isBorder
          then (borderSettings machine.name).uplink
          else null;
        # the provider's gateways on the uplink: floating-ip judges a
        # border unhealthy when its gateway's neighbour fails
        gateway4 =
          if isBorder
          then (borderSettings machine.name).gateway4
          else null;
        gateway6 =
          if isBorder
          then (borderSettings machine.name).gateway6
          else null;
        # the links Cilium serves entries on
        ciliumLinks = lib.optionals (isBackend && !local) (map (p: p.ei) backendPairs);
        entries = lib.listToAttrs (map (entry: {
            inherit (entry) name;
            value = {
              inherit (entry) addresses kind candidates;
              anchors = lib.optionals (!local) (lib.optional (entry.v4 != []) entry.anchor4 ++ lib.optional (entry.v6 != []) entry.anchor6);
            };
          })
          entries);
      };
    };

    nixosModule =
      if local
      then localModule
      else ecmpModule;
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
        # D77: a fabric origin is an inside source (DP-S6)
        "fabric_origin"
      ];
      # a role `entry` asks the tailnet for its tag and its grants
      out = ["edge" "tailnet"];
    };
  };

  roles.border = {
    description = "Holds entry addresses and spreads their connections over the backends";
    interface = borderInterface;
    perInstance = perInstanceFor "border";
  };
  # A cluster on the tailnet (specs/tailnet-services.md §6). Its nodes have
  # no role here: they find the entries by tag.
  roles.entry = {
    description = "Takes the public addresses of a cluster on the tailnet and spreads each connection over its nodes";
    interface.options = {
      cluster = mkOption {
        type = types.str;
        example = "prod";
        description = "The cluster's instance (`k3s`). The addresses are the blocks of its pools with `public = true`.";
      };
      uplink = mkOption {
        type = types.strMatching "[^[:space:]/:|]{1,15}";
        description = "The link the provider delivers the public addresses on.";
      };
    };
    perInstance = args: import ./entry.nix ({inherit clanLib lib;} // args);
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
