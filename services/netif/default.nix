{ifstateOverlay}: {
  clanLib,
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  ip = import ../../lib/ip.nix {inherit lib;};
  baseline = import ../../lib/sysctl-baseline.nix;
  cidrLib = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  # Is a bare address inside one of the static CIDRs of its family?
  insideStatic = address: statics:
    lib.any (static:
      cidrLib.contains static "${address}/${
        if isV6 address
        then "128"
        else "32"
      }")
    statics;

  # ---------------------------------------------------------------------
  # Link resolution (D50/D53): derive kind + interface names and the
  # effective per-link values (site/segment defaults merged with per-link
  # overrides). Shared by the perInstance renderer, the exports, and the
  # perMachine cross-instance assertions so all three cannot drift.
  # ---------------------------------------------------------------------

  linkIndicators = link: {
    vlan = link.vlan.id != null;
    bond = link.bond.members != [] || link.bond.mode != null;
    bridge = link.bridge.members != [];
  };

  resolveKind = link:
    if link.kind != null
    then link.kind
    else let
      ind = linkIndicators link;
    in
      if ind.vlan
      then "vlan"
      else if ind.bond
      then "bond"
      else if ind.bridge
      then "bridge"
      else "physical";

  # A physical link consumed as a bond/bridge member must carry no
  # addressing of its own: the bond/bridge owns the datapath.
  hasAddressing = link:
    link.static.ipv4
    != []
    || link.static.ipv6 != []
    || link.dhcp.ipv4 != null
    || link.dhcp.ipv6 != null
    || link.gateway.ipv4 != null
    || link.gateway.ipv6 != null
    || link.routes != []
    || link.nameservers != [];

  # Resolve every link of one machine in one instance. `site` is the
  # machine's merged top-level settings (the segment defaults).
  resolveLinks = site: links: let
    kinds = lib.mapAttrs (_: resolveKind) links;
    # Every bond/bridge member claim in this instance.
    memberClaims = lib.concatLists (
      lib.mapAttrsToList (
        logical: link: let
          kind = kinds.${logical};
        in
          lib.optionals (kind == "bond" || kind == "bridge") (
            map (member: {
              inherit member logical;
            }) (link.bond.members ++ link.bridge.members)
          )
      )
      links
    );
    resolveInterface = logical: link: let
      kind = kinds.${logical};
    in
      if link.interface != null
      then link.interface
      else if kind == "vlan"
      then let
        parent = link.vlan.parent;
      in
        if parent == null || !(links ? ${parent}) || kinds.${parent} == "vlan"
        then
          # Unresolvable parents are reported by the assertions below;
          # keep evaluation going so the failure is a clean assertion.
          "${logical}-unresolved"
        else "${resolveInterface parent links.${parent}}.${toString link.vlan.id}"
      else
        # bond/bridge derive their netdev name from the logical link
        # name; physical links must set 'interface' (asserted below).
        logical;
  in
    lib.mapAttrs (
      logical: link: let
        kind = kinds.${logical};
        claims = lib.filter (claim: claim.member == logical) memberClaims;
        # A bond or bridge member inherits no addressing from the segment
        # defaults: the bond or bridge above it carries the gateway, DHCP
        # and DNS (round G11; its own are rejected below).
        inherited = value:
          if claims == []
          then value
          else null;
      in {
        inherit logical kind;
        interface = resolveInterface logical link;
        memberOf =
          if claims == []
          then null
          else (builtins.head claims).logical;
        members =
          if kind == "bond" || kind == "bridge"
          then link.bond.members ++ link.bridge.members
          else [];
        mtu =
          if link.mtu != null
          then link.mtu
          else site.mtu;
        dhcp4 =
          if link.dhcp.ipv4 != null
          then link.dhcp.ipv4
          else inherited site.dhcp.ipv4 == true;
        dhcp6 =
          if link.dhcp.ipv6 != null
          then link.dhcp.ipv6
          else inherited site.dhcp.ipv6 == true;
        static4 = link.static.ipv4;
        static6 = link.static.ipv6;
        gateway4 =
          if link.gateway.ipv4 != null
          then link.gateway.ipv4
          else inherited site.gateway.ipv4;
        gateway6 =
          if link.gateway.ipv6 != null
          then link.gateway.ipv6
          else inherited site.gateway.ipv6;
        inherit (link.gateway) onLink;
        nameservers =
          if link.nameservers != []
          then link.nameservers
          else lib.optionals (claims == []) site.nameservers;
        inherit (link) zone pathMtu;
        guestPorts = link.bridge.guestPorts;
        # N23: an explicit MAC wins; a bridge over exactly one physical
        # member found by 'match.mac' takes that MAC; otherwise IfState's.
        mac = let
          members = link.bond.members ++ link.bridge.members;
          only =
            if lib.length members == 1
            then links.${builtins.head members} or null
            else null;
        in
          if link.mac != null
          then link.mac
          else if kind == "bridge" && only != null && kinds.${builtins.head members} == "physical"
          then only.match.mac
          else null;
        matchPath = link.match.path;
        matchMac = link.match.mac;
        inherit
          (link)
          routes
          ra
          endpoint
          ;
        policy = link.routingPolicy;
        default4 =
          if link.defaultRoute.ipv4 != null
          then link.defaultRoute.ipv4
          else site.defaultRoute.ipv4;
        default6 =
          if link.defaultRoute.ipv6 != null
          then link.defaultRoute.ipv6
          else site.defaultRoute.ipv6;
        inherit (link.dhcp) prefixDelegation classlessRoutes subnetRoute;
        dhcpDns = link.dhcp.dns;
        guardRole =
          if link.guardRole != null
          then link.guardRole
          else "watched";
      }
    )
    links;

  # Default-route ownership per address family (N21): the link may own
  # the main-table default ('defaultRoute') and has a source for one. The
  # sources are a static gateway outside a policy table, a DHCPv4 lease,
  # and a router advertisement. A bond or bridge member carries no
  # addressing, so it is never a source.
  v4Default = r:
    r.memberOf == null && r.default4 && (r.dhcp4 || (r.gateway4 != null && r.policy.table == null));
  # An advertised default counts only where the link takes one: `ra`
  # and no static IPv6 gateway (N48). A static IPv6 gateway on a DHCPv6
  # link without static addresses is not rendered (gatewayRoutes).
  v6Default = r:
    r.memberOf
    == null
    && r.default6
    && ((r.gateway6 != null && (!r.dhcp6 || r.static6 != []) && r.policy.table == null) || (r.ra && r.gateway6 == null));

  # IPv4/IPv6 split helpers for export facts and endpoint selection.
  # Exported endpoints are bare host addresses: static inventory values
  # carry prefix lengths that must be stripped before dialing.
  isV6 = addr: lib.hasInfix ":" addr;
  stripPrefix = addr: builtins.head (lib.splitString "/" addr);
  mapOrNull = f: x:
    if x == null
    then null
    else f x;
  firstV4 = addrs: mapOrNull stripPrefix (lib.findFirst (addr: !isV6 addr) null addrs);
  firstV6 = addrs: mapOrNull stripPrefix (lib.findFirst isV6 null addrs);

  # Endpoint discovery (D47/D51): explicit endpoint wins, then ordered
  # peer exports (endpointSources), like routed-fabric.
  resolveHostValue = hostItem:
    hostItem.plain or (
      if hostItem ? var
      then clanLib.getPublicValue (hostItem.var // {default = "";})
      else throw "netif: unknown peer host value: ${builtins.toJSON hostItem}"
    );

  resolveEndpoint = {
    exports,
    sources,
    machineName,
  }: let
    hostsForSource = source: let
      matches = lib.attrValues (
        clanLib.selectExports (
          scope:
            scope.serviceName
            == source.service
            && scope.instanceName == source.instance
            && scope.machineName == machineName
        )
        exports
      );
    in
      lib.concatMap (value: value.peer.hosts or []) matches;
    values = lib.filter (value: value != "" && value != null) (
      map (host: lib.trim (resolveHostValue host)) (lib.concatMap hostsForSource sources)
    );
  in
    if values == []
    then null
    else builtins.head values;

  linkOptions = {
    interface = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Physical interface name. Required for physical links; derived
        for VLAN children ('<parent>.<id>') and bond/bridge netdevs
        (the logical link name) when null.
      '';
      example = "enp1s0f0np0";
    };
    match.mac = mkOption {
      type = types.nullOr (types.strMatching "([0-9a-f]{2}:){5}[0-9a-f]{2}");
      default = null;
      description = ''
        Find a physical NIC by its permanent MAC address (lower-case,
        colon-separated) instead of its kernel name. IfState renames
        the NIC to the logical link name, which must then be at most 15
        characters. Set exactly one of 'interface', 'match.mac' and
        'match.path'.
      '';
      example = "52:54:00:12:01:02";
    };
    match.path = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9:._-]+");
      default = null;
      description = ''
        Find a physical NIC by its udev path ('ID_PATH', see
        'udevadm info /sys/class/net/<name>'), for a cloud NIC whose MAC
        is unknown before the machine exists but whose slot is stable.
        netif renders a udev '.link' file that renames the NIC to the
        logical link name (at most 15 characters) before IfState runs
        (specs/netif.md N26). Prefer 'match.mac' where the provider
        fixes the MAC.
      '';
      example = "pci-0000:00:03.0";
    };
    pathMtu = mkOption {
      type = types.nullOr (types.ints.between 1280 65535);
      default = null;
      description = ''
        The smallest MTU on the path to the machine's peers through
        this link, when it is below the link MTU (GCP 1460, PPPoE
        1492). netif does not set it on the link; it publishes it, and
        routed-fabric sizes its tunnels from it (specs/netif.md N17).
      '';
      example = 1460;
    };
    extraSettings = mkOption {
      type = types.attrsOf types.anything;
      default = {};
      description = ''
        IfState interface settings merged into this link's rendered
        interface (checked passthrough). IfState's schema validates them
        at build time; setting a key netif already renders for the link
        is an eval error.
      '';
      example = {
        ethtool.features.rx-checksum = false;
      };
    };
    kind = mkOption {
      type = types.nullOr (
        types.enum [
          "physical"
          "vlan"
          "bond"
          "bridge"
        ]
      );
      default = null;
      description = ''
        Link kind. Null derives it: 'vlan.id' set → VLAN,
        'bond.members'/'bond.mode' set → bond, 'bridge.members' set →
        bridge, otherwise physical. Set it explicitly to declare an
        empty bridge (provider-MAC plumbing).
      '';
    };
    vlan = {
      id = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "802.1Q VLAN id (set together with 'vlan.parent').";
      };
      parent = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Logical name of the parent link in this instance (a physical,
          bond, or bridge link). IfState attaches the VLAN child to that
          parent's resolved Linux interface.
        '';
      };
    };
    bond = {
      mode = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Bond mode (IfState bond_mode); defaults to 802.3ad when the
          link is a bond. Setting a mode without members is an error.
        '';
        example = "active-backup";
      };
      members = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Logical names of physical links that are this bond's members.
          Member links must carry no addressing of their own.
        '';
      };
    };
    bridge = {
      members = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Logical names of the links that are this bridge's members:
          physical, VLAN or bond links of the same instance (a bridge
          over a VLAN is what a Hetzner vSwitch needs). Members may be
          empty when interfaces attach at runtime.
        '';
      };
      guestPorts = mkOption {
        type = types.bool;
        default = false;
        description = ''
          This bridge's undeclared ports belong to a hypervisor
          (KubeVirt, Incus, libvirt). netif never deletes, downs or
          detaches them: before every apply it names the ports it
          finds on the bridge to IfState, and after the apply it checks
          that each is still attached (specs/netif.md N23, N37).
        '';
      };
    };
    mac = mkOption {
      type = types.nullOr (types.strMatching "([0-9a-f]{2}:){5}[0-9a-f]{2}");
      default = null;
      description = ''
        MAC address the link presents (lower-case, colon-separated).

        On a physical link it replaces the NIC's own MAC on the wire,
        for a WAN port that stands in for an ISP's gateway
        (specs/netif.md N43). 'match.mac' still names the NIC's
        permanent MAC; the two differ. A VLAN above the link does not
        inherit it: set 'mac' there too.

        On a bridge, bond or VLAN it is that link's MAC. Without it a
        bridge with exactly one physical member declared by 'match.mac'
        takes that member's MAC, so a provider that filters by MAC keeps
        accepting the host's traffic; any other bridge keeps IfState's
        generated MAC (specs/netif.md N23).
      '';
      example = "52:54:00:12:02:01";
    };
    static = {
      ipv4 = mkOption {
        type = types.listOf ip.types.ipv4Cidr;
        default = [];
        description = "Static IPv4 addresses with prefix length ('192.0.2.10/24').";
      };
      ipv6 = mkOption {
        type = types.listOf ip.types.ipv6Cidr;
        default = [];
        description = "Static IPv6 addresses with prefix length ('2001:db8::10/64').";
      };
    };
    dhcp = {
      ipv4 = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          DHCPv4 on this link (dynamic address, default route, and DNS
          from the lease). Null inherits the segment default.
        '';
      };
      ipv6 = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "DHCPv6 on this link. Null inherits the segment default.";
      };
      subnetRoute = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Keep the on-link route of the subnet a DHCPv4 lease names. Off
          by default: the mask is the server's word, and a wide mask
          (a /8) pulls every address in it onto this link. Without it
          the link keeps host routes to the lease's server and router
          only, and other hosts of the subnet are reached through the
          router or a declared 'routes' entry. A link on a LAN whose
          hosts must be reached directly opts in (DP-N7).
        '';
      };
      classlessRoutes = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Install the routes a DHCPv4 lease carries (options 33, 121 and
          249). Off by default: such a route can be more specific than a
          route of another link, so this link's DHCP server could pull
          that traffic to itself. A link whose provider hands out its
          routes this way opts in; otherwise declare them in 'routes'
          (specs/netif.md N50).
        '';
      };
      dns = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Use the DNS servers and search domains of this link's DHCP
          leases. Null means: only when the link owns a default route
          (specs/netif.md N50). A link without one would otherwise let
          its DHCP server answer names for the whole machine.
        '';
      };
      prefixDelegation = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Ask the DHCPv6 server on this link for a delegated prefix
            (needs 'dhcp.ipv6'). The prefix exists only at runtime;
            netif never writes it into the configuration.
          '';
        };
        hint = mkOption {
          type = types.ints.between 48 64;
          default = 56;
          description = "Requested length of the delegated prefix.";
        };
        assign = mkOption {
          type = types.listOf (
            types.submodule {
              options = {
                instance = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "netif instance of the target link; null means this instance.";
                };
                link = mkOption {
                  type = types.str;
                  description = "Logical name of the link that gets a subnet of the delegated prefix.";
                };
                subnet = mkOption {
                  type = types.ints.unsigned;
                  description = "Subnet id inside the delegated prefix.";
                };
                length = mkOption {
                  type = types.ints.between 48 64;
                  default = 64;
                  description = "Prefix length assigned to the target link.";
                };
              };
            }
          );
          default = [];
          description = "Links of this machine that each get one subnet of the delegated prefix.";
        };
      };
    };
    guardRole = mkOption {
      type = types.nullOr (types.enum ["required" "watched" "exempt"]);
      default = null;
      description = ''
        What the lockout guard asks of this link (specs/netif.md N51,
        DP-N1, DP-N2). Null means `watched`.

        - `required`: the machine needs this link. Its addresses, gateway,
          default route and lease are proven on their own in every
          network change, whatever else works.
        - `watched`: before and after. A path of this link that answered
          before a change, or that is new, must answer after it. A path
          that was already down is not judged.
        - `exempt`: a link that comes and goes (a dock, a second uplink
          you unplug). The guard asks nothing of it, and
          'network-online.target' does not wait for its DHCP address.

        The link the machine is deployed over is always proven on its own
        and cannot be `exempt`.
      '';
    };
    ra = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Accept IPv6 router advertisements on this link: prefixes and
        SLAAC addresses, and a default router when the link may own the
        IPv6 default and has no static IPv6 gateway. Never a
        route-information route, an MTU or a hop limit below 64. Off by
        default: any host on the link can send one, and on a link with
        'ra = true' any on-link host can become the default router
        (specs/netif.md N48).
      '';
    };
    defaultRoute = {
      ipv4 = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Whether this link may install a main-table IPv4 default route,
          from a static gateway or a DHCPv4 lease. With false the lease,
          its address and its classless routes stay, and the router
          option is dropped (dhcpcd 'nogateway'); a static gateway is
          still used by the link's routes and policy table. Null inherits
          the segment default (true). One link per machine may own the
          default (specs/netif.md N21).
        '';
      };
      ipv6 = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Whether this link may install a main-table IPv6 default route,
          from a static gateway or a router advertisement. With false,
          advertisements still give prefixes and addresses, and no
          default router ('accept_ra_defrtr = 0'). Null inherits the
          segment default (true). Every link with 'ra = true' is a source
          of a default, so on a machine with several links all but one
          set this to false, or 'ra = false' (specs/netif.md N21).
        '';
      };
    };
    gateway = {
      ipv4 = mkOption {
        type = types.nullOr ip.types.ipv4;
        default = null;
        description = ''
          IPv4 default gateway for this link's segment (also rendered as
          an on-link gateway route with 'gateway.onLink'). Null inherits
          the segment default.
        '';
      };
      ipv6 = mkOption {
        type = types.nullOr ip.types.ipv6;
        default = null;
        description = ''
          IPv6 default gateway for this link's segment (often a
          link-local address). Null inherits the segment default.
        '';
      };
      onLink = mkOption {
        type = types.bool;
        default = false;
        description = ''
          The gateway is not on any connected subnet of this link
          (rendered with onlink = true, e.g. a /32 on an L3-only
          segment).
        '';
      };
    };
    mtu = mkOption {
      type = types.nullOr (types.ints.between 68 65535);
      default = null;
      description = "Per-link MTU; null inherits the segment default.";
    };
    nameservers = mkOption {
      type = types.listOf ip.types.address;
      default = [];
      description = ''
        DNS servers for this link, set on the link in systemd-resolved
        by 'netif-dns.service'. When empty, the segment default
        'nameservers' apply. DHCP leases add their own servers.
      '';
    };
    routes = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            destination = mkOption {
              type = ip.types.cidr;
              description = "Route destination CIDR.";
              example = "10.20.0.0/24";
            };
            gateway = mkOption {
              type = types.nullOr ip.types.address;
              default = null;
              description = "Route gateway (null for a directly connected route).";
            };
            onLink = mkOption {
              type = types.bool;
              default = false;
              description = "Render the route gateway with onlink = true.";
            };
          };
        }
      );
      default = [];
      description = "Static routes on this link, always in the main table (a 'routingPolicy.table' takes the link's default gateway only). A gateway must lie in a static subnet of the link unless the route sets 'onLink'.";
    };
    routingPolicy = {
      table = mkOption {
        type = types.nullOr types.ints.u32;
        default = null;
        description = ''
          Underlay policy-routing table for this link (netif owns underlay
          policy routing; routed-fabric owns fabric policy, D53). Null =
          no policy routing; gateways land in the main table. Kernel and
          Cilium tables {0,200,201,253,254,255,2004,2005} are reserved.
        '';
        example = 300;
      };
      from = mkOption {
        type = types.listOf ip.types.cidr;
        default = [];
        description = "Source CIDRs selecting 'routingPolicy.table' ('ip rule from <cidr> lookup <table>').";
      };
      to = mkOption {
        type = types.listOf ip.types.cidr;
        default = [];
        description = "Destination CIDRs selecting 'routingPolicy.table' (rendered at priority + 50).";
      };
      priority = mkOption {
        type = types.int;
        default = 100;
        description = "ip-rule priority for 'routingPolicy.from' rules.";
      };
    };
    zone = mkOption {
      type = types.nullOr (types.strMatching "[a-z][a-z0-9-]*");
      default = null;
      example = "wan";
      description = ''
        A label for consumers such as a router module ('wan', 'lan',
        'mgmt'). netif gives it no meaning; it publishes it with the
        link's resolved interface name in
        'clanServices.networking.links', 'clanServices.netif.zones',
        'clan.networkFacts' and the export (specs/netif.md N10).
      '';
    };
    endpoint = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Export this link's static addresses as peer hosts for fabric
        endpoint discovery (routed-fabric WireGuard endpoints). Requires
        static addressing.
      '';
    };
  };

  # Per-link sanity assertions. `resolved` is the output of resolveLinks
  # for this machine+instance; `links` the raw link settings.
  linkAssertions = instanceName: machineName: links: resolved: let
    memberClaims = lib.concatLists (
      lib.mapAttrsToList (
        logical: r:
          map (member: {
            inherit logical member;
          })
          r.members
      ) (lib.filterAttrs (_: r: r.members != []) resolved)
    );
    claimCounts =
      lib.foldl' (
        acc: claim: acc // {${claim.member} = (acc.${claim.member} or 0) + 1;}
      ) {}
      memberClaims;
    duplicatedMembers = lib.attrNames (lib.filterAttrs (_: count: count > 1) claimCounts);
  in
    lib.concatLists (
      lib.mapAttrsToList (
        logical: link: let
          r = resolved.${logical};
          ind = linkIndicators link;
          indicatorCount = lib.count lib.id (lib.attrValues ind);
          inherit (r) memberOf;
          parent =
            if r.kind == "vlan" && link.vlan.parent != null && links ? ${link.vlan.parent}
            then resolved.${link.vlan.parent}
            else null;
        in [
          {
            assertion = indicatorCount <= 1;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets more than one link kind indicator (vlan/bond/bridge); exactly one kind is allowed";
          }
          {
            assertion =
              link.kind
              == null
              || (link.kind == "vlan" && ind.vlan)
              || (link.kind == "bond" && (link.bond.members != [] || link.bond.mode != null))
              || link.kind == "bridge"
              || (link.kind == "physical" && indicatorCount == 0);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' has kind '${link.kind}' that does not match its configuration (vlan.id/bond.members/bridge.members indicators)";
          }
          {
            assertion =
              r.kind
              != "physical"
              || lib.count (x: x != null) [
                link.interface
                link.match.mac
                link.match.path
              ]
              == 1;
            message = "netif/${instanceName}: physical link '${logical}' of machine '${machineName}' must set exactly one of 'interface', 'match.mac' and 'match.path'";
          }
          {
            assertion = link.match.path == null || r.kind == "physical";
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'match.path' but is not a physical link; only a physical NIC has a udev path, so remove 'match.path' here (N26)";
          }
          {
            assertion = link.match.path == null || lib.stringLength logical <= 15;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' uses 'match.path', so its logical name becomes the interface name and must be at most 15 characters; rename the link (N26)";
          }
          {
            assertion = link.pathMtu == null || r.mtu == null || link.pathMtu <= r.mtu;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'pathMtu' ${toString link.pathMtu} above its MTU ${toString r.mtu}; the path cannot carry more than the link";
          }
          {
            assertion = link.match.mac == null || r.kind == "physical";
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'match.mac' but is not a physical link; only a physical NIC has a permanent MAC, so remove 'match.mac' here (N15)";
          }
          {
            assertion = link.match.mac == null || lib.stringLength logical <= 15;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' uses 'match.mac', so its logical name becomes the interface name and must be at most 15 characters; rename the link (N15)";
          }
          {
            assertion = r.kind != "vlan" || (link.vlan.id != null && link.vlan.id >= 0 && link.vlan.id <= 4094);
            message = "netif/${instanceName}: VLAN link '${logical}' of machine '${machineName}' must set 'vlan.id' between 0 and 4094";
          }
          {
            assertion =
              r.kind
              != "vlan"
              || (
                link.vlan.parent
                != null
                && links ? ${link.vlan.parent}
                && parent.kind != "vlan"
                && parent.memberOf == null
              );
            message = "netif/${instanceName}: VLAN link '${logical}' of machine '${machineName}' must name an existing physical, bond, or bridge 'vlan.parent' link in instance '${instanceName}'";
          }
          {
            assertion = r.kind != "bond" || r.members != [];
            message = "netif/${instanceName}: bond link '${logical}' of machine '${machineName}' must declare at least one 'bond.members' entry";
          }
          {
            assertion =
              r.kind
              != "bond"
              || lib.all (member: links ? ${member} && resolved.${member}.kind == "physical") r.members;
            message = "netif/${instanceName}: bond link '${logical}' of machine '${machineName}' references a 'bond.members' entry that is not a physical link declared in instance '${instanceName}'; declare each member as a physical link in this instance";
          }
          {
            assertion =
              r.kind
              != "bridge"
              || lib.all (member: links ? ${member} && resolved.${member}.kind != "bridge") r.members;
            message = "netif/${instanceName}: bridge link '${logical}' of machine '${machineName}' references a 'bridge.members' entry that is not a physical, VLAN or bond link declared in instance '${instanceName}'; declare each member in this instance, and never a bridge inside a bridge (N23)";
          }
          {
            assertion = !link.bridge.guestPorts || r.kind == "bridge";
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'bridge.guestPorts' but is not a bridge; set 'kind = \"bridge\"' or remove it (N23)";
          }
          {
            assertion = link.mac == null || r.kind != "physical" || memberOf == null;
            message = "netif/${instanceName}: physical link '${logical}' of machine '${machineName}' sets 'mac' but is a member of '${toString memberOf}'; a member takes the MAC of the bond or bridge above it, so set 'mac' there (N23, N43)";
          }
          {
            assertion = memberOf == null || !hasAddressing link;
            message = "netif/${instanceName}: member link '${logical}' of machine '${machineName}' is consumed by '${memberOf}' and must not set addresses, DHCP, gateways, routes, or nameservers; set them on '${memberOf}' instead";
          }
          # E4 (N48): a member takes no router advertisement.
          {
            assertion = memberOf == null || !link.ra;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' is a member of '${toString memberOf}' and sets 'ra = true'; a member carries no addressing. Set 'ra' on '${toString memberOf}' instead (N48)";
          }
          # E6 (N50): the DHCP opt-ins need DHCP.
          {
            assertion = !(r.classlessRoutes && !r.dhcp4);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'dhcp.classlessRoutes' without 'dhcp.ipv4'; only a DHCPv4 lease carries those routes (N50)";
          }
          {
            assertion = !(r.subnetRoute && !r.dhcp4);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'dhcp.subnetRoute' without 'dhcp.ipv4'; only a DHCPv4 lease names a subnet (DP-N7)";
          }
          {
            assertion = r.dhcpDns == null || r.dhcp4 || r.dhcp6;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'dhcp.dns' without DHCP on the link; it only decides about lease DNS. Remove it, or enable 'dhcp.ipv4' or 'dhcp.ipv6' (N50)";
          }
          # E1 (N49): the kernel refuses a gateway on no subnet of the link.
          {
            assertion = memberOf != null || r.gateway4 == null || r.dhcp4 || r.onLink || insideStatic r.gateway4 r.static4;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' has IPv4 gateway ${toString r.gateway4} outside its static subnets (${lib.concatStringsSep ", " r.static4}); the kernel refuses that route. Fix the gateway, or set 'gateway.onLink = true' for a /32 on an L3-only segment (N49)";
          }
          {
            assertion = memberOf != null || r.gateway6 == null || r.dhcp6 || r.onLink || lib.hasPrefix "fe80:" (lib.toLower r.gateway6) || insideStatic r.gateway6 r.static6;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' has IPv6 gateway ${toString r.gateway6} outside its static subnets (${lib.concatStringsSep ", " r.static6}); the kernel refuses that route. Fix the gateway, use its link-local address, or set 'gateway.onLink = true' (N49)";
          }
          # E2 (N49): the same for the gateway of each route.
          {
            assertion = let
              bad = route:
                route.gateway
                != null
                && !route.onLink
                && !r.onLink
                && (
                  if isV6 route.gateway
                  then !(r.dhcp6 || r.ra || lib.hasPrefix "fe80:" (lib.toLower route.gateway) || insideStatic route.gateway r.static6)
                  else !(r.dhcp4 || insideStatic route.gateway r.static4)
                );
            in
              memberOf != null || !(lib.any bad r.routes);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' has a route whose gateway is outside the link's static subnets; the kernel refuses that route. Fix the gateway, or set 'onLink = true' on the route (N49)";
          }
          # E11 (N49): a static IPv4 address that is its subnet's network or
          # broadcast address (prefix below 31) is a typo.
          {
            assertion = let
              edge = address: let
                prefix = lib.toInt (lib.last (lib.splitString "/" address));
                subnet = cidrLib.parse address;
                host = (cidrLib.parse "${stripPrefix address}/32").start;
              in
                prefix < 31 && (host == subnet.start || host == subnet.end);
            in
              !(lib.any edge r.static4);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' has a static IPv4 address that is the network or broadcast address of its subnet (${lib.concatStringsSep ", " r.static4}); pick a host address (N49)";
          }
          # E3 (N48): DHCPv6 carries no router, so a DHCPv6 link that may
          # own the IPv6 default needs a source for one.
          {
            assertion = !(memberOf == null && r.dhcp6 && r.default6 && !r.ra && r.gateway6 == null);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' uses DHCPv6 and may own the IPv6 default, but has no source for one: DHCPv6 carries no router. Set 'ra = true' on this link, or 'defaultRoute.ipv6 = false' (N48)";
          }
          {
            assertion = !(lib.elem logical duplicatedMembers);
            message = "netif/${instanceName}: machine '${machineName}' claims physical link '${logical}' as a bond/bridge member more than once (a member belongs to exactly one bond or bridge); remove it from all but one 'members' list";
          }
          {
            assertion = !r.dhcp4 || r.static4 == [];
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets both 'dhcp.ipv4' and static IPv4 addresses; exactly one addressing mode per family is allowed, so remove 'static.ipv4' or set 'dhcp.ipv4 = false'";
          }
          {
            assertion = !r.dhcp6 || r.static6 == [];
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets both 'dhcp.ipv6' and static IPv6 addresses; exactly one addressing mode per family is allowed, so remove 'static.ipv6' or set 'dhcp.ipv6 = false'";
          }
          {
            assertion = !r.prefixDelegation.enable || r.dhcp6;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' enables 'dhcp.prefixDelegation' without 'dhcp.ipv6 = true'; a prefix is delegated over DHCPv6 (N16)";
          }
          {
            assertion = r.prefixDelegation.enable || r.prefixDelegation.assign == [];
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'dhcp.prefixDelegation.assign' without 'dhcp.prefixDelegation.enable = true' (N16)";
          }
          {
            assertion = let
              ids = map (a: a.subnet) r.prefixDelegation.assign;
            in
              lib.length ids == lib.length (lib.unique ids);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' assigns one subnet id of its delegated prefix twice; subnet ids are unique per delegating link (N16)";
          }
          {
            assertion = lib.all (a: a.length >= r.prefixDelegation.hint && a.subnet < ip.pow2 (a.length - r.prefixDelegation.hint)) r.prefixDelegation.assign;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' assigns a subnet that does not fit in its delegated prefix: each 'subnet' must be below 2^(length - hint) (N16)";
          }
          {
            assertion = !r.endpoint || (r.static4 != [] || r.static6 != []);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'endpoint = true' without static addresses; fabric endpoint discovery requires at least one static IPv4 or IPv6 address";
          }
          {
            assertion =
              builtins.match "[A-Za-z0-9_.:-]+" r.interface != null && lib.stringLength r.interface <= 15;
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' resolves to interface name '${r.interface}', which is invalid or exceeds the 15-character kernel limit; set an explicit shorter 'interface'";
          }
          {
            assertion = r.policy.table == null || !(lib.elem r.policy.table ip.reservedPolicyTables);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' must not use reserved kernel/Cilium routingPolicy table ${toString r.policy.table} (reserved: 0,200,201,253,254,255,2004,2005)";
          }
          {
            assertion = r.policy.table == null || r.policy.from != [] || r.policy.to != [];
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' sets 'routingPolicy.table' without any 'routingPolicy.from' or 'routingPolicy.to' selector; add one, or remove the table so the gateway lands in the main table";
          }
          {
            assertion =
              r.policy.table
              == null
              || !lib.any (
                cidr:
                  lib.elem cidr [
                    "0.0.0.0/0"
                    "::/0"
                  ]
              ) (r.policy.from ++ r.policy.to);
            message = "netif/${instanceName}: link '${logical}' of machine '${machineName}' must not use default-route catch-alls (0.0.0.0/0, ::/0) in routingPolicy.from/to — the rule sits above main and matches every packet (blackhole, live-verified in the fleet lan service)";
          }
        ]
      )
      links
    );
in {
  _class = "clan.service";
  manifest = {
    name = "netif";
    description = "Inventory-owned core host networking: multi-link, multi-instance segments rendered with IfState";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["peer"];
      out = [
        "networking"
        "peer"
        "netif"
      ];
    };
  };

  # Instance-scope networking priority: the direct underlay is tried
  # before VPN overlays (clan-core internet uses 2000).
  exports =
    lib.mapAttrs' (instanceName: _: {
      name = clanLib.buildScopeKey {
        inherit instanceName;
        serviceName = config.manifest.name;
      };
      value.networking.priority = 1100;
    })
    config.instances;

  roles.default = {
    description = "Machine attached to this network segment (one or more physical, VLAN, bond, or bridge links)";
    interface = _: {
      options = {
        endpoint = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "edge.example.net";
          description = ''
            Explicit externally reachable address of this machine,
            exported first in 'peer.hosts' and as the 'netif' export's
            endpoint. Use when a DNS name or stable public address is
            preferred over link addresses.
          '';
        };
        endpointSources = mkOption {
          type = types.listOf (
            types.submodule {
              options = {
                service = mkOption {
                  type = types.str;
                  description = "The exporting service's manifest name.";
                };
                instance = mkOption {
                  type = types.str;
                  description = "The exporting service instance name.";
                };
              };
            }
          );
          default = [];
          example = [
            {
              service = "netif";
              instance = "uplink-a";
            }
          ];
          description = ''
            Ordered export sources whose 'peer.hosts' values provide
            this machine's endpoint (first match wins). Use netif peer
            exports for automatic fabric endpoint selection with
            explicit per-machine overrides.
          '';
        };
        modes = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["developer"];
          description = ''
            The machine's modes this instance is active in ('default'
            is the parent configuration; see the 'modes' service). Empty
            means every mode. In the other modes netif renders none of
            this instance's links; its exports, vars and facts stay
            (specs/netif.md N4).
          '';
        };
        targetHost = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Export this machine as its own clan deploy target
            (clan.core.networking.targetHost). The address resolves from
            the explicit 'endpoint', then 'endpointSources', then the
            first endpoint-enabled link's static address. At most one
            netif instance per machine should set this.
          '';
        };
        targetUser = mkOption {
          type = types.str;
          default = "root";
          description = ''
            SSH user prefixed to the exported deploy target. The fleet
            sets "deploy" when the deploy key is authorized only on the
            deploy user.
          '';
        };
        mtu = mkOption {
          type = types.nullOr (types.ints.between 68 65535);
          default = null;
          description = "Segment-default MTU applied to links that do not set 'mtu'.";
        };
        nameservers = mkOption {
          type = types.listOf ip.types.address;
          default = [];
          description = "Segment-default DNS servers applied to links that do not set 'nameservers'.";
        };
        dhcp = {
          ipv4 = mkOption {
            type = types.bool;
            default = false;
            description = "Segment default: acquire IPv4 addresses by DHCPv4.";
          };
          ipv6 = mkOption {
            type = types.bool;
            default = false;
            description = "Segment default: acquire IPv6 addresses by DHCPv6.";
          };
        };
        gateway = {
          ipv4 = mkOption {
            type = types.nullOr ip.types.ipv4;
            default = null;
            description = "Segment-default IPv4 gateway applied to links that do not set 'gateway.ipv4'.";
          };
          ipv6 = mkOption {
            type = types.nullOr ip.types.ipv6;
            default = null;
            description = "Segment-default IPv6 gateway applied to links that do not set 'gateway.ipv6'.";
          };
        };
        defaultRoute = {
          ipv4 = mkOption {
            type = types.bool;
            default = true;
            description = "Segment default for per-link 'defaultRoute.ipv4': false on a segment that never carries the host's IPv4 default route.";
          };
          ipv6 = mkOption {
            type = types.bool;
            default = true;
            description = "Segment default for per-link 'defaultRoute.ipv6': false on a segment that never carries the host's IPv6 default route.";
          };
        };
        links = mkOption {
          type = types.attrsOf (types.submodule {options = linkOptions;});
          default = {};
          description = ''
            Logical links of this machine in this segment. Attrset keys
            are unique per-machine logical names; physical links name
            their 'interface', VLAN children name a 'vlan.parent' link,
            and bonds/bridges name physical 'members'. A machine may
            join several netif instances (multi-NIC routers, public +
            private attachments, D53).
          '';
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      exports,
      mkExports,
      ...
    }: let
      resolved = resolveLinks settings settings.links;

      machineEndpoint =
        if settings.endpoint != null
        then settings.endpoint
        else
          resolveEndpoint {
            inherit exports;
            sources = settings.endpointSources;
            machineName = machine.name;
          };

      # Endpoint-enabled links contribute their static addresses for
      # fabric endpoint discovery (routed-fabric dials these).
      linkHosts = lib.concatLists (
        lib.mapAttrsToList (
          _: r:
            lib.optionals r.endpoint (
              lib.optional (firstV4 r.static4 != null) {plain = firstV4 r.static4;}
              ++ lib.optional (firstV6 r.static6 != null) {plain = firstV6 r.static6;}
            )
        )
        resolved
      );
      hosts = lib.unique (
        lib.optional (machineEndpoint != null) {plain = machineEndpoint;} ++ linkHosts
      );

      # Deploy-target resolution: explicit endpoint, then
      # endpointSources, then the first (alphabetical) endpoint-enabled
      # link's static address (IPv4 preferred).
      # The link the deploy address comes from, when netif knows it.
      deployLink =
        if machineEndpoint != null
        then null
        else lib.findFirst (_: true) null (lib.attrValues (lib.filterAttrs (_: r: r.endpoint) resolved));

      targetHostAddr =
        if machineEndpoint != null
        then machineEndpoint
        else let
          endpointLinks = lib.attrValues (lib.filterAttrs (_: r: r.endpoint) resolved);
          first = lib.findFirst (_: true) null endpointLinks;
        in
          if first == null
          then null
          else if firstV4 first.static4 != null
          then firstV4 first.static4
          else firstV6 first.static6;

      targetHostValue =
        if targetHostAddr == null
        then null
        else if isV6 targetHostAddr
        then "${settings.targetUser}@[${targetHostAddr}]"
        else "${settings.targetUser}@${targetHostAddr}";

      smallest = values:
        if values == []
        then null
        else builtins.foldl' lib.min (builtins.head values) values;
      minMtu = smallest (lib.filter (mtu: mtu != null) (lib.catAttrs "mtu" (lib.attrValues resolved)));
      minPathMtu = smallest (
        lib.filter (mtu: mtu != null) (lib.catAttrs "pathMtu" (lib.attrValues resolved))
      );
      # A DHCP link that carries the default and says nothing about its
      # MTU: transports would assume 1500, which is wrong on many clouds.
      unsizedDhcpDefaults = lib.attrNames (
        lib.filterAttrs (_: r: r.dhcp4 && v4Default r && r.mtu == null && r.pathMtu == null) resolved
      );

      # The interface netif renders for one link, before extraSettings.
      mkIfstateBase = forwarding: logical: r: let
        link = settings.links.${logical};
      in
        {
          addresses = r.static4 ++ r.static6;
          link =
            {
              inherit (r) kind;
              state = "up";
            }
            // lib.optionalAttrs (r.mtu != null) {inherit (r) mtu;}
            # N43: also on a physical link. 'match.mac' still finds the NIC
            # by its permanent MAC.
            // lib.optionalAttrs (r.mac != null) {address = r.mac;}
            // lib.optionalAttrs (r.memberOf != null) {
              master = resolved.${r.memberOf}.interface;
            }
            // lib.optionalAttrs (r.kind == "vlan") {
              link = resolved.${link.vlan.parent}.interface;
              vlan_id = link.vlan.id;
            }
            // lib.optionalAttrs (r.kind == "bond") {
              bond_mode =
                if link.bond.mode != null
                then link.bond.mode
                else "802.3ad";
              bond_miimon = 100;
            };
          # The baseline (N47, N48, N53): no redirects, no source
          # routes, ARP answers only for the link's own addresses, router
          # advertisements only where declared. IfState restores it on
          # every apply.
          sysctl.ipv4 = baseline.everyLink4 // baseline.arp4;
          sysctl.ipv6 =
            baseline.everyLink6
            // baseline.raOff6
            // {
              accept_ra =
                if r.ra
                then
                  if forwarding
                  then 2
                  else 1
                else 0;
              autoconf =
                if r.ra
                then 1
                else 0;
              accept_ra_pinfo =
                if r.ra
                then 1
                else 0;
              # A default router from an RA only on the link that may own
              # the IPv6 default and has no static IPv6 gateway (N21, N48).
              accept_ra_defrtr =
                if r.ra && r.default6 && r.gateway6 == null
                then 1
                else 0;
              # stable source addresses (S5)
              use_tempaddr = 0;
            };
        }
        // lib.optionalAttrs (link.match.mac != null) {
          identify.perm_address = link.match.mac;
        };

      mkIfstateInterfaces = forwarding:
        lib.mapAttrs' (
          logical: r:
            lib.nameValuePair r.interface (
              lib.recursiveUpdate (mkIfstateBase forwarding logical r) settings.links.${logical}.extraSettings
            )
        )
        resolved;

      # A path collides when it, or a prefix of it that is a leaf, is
      # already rendered.
      collides = base: path:
        lib.any (
          n: let
            prefix = lib.take n path;
          in
            lib.hasAttrByPath prefix base && (n == lib.length path || !builtins.isAttrs (lib.getAttrFromPath prefix base))
        ) (lib.range 1 (lib.length path));
      # Leaf paths of extraSettings that netif already renders.
      leafPaths = prefix: value:
        if builtins.isAttrs value && value != {}
        then lib.concatLists (lib.mapAttrsToList (key: leafPaths (prefix ++ [key])) value)
        else [prefix];
      extraSettingsCollisions = lib.concatLists (
        lib.mapAttrsToList (
          logical: r: let
            base = mkIfstateBase false logical r;
          in
            map (path: "${logical}: ${lib.concatStringsSep "." path}") (
              builtins.filter (collides base) (leafPaths [] settings.links.${logical}.extraSettings)
            )
        )
        resolved
      );

      # A main-table default carries netif's metric (N18); a default in
      # a policy table is alone there and needs none.
      mkIfstateRoutes = metric:
        lib.concatLists (
          lib.mapAttrsToList (
            _: r: let
              hasPolicy = r.policy.table != null;
              defaultVia = to: via:
                {
                  inherit to via;
                  dev = r.interface;
                }
                // (
                  if hasPolicy
                  then {table = r.policy.table;}
                  else {preference = metric;}
                )
                // lib.optionalAttrs r.onLink {onlink = true;};
              gatewayRoutes =
                lib.optional (!r.dhcp4 && r.gateway4 != null && (hasPolicy || r.default4)) (
                  defaultVia "0.0.0.0/0" r.gateway4
                )
                ++ lib.optional (r.gateway6 != null && (!r.dhcp6 || r.static6 != []) && (hasPolicy || r.default6)) (
                  defaultVia "::/0" r.gateway6
                );
              staticRoutes =
                map (
                  route:
                    {
                      to = route.destination;
                      dev = r.interface;
                    }
                    // lib.optionalAttrs (route.gateway != null) {via = route.gateway;}
                    // lib.optionalAttrs (route.gateway != null && (route.onLink || r.onLink)) {
                      onlink = true;
                    }
                )
                r.routes;
            in
              gatewayRoutes ++ staticRoutes
          )
          resolved
        );

      ifstateRules = lib.concatLists (
        lib.mapAttrsToList (
          _: r:
            lib.optionals (r.policy.table != null) (
              (lib.imap0 (i: cidr: {
                  from = cidr;
                  table = r.policy.table;
                  priority = r.policy.priority + i;
                })
                r.policy.from)
              ++ (lib.imap0 (i: cidr: {
                  to = cidr;
                  table = r.policy.table;
                  priority = r.policy.priority + 50 + i;
                })
                r.policy.to)
            )
        )
        resolved
      );

      exportedPrefixDelegation = r: {
        inherit (r.prefixDelegation) enable hint;
        assign =
          map (a: {
            instance =
              if a.instance == null
              then instanceName
              else a.instance;
            inherit (a) link subnet length;
          })
          r.prefixDelegation.assign;
        dynamic = true;
      };
    in {
      exports = mkExports {
        peer.user = settings.targetUser;
        peer.hosts = hosts;
        netif = {
          schemaVersion = 1;
          endpoint = machineEndpoint;
          mtu = minMtu;
          pathMtu = minPathMtu;
          links =
            lib.mapAttrs (_: r: {
              inherit
                (r)
                kind
                interface
                mtu
                pathMtu
                nameservers
                endpoint
                ra
                dhcp4
                dhcp6
                gateway4
                gateway6
                routes
                ;
              addresses = r.static4 ++ r.static6;
              gatewayInMain = v4Default r || v6Default r;
              defaultRoute = {
                ipv4 = v4Default r;
                ipv6 = v6Default r;
              };
              prefixDelegation = exportedPrefixDelegation r;
              inherit (r) zone;
            })
            resolved;
        };
      };

      nixosModule = {
        config,
        lib,
        ...
      }: let
        forwarding = config.clan.networkFacts.forwarding;
        ifstateInterfaces = mkIfstateInterfaces forwarding;
        ifstateRoutes = mkIfstateRoutes config.clanServices.netif.routeMetric;
        # Mode scoping (N4): rendered only in the instance's modes.
        inherit (config.clanServices.networking) mode;
        active = settings.modes == [] || lib.elem mode.name settings.modes;
        knownModes = ["default"] ++ builtins.attrNames config.clanServices.networking.modes;
        unknownModes = builtins.filter (name: !(lib.elem name knownModes)) settings.modes;
      in {
        imports = [
          ../../lib/kube-cluster/network-facts.nix
          ../../lib/modes.nix
        ];

        assertions =
          [
            # E10 (N49): the deploy link must let sshd in. The guard sees
            # outbound reachability only; this is the static half.
            {
              assertion = let
                fw = config.networking.firewall;
                inherit (config.services.openssh) ports;
                portsOf = open: open.allowedTCPPorts or [] ++ lib.concatMap (range: lib.range range.from range.to) (open.allowedTCPPortRanges or []);
                open = portsOf fw ++ portsOf (fw.interfaces.${deployLink.interface} or {});
              in
                !settings.targetHost
                || deployLink == null
                || !config.services.openssh.enable
                || !fw.enable
                || lib.any (port: lib.elem port open) ports;
              message = "netif/${instanceName}: machine '${machine.name}' deploys over link '${toString (deployLink.logical or null)}' and the firewall opens no sshd port (${toString config.services.openssh.ports}) there; a deploy would lock itself out. Open the port ('services.openssh.openFirewall' or 'networking.firewall.interfaces.<link>.allowedTCPPorts') (N49)";
            }
            {
              # No link is trusted (DP-N10, DP-K6): there is no
              # `firewall.trust`, and a declared link in the NixOS list
              # would put one accept ahead of every service's rules.
              assertion = lib.intersectLists config.networking.firewall.trustedInterfaces (lib.catAttrs "interface" (lib.attrValues resolved)) == [];
              message = "netif/${instanceName}: networking.firewall.trustedInterfaces names a declared link (${lib.concatStringsSep ", " (lib.intersectLists config.networking.firewall.trustedInterfaces (lib.catAttrs "interface" (lib.attrValues resolved)))}). No link is trusted: a service opens its own ports by source ('networking.firewall.interfaces.<link>.allowedTCPPorts' or its own rules) (DP-N10)";
            }
            {
              assertion = !settings.targetHost || targetHostValue != null;
              message = "netif/${instanceName}: machine '${machine.name}' sets 'targetHost = true' but no deploy address resolves; set 'endpoint', matching 'endpointSources', or an endpoint-enabled link with static addresses";
            }
          ]
          ++ linkAssertions instanceName machine.name settings.links resolved
          ++ [
            {
              assertion = unknownModes == [];
              message = "netif/${instanceName}: machine '${machine.name}' limits this instance to mode(s) it does not have: ${lib.concatStringsSep ", " unknownModes}. Its modes are ${lib.concatStringsSep ", " knownModes}; declare the mode in the 'modes' service or fix the name (N4)";
            }
            {
              assertion = extraSettingsCollisions == [];
              message = "netif/${instanceName}: machine '${machine.name}' sets extraSettings that netif already renders: ${lib.concatStringsSep ", " extraSettingsCollisions}; use the link option instead";
            }
          ];

        warnings =
          lib.optional (active && config.clan.networkFacts.fabric != {} && unsizedDhcpDefaults != [])
          "netif/${instanceName}: machine '${machine.name}' is a fabric member and its DHCP link(s) ${lib.concatStringsSep ", " unsizedDhcpDefaults} carry the default route with neither 'mtu' nor 'pathMtu'; tunnels will assume 1500. Set 'pathMtu' to the provider's value (N17)"
          # E5 (N48): a guest on the bridge can send router advertisements.
          ++ map (
            logical: "netif/${instanceName}: link '${logical}' of machine '${machine.name}' is a bridge with 'bridge.guestPorts' and sets 'ra = true': any guest can then give this machine addresses and routes. Set 'ra = false' unless the bridge's own uplink is the only sender (N48)"
          ) (lib.attrNames (lib.filterAttrs (_: r: r.guestPorts && r.ra) resolved));

        # A cloud NIC found by its udev path is renamed by udev before
        # IfState runs; IfState then knows it by name (N26). '.link'
        # files are udev's and work with systemd-networkd off.
        systemd.network.links = lib.mapAttrs' (
          logical: r:
            lib.nameValuePair "10-netif-${logical}" {
              matchConfig.Path = r.matchPath;
              linkConfig.Name = logical;
            }
        ) (lib.filterAttrs (_: r: active && r.matchPath != null) resolved);

        networking = lib.mkIf active {
          ifstate.settings = {
            interfaces = ifstateInterfaces;
            routing = {
              routes = ifstateRoutes;
              rules = ifstateRules;
            };
          };
          nftables.enable = lib.mkDefault true;
        };

        clan = {
          core.networking.targetHost = lib.mkIf (settings.targetHost && targetHostValue != null) (
            lib.mkDefault targetHostValue
          );
          _networkFacts = {
            schemaVersion = 1;
            node.name = machine.name;
            netif.${instanceName} = {
              endpoint = machineEndpoint;
              mtu = minMtu;
              pathMtu = minPathMtu;
              links =
                lib.mapAttrs (_: r: {
                  inherit
                    (r)
                    kind
                    interface
                    mtu
                    pathMtu
                    nameservers
                    endpoint
                    ra
                    dhcp4
                    dhcp6
                    gateway4
                    gateway6
                    routes
                    ;
                  addresses = r.static4 ++ r.static6;
                  gatewayInMain = v4Default r || v6Default r;
                  defaultRoute = {
                    ipv4 = v4Default r;
                    ipv6 = v6Default r;
                  };
                  prefixDelegation = exportedPrefixDelegation r;
                  routingPolicy = r.policy;
                  inherit (r) zone;
                })
                resolved;
            };
            graphs.underlay =
              lib.mapAttrsToList (_: r: {
                from = machine.name;
                to = r.interface;
                kind = "link";
              })
              resolved;
          };
        };
      };
    };
  };

  # Cross-instance coherence (D53): unique link ownership, one default
  # route per address family, and non-conflicting DNS.
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = {config, ...}: let
      # Only the instances active in this configuration's mode (N4): the
      # same NIC may belong to one instance per mode.
      currentMode = config.clanServices.networking.mode.name;
      mine = lib.filterAttrs (_: instance: instance.roles ? default && instance.roles.default.machines ? ${machine.name}) instances;
      activeIn = instance: let
        inherit (instance.roles.default.machines.${machine.name}.settings) modes;
      in
        modes == [] || lib.elem currentMode modes;
      memberships = lib.filterAttrs (_: activeIn) mine;
      # Physical NICs of the instances that belong to other modes: in
      # this mode they are nobody's, and NetworkManager must not adopt
      # them (N4).
      otherModeInterfaces = lib.subtractLists (map (r: r.interface) allResolved) (
        lib.unique (
          lib.concatLists (
            lib.mapAttrsToList (
              _: instance: let
                inherit (instance.roles.default.machines.${machine.name}) settings;
              in
                map (r: r.interface) (
                  lib.filter (r: r.kind == "physical") (lib.attrValues (resolveLinks settings settings.links))
                )
            ) (lib.filterAttrs (_: instance: !(activeIn instance)) mine)
          )
        )
      );

      targetInstances = lib.attrNames (lib.filterAttrs (_: instance: instance.roles.default.machines.${machine.name}.settings.targetHost) memberships);

      # instanceName -> resolved links of this machine in that instance.
      resolvedByInstance =
        lib.mapAttrs (
          _: instance: let
            settings = instance.roles.default.machines.${machine.name}.settings;
          in
            resolveLinks settings settings.links
        )
        memberships;

      allResolved = lib.concatLists (
        lib.mapAttrsToList (_: resolved: lib.attrValues resolved) resolvedByInstance
      );

      interfacesWithOwners = lib.concatLists (
        lib.mapAttrsToList (
          instanceName: resolved:
            map (r: {
              inherit (r) interface;
              inherit instanceName;
            }) (lib.attrValues resolved)
        )
        resolvedByInstance
      );
      interfaceClaimCounts =
        lib.foldl' (
          acc: o: acc // {${o.interface} = (acc.${o.interface} or 0) + 1;}
        ) {}
        interfacesWithOwners;
      interfaceDuplicates = lib.attrNames (lib.filterAttrs (_: count: count > 1) interfaceClaimCounts);

      v4Defaults = lib.filter v4Default allResolved;
      v6Defaults = lib.filter v6Default allResolved;

      policyTableClaims = lib.concatLists (
        lib.mapAttrsToList (
          instanceName: resolved:
            lib.concatMap (
              r:
                lib.optional (r.policy.table != null) {
                  inherit instanceName;
                  inherit (r) logical;
                  value = r.policy.table;
                }
            ) (lib.attrValues resolved)
        )
        resolvedByInstance
      );
      rulePriorityClaims = lib.concatLists (
        lib.mapAttrsToList (
          instanceName: resolved:
            lib.concatMap (
              r:
                lib.optionals (r.policy.table != null) (
                  map (priority: {
                    inherit instanceName;
                    inherit (r) logical;
                    value = priority;
                  }) (
                    (lib.genList (i: r.policy.priority + i) (lib.length r.policy.from))
                    ++ (lib.genList (i: r.policy.priority + 50 + i) (lib.length r.policy.to))
                  )
                )
            ) (lib.attrValues resolved)
        )
        resolvedByInstance
      );
      crossInstanceDuplicates = claims:
        lib.attrNames (
          lib.filterAttrs (
            _: entries: lib.length (lib.unique (map (entry: entry.instanceName) entries)) > 1
          ) (lib.groupBy (entry: toString entry.value) claims)
        );
      policyTableDuplicates = crossInstanceDuplicates policyTableClaims;
      rulePriorityDuplicates = crossInstanceDuplicates rulePriorityClaims;

      # Prefix delegation targets, resolved across instances (N16).
      pdClaims = lib.concatLists (
        lib.mapAttrsToList (
          instanceName: resolved:
            lib.concatMap (
              r:
                map (a: let
                  targetInstance =
                    if a.instance == null
                    then instanceName
                    else a.instance;
                  target = resolvedByInstance.${targetInstance}.${a.link} or null;
                in {
                  from = "${instanceName}/${r.logical}";
                  to = "${targetInstance}/${a.link}";
                  exists = target != null;
                  self = targetInstance == instanceName && a.link == r.logical;
                  interface =
                    if target == null
                    then "unresolved"
                    else target.interface;
                  inherit (a) subnet length;
                })
                r.prefixDelegation.assign
            ) (lib.attrValues resolved)
        )
        resolvedByInstance
      );
      pdMissing = map (c: "${c.from} -> ${c.to}") (lib.filter (c: !c.exists) pdClaims);
      pdSelf = map (c: c.from) (lib.filter (c: c.self) pdClaims);
      pdTwice = lib.attrNames (
        lib.filterAttrs (_: claims: lib.length (lib.unique (map (c: c.from) claims)) > 1) (lib.groupBy (c: c.to) pdClaims)
      );

      # What runs beside IfState (host.nix), keyed by interface name.
      hostLinks = lib.listToAttrs (
        lib.concatLists (
          lib.mapAttrsToList (
            instanceName: resolved:
              map (
                r:
                  lib.nameValuePair r.interface {
                    instance = instanceName;
                    inherit
                      (r)
                      logical
                      dhcp4
                      dhcp6
                      nameservers
                      guardRole
                      default4
                      kind
                      zone
                      gateway4
                      gateway6
                      default6
                      ra
                      mtu
                      routes
                      classlessRoutes
                      subnetRoute
                      ;
                    # Lease DNS only from a link that owns a default route,
                    # unless declared (N50).
                    dhcpDns =
                      if r.dhcpDns != null
                      then r.dhcpDns
                      else v4Default r || v6Default r;
                    # What the guard tests (specs/netif.md N51): the static
                    # addresses, and where each family's default comes from.
                    inherit (r) static4 static6 onLink;
                    defaultSource4 =
                      if !(v4Default r)
                      then null
                      else if r.dhcp4
                      then "dhcp"
                      else "static";
                    defaultSource6 =
                      if !(v6Default r)
                      then null
                      else if r.gateway6 != null
                      then "static"
                      else "ra";
                    policyTable = r.policy.table;
                    addresses = r.static4 ++ r.static6;
                    inherit (r) matchMac;
                    prefixDelegation = {
                      inherit (r.prefixDelegation) enable hint;
                      assign = map (c: {inherit (c) interface subnet length;}) (
                        lib.filter (c: c.from == "${instanceName}/${r.logical}") pdClaims
                      );
                    };
                  }
              ) (lib.filter (r: r.memberOf == null) (lib.attrValues resolved))
          )
          resolvedByInstance
        )
      );
    in {
      imports = [
        (import ../../lib/ifstate.nix {inherit ifstateOverlay;})
        ./host.nix
        ./tools.nix
        ./guard.nix
        ./networkmanager.nix
      ];

      # DNS servers a router advertises (RDNSS) are not read: the kernel
      # ignores them and netif runs no daemon for them (N39). A machine
      # whose only way to the internet is an RA link, with no DNS server
      # from anywhere, would resolve nothing.
      warnings =
        # E9 (N49): netif declares links and the firewall is off.
        lib.optional (allResolved != [] && !config.networking.firewall.enable)
        "netif: machine '${machine.name}' declares links and turns the NixOS firewall off: every link is then open (specs/netif.md N19 assumes the firewall). Keep 'networking.firewall.enable' on and open what a link needs (N49)"
        ++ lib.optional (
          lib.any (r: v6Default r && r.gateway6 == null && r.static6 == []) allResolved
          && lib.all (r: r.nameservers == [] && !r.dhcp4 && !r.dhcp6) allResolved
          && config.networking.nameservers == []
        ) "netif: machine '${machine.name}' takes its IPv6 default from router advertisements and has no DNS source: no link sets 'nameservers' and none uses DHCP. DNS servers from advertisements (RDNSS) are not read; set 'nameservers' on a link or enable 'dhcp.ipv6' (N39)";

      clanServices.netif = {
        links = hostLinks;
        inherit otherModeInterfaces;
        # Guest-ports bridges with the ports netif itself declares (N23).
        guestBridges = lib.listToAttrs (
          lib.concatLists (
            lib.mapAttrsToList (
              _: resolved:
                map (r: lib.nameValuePair r.interface (map (member: resolved.${member}.interface) r.members)) (
                  lib.filter (r: r.guestPorts) (lib.attrValues resolved)
                )
            )
            resolvedByInstance
          )
        );
      };

      assertions = [
        # E7 (N49): one instance names the deploy target.
        {
          assertion = lib.length targetInstances <= 1;
          message = "netif: machine '${machine.name}' sets 'targetHost = true' in more than one netif instance (${lib.concatStringsSep ", " targetInstances}); one instance names the deploy target. Keep it in one (N49)";
        }
        {
          assertion = interfaceDuplicates == [];
          message = "netif: machine '${machine.name}' has links resolving to the same interface across netif instances: ${lib.concatStringsSep ", " interfaceDuplicates} (a link is owned by exactly one instance, D53)";
        }
        {
          assertion = lib.length v4Defaults <= 1;
          message = "netif: machine '${machine.name}' may install more than one IPv4 default route (links: ${
            lib.concatStringsSep ", " (map (r: r.logical) v4Defaults)
          }); one link may own it: set 'defaultRoute.ipv4 = false' on the others (N21)";
        }
        {
          assertion = lib.length v6Defaults <= 1;
          message = "netif: machine '${machine.name}' may install more than one IPv6 default route (links: ${
            lib.concatStringsSep ", " (map (r: r.logical) v6Defaults)
          }); a link with 'ra = true' or a static IPv6 gateway is a source of a default. One link may own it: set 'defaultRoute.ipv6 = false' (or 'ra = false') on the others (N21)";
        }
        {
          assertion = pdMissing == [];
          message = "netif: machine '${machine.name}' assigns a delegated prefix to a link that does not exist on it: ${lib.concatStringsSep ", " pdMissing} (N16)";
        }
        {
          assertion = pdSelf == [];
          message = "netif: machine '${machine.name}' assigns a delegated prefix to the link that requests it: ${lib.concatStringsSep ", " pdSelf}; assign it to another link (N16)";
        }
        {
          assertion = pdTwice == [];
          message = "netif: machine '${machine.name}' has links that receive a delegated prefix from more than one link: ${lib.concatStringsSep ", " pdTwice} (N16)";
        }
        {
          assertion = policyTableDuplicates == [];
          message = "netif: machine '${machine.name}' has cross-instance routingPolicy table collisions: ${lib.concatStringsSep ", " policyTableDuplicates}; give each link its own 'routingPolicy.table'";
        }
        {
          assertion = rulePriorityDuplicates == [];
          message = "netif: machine '${machine.name}' has cross-instance routingPolicy rule-priority collisions: ${lib.concatStringsSep ", " rulePriorityDuplicates}; set distinct 'routingPolicy.priority' values (each link uses priority..priority+99)";
        }
      ];
    };
  };
}
