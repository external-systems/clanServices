# The gateway side of specs/gateway.md G2, G4, G6, G23 and G24: stateful
# NAT64 with Jool in a network namespace of its own, a source allowlist
# with a rate limit per source in a table of its own, a masquerade of
# Jool's private IPv4 to the uplink, a health check through the
# translator, and the health beacon (`ipv4only.arpa` only, no DNS64).
#
# Set by services/nat-gateway (role `gateway`). One translator per
# machine: the namespace, the veth pair and the table have fixed names,
# and the service asserts one gateway instance per machine.
#
# Why a namespace: in the host namespace Jool takes a packet in
# PREROUTING and emits the translated one in POSTROUTING; the forward
# chain never sees it (upstream-facts.md, Jool). Why a table of its own: the NixOS
# `forward-allow` chain accepts every ICMPv6 type before
# `extraForwardRules`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.clanServices.gateway.nat64;
  names = import ./names.nix;
  inherit (names.nat64) host inside netns table;
  c = import ../kube-cluster/cidr.nix {inherit lib;};
  ip = import ../ip.nix {inherit lib;};
  sandbox = import ./sandbox.nix;

  # IPv4 destinations the translator refuses (G5, `nat64-private`), as
  # IPv4 ranges and as the low 32 bits of a pool6 address
  ranges = import ./private.nix {inherit lib;};
  inherit (ranges) private;
  # the translator's own addresses on its link (IfState, below)
  inner4 = "192.0.0.2";
  # The host's IPv4 address on that link. The gateway sends its own ICMP
  # errors about translated flows from it ("fragmentation needed" when
  # its uplink is the small hop). Never 192.0.0.1: that is every CLAT
  # host's own address, and a client drops an error that seems to come
  # from itself, so path MTU discovery was a black hole (found by
  # `netif-v6only` on the service's translator).
  outer4 = "192.0.0.3";
  inner6 = "fd64::2";
  # the host's own address on that link
  outer6 = "fd64::1";
  # G33: the beacon is `<pool6>::192.0.0.170`; CoreDNS listens on the
  # host side of the translator's link, an unprivileged port
  beacon =
    if pool6Valid
    then import ./beacon.nix {inherit lib;} cfg.pool6
    else "::";
  beaconPort = 5364;
  quoted = (import ../nft.nix {inherit lib;}).nameSet;
  # a source that is in no set of the allowlist
  undeclared = "ip6 saddr != @trusted ip6 saddr != @default ip6 saddr != @custom";
  errors6 = "destination-unreachable, packet-too-big, time-exceeded, parameter-problem";
  # DP-G2: the last hundred ICMP ids are the health check's own range
  # (a pool4 entry with a mark): a full ICMP pool cannot take them.
  healthMark = 100;
  healthIds = {
    first = 65436;
    last = 65535;
  };
  # the smallest range of one protocol: the clients' ICMP ids
  pool4Ports = healthIds.first - 1100;
  # Jool's session lifetimes, pinned by the unit (specs/gateway.md G43)
  timeouts = {
    udp = 300;
    icmp = 60;
    # Jool refuses less than 2 h (its minimum, RFC 6146; VM run
    # 2026-12-08): the per-/64 cap on open flows bounds a client instead
    tcpEstablished = 7200;
    tcpTransitory = 240;
  };
  # G43: conntrack keeps a translated flow at least as long as Jool keeps
  # its mapping: an idle established TCP flow lives in Jool for the
  # established timeout and then the transitory one (Jool probes it)
  ctTcpEstablished = timeouts.tcpEstablished + timeouts.tcpTransitory;
  # G43: both legs of a translated flow are tracked on the host (the
  # IPv6 leg into jool0 for the meters, the IPv4 leg for the masquerade),
  # three protocols of 64 436 mappings each, and room for the host's own
  conntrackFloor = 2 * 3 * (pool4Ports + 100);
  conntrackMax = 524288;
  # Jool's `H:MM:SS`
  clock = seconds: let
    pad = n: lib.fixedWidthString 2 "0" (toString n);
  in "${toString (seconds / 3600)}:${pad (lib.mod (seconds / 60) 60)}:${pad (lib.mod seconds 60)}";
  conntrackBuckets = 131072;
  # the health check's targets inside pool6, as nft elements
  targets6 = map (target: lib.removeSuffix "/128" (ranges.embedded "${target}/32")) cfg.health.targets;
  # every declared client source: the allowlist inside the namespace
  clients = lib.unique (cfg.allow.trusted ++ cfg.allow.default ++ lib.concatMap (client: client.sources) cfg.custom);
  # DP-G4: the beacon answers the /64 of every declared source, so a
  # client that asks from another of its addresses (SLAAC) still hears
  # which gateway is healthy. The translator's allowlist stays exact.
  beaconSources = lib.unique (map (
      source: let
        parts = lib.splitString "/" source;
        length =
          if lib.length parts == 2
          then lib.toInt (lib.last parts)
          else 128;
      in
        if length >= 64
        then "${c.addressAtV6 "${builtins.head parts}/64" 0}/64"
        else source
    )
    clients);
  # I7, G43: what one source /64 can hold of one protocol's pool4. Its
  # open flows are capped (`ct count`, every protocol). A TCP flow that
  # closed leaves the count at once, while Jool keeps its mapping for the
  # transitory timeout: at most the flows opened in that time.
  held = limits: limits.connections + limits.newFlowsBurst + limits.newFlows * timeouts.tcpTransitory;
  overBound = lib.filter (entry: held entry.limits > pool4Ports) (
    [
      {
        name = "tier default";
        limits = cfg.limits.default;
      }
      {
        name = "tier trusted";
        limits = cfg.limits.trusted;
      }
    ]
    ++ map (client: {
      name = "client ${client.name}";
      inherit (client) limits;
    })
    cfg.custom
  );

  # The namespace's own ruleset (specs/gateway.md). Jool's
  # hook is prerouting priority -75 (Jool 4.1.15, xlator.c); it steals
  # what it translates. What reaches priority 0 is what Jool handed back
  # to the kernel: nothing of it may be delivered or forwarded. Jool
  # sends a translated packet with dst_output(): it passes postrouting
  # only, and only a translated packet may leave. No conntrack.
  guard = import ./guard.nix {inherit pkgs;} "nat64-guard.nft" ''
    table inet ${names.guard}
    delete table inet ${names.guard}
    table inet ${names.guard} {
      # DP-G1: only declared clients create translator state. Ahead of
      # Jool (prerouting -75), so a packet of the gateway host itself, of
      # a pod or of a hostNetwork pod on it, which never passes the
      # host's forward chain, is judged here too. The health check sends
      # from the host's address on this link: echo requests to its
      # targets only, marked for a pool4 range of its own (DP-G2).
      set clients {
        type ipv6_addr; flags interval; auto-merge;
        ${set clients}
      }
      chain clients {
        type filter hook prerouting priority -300; policy accept;
        meta nfproto ipv4 accept
        ip6 daddr != ${cfg.pool6} accept
        ip6 saddr ${outer6} ip6 daddr & ::ffff:ffff { ${lib.concatStringsSep ", " targets6} } icmpv6 type echo-request meta mark set ${toString healthMark} accept
        ip6 saddr @clients accept
        # an error about an open flow comes from a router on the path;
        # it opens no flow (the host's table let it pass as `related`)
        icmpv6 type { ${errors6} } accept
        counter drop comment "guard-undeclared"
      }
      chain leftover {
        type filter hook prerouting priority 0; policy drop;
        iifname "${inside}" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } ip6 hoplimit 255 accept
        # link chatter (MLD, router solicitations, LLMNR): not addressed
        # to the namespace, so not something Jool handed back
        meta pkttype != host counter drop comment "guard-noise-in"
        counter comment "guard-leftover"
      }
      chain leaving {
        type filter hook postrouting priority 0; policy drop;
        oifname "${inside}" ip saddr ${inner4} accept
        oifname "${inside}" ip6 saddr ${cfg.pool6} accept
        oifname "${inside}" ip6 saddr ${inner6} meta l4proto ipv6-icmp accept
        oifname "${inside}" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
        # the namespace kernel's own MLD reports and router solicitations
        ip6 daddr ff00::/8 counter drop comment "guard-noise-out"
        counter comment "guard-leaving"
      }
    }
  '';
  # G9: a pool6 is a /96 with no host bits, outside the special ranges
  pool6Parts = lib.splitString "/" cfg.pool6;
  pool6Valid = let
    parsed = builtins.tryEval (
      lib.length pool6Parts
      == 2
      && ip.isIpv6 (builtins.head pool6Parts)
      && lib.last pool6Parts == "96"
      && (c.parse cfg.pool6).start == (c.parse "${builtins.head pool6Parts}/128").start
      && !(lib.any (special: c.overlap special cfg.pool6) ["::/8" "fe80::/10" "ff00::/8"])
    );
  in
    parsed.success && parsed.value;
  privateTargets = builtins.filter (target: !(ip.isIpv4 target) || lib.any (range: c.contains range "${target}/32") private) cfg.health.targets;
  # G5: a meter holds one entry per /64
  per64 = "ip6 saddr & ffff:ffff:ffff:ffff::";

  limitType = types.submodule {
    options = {
      newFlows = mkOption {
        type = types.ints.positive;
        description = "New flows per second from one source /64, above the burst.";
      };
      newFlowsBurst = mkOption {
        type = types.ints.positive;
        description = "New flows one source /64 may open at once before the rate applies.";
      };
      packets = mkOption {
        type = types.ints.positive;
        description = "Packets per second from one source /64 towards the translator, above the burst.";
      };
      packetsBurst = mkOption {
        type = types.ints.positive;
        description = "Packets one source /64 may send at once before the rate applies.";
      };
      connections = mkOption {
        type = types.ints.positive;
        description = "Flows one source /64 may hold open at once, every protocol together (specs/gateway.md G43).";
      };
    };
  };

  set = elements:
    if elements == []
    then ""
    else "elements = { ${lib.concatStringsSep ", " elements} }";

  # The health check and the beacon (G23, G24). Python: the /96
  # arithmetic is done on addresses, never on strings.
  healthScript = pkgs.writeText "nat64-health.py" (builtins.readFile ./nat64-health.py);
  healthConfig = pkgs.writeText "nat64-health.json" (builtins.toJSON {
    inherit (cfg) pool6;
    inherit (cfg.health) targets quorum down up resume;
    inherit netns;
    # DP-G2: one fixed ICMP id per target, so the check holds one
    # mapping per target for good and needs no free id
    firstId = 1000;
    # the one source the namespace lets the check use
    source = outer6;
    inherit (names) guard;
    restart = "${names.nat64.jool}.service";
    hosts = "/run/${names.nat64.runtime}/ipv4only.hosts";
    state = "/run/${names.nat64.runtime}/health.json";
    beacon = "${names.nat64.beacon}.service";
  });
  corefile = pkgs.writeText "nat64-beacon.Corefile" ''
    ipv4only.arpa:${toString beaconPort} {
      bind ${outer6}
      hosts /run/${names.nat64.runtime}/ipv4only.hosts {
        ttl 30
        reload 1s
      }
      errors
    }
  '';
in {
  options.clanServices.gateway.nat64 = {
    enable = lib.mkEnableOption "the NAT64 gateway of specs/gateway.md G2";
    pool6 = mkOption {
      type = types.str;
      example = "2001:db8:a1:0:64::/96";
      description = "The gateway's own /96, inside a prefix routed to the machine (G4).";
    };
    uplinks = mkOption {
      type = types.listOf types.str;
      description = "The links that carry the public IPv4 (netif zone links). The masquerade leaves through them.";
    };
    allow = {
      default = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "IPv6 sources (addresses or prefixes) of the `default` tier.";
      };
      trusted = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "IPv6 sources of the `trusted` tier.";
      };
    };
    custom = mkOption {
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.strMatching "[A-Za-z0-9_-]+";
            description = "The client's name, in the rules' comments (`nat64-flows-client-<name>`).";
          };
          sources = mkOption {
            type = types.listOf types.str;
            description = "The client's IPv6 sources; they are in no tier.";
          };
          limits = mkOption {
            type = limitType;
            description = "The client's own rate limit per source.";
          };
        };
      });
      default = [];
      description = "Clients with a limit of their own (specs/gateway.md §6.1): allowed, with meters of their own, before the tiers.";
    };
    limits = {
      default = mkOption {
        type = limitType;
        description = "The rate limit of each `default` source.";
      };
      trusted = mkOption {
        type = limitType;
        description = "The rate limit of each `trusted` source.";
      };
    };
    health = {
      targets = mkOption {
        type = types.listOf types.str;
        description = "IPv4 addresses the gateway pings through its own translator, one round a second.";
      };
      quorum = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Targets that must answer for a round to be good (all of them when fewer are set).";
      };
      down = mkOption {
        type = types.ints.positive;
        default = 30;
        description = "The beacon is withdrawn when this many of the last 2 x `down` rounds are bad: a dead upstream after `down` rounds (specs/gateway.md §3.5).";
      };
      up = mkOption {
        type = types.ints.positive;
        default = 120;
        description = "A withdrawn or new beacon comes up when the last `up` rounds hold at most 5 % bad ones (specs/gateway.md §3.5).";
      };
      resume = mkOption {
        type = types.ints.positive;
        default = 60;
        description = "A restart of the health check alone resumes an `up` state written less than this many seconds before.";
      };
    };
    files = mkOption {
      type = types.attrsOf types.package;
      internal = true;
      readOnly = true;
      description = "The rendered files of the translator (the namespace's guard, the health check's settings), for the eval tests.";
    };
  };

  config = lib.mkIf cfg.enable {
    clanServices.gateway.nat64.files = {
      inherit guard;
      health = healthConfig;
    };
    assertions = [
      {
        assertion = lib.hasSuffix "/96" cfg.pool6;
        message = "nat-gateway: pool6 '${cfg.pool6}' is not a /96 (specs/gateway.md G4)";
      }
      {
        # specs/gateway.md §3.5
        assertion = pool6Valid;
        message = "nat-gateway: pool6 '${cfg.pool6}' is not a /96 network with its host bits zero outside ::/8, fe80::/10 and ff00::/8 (specs/gateway.md G4)";
      }
      {
        assertion = privateTargets == [];
        message = "nat-gateway: health target(s) ${toString privateTargets} are not public IPv4 addresses: the translator refuses them (`nat64-private`), so the gateway would never be healthy (specs/gateway.md §3.5)";
      }
      {
        # specs/gateway.md I7
        assertion = overBound == [];
        message = "nat-gateway: ${lib.concatMapStringsSep ", " (entry: "${entry.name} (${toString (held entry.limits)})") overBound}: connections + newFlowsBurst + newFlows x ${toString timeouts.tcpTransitory} s is more than the ${toString pool4Ports} ports of pool4's smallest range; one source /64 could fill the pool (specs/gateway.md G43)";
      }
      {
        # specs/gateway.md G43: a full table drops every new flow, the
        # gateway's own too
        assertion = (config.boot.kernel.sysctl."net.netfilter.nf_conntrack_max" or 0) >= conntrackFloor;
        message = "nat-gateway: net.netfilter.nf_conntrack_max is ${toString (config.boot.kernel.sysctl."net.netfilter.nf_conntrack_max" or "unset")}; a gateway needs at least ${toString conntrackFloor} (both legs of a full pool4, specs/gateway.md G43)";
      }
      {
        assertion = cfg.uplinks != [];
        message = "nat-gateway: the gateway has no uplink link; give the netif link that carries the public IPv4 the uplink zone";
      }
      {
        assertion = lib.length cfg.health.targets >= 3;
        message = "nat-gateway: a health check needs three or more targets in different networks (specs/gateway.md §3.5); got ${toString (lib.length cfg.health.targets)}";
      }
      {
        # specs/gateway.md `checks.jool-available`: the kernel the machine runs
        assertion = !(config.boot.kernelPackages.jool.meta.broken or false);
        message = "nat-gateway: Jool is marked broken for kernel ${config.boot.kernelPackages.kernel.version}";
      }
    ];

    boot = {
      extraModulePackages = [config.boot.kernelPackages.jool];
      # G43: loaded before systemd-sysctl, so its keys below apply at
      # boot; the hash table is sized when the module loads
      kernelModules = ["nf_conntrack"];
      extraModprobeConfig = ''
        options nf_conntrack hashsize=${toString conntrackBuckets}
      '';
      kernel.sysctl = {
        # G43: room for a full pool4 (eval floor); the ICMP entries live
        # as long as Jool's ICMP mappings (nft has no ICMP timeout policy)
        "net.netfilter.nf_conntrack_max" = lib.mkDefault conntrackMax;
        "net.netfilter.nf_conntrack_icmp_timeout" = timeouts.icmp;
        "net.netfilter.nf_conntrack_icmpv6_timeout" = timeouts.icmp;
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
        # the beacon binds fd64::1, which may still be tentative when it
        # starts
        "net.ipv6.ip_nonlocal_bind" = 1;
      };
    };
    # netif renders accept_ra 2 on a forwarding machine
    clan._networkFacts = {
      forwarding = true;
      # D73: this link's hosts may reach a fabric's addresses through
      # this machine (routed-fabric's guard reads the fact)
      fabricInside = [names.nat64.host];
    };
    # The shared guards (lib/guards). The forward table (DP-H1): the
    # gateway forwards into its translator and from it out by its
    # uplinks; `inet nat64` judges who may. Its table is verified
    # (DP-H3).
    clanServices.guards = {
      enable = true;
      tables = ["inet ${table}"];
      forward = {
        groups = {
          translator = [host];
          inherit (cfg) uplinks;
          any = ["*"];
        };
        allow = [
          {
            from = "any";
            to = "translator";
          }
          {
            from = "translator";
            to = "uplinks";
          }
        ];
      };
    };

    environment.systemPackages = [
      pkgs.jool-cli
      pkgs.conntrack-tools
    ];

    networking = {
      nftables.enable = true;
      firewall = {
        enable = true;
        filterForward = true;
        # The NixOS chains have a policy of drop, so they accept what
        # `inet nat64` let pass. They are not the allowlist.
        extraForwardRules = ''
          oifname "${host}" ip6 daddr ${cfg.pool6} accept
          iifname "${host}" oifname ${quoted cfg.uplinks} accept
        '';
        # G33: what the `beacon` chain turned into a query for CoreDNS
        extraInputRules = ''
          ip6 daddr ${outer6} meta l4proto { tcp, udp } th dport ${toString beaconPort} accept
        '';
      };
      nftables.tables.${table} = {
        family = "inet";
        content = ''
          set trusted {
            type ipv6_addr; flags interval; auto-merge;
            ${set cfg.allow.trusted}
          }
          set default {
            type ipv6_addr; flags interval; auto-merge;
            ${set cfg.allow.default}
          }
          set custom {
            type ipv6_addr; flags interval; auto-merge;
            ${set (lib.concatMap (client: client.sources) cfg.custom)}
          }
          set beacon {
            type ipv6_addr; flags interval; auto-merge;
            ${set beaconSources}
          }
          ${ranges.sets}
          # One entry per source /64 (specs/gateway.md §3.4), forgotten
          # after a minute of quiet. The source sets above merge what
          # overlaps: a CLAT address inside a declared prefix loads (G6).
          set flows_trusted { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }
          set flows_default { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }
          set packets_trusted { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }
          set packets_default { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }
          # G43: the open flows of each source /64 (`ct count`); an entry
          # goes when its count is 0
          set conns_trusted { type ipv6_addr; size 65535; flags dynamic; }
          set conns_default { type ipv6_addr; size 65535; flags dynamic; }
          ${lib.concatImapStrings (index: _: ''
              set flows_c${toString index} { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }
              set packets_c${toString index} { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }
              set conns_c${toString index} { type ipv6_addr; size 65535; flags dynamic; }
            '')
            cfg.custom}
          # G43: conntrack keeps a translated flow at least as long as
          # Jool keeps its mapping, on both legs, so the count of open
          # flows never misses a held port, and a flow Jool dropped does
          # not stay in the table for the kernel's 5 days
          ${lib.concatMapStrings ({
              name,
              l3,
            }: ''
              ct timeout ${name}-tcp {
                protocol tcp; l3proto ${l3};
                policy = { established: ${toString ctTcpEstablished} }
              }
              ct timeout ${name}-udp {
                protocol udp; l3proto ${l3};
                policy = { unreplied: ${toString timeouts.udp}, replied: ${toString timeouts.udp} }
              }
            '') [
              {
                name = "jool6";
                l3 = "ip6";
              }
              {
                name = "jool4";
                l3 = "ip";
              }
            ]}

          # specs/gateway.md: policy before translation. What
          # can be refused while the packet is IPv6 is refused here, and
          # what comes back out of the namespace is checked against what
          # a translator may emit.
          chain forward {
            type filter hook forward priority -10; policy accept;
            oifname "${host}" jump to_translator
            iifname "${host}" jump from_translator
          }
          chain to_translator {
            # IPv4 towards pool4: answers to masqueraded flows only
            meta nfproto ipv4 ct state established,related accept
            meta nfproto ipv4 counter drop comment "nat64-unsolicited4"
            ip6 daddr != ${cfg.pool6} counter drop comment "nat64-not-pool6"
            # Every protocol: nothing reaches the translator from a source
            # that is not declared. An ICMPv6 error about an open flow may
            # come from a router on the path: it is `related`.
            ${undeclared} ct state related icmpv6 type { ${errors6} } accept
            ${undeclared} counter drop comment "nat64-undeclared"
            # Jool hands back to the kernel what it does not translate
            # (another protocol, an ICMPv6 type without an IPv4 twin):
            # that never enters the namespace
            meta l4proto != { tcp, udp, ipv6-icmp } counter reject with icmpv6 type admin-prohibited comment "nat64-protocol"
            icmpv6 type != { echo-request, echo-reply, ${errors6} } counter drop comment "nat64-icmp-type"
            # A /96 destination that embeds a non-global IPv4 address is
            # not the internet (G5): refused before translation, so it
            # takes no pool4 port, and loopback and Jool's own pool4
            # address (a hairpin to another client's mapping) are covered
            ip6 daddr & ::ffff:ffff @private6 counter reject with icmpv6 type admin-prohibited comment "nat64-private"
            # A meter holds one entry per live source /64. When it is
            # full the `update` fails and its rule does not match: the
            # rule after each meter drops a source that has no entry, so
            # a full meter refuses new sources instead of letting them
            # pass unlimited (specs/gateway.md §3.4).
            # specs/gateway.md §6.1: a client's own limit first
            ${lib.concatImapStrings (index: client: let
              sources = "{ ${lib.concatStringsSep ", " client.sources} }";
              c = "c${toString index}";
            in ''
              ip6 saddr ${sources} ct state new update @flows_${c} { ${per64} limit rate over ${toString client.limits.newFlows}/second burst ${toString client.limits.newFlowsBurst} packets } counter drop comment "nat64-flows-client-${client.name}"
              ip6 saddr ${sources} ct state new ${per64} != @flows_${c} counter drop comment "nat64-flows-client-${client.name}-full"
              ip6 saddr ${sources} ct state new add @conns_${c} { ${per64} ct count over ${toString client.limits.connections} } counter drop comment "nat64-conns-client-${client.name}"
              ip6 saddr ${sources} ct state new ${per64} != @conns_${c} counter drop comment "nat64-conns-client-${client.name}-full"
              ip6 saddr ${sources} update @packets_${c} { ${per64} limit rate over ${toString client.limits.packets}/second burst ${toString client.limits.packetsBurst} packets } counter drop comment "nat64-packets-client-${client.name}"
              ip6 saddr ${sources} ${per64} != @packets_${c} counter drop comment "nat64-packets-client-${client.name}-full"
            '')
            cfg.custom}
            # specs/gateway.md §3.4: a limit per source, two tiers
            ip6 saddr @trusted ct state new update @flows_trusted { ${per64} limit rate over ${toString cfg.limits.trusted.newFlows}/second burst ${toString cfg.limits.trusted.newFlowsBurst} packets } counter drop comment "nat64-flows-trusted"
            ip6 saddr @trusted ct state new ${per64} != @flows_trusted counter drop comment "nat64-flows-trusted-full"
            ip6 saddr @trusted ct state new add @conns_trusted { ${per64} ct count over ${toString cfg.limits.trusted.connections} } counter drop comment "nat64-conns-trusted"
            ip6 saddr @trusted ct state new ${per64} != @conns_trusted counter drop comment "nat64-conns-trusted-full"
            ip6 saddr @trusted update @packets_trusted { ${per64} limit rate over ${toString cfg.limits.trusted.packets}/second burst ${toString cfg.limits.trusted.packetsBurst} packets } counter drop comment "nat64-packets-trusted"
            ip6 saddr @trusted ${per64} != @packets_trusted counter drop comment "nat64-packets-trusted-full"
            ip6 saddr @default ct state new update @flows_default { ${per64} limit rate over ${toString cfg.limits.default.newFlows}/second burst ${toString cfg.limits.default.newFlowsBurst} packets } counter drop comment "nat64-flows-default"
            ip6 saddr @default ct state new ${per64} != @flows_default counter drop comment "nat64-flows-default-full"
            ip6 saddr @default ct state new add @conns_default { ${per64} ct count over ${toString cfg.limits.default.connections} } counter drop comment "nat64-conns-default"
            ip6 saddr @default ct state new ${per64} != @conns_default counter drop comment "nat64-conns-default-full"
            ip6 saddr @default update @packets_default { ${per64} limit rate over ${toString cfg.limits.default.packets}/second burst ${toString cfg.limits.default.packetsBurst} packets } counter drop comment "nat64-packets-default"
            ip6 saddr @default ${per64} != @packets_default counter drop comment "nat64-packets-default-full"
            # G43: what passed opens a flow that lives as long as Jool's
            ct state new meta l4proto tcp ct timeout set "jool6-tcp"
            ct state new meta l4proto udp ct timeout set "jool6-udp"
          }
          chain from_translator {
            # the translator talks back to declared clients only
            ip6 daddr != @trusted ip6 daddr != @default ip6 daddr != @custom counter drop comment "nat64-return-undeclared"
            ip6 saddr ${inner6} meta l4proto ipv6-icmp counter accept comment "nat64-jool-error"
            ip6 saddr != ${cfg.pool6} counter drop comment "nat64-return-source"
            ip saddr != ${inner4} counter drop comment "nat64-pool4-source"
            meta nfproto ipv4 oifname != ${quoted cfg.uplinks} counter drop comment "nat64-not-uplink"
            # the second layer: stays at 0, `nat64-private` refuses first
            ip daddr @private4 counter reject with icmp type net-prohibited comment "nat64-private-post"
            # G43: the IPv4 leg lives as long as Jool's mapping too
            meta nfproto ipv4 ct state new meta l4proto tcp ct timeout set "jool4-tcp"
            meta nfproto ipv4 ct state new meta l4proto udp ct timeout set "jool4-udp"
          }
          # G33: a query to the beacon inside pool6 is answered here, not
          # routed into the translator. The answer leaves with the
          # beacon's address (connection tracking undoes the DNAT), so a
          # client that hears it knows the route to this pool6 works.
          chain beacon {
            type nat hook prerouting priority dstnat; policy accept;
            ip6 daddr ${beacon} meta l4proto { tcp, udp } th dport 53 dnat ip6 to [${outer6}]:${toString beaconPort} comment "beacon"
          }
          chain input {
            type filter hook input priority -10; policy accept;
            # the health beacon answers the /64 of a declared client
            # (G24, DP-G4): it names the /96 and translates nothing
            ip6 daddr ${outer6} meta l4proto { tcp, udp } th dport ${toString beaconPort} ip6 saddr != @beacon counter drop comment "beacon-undeclared"
            # the answers to the health check's own pings
            iifname "${host}" meta nfproto ipv6 ct state established,related accept
            iifname "${host}" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
            # A /96 destination that embeds the gateway's public IPv4
            # address is delivered here, not forwarded: the translator is
            # no way into the gateway itself. Nothing legitimate arrives
            # as IPv4 on this link.
            iifname "${host}" meta nfproto ipv4 counter reject with icmp type host-prohibited comment "nat64-host"
            iifname "${host}" counter drop comment "nat64-host6"
          }
          chain postrouting {
            type nat hook postrouting priority srcnat; policy accept;
            iifname "${host}" oifname ${quoted cfg.uplinks} masquerade comment "nat64-masquerade"
          }
        '';
      };

      # G2: the namespace and the veth pair are IfState's, so an apply
      # keeps them; the Jool instance lives inside.
      ifstate.settings = {
        interfaces.${host} = {
          addresses = [
            "${outer4}/29"
            "fd64::1/64"
          ];
          link = {
            kind = "veth";
            state = "up";
            peer = inside;
            peer_netns = netns;
          };
        };
        namespaces.${netns} = {
          interfaces.${inside} = {
            addresses = [
              "${inner4}/29"
              "${inner6}/64"
            ];
            link = {
              kind = "veth";
              state = "up";
              peer = host;
              peer_netns = null;
            };
          };
          routing.routes = [
            {
              to = "::/0";
              via = "fd64::1";
            }
            {
              to = "0.0.0.0/0";
              via = outer4;
            }
            # The second layer under the guard: a packet to pool6 that
            # Jool did not translate ends here, never back on the link
            {
              to = cfg.pool6;
              type = "unreachable";
            }
          ];
        };
        routing.routes = [
          {
            to = cfg.pool6;
            via = "fd64::2";
          }
        ];
      };
    };

    systemd.services = {
      # I22: the links come up behind loaded tables
      ifstate.after = ["nftables.service"];
      # DP-G3, born guarded: the namespace exists with its guard, and
      # with forwarding off, before IfState puts a link into it. IfState
      # adopts a namespace that exists (same inode, ruleset kept), so an
      # apply changes nothing here.
      "${names.nat64.jool}-born" = {
        description = "The ${netns} namespace is born with its guard (DP-G3)";
        requiredBy = ["ifstate.service"];
        before = ["ifstate.service"];
        after = ["nftables.service"];
        path = [pkgs.iproute2 pkgs.nftables pkgs.procps];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          [ -e /run/netns/${netns} ] || ip netns add ${netns}
          ip netns exec ${netns} nft -f ${guard}
          ip netns exec ${netns} sysctl -q -w net.ipv4.conf.all.forwarding=0 net.ipv6.conf.all.forwarding=0
        '';
      };
      # Ordered after the network transaction and restarted by it
      # (PartOf: a namespace made again gets its guard and instance
      # back), but it never starts one: no Wants or Requires, so a
      # restart of the translator runs no network transaction (round 73;
      # N51). Not `requires`: the transaction also fails when some other
      # declared link is missing; the translator must not go down with
      # an absent second NIC. Idempotent: `instance add` only when missing.
      ${names.nat64.jool} = {
        description = "Jool NAT64 in the ${netns} namespace (specs/gateway.md G2)";
        wantedBy = ["multi-user.target"];
        after = ["ifstate.service"];
        partOf = ["ifstate.service"];
        path = [
          pkgs.iproute2
          pkgs.kmod
          pkgs.jool-cli
          pkgs.procps
          pkgs.gnugrep
          pkgs.gnused
          pkgs.python3
          pkgs.nftables
        ];
        # G8: a failure at boot (or one failed `jool` call) is tried
        # again; the script is idempotent
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = 5;
        };
        script = ''
          canon() { python3 -c 'import ipaddress, sys; print(ipaddress.IPv6Network(sys.argv[1], strict=False))' "$1"; }
          modprobe jool
          # The guard first, in one transaction: there is no moment with
          # an instance and no guard, and a start replaces it whole
          ip netns exec ${netns} nft -f ${guard}
          # Jool translates in prerouting and sends with dst_output(): it
          # needs no forwarding in the namespace (probe P2). Off, the
          # namespace's kernel cannot forward what Jool hands back.
          ip netns exec ${netns} sysctl -w net.ipv4.conf.all.forwarding=0 net.ipv6.conf.all.forwarding=0
          # Jool refuses a pool4 range that overlaps the namespace's
          # ephemeral ports; nothing opens a socket in the namespace.
          ip netns exec ${netns} sysctl -w net.ipv4.ip_local_port_range="1024 1099"
          # A pool6 that changed in the configuration: the live instance
          # is replaced (a NAT64 instance's pool6 cannot be updated).
          # Compared as networks, never as strings.
          live=$(ip netns exec ${netns} jool -i default global display 2>/dev/null | sed -n 's/^ *pool6: *//p' || true)
          if [ -n "$live" ] && [ "$(canon "$live")" != "$(canon ${lib.escapeShellArg cfg.pool6})" ]; then
            echo "nat64-jool: pool6 was $live, the configuration says ${cfg.pool6}: the instance is made again"
            ip netns exec ${netns} jool instance remove default
          fi
          if ! ip netns exec ${netns} jool instance display | grep -w default >/dev/null; then
            ip netns exec ${netns} jool instance add default --netfilter --pool6 ${cfg.pool6}
          fi
          # G3: pool4 is checked at every start, not only when the
          # instance is made: a start killed half way or one failed `add`
          # left Jool on its fallback of a few thousand ports. TCP and UDP
          # hold exactly the one range. ICMP holds two: the clients' ids
          # and, by mark, the health check's own (DP-G2). Or all are made
          # again.
          whole=1
          for proto in tcp udp; do
            entries=$(ip netns exec ${netns} jool pool4 display --$proto --csv --no-headers)
            if [ "$(printf '%s\n' "$entries" | grep -c .)" != 1 ] || ! printf '%s\n' "$entries" | grep -F '192.0.0.2,1100,65535' >/dev/null; then
              whole=0
            fi
          done
          entries=$(ip netns exec ${netns} jool pool4 display --icmp --csv --no-headers)
          if [ "$(printf '%s\n' "$entries" | grep -c .)" != 2 ] \
            || ! printf '%s\n' "$entries" | grep -E '^0,[A-Za-z]+,192\.0\.0\.2,1100,${toString (healthIds.first - 1)}(,|$)' >/dev/null \
            || ! printf '%s\n' "$entries" | grep -E '^${toString healthMark},[A-Za-z]+,192\.0\.0\.2,${toString healthIds.first},${toString healthIds.last}(,|$)' >/dev/null; then
            whole=0
          fi
          if [ "$whole" != 1 ]; then
            echo "nat64-jool: pool4 is not 192.0.0.2 1100-65535 (TCP, UDP) and 1100-${toString (healthIds.first - 1)} plus the health check's ${toString healthIds.first}-${toString healthIds.last} (ICMP): made again"
            ip netns exec ${netns} jool pool4 flush
            for proto in tcp udp; do
              ip netns exec ${netns} jool pool4 add 192.0.0.2 1100-65535 --$proto
            done
            ip netns exec ${netns} jool pool4 add 192.0.0.2 1100-${toString (healthIds.first - 1)} --icmp
            ip netns exec ${netns} jool pool4 add --mark ${toString healthMark} 192.0.0.2 ${toString healthIds.first}-${toString healthIds.last} --icmp
          fi
          # What the limits rest on (I7), and a second layer under the
          # host's masquerade: no flow is opened from the IPv4 side, and
          # a mapping answers only the address its client spoke to
          ip netns exec ${netns} jool -i default global update udp-timeout ${clock timeouts.udp}
          ip netns exec ${netns} jool -i default global update icmp-timeout ${clock timeouts.icmp}
          # G43: Jool's minimum (2 h); the per-/64 cap bounds a client
          ip netns exec ${netns} jool -i default global update tcp-est-timeout ${clock timeouts.tcpEstablished}
          ip netns exec ${netns} jool -i default global update tcp-trans-timeout ${clock timeouts.tcpTransitory}
          ip netns exec ${netns} jool -i default global update address-dependent-filtering true
          ip netns exec ${netns} jool -i default global update drop-externally-initiated-tcp true
        '';
      };

      # G23, §3.5: hysteresis on both sides, over windows of
      # rounds (`down` and `up`, nat64-health.py). While
      # healthy the beacon runs and names the /96; while unhealthy it is
      # stopped, so a query is refused at once. The runtime directory
      # outlives a restart: the state file lets a deploy resume.
      ${names.nat64.health} = {
        description = "NAT64 health check through the translator (specs/gateway.md G23)";
        wantedBy = ["multi-user.target"];
        after = ["${names.nat64.jool}.service"];
        wants = ["${names.nat64.jool}.service"];
        path = [
          pkgs.iputils
          pkgs.iproute2
          pkgs.jool-cli
          pkgs.nftables
          config.systemd.package
        ];
        # G14: root for `systemctl` and `ip netns exec`, little else
        serviceConfig =
          sandbox
          // {
            ExecStart = "${lib.getExe pkgs.python3} -u ${healthScript} ${healthConfig}";
            Restart = "always";
            RestartSec = 1;
            RuntimeDirectory = names.nat64.runtime;
            RuntimeDirectoryPreserve = true;
            # ping
            CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SYS_ADMIN"];
          };
        unitConfig.StartLimitIntervalSec = 0;
      };

      # G24: the beacon serves `ipv4only.arpa` and nothing else. It is
      # bound to the health check: CoreDNS keeps the records of a hosts
      # file that disappeared, so a dead check must take it down.
      ${names.nat64.beacon} = {
        description = "NAT64 health beacon: ipv4only.arpa only (specs/gateway.md G24)";
        bindsTo = ["${names.nat64.health}.service"];
        after = ["${names.nat64.health}.service" "ifstate.service"];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.coredns} -conf ${corefile}";
          DynamicUser = true;
          # G33: an unprivileged port, no capability
          CapabilityBoundingSet = [""];
          NoNewPrivileges = true;
        };
      };
    };
  };
}
