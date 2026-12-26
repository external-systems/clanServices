# nix-unit for wireguard-mesh (specs/wireguard-mesh.md): who links to
# whom, who dials, what each port is open to, and the refusals. No keys
# here: nothing below reads one.
{
  module,
  ingressModule,
  clanLib,
  lib,
  exportInterfaces,
  ...
}: let
  number = {
    hub = 1;
    spare = 2;
    home = 3;
    desk = 4;
    far = 5;
  };
  endpoint = {
    hub = "198.51.100.1";
    spare = "198.51.100.2";
  };
  base = {
    hubs = {
      hub = {};
      spare = {};
    };
    peers = {
      # one LAN: `home` has an address there, `desk` has none
      home.lan = {
        name = "shop";
        address = "192.0.2.3";
      };
      desk.lan.name = "shop";
      # behind a router that lets the hubs in
      far.endpoint = "2001:db8:f::5";
    };
  };
  settingsOf = lib.mapAttrs (name: s: {
    settings =
      lib.recursiveUpdate {
        ipv4 = "198.18.128.${toString number.${name}}";
        ipv6 = "fd00:1::${toString number.${name}}";
        endpoint = endpoint.${name} or null;
      }
      s;
  });
  fixture = {
    _class = "clan.service";
    manifest = {
      name = "netif";
      description = "Eval fixture: a machine's links";
      categories = ["Network"];
      readme = "Eval fixture only.";
      exports.out = ["netif" "node_transport"];
    };
    roles.default = {
      description = "A machine with links.";
      interface = {lib, ...}: {
        options.exported = lib.mkOption {
          type = lib.types.attrsOf lib.types.raw;
          default = {};
        };
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {exports = mkExports settings.exported;};
    };
  };
  mesh = change: let
    c = lib.recursiveUpdate base change;
  in {
    service = "wireguard-mesh";
    roles = {
      hub.machines = settingsOf c.hubs;
      peer.machines = settingsOf c.peers;
    };
  };
  evaled = instances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces;
      machines = lib.mapAttrs (_: _: {nixpkgs.hostPlatform = "x86_64-linux";}) number;
      modules = {
        wireguard-mesh = module;
        netif = fixture;
        ingress = ingressModule;
      };
      inventory.instances =
        lib.mapAttrs (_: i: {
          module = {
            name = i.service;
            input = "self";
          };
          inherit (i) roles;
        })
        instances;
    }).config;
  links = exported: {
    links = {
      service = "netif";
      roles.default.machines = lib.mapAttrs (_: e: {settings.exported = e;}) exported;
    };
  };
  machinesOf = instances: lib.mapAttrs (_: m: m.config) (evaled instances).nixosConfigurations;
  configs = machinesOf {mesh = mesh {};};
  peersOf = config: config.networking.wireguard.interfaces.wg-mesh.peers;
  # peer -> where it is dialled
  dials = config: lib.listToAttrs (map (p: lib.nameValuePair p.name p.endpoint) (peersOf config));
  allowed = config: name: (lib.findFirst (p: p.name == name) null (peersOf config)).allowedIPs;
  addresses = n: ["198.18.128.${toString n}/32" "fd00:1::${toString n}/128"];
  # what the port is open to
  opened = config: {
    everyone = lib.elem 51820 config.networking.firewall.allowedUDPPorts;
    only = map (l: lib.last (builtins.filter (w: lib.hasInfix "." w || lib.hasInfix ":" w) (lib.splitString " " l))) (builtins.filter (lib.hasInfix "-j nixos-fw-accept") (builtins.filter (lib.hasInfix "--dport 51820") (lib.splitString "\n" config.networking.firewall.extraCommands)));
  };
  problems = config: builtins.filter (lib.hasPrefix "wireguard-mesh") (map (a: a.message) (builtins.filter (a: !a.assertion) config.assertions));
  refuses = text: change: {
    expr = lib.any (lib.hasInfix text) (problems (machinesOf {mesh = mesh change;}).hub);
    expected = true;
  };
in {
  test_clean = {
    expr = lib.concatMap problems (builtins.attrValues configs);
    expected = [];
  };
  # every hub, and the LAN's other machine
  test_links = {
    expr = lib.mapAttrs (_: dials) configs;
    expected = {
      hub = {
        spare = "198.51.100.2:51820";
        home = null;
        desk = null;
        far = "[2001:db8:f::5]:51820";
      };
      spare = {
        hub = "198.51.100.1:51820";
        home = null;
        desk = null;
        far = "[2001:db8:f::5]:51820";
      };
      home = {
        hub = "198.51.100.1:51820";
        spare = "198.51.100.2:51820";
        desk = null;
      };
      desk = {
        hub = "198.51.100.1:51820";
        spare = "198.51.100.2:51820";
        home = "192.0.2.3:51820";
      };
      far = {
        hub = "198.51.100.1:51820";
        spare = "198.51.100.2:51820";
      };
    };
  };
  test_noRelay = {
    expr = [(allowed configs.far "hub") (allowed configs.hub "far")];
    expected = [(addresses 1) (addresses 5)];
  };
  # what there is no link to goes through the one hub that relays
  test_relay = {
    expr = let
      c = machinesOf {mesh = mesh {hubs.hub.relay = true;};};
    in {
      far = allowed c.far "hub";
      home = allowed c.home "hub";
      other = allowed c.far "spare";
      hub = allowed c.hub "far";
      forwards = map (m: (c.${m}.boot.kernel.sysctl."net.ipv4.ip_forward" or null) == 1) ["hub" "spare" "far"];
    };
    expected = {
      far = addresses 1 ++ addresses 4 ++ addresses 3;
      home = addresses 1 ++ addresses 5;
      other = addresses 2;
      hub = addresses 5;
      forwards = [true false false];
    };
  };
  # D227
  test_ports = {
    expr = lib.mapAttrs (_: opened) configs;
    expected = {
      # `home` and `desk` dial from an address nobody knows
      hub = {
        everyone = true;
        only = [];
      };
      spare = {
        everyone = true;
        only = [];
      };
      # `desk` is on its LAN without a fixed address
      home = {
        everyone = true;
        only = [];
      };
      # nobody dials it
      desk = {
        everyone = false;
        only = [];
      };
      # the hubs dial over IPv6, and only their IPv4 address is known
      far = {
        everyone = true;
        only = [];
      };
    };
  };
  test_portsOfKnownAddresses = {
    expr = let
      c = machinesOf {
        mesh = mesh {
          hubs = {
            hub.sources = ["198.51.100.1" "2001:db8:a::1"];
            spare.sources = ["198.51.100.2" "2001:db8:a::2"];
          };
          peers = {
            home.sources = ["203.0.113.9"];
            desk.sources = ["203.0.113.9"];
            far.sources = ["203.0.113.64/28"];
          };
        };
      };
    in {
      hub = opened c.hub;
      far = opened c.far;
    };
    expected = {
      hub = {
        everyone = false;
        only = ["203.0.113.9" "203.0.113.64/28" "198.51.100.2"];
      };
      far = {
        everyone = false;
        only = ["2001:db8:a::1" "2001:db8:a::2"];
      };
    };
  };
  test_notTrusted = {
    expr = lib.concatMap (c: c.networking.firewall.trustedInterfaces) (builtins.attrValues configs);
    expected = lib.concatMap (_: ["lo"]) (builtins.attrValues configs);
  };
  # one `site` is one LAN, with nothing written here
  test_siteIsALan = {
    expr = let
      onSite = address: {
        node_transport = {
          ipv4 = address;
          site.kind = "lan";
        };
      };
      c = machinesOf (links {
          far = onSite "10.0.0.5";
          home = onSite "10.0.0.3";
        }
        // {mesh = mesh {};});
    in
      (dials c.far).home;
    expected = "10.0.0.3:51820";
  };
  test_mtu = {
    expr = let
      c = machinesOf (links {
          hub.netif.pathMtu = 1450;
          far.netif.mtu = 1300;
        }
        // {mesh = mesh {};});
    in
      map (m: c.${m}.networking.wireguard.interfaces.wg-mesh.mtu) ["hub" "far" "home"];
    expected = [1370 1280 1420];
  };
  test_export = {
    expr = let
      inherit (evaled {mesh = mesh {};}) exports;
      found = lib.filterAttrs (key: _: (clanLib.parseScope key).machineName == "hub") exports;
    in
      map (v: {inherit (v.private_network) interface ipv4 ipv6;}) (builtins.filter (v: v.private_network or {} != {}) (builtins.attrValues found));
    expected = [
      {
        interface = "wg-mesh";
        ipv4 = "198.18.128.1";
        ipv6 = "fd00:1::1";
      }
    ];
  };
  # the vars are made from an evaluation that has none
  test_exportWithoutVars = {
    expr = let
      inherit (evaled {
        mesh = mesh {
          hubs.hub = {
            ipv4 = null;
            ipv6 = null;
          };
        };
      }) exports;
    in
      builtins.deepSeq (lib.mapAttrs (_: v: v.private_network or null) exports) true;
    expected = true;
  };
  # an `ingress` backend over it (D223)
  test_ingressOverIt = {
    expr = let
      c = machinesOf {
        mesh = mesh {};
        front = {
          service = "ingress";
          roles = {
            entry.machines.hub.settings.acme.email = "admin@example.com";
            backend.machines.far.settings.endpoints.app = {
              hostnames = ["app.example.com"];
              port = 8080;
            };
          };
        };
      };
      route = builtins.fromJSON c.hub.environment.etc."ingress/front/backend-app.yaml".source.text;
    in {
      dials = lib.concatMap (s: map (x: x.url) s.loadBalancer.servers) (builtins.attrValues route.http.services);
      opens = lib.hasInfix ''iifname { "wg-mesh" } ip saddr { 198.18.128.1 } tcp dport 8080 accept'' c.far.networking.firewall.extraInputRules;
    };
    expected = {
      dials = ["http://198.18.128.5:8080"];
      opens = true;
    };
  };

  test_twoRelays = refuses "one hub relays" {
    hubs = {
      hub.relay = true;
      spare.relay = true;
    };
  };
  test_nobodyDials = refuses "nobody can dial" {hubs.hub.endpoint = null;};
  test_sameAddress = refuses "is also 'far''s" {peers.far.ipv4 = "198.18.128.1";};
  test_badPool = refuses "is no IPv4 network" {
    hubs = {
      hub.ipv4Pool = "198.18.128.1/17";
      spare.ipv4Pool = "198.18.128.1/17";
    };
  };
  test_poolsDiffer = refuses "is not the same on every machine" {hubs.hub.ipv4Pool = "10.99.0.0/16";};
  test_longInterface = refuses "more than 15 characters" {hubs.hub.interface = "wg-a-very-long-name";};
  test_bothRoles = refuses "it has both roles" {peers.hub = {};};
  test_poolOverlapsALink = {
    expr = lib.any (lib.hasInfix "overlaps 198.18.200.7/24") (problems (machinesOf (links {far.netif.links.lan.addresses = ["198.18.200.7/24"];} // {mesh = mesh {};})).hub);
    expected = true;
  };
  test_twoMeshes = {
    expr = map (lib.hasInfix "two meshes use one port") (problems
      (machinesOf {
        mesh = mesh {};
        more = mesh {};
      }).hub);
    expected = [true];
  };
}
