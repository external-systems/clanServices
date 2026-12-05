{
  module,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  machineConfigs = lib.genAttrs ["b1" "b2" "n3"] (_: {
    nixpkgs.hostPlatform = "x86_64-linux";
    services.openssh.enable = true;
  });

  shared = {
    uplink = "uplink";
    gateway4 = "203.0.113.1";
    gateway6 = "2001:db8:1::1";
    entries.web = {
      kind = "floating";
      addresses = ["198.51.100.10/32" "2001:db8:5::100/120"];
    };
  };
  # A backend is a routed-fabric member: a fake transport exports the
  # node_transport facts edge reads (its ASN, its loopback MTU).
  fakeTransport = import ../../../tests/fake-transport.nix;

  baseInventory.instances.fabric = {
    module.name = "fake-transport";
    module.input = "self";
    roles.node.machines = {
      b1.settings = {
        ipv4 = "10.9.0.1";
        ipv6 = "fd09::1";
        asn = 4200000001;
      };
      n3.settings = {
        ipv4 = "10.9.0.3";
        ipv6 = "fd09::3";
        asn = 4200000003;
        mtu = 1380;
      };
    };
  };
  baseInventory.instances.edge = {
    module.name = "edge";
    module.input = "self";
    roles.border = {
      settings = shared;
      machines.b1.settings.entries = {
        fixed.addresses = ["198.51.100.32/28"];
        home = {
          kind = "translated";
          public6 = "2001:db8:9::100/120";
          addresses = ["fd11:1::100/120"];
        };
      };
      machines.b2 = {};
    };
    roles.backend.machines = {
      b1 = {};
      n3.settings.endpoint = "192.0.2.3";
    };
  };

  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      directory = ./fixtures;
      inherit exportInterfaces inventory;
      machines = machineConfigs;
      modules = {
        edge = module;
        fake-transport = fakeTransport;
      };
    };
  configsOf = inventory: lib.mapAttrs (_: machine: machine.config) (mkEvaled inventory).config.nixosConfigurations;
  base = configsOf baseInventory;
  with' = patch: configsOf (lib.recursiveUpdate baseInventory patch);
  failedAssertion = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  has = needle: text: lib.hasInfix needle text;
  links = config: config.networking.ifstate.settings.interfaces;
  rules = config: config.networking.ifstate.settings.routing.rules;
  routes = config: config.networking.ifstate.settings.routing.routes;
  table = config: config.networking.nftables.tables.edge.content;
  exported = name: builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "edge" && scope.machineName == name) (mkEvaled baseInventory).config.exports));
in {
  # One whole configuration per machine class evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [base.b1 base.b2 base.n3];

  # DP-F23: a border has the VRF, a tunnel per backend, the self link
  # when it is a backend too; a backend has one tunnel per border.
  test_links = {
    expr = {
      b1 = {
        vrf = (links base.b1).edge.link;
        self = (links base.b1) ? "eo-self" && (links base.b1) ? "ei-self";
        selfInVrf = (links base.b1)."eo-self".link.master;
        tunnelsOut = builtins.length (builtins.filter (lib.hasPrefix "eo-") (builtins.attrNames (links base.b1)));
      };
      b2 = {
        self = (links base.b2) ? "eo-self";
        tunnelsIn = builtins.filter (lib.hasPrefix "ei-") (builtins.attrNames (links base.b2));
      };
      n3 = {
        tunnelsIn = builtins.length (builtins.filter (lib.hasPrefix "ei-") (builtins.attrNames (links base.n3)));
        vrf = (links base.n3) ? edge;
        any = lib.all (name: (builtins.head (builtins.attrValues (links base.n3).${name}.wireguard.peers)).allowedips == ["0.0.0.0/0" "::/0"]) (builtins.filter (lib.hasPrefix "ei-") (builtins.attrNames (links base.n3)));
      };
    };
    expected = {
      b1 = {
        vrf = {
          kind = "vrf";
          state = "up";
          vrf_table = 4300;
        };
        self = true;
        selfInVrf = "edge";
        # eo-hold, eo-self and the tunnel to n3
        tunnelsOut = 3;
      };
      b2 = {
        self = false;
        tunnelsIn = [];
      };
      n3 = {
        tunnelsIn = 2;
        vrf = false;
        any = true;
      };
    };
  };

  # An edge tunnel's MTU is the smaller of its two ends' underlay MTU
  # minus 80: a fabric member's fabric loopback MTU, else 1420.
  test_mtu = {
    expr = {
      n3 = lib.unique (map (name: (links base.n3).${name}.link.mtu) (builtins.filter (lib.hasPrefix "ei-") (builtins.attrNames (links base.n3))));
      b1 = lib.unique (map (name: (links base.b1).${name}.link.mtu) (builtins.filter (name: lib.hasPrefix "eo-" name && (links base.b1).${name}.link.kind == "wireguard") (builtins.attrNames (links base.b1))));
    };
    expected = {
      n3 = [1380];
      b1 = [1380];
    };
  };

  # The export: the kube services make the edge tunnels Cilium devices
  # and keep a border's uplink out.
  test_export = {
    expr = {
      b1 = {
        inherit ((exported "b1").edge) border uplink;
        ciliumLinks = builtins.length (exported "b1").edge.ciliumLinks;
        self = lib.elem "ei-self" (exported "b1").edge.ciliumLinks;
      };
      n3 = {
        inherit ((exported "n3").edge) border uplink;
        links = builtins.length (exported "n3").edge.ciliumLinks;
        entries = builtins.attrNames (exported "n3").edge.entries;
      };
    };
    expected = {
      b1 = {
        border = true;
        uplink = "uplink";
        self = true;
        # the self link, and the tunnel to the other border
        ciliumLinks = 2;
      };
      n3 = {
        border = false;
        uplink = null;
        links = 2;
        entries = ["fixed" "home" "web"];
      };
    };
  };

  # DP-F23, DP-F25: steering on the border; DP-F24: the reply rules on
  # a backend, with the inside ranges kept on the main table.
  test_rulesAndRoutes = {
    expr = {
      steer = builtins.filter (rule: rule.priority == 900) (rules base.b1);
      refused = map (route: route.to) (builtins.filter (route: (route.type or null) == "unreachable") (routes base.b1));
      default4 = builtins.filter (route: route.to == "0.0.0.0/0" && route.table == 4300) (routes base.b1);
      replies = map (rule: rule.from) (builtins.filter (rule: rule.priority == 950) (rules base.n3));
      inside = map (rule: rule.to) (builtins.filter (rule: rule.priority == 940) (rules base.n3));
      b2Steers = map (rule: rule.to) (builtins.filter (rule: rule.priority == 900) (rules base.b2));
    };
    expected = {
      steer = map (to: {
        priority = 900;
        iif = "uplink";
        inherit to;
        table = 4300;
      }) ["198.51.100.32/28" "fd11:1::100/120" "198.51.100.10/32" "2001:db8:5::100/120"];
      refused = ["198.51.100.32/28" "fd11:1::100/120" "198.51.100.10/32" "2001:db8:5::100/120"];
      default4 = [
        {
          to = "0.0.0.0/0";
          via = "203.0.113.1";
          dev = "uplink";
          onlink = true;
          table = 4300;
        }
      ];
      replies = ["198.51.100.32/28" "fd11:1::100/120" "198.51.100.10/32" "2001:db8:5::100/120"];
      inside = ["10.250.0.0/16" "fd00:250::/64" "10.251.0.0/24" "fd00:251::/64"];
      b2Steers = ["198.51.100.10/32" "2001:db8:5::100/120"];
    };
  };

  # DP-S6, DP-F27, DP-F28: the border guard, no tracking for entry
  # traffic (a translated entry stays tracked), the MSS clamp.
  test_borderTable = {
    expr = {
      guard4 = has ''iifname "uplink" ip daddr { 198.51.100.32/28, 198.51.100.10/32 } ip saddr { 10.250.0.0/16, 10.251.0.0/24, 198.51.100.32/28, 198.51.100.10/32 } counter drop comment "border guard"'' (table base.b1);
      guardPublic6 = has "2001:db8:9::100/120" (table base.b1);
      notrack4 = has ''iifname "uplink" ip daddr { 198.51.100.32/28, 198.51.100.10/32 } counter notrack'' (table base.b1);
      translatedTracked = !(has ''ip6 daddr { fd11:1::100/120'' (lib.head (lib.splitString "chain clamp" (lib.last (lib.splitString "chain untracked" (table base.b1))))));
      clamp = has "tcp option maxseg size set 1240" (table base.b1) && has "tcp option maxseg size set 1220" (table base.b1);
      rewrite = has "ip6 daddr 2001:db8:9::100/120 counter dnat ip6 prefix to ip6 daddr map { 2001:db8:9::100/120 : fd11:1::100/120 }" (table base.b1);
      guarded = lib.elem "inet edge" base.b1.clanServices.guards.rendered.tables;
      backendHasNone = base.n3.networking.nftables.tables ? edge && base.n3.networking.nftables.tables.edge.enable or true;
    };
    expected = {
      guard4 = true;
      guardPublic6 = true;
      notrack4 = true;
      translatedTracked = true;
      clamp = true;
      rewrite = true;
      guarded = true;
      backendHasNone = false;
    };
  };

  # DP-F23, DP-F29: BGP in the VRF with BFD and a prefix limit; a
  # backend announces only what its own Cilium announced; DP-F25: the
  # floor.
  test_frr = let
    b1 = base.b1.services.frr.config;
    n3 = base.n3.services.frr.config;
  in {
    expr = {
      vrf = has " vrf edge\n" b1 && has "redistribute connected route-map EDGE-OUT4" b1;
      bfd = lib.length (lib.splitString " bfd\n" b1) > 4;
      # 16 addresses of `fixed` and one of `web`
      limit4 = has "maximum-prefix 17 restart 1" b1;
      limit6 = has "maximum-prefix 512 restart 1" b1;
      local = has "bgp as-path access-list EDGE-LOCAL seq 5 permit ^$" n3 && has "match as-path EDGE-LOCAL" n3;
      backendInstance = has "router bgp 4200000003\n" n3;
      floor = has "ip route 0.0.0.0/0 blackhole 250 table " n3 && has "ipv6 route ::/0 blackhole 250 table " n3;
    };
    expected = {
      vrf = true;
      bfd = true;
      limit4 = true;
      limit6 = true;
      local = true;
      backendInstance = true;
      floor = true;
    };
  };

  # A floating entry's anchor comes and goes at run time: IfState
  # leaves it alone. A routed entry's anchor is IfState's.
  test_anchors = {
    expr = {
      static = builtins.length (links base.b1)."eo-hold".addresses;
      floating = builtins.length base.b1.clanServices.networking.owners.edge.addresses;
      b2Static = (links base.b2)."eo-hold".addresses;
    };
    expected = {
      # fixed (v4) and home (v6)
      static = 2;
      # web (v4 and v6)
      floating = 2;
      b2Static = [];
    };
  };

  # lib/slots.nix: each key its hashed slot or the next free one, in the
  # order of home slot, then key; the result depends on the key set only.
  test_slots = let
    slots = import ../../../lib/slots.nix {inherit lib;};
    same = _: "one home";
    home = slots.hashInt "one home" 10;
    at = n: lib.mod (home + n) 10;
  in {
    expr = {
      distinct = lib.sort (a: b: a < b) (builtins.attrValues (slots.allocate {
        keys = ["a" "b" "c" "d" "e"];
        size = 5;
      }));
      collide = slots.allocate {
        keys = ["c" "b"];
        size = 10;
        hashKey = same;
      };
      # a new key that sorts first takes the home slot: the others move on
      addedFirst = slots.allocate {
        keys = ["c" "b" "a"];
        size = 10;
        hashKey = same;
      };
      # a new key that sorts last moves nothing
      addedLast = slots.allocate {
        keys = ["c" "b" "d"];
        size = 10;
        hashKey = same;
      };
      # keys conflict only when they share a group (a machine, for ports)
      groups = slots.allocate {
        keys = ["x:n1" "y:n2" "z:n1"];
        size = 10;
        hashKey = same;
        groupsOf = key: [(lib.last (lib.splitString ":" key))];
      };
      reserved =
        (slots.allocate {
          keys = ["a"];
          size = 10;
          hashKey = same;
          reserved = [home (at 1)];
        }).a;
      full =
        (builtins.tryEval (builtins.deepSeq (slots.allocate {
            keys = ["a" "b"];
            size = 1;
          })
          true)).success;
    };
    expected = {
      distinct = [0 1 2 3 4];
      collide = {
        b = home;
        c = at 1;
      };
      addedFirst = {
        a = home;
        b = at 1;
        c = at 2;
      };
      addedLast = {
        b = home;
        c = at 1;
        d = at 2;
      };
      groups = {
        "x:n1" = home;
        "y:n2" = home;
        "z:n1" = at 1;
      };
      reserved = at 2;
      full = false;
    };
  };

  # Entry names whose hashes collide (found by search) get distinct
  # values, and no assertion fails: e11 and e35 share a reply table slot
  # (299), e27 and e34 an anchor slot (236).
  test_collisionsResolve = let
    withEntries = names:
      with' {
        instances.edge.roles.border.machines.b1.settings.entries = lib.listToAttrs (lib.imap0 (i: name: lib.nameValuePair name {addresses = ["198.51.100.${toString (64 + i)}/32"];}) names);
      };
    tableConfig = (withEntries ["e11" "e35"]).b1;
    anchorConfig = (withEntries ["e27" "e34"]).b1;
    holds = config: map (address: address.address or address) (links config)."eo-hold".addresses;
  in {
    expr = {
      tableClean = failedAssertion tableConfig "edge/";
      anchorClean = failedAssertion anchorConfig "edge/";
      # home slot 299: e11 (first by name) takes it, e35 the next
      tables = map (n: has "table ${toString n}\n" tableConfig.services.frr.config) [4600 4601];
      # home slot 236 is anchor .237: e27 takes it, e34 the next
      anchors = map (address: lib.elem address (holds anchorConfig)) ["10.251.0.237/32" "10.251.0.238/32"];
    };
    expected = {
      tableClean = false;
      anchorClean = false;
      tables = [true true];
      anchors = [true true];
    };
  };

  # The eval errors.
  test_assertions = {
    expr = {
      noAsn = failedAssertion (with' {instances.fabric.roles.node.machines.n3.settings.asn = null;}).n3 "no routed-fabric member";
      routedTwice = failedAssertion (with' {instances.edge.roles.border.settings.entries.web.kind = "routed";}).b1 "belongs to one border";
      translated = failedAssertion (with' {instances.edge.roles.border.machines.b1.settings.entries.home.public6 = null;}).b1 "'translated' entry has 'public6'";
      inside = failedAssertion (with' {instances.edge.roles.border.machines.b1.settings.entries.fixed.addresses = ["10.250.7.0/24"];}).b1 "lies inside";
      noGateway = failedAssertion (with' {instances.edge.roles.border.settings.gateway6 = null;}).b1 "uplink gateway";
      differs = failedAssertion (with' {instances.edge.roles.border.machines.b2.settings.entries.web.mss4 = 1400;}).b1 "declared differently";
      clean = failedAssertion base.b1 "edge/";
    };
    expected = {
      noAsn = true;
      routedTwice = true;
      translated = true;
      inside = true;
      noGateway = true;
      differs = true;
      clean = false;
    };
  };
}
