# gateway: the `router` contract

The current contract of one clanService and its private library.

| Part | What it is | Code |
|---|---|---|
| `router` | The edge of a LAN with one WAN. Role `router` | `services/router` |
| `lib/gateway` | Its mechanism: a NixOS module under `clanServices.gateway.router` | `lib/gateway/` |

- Status: `planned` (decided, not built), `built` (in code, eval or unit
  checked), `proven` (a named suite or check), `superseded by <id>`,
  `revoked`.
- History (rounds, probe evidence, reviews): the old `specs/gateway.md` (git commit `07b4427`).
- Human pages: `documentation/docs/gateway/`. Edit them with this file.
- Ids: `G..` are the decisions of §2. Use cases are in `specs/netif.md`
  (U3, U13, U14, U17). `D..` and `H..` are repo-wide (`specs/decisions.md`).
- Old section numbers that code comments still cite: §11.
- Every machine is dual-stack (D149). NAT64, CLAT and Jool are removed:
  the `nat-gateway` service, its translator and CLAT (the former §3 and
  §4) and every G row about them. Their text is in git.

## 1. Principles and scope

- **P1** Every machine has an IPv4 and an IPv6 address; so does a LAN (D149).
- **P3** Kubernetes is dual-stack inside.
- **P4** A LAN serves any device with no setup on it.
- **P5** Systemd runs what is needed to reach or repair a cluster.
- **P6** The safest option wins: default deny, no inbound port by default.
- **P7** Prefer components with native Prometheus metrics.
- **P8** No compatibility shim (AGENTS.md rule 10).

Fixed shape:

- One router per machine. Its tables, units and runtime files have
  fixed names. The service asserts it.
- The service declares no physical link, no address on one and no
  default route. netif does (`specs/netif.md` N10). The service reads
  `clanServices.netif.zones` and `clanServices.netif.links`.
- A router judges its own links only. The NixOS firewall stays on (G25).
  No service sets `networking.firewall.enable = false`.

## 2. Decisions

One row per id, with later amendments and the owner's decisions folded
in. Full text: the old `specs/gateway.md` (git commit `07b4427`) §2 and §14.

| Id | Status | Current rule | Proof |
|---|---|---|---|
| G1 | proven | One clanService (`router`) and one private lib (`lib/gateway`, not a clan service). It reads netif's zones and never declares links. | `router` `ROUTER_OK` |
| G8 | proven | Dual-stack is the router's base: kea DHCPv4, CoreRAD from the delegated prefix, NAT44, IPv6 inbound dropped by default. | `router` `ROUTER_OK` |
| G10 | built (part) | A ULA address that netif declares on a zone link is advertised beside the public prefix. A generated /48 as a clan var is planned. | `router` `ROUTER_RA_OK` |
| G11 | proven | A zone is a netif zone label and one link. Per zone: `internet`, `allowTo`. Default deny between zones; replies pass. The router does not separate two hosts of one zone. An mDNS reflector is planned. Amended by G25, G29. | `router` (G11 phase; R10 to R14) |
| G12 | planned | Three classes of service: private (tailnet), public web (a tunnel from inside the cluster), direct (an open port). Built: no inbound port by default, `wanPorts`, IPv6 pinholes (G20). Not built: an IPv4 port forward. | `router` R01 to R07 (no inbound) |
| G13 | built | The VPN control server is Headscale, a systemd service on a cloud machine with a public IPv4: the `headscale` clan service (D102, `specs/headscale.md`). | suite `headscale` |
| G14 | proven (part) | CoreDNS on the router: one resolver address per zone, answered in that zone only; forwards over TLS; static records; a hosts-file blocklist. Planned: the HaGeZi package and `blocklist.tier`. | `router` (G14 phases) |
| G15 | proven | CoreRAD sends router advertisements: every /64 on the link, RDNSS, DNSSL. It does not react to a prefix change (G22 does). | `router` `ROUTER_RA_OK` |
| G16 | planned (later: an office site with two carriers; owner, 2026-11-30) | Two WANs on one router: failover changes one nft rule, no route. Locked criteria: move only when every target fails for several rounds, move back after minutes, zero moves at 30 % loss. The deleted fixture suite `gateway-dual-wan` (git keeps it) did not meet them. | none |
| G17 | planned (later: an office site with two carriers; owner, 2026-11-30) | Several routers on one site (VRRP, kea HA; WAN modes `dhcp` and `bgp`). Design only, after G16. | none |
| G18 | built | Metrics: exposed on the fabric address, never a zone or the WAN. CoreDNS (9153) and CoreRAD (9430) serve on `clanServices.gateway.router.metricsAddress`: `::1` by default, the fabric loopback when the machine is a `monitoring` target, whose server then scrapes them (review 2026-12-08, R33). Stable rule comments. | nix-unit `test_hookStaticAndPods` (the hook's settings); no suite boots a monitored router |
| G19 | planned | Flow records and capture are a later slice. | none |
| G20 | proven (`translated`) | A public service prefix: one /64 of the delegation (`servicePrefix.subnet`) is rewritten to a stable /64 (`servicePrefix.stable`), host part kept. `expose` lists the pinholes; the WAN reaches nothing else there. A LAN host that calls a public service address is answered through the router (hairpin). Planned: `literal` mode. | `router` (G20 phase, `ROUTER_HOOK_OK`) |
| G21 | deleted (owner, 2026-11-30) | Owned address space is announced by a `routed-fabric` border only. Neither service renders a BGP session. Design only. | none |
| G22 | proven | A prefix change is handled, not waited out. A hook retires the old prefix (advertised deprecated, 2 h), replaces the service rule, keeps state on disk, and rejects a LAN source outside the delegation at once. Amended by G30, G31. | `router` `ROUTER_HOOK_OK` |
| G25 | proven | Ownership by link. The router's table judges a packet only when it enters or leaves by a router link (WAN or zone link). The NixOS firewall stays on (eval assertion); on a router link a packet passes both. Crossing to unzoned links is named: `zones.<z>.fabric`, `zones.<z>.hostPorts`, `wanPorts`. A zone link is never a Cilium device (eval refusal in k3s, rke2). | `router-kube` `ROUTER_KUBE_OK`; nix-unit `test_ownLinksOnly`, `test_node` |
| G29 | proven | The router's two firewalls render from one value (`offered`, per link). ICMP is accepted by type; echo over 20/s (burst 40) is dropped ahead of connection tracking. A router needs a zone. The service /64 alone runs the hook. `ifstate.service` is after `nftables.service`. | `router` R17, R19, R20; nix-unit `test_bothFirewallsAgree`, `test_wanPortsBothFirewalls`, `test_noZones` |
| G30 | proven | The prefix hook takes a delegation only when it is global unicast, a /32 to a /64, overlaps none of the router's own prefixes; at most 8. The hook runs in a sandbox. | `router` R18; nix-unit `test_hookSandboxed` |
| G31 | built | PD file contract (netif N16): prefixes = the delegation; an empty file = lost, retire at once; no file = no answer since boot. No file in the first 120 s of uptime keeps the stored prefix; a timer runs the hook at 125 s. | `router` R23, R24; `router` (hook phase); nix-unit `test_hookRecheckTimer`. No run is recorded in the specs |
| G32 | built | `zones.<z>.fabric = true` is the one option towards the fabric (§5.3). The router translates nothing towards the fabric: the zone's static networks are its fabric origin (D77). A zone host is `world` for Cilium (H21). | `router-kube` `ROUTER_KUBE_H21_OK`, `ROUTER_KUBE_DENY_OK`; nix-unit `test_fabricOrigin`, `test_fabricZoneFact`. No run is recorded in the specs. Gap X-5 |
| G39 | proven | A router cannot lock out its own deploy path (DP-G7, Q5). A zone's `ssh` opens `services.openssh.ports`. The link that holds a declared deploy address must offer every sshd port: eval error. A deploy address that is no static address of the machine (a name, a DHCP address) needs `deployZone`: a zone, the WAN zone, or `"unzoned"`. clan's default host name is no declared address. | `router` `ROUTER_DEPLOY_PATH_OK`; nix-unit `test_deployPath` (9 cases) |
| G40 | proven | A forged router advertisement on the WAN moves no zone address (DP-G8). A WAN with a DHCPv6 address takes no prefix from an advertisement (`accept_ra_pinfo = 0`, `autoconf = 0`). On every WAN that listens to advertisements the zones' static IPv6 prefixes are looked up in table 250 ahead of `main`. | `router` R25 |
| G41 | proven | A zone host sends only with a source that is routed back to its zone link (DP-S2): `fib saddr . iif oif missing` drops in prerouting raw, ahead of connection tracking. Exempt: the unspecified address. On a router that is a kube node the shared source filter allows a fabric zone's own networks on that zone's link. | `router` R26, R13, R14 |
| G44 | built | The prefix hook knows the zones' other prefixes (review 2026-12-08, E4, E5). (a) A zone's static global IPv6 prefix (inside `2000::/3`) is the router's own: its hosts reach the WAN with it beside the delegation. Both egress checks allow the set `static` (the zone source check already proved the source is at home on its link). Before, the first zone with a delegated /64 cut every static global zone off the WAN. (b) DP-K7 on a router that is a kube node: for the delegated /64 of each zone without `fabric = true` (current and retired prefix) and each of the node's own IPv6 pod CIDRs (kube network facts) the hook keeps one policy rule `from <pods> to <64> prohibit` at priority 80, and no other rule there; the ownership registry gives the priority to the hook, so an IfState apply keeps them. Cilium's BPF host routing asks the FIB with the packet's source (a `prohibit` result is a drop, `DROP_NO_FIB`), and the kernel's forwarding honours the rule too. Rejected: a netdev egress chain on the zone links. Cilium's redirect skips the netfilter egress hook: the pod's packets reached the zone host and the chain counted 0 (`router-kube`, VM run 2026-12-08). Static zone networks stay in the eval-time `offLimits` export. | (a) `router` `ROUTER_STATIC_GLOBAL_OK`; (b) `router-kube` `ROUTER_KUBE_OFF_LIMITS_OK` (an ISP line: DHCPv4, DHCPv6, a delegated /60; control: without the rule the pod's packets arrive); (a, b) `checks.router-prefix`; nix-unit `test_hookStaticAndPods` |
| G42 | proven (k3s) | On a router that is a kube node the links of the zones with `fabric = true` are Cilium devices (DP-K23): Cilium serves a LoadBalancer address only on its devices. The router export names `fabricZones` and `offLimits` (the networks of the other zones, DP-K7). | `router-kube` `ROUTER_KUBE_GUEST_LB_OK` |
| G2 to G7, G9, G23, G24, G26 to G28, G33 to G38, G43 | superseded by D149 | NAT64, CLAT and Jool are removed: every machine is dual-stack. | none |

### 2.1 Other id families that code or suites cite

| Id | Meaning | Where it holds |
|---|---|---|
| G-A3, G-A7, G-A8 | `wanPorts` reached one firewall of two; a router without a zone rendered an empty nft set; `servicePrefix` alone ran no hook | G29 |
| G-A5 | The prefix hook ran unsandboxed | G30 |
| P5 | No moment at boot with links up and no tables (5 boots) | G29 |
| PR5 | A MAC override and a VLAN 0 WAN | netif N43, N44; fixture `gateway-wan` |

I-ids are the invariants of §7. Verdict ids `R..` are in §8.3.

## 3. (removed)

The `nat-gateway` service (D149). The number stays so that §5 to §11 keep theirs.

## 4. (removed)

The CLAT (D149).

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

### 6.1 `router`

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
| `dns.upstream` | Cloudflare over TLS (3) | Upstream resolvers |
| `dns.tlsServerName` | `"cloudflare-dns.com"` | TLS name of the `tls://` upstreams |
| `dns.blocklist` | `null` | A hosts file of blocked names |
| `dns.records` | `{}` | Static records: name to address |
| `servicePrefix.subnet` | `null` | Subnet id of the delegation kept for Services. No link gets it |
| `servicePrefix.stable` | `null` | The stable /64 the public /64 is rewritten to. Set both or neither |
| `servicePrefix.expose` | `[]` | Pinholes `{ address; protocol; ports; }`, inside `stable` |


## 7. Invariants

Numbered invariants (code comments cite "invariant N"; 4 and 6 went
with D149):

1. The service declares no physical link, no VLAN, no address on one
   and no default route.
2. A router with default settings accepts no inbound WAN connection.
3. No flow passes between two zones unless `allowTo` names the pair.
5. A metrics endpoint is never reachable from the WAN or a LAN zone.
7. The WAN reaches the service prefix only at declared `expose` entries.
8. The service renders no BGP session.

A machine runs one router (asserted), so its globals have fixed names:
the stated exception to AGENTS.md rule 5.

Testable invariants:

| Id | Invariant | Proof |
|---|---|---|
| I16 | From the WAN the router accepts: established, listed ICMP types, DHCP client replies, `wanPorts` | `router` R01 to R06, R17, R19 |
| I17 | WAN to LAN: established and `expose` pinholes only | R07, R08 |
| I18 | Zone to zone: default deny. Zone to fabric: only with `fabric = true` | R10 to R14; `router-kube` |
| I19 | On a router link a packet passes both firewalls, rendered from one value | R17; nix-unit `test_bothFirewallsAgree` |
| I20 | The delegated set holds only usable prefixes, at most 8 | R18 |
| I21 | A restart or failed run of the hook in the boot window never retires the stored prefix | R23 |
| I22 | Links are configured after the firewall tables are loaded | `router` (hostile probe P5 phase) |
| I23 | A router has one zone or more | nix-unit `test_noZones` |

## 8. Suites and checks

### 8.1 Suites that run on the service

| Suite | Proves | Marker |
|---|---|---|
| `router` | G8, G10, G11, G14, G15, G20, G22: links, RAs, NAT44, default deny, per-zone resolver, the service /64, every hook phase. Then, on the same boot, its hostile phases: a hostile ISP, a LAN intruder, a host of another zone (§8.3). Every verdict has a positive control | `ROUTER_OK` |
| `router-kube` | G25, G32: a router that is a k3s node. Both firewalls loaded; the cluster up through them; NAT44 for a LAN client, a node and pods; default deny; H21 for a fabric zone; no NodePort on the WAN | `ROUTER_KUBE_OK` |

### 8.2 Suites that run on fixtures, not on the services

Fixtures (`lib/gateway/tests/vm/`) prove a mechanism, not service code.

| Suite | Fixture | Proves | Marker |
|---|---|---|---|
| `gateway-wan` | `wan.nix` | netif N43 (MAC override), N44 (VLAN 0) | `GATEWAY_WAN_OK` |

### 8.3 Hostile verdicts

| Ids | Suite | Claim |
|---|---|---|
| R01 to R08 | `router` (hostile phases) | The WAN finds no port, no resolver, no LAN host; no forged home-zone source passes. Each refusal moves a drop counter of the router; controls: the declared WAN port and the service pinhole are found by the same scan, the same ping and capture work on an allowed path |
| R10 to R14 | | A zone host reaches only what its link offers (DNS on its zone's address, the deploy port) and what `allowTo` names. R13: a forged source never leaves to the ISP, judged on the zone source check and the egress check counters (IPv4 leaves masqueraded, so a capture at the ISP alone is blind); control: the host's own sources reach the ISP on the same path. R14: the source check drops a forged other-zone source ahead of the zone rules; control: its own source passes the check and the zone rule drops it |
| R15 | | A rogue RA on a LAN link changes nothing on the router: its routes (every table, RA-learned ones included) and addresses stay equal. Controls: the view holds the router's RA-learned WAN default; the rogue RA is captured on the router's link and a listening neighbour's view shows the rogue prefix. A rogue DHCP server has no receiver on the router: its zone links are static and run no DHCP client |
| R17, R18 | | A declared WAN port connects, its neighbour does not; rogue delegations are refused |
| R19, R20 | | No timestamp or redirect; an echo flood is answered at the rate only |
| R23, R24 | | A silent DHCPv6 server at boot; a reply without a prefix |
| R25 | | A forged on-link prefix on the WAN moves no zone route and gives the router no address (DP-G8) |
| R26 | | A zone host that speaks with another zone's source towards the router itself is dropped at the source check (DP-S2) |

### 8.4 Static checks

- `checks.router-prefix`: the prefix hook's tables, rendered by the real
  script from a sample configuration (G22, G44).
- nix-unit `router`: the rendered tables, units, assertions and exports
  (`services/router/tests/eval-tests.nix`).

Rules: a suite asserts a bound with margin, never the sample. A new
design question starts as a probe and ends as assertions in a suite.

## 9. Out of scope

- NAT64, CLAT, DNS64 and IPv6-only machines (D149).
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
| GW-4 | A vacuous check in `router-kube`: the `fabric = false` zone host is tested against an unlabelled pod, which refuses anyone. The behaviour itself is safe | proven on a VM |
| GW-7 | Forwarding is machine-wide on a router. Only the service's own links are judged | read |
| X-2 | Closed (G39). Was: the router opened port 22 whatever sshd listened on, and nothing checked the deploy link | `router` `ROUTER_DEPLOY_PATH_OK`; nix-unit `test_deployPath` |
| X-5 | A `fabric = true` zone is trusted by link, not by source: a zone host that forges a pod address reaches an unlabelled pod on another node | proven on a VM |

Field check owed (from the part 2 plan, D161): prefix delegation on
the real AT&T line of UC2.

Also open: G31 and G32 have no suite run recorded in the specs; two
nodes with different underlay names in one cluster are eval-tested only
(D71).

## 11. Old section numbers

Code comments cite sections of the old file. Each resolves here.

| Old reference | Now |
|---|---|
| §5 | §8 |
| §7, §8, §10.1 to §10.11 | history (delivery plan, owner hardware, probe evidence); upstream facts: `documentation/docs/reference/upstream-facts.md` |
| §12.1 to §12.5 (retrospective) | history; §12.5 is `flake-parts/spec-checks.nix` |
| §13, §13.1, §13.2 (review G4) | history; the fixes are in G16, G20, G22 |
| §14.1 point 1, §14.1 point 2 | the service exists (G1); G16 (open points), G17, G19, G21 are frozen: written, not built (`planned`) |
| §14.2 | D71 |
| §14.3 | G20 (hairpin) |
| §16.3 | history; the items are kube, routed-fabric and netif |
| §16.4 | conntrack in FORWARD is not reliable on a Cilium device: §5.3 |
| §17 (G7), §17 (G10), §17 (G13), §17 (G14) | the table below |

Round G11 fix ids (cited as "§17 (Gn)"; they are not the decisions of §2):

| Old id | Rule now | Where |
|---|---|---|
| §17 G7 | The hook retries; one transaction per table | §5.5 |
| §17 G10, G13 | CoreDNS only with an address to bind; kea subnet ids from the zone's name | §5.4 |
| §17 G14 | Sandboxes, timeouts, the WAN spoof check, `router-prefix-tables` | §5.2, §5.5 |
