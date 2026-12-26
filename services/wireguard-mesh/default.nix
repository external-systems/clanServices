# `wireguard-mesh`: a private network between hosts that share none
# (specs/wireguard-mesh.md; D226, D227). Every peer links to every hub;
# machines of one LAN also link directly. No cluster runs over it.
{
  clanLib,
  directory,
  lib,
  ...
}: let
  ip = import ../../lib/ip.nix {inherit lib;};
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  wireguard = import ../../lib/wireguard.nix;

  quoted = lib.concatMapStringsSep ", " (x: "'${x}'");
  isV6 = lib.hasInfix ":";
  interfaceOf = instanceName: settings:
    if settings.interface == null
    then "wg-${instanceName}"
    else settings.interface;
  generatorsOf = instanceName: {
    key = "wireguard-mesh-${instanceName}";
    ula = "wireguard-mesh-${instanceName}-ula";
    node4 = "wireguard-mesh-${instanceName}-node4";
    node6 = "wireguard-mesh-${instanceName}-node6";
  };
  public = {
    generator,
    file,
    machine ? null,
    default,
  }:
    clanLib.getPublicValue {
      inherit default file generator machine;
      flake = directory;
    };
  trimmed = value:
    if value == null
    then null
    else lib.trim value;

  # A machine's addresses on the mesh, or null while it has none: the
  # clan CLI evaluates the exports before it makes the vars.
  addressesOf = instanceName: name: settings: let
    generators = generatorsOf instanceName;
    of = family: generator:
      if settings.${family} != null
      then settings.${family}
      else
        trimmed (public {
          inherit generator;
          file = family;
          machine = name;
          default = null;
        });
  in {
    ipv4 = of "ipv4" generators.node4;
    ipv6 = of "ipv6" generators.node6;
  };

  # Who links to whom, who dials whom, and from where.
  topologyOf = {
    exports,
    roles,
  }: let
    hubs = lib.mapAttrs (_: m: m.settings) (roles.hub.machines or {});
    peers = lib.mapAttrs (_: m: m.settings // {relay = false;}) (roles.peer.machines or {});
    members = peers // hubs;
    names = builtins.attrNames members;
    isHub = name: hubs ? ${name};
    # [{ name; address; }]: the LANs a machine is on, by hand or from the
    # `site` it is in
    lansOf = name: let
      inherit (members.${name}) lan;
      sites = lib.concatLists (lib.mapAttrsToList (key: value: let
        transport = value.node_transport or {};
      in
        lib.optional ((transport.site or null) != null && transport.ipv4 != null) {
          name = "site ${(clanLib.parseScope key).instanceName}";
          address = transport.ipv4;
        }) (clanLib.selectExports (scope: scope.machineName == name) exports));
    in
      lib.optional (lan.name != null) {inherit (lan) address name;} ++ sites;
    # the LAN both are on, as `to` is on it; one with an address first
    sharedLan = from: to: let
      shared = builtins.filter (l: lib.any (m: m.name == l.name) (lansOf from)) (lansOf to);
    in
      lib.findFirst (l: l.address != null) (lib.findFirst (_: true) null shared) shared;
    linked = a: b: a != b && (isHub a || isHub b || sharedLan a b != null);
    overLan = from: to: let
      lan = sharedLan from to;
    in
      lan != null && lan.address != null;
    # where `from` dials `to`; null: it cannot
    dialled = from: to:
      if overLan from to
      then (sharedLan from to).address
      else members.${to}.endpoint;
    # the addresses `from` dials `to` from; empty: nobody knows
    dialsFrom = from: to: let
      inherit (members.${from}) endpoint sources;
      target = dialled from to;
      own = lib.findFirst (l: l.name == (sharedLan from to).name) {address = null;} (lansOf from);
    in
      if overLan from to
      then lib.optional (own.address != null) own.address
      else if sources != []
      then builtins.filter (s: isV6 s == isV6 target) sources
      else lib.optional (endpoint != null && isV6 endpoint == isV6 target) endpoint;
  in {
    inherit dialled dialsFrom hubs isHub linked members names;
    relays = builtins.attrNames (lib.filterAttrs (_: s: s.relay) hubs);
    linksOf = name: builtins.filter (linked name) names;
  };

  options = {lib, ...}: let
    inherit (lib) mkOption types;
    address = family:
      mkOption {
        type = types.nullOr ip.types.${family};
        default = null;
        description = "The machine's address on the mesh. Null: one from a clan var, made once at random.";
      };
  in {
    options = {
      endpoint = mkOption {
        type = types.nullOr ip.types.address;
        default = null;
        example = "2001:db8::1";
        description = "Where the others reach this machine from outside its LAN: its public address. Null: they cannot, and it dials out. A peer behind a router may name its own IPv6 address when the router lets the hubs' addresses through to `port`: then the hubs dial it.";
      };
      sources = mkOption {
        type = types.listOf (types.either ip.types.address ip.types.cidr);
        default = [];
        example = ["198.51.100.7"];
        description = "The addresses this machine's packets come from when it dials out, as the others see them: a site's fixed public address. They open their port for these only. Empty: its `endpoint`, and without one nobody knows, so what it dials is open to everyone.";
      };
      lan = {
        name = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "workshop";
          description = "The LAN it is on. Machines that name the same one link directly, and stay linked while no hub is up. Two machines of one `site` instance do so without this.";
        };
        address = mkOption {
          type = types.nullOr ip.types.address;
          default = null;
          example = "192.168.20.5";
          description = "Its address there. Null: it has no fixed one, and dials the others.";
        };
      };
      ipv4 = address "ipv4";
      ipv6 = address "ipv6";
      ipv4Pool = mkOption {
        type = types.str;
        default = "198.18.128.0/17";
        description = "Where the IPv4 addresses are taken from. The same on every machine. Another pool makes new addresses.";
      };
      interface = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "The WireGuard interface. Null: `wg-<instance>`.";
      };
      port = mkOption {
        type = types.port;
        default = 51820;
        description = "The UDP port it listens on.";
      };
      mtu = mkOption {
        type = types.nullOr (types.ints.between 1280 65535);
        default = null;
        description = "The MTU of the link. Null: the smallest path or link MTU `netif` knows of the machine less 80, at least 1280; without `netif` 1420.";
      };
      domain = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "The machines' names on the mesh are `<machine>.<domain>`, in `/etc/hosts`. Null: the instance's name.";
      };
      persistentKeepalive = mkOption {
        type = types.nullOr types.ints.positive;
        default = 25;
        description = "Seconds between keepalives, which hold a router's mapping open for a machine that dials out. Null: none.";
      };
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
    topology = topologyOf {inherit exports roles;};
    inherit (topology) dialled dialsFrom isHub members names relays;
    generators = generatorsOf instanceName;
    interface = interfaceOf instanceName settings;
    links = topology.linksOf machine.name;
    relay = lib.elem machine.name relays;
    where = "wireguard-mesh/${instanceName}: machine '${machine.name}'";

    found = lib.mapAttrs (addressesOf instanceName) members;
    known = name: family: generator:
      if found.${name}.${family} != null
      then found.${name}.${family}
      else throw "wireguard-mesh/${instanceName}: '${name}' has no ${family} address yet; run: clan vars generate ${name} --generator ${generator}";
    addresses = lib.genAttrs names (name: {
      ipv4 = known name "ipv4" generators.node4;
      ipv6 = known name "ipv6" generators.node6;
    });
    own = addresses.${machine.name};
    prefixesOf = name: ["${addresses.${name}.ipv4}/32" "${addresses.${name}.ipv6}/128"];
    # Through the relay hub: every machine there is no link to
    behind = name:
      lib.optionals (lib.elem name relays) (builtins.filter (n: n != machine.name && !lib.elem n links) names);
    endpointOf = name: let
      host = dialled machine.name name;
      port = toString members.${name}.port;
    in
      if host == null
      then null
      else if isV6 host
      then "[${host}]:${port}"
      else "${host}:${port}";
    peersOf = map (name: {
      inherit name;
      endpoint = endpointOf name;
      allowed = lib.concatMap prefixesOf ([name] ++ behind name);
      publicKey = lib.trim (public {
        generator = generators.key;
        file = "publickey";
        machine = name;
        default = throw "wireguard-mesh/${instanceName}: '${name}' has no key yet; run: clan vars generate ${name} --generator ${generators.key}";
      });
    });

    # The port: for the ones that dial this machine (D227)
    diallers = builtins.filter (name: dialled name machine.name != null) links;
    strangers = builtins.filter (name: dialsFrom name machine.name == []) diallers;
    admitted = lib.unique (lib.concatMap (name: dialsFrom name machine.name) diallers);

    netif = map (value: value.netif) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == machine.name) exports));
    mtus = field: builtins.filter (mtu: mtu != null) (map (n: n.${field} or null) netif);
    smallest = values: builtins.foldl' lib.min (builtins.head values) values;
    mtu =
      if settings.mtu != null
      then settings.mtu
      else if mtus "pathMtu" != []
      then lib.max 1280 (smallest (mtus "pathMtu") - 80)
      else if mtus "mtu" != []
      then lib.max 1280 (smallest (mtus "mtu") - 80)
      else 1420;

    # Ranges of the members' own links and of their clusters
    foreign = lib.unique (lib.concatMap (value:
        lib.concatMap (link: link.addresses) (builtins.attrValues (value.netif.links or {}))
        ++ (let
          network = value.kube_cluster.network or {};
        in
          builtins.filter (range: range != null && range != "") (map (field: network.${field} or null) ["podCIDRv4" "podCIDRv6" "serviceCIDRv4" "serviceCIDRv6"])))
      (builtins.attrValues (clanLib.selectExports (scope: lib.elem scope.machineName names) exports)));
    twice = family: builtins.filter (name: name != machine.name && addresses.${name}.${family} == own.${family}) names;
    ula = lib.removeSuffix "::/48" (lib.trim (public {
      generator = generators.ula;
      file = "ula48";
      default = "fd00:0:0::/48";
    }));
    ranges = [settings.ipv4Pool "${ula}:0::/64"];
    problems =
      lib.optional (hubsOnly == {}) "the mesh has no machine with the role `hub`"
      ++ lib.optional (isHub machine.name && (roles.peer.machines or {}) ? ${machine.name}) "it has both roles: a hub is linked to everyone already"
      ++ map (name: "nobody can dial: neither it nor '${name}' has an `endpoint`, and they share no LAN where one has an address") (builtins.filter (name: dialled machine.name name == null && dialled name machine.name == null) links)
      ++ lib.optional (builtins.length relays > 1) "${quoted relays} have `relay`: WireGuard sends an address to one machine only, so one hub relays"
      ++ lib.optional (lib.any (name: members.${name}.ipv4Pool != settings.ipv4Pool) names) "`ipv4Pool` is not the same on every machine"
      ++ lib.optional (!cidr.validV4Pool settings.ipv4Pool) "`ipv4Pool` '${settings.ipv4Pool}' is no IPv4 network of at least four addresses"
      ++ lib.optionals (cidr.validV4Pool settings.ipv4Pool) (
        lib.concatMap (family:
          lib.optional (twice family != []) "its ${family} address ${own.${family}} is also ${quoted (twice family)}'s: run clan vars generate for the newer one, --generator ${generators.${
            if family == "ipv4"
            then "node4"
            else "node6"
          }} --regenerate") ["ipv4" "ipv6"]
        ++ lib.concatMap (range: map (other: "the mesh's range ${range} overlaps ${other}, a member's link or cluster: move one of them") (builtins.filter (other: cidr.overlap range other) foreign)) ranges
      )
      ++ lib.optional (builtins.stringLength interface > 15 || builtins.match "[A-Za-z0-9_.-]+" interface == null) "the interface name '${interface}' has more than 15 characters or one the kernel refuses: set `interface`";
    hubsOnly = topology.hubs;
  in {
    # what a service on it needs (specs/ingress.md §7.2)
    exports = mkExports {
      private_network = {
        inherit interface;
        inherit (found.${machine.name}) ipv4 ipv6;
      };
    };

    nixosModule = {
      config,
      lib,
      options,
      pkgs,
      ...
    }: let
      # IfState owns the links of a machine that has the shared base
      # (lib/ifstate.nix), in its IfState modes. It would remove a link
      # NixOS makes.
      hasBase = (options.clanServices.networking or {}) ? reservedPorts;
      byIfstate = hasBase && config.clanServices.networking.mode.manager == "ifstate";
      privateKey = config.clan.core.vars.generators.${generators.key}.files.privatekey.path;
      peers = peersOf links;
      nft = config.networking.nftables.enable;
      onLink = ''iifname "${interface}"'';
      chain = "mesh-${interface}";
      bySource =
        map (source: {
          v6 = isV6 source;
          inherit source;
        })
        admitted;
      tool = v6:
        if v6
        then "ip6tables"
        else "iptables";
      unhook = lib.concatMapStrings (t: ''
        ${t} -w -D FORWARD -i ${interface} -j ${chain} 2>/dev/null || true
        ${t} -w -F ${chain} 2>/dev/null || true
        ${t} -w -X ${chain} 2>/dev/null || true
      '') ["iptables" "ip6tables"];
      limited = strangers == [] && admitted != [];
    in {
      config = lib.mkMerge [
        {
          assertions =
            map (problem: {
              assertion = false;
              message = "${where}: ${problem}";
            })
            problems;

          environment.systemPackages = [pkgs.wireguard-tools];

          networking = {
            extraHosts =
              lib.concatMapStringsSep "\n" (name: let
                host = "${name}.${
                  if settings.domain == null
                  then instanceName
                  else settings.domain
                }";
              in "${addresses.${name}.ipv4} ${host}\n${addresses.${name}.ipv6} ${host}")
              names;
            firewall = {
              allowedUDPPorts = lib.optional (strangers != []) settings.port;
              extraInputRules = lib.mkIf (nft && limited) (lib.concatMapStringsSep "\n" (s: "ip${lib.optionalString s.v6 "6"} saddr ${s.source} udp dport ${toString settings.port} accept") bySource);
              extraForwardRules = lib.mkIf (nft && relay) ''${onLink} oifname "${interface}" accept'';
              # the same without nftables
              extraCommands = lib.mkIf (!nft) ''
                ${lib.optionalString limited (lib.concatMapStringsSep "\n" (s: "${tool s.v6} -w -A nixos-fw -p udp --dport ${toString settings.port} -s ${s.source} -j nixos-fw-accept") bySource)}
                ${unhook}
                for t in iptables ip6tables; do
                  $t -w -N ${chain}
                  $t -w -A ${chain} -o ${interface} -j ${
                  if relay
                  then "ACCEPT"
                  else "DROP"
                }
                  $t -w -A ${chain} -m conntrack --ctstate RELATED,ESTABLISHED,DNAT -j RETURN
                  $t -w -A ${chain} -j DROP
                  $t -w -I FORWARD -i ${interface} -j ${chain}
                done
              '';
              extraStopCommands = lib.mkIf (!nft) unhook;
            };
            # The mesh ends at the machine: nothing goes on from it, but to
            # a published container port, and through the hub that relays.
            nftables.tables."wireguard-mesh-${instanceName}" = lib.mkIf nft {
              family = "inet";
              content = ''
                chain forward {
                  type filter hook forward priority filter - 5; policy accept;
                  ${onLink} oifname "${interface}" counter ${
                  if relay
                  then "accept"
                  else "drop"
                }
                  ${onLink} ct state established,related accept
                  ${onLink} ct status dnat accept
                  ${onLink} counter drop
                }
              '';
            };
          };

          boot.kernel.sysctl = lib.mkIf relay {
            "net.ipv4.ip_forward" = lib.mkDefault 1;
            "net.ipv6.conf.all.forwarding" = lib.mkDefault 1;
          };

          clan.core.vars.generators = {
            ${generators.key} = lib.recursiveUpdate (wireguard.keyPairGenerator pkgs) {
              files.privatekey.restartUnits = [
                (
                  if byIfstate
                  then "ifstate.service"
                  else if config.networking.wireguard.useNetworkd
                  then "systemd-networkd.service"
                  else "wireguard-${interface}.service"
                )
              ];
            };
            ${generators.ula} = {
              share = true;
              files.ula48 = {
                secret = false;
                deploy = false;
              };
              runtimeInputs = [pkgs.openssl pkgs.coreutils];
              script = ''
                id=$(openssl rand -hex 5)
                printf 'fd%s:%s:%s::/48\n' "''${id:0:2}" "''${id:2:4}" "''${id:6:4}" > "$out"/ula48
              '';
            };
            ${generators.node4} = {
              files.ipv4 = {
                secret = false;
                deploy = false;
              };
              # another pool: another address
              validation.pool = settings.ipv4Pool;
              runtimeInputs = [pkgs.python3];
              script = ''
                python3 - <<'PY' > "$out"/ipv4
                import ipaddress
                import secrets

                pool = ipaddress.IPv4Network("${settings.ipv4Pool}")
                print(pool.network_address + 1 + secrets.randbelow(pool.num_addresses - 2))
                PY
              '';
            };
            ${generators.node6} = {
              dependencies = [generators.ula];
              files.ipv6 = {
                secret = false;
                deploy = false;
              };
              runtimeInputs = [pkgs.python3];
              script = ''
                python3 - <<'PY' > "$out"/ipv6
                import ipaddress
                import os
                import secrets

                with open(os.environ["in"] + "/${generators.ula}/ula48") as f:
                    ula = ipaddress.IPv6Network(f.read().strip())
                print(ula.network_address + 1 + secrets.randbelow(2**64 - 1))
                PY
              '';
            };
          };
        }

        (lib.mkIf (!byIfstate) {
          networking.wireguard.interfaces.${interface} = {
            inherit mtu;
            ips = prefixesOf machine.name;
            listenPort = settings.port;
            privateKeyFile = privateKey;
            peers =
              map (peer: {
                inherit (peer) endpoint name publicKey;
                allowedIPs = peer.allowed;
                inherit (settings) persistentKeepalive;
              })
              peers;
          };
        })

        (lib.optionalAttrs hasBase (lib.mkIf byIfstate {
          networking.ifstate.settings = {
            interfaces.${interface} = {
              addresses = prefixesOf machine.name;
              link = {
                kind = "wireguard";
                state = "up";
                inherit mtu;
              };
              sysctl = wireguard.linkSysctl;
              wireguard = {
                private_key = "!include ${privateKey}";
                listen_port = settings.port;
                peers = lib.listToAttrs (map (peer:
                    lib.nameValuePair peer.publicKey ({allowedips = peer.allowed;}
                      // lib.optionalAttrs (peer.endpoint != null) {inherit (peer) endpoint;}
                      // lib.optionalAttrs (settings.persistentKeepalive != null) {persistent_keepalive_interval = settings.persistentKeepalive;}))
                  peers);
              };
            };
            routing.routes = map (to: {
              inherit to;
              dev = interface;
            }) (lib.concatMap (peer: peer.allowed) peers);
          };
        }))
      ];
    };
  };
in {
  _class = "clan.service";
  manifest = {
    name = "wireguard-mesh";
    description = "A private network between hosts that share none: WireGuard, hubs and peers, both address families";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["netif" "node_transport" "kube_cluster"];
      out = ["private_network"];
    };
  };

  roles = {
    hub = {
      description = "Reachable by every peer, and linked to all of them and to the other hubs: an entry machine, a server with a public address";
      interface = args: {
        imports = [options];
        options.relay = args.lib.mkOption {
          type = args.lib.types.bool;
          default = false;
          description = "Peers of different sites reach each other through this hub. One hub of an instance at most: while it is down they do not. false: a peer reaches the hubs and its own LAN's peers only, and the hub drops anything else.";
        };
      };
      inherit perInstance;
    };
    peer = {
      description = "Linked to every hub, and directly to the peers of its own LAN: a machine at a site, mostly with no address of its own to the outside";
      interface = options;
      inherit perInstance;
    };
  };

  # What one instance cannot see: two meshes on one machine
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = {lib, ...}: let
      on = lib.concatLists (lib.mapAttrsToList (instanceName: instance:
          lib.concatMap (role:
            lib.optional ((role.machines or {}) ? ${machine.name}) {
              interface = interfaceOf instanceName role.machines.${machine.name}.settings;
              port = toString role.machines.${machine.name}.settings.port;
            }) (builtins.attrValues instance.roles))
        instances);
      unique = field: let
        values = map (m: m.${field}) on;
      in {
        assertion = lib.length (lib.unique values) == lib.length values;
        message = "wireguard-mesh: machine '${machine.name}': two meshes use one ${field} (${lib.concatStringsSep ", " values}): set `${field}`";
      };
    in {
      assertions = map unique ["interface" "port"];
    };
  };
}
