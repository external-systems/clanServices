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
  # A machine that originates networks into the fabric (D77: a router's
  # fabric zones), for DP-S6.
  fakeOrigin = {
    _class = "clan.service";
    manifest = {
      name = "fake-origin";
      description = "Eval fixture: a fabric_origin provider";
      categories = ["System"];
      readme = "Eval fixture only.";
      exports = {
        inputs = [];
        out = ["fabric_origin"];
      };
    };
    roles.node = {
      description = "Fake fabric origin.";
      interface = {lib, ...}: {
        options.prefixes = lib.mkOption {type = lib.types.listOf lib.types.str;};
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports {fabric_origin.prefixes = settings.prefixes;};
      };
    };
  };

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
        fake-origin = fakeOrigin;
      };
    };
  configsOf = inventory: lib.mapAttrs (_: machine: machine.config) (mkEvaled inventory).config.nixosConfigurations;
  base = configsOf baseInventory;
  with' = patch: configsOf (lib.recursiveUpdate baseInventory patch);
  # the same inventory with another set of backends
  withBackends = machines:
    configsOf (baseInventory
      // {
        instances =
          baseInventory.instances
          // {
            edge =
              baseInventory.instances.edge
              // {
                roles = baseInventory.instances.edge.roles // {backend.machines = machines;};
              };
          };
      });
  failedAssertion = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  has = needle: text: lib.hasInfix needle text;
  links = config: config.networking.ifstate.settings.interfaces;
  rules = config: config.networking.ifstate.settings.routing.rules;
  routes = config: config.networking.ifstate.settings.routing.routes;
  table = config: config.networking.nftables.tables.edge.content;
  exported = name: builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "edge" && scope.machineName == name) (mkEvaled baseInventory).config.exports));
in {
  # A border forwards both families through the one writer
  # (`clanServices.guards.forwarding`; two writers of one sysctl key do
  # not evaluate), and its entry passes the NixOS forward chain both
  # ways when another service on the machine filters forwarding there.
  test_borderForwards = {
    expr = let
      border = base.b1;
      inherit (border.boot.kernel) sysctl;
      forwardRules = border.networking.firewall.extraForwardRules;
    in {
      ipv4 = sysctl."net.ipv4.conf.all.forwarding";
      ipv6 = sysctl."net.ipv6.conf.all.forwarding";
      entryIn = has ''iifname "uplink" oifname { "eo-'' forwardRules;
      entryOut = has ''oifname "uplink" accept comment "edge: entry out"'' forwardRules;
    };
    expected = {
      ipv4 = 1;
      ipv6 = 1;
      entryIn = true;
      entryOut = true;
    };
  };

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
        stage = (links base.b1)."eo-stage".link;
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
        stage = {
          kind = "dummy";
          state = "up";
          master = "edge";
        };
        # eo-hold, eo-stage, eo-yield, eo-self and the tunnel to n3
        tunnelsOut = 5;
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
        inherit ((exported "b1").edge) border uplink gateway4 gateway6;
        ciliumLinks = builtins.length (exported "b1").edge.ciliumLinks;
        self = lib.elem "ei-self" (exported "b1").edge.ciliumLinks;
      };
      n3 = {
        inherit ((exported "n3").edge) border uplink;
        links = builtins.length (exported "n3").edge.ciliumLinks;
        entries = builtins.attrNames (exported "n3").edge.entries;
        # one anchor per family of the entry (floating-ip restarts on a move)
        anchors = map (address: lib.hasPrefix "10.251." address || lib.hasPrefix "fd00:251:" address) (exported "n3").edge.entries.web.anchors;
      };
    };
    expected = {
      b1 = {
        border = true;
        uplink = "uplink";
        gateway4 = "203.0.113.1";
        gateway6 = "2001:db8:1::1";
        self = true;
        # the self link, and the tunnel to the other border
        ciliumLinks = 2;
      };
      n3 = {
        border = false;
        uplink = null;
        links = 2;
        entries = ["fixed" "home" "web"];
        anchors = [true true];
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
      inside = ["10.250.0.0/16" "fd00:250::/64" "10.251.0.0/16" "fd00:251::/64"];
      b2Steers = ["198.51.100.10/32" "2001:db8:5::100/120"];
    };
  };

  # DP-S6, DP-F27, DP-F28: the border guard, no tracking for entry
  # traffic (a translated entry stays tracked), the MSS clamp.
  test_borderTable = {
    expr = {
      guard4 = has ''iifname "uplink" ip daddr { 198.51.100.32/28, 198.51.100.10/32 } ip saddr { 10.250.0.0/16, 10.251.0.0/16, 198.51.100.32/28, 198.51.100.10/32 } counter drop comment "border guard"'' (table base.b1);
      guardPublic6 = has "2001:db8:9::100/120" (table base.b1);
      notrack4 = has ''iifname "uplink" ip daddr { 198.51.100.32/28, 198.51.100.10/32 } counter notrack'' (table base.b1);
      translatedTracked = !(has ''ip6 daddr { fd11:1::100/120'' (lib.head (lib.splitString "chain clamp" (lib.last (lib.splitString "chain untracked" (table base.b1))))));
      clamp = has "tcp option maxseg size set 1240" (table base.b1) && has "tcp option maxseg size set 1220" (table base.b1);
      rewrite = has "ip6 daddr 2001:db8:9::100/120 counter dnat ip6 prefix to ip6 daddr map { 2001:db8:9::100/120 : fd11:1::100/120 }" (table base.b1);
      guarded = lib.elem "inet edge" base.b1.clanServices.guards.rendered.tables;
      backendHasNone = base.n3.networking.nftables.tables ? edge && base.n3.networking.nftables.tables.edge.enable or true;
      # DP-F26: the uplink opens no connection to a tunnel address
      uplinkNew = has ''iifname "uplink" ip daddr 10.250.0.0/16 ct state new counter drop'' (table base.b1) && has ''iifname "uplink" ip6 daddr fd00:250::/64 ct state new counter drop'' (table base.b2);
      # the masquerade names the self link's backend end only, and only
      # on a border that has one
      masquerade = builtins.length (lib.splitString "counter masquerade" (table base.b1)) - 1;
      masqueradesPool = has "saddr 10.250.0.0/16 counter masquerade" (table base.b1);
      b2Masquerades = has "counter masquerade" (table base.b2);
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
      uplinkNew = true;
      masquerade = 2;
      masqueradesPool = false;
      b2Masquerades = false;
    };
  };

  # DP-F26: the pref-50 steering of replies to the border's own pods
  # names the self link's backend end alone; a border without a self
  # link has none.
  test_selfSteering = let
    steer = config: map (rule: rule.to) (builtins.filter (rule: rule.priority == 50) (rules config));
    hostOf = address: builtins.head (lib.splitString "/" address);
    selfEnd = map hostOf (links base.b1)."ei-self".addresses;
  in {
    expr = {
      b1 = map hostOf (steer base.b1);
      lengths = map (to: lib.last (lib.splitString "/" to)) (steer base.b1);
      b2 = steer base.b2;
    };
    expected = {
      b1 = selfEnd;
      lengths = ["32" "128"];
      b2 = [];
    };
  };

  # DP-F26: a backend's edge tunnels and the self link's backend end
  # take the entry addresses and their own addresses only (the source
  # filter drops every other destination ahead of Cilium; the link's
  # link-local address is inside fe80::/10); a machine that is a border
  # only admits nothing.
  test_tunnelAdmit = let
    admit = config: config.clanServices.guards.sourceFilter.admit;
    tunnels = config: builtins.filter (lib.hasPrefix "ei-") (builtins.attrNames (links config));
    own = address: let
      host = builtins.head (lib.splitString "/" address);
    in
      if lib.hasInfix ":" host
      then "${host}/128"
      else "${host}/32";
    entryAddresses = ["198.51.100.32/28" "fd11:1::100/120" "198.51.100.10/32" "2001:db8:5::100/120"];
    exact = config: lib.mapAttrs (name: cidrs: lib.sort lib.lessThan cidrs == lib.sort lib.lessThan (entryAddresses ++ ["fe80::/10" "ff00::/8"] ++ map own (builtins.filter (address: !lib.hasPrefix "fe80:" address) (links config).${name}.addresses))) (admit config);
  in {
    expr = {
      n3 = builtins.attrNames (admit base.n3) == tunnels base.n3;
      b1 = builtins.attrNames (admit base.b1) == tunnels base.b1;
      exact = lib.all (same: same) (builtins.attrValues (exact base.n3) ++ builtins.attrValues (exact base.b1));
      count = map (config: builtins.length (builtins.attrNames (admit config))) [base.n3 base.b1];
      b2 = admit base.b2;
    };
    expected = {
      n3 = true;
      b1 = true;
      exact = true;
      count = [2 2];
      b2 = {};
    };
  };

  # DP-F27, item 16: an entry's allowlist, stateless, on the border.
  test_allow = let
    config =
      (with' {
        instances.edge.roles.border.machines.b1.settings.entries.fixed.allow = [
          {
            protocol = "tcp";
            ports = [80 443];
          }
          {protocol = "icmp";}
        ];
      }).b1;
    content = table config;
  in {
    expr = {
      jump = has ''iifname "uplink" ip daddr { 198.51.100.32/28 } jump allow-'' content;
      ports = has "meta l4proto . th dport { tcp . 80, tcp . 443 } return" content;
      whole = has "meta l4proto { icmp } return" content;
      errors = has "icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem } return" content;
      drop = has ''counter drop comment "entry fixed: not allowed"'' content;
      # an entry without a list is not filtered
      webOpen = !(has "entry web: not allowed" content);
      baseOpen = !(has "jump allow-" (table base.b1));
      clean = failedAssertion config "edge/";
    };
    expected = {
      jump = true;
      ports = true;
      whole = true;
      errors = true;
      drop = true;
      webOpen = true;
      baseOpen = true;
      clean = false;
    };
  };

  # DP-S6: a fabric origin (D77) is an inside source at the border.
  test_fabricOrigins = let
    config =
      (with' {
        instances.origin = {
          module.name = "fake-origin";
          module.input = "self";
          roles.node.machines.n3.settings.prefixes = ["192.168.77.0/24" "fd77::/64"];
        };
      }).b1;
  in {
    expr = {
      v4 = has "192.168.77.0/24" (lib.head (lib.splitString "chain untracked" (table config)));
      v6 = has "fd77::/64" (lib.head (lib.splitString "chain untracked" (table config)));
      base = has "192.168.77.0/24" (table base.b1);
    };
    expected = {
      v4 = true;
      v6 = true;
      base = false;
    };
  };

  # The router id is the border's own: a backend that comes or goes
  # never changes it (a new router id resets every edge session).
  test_routerId = let
    idOf = config: builtins.head (builtins.filter (line: lib.hasPrefix " bgp router-id " line) (lib.splitString "\n" config.services.frr.config));
    # b1 (the first backend by name) leaves: b2's sessions keep its id
    fewer = withBackends {n3.settings.endpoint = "192.0.2.3";};
  in {
    expr = {
      inPool = lib.hasPrefix " bgp router-id 10.251.255." (idOf base.b1);
      stable = idOf base.b2 == idOf fewer.b2;
      distinct = idOf base.b1 != idOf base.b2;
    };
    expected = {
      inPool = true;
      stable = true;
      distinct = true;
    };
  };

  # An entry's `slot` pins its anchors and reply table.
  test_pin = let
    config = (with' {instances.edge.roles.border.machines.b1.settings.entries.fixed.slot = 300;}).b1;
  in {
    expr = {
      anchor = lib.elem "10.251.1.45/32" (map (address: address.address or address) (links config)."eo-hold".addresses);
      table = has "table ${toString (268435456 + 300)}\n" (with' {instances.edge.roles.border.machines.b1.settings.entries.fixed.slot = 300;}).n3.services.frr.config;
      clean = failedAssertion config "edge/";
    };
    expected = {
      anchor = true;
      table = true;
      clean = false;
    };
  };

  # DP-F23, DP-F29: BGP in the VRF with BFD and a prefix limit; a
  # backend announces only what its own Cilium announced; DP-F25: the
  # floor.
  test_frr = let
    b1 = base.b1.services.frr.config;
    n3 = base.n3.services.frr.config;
    count = needle: needle2: config: builtins.length (builtins.filter (line: lib.hasInfix needle line && lib.hasInfix needle2 line) (lib.splitString "\n" config));
  in {
    expr = {
      vrf = has " vrf edge\n" b1 && has "redistribute connected route-map EDGE-ANCHOR4" b1 && has "redistribute connected route-map EDGE-ANCHOR6" b1;
      # R30: one session and one BFD session per edge tunnel, on its IPv4
      # addresses, active in both families (n3: a tunnel to b1 and b2)
      v6Sessions = count "neighbor fd00:250:" "" b1 + count "neighbor fd00:250:" "" n3;
      bfd = count "neighbor 10.250." " bfd" n3;
      activate = count "neighbor 10.250." " activate" n3;
      # DP-F24: an anchor on the stage link goes out with a longer AS path
      staged = has "match interface eo-stage\n set as-path prepend " b1;
      # D235: one AS number, between a held anchor and a staged one
      yielding = builtins.match ".*match interface eo-yield\n set as-path prepend [0-9]+\nexit\n.*" b1 != null;
      # 16 addresses of `fixed` and one of `web`
      limit4 = has "maximum-prefix 17 restart 1" b1;
      limit6 = has "maximum-prefix 512 restart 1" b1;
      local = has "bgp as-path access-list EDGE-LOCAL seq 5 permit ^$" n3 && has "match as-path EDGE-LOCAL" n3;
      backendInstance = has "router bgp 4200000003\n" n3;
      floor = has "ip route 0.0.0.0/0 blackhole 250 table " n3 && has "ipv6 route ::/0 blackhole 250 table " n3;
    };
    expected = {
      vrf = true;
      v6Sessions = 0;
      bfd = 2;
      activate = 4;
      staged = true;
      yielding = true;
      limit4 = true;
      limit6 = true;
      local = true;
      backendInstance = true;
      floor = true;
    };
  };

  # D251: only the self link's routes are preferred, only when asked, and
  # a border that is no backend has none.
  test_localFirst = let
    of = config: config.services.frr.config;
    patched = with' {instances.edge.roles.border.settings.spread = "local-first";};
    preferred = config: has "set local-preference 200" (of config);
    selfMaps = config: builtins.length (builtins.filter (lib.hasInfix "-SELF in") (lib.splitString "\n" (of config)));
  in {
    expr = {
      even = preferred base.b1;
      b1 = preferred patched.b1;
      # IPv4 and IPv6 of the one self link, not n3's tunnel
      maps = selfMaps patched.b1;
      noBackend = preferred patched.b2;
    };
    expected = {
      even = false;
      b1 = true;
      maps = 2;
      noBackend = false;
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
      # a pinned key takes its slot first: the others probe around it
      pinned = slots.allocate {
        keys = ["a" "b"];
        size = 10;
        hashKey = same;
        pinned.b = home;
      };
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
      pinned = {
        a = at 1;
        b = home;
      };
      full = false;
    };
  };

  # Entry names whose hashes collide (found by search) get distinct
  # values, and no assertion fails: e1089 and e1412 share a reply table
  # slot (215520), e572 and e981 an anchor slot (12571).
  test_collisionsResolve = let
    withEntries = names:
      with' {
        instances.edge.roles.border.machines.b1.settings.entries = lib.listToAttrs (lib.imap0 (i: name: lib.nameValuePair name {addresses = ["198.51.100.${toString (64 + i)}/32"];}) names);
      };
    tableConfig = (withEntries ["e1089" "e1412"]).b1;
    anchorConfig = (withEntries ["e572" "e981"]).b1;
    holds = config: map (address: address.address or address) (links config)."eo-hold".addresses;
  in {
    expr = {
      tableClean = failedAssertion tableConfig "edge/";
      anchorClean = failedAssertion anchorConfig "edge/";
      # home slot 215520: e1089 (first by name) takes it, e1412 the next
      tables = map (n: has "table ${toString (268435456 + n)}\n" tableConfig.services.frr.config) [215520 215521];
      # home slot 12571 is anchor 10.251.49.28: e572 takes it, e981 the next
      anchors = map (address: lib.elem address (holds anchorConfig)) ["10.251.49.28/32" "10.251.49.29/32"];
    };
    expected = {
      tableClean = false;
      anchorClean = false;
      tables = [true true];
      anchors = [true true];
    };
  };

  # R16 (the fleet check `edge-entry-public-pool`): an entry and the
  # public pool of its backends' cluster agree, both ways.
  test_fleetPublicPool = let
    fleet = import ../../../lib/kube-cluster/fleet-checks.nix {inherit lib;};
    check = exports: (fleet.mkFleetChecks clanLib exports).edge-entry-public-pool;
    edgeOf = entries: {
      schemaVersion = 1;
      border = true;
      ciliumLinks = ["ei-self"];
      entries.web.addresses = entries;
    };
    clusterOf = pools: {
      schemaVersion = 1;
      name = "c1";
      pools =
        lib.mapAttrs (_: blocks: {
          inherit blocks;
          public = true;
        })
        pools;
    };
    tree = entries: pools: {
      "edge:e1:border:b1".edge = edgeOf entries;
      "k3s:c1:server:b1".kube_cluster = clusterOf pools;
    };
    agree = check (tree ["203.0.113.16/28" "2001:db8:5::100/120"] {public = ["203.0.113.16/28" "2001:db8:5::100/120"];});
    noPool = check (tree ["203.0.113.16/28"] {});
    noEntry = check (tree ["203.0.113.16/28"] {
      public = ["203.0.113.16/28"];
      other = ["198.51.100.0/28"];
    });
    # an entry in a cluster where no backend of the instance is a member
    elsewhere = check {
      "edge:e1:border:b1".edge = edgeOf ["203.0.113.16/28"];
      "k3s:c1:server:n9".kube_cluster = clusterOf {public = ["203.0.113.16/28"];};
    };
  in {
    expr = {
      agree = agree.assertion;
      noPool = noPool.assertion;
      noPoolNamed = has "edge/e1 entry 203.0.113.16/28 lies in no public pool" noPool.message;
      noEntry = noEntry.assertion;
      noEntryNamed = has "k3s/c1 public pool block 198.51.100.0/28 lies in no entry" noEntry.message;
      elsewhere = elsewhere.assertion;
    };
    expected = {
      agree = true;
      noPool = false;
      noPoolNamed = true;
      noEntry = false;
      noEntryNamed = true;
      elsewhere = false;
    };
  };

  # The eval errors.
  # D234: every backend drains when a shutdown begins; on a fabric FRR's
  # own stop is fabric-drain's
  test_drain = {
    expr = lib.mapAttrs (_: machine: {
      watch = machine.systemd.services ? edge-drain-watch;
      stop = machine.systemd.services ? edge-drain;
    }) {inherit (base) b1 n3;};
    expected = {
      b1 = {
        watch = true;
        stop = false;
      };
      n3 = {
        watch = true;
        stop = false;
      };
    };
  };

  test_assertions = {
    expr = {
      noAsn = failedAssertion (with' {instances.fabric.roles.node.machines.n3.settings.asn = null;}).n3 "neither a routed-fabric member nor a machine of a site";
      # a fabric member's BGP instance is the fabric's
      asnOnFabric = failedAssertion (with' {instances.edge.roles.backend.machines.n3.settings.asn = 4200000099;}).n3 "their BGP instance and its AS number are the fabric's";
      mixedKinds = failedAssertion (with' {instances.edge.roles.border.machines.b2.settings.entryKind = "local";}).b1 "'entryKind' differs between the borders";
      localWithBackends = failedAssertion (with' {instances.edge.roles.border.settings.entryKind = "local";}).b1 "the entry kind 'local' has no role 'backend'";
      routedTwice = failedAssertion (with' {instances.edge.roles.border.settings.entries.web.kind = "routed";}).b1 "belongs to one border";
      translated = failedAssertion (with' {instances.edge.roles.border.machines.b1.settings.entries.home.public6 = null;}).b1 "'translated' entry has 'public6'";
      inside = failedAssertion (with' {instances.edge.roles.border.machines.b1.settings.entries.fixed.addresses = ["10.250.7.0/24"];}).b1 "lies inside";
      noGateway = failedAssertion (with' {instances.edge.roles.border.settings.gateway6 = null;}).b1 "uplink gateway";
      differs = failedAssertion (with' {instances.edge.roles.border.machines.b2.settings.entries.web.mss4 = 1400;}).b1 "declared differently";
      noBackends = failedAssertion (withBackends {}).b2 "no machine holds the role 'backend'";
      asnClash = failedAssertion (with' {instances.edge.roles.border.machines.b1.settings.asn = 4200000003;}).b1 "would become iBGP";
      # n3's tunnels have MTU 1380: mss4 at most 1340
      mssTooBig = failedAssertion (with' {instances.edge.roles.border.settings.entries.web.mss4 = 1400;}).b1 "exceeds the border's smallest edge tunnel";
      pinTwice =
        failedAssertion
        (with' {
          instances.edge.roles.border.machines.b1.settings.entries = {
            fixed.slot = 7;
            home.slot = 7;
          };
        }).b1 "pin the same 'slot'";
      emptyAllow = failedAssertion (with' {instances.edge.roles.border.machines.b1.settings.entries.fixed.allow = [];}).b1 "'allow' is an empty list";
      portsOnIcmp =
        failedAssertion
        (with' {
          instances.edge.roles.border.machines.b1.settings.entries.fixed.allow = [
            {
              protocol = "icmp";
              ports = [1];
            }
          ];
        }).b1 "protocol without ports";
      clean = failedAssertion base.b1 "edge/";
    };
    expected = {
      noBackends = true;
      asnClash = true;
      mssTooBig = true;
      pinTwice = true;
      emptyAllow = true;
      portsOnIcmp = true;
      noAsn = true;
      asnOnFabric = true;
      mixedKinds = true;
      localWithBackends = true;
      routedTwice = true;
      translated = true;
      inside = true;
      noGateway = true;
      differs = true;
      clean = false;
    };
  };
}
