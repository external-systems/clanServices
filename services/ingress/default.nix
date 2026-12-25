# The `ingress` clan service (specs/ingress.md; D182 to D212): the public
# front door on entry machines, whole without Kubernetes (D208).
#
# Step 2 of its build plan: the options, the exports and the evaluation
# errors of an instance without a cluster. NOTHING RUNS YET: Traefik, the
# certificates and the firewall are step 3. The options of a later step
# come with that step, so no option here is without effect by surprise.
#
# Roles:
#   entry    a machine that takes the instance's public traffic
#   backend  names endpoints of a machine that no clan service exports
{clanLib, ...}: {lib, ...}: let
  inherit (lib) mkOption types;
  ip = import ../../lib/ip.nix {inherit lib;};
  isV6 = lib.hasInfix ":";
  plain = address: builtins.head (lib.splitString "/" address);
  # one spelling per address, so two spellings compare equal
  canonical = address:
    if isV6 address
    then ip.normalizeIpv6 address
    else if ip.isIpv4 address
    then address
    else null;
  duplicates = list: lib.attrNames (lib.filterAttrs (_: found: builtins.length found > 1) (lib.groupBy (x: x) list));
  quoted = lib.concatMapStringsSep ", " (x: "'${x}'");
  isLayer4 = endpoint: lib.elem endpoint.protocol ["tcp" "udp"];

  # The machine's own address in one family: the one on the link with
  # the default route, as netif exports it. null: none, or by DHCP.
  nodeAddress = exports: machineName: v6: let
    links = lib.concatMap (value: builtins.attrValues (value.netif.links or {})) (
      builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == machineName) exports)
    );
    public = builtins.filter (link: link.gatewayInMain) links;
    found = builtins.filter (a: isV6 a == v6 && !lib.hasPrefix "fe80:" (lib.toLower a)) (lib.concatMap (link: link.addresses) public);
  in
    if found == []
    then null
    else plain (builtins.head found);

  # Every endpoint any service of the clan exports, with its machine.
  allEndpoints = exports:
    lib.concatLists (lib.mapAttrsToList (key: value:
      lib.mapAttrsToList (name: endpoint: endpoint // {inherit name;} // {machine = (clanLib.parseScope key).machineName;})
      (value.ingress_backend.endpoints or {})) (clanLib.selectExports (_: true) exports));

  # The address a machine is dialled at from another one: the site's or
  # the fabric's.
  transportAddress = exports: machineName:
    lib.findFirst (address: address != null) null (
      lib.concatMap (value: [(value.node_transport.ipv4 or null) (value.node_transport.ipv6 or null)])
      (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == machineName) exports))
    );
in {
  _class = "clan.service";
  manifest = {
    name = "ingress";
    description = "The public front door on entry machines, for host services with or without a cluster. In development: options and exports only, nothing runs yet";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["netif" "node_transport" "ingress_backend"];
      out = ["ingress" "ingress_backend"];
    };
  };

  roles.entry = {
    description = "A machine that takes the instance's public traffic";
    interface.options = {
      addresses = lib.genAttrs ["ipv4" "ipv6"] (family:
        mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["node"];
          description = "Public ${
            if family == "ipv4"
            then "IPv4"
            else "IPv6"
          } addresses: `node` (the machine's own, on netif's link with the default route) or an address. Both families empty: every address of the machine, for the only instance on it.";
        });
      entryPoints = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            port = mkOption {
              type = types.port;
              description = "The public port.";
            };
            protocol = mkOption {
              type = types.enum ["tcp" "udp"];
              default = "tcp";
              description = "The port's protocol.";
            };
            addresses = mkOption {
              type = types.nullOr (types.listOf types.str);
              default = null;
              description = "The instance's addresses this entry point listens on, written as in `addresses`. Null: all. Two entry points may have one port on different addresses (specs/ingress.md §8).";
            };
          };
        });
        default = {};
        example = {
          postgres.port = 5432;
        };
        description = "Layer-4 entry points beside HTTP (80) and HTTPS (443), which every instance has.";
      };
      tags = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["public"];
        description = "Names a backend may ask for instead of the instance's name.";
      };
      dns.zones = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            names = mkOption {
              type = types.listOf types.str;
              default = ["*" "@"];
              description = "Record names; `@` is the apex, which a wildcard does not cover.";
            };
            proxied = mkOption {
              type = types.bool;
              default = false;
              description = "The records go through the DNS provider's proxy.";
            };
          };
        });
        default = {};
        description = "Zones whose records point at the instance. Exported only: an infra clan writes them (D204).";
      };
      acme = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            email = mkOption {
              type = types.str;
              description = "The ACME account's contact.";
            };
            server = mkOption {
              type = types.str;
              default = "https://acme-v02.api.letsencrypt.org/directory";
              description = "The issuer's directory.";
            };
            challenge = mkOption {
              type = types.enum ["tls-alpn" "dns"];
              default = "tls-alpn";
              description = "`tls-alpn`: the issuer checks port 443, no DNS token. `dns`: for a wildcard, or where DNS lists several machines (D211).";
            };
            dnsProvider = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "cloudflare";
              description = "Traefik's name of the DNS provider, with `dns`.";
            };
          };
        });
        default = null;
        description = "Traefik's own ACME client on each entry machine. Null: none.";
      };
      certificates = {
        default = mkOption {
          type = types.enum ["acme" "var"];
          default = "acme";
          description = "Where a hostname's certificate comes from: `acme`, or `var`, a clan var.";
        };
        names = mkOption {
          type = types.attrsOf (types.enum ["acme" "var"]);
          default = {};
          example = {"*.example.com" = "var";};
          description = "The source for one hostname or one wildcard, instead of the default. An exact name wins over a wildcard.";
        };
      };
      limits.timeouts.read = mkOption {
        type = types.ints.unsigned;
        default = 60;
        description = "Seconds a whole request may take to arrive, for every site of the instance; 0 is no limit. An endpoint with a longer `readTimeout` is an evaluation error.";
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      roles,
      exports,
      mkExports,
      ...
    }: let
      entries = builtins.attrNames roles.entry.machines;
      resolve = v6: entry: {
        inherit entry;
        kind =
          if entry == "node"
          then "node"
          else "address";
        address =
          if entry == "node"
          then nodeAddress exports machine.name v6
          else entry;
      };
      resolved = {
        ipv4 = map (resolve false) settings.addresses.ipv4;
        ipv6 = map (resolve true) settings.addresses.ipv6;
      };
      written = settings.addresses.ipv4 ++ settings.addresses.ipv6;
      wide = written == [];

      mine = builtins.filter (e: e.instance == instanceName || (e.tag != null && lib.elem e.tag settings.tags)) (allEndpoints exports);
      where = e: "endpoint '${e.name}' of machine '${e.machine}'";
      hostnames = lib.unique (lib.concatMap (e: e.hostnames) mine);

      parentOf = name: "*." + lib.concatStringsSep "." (builtins.tail (lib.splitString "." name));
      sourceOf = name: settings.certificates.names.${name} or settings.certificates.names.${parentOf name} or settings.certificates.default;
      terminated = lib.unique (lib.concatMap (e: lib.optionals (e.tls == "terminate" && !isLayer4 e) e.hostnames) mine);
      # a name in `certificates.names` with the source ACME is ordered as
      # it is written: a wildcard there is a wildcard certificate
      ordered = lib.unique (builtins.filter (name: sourceOf name == "acme") terminated ++ builtins.attrNames (lib.filterAttrs (_: source: source == "acme") settings.certificates.names));
      wildcards = builtins.filter (lib.hasPrefix "*.") ordered;

      # what an entry point listens on: port, protocol and address, the
      # address in one spelling ("*" for a machine-wide instance)
      publicPorts =
        {
          web = {
            port = 80;
            protocol = "tcp";
            addresses = null;
          };
          websecure = {
            port = 443;
            protocol = "tcp";
            addresses = null;
          };
        }
        // settings.entryPoints;
      canonicalOf = entry: let
        found = map (r: r.address) (builtins.filter (r: r.entry == entry && r.address != null) (resolved.ipv4 ++ resolved.ipv6));
      in
        map (address: let
          c = canonical address;
        in
          if c == null
          then address
          else c)
        found;
      listens = point:
        map (address: "${point.protocol} ${toString point.port} on ${address}") (
          if wide
          then ["*"]
          else
            lib.unique (lib.concatMap canonicalOf (
              if point.addresses == null
              then written
              else point.addresses
            ))
        );

      problems =
        map (_r: "`addresses`: \"node\", but netif gives machine '${machine.name}' no static address of that family on its link with the default route")
        (builtins.filter (r: r.address == null) (resolved.ipv4 ++ resolved.ipv6))
        ++ map (a: "`addresses.ipv4`: '${a}' is not \"node\" and no IPv4 address")
        (builtins.filter (a: a != "node" && !ip.isIpv4 a) settings.addresses.ipv4)
        ++ map (a: "`addresses.ipv6`: '${a}' is not \"node\" and no IPv6 address")
        (builtins.filter (a: a != "node" && (!isV6 a || canonical a == null)) settings.addresses.ipv6)
        ++ map (name: "entry point '${name}' has the name of a built-in one: web (80) and websecure (443) are always there")
        (builtins.filter (name: lib.elem name ["web" "websecure"]) (builtins.attrNames settings.entryPoints))
        ++ lib.concatLists (lib.mapAttrsToList (name: point:
            map (a: "entry point '${name}' names the address '${a}', which is not in the instance's `addresses`")
            (builtins.filter (a: !lib.elem a written) (
              if point.addresses == null
              then []
              else point.addresses
            )))
          settings.entryPoints)
        ++ map (l: "two entry points listen on ${l}") (duplicates (lib.concatMap listens (builtins.attrValues publicPorts)))
        # --- certificates
        ++ lib.optional (ordered != [] && settings.acme == null) "no certificate for ${quoted ordered}: set `acme`, or give the name the source \"var\" in `certificates`"
        ++ lib.optionals (settings.acme != null) (
          lib.optional (settings.acme.challenge == "dns" && settings.acme.dnsProvider == null) "`acme.challenge = \"dns\"` needs `acme.dnsProvider`"
          ++ lib.optionals (settings.acme.challenge == "tls-alpn" && ordered != []) (
            lib.optional (wildcards != []) "an issuer gives no wildcard certificate (${quoted wildcards}) over port 443: use `acme.challenge = \"dns\"`, or the source \"var\""
            ++ lib.optional (builtins.length entries > 1 && (wide || lib.elem "node" written)) "DNS lists ${toString (builtins.length entries)} entry machines, and the issuer's check over port 443 may reach one that did not order: use `acme.challenge = \"dns\"`, or the source \"var\""
          )
          ++ lib.optional (ordered != [] && builtins.length entries > 5) "more than five entry machines each order the same certificate, and Let's Encrypt gives five a week: use the source \"var\""
        )
        # --- backends
        ++ lib.concatMap (e:
          lib.optional (e.port == 0) "${where e} has no port"
          ++ lib.optional (e.instance != null && e.tag != null) "${where e} names an instance and a tag: give one"
          ++ lib.optional (!isLayer4 e && e.hostnames == []) "${where e} speaks ${e.protocol} and has no hostname"
          ++ lib.optional (isLayer4 e && e.entryPoint == null) "${where e} speaks ${e.protocol} and names no `entryPoint`"
          ++ lib.optional (!isLayer4 e && e.entryPoint != null) "${where e} speaks ${e.protocol}: `entryPoint` is for tcp and udp"
          ++ lib.optional (isLayer4 e && e.entryPoint != null && !(settings.entryPoints ? ${e.entryPoint})) "${where e} wants the entry point '${e.entryPoint}', which the instance does not declare"
          ++ lib.optional (isLayer4 e && settings.entryPoints ? ${toString e.entryPoint} && settings.entryPoints.${e.entryPoint}.protocol != e.protocol) "${where e} speaks ${e.protocol}, and the entry point '${e.entryPoint}' is ${settings.entryPoints.${e.entryPoint}.protocol}"
          ++ lib.optional (e.tls == "passthrough" && (e.path != "/" || isLayer4 e)) "${where e}: with TLS passthrough Traefik sees the hostname only, so it takes no path and needs an HTTP protocol"
          ++ lib.optional (e.readTimeout != null && settings.limits.timeouts.read != 0 && e.readTimeout > settings.limits.timeouts.read) "${where e} needs ${toString e.readTimeout} s for a request, the instance allows ${toString settings.limits.timeouts.read}: raise `limits.timeouts.read` (for every site of the instance), or give it an instance of its own"
          ++ lib.optional (e.machine != machine.name && e.address == null && transportAddress exports e.machine == null) "${where e} is on another machine and has no address this one can dial: set its `address`, or put both machines in a `site`")
        mine
        # The same endpoint name on several machines is one backend with
        # several servers; two names on one place are a conflict.
        ++ map (place: "two backends want ${place}") (duplicates (map (claim: claim.place) (lib.unique (lib.concatMap (e:
            map (place: {
              inherit place;
              inherit (e) name;
            }) (
              if isLayer4 e
              then lib.optional (e.entryPoint != null) "the entry point '${e.entryPoint}'"
              else map (h: "${h}${e.path}") e.hostnames
            ))
          mine))))
        ++ map (h: "'${h}' is passed through by one backend and terminated for another") (lib.intersectLists terminated (lib.concatMap (e: lib.optionals (e.tls == "passthrough") e.hostnames) mine));
    in {
      exports = mkExports {
        ingress = {
          instance = instanceName;
          inherit (settings) tags;
          hostnames = lib.sort builtins.lessThan hostnames;
          dns = {
            inherit (settings.dns) zones;
            targets =
              lib.mapAttrs (_: list:
                map (r: {
                  inherit (r) kind;
                  address = plain r.address;
                }) (builtins.filter (r: r.address != null) list))
              resolved;
          };
        };
      };

      nixosModule = {
        assertions =
          map (problem: {
            assertion = false;
            message = "ingress/${instanceName}: machine '${machine.name}': ${problem}";
          })
          problems;
        warnings = ["ingress/${instanceName}: in development (specs/ingress.md §15): this service checks its settings and exports them, and runs nothing yet"];
      };
    };
  };

  roles.backend = {
    description = "Endpoints of a machine that no clan service exports";
    interface.options.endpoints = mkOption {
      type = types.attrsOf (types.submodule (import ./endpoint-options.nix {inherit lib;}));
      default = {};
      description = "What this machine asks to have fronted, by name. An endpoint without `instance` and `tag` goes to the instance of this role.";
    };
    perInstance = {
      instanceName,
      settings,
      mkExports,
      ...
    }: {
      exports = mkExports {
        ingress_backend.endpoints =
          lib.mapAttrs (_: endpoint:
            endpoint
            // lib.optionalAttrs (endpoint.instance == null && endpoint.tag == null) {instance = instanceName;})
          settings.endpoints;
      };
      nixosModule = {};
    };
  };

  # What one instance cannot see: the machine's instances together, and
  # an endpoint nobody fronts.
  perMachine = {
    instances,
    machine,
    exports,
    ...
  }: {
    nixosModule = let
      entries = lib.filterAttrs (_: i: i.roles ? entry && i.roles.entry.machines ? ${machine.name}) instances;
      settingsOf = i: i.roles.entry.machines.${machine.name}.settings;
      addressesOf = i: let
        s = settingsOf i;
        of = v6: entry:
          if entry == "node"
          then nodeAddress exports machine.name v6
          else entry;
        found = builtins.filter (a: a != null) (map (of false) s.addresses.ipv4 ++ map (of true) s.addresses.ipv6);
      in
        lib.unique (map (a: let
            c = canonical (plain a);
          in
            if c == null
            then a
            else c)
          found);
      wideOnes = builtins.attrNames (lib.filterAttrs (_: i: addressesOf i == []) entries);
      shared = duplicates (lib.concatMap addressesOf (builtins.attrValues entries));

      fronts = lib.concatMap (value: let
        e = value.ingress or {};
      in
        lib.optionals ((e.instance or "") != "") ([e.instance] ++ map (t: "tag ${t}") e.tags)) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "ingress") exports));
      orphan = e:
        if e.instance == null && e.tag == null
        then "names no `instance` and no `tag`"
        else if e.instance != null && !lib.elem e.instance fronts
        then "names the instance '${e.instance}', which has no entry machine"
        else if e.instance == null && !lib.elem "tag ${e.tag}" fronts
        then "names the tag '${e.tag}', which no instance carries"
        else null;
    in {
      assertions =
        [
          {
            assertion = builtins.length (builtins.attrNames entries) < 2 || wideOnes == [];
            message = "ingress: machine '${machine.name}': ${quoted wideOnes} listens on every address and is not the only instance here: set its `addresses`";
          }
          {
            assertion = shared == [];
            message = "ingress: machine '${machine.name}': two instances have the address ${quoted shared}, and both serve ports 80 and 443 on it";
          }
        ]
        ++ map (e: {
          assertion = orphan e == null;
          message = "ingress: endpoint '${e.name}' of machine '${e.machine}' ${toString (orphan e)}";
        }) (allEndpoints exports);
    };
  };
}
