# The `router` clan service (specs/gateway.md G1, G8, G11, G12, G14,
# G15, G20, G22): the edge of a LAN with one WAN. Every device in a zone
# learns everything from DHCPv4 and router advertisements.
#
# netif owns the links (invariant 1). Each zone of this service is a
# netif zone label: the service reads the zone's links, their static
# addresses (the router's address in the zone, its resolver address)
# and the subnet id netif assigns from the delegated prefix (N16), so no
# fact is written twice. The mechanism is lib/gateway/router.nix.
#
# Frozen (§14.1 point 2), not built: IPv6-mostly (G9; `pref64` is only
# the advertisement), a second WAN (G16), several routers (G17), flow
# records (G19).
{clanLib, ...}: {lib, ...}: let
  c = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  # The network of an address with its length, IPv6 printed short
  # (specs/gateway.md §17: the WAN's spoofed-source rule; G32: the
  # fabric origin).
  network = address: let
    p = c.parse address;
    length = lib.last (lib.splitString "/" address);
    hex = map (group: lib.toLower (lib.toHexString group)) p.start;
    zeros = i:
      if i < 8 && builtins.elemAt p.start i == 0
      then 1 + zeros (i + 1)
      else 0;
    best =
      lib.foldl' (a: b:
        if b.length > a.length
        then b
        else a) {
        start = 0;
        length = 0;
      } (lib.genList (i: {
          start = i;
          length = zeros i;
        })
        8);
    v6 =
      if best.length < 2
      then lib.concatStringsSep ":" hex
      else lib.concatStringsSep ":" (lib.take best.start hex) + "::" + lib.concatStringsSep ":" (lib.drop (best.start + best.length) hex);
  in
    if p.family == 4
    then "${c.v4ToString p.start}/${length}"
    else "${v6}/${length}";
in {
  _class = "clan.service";
  manifest = {
    name = "router";
    description = "The edge of a LAN: zones with default deny, NAT44, DHCPv4, router advertisements from the delegated prefix, a resolver per zone";
    readme = builtins.readFile ./README.md;
    categories = ["Network"];
    exports = {
      # the machine's own netif links: the fabric zones' networks
      inputs = ["netif"];
      # G32, SPEC.md D77: the fabric zones' networks, for routed-fabric
      out = [
        "router"
        "fabric_origin"
      ];
    };
  };

  roles.router = {
    description = "A machine that routes between its netif zones and one WAN";
    interface = {lib, ...}: {
      options = {
        wanZone = lib.mkOption {
          type = lib.types.str;
          default = "wan";
          description = "The netif zone of the WAN link. Exactly one link.";
        };
        zones = lib.mkOption {
          description = "LAN zones by netif zone label (G11). Default deny between them.";
          default = {};
          type = lib.types.attrsOf (lib.types.submodule {
            options = {
              internet = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "The zone may reach the WAN.";
              };
              allowTo = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [];
                description = "Other zones this zone may open flows to. Replies pass.";
              };
              dhcp = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Serve DHCPv4 in the zone: the upper half of the zone's IPv4 subnet.";
              };
              ssh = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "The zone may reach the router's SSH (deploys).";
              };
              hostPorts = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "The zone may reach the ports this machine opens to everyone (`networking.firewall.allowedTCPPorts` and the like), such as a fabric's WireGuard ports. For a zone that holds other cluster nodes (G25).";
              };
              fabric = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  The zone and the machine's unzoned links (a fabric's
                  WireGuard links, Cilium's links) exchange flows, in both
                  directions, and the zone's links are declared inside the
                  fabric (`clan.networkFacts.fabricInside`, SPEC.md D73), so
                  its hosts may reach fabric addresses and pods through this
                  machine. Both directions: Cilium sends a pod's packets
                  straight out of the zone's link, past the router's table,
                  so the router cannot tell who opened a flow. For Cilium a
                  host of the zone is `world`: it reaches only pods labelled
                  `clan.lol/outside=allow`, or in a namespace with that
                  label (SPEC.md H21, specs/gateway.md G32). Off: the router
                  drops what the zone sends to an unzoned link, and
                  routed-fabric's guard drops it too.
                '';
              };
            };
          });
        };
        wanPorts = {
          tcp = lib.mkOption {
            type = lib.types.listOf lib.types.port;
            default = [];
            example = [22];
            description = "TCP ports of the router itself that the WAN may reach. Empty: nothing inbound (invariant 3). Name 22 here when deploys arrive over the WAN.";
          };
          udp = lib.mkOption {
            type = lib.types.listOf lib.types.port;
            default = [];
            description = "UDP ports of the router itself that the WAN may reach, such as a fabric's WireGuard port towards a remote site.";
          };
        };
        domain = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "The search domain: DHCPv4 option 119 and DNSSL.";
        };
        pref64 = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "A NAT64 prefix to advertise (PREF64). Only the advertisement: IPv6-mostly is frozen (G9).";
        };
        dns = {
          upstream = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "tls://1.1.1.1"
              "tls://1.0.0.1"
              "tls://2606:4700:4700::1111"
            ];
            description = "Upstream resolvers. `tls://` ones are reached over TLS (G14).";
          };
          tlsServerName = lib.mkOption {
            type = lib.types.str;
            default = "cloudflare-dns.com";
            description = "The TLS name of the `tls://` upstreams.";
          };
          blocklist = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
            description = "A hosts file of blocked names (G14). The HaGeZi package is not in org-pkgs yet.";
          };
          records = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = {};
            description = "Static records: name to address.";
          };
        };
        servicePrefix = {
          subnet = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            default = null;
            description = "The subnet id of the delegated prefix kept for Kubernetes Services (G20). No link gets it.";
          };
          stable = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "fd00:10:5::/64";
            description = "The stable /64 (of the ULA) the public service /64 is rewritten to (G20, `translated`).";
          };
          expose = lib.mkOption {
            type = lib.types.listOf (lib.types.submodule {
              options = {
                address = lib.mkOption {
                  type = lib.types.str;
                  description = "A stable address of the service /64.";
                };
                protocol = lib.mkOption {type = lib.types.enum ["tcp" "udp"];};
                ports = lib.mkOption {type = lib.types.listOf lib.types.port;};
              };
            });
            default = [];
            description = "Pinholes from the WAN into the service /64 (invariant 7). Empty: none.";
          };
        };
      };
    };

    perInstance = {
      instanceName,
      machine,
      settings,
      exports,
      mkExports,
      ...
    }: let
      fabricZones = builtins.attrNames (lib.filterAttrs (_: zone: zone.fabric) settings.zones);
      fabricOrigin = lib.unique (lib.concatMap (
          value:
            lib.concatMap (
              link:
                lib.optionals (lib.elem (link.zone or null) fabricZones) (
                  map network (builtins.filter (lib.hasInfix "/") (link.addresses or []))
                )
            ) (builtins.attrValues (value.netif.links or {}))
        ) (builtins.attrValues (
          clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == machine.name) exports
        )));
    in {
      # SPEC.md D71: a router that is a kube node gets its WAN into
      # Cilium's `devices`, so its pods are masqueraded there
      # G32, SPEC.md D77: the static networks of the zones with
      # `fabric = true` become this member's fabric origin. routed-fabric
      # originates them from this machine only and every member routes
      # them here, so a zone's host keeps its own address on every path
      # and the router translates nothing towards the fabric (H21).
      exports = mkExports (
        {
          router = {
            inherit (settings) wanZone;
            zones = builtins.attrNames settings.zones;
          };
        }
        // lib.optionalAttrs (fabricOrigin != []) {
          fabric_origin.prefixes = fabricOrigin;
        }
      );
      nixosModule = {
        config,
        lib,
        ...
      }: let
        netif = config.clanServices.netif;
        wanLinks = netif.zones.${settings.wanZone} or [];
        wan = builtins.head wanLinks;
        assigned = (netif.links.${wan} or {prefixDelegation.assign = [];}).prefixDelegation.assign;
        withoutLength = address: builtins.head (lib.splitString "/" address);
        resolve = name: zone: let
          links = netif.zones.${name} or [];
          first = builtins.head links;
          inherit ((netif.links.${first} or {addresses = [];})) addresses;
          v4 = lib.findFirst (a: !(lib.hasInfix ":" a)) null addresses;
          v6 = lib.findFirst (a: lib.hasInfix ":" a) null addresses;
          parsed = c.parse v4;
          size = parsed.end - parsed.start + 1;
          length = lib.last (lib.splitString "/" v4);
          ids = map (entry: entry.subnet) (builtins.filter (entry: entry.interface == first) assigned);
        in {
          interfaces = links;
          inherit (zone) internet allowTo ssh hostPorts fabric;
          prefixes = map network (builtins.filter (lib.hasInfix "/") addresses);
          subnet =
            if ids == []
            then null
            else builtins.head ids;
          dns = {
            ipv4 =
              if v4 == null
              then null
              else withoutLength v4;
            ipv6 =
              if v6 == null
              then null
              else withoutLength v6;
          };
          dhcp4 =
            if zone.dhcp && v4 != null
            then {
              subnet = "${c.v4ToString parsed.start}/${length}";
              router = withoutLength v4;
              pool = "${c.v4ToString (parsed.start + size / 2)} - ${c.v4ToString (parsed.end - 1)}";
            }
            else null;
        };
        missing = builtins.filter (name: (netif.zones.${name} or []) == []) (builtins.attrNames settings.zones);
        # the hook advertises a /64 per zone (router-prefix.py)
        notA64 = builtins.filter (entry: lib.elem entry.interface zoneLinks && entry.length != 64) assigned;
        zoneLinks = lib.concatMap (name: netif.zones.${name} or []) (builtins.attrNames settings.zones);
        # a zone's addresses, DHCPv4 and resolver come from one link
        several = builtins.filter (name: lib.length (netif.zones.${name} or []) > 1) (builtins.attrNames settings.zones);
        # a LAN host must not configure the router by an advertisement
        listening = builtins.filter (link: netif.links.${link}.ra) zoneLinks;
        # the router's own IPv4 address inside the pool kea leases from
        inPool = builtins.filter (name: let
          zone = resolved.${name};
          first = builtins.head zone.interfaces;
          v4 = lib.findFirst (a: !(lib.hasInfix ":" a)) null (netif.links.${first} or {addresses = [];}).addresses;
          net = c.parse v4;
          own = (c.parse "${withoutLength v4}/32").start;
        in
          zone.dhcp4 != null && own >= net.start + (net.end - net.start + 1) / 2 && own < net.end) (builtins.attrNames resolved);
        resolved = lib.mapAttrs resolve (lib.filterAttrs (name: _: (netif.zones.${name} or []) != []) settings.zones);
        tls = lib.any (lib.hasPrefix "tls://") settings.dns.upstream;
        # probe2 X-2 (prototype): the router link that holds the deploy
        # address, and whether the router's own table offers sshd there
        deployHost = let
          target = config.clan.core.networking.targetHost or null;
          host =
            if target == null
            then null
            else lib.last (lib.splitString "@" target);
        in
          if host == null
          then null
          else lib.removeSuffix "]" (lib.removePrefix "[" host);
        deployLinks = builtins.filter (link: lib.elem deployHost (map withoutLength (netif.links.${link} or {addresses = [];}).addresses)) (zoneLinks ++ wanLinks);
        closed = lib.concatMap (link:
          map (port: "${link}:${toString port}") (
            builtins.filter (port: !(lib.elem port (config.clanServices.gateway.router.offered.${link} or {tcp = [];}).tcp)) config.services.openssh.ports
          ))
        deployLinks;
      in {
        imports = [../../lib/gateway];
        assertions = [
          # I23 (G29): a router routes between zones and a WAN
          {
            assertion = settings.zones != {};
            message = "router/${instanceName}: machine '${machine.name}' has no LAN zone; a router needs one zone or more (specs/gateway.md G29)";
          }
          {
            assertion = lib.length wanLinks == 1;
            message = "router/${instanceName}: machine '${machine.name}' needs exactly one netif link in zone '${settings.wanZone}'; got ${toString wanLinks} (one WAN; a second is G16, frozen)";
          }
          {
            assertion = missing == [];
            message = "router/${instanceName}: machine '${machine.name}' has no netif link in zone(s) ${toString missing}";
          }
          {
            # G20: no link gets the service prefix (the role of netif N16 `reserve`)
            assertion = settings.servicePrefix.subnet == null || !(lib.elem settings.servicePrefix.subnet (map (entry: entry.subnet) assigned));
            message = "router/${instanceName}: servicePrefix.subnet ${toString settings.servicePrefix.subnet} is also assigned to a link by netif's prefixDelegation.assign (specs/gateway.md G20)";
          }
          {
            assertion = notA64 == [];
            message = "router/${instanceName}: netif assigns a delegated subnet that is not a /64 to the zone link(s) ${toString (map (entry: entry.interface) notA64)}; a zone is one /64";
          }
          {
            assertion = several == [];
            message = "router/${instanceName}: zone(s) ${toString several} have more than one netif link; a zone is one link (put the ports in a bridge)";
          }
          {
            assertion = listening == [];
            message = "router/${instanceName}: the zone link(s) ${toString listening} accept router advertisements; set 'ra = false' on the netif link (the router advertises there, it does not listen)";
          }
          {
            assertion = inPool == [];
            message = "router/${instanceName}: in zone(s) ${toString inPool} the router's own IPv4 address is in the upper half of the subnet, which is the DHCPv4 pool; give the router an address in the lower half";
          }
          {
            # probe2 X-2 (prototype)
            assertion = !config.services.openssh.enable || closed == [];
            message = "router/${instanceName}: machine '${machine.name}' deploys to ${toString deployHost}, an address of its router link(s) ${toString deployLinks}, and the router's table does not offer sshd there (${toString closed}); a deploy would lock itself out. Set the zone's 'ssh = true', or name the port in 'wanPorts.tcp' (X-2)";
          }
          {
            assertion = !(settings.zones ? ${settings.wanZone});
            message = "router/${instanceName}: the WAN zone '${settings.wanZone}' is not a LAN zone";
          }
        ];
        clanServices.gateway.router = lib.mkIf (lib.length wanLinks == 1 && missing == []) {
          enable = true;
          inherit wan;
          zones = lib.mapAttrs resolve settings.zones;
          inherit (settings) domain pref64 servicePrefix wanPorts;
          dns = {
            inherit (settings.dns) blocklist records upstream;
            forwardOptions = lib.optional tls "tls_servername ${settings.dns.tlsServerName}";
          };
        };
      };
    };
  };

  # One router per machine: its units, tables and runtime files have
  # fixed names.
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = {lib, ...}: let
      mine = builtins.attrNames (lib.filterAttrs (_: instance: instance.roles.router.machines or {} ? ${machine.name}) instances);
    in {
      assertions = [
        {
          assertion = lib.length mine <= 1;
          message = "router: machine '${machine.name}' is a router in more than one instance (${lib.concatStringsSep ", " mine})";
        }
      ];
    };
  };
}
