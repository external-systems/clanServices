# SPEC.md D71: the Cilium `devices` beyond the
# transport's links, rendered from facts, never hand-set.
#
# Per member machine:
#   - the link that owns the machine's default route (netif N21,
#     `gatewayInMain`): pod traffic to the outside leaves there, and
#     Cilium masquerades only on a `devices` link. Without it a pod's
#     packets leave with the pod's address, and the answers come back
#     another way or not at all (specs/gateway.md §16.4, `router-kube`).
#     Never a VPN zone's link;
#   - the WAN link of a `router`: the same reason, for a router that is
#     a node (specs/gateway.md G25).
# Names come from the machines' netif and router exports, whatever
# the kernel calls a link. `devices` is one cluster-wide Helm value: it
# is the union over the members, as the transport's links already are.
# Cilium skips a named link that a node lacks (proven by the transport
# links, which differ per node).
#
# Never a VPN link: a netif link in a zone named in `vpnZones`, or a
# name that starts with a known VPN prefix, is refused.
{lib}: let
  cidr = import ./cidr.nix {inherit lib;};
  vpnPrefixes = ["tailscale" "wt" "nb-" "zt" "tun"];
  vpnZones = ["vpn" "tailnet"];

  exportsOf = clanLib: exports: service: machineName:
    builtins.attrValues (
      clanLib.selectExports (scope: scope.serviceName == service && scope.machineName == machineName) exports
    );

  # The uplinks of a member that is an edge border with the entry kind
  # `ecmp` (specs/edge-ecmp.md §4 item 1): never a Cilium device. With
  # the kind `local` the uplink is one (D172).
  edgeUplinksOf = clanLib: exports: machineName:
    lib.concatMap (value: lib.optional ((value.edge.uplink or null) != null && (value.edge.kind or "ecmp") == "ecmp") value.edge.uplink) (exportsOf clanLib exports "edge" machineName);

  # One member's extra devices, with where each came from.
  memberDevices = clanLib: exports: machineName: let
    routers = builtins.filter (value: (value.router.wanZone or null) != null) (exportsOf clanLib exports "router" machineName);
    netifLinks = lib.concatMap (value: builtins.attrValues (value.netif.links or {})) (
      exportsOf clanLib exports "netif" machineName
    );
    defaults = map (link: link.interface) (
      builtins.filter (link: (link.gatewayInMain or false) && (link.interface or null) != null && !(lib.elem (link.zone or null) vpnZones)) netifLinks
    );
    # Edge ECMP (specs/edge-ecmp.md §4): a backend's edge tunnels and a
    # border's self link are devices; a border's uplink never is.
    edges = exportsOf clanLib exports "edge" machineName;
    edgeUplinks = edgeUplinksOf clanLib exports machineName;
  in
    lib.concatMap (value: value.edge.ciliumLinks or []) edges
    ++ lib.subtractLists edgeUplinks (
      defaults
      # the WAN, and the links of the zones with `fabric = true`
      # (DP-K23): Cilium serves a LoadBalancer address only for traffic
      # that enters on one of its devices, so without them a guest of
      # such a zone reaches no VIP through a router that is a node
      ++ lib.concatMap (
        router:
          map (link: link.interface) (builtins.filter (link: ((link.zone or null) == router.router.wanZone || lib.elem (link.zone or null) (router.router.fabricZones or [])) && (link.interface or null) != null) netifLinks)
      )
      routers
    );

  vpnNames = clanLib: exports: machineName:
    map (link: link.interface) (
      builtins.filter (link: lib.elem (link.zone or null) vpnZones && (link.interface or null) != null) (
        lib.concatMap (value: builtins.attrValues (value.netif.links or {})) (exportsOf clanLib exports "netif" machineName)
      )
    );
  # The zone links of a member that is a `router` (specs/gateway.md
  # G25): the router's firewall judges them, never Cilium. Not the
  # zones with `fabric = true`: those are part of the fabric (DP-K23).
  zoneLinks = clanLib: exports: machineName: let
    zones = lib.concatMap (value: lib.subtractLists (value.router.fabricZones or []) (value.router.zones or [])) (exportsOf clanLib exports "router" machineName);
  in
    map (link: link.interface) (
      builtins.filter (link: lib.elem (link.zone or null) zones && (link.interface or null) != null) (
        lib.concatMap (value: builtins.attrValues (value.netif.links or {})) (exportsOf clanLib exports "netif" machineName)
      )
    );
in {
  inherit vpnPrefixes vpnZones;

  # A member's static underlay address inside Cilium's native-routing
  # range of its family (`network.nativeRoutingCIDRv4/v6`, R25): a list
  # of messages. Pods reach that network with their pod address (no
  # masquerade), and a host there that is no cluster member cannot
  # answer (specs/gateway.md §16.3).
  underlayViolations = {
    clanLib,
    exports,
    members,
    # [ "<v4 cidr>" "<v6 cidr>" ]
    nativeRoutingCidrs,
    # The ranges of an `hcloud` site whose senders the provider vouches
    # for (specs/site.md §6): a pod reaches an address inside them with
    # its own address on purpose, and the provider's route per node
    # brings the answer back. Empty on a fabric and on a `lan` site.
    insideRanges ? [],
  }: let
    isV6 = lib.hasInfix ":";
    vouched = address: lib.any (range: isV6 range == isV6 address && cidr.contains range address) insideRanges;
    inside = address:
      lib.optionals (!vouched address) (builtins.filter (range: isV6 range == isV6 address && cidr.overlap range address) nativeRoutingCidrs);
  in
    lib.concatMap (
      member:
        lib.concatMap (
          link:
            lib.concatMap (address:
              map (range: "the address ${address} of '${member}' (link ${link.interface or "?"}) is inside ${range}, the range Cilium never masquerades (network.nativeRoutingCIDRv${
                if isV6 range
                then "6"
                else "4"
              }): pods would reach that network with their pod address. Use another range for the underlay, or move the native range") (inside address)) (link.addresses or [])
        ) (lib.concatMap (value: builtins.attrValues (value.netif.links or {})) (exportsOf clanLib exports "netif" member))
    )
    members;

  # Names in `devices` that are a zone link of a member that is a
  # router: a list of messages. `devices` is one list of names for the
  # whole cluster, so another member's uplink of the same name would
  # attach Cilium to the router's zone link, and Cilium would pass that
  # zone's traffic by the router's firewall.
  routerViolations = {
    clanLib,
    exports,
    members,
    devices,
  }:
    lib.concatMap (
      member:
        map (name: "'${name}' is a zone link of the router '${member}' and also a Cilium device (another member's uplink has that name): Cilium would pass the zone's traffic by the router's firewall. Give one of the two links another name (specs/gateway.md G25)") (
          builtins.filter (name: lib.elem name devices) (zoneLinks clanLib exports member)
        )
    )
    members;

  # Names in `devices` that are the uplink of a member that is an edge
  # border: a list of messages. Cilium on a border's uplink would serve
  # an entry there, on the one machine, and the border would spread
  # nothing (specs/edge-ecmp.md §4 item 1).
  edgeViolations = {
    clanLib,
    exports,
    members,
    devices,
    # { <member> = [ <transport link> ]; }: on a site a transport link
    # (the public one of an `hcloud` node) is a border's uplink, and
    # `edgeUplinks` takes its name out of `devices` for every member
    transportLinks ? {},
  }:
    lib.concatMap (
      member:
        map (name: "'${name}' is the uplink of the edge border '${member}' and also a Cilium device (another member's default-route link has that name). Give the border's uplink a name of its own (netif 'match.mac')") (
          builtins.filter (name: lib.elem name devices) (edgeUplinksOf clanLib exports member)
        )
    )
    members
    ++ lib.concatMap (
      member: let
        uplinks = lib.unique (lib.concatMap (edgeUplinksOf clanLib exports) members);
      in
        map (name: "'${name}' is a transport link of '${member}', which is no edge border, and the uplink of an edge border of the cluster: it is no Cilium device on any member, so '${member}' would lose it. Make '${member}' a border too, or give the borders' uplink a name of its own (netif 'match.mac')") (
          builtins.filter (name: lib.elem name uplinks && !(lib.elem name (edgeUplinksOf clanLib exports member))) (transportLinks.${member} or [])
        )
    )
    members;

  # The uplinks of the members that are edge borders with the entry
  # kind `ecmp`: a sorted, unique list of names. On a site they are
  # transport links, and the cluster takes them out of `devices`.
  edgeUplinks = {
    clanLib,
    exports,
    members,
  }:
    lib.sort builtins.lessThan (lib.unique (lib.concatMap (edgeUplinksOf clanLib exports) members));

  # Edge backends whose BGP instance is the `edge` service's (a node of
  # a site): { <member> = <AS number>; }. The member's Cilium dials it.
  edgeAsns = {
    clanLib,
    exports,
    members,
  }:
    lib.listToAttrs (lib.concatMap (
        member:
          map (value: lib.nameValuePair member value.edge.backendAsn) (
            lib.take 1 (builtins.filter (value: (value.edge.backendAsn or null) != null) (exportsOf clanLib exports "edge" member))
          )
      )
      members);

  # Who speaks BGP and BFD to a member on its edge tunnels: a list of
  # addresses.
  edgeSessionSources = {
    clanLib,
    exports,
    machineName,
  }:
    lib.unique (lib.concatMap (value: value.edge.sessionSources or []) (exportsOf clanLib exports "edge" machineName));

  # The links by which a member's pods leave to the outside; empty when no
  # export names one.
  uplinks = {
    clanLib,
    exports,
    machineName,
  }:
    lib.unique (memberDevices clanLib exports machineName);

  # The extra devices of the cluster: a sorted, unique list of names.
  extra = {
    clanLib,
    exports,
    members,
  }:
    lib.sort builtins.lessThan (lib.unique (lib.concatMap (memberDevices clanLib exports) members));

  # Names in `devices` that are VPN links: a list of messages.
  vpnViolations = {
    clanLib,
    exports,
    members,
    devices,
  }: let
    vpn = lib.unique (lib.concatMap (vpnNames clanLib exports) members);
  in
    map (name: "'${name}' is a VPN link (D71: never in Cilium devices)") (
      builtins.filter (name: lib.elem name vpn || lib.any (prefix: lib.hasPrefix prefix name) vpnPrefixes) devices
    );
}
