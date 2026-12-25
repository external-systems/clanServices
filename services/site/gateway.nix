# The gateway of a site (specs/site.md §5, D152, D163, D170, D180): the
# links to the sites whose clusters name the same mesh group.
#
#   - One WireGuard link per linked site, IPv4 only. Its two ends are
#     the SITES: every gateway of a site holds the site's key, and the
#     link's peer is the other site. Nothing inside a site is tunnelled.
#   - A `lan` site has one gateway. It holds the link all the time.
#   - An `hcloud` site has candidates. The holder is the one the
#     `floating-ip` decider chose (a Kubernetes Lease): it alone routes
#     the other site's ranges into the link and keeps the link alive,
#     and the provider's routes for those ranges point at it. A standby
#     holds the same link, silent: it sends nothing into it, so the
#     other end keeps talking to the holder.
#   - What crosses: the addresses of the two sites' machines and their
#     clusters' IPv4 pod ranges, as the link's AllowedIPs and as the
#     sets of the guard table. Never a Service range, never IPv6.
#
# No routing daemon and no fabric membership: the holder is a node of
# the site's cluster (D163), and `routed-fabric` cannot run on it (D180).
{
  clanLib,
  lib,
  cidr,
  ifstateOverlay,
}: let
  wireguard = import ../../lib/wireguard.nix;
  quoted = (import ../../lib/nft.nix {inherit lib;}).nameSet;
  isV6 = lib.hasInfix ":";
  # DP-F16: one budget for both underlay families
  budget = 80;
  floorMtu = 1280;
  linkMtuOf = underlay: lib.max floorMtu (underlay - budget);
  # The routes of the holder of an `hcloud` site: the decider's, never
  # IfState's (a protocol number no daemon here uses).
  holderProto = 201;
  holderMetric = 50;
  staticMetric = 100;
  # seconds; the holder's link speaks at least this often, so the other
  # end follows a move within it
  holderKeepalive = 5;
  fixedKeepalive = 25;

  linkName = peer: "sg-${builtins.substring 0 8 (builtins.hashString "sha256" peer)}";
  keyGenerator = site: "site-gateway-${site}-key";
  pskGenerator = a: b: let
    pair = lib.sort builtins.lessThan [a b];
  in "site-gateway-psk-${builtins.elemAt pair 0}-${builtins.elemAt pair 1}";

  literal = address: builtins.match "[0-9a-fA-F:.]+" address != null && (isV6 address || builtins.match "[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+" address != null);
  endpointOf = address: port:
    if isV6 address
    then "[${address}]:${toString port}"
    else "${address}:${toString port}";

  # Every cluster of the fleet, once: the facts a site reads of one.
  clustersOf = exports:
    lib.attrValues (lib.listToAttrs (map (value:
      lib.nameValuePair value.kube_cluster.name {
        inherit (value.kube_cluster) name;
        site = value.kube_cluster.network.site or null;
        group = value.kube_cluster.mesh.group or null;
        pods = value.kube_cluster.network.podCIDRv4 or null;
        services = value.kube_cluster.network.serviceCIDRv4 or null;
      }) (builtins.filter (value: (value.kube_cluster or null) != null && (value.kube_cluster.name or null) != null) (
      lib.attrValues (clanLib.selectExports (scope: scope.serviceName != "site") exports)
    ))));

  # The `site_gateway` exports of another site: one per gateway.
  gatewaysOf = exports: site:
    builtins.filter (value: value != null && (value.kind or null) != null) (
      map (value: value.site_gateway or null) (lib.attrValues (clanLib.selectExports (scope: scope.serviceName == "site" && scope.instanceName == site) exports))
    );

  # The `floating-ip` instances that move a site's gateway: the
  # candidates of each.
  moversOf = exports: site:
    lib.concatMap (value: lib.optionals ((value.floating_ip.gateway or null) == site) (value.floating_ip.candidates or [])) (
      lib.attrValues (clanLib.selectExports (scope: scope.serviceName == "floating-ip") exports)
    );

  # What the site is and owns, from its own roles and its cluster.
  context = {
    exports,
    instanceName,
    roles,
    settings,
    factsOf,
  }: let
    clusters = clustersOf exports;
    cluster = lib.findFirst (c: c.site == instanceName) null clusters;
    group =
      if cluster == null
      then null
      else cluster.group;
    members = builtins.attrNames ((roles.node.machines or {}) // (roles.host.machines or {}));
  in {
    inherit cluster group members;
    hcloud = settings.kind == "hcloud";
    gateways = builtins.attrNames (roles.gateway.machines or {});
    # the other sites of the mesh group, in the order of their names
    peers =
      if group == null
      then []
      else lib.sort builtins.lessThan (lib.unique (map (c: c.site) (builtins.filter (c: c.group == group && c.site != null && c.site != instanceName) clusters)));
    own = {
      nodes =
        lib.concatMap (name: let
          address = (factsOf name settings.links.node).ipv4;
        in
          lib.optional (address != null) "${address}/32")
        members;
      pods = lib.optional (cluster != null && cluster.pods != null) cluster.pods;
      services = lib.optional (cluster != null && cluster.services != null) cluster.services;
    };
  };

  # A gateway's own facts: its export and what is wrong with it.
  own = {
    exports,
    instanceName,
    roles,
    settings,
    factsOf,
    machineName,
  }: let
    ctx = context {inherit exports instanceName roles settings factsOf;};
    node = factsOf machineName settings.links.node;
    public =
      if ctx.hcloud && settings.links.public != null
      then factsOf machineName settings.links.public
      else null;
    usable = node.count == 1 && node.ipv4 != null && node.length4 != null && (!ctx.hcloud || (settings.network4 != null && public != null && public.count == 1 && public.ipv6 != null));
    endpoint =
      if settings.endpoint != null
      then settings.endpoint
      else if ctx.hcloud
      then public.ipv6
      else null;
    underlay =
      if settings.underlayMtu != null
      then settings.underlayMtu
      else if ctx.hcloud
      then public.mtu
      else node.mtu;
    subnet = "${cidr.v4ToString (cidr.parse "${node.ipv4}/${toString node.length4}").start}/${toString node.length4}";
    others = lib.filterAttrs (name: _: name != machineName) (roles.gateway.machines or {});
    differing = builtins.attrNames (lib.filterAttrs (_: other: other.settings.port != settings.port) others);
    movers = moversOf exports instanceName;
  in {
    inherit usable;
    export = {
      schemaVersion = 1;
      inherit (settings) kind;
      inherit (ctx) group;
      address = node.ipv4;
      inherit endpoint;
      ports = lib.listToAttrs (lib.imap0 (index: peer: lib.nameValuePair peer (settings.port + index)) ctx.peers);
      linkMtu = linkMtuOf underlay;
      # what a machine of another site needs a route for
      routes =
        if ctx.hcloud
        then [settings.network4] ++ builtins.filter (range: !(cidr.contains settings.network4 range)) ctx.own.pods
        else lib.unique ([subnet] ++ ctx.own.pods);
      inherit (ctx.own) nodes pods services;
    };
    problems =
      lib.optional (settings.endpoint != null && !(literal settings.endpoint)) "endpoint '${settings.endpoint}' is no IP literal: a link is dialled at an address, never at a name"
      ++ lib.optional (differing != []) "the gateways ${lib.concatStringsSep ", " differing} set another 'port': the links' ports are the site's"
      ++ lib.optional (settings.port + builtins.length ctx.peers > 65535) "'port' ${toString settings.port} leaves no room for ${toString (builtins.length ctx.peers)} links"
      # D163: the holder of a cloud site is the one a Lease names
      ++ lib.optional (ctx.hcloud && ctx.peers != [] && !(lib.elem machineName movers))
      "the site is of kind `hcloud` and no `floating-ip` instance names it in 'gateway' with this machine as a candidate: the holder of a cloud site's links is chosen by that service's Lease, which also points the provider's routes at it (specs/site.md §5, D163)";
  };

  # What a machine of the site sees of the linked sites, and the links
  # it holds itself when it is a gateway.
  view = {
    exports,
    instanceName,
    roles,
    settings,
    factsOf,
    machineName,
  }: let
    ctx = context {inherit exports instanceName roles settings factsOf;};
    isGateway = lib.elem machineName ctx.gateways;
    gatewaySettings = name: roles.gateway.machines.${name}.settings;
    ownEndpoints = lib.filter (endpoint: endpoint != null) (map (name:
        (own {
          inherit exports instanceName roles factsOf;
          settings = gatewaySettings name;
          machineName = name;
        }).export.endpoint)
      ctx.gateways);
    ownFacts =
      if isGateway
      then
        (own {
          inherit exports instanceName roles factsOf machineName;
          settings = gatewaySettings machineName;
        }).export
      else null;

    peerFacts = lib.genAttrs ctx.peers (peer: let
      found = gatewaysOf exports peer;
      merge = field: lib.unique (lib.concatMap (value: value.${field}) found);
    in {
      gateways = found;
      kind =
        if found == []
        then null
        else (builtins.head found).kind;
      routes = merge "routes";
      nodes = merge "nodes";
      pods = merge "pods";
      services = merge "services";
      endpoints = lib.filter (endpoint: endpoint != null) (map (value: value.endpoint) found);
      linkMtu = lib.foldl' lib.min 65535 (map (value: value.linkMtu) found);
      # the port the peer site listens on for this site
      port =
        if found == []
        then null
        else (builtins.head found).ports.${instanceName} or null;
    });
    reachable = lib.filterAttrs (_: peer: peer.gateways != [] && peer.port != null) peerFacts;
    # `hcloud` to `hcloud` is not built: two holders that both move
    # need a way to find each other
    built = lib.filterAttrs (_: peer: !(ctx.hcloud && peer.kind == "hcloud")) reachable;
    linkedPeers =
      if ctx.gateways == []
      then {}
      else built;

    remote = let
      all = field: lib.unique (lib.concatMap (peer: peer.${field}) (lib.attrValues linkedPeers));
    in {
      routes = all "routes";
      nodes = all "nodes";
      pods = all "pods";
    };

    links = lib.optionals isGateway (lib.mapAttrsToList (peer: facts: {
        inherit peer;
        name = linkName peer;
        port = ownFacts.ports.${peer};
        mtu = lib.min ownFacts.linkMtu facts.linkMtu;
        inherit (facts) routes;
        allowed = facts.nodes ++ facts.pods;
        keyGenerator = keyGenerator peer;
        pskGenerator = pskGenerator instanceName peer;
        # A cloud site's holder dials the other site's one gateway. A
        # `lan` gateway dials another `lan` site when that one has an
        # endpoint, and waits for a cloud site's holder.
        endpoint =
          if facts.kind == "hcloud" || facts.endpoints == []
          then null
          else endpointOf (builtins.head facts.endpoints) facts.port;
      })
      linkedPeers);

    ownRanges = [settings.network4 or null] ++ ctx.own.nodes ++ ctx.own.pods ++ ctx.own.services;
    overlaps = lib.concatLists (lib.mapAttrsToList (peer: facts:
        lib.concatMap (theirs:
          map (ours: "${ours} of this site and ${theirs} of the site '${peer}'") (builtins.filter (ours: ours != null && cidr.overlap ours theirs) ownRanges)) (facts.routes ++ facts.services))
      reachable);
    between = lib.concatLists (lib.mapAttrsToList (first: a:
        lib.concatLists (lib.mapAttrsToList (second: b:
            lib.optionals (first < second) (lib.concatMap (x: map (y: "${x} of the site '${first}' and ${y} of the site '${second}'") (builtins.filter (y: cidr.overlap x y) b.routes)) a.routes))
          reachable))
      reachable);
  in {
    inherit isGateway remote links;
    inherit (ctx) hcloud peers;
    inherit (ctx) own;
    interfaces = lib.listToAttrs (map (link: lib.nameValuePair link.name {inherit (link) mtu;}) links);
    # the one gateway of a `lan` site: the next hop of its machines
    gatewayAddress =
      if ctx.hcloud || ctx.gateways == []
      then null
      else (factsOf (builtins.head ctx.gateways) settings.links.node).ipv4;
    # the provider's gateway on the private network: the first address
    # of the network's range, as Hetzner Cloud documents it
    providerGateway =
      if ctx.hcloud && (settings.network4 or null) != null
      then cidr.addressAt settings.network4 1
      else null;
    problems =
      lib.optional (ctx.peers != [] && ctx.gateways == [])
      "the site's cluster '${ctx.cluster.name}' names the mesh group '${ctx.group}' with the sites ${lib.concatStringsSep ", " ctx.peers}, and no machine of this site holds the role `gateway`: only a gateway reaches another site (specs/site.md §7)"
      ++ lib.optional (!ctx.hcloud && builtins.length ctx.gateways > 1)
      "a `lan` site has one gateway, and ${lib.concatStringsSep ", " ctx.gateways} hold the role: a second one needs an address that moves on the LAN, which is not designed (specs/site.md §5, §11)"
      ++ lib.optionals (ctx.gateways != []) (
        lib.concatLists (lib.mapAttrsToList (peer: facts:
            lib.optional (facts.gateways == []) "the site '${peer}' is in the mesh group '${ctx.group}' and has no usable gateway: give it the role `gateway` on one of its machines"
            ++ lib.optional (facts.gateways != [] && facts.port == null) "the site '${peer}' does not link to this site: both clusters name the mesh group in 'mesh.group'"
            ++ lib.optional (ctx.hcloud && facts.kind == "hcloud") "the sites '${instanceName}' and '${peer}' are both of kind `hcloud`: a link between two cloud sites is not built (each holder moves, and neither knows where the other is). Link each to a `lan` site, or leave one out of the mesh group (specs/site.md §11)"
            ++ lib.optional (ctx.hcloud && facts.kind == "lan" && facts.endpoints == []) "the gateway of the `lan` site '${peer}' has no 'endpoint': the holder of this cloud site dials it, so it needs an address that is reached from outside"
            ++ lib.optional (!ctx.hcloud && facts.kind == "hcloud" && ownEndpoints == []) "this `lan` site's gateway has no 'endpoint', and the holder of the cloud site '${peer}' dials it: set 'endpoint' to an address that is reached from outside"
            ++ lib.optional (!ctx.hcloud && facts.kind == "lan" && facts.endpoints == [] && ownEndpoints == []) "neither this site's gateway nor the gateway of the site '${peer}' has an 'endpoint': one end of a link must be reached from outside")
          peerFacts)
        ++ lib.optional (overlaps != []) "ranges of linked sites overlap, so a packet would have two homes: ${lib.concatStringsSep "; " (lib.unique overlaps)}. Every site of a mesh group needs its own node, pod and Service ranges (specs/site.md §7)"
        ++ lib.optional (between != []) "two linked sites offer overlapping ranges: ${lib.concatStringsSep "; " (lib.unique between)}"
      );
  };

  # The NixOS side, on every machine of a site that is linked to
  # another: the routes to the other sites, the guard table, and on a
  # gateway the links themselves.
  nixosModule = {
    instanceName,
    linked,
    machineName,
    node,
  }: {
    config,
    lib,
    pkgs,
    ...
  }: let
    active = linked.remote.routes != [];
    inherit (linked) links isGateway hcloud;
    linkNames = map (link: link.name) links;
    table = "site-${instanceName}";
    ownKey = keyGenerator instanceName;
    vars = config.clan.core.vars.generators;
    publicKeyOf = link:
      lib.trim (clanLib.getPublicValue {
        generator = link.keyGenerator;
        # a site's key is shared by its gateways
        machine = null;
        file = "publickey";
        flake = config.clan.core.settings.directory;
        default = throw "site/${instanceName}: missing public key of the site '${link.peer}' (${link.keyGenerator}); run: clan vars generate ${machineName} --generator ${link.keyGenerator}";
      });
    # the smallest link: every TCP connection through any link fits it
    mss = lib.foldl' lib.min 65535 (map (link: link.mtu) links) - 40;
    set4 = ranges: "{ ${lib.concatStringsSep ", " ranges} }";
    ownSources = linked.own.nodes ++ linked.own.pods;
    remoteSources = linked.remote.nodes ++ linked.remote.pods;
    # Where a sender of a linked site is true: on the link, and on the
    # node link of a machine that is not the one way in (every machine
    # of a cloud site, where the provider hands it on from the holder;
    # a machine of a `lan` site that is no gateway).
    trueLinks = linkNames ++ lib.optional (hcloud || !isGateway) node.interface;

    # The holder's side of a cloud site's links, called by the
    # `floating-ip` decider (D163): `hold` routes the other sites'
    # ranges into the links and keeps them alive, `release` takes both
    # back. Idempotent; the decider calls `hold` every tick.
    hook = pkgs.writeShellApplication {
      name = "site-gateway-${instanceName}";
      runtimeInputs = [pkgs.iproute2 pkgs.wireguard-tools pkgs.coreutils];
      text = ''
        case "''${1:-}" in
          hold)
            ${lib.concatMapStrings (link: ''
            wg set ${link.name} peer ${publicKeyOf link} persistent-keepalive ${toString holderKeepalive}
            ${lib.concatMapStrings (range: ''
                ip route replace ${range} dev ${link.name} src ${node.ipv4} proto ${toString holderProto} metric ${toString holderMetric}
              '')
              link.routes}
          '')
          links}
            ;;
          release)
            ${lib.concatMapStrings (link: ''
            wg set ${link.name} peer ${publicKeyOf link} persistent-keepalive 0 || true
            ${lib.concatMapStrings (range: ''
                ip route del ${range} dev ${link.name} proto ${toString holderProto} metric ${toString holderMetric} 2>/dev/null || true
              '')
              link.routes}
          '')
          links}
            ;;
          stage)
            # nothing before the provider's routes point here: a link
            # that spoke early would draw the other site's packets to a
            # machine the provider takes none of them from
            ;;
          status)
            ip -4 route show proto ${toString holderProto}
            ;;
          *)
            echo "usage: site-gateway-${instanceName} hold|stage|release|status" >&2
            exit 2
            ;;
        esac
      '';
    };
  in {
    imports = [
      (import ../../lib/ifstate.nix {inherit ifstateOverlay;})
      ../../lib/guards
      ../../lib/site-gateway-hook.nix
    ];

    config = lib.mkIf active (lib.mkMerge [
      {
        networking.ifstate.settings.routing.routes =
          # `hcloud`: the provider routes the other sites' ranges to the
          # holder (D163). Every machine sends them to the provider's
          # gateway; the holder's own routes into the links win over
          # these by their metric.
          lib.optionals hcloud (map (range: {
              to = range;
              via = linked.providerGateway;
              dev = node.interface;
              onlink = true;
              preference = staticMetric;
            })
            linked.remote.routes)
          # `lan`: the one gateway is known at evaluation
          ++ lib.optionals (!hcloud && !isGateway && linked.gatewayAddress != null) (map (range: {
              to = range;
              via = linked.gatewayAddress;
              dev = node.interface;
            })
            linked.remote.routes);

        # A sender of a linked site is true only where the gateway hands
        # it on. On a link that is a Cilium device the source filter
        # judges it first (the kube services, specs/site.md §6.1); this
        # table judges every other link and the node's own ports.
        clanServices.guards = {
          enable = true;
          tables = ["inet ${table}"];
        };
        networking.nftables = {
          enable = true;
          tables.${table} = {
            family = "inet";
            content = ''
              set remote4 {
                type ipv4_addr; flags interval; auto-merge
                elements = ${set4 remoteSources}
              }
              set own4 {
                type ipv4_addr; flags interval; auto-merge
                elements = ${set4 ownSources}
              }
              chain prerouting {
                type filter hook prerouting priority raw; policy accept;
                ${lib.optionalString isGateway ''
                iifname ${quoted linkNames} meta nfproto ipv6 counter drop comment "link: IPv4 only"
                iifname ${quoted linkNames} ip saddr != @remote4 counter drop comment "link: no sender of the linked sites"
                iifname ${quoted linkNames} ip daddr != @own4 counter drop comment "link: no destination of this site"
              ''}
                iifname != ${quoted (trueLinks ++ ["lo"])} ip saddr @remote4 counter drop comment "a linked site's sender where the gateway does not hand it on"
              }
              ${lib.optionalString isGateway ''
                chain forward {
                  type filter hook forward priority mangle; policy accept;
                  oifname ${quoted linkNames} meta nfproto ipv6 counter drop comment "link: IPv4 only"
                  oifname ${quoted linkNames} ip saddr != @own4 counter drop comment "link: no sender of this site"
                  oifname ${quoted linkNames} ip daddr != @remote4 counter drop comment "link: no destination of the linked sites"
                  iifname ${quoted linkNames} tcp flags syn tcp option maxseg size > ${toString mss} counter tcp option maxseg size set ${toString mss}
                  oifname ${quoted linkNames} tcp flags syn tcp option maxseg size > ${toString mss} counter tcp option maxseg size set ${toString mss}
                }
                chain output {
                  type filter hook output priority mangle; policy accept;
                  oifname ${quoted linkNames} meta nfproto ipv6 counter drop comment "link: IPv4 only"
                  oifname ${quoted linkNames} ip saddr != @own4 counter drop comment "link: no sender of this site"
                  oifname ${quoted linkNames} tcp flags syn tcp option maxseg size > ${toString mss} counter tcp option maxseg size set ${toString mss}
                }
              ''}
            '';
          };
        };
      }

      (lib.mkIf (isGateway && links != []) {
        clan.core.vars.generators =
          {${ownKey} = wireguard.keyPairGenerator pkgs // {share = true;};}
          // lib.listToAttrs (map (link: lib.nameValuePair link.pskGenerator (wireguard.pskGenerator pkgs)) links);

        networking = {
          ifstate.settings = {
            interfaces = lib.listToAttrs (map (link:
                lib.nameValuePair link.name {
                  link = {
                    kind = "wireguard";
                    state = "up";
                    inherit (link) mtu;
                  };
                  sysctl = wireguard.linkSysctl;
                  wireguard = {
                    private_key = "!include ${vars.${ownKey}.files.privatekey.path}";
                    listen_port = link.port;
                    peers.${publicKeyOf link} =
                      {
                        allowedips = link.allowed;
                        preshared_key = "!include ${vars.${link.pskGenerator}.files.psk.path}";
                      }
                      // lib.optionalAttrs (link.endpoint != null) {inherit (link) endpoint;}
                      # the one gateway of a `lan` site keeps its link
                      # alive itself; a cloud site's holder is told to
                      // lib.optionalAttrs (!hcloud && link.endpoint != null) {persistent_keepalive_interval = fixedKeepalive;};
                  };
                })
              links);
            # the one gateway of a `lan` site routes into its links for
            # good; a cloud site's holder does while it holds
            routing.routes = lib.optionals (!hcloud) (lib.concatMap (link:
                map (range: {
                  to = range;
                  dev = link.name;
                  src = node.ipv4;
                })
                link.routes)
              links);
          };
          firewall = {
            allowedUDPPorts = map (link: link.port) links;
            # Rendered only when another service filters forwarding:
            # the shared forward table and this service's table are the
            # allowlist.
            extraForwardRules = ''
              iifname "${node.interface}" oifname ${quoted linkNames} accept comment "site: to a linked site"
              iifname ${quoted linkNames} oifname "${node.interface}" accept comment "site: from a linked site"
            '';
            # the link's own sets judge its senders
            extraReversePathFilterRules = ''
              iifname ${quoted linkNames} accept
            '';
          };
        };

        # the holder's routes are the decider's, not IfState's
        clanServices.networking.owners.site-gateway.routes = lib.optional hcloud {proto = holderProto;};

        # A gateway forwards between the site's node link and its links,
        # and nothing else (the pairs with the pod links are the
        # cluster's).
        clanServices.guards = {
          forwarding.ipv4 = true;
          forward = {
            groups = {
              site-node = [node.interface];
              site-links = linkNames;
            };
            allow = [
              {
                from = "site-node";
                to = "site-links";
              }
              {
                from = "site-links";
                to = "site-node";
              }
            ];
          };
        };

        clanServices.siteGateway.${instanceName} = lib.mkIf hcloud {
          hook = lib.getExe hook;
          routes = linked.remote.routes;
        };
        environment.systemPackages = [pkgs.wireguard-tools] ++ lib.optional hcloud hook;
      })
    ]);
  };
in {
  inherit view own nixosModule linkName keyGenerator pskGenerator;
  inherit holderProto holderMetric staticMetric;
}
