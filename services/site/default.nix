# site: the machines that reach each other without a tunnel
# (specs/site.md, D162). One instance is one site: one LAN, or one
# provider network. The service builds no link: the links are netif's.
# It reads each machine's netif export and gives the machine its
# transport facts as the second provider of `node_transport` (schema
# version 2, D58). The kube services read that export and nothing else
# of a site.
#
# Built: kind `lan` (specs/site.md §10 step 2). Kind `hcloud` and the
# role `gateway` are declared and refused at evaluation until their
# steps are built.
{
  clanLib,
  lib,
  ...
}: let
  kinds = ["hcloud" "lan"];
  built = ["lan"];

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
          by Cilium's direct node routes. `hcloud`: one cloud network;
          not built yet, an evaluation error.
        '';
      };
      links = {
        node = lib.mkOption {
          type = lib.types.str;
          example = "lan";
          description = ''
            The netif link, by its logical name, that carries node
            traffic and pods: the LAN card. Every machine of the site
            declares a link of this name in a netif instance, with one
            static address per family. The interface, the addresses and
            the MTU are read from netif's export and never set here.
          '';
        };
        public = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Kind `hcloud` only: the netif link with the routed /64. A
            `lan` site has no public link: setting it is an evaluation
            error.
          '';
        };
      };
      network4 = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "10.0.0.0/16";
        description = ''
          Kind `hcloud` only: the network's IPv4 range, inside which
          the provider checks sources. On a `lan` site nothing is true
          by the link alone (specs/site.md §6): setting it is an
          evaluation error.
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
    addresses = map plain (link.addresses or []);
    v4 = builtins.filter (address: !isV6 address) addresses;
    v6 = builtins.filter (address: isV6 address && !linkLocal address) addresses;
    first = list:
      if list == []
      then null
      else builtins.head list;
  in {
    inherit link;
    count = builtins.length found;
    interface = link.interface or null;
    ipv4 = first v4;
    ipv6 = first v6;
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

  # specs/site.md §7, "Static addresses", and what a `lan` site takes:
  # a list of messages, empty when the machine's facts are usable.
  problems = {
    settings,
    facts,
  }:
    lib.optional (!lib.elem settings.kind built) "kind `${settings.kind}` is not built yet: only `lan` is (specs/site.md §10). The site exports nothing for this machine"
    ++ lib.optional (settings.kind == "lan" && settings.links.public != null) "a `lan` site has no public link: links.public is for kind `hcloud` (specs/site.md §3)"
    ++ lib.optional (settings.kind == "lan" && settings.network4 != null) "a `lan` site sets no network4: nothing is true by the link alone there (specs/site.md §6)"
    ++ lib.optional (facts.count == 0) "no netif instance of this machine declares a link named '${settings.links.node}' (links.node). Declare it in netif: the site builds no link"
    ++ lib.optional (facts.count > 1) "${toString facts.count} netif instances of this machine declare a link named '${settings.links.node}': links.node must name one link"
    ++ lib.optionals (facts.count == 1) (
      lib.optional (facts.interface == null) "the netif link '${settings.links.node}' has no resolved interface name"
      ++ lib.optional facts.dhcp "the netif link '${settings.links.node}' takes its addresses by DHCP: a machine of a site has static addresses (specs/site.md §7, D169)"
      ++ lib.optional (facts.ipv4 == null) "the netif link '${settings.links.node}' has no static IPv4 address: a node address needs both families (D149)"
      ++ lib.optional (facts.ipv6 == null) "the netif link '${settings.links.node}' has no static IPv6 address that is not link-local: a node address needs both families (D149)"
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
    facts = linkFacts {
      inherit exports;
      machineName = machine.name;
      logical = settings.links.node;
    };
    bad = problems {inherit settings facts;};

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
  in {
    # Only a machine whose facts are complete exports: a consumer then
    # names the machine as one without a transport, and this machine's
    # own assertions say why.
    exports = mkExports (lib.optionalAttrs (bad == []) {
      node_transport = {
        schemaVersion = 2;
        inherit (facts) ipv4 ipv6;
        # no routing daemon on a machine of a site (D134)
        asn = null;
        # the LAN address (specs/site.md §4.1)
        endpoint = facts.ipv4;
        interfaces.${facts.interface} = {inherit (facts) mtu;};
        directRoutingDevice = facts.interface;
        # `lan`: nothing is true by the link alone (specs/site.md §6)
        insideRanges = [];
        access = "member";
        site = {
          inherit (settings) kind;
          inherit role;
          prefix6 = null;
        };
      };
    });

    nixosModule = {
      assertions =
        map (message: {
          assertion = false;
          message = "site/${instanceName}: machine '${machine.name}' (role ${role}): ${message}";
        })
        bad
        ++ [
          {
            assertion = drift == [];
            message = "site/${instanceName}: kind, links and network4 are the site's and must be the same on every machine of every role; these differ from ${(builtins.head allSettings).who}: ${lib.concatStringsSep ", " drift}";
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
    description = "The machines that reach each other without a tunnel: a node's transport facts from its netif link, for a cluster with natively routed pods";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["netif"];
      out = ["node_transport"];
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
      description = "A machine that may hold the site's links to other sites, on top of `node` or `host`. Not built yet: an evaluation error.";
      interface = siteInterface;
      perInstance = {
        instanceName,
        machine,
        ...
      }: {
        nixosModule.assertions = [
          {
            assertion = false;
            message = "site/${instanceName}: machine '${machine.name}' holds the role `gateway`, which is not built yet (specs/site.md §10 step 6). Remove the role: a site without a gateway runs its cluster; only traffic to other sites needs one";
          }
        ];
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
