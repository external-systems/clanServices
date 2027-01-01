# A cluster's public addresses over the tailnet (specs/tailnet-services.md
# §6): an entry spreads each connection over the cluster's nodes, the
# client's address stays, and the reply leaves by the entry it came from.
#
# Three FRR configurations. The entry's names no node: it listens on the
# tailnet's range and takes only single addresses of the cluster's public
# pools. A node finds its entries by tag at run time. A machine that is
# both has one FRR that does both. Each is a template: public-entry.py
# writes `@ROUTER_ID@`, `@ASN@`, `@METRIC@` and the line `@ENTRIES@`.
#
# Entries have an AS number each (from the tailnet address), or two of
# them would refuse each other's routes. Nodes share one, and every Cilium
# of the cluster dials it, so an entry that is a node answers its own
# Cilium with the nodes' number (`local-as`).
#
# FRR's defaults are not written: a line FRR does not print again is taken
# out and put back on every reload. They are BFD at 3 times 300 ms and
# ECMP over up to 64 next hops.
{lib}: let
  isV6 = lib.hasInfix ":";
  # Fixed allocations: nothing needs another value, and every node of a
  # cluster has the same ones, in the inventory or not.
  constants = {
    # AS numbers: Cilium's is the cluster's own (lib/kube-cluster/bgp.nix)
    nodeAsn = 4209999001;
    # an entry's is this and the last 22 bits of its tailnet IPv4 address
    entryAsnBase = 4220000000;
    tailnet6 = "fd7a:115c:a1e0::/48";
    # The one multipoint tunnel device of a machine, and a node's
    # point-to-point devices for replies, one per entry
    tunnel = "pe0";
    replyLinks = map (number: "pr${toString number}") (lib.range 0 7);
    # The next hop of the entry's own pods, on the kernel's end of a veth
    # pair whose other end is a Cilium device
    selfHop = "fd00:5e1f::1";
    selfHopPeer = "fd00:5e1f::2";
    # What the entry's own pods leave with: Cilium masquerades to an
    # address of the link, and would take the tailnet's if it had none
    selfSource4 = "10.255.77.1";
    selfSource6 = "fd00:5e1f::3";
    selfLink = "peo";
    selfCiliumLink = "pei";
    # A next hop no route covers: what a node's Cilium announces is passed
    # on, never used by the node itself
    unusedHop = "fd7a:115c:a1e0::ffff";
    replyTable = 7200;
    selfReplyTable = 7300;
    keeperTable = 7400;
    keeperPref = 82;
  };
  c = constants;
  families = ["ipv4" "ipv6"];
  lists = prefix: pools: let
    render = family: keyword: length: values:
      if values == []
      then "${keyword} prefix-list ${prefix}${family} seq 5 deny any"
      else lib.concatStringsSep "\n" (lib.imap1 (i: pool: "${keyword} prefix-list ${prefix}${family} seq ${toString (i * 5)} permit ${pool} ge ${length} le ${length}") values);
  in ''
    ${render "4" "ip" "32" (builtins.filter (pool: !(isV6 pool)) pools)}
    ${render "6" "ipv6" "128" (builtins.filter isV6 pools)}'';
  # The timer: a changed metric that no `clear` follows is said within a
  # second and not five. Never 0, which turns that off (DP-F4).
  common = pools: ''
    allow-reserved-ranges
    bgp route-map delay-timer 1
    ${lists "PUBLIC" pools}
    ip prefix-list DEFAULT4 seq 5 permit 0.0.0.0/0
    ipv6 prefix-list DEFAULT6 seq 5 permit ::/0
    route-map NOTHING deny 10
    exit'';
  # A session over the tailnet or to the node's own Cilium
  session = name:
    lib.concatMapStringsSep "\n" (line: " neighbor ${name} ${line}") [
      "disable-connected-check"
      "timers 3 9"
      "timers connect 2"
      "capability extended-nexthop"
    ];
  # one entry of a route-map per family
  perFamily = name: list: action: ''
    route-map ${name} permit 10
     match ip address prefix-list ${list}4
    ${action}
    exit
    route-map ${name} permit 20
     match ipv6 address prefix-list ${list}6
    ${action}
    exit'';
  forFamilies = body:
    lib.concatMapStringsSep "\n" (family: ''
       address-family ${family} unicast
      ${body}
       exit-address-family'')
    families;
  # No route of a session may fill the table (DP-F5)
  limit = pools: toString (64 + 256 * lib.length pools);
  holder = ''
    route-map HOLDER permit 10
     set metric @METRIC@
    exit'';
  # What an entry says to the cluster's nodes, which it does not know
  listenNodes = ''
     neighbor NODES peer-group
     neighbor NODES remote-as external
    ${session "NODES"}
     neighbor NODES bfd
     bgp listen range ${c.tailnet6} peer-group NODES
     bgp listen limit 512'';
  toNodes = pools: ''
    neighbor NODES activate
    neighbor NODES route-map FROM-NODE in
    neighbor NODES route-map NOTHING out
    neighbor NODES maximum-prefix ${limit pools} restart 5
    neighbor NODES default-originate route-map HOLDER'';
in {
  inherit constants;

  tag = cluster: "tag:${cluster}-entry";
  # A packet to a public address travels in one IPv6 header more. The pods
  # stay 16 bytes below it, as on every link (`podMtu`, lib/kube-cluster).
  innerMtu = tailnetMtu: tailnetMtu - 40;
  # From the cluster's name, which every entry knows. Never 0: that is a
  # random one per machine.
  hashSeed = name: 1 + lib.fromHexString (lib.substring 0 7 (builtins.hashString "sha256" name));
  frrHeader = ''
    frr defaults datacenter
    log syslog
    service integrated-vtysh-config
  '';

  # What they may send each other, entries among themselves too: one may be
  # a node, and serves what arrives on another. `*` would not name the tunnel's
  # protocols (4 and 41).
  grants = {
    nodeTags,
    entryTag,
  }: let
    ip = ["4:*" "41:*" "tcp:179" "udp:3784" "icmp:*"];
  in [
    {
      src = nodeTags;
      dst = [entryTag];
      inherit ip;
    }
    {
      src = [entryTag];
      dst = nodeTags ++ [entryTag];
      inherit ip;
    }
  ];

  entryFrr = {pools}: ''
    no zebra nexthop kernel enable
    ${common pools}
    ${perFamily "FROM-NODE" "PUBLIC" ""}
    ${holder}
    router bgp @ASN@
     bgp router-id @ROUTER_ID@
     no bgp default ipv4-unicast
     bgp bestpath as-path multipath-relax
     bgp allow-martian-nexthop
    ${listenNodes}
    ${forFamilies (toNodes pools)}
    exit
  '';

  # An entry that is a node too. Its own pods are one next hop among the
  # nodes', so the length of the AS path does not count. It tells the other
  # entries of its own pods only, and of them always, also when another
  # path is its best (`addpath-tx-all-paths`).
  bothFrr = {
    pools,
    ciliumAsn,
  }: ''
    no zebra nexthop kernel enable
    ${common pools}
    bgp as-path access-list OWN seq 5 permit ^${toString ciliumAsn}$
    ${perFamily "FROM-NODE" "PUBLIC" ""}
    ${perFamily "OWN" "PUBLIC" " set ipv6 next-hop global ${c.selfHop}"}
    route-map FROM-ENTRY permit 10
     match ip address prefix-list DEFAULT4
     set table ${toString c.replyTable}
    exit
    route-map FROM-ENTRY permit 20
     match ipv6 address prefix-list DEFAULT6
     set table ${toString c.replyTable}
    exit
    route-map FROM-ENTRY permit 30
     match ip address prefix-list PUBLIC4
    exit
    route-map FROM-ENTRY permit 40
     match ipv6 address prefix-list PUBLIC6
    exit
    route-map TO-ENTRY permit 10
     match as-path OWN
     set ipv6 next-hop peer-address
    exit
    ${holder}
    router bgp @ASN@
     bgp router-id @ROUTER_ID@
     no bgp default ipv4-unicast
     bgp bestpath as-path ignore
     bgp bestpath as-path multipath-relax
     bgp allow-martian-nexthop
     bgp always-compare-med
    ${listenNodes}
     neighbor ENTRIES peer-group
     neighbor ENTRIES remote-as external
    ${session "ENTRIES"}
     neighbor ENTRIES bfd
    @ENTRIES@
     neighbor ::1 remote-as ${toString ciliumAsn}
     neighbor ::1 local-as ${toString c.nodeAsn} no-prepend replace-as
    ${session "::1"}
    ${forFamilies ''
      ${toNodes pools}
      neighbor ENTRIES activate
      neighbor ENTRIES route-map FROM-ENTRY in
      neighbor ENTRIES route-map TO-ENTRY out
      neighbor ENTRIES addpath-tx-all-paths
      neighbor ENTRIES maximum-prefix ${limit pools} restart 5
      neighbor ENTRIES default-originate route-map HOLDER
      neighbor ::1 activate
      neighbor ::1 route-map OWN in
      neighbor ::1 route-map NOTHING out
      neighbor ::1 maximum-prefix ${limit pools} restart 5''}
    exit
  '';

  nodeFrr = {
    pools,
    ciliumAsn,
  }: ''
    ${common pools}
    route-map FROM-CILIUM permit 10
     set ipv6 next-hop global ${c.unusedHop}
    exit
    ${perFamily "TO-ENTRY" "PUBLIC" " set ipv6 next-hop peer-address"}
    ${perFamily "FROM-ENTRY" "DEFAULT" " set table ${toString c.replyTable}"}
    ${perFamily "KERNEL" "DEFAULT" ""}
    router bgp ${toString c.nodeAsn}
     bgp router-id @ROUTER_ID@
     no bgp default ipv4-unicast
     bgp allow-martian-nexthop
     bgp always-compare-med
     neighbor ENTRIES peer-group
     neighbor ENTRIES remote-as external
    ${session "ENTRIES"}
     neighbor ENTRIES bfd
    @ENTRIES@
     neighbor ::1 remote-as ${toString ciliumAsn}
    ${session "::1"}
    ${forFamilies ''
      neighbor ENTRIES activate
      neighbor ENTRIES route-map FROM-ENTRY in
      neighbor ENTRIES route-map TO-ENTRY out
      neighbor ENTRIES maximum-prefix 4 restart 5
      neighbor ::1 activate
      neighbor ::1 route-map FROM-CILIUM in
      neighbor ::1 route-map NOTHING out
      neighbor ::1 maximum-prefix ${limit pools} restart 5
      maximum-paths 1
      table-map KERNEL''}
    exit
  '';
}
