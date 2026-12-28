# site: the machines that reach each other without a tunnel
# (specs/site.md, D162). One instance is one site: one LAN, or one
# provider network. The service builds no link: the links are netif's.
# It reads each machine's netif export and gives the machine its
# transport facts as the second provider of `node_transport` (schema
# version 2, D58). The kube services read that export and nothing else
# of a site.
#
# Built: the kinds `lan` and `hcloud` (specs/site.md §10 steps 2 and 3)
# with one WireGuard link per node for the IPv6 between the nodes of an
# `hcloud` site (./node-link.nix), and the role `gateway` (step 6,
# ./gateway.nix): one WireGuard link per
# linked site, IPv4 only, between the sites whose clusters name one mesh
# group.
{ifstateOverlay}: {
  clanLib,
  lib,
  ...
}: let
  kinds = ["hcloud" "lan"];
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  podBlocks = import ../../lib/kube-cluster/pod-blocks.nix {inherit lib;};
  gateway = import ./gateway.nix {inherit clanLib lib cidr ifstateOverlay;};
  nodeLink = import ./node-link.nix {inherit clanLib lib ifstateOverlay;};

  # An address of a netif link, without its prefix length.
  plain = address: builtins.head (lib.splitString "/" address);
  isV6 = lib.hasInfix ":";
  # fe80::/10: on every link, and never a node address
  linkLocal = address: let
    lower = lib.toLower address;
  in
    lib.any (prefix: lib.hasPrefix prefix lower) ["fe8" "fe9" "fea" "feb"];

  # Instance settings, the same on every role: a site has one kind and
  # one node link whatever a machine's role is (asserted).
  siteInterface = {lib, ...}: {
    options = {
      kind = lib.mkOption {
        type = lib.types.enum kinds;
        example = "lan";
        description = ''
          What the site is (specs/site.md §2). `lan`: one switch or
          VLAN (on-prem, a home LAN, dedicated servers on a private
          switch, one machine alone); pods are routed between the nodes
          by Cilium's direct node routes. `hcloud`: one cloud provider's
          private network, routed by the provider and IPv4 only, beside
          a public card with a routed /64 per machine; the provider
          routes each node's IPv4 pod block, IPv6 pods take public
          addresses of their node's /64, and every node writes its own
          pod blocks.
        '';
      };
      links = {
        node = lib.mkOption {
          type = lib.types.str;
          example = "lan";
          description = ''
            The netif link, by its logical name, that carries node
            traffic and IPv4 pods: the LAN card, or the private card of
            an `hcloud` site. Every machine of the site declares a link
            of this name in a netif instance, with static addresses: one
            per family on a `lan` site, an IPv4 address inside
            `network4` on an `hcloud` site. The interface, the addresses
            and the MTU are read from netif's export and never set here.
          '';
        };
        public = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Kind `hcloud` only, and required there: the netif link
            with the machine's routed /64, by its logical name. Its
            first static IPv6 address that is not link-local, with the
            prefix length 64, is the node's IPv6 address; IPv6 pods take
            the /80 numbered 1 of that /64. A `lan` site has no public
            link: setting it is an evaluation error.
          '';
        };
      };
      network4 = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "10.0.0.0/16";
        description = ''
          Kind `hcloud` only, and required there: the network's IPv4
          range, inside which the provider checks sources. Every node
          address on `links.node` lies inside it, and so does the IPv4
          pod range of the site's cluster. On a `lan` site nothing is
          true by the link alone (specs/site.md §6): setting it is an
          evaluation error.
        '';
      };
    };
  };

  # What a gateway adds to the site's settings (specs/site.md §3, §5).
  gatewayInterface = {lib, ...}: {
    imports = [siteInterface];
    options = {
      endpoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "2001:db8::10";
        description = ''
          The address a gateway of another site dials this one at: an IP
          literal of either family, never a host name. Null: the
          machine's public IPv6 address on an `hcloud` site; on a `lan`
          site the gateway then only dials (it may sit behind a NAT),
          which needs an endpoint on the other end of each link.
        '';
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 51820;
        description = ''
          The first UDP port of the site's links. The link to each
          linked site listens on its own port, counted from this one in
          the order of the sites' names. The same on every gateway of
          the site. Open to every sender: WireGuard answers no packet
          that carries no key of the link.
        '';
      };
      underlayMtu = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1360 9000);
        default = null;
        description = ''
          The MTU of the path the links are dialled over. Null: the
          public link's on an `hcloud` site, the node link's on a `lan`
          site. A link's MTU is the smaller underlay of its two ends
          less 80, as on every WireGuard link here (DP-F16).
        '';
      };
    };
  };

  # What one machine's netif export says about the site's node link.
  # The link is looked up by its logical name over every netif instance
  # of the machine (netif refuses one interface in two instances).
  linkFacts = {
    exports,
    machineName,
    logical,
  }: let
    found = lib.concatMap (
      value: lib.optional ((value.netif.links or {}) ? ${logical}) value.netif.links.${logical}
    ) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == machineName) exports));
    link =
      if found == []
      then null
      else builtins.head found;
    addresses = link.addresses or [];
    v4 = builtins.filter (address: !isV6 address) addresses;
    v6 = builtins.filter (address: isV6 address && !linkLocal address) addresses;
    first = list:
      if list == []
      then null
      else builtins.head list;
    orNull = f: value:
      if value == null
      then null
      else f value;
  in {
    inherit link;
    count = builtins.length found;
    interface = link.interface or null;
    ipv4 = orNull plain (first v4);
    ipv6 = orNull plain (first v6);
    # the prefix lengths the two addresses are declared with
    length4 = orNull cidr.prefixOf (first v4);
    length6 = orNull cidr.prefixOf (first v6);
    dhcp = (link.dhcp4 or false) || (link.dhcp6 or false);
    # The path MTU when netif declares one, else the link's MTU, else
    # Ethernet's (the kernel's default on a link netif sets no MTU on;
    # routed-fabric reads the same three in the same order, N17).
    mtu =
      if (link.pathMtu or null) != null
      then link.pathMtu
      else if (link.mtu or null) != null
      then link.mtu
      else 1500;
  };

  validRange4 = range: let
    parsed = builtins.tryEval ((cidr.parse range).family == 4);
  in
    parsed.success && parsed.value;

  # What a link of the site must be, whatever it carries: declared once,
  # resolved, static. `setting` names the option for the message.
  linkProblems = {
    setting,
    logical,
    facts,
  }:
    lib.optional (facts.count == 0) "no netif instance of this machine declares a link named '${logical}' (${setting}). Declare it in netif: the site builds no link"
    ++ lib.optional (facts.count > 1) "${toString facts.count} netif instances of this machine declare a link named '${logical}': ${setting} must name one link"
    ++ lib.optionals (facts.count == 1) (
      lib.optional (facts.interface == null) "the netif link '${logical}' has no resolved interface name"
      ++ lib.optional facts.dhcp "the netif link '${logical}' takes its addresses by DHCP: a machine of a site has static addresses (specs/site.md §7, D169)"
    );

  # specs/site.md §7: a list of messages, empty when the machine's
  # facts are usable. `node` and `public` are the facts of the two links
  # (`public` is null when the site names none).
  problems = {
    settings,
    node,
    public,
  }: let
    logical = settings.links.node;
    usable = facts: facts != null && facts.count == 1;
  in
    linkProblems {
      setting = "links.node";
      inherit logical;
      facts = node;
    }
    ++ lib.optional (usable node && node.ipv4 == null) "the netif link '${logical}' has no static IPv4 address: a node address needs both families (D149)"
    ++ (
      if settings.kind == "lan"
      then
        lib.optional (settings.links.public != null) "a `lan` site has no public link: links.public is for kind `hcloud` (specs/site.md §3)"
        ++ lib.optional (settings.network4 != null) "a `lan` site sets no network4: nothing is true by the link alone there (specs/site.md §6)"
        ++ lib.optional (usable node && node.ipv6 == null) "the netif link '${logical}' has no static IPv6 address that is not link-local: a node address needs both families (D149)"
      else
        # kind `hcloud` (specs/site.md §7, "`hcloud` links", "`hcloud` size")
        lib.optional (settings.links.public == null) "an `hcloud` site names its public link: set links.public to the netif link with the machine's routed /64 (specs/site.md §3)"
        ++ lib.optional (settings.links.public == logical) "links.public and links.node name one link ('${logical}'): the private network of an `hcloud` site carries no IPv6, the routed /64 is on another card"
        ++ lib.optional (settings.network4 == null) "an `hcloud` site names its network: set network4 to the network's IPv4 range (specs/site.md §3)"
        ++ lib.optional (settings.network4 != null && !validRange4 settings.network4) "network4 '${settings.network4}' is no IPv4 range"
        ++ lib.optional (
          usable node && node.ipv4 != null && settings.network4 != null && validRange4 settings.network4 && !(cidr.contains settings.network4 "${node.ipv4}/32")
        ) "the node address ${node.ipv4} on '${logical}' lies outside network4 ${settings.network4}: the provider checks sources inside the network's range only (specs/site.md §6)"
        # D170: the IPv4 pod block is numbered by the host part of the
        # address in a node subnet of a /24 at most
        ++ lib.optional (
          usable node && node.length4 != null && node.length4 < 24
        ) "the node address ${node.ipv4}/${toString node.length4} on '${logical}' is in a subnet wider than a /24: a node's IPv4 pod block is numbered by the host part of its address, which then no longer names one node (specs/site.md §4.2, §7)"
        ++ lib.optionals (settings.links.public != null && settings.links.public != logical) (
          linkProblems {
            setting = "links.public";
            logical = settings.links.public;
            facts = public;
          }
          ++ lib.optional (
            usable public && (public.ipv6 == null || public.length6 != 64)
          ) "the netif link '${settings.links.public}' (links.public) has no static /64: a node of an `hcloud` site takes its IPv6 address and its IPv6 pod block from its own routed /64 (specs/site.md §7)"
        )
    );

  mkPerInstance = role: {
    instanceName,
    settings,
    machine,
    roles,
    exports,
    mkExports,
    ...
  }: let
    factsOf = machineName: logical:
      linkFacts {inherit exports machineName logical;};
    facts = factsOf machine.name settings.links.node;
    hcloud = settings.kind == "hcloud";
    public =
      if hcloud && settings.links.public != null
      then factsOf machine.name settings.links.public
      else null;
    bad = problems {
      inherit settings public;
      node = facts;
    };

    # D170: two nodes of an `hcloud` site with one host part would write
    # one IPv4 pod block. Every `node` of the site is compared, also the
    # ones in another /24 of the network: the number is the last octet.
    hostParts = lib.groupBy (entry: toString entry.number) (
      lib.concatMap (
        machineName: let
          address = (factsOf machineName settings.links.node).ipv4;
        in
          lib.optional (address != null) {
            inherit machineName address;
            number = podBlocks.number address;
          }
      ) (builtins.attrNames (roles.node.machines or {}))
    );
    sharedHostParts = lib.optionalAttrs hcloud (lib.filterAttrs (_: entries: builtins.length entries > 1) hostParts);

    # One site, one kind and one node link: every machine of every role
    # sets the same instance settings.
    allSettings = lib.concatLists (
      lib.mapAttrsToList (
        roleName: r:
          lib.mapAttrsToList (machineName: m: {
            who = "${roleName}/${machineName}";
            value = {inherit (m.settings) kind links network4;};
          }) (r.machines or {})
      )
      roles
    );
    drift = lib.unique (map (entry: entry.who) (builtins.filter (entry: entry.value != (builtins.head allSettings).value) allSettings));

    isNode = (roles.node.machines or {}) ? ${machine.name};
    isHost = (roles.host.machines or {}) ? ${machine.name};

    # specs/site.md §5: the sites this one is linked to, what they own
    # and this machine's links to them (none unless it is a gateway).
    linked = gateway.view {
      inherit exports instanceName roles settings factsOf;
      machineName = machine.name;
    };
    # specs/site.md §4.3 (D259): this node's link to the other nodes of
    # an `hcloud` site, for IPv6. null on any other machine.
    link6 =
      if !hcloud || !isNode || settings.links.public == null
      then null
      else
        nodeLink.view {
          inherit instanceName;
          machineName = machine.name;
          nodes = lib.mapAttrs (_: node: node // {block6 = podBlocks.block6 (podBlocks.prefix6Of node.ipv6);}) (
            lib.filterAttrs (_: node: node.ipv4 != null && node.ipv6 != null) (lib.mapAttrs (name: _: {
              inherit (factsOf name settings.links.node) ipv4 mtu;
              inherit (factsOf name settings.links.public) ipv6;
            }) (roles.node.machines or {}))
          );
        };
    siteFacts = {
      inherit (settings) kind;
      nodeLink6 =
        if link6 == null
        then null
        else {inherit (link6) name port ranges;};
      inherit role;
      gatewayLinks = map (link: link.name) linked.links;
      remote = {inherit (linked.remote) nodes pods;};
    };
  in {
    # Only a machine whose facts are complete exports: a consumer then
    # names the machine as one without a transport, and this machine's
    # own assertions say why.
    exports = mkExports (lib.optionalAttrs (bad == []) {
      node_transport =
        {
          schemaVersion = 2;
          # no routing daemon on a machine of a site (D134)
          asn = null;
          access = "member";
          directRoutingDevice = facts.interface;
        }
        // (
          if hcloud
          then {
            # the address on the private card, and the public one of the
            # machine's routed /64 (specs/site.md §4.1)
            inherit (facts) ipv4;
            inherit (public) ipv6;
            endpoint = public.ipv6;
            interfaces =
              {
                ${facts.interface} = {inherit (facts) mtu;};
                ${public.interface} = {inherit (public) mtu;};
              }
              // lib.optionalAttrs (link6 != null) {${link6.name} = {inherit (link6) mtu;};}
              // linked.interfaces;
            # the provider drops a source of its network that the sender
            # does not own (specs/site.md §6)
            insideRanges = [settings.network4];
            site = siteFacts // {prefix6 = podBlocks.prefix6Of public.ipv6;};
          }
          else {
            inherit (facts) ipv4 ipv6;
            # the LAN address (specs/site.md §4.1)
            endpoint = facts.ipv4;
            interfaces = {${facts.interface} = {inherit (facts) mtu;};} // linked.interfaces;
            # `lan`: nothing is true by the link alone (specs/site.md §6)
            insideRanges = [];
            site = siteFacts // {prefix6 = null;};
          }
        );
    });

    nixosModule = {
      imports = lib.optionals (bad == []) [
        (nodeLink.nixosModule {
          inherit instanceName;
          link = link6;
        })
        (gateway.nixosModule {
          inherit instanceName linked;
          machineName = machine.name;
          node = facts;
        })
      ];
      assertions =
        map (message: {
          assertion = false;
          message = "site/${instanceName}: machine '${machine.name}' (role ${role}): ${message}";
        })
        bad
        ++ map (message: {
          assertion = false;
          message = "site/${instanceName}: ${message}";
        })
        linked.problems
        ++ [
          {
            assertion = drift == [];
            message = "site/${instanceName}: kind, links and network4 are the site's and must be the same on every machine of every role; these differ from ${(builtins.head allSettings).who}: ${lib.concatStringsSep ", " drift}";
          }
          {
            assertion = sharedHostParts == {};
            message = "site/${instanceName}: nodes of an `hcloud` site share the host part of their address on '${settings.links.node}', so they would write one IPv4 pod block (specs/site.md §4.2, D170): ${
              lib.concatStringsSep "; " (
                lib.mapAttrsToList (number: entries: "host part ${number}: ${lib.concatMapStringsSep ", " (entry: "${entry.machineName} (${entry.address})") entries}") sharedHostParts
              )
            }. Give every node of the site its own last octet";
          }
          {
            # a node already exports its transport; `host` is for a
            # machine that is no node (specs/site.md §3)
            assertion = !(isNode && isHost);
            message = "site/${instanceName}: machine '${machine.name}' holds the roles `node` and `host`: `host` is a machine of the site that is no node";
          }
        ];
    };
  };
in {
  _class = "clan.service";
  manifest = {
    name = "site";
    description = "The machines that reach each other without a tunnel (one LAN, or one cloud network): a node's transport facts from its netif links, for a cluster with natively routed pods";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["netif" "kube_cluster" "site_gateway" "floating_ip"];
      out = ["node_transport" "site_gateway"];
    };
  };

  roles = {
    node = {
      description = "A machine that is, or may become, a node of the site's cluster. It exports its transport facts (`node_transport`).";
      interface = siteInterface;
      perInstance = mkPerInstance "node";
    };
    host = {
      description = "A machine on the site's network that is no node: the monitoring server, a machine pods push to. It exports its addresses with the access `member`.";
      interface = siteInterface;
      perInstance = mkPerInstance "host";
    };
    gateway = {
      description = "A machine that may hold the site's links to other sites, on top of `node` or `host`: one WireGuard link per linked site, IPv4 only. It exports `site_gateway`.";
      interface = gatewayInterface;
      perInstance = {
        instanceName,
        settings,
        machine,
        roles,
        exports,
        mkExports,
        ...
      }: let
        factsOf = machineName: logical:
          linkFacts {inherit exports machineName logical;};
        own = gateway.own {
          inherit exports instanceName roles settings factsOf;
          machineName = machine.name;
        };
        member = ((roles.node.machines or {}) // (roles.host.machines or {})) ? ${machine.name};
      in {
        exports = mkExports (lib.optionalAttrs own.usable {site_gateway = own.export;});
        nixosModule.assertions =
          [
            {
              assertion = member;
              message = "site/${instanceName}: machine '${machine.name}' holds the role `gateway` and neither `node` nor `host`: a gateway is a machine of the site (specs/site.md §3)";
            }
          ]
          ++ map (message: {
            assertion = false;
            message = "site/${instanceName}: gateway '${machine.name}': ${message}";
          })
          own.problems;
      };
    };
  };

  # specs/site.md §7, "One site per machine".
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = let
      memberOf = builtins.filter (
        instanceName: lib.any (role: (role.machines or {}) ? ${machine.name}) (builtins.attrValues instances.${instanceName}.roles)
      ) (builtins.attrNames instances);
    in {
      assertions = [
        {
          assertion = builtins.length memberOf <= 1;
          message = "site: machine '${machine.name}' is a member of ${toString (builtins.length memberOf)} sites (${lib.concatStringsSep ", " memberOf}): a machine is in one site (specs/site.md §7)";
        }
      ];
    };
  };
}
