# A cluster's public addresses over the tailnet (specs/tailnet-services.md
# §6): an entry spreads each connection over the cluster's nodes, the
# client's address stays, and the reply leaves by the entry it came from.
#
# Two FRR configurations. The entry's names no node: it listens on the
# tailnet's range and takes only single addresses of the cluster's public
# pools. A node finds its entries by tag at run time, so its configuration
# is a template (`@ROUTER_ID@`, a line `@ENTRIES@`), the same on every node.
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
    entryAsn = 4209999002;
    tailnet6 = "fd7a:115c:a1e0::/48";
    # The one multipoint tunnel device of a machine, and a node's
    # point-to-point devices for replies, one per entry
    tunnel = "pe0";
    replyLinks = map (number: "pr${toString number}") (lib.range 0 7);
    # The next hop of the entry's own pods, on the kernel's end of a veth
    # pair whose other end is a Cilium device
    selfHop = "fd00:5e1f::1";
    selfHopPeer = "fd00:5e1f::2";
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
  common = pools: ''
    allow-reserved-ranges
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
in {
  inherit constants;

  tag = cluster: "tag:${cluster}-entry";
  # A packet to a public address travels in one IPv6 header more. The pods
  # stay 16 bytes below it, as on every link (`podMtu`, lib/kube-cluster).
  innerMtu = tailnetMtu: tailnetMtu - 40;
  frrHeader = ''
    frr defaults datacenter
    log syslog
    service integrated-vtysh-config
  '';

  # What the two sides may send each other. `*` would not name the tunnel's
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
      dst = nodeTags;
      inherit ip;
    }
  ];

  entryFrr = {
    pools,
    routerId,
    # the cluster's Cilium AS number when the entry is a node of it, or null
    ciliumAsn,
    # lower wins: the entry that holds the addresses
    metric ? 10,
  }: let
    ownPods = ciliumAsn != null;
  in ''
    no zebra nexthop kernel enable
    ${common pools}
    ${perFamily "FROM-NODE" "PUBLIC" ""}
    ${lib.optionalString ownPods (perFamily "OWN" "PUBLIC" " set ipv6 next-hop global ${c.selfHop}\n set as-path prepend ${toString c.nodeAsn}")}
    route-map HOLDER permit 10
     set metric ${toString metric}
    exit
    router bgp ${toString c.entryAsn}
     bgp router-id ${routerId}
     no bgp default ipv4-unicast
     bgp bestpath as-path multipath-relax
     bgp allow-martian-nexthop
     neighbor NODES peer-group
     neighbor NODES remote-as ${toString c.nodeAsn}
    ${session "NODES"}
     neighbor NODES bfd
     bgp listen range ${c.tailnet6} peer-group NODES
     bgp listen limit 512
    ${lib.optionalString ownPods " neighbor ::1 remote-as ${toString ciliumAsn}\n${session "::1"}"}
    ${forFamilies ''
        neighbor NODES activate
        neighbor NODES route-map FROM-NODE in
        neighbor NODES route-map NOTHING out
        neighbor NODES maximum-prefix ${limit pools} restart 5
        neighbor NODES default-originate route-map HOLDER
      ${lib.optionalString ownPods (lib.concatMapStringsSep "\n" (line: "  neighbor ::1 ${line}") [
        "activate"
        "route-map OWN in"
        "route-map NOTHING out"
        "maximum-prefix ${limit pools} restart 5"
      ])}
    ''}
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
     neighbor ENTRIES remote-as ${toString c.entryAsn}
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
