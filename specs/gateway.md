# gateway: the `router` and `nat-gateway` contract

The current contract of two clanServices and their private library.

| Part | What it is | Code |
|---|---|---|
| `nat-gateway` | IPv4 reach for clan machines that have no IPv4. Roles `gateway`, `client` | `services/nat-gateway` |
| `router` | The edge of a LAN with one WAN. Role `router` | `services/router` |
| `lib/gateway` | The mechanism of both: NixOS modules under `clanServices.gateway.*` | `lib/gateway/` |

- Status: `planned` (decided, not built), `built` (in code, eval or unit
  checked), `proven` (a named suite or check), `superseded by <id>`,
  `revoked`.
- History (rounds, probe evidence, reviews): the old `specs/gateway.md` (git commit `07b4427`).
- Human pages: `documentation/docs/gateway/`. Edit them with this file.
- Ids: `G..` are the decisions of §2. Use cases are in `specs/netif.md`
  (U3, U13, U14, U17). `D..` and `H..` are repo-wide (`specs/decisions.md`).
- Old section numbers that code comments still cite: §11.

## 1. Principles and scope

- **P1** IPv4-only networks are out of scope.
- **P2** Clan machines use an IPv6-only underlay where possible.
- **P3** Kubernetes is dual-stack inside (D67).
- **P4** A LAN serves any device with no setup on it: IPv4 stays there.
- **P5** Systemd runs what is needed to reach or repair a cluster.
- **P6** The safest option wins: default deny, no inbound port by default.
- **P7** Prefer components with native Prometheus metrics.
- **P8** No compatibility shim (AGENTS.md rule 10).

Fixed shape:

- One translator, one CLAT and one router per machine. Their links,
  namespaces, tables and units have fixed names (`lib/gateway/names.nix`).
  The services assert it.
- A machine is never both a gateway and a client. A gateway may be a
  Kubernetes node.
- Neither service declares a physical link, an address on one or a
  default route. netif does (`specs/netif.md` N10). The services read
  `clanServices.netif.zones` and `clanServices.netif.links`.
- A router judges its own links only. The NixOS firewall stays on (G25).
  No service sets `networking.firewall.enable = false`.
- Our own DNS64 is removed. Every client runs a CLAT and uses plain
  IPv6 resolvers. A provider's DNS64 is not ours (§8, fixtures).
- Stability over fast failover: a healthy gateway never looks sick, a
  sick one never looks healthy. Failover takes about 90 s. No metrics yet.

## 2. Decisions

One row per id, with later amendments and the owner's decisions folded
in. Full text: the old `specs/gateway.md` (git commit `07b4427`) §2 and §14.

| Id | Status | Current rule | Proof |
|---|---|---|---|
| G1 | proven | Two clanServices (`router`, `nat-gateway`) and one private lib (`lib/gateway`, not a clan service). Both read netif's zones and never declare links. | `nat-gateway` `NAT_GATEWAY_OK`; `router` `ROUTER_OK` |
| G2 | proven | Jool is the only translator. Every instance lives in a namespace of its own, declared in IfState with its veth pair; `lib/gateway` renders the Jool units. pool4 is `192.0.0.2 1100-65535`; the namespace's ephemeral ports are 1024 to 1099. | `nat-gateway` (G2 phases, `NAT_GATEWAY_IFSTATE_OK`); `checks.jool-available` |
| G3 | proven | IPv6 to IPv6: direct. An IPv6-only machine: its CLAT, then NAT64 on a gateway. A private IPv4 on a LAN: NAT44 on the router. A pod's IPv4: G5. | `nat-gateway`; `router`; `k3s-clat` |
| G4 | proven | Gateways are off-path. Each serves its own /96 (`pool6`) out of a prefix routed to it. A source allowlist built from the `client` role, in a table of its own (`inet nat64`, priority -10), stops an open relay. The host path never depends on the fabric. The DNS64 parts (listener, TTL cap) are revoked. | `nat-gateway` `NAT_GATEWAY_BASIC_OK` |
| G5 | proven | Pod IPv4 on an IPv6-only node leaves through the node's CLAT. The CLAT link, and the IPv6-only uplink, are in Cilium's `devices`, rendered by the kube services (D71). A /96 destination that embeds a private IPv4 is refused (G27). The stateless pod-pool mapping alternative is dropped (owner, 2026-12-05; git keeps its suite `k3s-clat-mapped`). | `k3s-clat` `K3S_CLAT_OK`; `rke2-clat` `RKE2_CLAT_OK` |
| G6 | proven | 1 to n gateways, active-active, no session sync. Each translates to its own public IPv4. Flows on a failed gateway stall, they do not reset. Two gateways is the default; one is allowed. | `nat-gateway-failover` `NAT_GATEWAY_CRASH_OK` |
| G7 | superseded by G23, G24 (clients); planned (LAN) | A clan client finds a live gateway by the beacon and the follower. Devices nobody configures (VRRP, RAs from every router, kea HA) wait for G17. | see G23, G24 |
| G8 | proven | Dual-stack is the router's base: kea DHCPv4, CoreRAD from the delegated prefix, NAT44, IPv6 inbound dropped by default. | `router` `ROUTER_OK` |
| G9 | planned (frozen) | IPv6-mostly (DHCP option 108, NAT64 on the router). Built: only the `pref64` advertisement. | `router` `ROUTER_RA_OK` (PREF64 only) |
| G10 | built (part) | A ULA address that netif declares on a zone link is advertised beside the public prefix. A generated /48 as a clan var is planned. | `router` `ROUTER_RA_OK` |
| G11 | proven | A zone is a netif zone label and one link. Per zone: `internet`, `allowTo`. Default deny between zones; replies pass. The router does not separate two hosts of one zone. An mDNS reflector is planned. Amended by G25, G29. | `router` (G11 phase; R10 to R14) |
| G12 | planned | Three classes of service: private (tailnet), public web (a tunnel from inside the cluster), direct (an open port). Built: no inbound port by default, `wanPorts`, IPv6 pinholes (G20). Not built: an IPv4 port forward, SIIT for inbound IPv4. | `router` R01 to R07 (no inbound) |
| G13 | built | The VPN control server is Headscale, a systemd service on a cloud machine with a public IPv4: the `headscale` clan service (D102, `specs/headscale.md`). | suite `headscale` |
| G14 | proven (part) | CoreDNS on the router: one resolver address per zone, answered in that zone only; forwards over TLS; static records; a hosts-file blocklist. Planned: the HaGeZi package and `blocklist.tier`. The `dns64` plugin is revoked. | `router` (G14 phases) |
| G15 | proven | CoreRAD sends router advertisements: every /64 on the link, RDNSS, DNSSL, PREF64. It does not react to a prefix change (G22 does). | `router` `ROUTER_RA_OK` |
| G16 | planned (later: an office site with two carriers; owner, 2026-11-30) | Two WANs on one router: failover changes one nft rule, no route. Locked criteria: move only when every target fails for several rounds, move back after minutes, zero moves at 30 % loss. The deleted fixture suite `gateway-dual-wan` (git keeps it) did not meet them. | none |
| G17 | planned (later: an office site with two carriers; owner, 2026-11-30) | Several routers on one site (VRRP, kea HA; WAN modes `dhcp` and `bgp`). Design only, after G16. | none |
| G18 | built | Metrics: exposed on the fabric address, never a zone or the WAN. CoreDNS (9153) and CoreRAD (9430) serve on `clanServices.gateway.router.metricsAddress`: `::1` by default, the fabric loopback when the machine is a `monitoring` target, whose server then scrapes them (review 2026-12-08, R33). The NAT64 health state (`health.json`) reaches Prometheus through the monitoring target's clan state probe (`clan_nat64_*`, `specs/host-services.md` §9.7). Stable rule comments. | nix-unit `test_hookStaticAndPods` (the hook's settings); no suite boots a monitored router |
| G19 | planned | Flow records and capture are a later slice. | none |
| G20 | proven (`translated`) | A public service prefix: one /64 of the delegation (`servicePrefix.subnet`) is rewritten to a stable /64 (`servicePrefix.stable`), host part kept. `expose` lists the pinholes; the WAN reaches nothing else there. A LAN host that calls a public service address is answered through the router (hairpin). Planned: `literal` mode. | `router` (G20 phase, `ROUTER_HOOK_OK`) |
| G21 | deleted (owner, 2026-11-30) | Owned address space is announced by a `routed-fabric` border only. Neither service renders a BGP session. Design only. | none |
| G22 | proven | A prefix change is handled, not waited out. A hook retires the old prefix (advertised deprecated, 2 h), replaces the service rule, keeps state on disk, and rejects a LAN source outside the delegation at once. Amended by G30, G31. | `router` `ROUTER_HOOK_OK` |
| G23 | proven | Every client runs a CLAT: Jool SIIT in a namespace, `192.0.0.1` on the host, an IPv4 default route into it. A follower keeps its `pool6` on a live gateway: it moves after 60 s without its gateway's beacon, to a gateway that answered 5 of the last 10 rounds, never back, no hold. It keeps no state. | `checks.clat-follow` `CLAT_FOLLOW_SIM_OK`; `nat-gateway-failover`; `nat-gateway-loss` `NAT_GATEWAY_LOSSY_CANDIDATE_OK` |
| G24 | proven | The health beacon: a CoreDNS that serves `ipv4only.arpa` only, started and stopped by the gateway's health check, reachable by declared clients only. An answer is proof only for that gateway's own /96. Address: superseded by G33. | `nat-gateway` `NAT_GATEWAY_FOREIGN_PREFIX_OK`; `nat-gateway-withdraw` |
| G25 | proven | Ownership by link. The router's table judges a packet only when it enters or leaves by a router link (WAN or zone link). The NixOS firewall stays on (eval assertion); on a router link a packet passes both. Crossing to unzoned links is named: `zones.<z>.fabric`, `zones.<z>.hostPorts`, `wanPorts`. A zone link is never a Cilium device (eval refusal in k3s, rke2). | `router-kube` `ROUTER_KUBE_OK`; nix-unit `test_ownLinksOnly`, `test_node` |
| G26 | proven | Each translator namespace has a default-deny table `inet guard`, loaded by the Jool unit before an instance exists. Forwarding is off there. `pool6` (gateway) and the CLAT address (client) are `unreachable` routes there. The health check reads the guard; a gateway that cannot load it withdraws its beacon. | `nat-gateway` `NAT_GATEWAY_GUARD_RESTARTS_OK`; `nat-gateway-hostile` N06, N07, N10, N11, C06, N17 |
| G27 | proven | Policy before translation. `inet nat64` refuses, while the packet is IPv6: a destination outside `pool6`, an undeclared source, a protocol or ICMPv6 type without an IPv4 twin, a private embedded IPv4. It checks what comes back out. The bound on one source is G43. Jool's timeouts are pinned. | `nat-gateway-hostile` N05, N08, N09, N12 to N16; `nat-gateway-kube`; nix-unit `test_limitBound` |
| G28 | proven | A CLAT host forwards IPv6 for its CLAT only (table `inet clat`), and between links a service declares in `clan.networkFacts.forwardLinks` or `clanServices.gateway.clat.forwardLinks` (O7). | `nat-gateway-hostile` C01 to C04, C07, C08; `k3s-clat` |
| G29 | proven | The router's two firewalls render from one value (`offered`, per link). ICMP is accepted by type; echo over 20/s (burst 40) is dropped ahead of connection tracking. A router needs a zone. The service /64 alone runs the hook. `ifstate.service` is after `nftables.service`. | `router` R17, R19, R20; nix-unit `test_bothFirewallsAgree`, `test_wanPortsBothFirewalls`, `test_noZones` |
| G30 | proven | The prefix hook takes a delegation only when it is global unicast, a /32 to a /64, overlaps none of the router's own prefixes; at most 8. The hook runs in a sandbox. | `router` R18; nix-unit `test_hookSandboxed` |
| G31 | built | PD file contract (netif N16): prefixes = the delegation; an empty file = lost, retire at once; no file = no answer since boot. No file in the first 120 s of uptime keeps the stored prefix; a timer runs the hook at 125 s. | `router` R23, R24; `router` (hook phase); nix-unit `test_hookRecheckTimer`. No run is recorded in the specs |
| G32 | built | `zones.<z>.fabric = true` is the one option towards the fabric (§5.3). The router translates nothing towards the fabric: the zone's static networks are its fabric origin (D77). A zone host is `world` for Cilium (H21). | `router-kube` `ROUTER_KUBE_H21_OK`, `ROUTER_KUBE_DENY_OK`; nix-unit `test_fabricOrigin`, `test_fabricZoneFact`. No run is recorded in the specs. Gap X-5 |
| G33 | built | The beacon is `<pool6>::192.0.0.170`. A DNAT in `inet nat64` turns a query to it into one for CoreDNS on `[fd64::1]:5364`. An answer proves the route to that `pool6`. The role option `address` is gone. | `nat-gateway-kube` `NAT_GATEWAY_KUBE_BEACON_OK`; `nat-gateway-hostile` N02; nix-unit `test_beaconInPool6`. No run is recorded in the specs |
| G34 | proven | Only declared clients create translator state (DP-G1, DP-G3). The allowlist is also inside the translator namespace, in chain `clients` at prerouting -300, ahead of Jool: the gateway host's own packets, a pod's and a hostNetwork pod's never pass the host's forward chain. ICMPv6 errors pass (they open nothing). Both namespaces are born with their guard and forwarding off: `nat64-jool-born` and `clat-born` run before `ifstate.service`, IfState adopts the namespace. | `nat-gateway-hostile` N18, N19; `nat-gateway` (negative proof, both layers); nix-unit `test_namespaceAllowlist`, `test_bornGuarded` |
| G35 | proven | A client cannot take a healthy gateway out of service (DP-G2). The health check sends from the host's address on the translator link (`fd64::1`), reaches its own targets only, uses one fixed ICMP id per target (1000 + n) and, by mark 100, a pool4 range of its own (`65436-65535`). | `nat-gateway-hostile` N20, N16 |
| G36 | built | The beacon answers the /64 of every declared source (DP-G4): a client that asks from another address of its /64 still hears which gateway lives. It names the /96 and translates nothing; the translator's allowlist stays exact. The follower knows the client's declared sources: silent beacons and a source outside every declared /64 end it as a failed unit (exit 78, `RestartPreventExitStatus`). | `nat-gateway` (inside and outside the /64); nix-unit `test_beaconAnswersThePrefix` |
| G37 | proven | A CLAT has two modes (DP-G5): the instance's gateways (the follower) and a provider's NAT64 prefix (`provider.pool6`: static, no beacon, no follower, no gateway needed). The mapped mode is dropped (owner, 2026-12-05). The IPv6-only suites run on the service's CLAT and translator. | `netif-v6only`; nix-unit `test_providerMode` |
| G38 | proven | Path MTU discovery through both translators. (a) The gateway's host address on its translator link is `192.0.0.3`: its own "fragmentation needed" must not seem to come from the client's `192.0.0.1`. (b) The CLAT host accepts an ICMPv6 error from a /96 source that embeds a private IPv4 address (a router on the IPv4 path); it opens nothing, the host takes it only as `related`. Found in part 2 by `netif-v6only` on the service's code. | `netif-v6only` (the IPv4 hop behind NAT64 is 1400) |
| G39 | proven | A router cannot lock out its own deploy path (DP-G7, Q5). A zone's `ssh` opens `services.openssh.ports`. The link that holds a declared deploy address must offer every sshd port: eval error. A deploy address that is no static address of the machine (a name, a DHCP address) needs `deployZone`: a zone, the WAN zone, or `"unzoned"`. clan's default host name is no declared address. | `router` `ROUTER_DEPLOY_PATH_OK`; nix-unit `test_deployPath` (9 cases) |
| G40 | proven | A forged router advertisement on the WAN moves no zone address (DP-G8). A WAN with a DHCPv6 address takes no prefix from an advertisement (`accept_ra_pinfo = 0`, `autoconf = 0`). On every WAN that listens to advertisements the zones' static IPv6 prefixes are looked up in table 250 ahead of `main`. | `router` R25 |
| G41 | proven | A zone host sends only with a source that is routed back to its zone link (DP-S2): `fib saddr . iif oif missing` drops in prerouting raw, ahead of connection tracking. Exempt: the unspecified address. On a router that is a kube node the shared source filter allows a fabric zone's own networks on that zone's link. | `router` R26, R13, R14 |
| G43 | built | One source /64 cannot fill pool4 with any protocol (DP-G2, I7; owner, 2026-12-08). Rate limits bound new flows, not held ones: an idle TCP flow kept a port for Jool's 2 h. Now: a cap on the open flows of each source /64 and limit, every protocol together (`connections`, `ct count` in `inet nat64`, counters `nat64-conns-*`); Jool's `tcp-est-timeout` 2 h, its minimum (Jool refuses the owner's 30 min: "The 'tcp-est' timeout (1800000) is too small. (min: 7200000)", VM run 2026-12-08; the cap on open flows is the bound), `tcp-trans-timeout` 4 min; conntrack keeps a translated flow at least as long as Jool keeps its mapping, on both legs (ct timeout objects `jool6-*`, `jool4-*`: TCP established 2 h 4 min, UDP 5 min; ICMP 60 s by sysctl), so the count never misses a held port and a flow Jool dropped leaves the table. Eval bound: `connections + newFlowsBurst + newFlows x 240 <= 64 336` (a closed TCP flow leaves the count at once, Jool holds its port 240 s). `nf_conntrack_max` 524 288 (eval floor: 2 legs x 3 protocols x 64 436 = 386 616), hash 131 072. | `nat-gateway-hostile` N21; nix-unit `test_limitBound`, `test_trustedBound`, `test_connectionCap`, `test_conntrackFloor`, `test_joolGlobals` |
| G44 | built | The prefix hook knows the zones' other prefixes (review 2026-12-08, E4, E5). (a) A zone's static global IPv6 prefix (inside `2000::/3`) is the router's own: its hosts reach the WAN with it beside the delegation. Both egress checks allow the set `static` (the zone source check already proved the source is at home on its link). Before, the first zone with a delegated /64 cut every static global zone off the WAN. (b) DP-K7 on a router that is a kube node: for the delegated /64 of each zone without `fabric = true` (current and retired prefix) and each of the node's own IPv6 pod CIDRs (kube network facts) the hook keeps one policy rule `from <pods> to <64> prohibit` at priority 80, and no other rule there; the ownership registry gives the priority to the hook, so an IfState apply keeps them. Cilium's BPF host routing asks the FIB with the packet's source (a `prohibit` result is a drop, `DROP_NO_FIB`), and the kernel's forwarding honours the rule too. Rejected: a netdev egress chain on the zone links. Cilium's redirect skips the netfilter egress hook: the pod's packets reached the zone host and the chain counted 0 (`router-kube`, VM run 2026-12-08). Static zone networks stay in the eval-time `offLimits` export. | (a) `router` `ROUTER_STATIC_GLOBAL_OK`; (b) `router-kube` `ROUTER_KUBE_OFF_LIMITS_OK` (an ISP line: DHCPv4, DHCPv6, a delegated /60; control: without the rule the pod's packets arrive); (a, b) `checks.router-prefix`; nix-unit `test_hookStaticAndPods` |
| G42 | proven (k3s) | On a router that is a kube node the links of the zones with `fabric = true` are Cilium devices (DP-K23): Cilium serves a LoadBalancer address only on its devices. The router export names `fabricZones` and `offLimits` (the networks of the other zones, DP-K7). | `router-kube` `ROUTER_KUBE_GUEST_LB_OK` |

### 2.1 Other id families that code or suites cite

| Id | Meaning | Where it holds |
|---|---|---|
| O7 | Default-deny IPv6 forwarding on a CLAT host, opened by `forwardLinks` | G28 |
| G-A3, G-A7, G-A8 | `wanPorts` reached one firewall of two; a router without a zone rendered an empty nft set; `servicePrefix` alone ran no hook | G29 |
| G-A5 | The prefix hook ran unsandboxed | G30 |
| P2, P6 | Jool translates with forwarding off in its namespace; the guard's two chains read 0 on a sound translator | G26 |
| P3 | Jool drops a new flow on a full pool4 in silence | G27, GW-3 |
| P4 | A DNAT of the beacon into `pool6` works on a kube node | G33 |
| P5 | No moment at boot with links up and no tables (5 boots) | G29 |
| PR5 | A MAC override and a VLAN 0 WAN | netif N43, N44; fixture `gateway-wan` |

I-ids are the invariants of §7. Verdict ids `N..`, `C..`, `R..` are in §8.3.

## 3. nat-gateway as built

### 3.1 The translator namespace (gateway)

| Object | Value |
|---|---|
| Namespace | `nat64`, declared in IfState (an apply keeps it) |
| Host link | `jool0`: `192.0.0.3/29`, `fd64::1/64`. Never `192.0.0.1`: every CLAT host owns that address, and a client drops the gateway's own ICMP error when it seems to come from itself (G38) |
| Inside link | `jool1`: `192.0.0.2/30`, `fd64::2/64` |
| Jool instance | `default`, NAT64, netfilter mode, `--pool6 <pool6>` |
| pool4 | `192.0.0.2 1100-65535` for TCP and UDP: 64 436 ports each. ICMP: `1100-65435` for the clients and, by mark 100, `65436-65535` for the health check (G35) |
| Jool globals, set at every start | `udp-timeout 5 min`, `icmp-timeout 1 min`, `tcp-est-timeout 2 h` (Jool's minimum), `tcp-trans-timeout 4 min` (G43), `address-dependent-filtering`, `drop-externally-initiated-tcp` |
| Host route | `<pool6> via fd64::2` |
| Namespace routes | defaults via the host; `<pool6>` `unreachable` |
| Namespace sysctls | forwarding 0 (both families); `ip_local_port_range = 1024 1099` |
| Host | forwarding 1 (both families), `filterForward = true`, masquerade `jool0` to the uplinks |
| Host conntrack (G43) | `nf_conntrack` loaded at boot, hash 131 072, `nf_conntrack_max` 524 288 (eval floor); ICMP and ICMPv6 entries 60 s; translated TCP and UDP flows get the ct timeout objects of `inet nat64` on both legs |

Unit `nat64-jool` (oneshot, `Restart=on-failure`, 5 s; `After` and
`PartOf` `ifstate.service`, never `Wants` or `Requires`), in order:
`modprobe jool`; the guard in one `nft -f` transaction; the namespace
sysctls; the instance replaced when the live `pool6` differs (compared
as networks) or added when missing; pool4 made whole when a protocol
does not hold exactly the one range; the Jool globals.

### 3.2 The guard (`guard.nix`, table `inet guard` in the namespace)

- Checked at build time with `nft --check`.
- Chain `clients` (prerouting, priority -300, ahead of Jool's -75): a
  packet to `pool6` passes only from a declared source (set `clients`),
  or as the health check's echo request (from `fd64::1` to one of its
  targets; it gets mark 100), or as an ICMPv6 error. Everything else:
  `guard-undeclared` (G34).
- Chain `leftover` (prerouting, priority 0, `policy drop`): what Jool
  handed back. ND on `jool1` passes. Counters `guard-noise-in`,
  `guard-leftover`.
- Chain `leaving` (postrouting, `policy drop`): only a translated packet
  leaves: IPv4 from `192.0.0.2`, IPv6 from `pool6`, Jool's own ICMPv6
  errors, ND. Counters `guard-noise-out`, `guard-leaving`.
- `guard-leftover` and `guard-leaving` read 0 on a sound translator.
- The host's `nftables.service` never touches it.

### 3.3 The host table `inet nat64` (allowlist and policy)

| Chain | Rule, in order | Counter |
|---|---|---|
| `to_translator` (to `jool0`) | IPv4 that answers no masqueraded flow | `nat64-unsolicited4` |
| | destination outside `pool6` | `nat64-not-pool6` |
| | undeclared source (a `related` ICMPv6 error passes first) | `nat64-undeclared` |
| | L4 other than TCP, UDP, ICMPv6 (admin-prohibited) | `nat64-protocol` |
| | ICMPv6 type without an IPv4 twin | `nat64-icmp-type` |
| | embedded IPv4 in `private6` (admin-prohibited) | `nat64-private` |
| | the meters and the cap on open flows (§3.4) | `nat64-flows-*`, `nat64-conns-*`, `nat64-packets-*` |
| | a passed new TCP or UDP flow gets Jool's lifetime (G43) | |
| `from_translator` (from `jool0`) | back to declared clients only | `nat64-return-undeclared` |
| | IPv6 source must be `pool6`; IPv4 source must be `192.0.0.2` | `nat64-return-source`, `nat64-pool4-source` |
| | IPv4 out through an uplink only | `nat64-not-uplink` |
| | second layer, reads 0 | `nat64-private-post` |
| | a new IPv4 TCP or UDP flow gets Jool's lifetime (G43) | |
| `input` | a beacon query from a source outside the /64 of every declared source (G36) | `beacon-undeclared` |
| | IPv4 from `jool0` (the translator is no way into the gateway) | `nat64-host` |
| | other IPv6 from `jool0` (answers to health pings and ND pass) | `nat64-host6` |
| `beacon` (nat, prerouting) | DNAT `<pool6>::192.0.0.170` port 53 to `[fd64::1]:5364` | |
| `postrouting` (nat) | masquerade `jool0` to the uplinks | `nat64-masquerade` |

- The allowlist is three sets: `trusted`, `default`, `custom`
  (`flags interval; auto-merge`). A client's sources are its CLAT
  address, the static IPv6 addresses netif declares on its uplink zone,
  and its `sources`.
- `private.nix` renders `private4` and `private6` from one list:
  `0/8`, `10/8`, `100.64/10`, `127/8`, `169.254/16`, `172.16/12`,
  `192.0.0/24`, `192.168/16`, `198.18/15`, `224/3`. Documentation
  ranges are not in it.
- An instance of gateways only is allowed: the empty allowlist lets
  nobody through.

### 3.4 Rate limits

| Tier | New flows per source /64 | Open flows per source /64 | Packets per source /64 |
|---|---|---|---|
| `default` | 50/s, burst 200 | 4 096 | 20 000/s, burst 40 000 |
| `trusted` | 200/s, burst 4 000 | 8 192 | 200 000/s, burst 400 000 |

- A member of a kube cluster defaults to `trusted` (read from the
  `kube_cluster` exports). The tier is a source address, not a
  credential.
- A meter holds one entry per source /64. A full meter refuses a new
  source (`nat64-*-full`). Replies are not limited.
- Open flows (G43): `ct count` per source /64, every protocol together.
  A flow counts while conntrack holds it and is not closed (TCP
  `TIME_WAIT` and `CLOSE` leave the count).
- A client with a limit of its own gets its own meters, ahead of the
  tiers. Its sources may overlap no other tier or client (eval).
- Bound (I7, eval, G43): `connections + newFlowsBurst + newFlows x 240 s
  <= 64 336` (the clients' ICMP ids, the smallest range): the open
  flows, plus the TCP flows that closed but whose port Jool holds for its
  transitory 240 s. So one source /64 cannot fill pool4 alone, with any
  protocol. Several sources together can: that is the size of one pool4
  address, not a limit.

### 3.5 Health, beacon, failover

- `nat64-health` (sandboxed, `Restart=always`): one round a second. It
  pings each target through the gateway's own translator, from
  `fd64::1`, with one fixed ICMP id per target (1000 + n) in a pool4
  range of its own (G35): a full ICMP pool cannot fail it.
- A round is good when `quorum` (2) targets answer and the guard is
  loaded (read every 10 rounds).
- Down: `down` (30) of the last 60 rounds are bad. The beacon unit is
  stopped; a query is refused at once.
- Up: the last `up` (120) rounds hold at most 5 % bad ones.
- A restart of the check alone resumes an `up` state younger than 60 s;
  a reboot starts cold. A missing guard is logged once and the Jool unit
  restarted, at most once a minute.
- Every 10 rounds it reads pool4's ranges and Jool's counters
  (`JSTAT_BIB_ENTRIES`, `JSTAT_SESSIONS`; never a dump of the BIB
  tables, which is slowest near a full pool) into
  `/run/nat64-gateway/health.json`: `ports` per protocol, `held`,
  `sessions`, `percent`. The counter is for every protocol together, so
  `percent` is `held` against the smallest protocol's ports: an upper
  bound for each protocol. It logs a change of band (50, 80, 95 %) and a
  read that fails. A full pool4 never withdraws the beacon.
- `nat64-beacon` (CoreDNS, `DynamicUser`, no capability) is `BindsTo`
  the health check. It serves `ipv4only.arpa` only, on `[fd64::1]:5364`.
- Eval refuses: fewer than 3 targets, a private target, a `pool6` that
  is not a /96 network, two gateways with overlapping `pool6`.

### 3.6 Exports and facts

| Name | Set by | Content | Read by |
|---|---|---|---|
| export `nat_gateway` | gateway | `uplinkZone`, `offLimits` (no `clat.interface`: that marks a gateway) | k3s, rke2 (D71: the uplink joins `devices`; DP-K7) |
| export `nat_gateway` | client | `clat.interface = "clat0"`, `uplinkZone` | k3s, rke2 (D71: `clat0` and the IPv6-only uplink join `devices`) |
| fact `fabricInside` | both | `jool0`; `clat0` | routed-fabric's and kube's guards (D73) |
| fact `forwarding` | both | `true` | netif (`accept_ra = 2`) |

Every export carries `schemaVersion = 1`. The router's exports are in §5.3.

## 4. CLAT as built

### 4.1 The namespace and the host table (`clat.nix`)

| Object | Value |
|---|---|
| Namespace | `clat`, declared in IfState |
| Host link | `clat0`: `192.0.0.1/29`, `fd00:c1a7::1/64` |
| Inside link | `clat1`: `192.0.0.2/29`, `fd00:c1a7::2/64` |
| Jool instance | `clat`, SIIT, `pool6` = the first gateway's at first start |
| Mapping (EAMT) | `<clat.address>/128` to `192.0.0.1/32`, compared as addresses |
| Host routes | IPv4 default via `192.0.0.2`, MTU = uplink MTU less 20; `<clat.address>/128 via fd00:c1a7::2` |
| Namespace routes | IPv6 default via the host; the CLAT address `unreachable`; no IPv4 default |
| Proxy NDP | for the CLAT address on the uplink links, when `proxyNdp` |
| Host | `net.ipv6.conf.all.forwarding = 1` |

- Unit `clat`: as `nat64-jool` (guard first, sysctls, instance, mapping).
  It never changes a live `pool6`: that is the follower's.
- The guard is the same shape as §3.2. `leaving` lets out the CLAT
  address as IPv6 source and IPv4 to `192.0.0.1`.
- Table `inet clat` (stateless forward chain; Cilium attaches to
  `clat0`):

| Chain | Drops | Counter |
|---|---|---|
| `to_clat` | a destination that is not the CLAT address | `clat-not-address` |
| | a source outside every gateway's /96 (an ICMPv6 error passes) | `clat-foreign-source` |
| | a /96 source that embeds a private IPv4 | `clat-private-source` |
| `from_clat` | a source that is not the CLAT address | `clat-spoof` |
| | a destination outside every gateway's /96 | `clat-not-gateway` |
| `forward` | other IPv6, unless a forward link is one of its two links | `clat-forward` |
| `input` | unsolicited IPv4 from `clat0`; IPv6 other than ND | `clat-unsolicited`, `clat-host6` |

- Known limit: an ICMP echo over 1232 bytes of payload through the CLAT
  gets no answer (Jool SIIT drops fragmented ICMP).
- Known window: after `clat0` is made again Cilium attaches late; pod
  IPv4 is down 9 to 18 s. IfState never remakes the link on an apply.

### 4.2 The follower (`clat-follow.py`, unit `clat-follow`)

- Sandboxed, `Wants` and `After` the CLAT unit, `Restart=always`. It
  waits by itself while there is no instance.
- Every round it reads the live `pool6` from Jool (its only state) and
  asks each gateway's beacon, by address, for `ipv4only.arpa`.
- An answer counts only when it names that gateway's own /96 (from the
  inventory). Another prefix is silence and is logged once.
- The move rule (`Follower.step`, no I/O):
  1. While a beacon names the CLAT's /96: do nothing.
  2. The clock starts at the first round in which none names it. A
     round with no answer at all does not reset it.
  3. After `followAfter` (60 s): move to the beacon that named its own
     /96 in 5 or more of the last 10 rounds, the one with most answers.
  4. Never back on its own. No hold after a move.
  5. When no candidate qualifies: stay.
- `checks.clat-follow` (`CLAT_FOLLOW_SIM_OK`) runs the real script on
  a fake clock: 200 seeded runs at 10 % loss all move within 64 s; 4 of
  10 never moves; no move back; a foreign prefix is ignored.

## 5. router as built

### 5.1 Zones and the WAN

- `wanZone` names exactly one netif link. A second WAN is G16.
- A zone is a netif zone label with exactly one link (eval). From netif
  the service takes: the link, the router's address there (first IPv4,
  first IPv6: gateway, DHCP router, resolver), the zone's /64 of the
  delegation (`prefixDelegation.assign`), its static networks
  (`prefixes`).
- Eval refuses: no zone; a zone without a link; two links in a zone; a
  zone link with `ra = true`; the router's IPv4 in the upper half of the
  subnet; a delegated subnet that is not a /64; `servicePrefix.subnet`
  assigned to a link; a pinhole outside `servicePrefix.stable`; an
  unknown `allowTo`; the NixOS firewall off.
- Sysctls: forwarding 1 for both families, machine-wide.

### 5.2 The nft tables

| Table | Owner | Content |
|---|---|---|
| `inet router` | `nftables.service` | NAT44 to the WAN; chain `wan` (raw): a WAN source inside the router's own networks, loopback or multicast is dropped (`WAN spoofed source`); `input` and `forward` with `policy drop`, for router links only |
| `inet router_svc` | the prefix hook | the service rewrite (G20), the hairpin, the sets `delegated` and `static` (G44), a WAN source inside the delegation dropped; forwarded IPv6 to the WAN from a source outside both sets is rejected |
| `netdev router_src` | the prefix hook | on LAN ingress: IPv6 to the WAN from a source outside `delegated` and `static` is rejected (`policy-fail`) |
| IPv6 rules at priority 80 | the prefix hook | on a kube node: `from <pod CIDR> to <a closed zone's delegated /64> prohibit` (G44, DP-K7) |
| NixOS firewall | `nftables.service` | per router link exactly the `offered` ports; reverse path filter off by default |

`inet router` `input`, in order: not a router link: accept; echo over
the rate: drop; established; ICMP by type (RFC 4890), the rest counted
(`input icmp dropped`); DHCP client replies on the WAN; `offered` per
link; `hostPorts`; DNS to the zone's own address; `input dropped`.

`inet router` `forward`, in order: no router link: accept; fabric zone
to unzoned (stateless); established; invalid dropped; zone to WAN
(`internet`); zone to zone (`allowTo`); unzoned to WAN; unzoned to
fabric zone; pinholes; `forward dropped`.

`offered` (G29), per link:

| Link | TCP | UDP |
|---|---|---|
| zone link | 53 on the resolver address; sshd's ports (`services.openssh.ports`) with `ssh` | 53 on the resolver address; 67 with DHCPv4 |
| WAN | `wanPorts.tcp` | `wanPorts.udp` |

The SSH ports are the ones sshd listens on (G39). A link the machine is deployed over must offer them: eval error.

### 5.3 `zones.<z>.fabric = true`: three effects

1. **Firewall.** The zone and the unzoned links exchange flows in both
   directions. The rule for packets from the zone is stateless: Cilium
   sends a pod's packets out of the zone link past netfilter.
2. **Fact.** The zone's links join `clan.networkFacts.fabricInside`
   (D73), so routed-fabric's guard lets the zone's hosts reach fabric
   addresses through this machine.
3. **Export.** The zone's static networks become
   `fabric_origin.prefixes` (D77). routed-fabric originates them from
   this member only; every member routes them here. The router
   translates nothing. A zone host keeps its address on every node, so
   Cilium sees `world`: it reaches only pods labelled
   `clan.lol/outside=allow` (H21).

Off (default): the router drops what the zone sends to an unzoned
link. Delegated prefixes are runtime values and stay out of the origin.

Other crossings: unzoned links always reach the WAN.
`zones.<z>.hostPorts` lets a zone reach the ports the machine opens to
everyone. Export `router` (`wanZone`, `zones`): on a kube node the WAN
joins Cilium's `devices` and a zone link never does (D71).

### 5.4 DHCPv4, DNS, router advertisements

- kea: per zone with `dhcp` and an IPv4 address. Pool: the upper half
  of the subnet. Subnet id: the first 28 bits of SHA-256 of the zone's
  name, plus one (a collision fails eval). Leases persist.
- CoreDNS: only when a zone has an address. One `bind` per zone
  address; `hosts` records, a hosts-file blocklist, `forward` (TLS with
  `tlsServerName`), `cache 30`, metrics on `metricsAddress` port 9153 (`[::1]`, or the fabric loopback on a monitoring target, G18).
- CoreRAD: only with a zone that takes a delegated /64. Its config is
  the hook's runtime file `/run/router/corerad.toml`. Lifetimes:
  preferred 45 min, valid 90 min. Metrics on `metricsAddress` port 9430 (G18).

### 5.5 The prefix hook (`router-prefix.py`, unit `router-prefix`)

- Runs when a zone takes a delegated /64 or `servicePrefix` is set.
- Triggers: path unit on `/run/netif/pd/<wan>`; timer at 125 s of
  uptime; `Restart=on-failure` every 10 s.
- Input (G30): a word is kept only when it is inside `2000::/3`, a /32
  to a /64 and overlaps none of the router's own static IPv6 prefixes.
  At most 8. Each refusal is one journal line.
- Its settings also hold the zones' static global prefixes, whether
  each advertised zone is a fabric zone, and the node's own IPv6 pod
  CIDRs (G44). The tables are rendered by one pure function (`render`),
  which `checks.router-prefix` runs on a sample.
- File contract (G31): prefixes = the delegation; empty = lost; absent
  = no answer since boot (kept for 120 s of uptime, then believed).
- On a change it: writes CoreRAD's config with the old prefix
  `deprecated` (preferred 1 s, valid 2 h) and restarts CoreRAD
  (`--no-block`); loads its two tables, one transaction each, each with
  a generation; keeps the prohibit rules of G44 (b) equal to the closed
  /64s; keeps state in `/var/lib/router/prefix.json`.
- It reads the file again before it exits (systemd drops a path event
  that fires while it runs). A subnet id that does not fit the
  delegation gets nothing.
- Sandbox: `ProtectSystem=strict`, `CAP_NET_ADMIN` only, `AF_UNIX` and
  `AF_NETLINK` only, `IPAddressDeny=any`, writes `/run/router` and
  `/var/lib/router`.
- `router-prefix-tables` deletes both tables and the rules at priority
  80 when the hook is removed.

## 6. Options

### 6.1 `nat-gateway`

| Role | Option | Default | Meaning |
|---|---|---|---|
| gateway | `pool6` | required | The gateway's own /96, inside a prefix routed to the machine |
| gateway | `uplinkZone` | `"wan"` | netif zone whose links carry the public IPv4 |
| gateway | `health.targets` | `1.1.1.1`, `8.8.8.8`, `9.9.9.9` | Public IPv4 addresses, three or more. Give each gateway its own list |
| gateway | `health.quorum` | 2 | Targets that must answer in a round |
| gateway | `health.down` | 30 | Withdrawn when this many of the last 2 x `down` rounds are bad |
| gateway | `health.up` | 120 | Back when the last `up` rounds hold at most 5 % bad |
| gateway | `limits.{default,trusted}.{newFlows,newFlowsBurst,packets,packetsBurst,connections}` | §3.4 | Per tier. Set for the instance (`roles.gateway.settings`) or per gateway |
| client | `clat.address` | required | The CLAT's own IPv6 address, from the machine's /64 |
| client | `clat.mtu` | `null` | `null`: the smallest uplink MTU less 20 |
| client | `uplinkZone` | `"wan"` | Its static IPv6 addresses join the allowlist |
| client | `proxyNdp` | `true` | Answer for the CLAT address by proxy NDP on the uplink |
| client | `sources` | `[]` | More IPv6 sources for the allowlist (a SLAAC address) |
| client | `provider.pool6` | null | A provider's NAT64 prefix. The CLAT runs on it and follows no gateway; the instance needs no gateway then (G37) |
| client | `tier` | `null` | `null`: `trusted` for a kube member, else `default` |
| client | `limits.{newFlows,newFlowsBurst,packets,packetsBurst,connections}` | `null` | This client's own number on every gateway |

Machine options (not role settings): `clanServices.gateway.clat.forwardLinks`
(`[]`), `clanServices.gateway.clat.followAfter` (60),
`clanServices.gateway.nat64.health.resume` (60).

### 6.2 `router`

| Option | Default | Meaning |
|---|---|---|
| `wanZone` | `"wan"` | netif zone of the WAN link. Exactly one link |
| `zones.<z>.internet` | `true` | The zone may reach the WAN |
| `zones.<z>.allowTo` | `[]` | Zones this zone may open flows to |
| `zones.<z>.dhcp` | `true` | Serve DHCPv4: the upper half of the subnet |
| `zones.<z>.ssh` | `true` | The zone may reach the router's SSH: the ports sshd listens on (G39) |
| `deployZone` | null | The zone the machine is deployed over, or `"unzoned"`. Needed when the deploy address is no static address of the machine (G39) |
| `zones.<z>.hostPorts` | `false` | The zone may reach the ports the machine opens to everyone |
| `zones.<z>.fabric` | `false` | §5.3 |
| `wanPorts.tcp`, `wanPorts.udp` | `[]` | Ports of the router itself that the WAN may reach |
| `domain` | `null` | Search domain: DHCPv4 option 119 and DNSSL |
| `pref64` | `null` | A NAT64 prefix to advertise. Only the advertisement (G9) |
| `dns.upstream` | Cloudflare over TLS (3) | Upstream resolvers |
| `dns.tlsServerName` | `"cloudflare-dns.com"` | TLS name of the `tls://` upstreams |
| `dns.blocklist` | `null` | A hosts file of blocked names |
| `dns.records` | `{}` | Static records: name to address |
| `servicePrefix.subnet` | `null` | Subnet id of the delegation kept for Services. No link gets it |
| `servicePrefix.stable` | `null` | The stable /64 the public /64 is rewritten to. Set both or neither |
| `servicePrefix.expose` | `[]` | Pinholes `{ address; protocol; ports; }`, inside `stable` |

## 7. Invariants

Numbered invariants (code comments cite "invariant N"):

1. Neither service declares a physical link, a VLAN, an address on one
   or a default route: only its translator namespace and veth pair.
2. A router with default settings accepts no inbound WAN connection.
3. No flow passes between two zones unless `allowTo` names the pair.
4. A NAT64 gateway translates only for its declared clients.
5. A metrics endpoint is never reachable from the WAN or a LAN zone.
6. Globals have fixed names, because a machine runs one translator,
   one CLAT and one router (asserted). This is the stated exception to
   AGENTS.md rule 5.
7. The WAN reaches the service prefix only at declared `expose` entries.
8. Neither service renders a BGP session.

Testable invariants:

| Id | Invariant | Proof |
|---|---|---|
| I1 | A packet enters the translator namespace only if: IPv6, destination in `pool6`, source declared, TCP, UDP or a translatable ICMPv6 type, public embedded IPv4 | `nat-gateway-hostile` N05, N07, N12, N13 |
| I2 | A packet crosses `jool0`/`jool1` at most once per direction | N06, N07, N10 |
| I3 | The namespace kernel never answers, forwards or delivers a packet | N10, N11, N17 |
| I4 | Only translated packets leave the namespace (plus ND, Jool's ICMP errors) | N17 |
| I5 | The translator is no way into the gateway itself | `nat-gateway` (`nat64-host`), N02 |
| I6 | Translated IPv4 leaves through an uplink only, masqueraded | N14 |
| I7 | One source /64 cannot exhaust pool4 with any protocol: a cap on its open flows and an eval bound (G43) | N21; nix-unit `test_limitBound`, `test_trustedBound`, `test_connectionCap` |
| I8 | A full pool4 never withdraws the beacon and never loops a packet | N16 (UDP), N20 (ICMP: the check has its own ids, G35) |
| I9 | A gateway is advertised only while its rounds are good and the guard is loaded | N11; `nat-gateway-withdraw` |
| I10 | A restart of `nftables`, an IfState apply or a restart of `nat64-jool` leaves no moment without I1 to I5. Both namespaces are born with their guard (G34) | `NAT_GATEWAY_GUARD_RESTARTS_OK`; nix-unit `test_bornGuarded` |
| I11 | A packet reaches the CLAT namespace only if: destination the CLAT address, source in a gateway's /96, public embedded IPv4 | C01, N06 |
| I12 | A packet crosses `clat0`/`clat1` at most once per direction | C06, C07 |
| I13 | Nothing unsolicited arrives as IPv4 from `clat0` on a host socket | C02, C03 |
| I14 | The CLAT's `pool6` is always a gateway of the inventory. Only the follower changes it | C04; `NAT_GATEWAY_FOREIGN_PREFIX_OK` |
| I15 | The follower's move rule (§4.2) | `checks.clat-follow` |
| I16 | From the WAN the router accepts: established, listed ICMP types, DHCP client replies, `wanPorts` | `router` R01 to R06, R17, R19 |
| I17 | WAN to LAN: established and `expose` pinholes only | R07, R08 |
| I18 | Zone to zone: default deny. Zone to fabric: only with `fabric = true` | R10 to R14; `router-kube` |
| I19 | On a router link a packet passes both firewalls, rendered from one value | R17; nix-unit `test_bothFirewallsAgree` |
| I20 | The delegated set holds only usable prefixes, at most 8 | R18 |
| I21 | A restart or failed run of the hook in the boot window never retires the stored prefix | R23 |
| I22 | Links are configured after the firewall tables are loaded | `router` (hostile probe P5 phase) |
| I23 | A router has one zone or more | nix-unit `test_noZones` |
| I28 | The CLAT namespace kernel never answers, forwards or delivers a packet | C06, N17 |
| I29 | A CLAT host forwards IPv6 for its CLAT and for forward links only (O7) | C08; `k3s-clat` |

## 8. Suites and checks

### 8.1 Suites that run on the services

| Suite | Proves | Marker |
|---|---|---|
| `nat-gateway` | Translation for declared sources only, every protocol; the namespaced Jool and its negative proofs; the CLAT; fragments and path MTU; the limits; nft ownership; an IfState apply; unit retries; reconcile of `pool6` and the CLAT address; pool4 made whole; a foreign beacon prefix ignored | `NAT_GATEWAY_OK` |
| `nat-gateway-failover` | 30 % loss (no move); a dead gateway (move after 60 s, flows stall); follower restart; a CLAT remade; the gateway back without state; reboots | `NAT_GATEWAY_FAILOVER_OK` |
| `nat-gateway-withdraw` | One target dead (no withdraw); every target dead; a dead translator; both gateways withdrawn (the follower stays); a deploy resumes the health state | `NAT_GATEWAY_WITHDRAW_OK` |
| `nat-gateway-loss` | 80 % loss and a flapping upstream; a flapping target; a silent beacon with 10 % loss to the other gateway | `NAT_GATEWAY_LOSS_OK` |
| `nat-gateway-hostile` | G26, G27, G28 against an attacker (§8.3). Every verdict group has a positive control | `NAT_GATEWAY_HOSTILE_OK` |
| `nat-gateway-kube` | A gateway that is a k3s node: D71 puts its uplink in `devices`; two masquerades on one public IPv4; the allowlist on a Cilium node; no NodePort on the public IPv4; the beacon inside `pool6` | `NAT_GATEWAY_KUBE_OK` |
| `k3s-clat`, `rke2-clat` | G5 on the services: netif, `nat-gateway`, D71's rendered `devices`, a plain resolver; the guards log nothing that is CLAT traffic | `K3S_CLAT_OK`, `RKE2_CLAT_OK` |
| `router` | G8, G10, G11, G14, G15, G20, G22: links, RAs, NAT44, default deny, per-zone resolver, the service /64, every hook phase. Then, on the same boot, its hostile phases: a hostile ISP, a LAN intruder, a host of another zone (§8.3). Every verdict has a positive control | `ROUTER_OK` |
| `router-kube` | G25, G32: a router that is a k3s node. Both firewalls loaded; the cluster up through them; NAT44 for a LAN client, a node and pods; default deny; H21 for a fabric zone; no NodePort on the WAN | `ROUTER_KUBE_OK` |

### 8.2 Suites that run on fixtures, not on the services

Fixtures (`lib/gateway/tests/vm/`) prove a mechanism, not service code.

| Suite | Fixture | Proves | Marker |
|---|---|---|---|
| `gateway-wan` | `wan.nix` | netif N43 (MAC override), N44 (VLAN 0) | `GATEWAY_WAN_OK` |
| `netif-v6only` | `v6only-host.nix`: the service CLAT in `provider` mode (G37). The provider is the service's translator (`nat64-gateway.nix`) with a DNS64 beside it | netif N45 on a provider network, on the service's code | `NETIF_V6ONLY_OK` |
| `k3s-v6only`, `rke2-v6only` | `v6only-join.nix` | D67: the join cluster (a server and an agent, the former `<distro>-join`) on IPv6-only NICs declared by netif: its netif phases (N14, N17, N6) and two machine classes (DP-K19) | `<DISTRO>_V6ONLY_OK` |

### 8.3 Hostile verdicts

| Ids | Suite | Claim |
|---|---|---|
| N01 to N04 | `nat-gateway-hostile` | Scans from an undeclared host, a client and the IPv4 side find only the beacon's port 53 |
| N05, N08, N09 | | No private, loopback or own address is reached through the translator; no injection into another client's mapping |
| N06, N07 | | A packet the CLAT or the translator does not translate crosses once and does not loop |
| N10, N11 | | No Jool instance, or no guard: nothing is forwarded; a gateway without its guard withdraws |
| N12 to N15 | | ND and MLD towards `pool6`, forged ICMPv6 errors, the IPv4 side, fragments |
| N16, N17 | | A full pool4 (UDP): each new flow crosses once, the beacon stays; after every attack the guards let nothing untranslated leave |
| N21 | | A client that holds flows open stops at its cap (`capped`: 64; 100 held TCP flows); control: another client translates TCP through the same gateway meanwhile (G43) |
| C01 to C04, C06, C07 | | Forged gateway sources, a rogue RA with PREF64, no CLAT instance |
| C08 | | A second link behind a CLAT host is not reachable through it |
| R01 to R08 | `router` (hostile phases) | The WAN finds no port, no resolver, no LAN host; no forged home-zone source passes. Each refusal moves a drop counter of the router; controls: the declared WAN port and the service pinhole are found by the same scan, the same ping and capture work on an allowed path |
| R10 to R14 | | A zone host reaches only what its link offers (DNS on its zone's address, the deploy port) and what `allowTo` names. R13: a forged source never leaves to the ISP, judged on the zone source check and the egress check counters (IPv4 leaves masqueraded, so a capture at the ISP alone is blind); control: the host's own sources reach the ISP on the same path. R14: the source check drops a forged other-zone source ahead of the zone rules; control: its own source passes the check and the zone rule drops it |
| R15 | | A rogue RA on a LAN link changes nothing on the router: its routes (every table, RA-learned ones included) and addresses stay equal. Controls: the view holds the router's RA-learned WAN default; the rogue RA is captured on the router's link and a listening neighbour's view shows the rogue prefix. A rogue DHCP server has no receiver on the router: its zone links are static and run no DHCP client |
| R17, R18 | | A declared WAN port connects, its neighbour does not; rogue delegations are refused |
| R19, R20 | | No timestamp or redirect; an echo flood is answered at the rate only |
| R23, R24 | | A silent DHCPv6 server at boot; a reply without a prefix |
| R25 | | A forged on-link prefix on the WAN moves no zone route and gives the router no address (DP-G8) |
| R26 | | A zone host that speaks with another zone's source towards the router itself is dropped at the source check (DP-S2) |

### 8.4 Static checks

- `checks.clat-follow`: the follower's rule on a fake clock (§4.2).
- `checks.jool-available`: nixpkgs does not mark Jool broken for the
  default and latest kernels. It does not build Jool.
- nix-unit `nat-gateway`, `router`: the rendered tables, units,
  assertions and exports (`services/*/tests/eval-tests.nix`).
- Build time: `nft --check` on each guard file.

Rules: a suite asserts a bound with margin, never the sample. A new
design question starts as a probe and ends as assertions in a suite.

## 9. Out of scope

- IPv4-only networks (P1). Our own DNS64.
- Session sync between gateways (G6).
- Registry work for owned address space (G21).
- A DNS updater for a renumbered service prefix: day-2.
- Access points, switches, client isolation inside a zone.
- Prometheus, Grafana, Cloudflare Tunnel, the cluster's gateway: day-2.
- The Headscale service itself; NetBird (G13).

## 10. Known gaps (review 2026-11-29)

Not fixed. Details: `.baton-pass/20261129-review/findings.md` in the
main clone. "Proven" here means a VM probe showed the gap.

| Id | Gap | Evidence |
|---|---|---|
| GW-1 | Closed (G34): the allowlist is also inside the translator namespace, ahead of Jool. Was: a pod on a gateway node reached the translator past the host allowlist | `nat-gateway-hostile` N18 |
| GW-2 | Closed (G37): `provider.pool6`. Was: "IPv6-only behind a provider's NAT64" ran on a fixture CLAT | `netif-v6only` |
| GW-3 | Closed (G35). Was: a full ICMP pool4 failed the health pings and withdrew a healthy gateway | `nat-gateway-hostile` N20 |
| GW-4 | A vacuous check in `router-kube`: the `fabric = false` zone host is tested against an unlabelled pod, which refuses anyone. The behaviour itself is safe | proven on a VM |
| GW-5 | Closed (G34): a unit makes each namespace with its guard before IfState. Was: 1.7 s with links and no ruleset at boot | nix-unit `test_bornGuarded` |
| GW-6 | Closed (G36): the beacon answers the /64 of a declared source, and the follower reports an undeclared source. Was: a silent client that never failed over | `nat-gateway`; nix-unit |
| GW-7 | Forwarding is machine-wide on a gateway, a router and a CLAT host. Only the services' own links are judged | read |
| X-2 | Closed (G39). Was: the router opened port 22 whatever sshd listened on, and nothing checked the deploy link | `router` `ROUTER_DEPLOY_PATH_OK`; nix-unit `test_deployPath` |
| X-5 | A `fabric = true` zone is trusted by link, not by source: a zone host that forges a pod address reaches an unlabelled pod on another node | proven on a VM |

Also open: G31 to G33 have no suite run recorded in the specs; Cilium
attaches late to a remade `clat0` (G5, 9 to 18 s without pod IPv4); a
router that is also a gateway has no suite (G25); two nodes with
different underlay names in one cluster are eval-tested only (D71).

## 11. Old section numbers

Code comments cite sections of the old file. Each resolves here.

| Old reference | Now |
|---|---|
| §5 | §8 |
| §7, §8, §10.1 to §10.11 | history (delivery plan, owner hardware, probe evidence); upstream facts: `documentation/docs/reference/upstream-facts.md` |
| §12.1 to §12.5 (retrospective) | history; §12.2 point 8 is `checks.jool-available`, §12.5 is `flake-parts/spec-checks.nix` |
| §13, §13.1, §13.2 (review G4) | history; the fixes are in G4, G16, G20, G22, G23 |
| §14.1 point 1, §14.1 point 2 | the services exist (G1); G9, G16 (open points), G17, G19, G21 are frozen: written, not built (`planned`) |
| §14.1 point 3, §14.5 point 1 | §1 (no DNS64), G4, G23 |
| §14.1 point 4 | §3.4 |
| §14.2 | G5; D71 |
| §14.3 | §3.5 (targets, quorum), G20 (hairpin), §4.1 (the remade `clat0`) |
| §14.5 point 3 | §6.1 (limits at three levels) |
| §14.5 point 4 | §3.5, §4.2 |
| §14.5 point 5 | §1, §3.1, `nat-gateway-kube` |
| §16.3 | history; item 16 (a full meter fails closed) is §3.4; the other items are kube, routed-fabric and netif |
| §16.4 | conntrack in FORWARD is not reliable on a Cilium device: §4.1 (stateless chain), §5.3 |
| §17 (G1) to §17 (G14) | the table below |

Round G11 fix ids (cited as "§17 (Gn)"; they are not the decisions of §2):

| Old id | Rule now | Where |
|---|---|---|
| §17 G1, G8 | `clat-follow` `Wants` the CLAT unit, never `Requires`; `nat64-jool` and `clat` retry on failure | §3.1, §4.1, §4.2 |
| §17 G2 | A silent round keeps the follower's clock; 5 of 10 for a candidate | §4.2 |
| §17 G3 | pool4 is checked and made whole at every start | §3.1 |
| §17 G4, G5, G6 | `trusted` new flows 200/s, burst 4 000; pool4 use in `health.json`; meters keyed by source /64; source sets `auto-merge`, overlapping sources of different limits refused | §3.3, §3.4, §3.5 |
| §17 G7 | The hook retries; one transaction per table | §5.5 |
| §17 G9 | Eval refusals: distinct `pool6`, a /96 network, distinct CLAT addresses, public targets | §3.5 |
| §17 G10, G13 | CoreDNS only with an address to bind; kea subnet ids from the zone's name | §5.4 |
| §17 G11, G12 | `health.quorum`, `health.down`, `health.up` are settings; `clat.mtu`, default the uplink MTU less 20 | §6.1 |
| §17 G14 | Sandboxes, timeouts, the WAN spoof check, `router-prefix-tables` | §3.5, §5.2, §5.5 |
