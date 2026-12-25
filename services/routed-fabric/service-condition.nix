# R19 (DP-F21): the Service-CIDR aggregates a kube node originates
# follow its Cilium agent. The `unreachable` route of the contract
# satisfies FRR's import check whether or not Cilium runs, so the
# `network` line alone would keep an `admin` leaf sending ClusterIP
# traffic to a node whose agent is dead or not yet up. With conditional
# advertisement FRR announces the aggregates to a fabric peer only while
# a route learned from the Cilium session (`::1`: the node's pod blocks,
# its LoadBalancer addresses) is in the BGP table, checked every
# `timer` seconds.
#
# The routes of a restarting agent are kept stale for the graceful
# restart time (D80): its eBPF data path still serves ClusterIPs then,
# so the aggregates stay. They go when the agent is gone for longer, or
# has not announced anything since the node booted.
{lib}: let
  # FRR's shortest scan period (5 to 240 s)
  timer = 5;
in {
  inherit timer;

  render = {
    localAsn,
    # the fabric peers: { ipv4; ipv6; } per adjacency
    peers,
    # the Service CIDRs this node originates, both families
    services,
  }: let
    isV6 = lib.hasInfix ":";
    four = builtins.filter (cidr: !(isV6 cidr)) services;
    six = builtins.filter isV6 services;
    entries = command: name: cidrs: lib.imap1 (index: cidr: "${command} prefix-list ${name} seq ${toString (index * 5)} permit ${cidr}") cidrs;
    family = afi: advertiseMap: peer: ''
      address-family ${afi} unicast
        neighbor ${peer} advertise-map ${advertiseMap} exist-map rf_cilium_up
      exit-address-family
    '';
  in
    lib.optionalString (services != [] && peers != []) ''
      ${lib.concatStringsSep "\n" (entries "ip" "rf_svc4" four ++ entries "ipv6" "rf_svc6" six)}
      ${lib.optionalString (four != []) ''
        route-map rf_svc4 permit 10
         match ip address prefix-list rf_svc4
        exit
      ''}
      ${lib.optionalString (six != []) ''
        route-map rf_svc6 permit 10
         match ipv6 address prefix-list rf_svc6
        exit
      ''}
      route-map rf_cilium_up permit 10
       match peer ::1
      exit
      router bgp ${toString localAsn}
       bgp conditional-advertisement timer ${toString timer}
      ${lib.concatMapStrings (peer:
          lib.optionalString (four != []) (family "ipv4" "rf_svc4" peer.ipv4)
          + lib.optionalString (six != []) (family "ipv6" "rf_svc6" peer.ipv6))
        peers}
    '';
}
