# Probe 2: fabric (routed-fabric, FRR): FINAL (agent stopped by a usage limit; the lead closed the file from the last run)

- Base: main 07b4427. Worktree `review-probe2-fabric` (throwaway).
- Probe suites (throwaway): `probe-fabric-a` (two spines, two leaves, outsider),
  `probe-fabric-b` (transit + upstream BGP), `probe-fabric-eval` (eval only).
- Status: eval items done. VM runs pending (first `probe-fabric-b` run failed in
  SETUP, no fact from it: see "Setup note").

## FAB-7 `extraPrefixes = ["0.0.0.0/0" "::/0"]` — READ-ONLY (eval), CONFIRMED

Eval of `probe-fabric-eval` (the `routed-fabric` suite + alpha
`adjacencies.spine-a.extraPrefixes = ["0.0.0.0/0" "::/0"]`): no failed
assertion, no warning, `system.build.toplevel` evaluates on every node.
Rendered on BOTH ends (union rule):

- WireGuard ACL spine-a <- alpha: `198.18.90.178/32, <lo6>/128, 0.0.0.0/0, ::/0, <link>`.
- WireGuard ACL alpha <- spine-a: `198.18.0.0/17, ..., 0.0.0.0/0, ::/0, ...`.
- FRR (both ends, in and out): `ip prefix-list rf_p4_... permit 0.0.0.0/0`,
  `ipv6 prefix-list rf_p6_... permit ::/0` (exact match: a default route is
  accepted and may be announced).
- nft guard sets: `src4_<link>` and `dst4_<link>` hold `0.0.0.0/0` on both
  ends: the link contract is void (any source, any destination).

Meaning: one option turns a leaf link into a 0/0 link; hostile verdict C04
("no fabric link has a 0/0 ACL") only holds because no suite sets it.
Fix (not probed, eval-level): delete the option, or assert each prefix is
no shorter than /8 (/16 v6) and outside pools, cluster CIDRs, underlay.

## FAB-8 origin overlapping the underlay / deploy target — READ-ONLY (eval), CONFIRMED

Same eval: beta publishes `fabric_origin.prefixes = ["192.168.1.0/24"]`,
which is the underlay network of every member (netif link `uplink`,
`192.168.1.x/24`). No failed assertion on any node. Rendered:

- beta: `network 192.168.1.0/24` in `router bgp`.
- alpha (another leaf): `ip prefix-list ... permit 192.168.1.0/24` in its
  import lists; WireGuard ACL from spine-b has `192.168.1.0/24`; guard
  `src4`/`dst4` sets have it.
- `fabricOriginOverlaps` checks only fabric pools, cluster CIDRs and other
  members' origins. `underlayCidrs` exists in the code and is only used for
  the pools (`externalPoolOverlaps`).

Meaning: every member would learn its own underlay /24 by BGP. Connected
route wins for on-link hosts (same length, lower distance), but a more
specific origin (a /25 of the LAN, or the /32 of a deploy target or a
WireGuard endpoint) would win over the connected /24 and pull deploy and
tunnel traffic into the fabric (rule 11, and a tunnel-in-tunnel loop).
Suite targetHosts here are names (`root@alpha.clan`), so the existing
`targetHostOnOverlay` check (lib/ifstate.nix) cannot see it either.
Fix (eval-level): assert origins, VIP blocks and ownedPrefixes against
`underlayCidrs`, every member endpoint and the deploy target address.
Not probed on a VM (cheapest probe: origin = /32 of a peer's endpoint,
watch the WireGuard handshake die).


## FAB-1 fail closed covers the pools only — VERIFIED-VM (fabric origin); fix HELD

Suite `probe-fabric-a`, leaf `rogue`, origin `192.168.50.0/24` of `victim`.

```
FINDING FAB-14 hub<-hub2 (rf895a2c2232894) SOURCES: wg=5 nft=5 frr-in=3 declared=5; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.202.239/32', 'fdb3:a2c8:479d:1:8694:a621:f253:26d5/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 hub->hub2 (rf895a2c2232894) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.202.238/32', 'fdb3:a2c8:479d:1:8694:a621:f253:26d4/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 hub/hub2 FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 hub<-rogue (rf1c60659062973) SOURCES: wg=4 nft=4 frr-in=2 declared=4; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.195.17/32', 'fdb3:a2c8:479d:1:9e68:5d5f:e96d:4b3f/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 hub->rogue (rf1c60659062973) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.195.16/32', 'fdb3:a2c8:479d:1:9e68:5d5f:e96d:4b3e/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 hub/rogue FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.39.6/32 ge 32 le 32', 'fdb3:a2c8:479d:0:5682:827a:35cb:7030/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 hub<-victim (rf206820380a7ff) SOURCES: wg=5 nft=5 frr-in=3 declared=5; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.80.57/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5b/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 hub->victim (rf206820380a7ff) DESTINATIONS: nft=4 frr-out=2 declared=4; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.80.56/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5a/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 hub/victim FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.115.48/32 ge 32 le 32', 'fdb3:a2c8:479d:0:7a20:4908:c654:def5/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 victim<-hub (rf206820380a7ff) SOURCES: wg=4 nft=4 frr-in=2 declared=4; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.80.56/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5a/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 victim->hub (rf206820380a7ff) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.80.57/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5b/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 victim/hub FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.115.48/32 ge 32 le 32', 'fdb3:a2c8:479d:0:7a20:4908:c654:def5/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 victim<-hub2 (rfc9eb127be00e6) SOURCES: wg=4 nft=4 frr-in=2 declared=4; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.193.70/32', 'fdb3:a2c8:479d:1:1279:e37d:626:2532/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 victim->hub2 (rfc9eb127be00e6) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.193.71/32', 'fdb3:a2c8:479d:1:1279:e37d:626:2533/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 victim/hub2 FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.115.48/32 ge 32 le 32', 'fdb3:a2c8:479d:0:7a20:4908:c654:def5/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-11 as rendered on a non-kube leaf: rpfilter chain [type filter hook prerouting priority mangle + 10; policy drop; | fib saddr . mark check exists accept]; net.ipv4.conf.all.rp_filter = 0; net.ipv4.conf.default.rp_filter = 2; net.ipv4.conf.rf206820380a7ff.rp_filter = 2; net.ipv4.conf.eth1.rp_filter = 2;
FINDING FAB-11 loose (as rendered), ECMP both spines: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1203ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim has ECMP over both spines, the sender uses hub only: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1205ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim has ECMP over both spines, the sender uses hub2 only: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim's one best path is hub2 (maximumPaths = 1 or half-converged), the sender uses hub: ping rc=1 [5 packets transmitted, 0 received, 100% packet loss, time 1215ms]; victim rpfilter drops +5; victim's route back [198.18.39.6 via 198.19.193.70 dev rfc9eb127be00e6 src 198.18.115.48 uid 0 cache]
FINDING FAB-11 CONTROL loose, the same asymmetric paths: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1203ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.193.70 dev rfc9eb127be00e6 src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim's IPv4 session to hub2 is shut down, the sender still uses hub2 (hub2 relays by hub): ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim's IPv4 session to hub2 is shut down, the sender follows BGP: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 FIX strict elsewhere, fabric links exempt (their source sets judge), asymmetric paths: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.193.70 dev rfc9eb127be00e6 src 198.18.115.48 uid 0 cache]
FINDING FAB-11 FIX control, with fabric links exempt from the reverse-path check a rooted spine sends a source outside the link's contract (203.0.113.9): WireGuard rx_errors +3, guard 'source outside its contract' +0, packets past WireGuard 0
FINDING FAB-1 as rendered on the leaf rogue: unreachable routes ['unreachable 198.18.0.0/17 metric 4294967000 ', 'unreachable 198.19.0.0/16 metric 4294967000 ', 'unreachable fdb3:a2c8:479d::/48 dev lo metric 4294967000 pref medium']; egress rules ['ip daddr @fabric4 counter packets 0 bytes 0 drop comment "fabric destination on a link outside the fabric"', 'ip6 daddr @fabric6 counter packets 0 bytes 0 drop comment "fabric destination on a link outside the fabric"']; sets {'fabric4': ['198.18.0.0/17', '198.19.0.0/16'], 'fabric6': ['fdb3:a2c8:479d::/48']}; the origin 192.168.50.0/24 it consumes is in none of them
FINDING FAB-1 CONTROL BGP up, a LAN default route present: the origin host is reached by the fabric: route [192.168.50.2 via 198.19.195.16 dev rf1c60659062973 src 198.18.39.6 uid 0 cache]; ping rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2004ms]; echo requests seen on the LAN gateway: 0
FINDING FAB-1 GAP BGP down (links down): the origin host's address: route [192.168.50.2 via 192.168.1.66 dev eth1 src 192.168.1.3 uid 0 cache]; ping rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2073ms]; echo requests seen on the LAN gateway: 3
FINDING FAB-1 CONTROL BGP down: a fabric pool address (the unreachable aggregates of today): route [RTNETLINK answers: No route to host]; ping rc=2 [ping: connect: No route to host]; echo requests seen on the LAN gateway: 0
FINDING FAB-1 FIX layer 1, an unreachable aggregate for the origin: route [RTNETLINK answers: No route to host]; ping rc=2 [ping: connect: No route to host]; echo requests seen on the LAN gateway: 0
FINDING FAB-1 FIX layer 2 alone, the origin in the egress guard: route [192.168.50.2 via 192.168.1.66 dev eth1 src 192.168.1.3 uid 0 cache]; ping rc=1 [3 packets transmitted, 0 received, 100% packet loss, time 2054ms]; echo requests seen on the LAN gateway: 0
FINDING FAB-1 FIX layer 2 drops counted: 3
FINDING FAB-1 after 'systemctl restart ifstate' the hand-added routes that are left: ['unreachable 198.18.0.0/17 metric 4294967000 ', 'unreachable 198.19.0.0/16 metric 4294967000']
FINDING FAB-1 FIX control, BGP up again with both layers in place (routes ['192.168.50.0/24 nhid 145 proto bgp src 198.18.39.6 metric 20 ', '\tnexthop via 198.19.195.16 dev rf1c60659062973 weight 1 ', '\tnexthop via 198.19.195.224 dev rfd2409d3551d8e weight 1 ', 'unreachable 192.168.50.0/24 metric 4294967000 ', 'unreachable 192.168.50.0/24 metric 4294967000 ', 'unreachable 198.18.0.0/17 metric 4294967000 ', 'unreachable 198.19.0.0/16 metric 4294967000']; probe egress rule still loaded: True): BGP's route wins: route [192.168.50.2 via 198.19.195.16 dev rf1c60659062973 src 198.18.39.6 uid 0 cache]; ping rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2004ms]; echo requests seen on the LAN gateway: 0
FINDING FAB-1 owner control before: victim -> its own origin host rc=0 [2 packets transmitted, 2 received, 0% packet loss, time 1047ms]
FINDING FAB-1 FIX side effect on the OWNER of the origin (unreachable aggregate and egress drop, as on every member): victim -> its origin host rc=1 [2 packets transmitted, 0 received, 100% packet loss, time 1004ms]; rogue -> the host through the victim rc=1 [2 packets transmitted, 0 received, 100% packet loss, time 1006ms]; egress drops 4
FINDING FAB-1 FIX with the declared inside link accepted in egress on the owner: victim -> host rc=0 [2 packets transmitted, 2 received, 0% packet loss, time 1028ms]; rogue -> host rc=0 [2 packets transmitted, 2 received, 0% packet loss, time 1002ms]
```

- Gap: with the fabric links down (BGP routes withdrawn) and a LAN default
  route, the origin address is routed to the LAN gateway; 3 of 3 echo
  requests arrive there and are ANSWERED by whoever holds the address.
  Control: with BGP up the same ping uses the fabric (0 on the LAN); a
  pool address answers "No route to host".
- VIP blocks and pod CIDRs: NOT booted here (no cluster in a fabric
  suite). Same code path: `unreachableRoutes` and the `fabric4/6` sets
  are built from `fabricPools` only (`default.nix:1466-1470`, `:1688`).
- Fix probed, both layers, each alone:
  - layer 1 `unreachable <prefix> metric 4294967000`: "No route to host",
    0 packets on the LAN.
  - layer 2 `egress ip daddr <prefix> drop`: route still points at the
    LAN, 3 dropped, 0 on the LAN.
  - control: BGP back up with both layers in place: BGP's ECMP route
    wins, ping 3/3 through the fabric.
- Side effect (important): the OWNER of an origin must not get the same
  two rules as-is. With them the owner cannot reach its own zone host and
  cannot deliver fabric traffic into the zone (egress drop 4). With
  `oifname <declared inside link> accept` ahead of the drop, both work.
  So: egress accept list = fabric links + local + `fabricInside` links
  (+ pod links on kube); the unreachable aggregate is fine on the owner
  because its connected route is more specific or equal with lower metric
  (to be asserted: an origin that equals a connected prefix).
- Note: `systemctl restart ifstate` removed the hand-added unreachable and
  default routes (IfState owns the table). The fix must be rendered by
  IfState, as today's aggregates are.
- Open: on a kube node the pod CIDR aggregate must not shadow Cilium's
  per-node routes (more specific, fine) nor the local pod block
  (`cilium_host`), and Service VIPs are served by eBPF before routing;
  needs a kube suite run. Cheapest probe: `k3s-hostile` + three routes.

## FAB-2 transit cannot carry outside traffic to a BGP-announced owned address — VERIFIED-VM; fix HELD; NEW gap found

Suite `probe-fabric-b`. `198.51.100.129` is on the owner `home`, inside
its fabric origin `198.51.100.128/26` (stands in for a VIP block inside
`ownedPrefixes`), so `home` announces the /26 in the fabric.

```
FINDING FAB-2 CONTROL outside -> 198.51.100.10 (owned, on the owner, NOT announced in BGP) through the upstream end and the tunnel: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2004ms]
FINDING FAB-2 outside -> 198.51.100.129 (owned, on the owner, announced in BGP as 198.51.100.128/26): the upstream end routes it [198.51.100.129 from 203.0.113.50 via 198.19.77.105 dev rf45c4f5177b8e2 cache iif eth1]; ping rc=1 [3 packets transmitted, 0 received, 100% packet loss, time 2079ms]; cloud guard 'from outside into a fabric link' +3; 0 echo requests reached the owner
FINDING FAB-2 FIX on the upstream end 'ip rule iif eth1 to 198.51.100.0/24 lookup 777' (777: 198.51.100.0/24 dev rt4d9f99479d6bd): route [198.51.100.129 from 203.0.113.50 dev rt4d9f99479d6bd table 777 cache iif eth1]; ping rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2003ms]; owner tunnel in requests=3, tunnel out replies=3
FINDING FAB-2 NEW a fabric member (far, its fabric address) -> 198.51.100.129 on the owner: ping rc=1 [3 packets transmitted, 0 received, 100% packet loss, time 2045ms]; the owner routes the reply [198.18.43.246 from 198.51.100.129 dev rt4d9f99479d6bd table 5877 uid 0 cache]; owner guard 'fabric destination on a link outside the fabric' +3; packets seen on cloud rt4d9f99479d6bd: 0; cloud guard 'outside to a fabric address' +0
FINDING FAB-2 NEW the upstream end itself (its fabric address) -> 198.51.100.129: ping rc=1 [3 packets transmitted, 0 received, 100% packet loss, time 2081ms]
FINDING FAB-2 NEW FIX on the owner 'ip rule from 198.51.100.0/24 to 198.18.0.0/15 lookup main' ahead of the return rule: far -> 198.51.100.129 rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2031ms]; CONTROL outside -> 198.51.100.10 still returns by the tunnel: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2004ms]
```

- Gap: the upstream end (`cloud`) has the static `owned/24 dev rt…` and
  the BGP /26 by the fabric link. Longest match wins: outside traffic is
  routed into the FABRIC link and the guard drops it there ("from outside
  into a fabric link" +3). Control: an owned address that is not in BGP
  (`.10`) works through the tunnel.
- Fix "route by link class" HELD: on the upstream end
  `ip rule iif <outside link> to <owned> lookup T` with `T: <owned> dev rt…`.
  Outside traffic takes the tunnel (3/3, replies return by the tunnel).
  The rule is per outside link (`iif eth1`); a fwmark set in prerouting
  for "not a fabric link, not lo" is the general form (not probed).
- NEW (FAB-2b): a fabric member cannot reach an owned address on the
  owner at all when `transit.return = true`: the reply (source owned) is
  taken by the return rule into the tunnel table, and the owner's own
  egress guard drops it ("fabric destination on a link outside the
  fabric" +3). Fail closed, but dead: far -> owned address 0/3, the
  upstream end's own fabric address -> owned address 0/3.
  Fix HELD: `ip rule from <owned> to <fabric pools> lookup main` ahead of
  the return rule: far 3/3; control: outside still returns by the tunnel
  3/3. The real fix needs every contract prefix as `to` (pools, pod
  CIDRs, origins), or the return rule keyed on the inbound link
  (conntrack mark / `iif`), not on the source alone.

## FAB-3 no discard route on the owner — VERIFIED-VM (IPv6 loop); fix HELD

```
FINDING FAB-3 IPv4 one echo request to the unused owned address 198.51.100.20: home routes it [198.51.100.20 from 203.0.113.50 via 192.168.1.254 dev eth1 cache iif rt4d9f99479d6bd]; copies arriving on the owner's tunnel: 1, TTLs [63]..[63]; ping rc=1 [ | --- 198.51.100.20 ping statistics ---]
FINDING FAB-3 IPv4 FIX unreachable 198.51.100.0/24 metric 4294967000 on the owner: copies on the tunnel: 1, TTLs [63]; ping rc=1 [From 192.168.1.3 icmp_seq=1 Destination Host Unreachable | ]
FINDING FAB-3 IPv4 CONTROL with the discard route a live owned address 198.51.100.10 still answers the outside: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2004ms]
FINDING FAB-3 IPv4 CONTROL with the discard route the BGP more-specific still wins on the owner: [198.51.100.65 via 198.19.59.230 dev rfe4e39defc22ee src 198.18.93.64 uid 0 cache]
FINDING FAB-3 IPv6 one echo request to the unused owned address 2001:db8:100::99: home routes it [2001:db8:100::99 from 2001:db8:50::1 via 2001:db8:1::254 dev eth1 metric 1024 iif rt4d9f99479d6bd pref medium]; copies arriving on the owner's tunnel: 21, TTLs [63, 60, 57, 54, 51, 48]..[9, 6, 3]; ping rc=1 [From 2001:db8:1::2 icmp_seq=1 Time exceeded: Hop limit | ]
FINDING FAB-3 IPv6 FIX unreachable 2001:db8:100::/64 metric 4294967000 on the owner: copies on the tunnel: 1, TTLs [63]; ping rc=1 [From 2001:db8:1::3 icmp_seq=1 Destination unreachable: No route | ]
FINDING FAB-3 IPv6 CONTROL with the discard route a live owned address 2001:db8:100::10 still answers the outside: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2004ms]
FINDING FAB-3 IPv6 one echo request to the unused owned address 2001:db8:100::99: home routes it [2001:db8:100::99 from 2001:db8:50::1 via 2001:db8:1::254 dev eth1 metric 1024 iif rt4d9f99479d6bd pref medium]; copies arriving on the owner's tunnel: 21, TTLs [63, 60, 57, 54, 51, 48]..[9, 6, 3]; ping rc=1 [From 2001:db8:1::2 icmp_seq=1 Time exceeded: Hop limit | ]
FINDING FAB-3 IPv6 FIX unreachable 2001:db8:100::/64 metric 4294967000 on the owner: copies on the tunnel: 1, TTLs [63]; ping rc=1 [From 2001:db8:1::3 icmp_seq=1 Destination unreachable: No route | ]
FINDING FAB-3 IPv6 CONTROL with the discard route a live owned address 2001:db8:100::10 still answers the outside: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2003ms]
```

- IPv6: one echo request to an unused owned address made 21 copies on
  the owner's tunnel, hop limit 63, 60, ... 3 (owner -> ISP -> upstream
  end -> tunnel -> owner), ended by "Time exceeded".
- IPv4 in this fixture: the owner does forward it back to the ISP
  (`via 192.168.1.254 dev eth1`), i.e. the loop's first leg is there; the
  ISP then drops it because the client address lives on the ISP itself
  (own source from the wire). A rerun with `accept_local` is pending.
- Fix HELD: `unreachable <owned> metric 4294967000` on the owner: 1 copy,
  ICMP unreachable from the owner; controls: a live owned address still
  answers 3/3; a BGP more-specific inside the owned prefix still wins.
- Only an owner that forwards loops (a spine, or a kube node). A leaf
  owner with forwarding off drops (not booted).

## FAB-4 the owner end of a transit takes any source — VERIFIED-VM; fix HELD

```
FINDING FAB-4 GAP a rooted upstream end sends source 198.18.43.246 (far's fabric address) into the tunnel to 198.51.100.10: 3 echo requests left the owner's WireGuard; guard 'fabric source from outside' +3; the owner ANSWERED 0 [[]]
FINDING FAB-4 GAP a rooted upstream end sends source 198.51.100.77 (an address of far's fabric origin) into the tunnel to 198.51.100.10: 3 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 3 [['01:57:08.011494 rt4d9f99479d6bd Out IP 198.51.100.10 > 198.51.100.77: ICMP echo reply, id 36031, seq 1, length 64']]
FINDING FAB-4 GAP a rooted upstream end sends source 198.51.100.200 (an owned address) into the tunnel to 198.51.100.10: 3 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 3 [['01:57:12.512235 rt4d9f99479d6bd Out IP 198.51.100.10 > 198.51.100.200: ICMP echo reply, id 36032, seq 1, length 64']]
FINDING FAB-4 GAP a rooted upstream end sends source 192.168.1.3 (the owner's own underlay address) into the tunnel to 198.51.100.10: 0 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 0 [[]]
FINDING FAB-4 GAP CONTROL a real outside source reaches 198.51.100.10 through the tunnel: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2003ms]
FINDING FAB-4 FIX(source set on the owner: never ours) a rooted upstream end sends source 198.18.43.246 (far's fabric address) into the tunnel to 198.51.100.10: 3 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 0 [[]]
FINDING FAB-4 FIX(source set on the owner: never ours) a rooted upstream end sends source 198.51.100.77 (an address of far's fabric origin) into the tunnel to 198.51.100.10: 3 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 0 [[]]
FINDING FAB-4 FIX(source set on the owner: never ours) a rooted upstream end sends source 198.51.100.200 (an owned address) into the tunnel to 198.51.100.10: 3 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 0 [[]]
FINDING FAB-4 FIX(source set on the owner: never ours) a rooted upstream end sends source 192.168.1.3 (the owner's own underlay address) into the tunnel to 198.51.100.10: 0 echo requests left the owner's WireGuard; guard 'fabric source from outside' +0; the owner ANSWERED 0 [[]]
FINDING FAB-4 FIX(source set on the owner: never ours) CONTROL a real outside source reaches 198.51.100.10 through the tunnel: rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2003ms]
FINDING FAB-4 FIX drops counted by the probe rule: 9
```

- A rooted upstream end can send into the tunnel, and the owner answers:
  a source inside another member's fabric origin (3 answers) and a source
  inside `ownedPrefixes` itself (3 answers). Already refused: a fabric
  pool source (guard "fabric source from outside" +3). The owner's own
  underlay address as a source never left WireGuard (0 arrived: the
  upstream end's cryptokey routing has no peer for that destination's
  reply... the request itself was not sent; treat as not tested).
- Not booted: a pod-CIDR source toward a pod on a kube owner (this is the
  X-1 shape through the tunnel; the tunnel is a Cilium device marked
  `outside`).
- Fix HELD: on the owner `iifname rt… ip saddr { pools, owned, underlay } drop`
  (prototype with literal prefixes; the real set is "ours": pools +
  everything any member originates or consumes + owned, the same `ours`
  the upstream end already renders): all forged sources 0 answers, 9
  counted; control: a real outside source 3/3.

## FAB-5 `maximum-prefix 4096 warning-only` — VERIFIED-VM for a spine, REFUTED for a non-kube leaf; hard limit HELD

```
FINDING FAB-5 a LEAF (no cluster) advertises 6000 host routes inside the loopback pool to its spine (6001 advertised): the spine accepted ('Established', 1) from it; spine kernel BGP routes 4 -> 4
FINDING FAB-5 a SPINE advertises 6000 host routes inside the loopback pool with its own rendered export maps: hub accepted ('Established', 6003) from it and its kernel holds 6003 BGP routes (was 4) after 0.0 s; the leaf victim accepted ('Established', 6003) and holds 6005 (was 5); sessions restarted on hub [], victim []; log: [Nov 30 01:37:41 hub bgpd[4348]: [MCWSV-FHNYK] %MAXPFX: No. of IPv4 Unicast prefix received from 198.19.202.239(hub2) reaches 3073, max 4096
FINDING FAB-5 FIX 'maximum-prefix 16 restart 1' on the honest peers while the spine keeps flooding: the flood left hub's kernel 0.0 s after the limit was set; 150 s watch of hub's IPv4 session with the flooder: ['0s:Idle (PfxCt)/0', '60s:Connect/0', '66s:Established/0', '69s:Idle (PfxCt)/0', '127s:Connect/0', '133s:Established/0', '135s:Idle (PfxCt)/0']; times it came up again: 2; most BGP routes in hub's kernel during the watch: 2 (honest baseline 4); OTHER sessions restarted: hub [], victim []; honest traffic rogue -> victim during the watch: 750 packets transmitted, 750 received, 0% packet loss, time 150446ms; log: [Nov 30 01:40:06 hub bgpd[4348]: [MCWSV-FHNYK] %MAXPFX: No. of IPv4 Unicast prefix received from 198.19.202.239(hub2) reaches 13, max 16
FINDING FAB-5 FIX side effect: the IPv6 session to the same flooder is a separate session: [('fdb3:a2c8:479d:1:8694:a621:f253:26d5', 'Established', 3), ('fdb3:a2c8:479d:1:9e68:5d5f:e96d:4b3f', 'Established', 1), ('fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5b', 'Established', 1)]
FINDING FAB-5 FIX recovery: None s after the flood stopped the session is Established again: ('Established', 3); hub kernel BGP routes 3 (baseline 4); ping hub -> hub2 fabric address rc=0
```

- A non-kube LEAF cannot flood: 6001 advertised, the spine accepted 1
  (exact import list). Kernel unchanged.
- A SPINE (or anything whose import list is a pool: spine<->spine,
  spine->leaf `hostPools ge 32 le 32`; on kube: VIP blocks and pod masks)
  can: 6003 accepted and installed in the kernel of the other spine AND
  of every leaf, session up, one %MAXPFX log line at 75 %.
- Fix `maximum-prefix 16 restart 1` HELD: flood out of the kernel at
  once; the session sits in `Idle (PfxCt)`, retries once a minute
  (2 retries in 150 s, each torn down within 2-3 s); no other session
  restarted on hub or victim; honest traffic leaf->leaf 750/750 through
  the other spine. After the flood stops the session is Established
  again by itself (measured only as "within the next retry"; my timer
  read failed).
- Side effects: IPv4 and IPv6 are separate sessions, so a v4 flood leaves
  v6 up (limit must be per family, both). While torn down the honest
  spine has no v4 route to the flooder's loopback (expected). A limit
  from `knownPrefixes` (members + kube nodes, already computed for the
  warning) is far below 4096; a kube member needs room for its VIPs.
  `restart 1` means one flood burst per minute per peer reaches the RIB
  for ~2 s: use a longer restart, or none (manual clear).

## FAB-7, FAB-8: see top (eval).

## FAB-9 frr-reload and hashed prefix-list names — IN PROGRESS

First run (slow announcer, about one UPDATE per second):

```
FINDING FAB-9 setup: hub's import map of the leaf is rf_206820380a7ff191_rin4 [('10', ['rf_p4_1e28fc5d25c19734']), ('20', ['rf_p4_5ea123fb6d28f088'])]; the list that holds 192.168.50.0/24 is rf_p4_5ea123fb6d28f088 (entry 20); route-maps that use this list: ['rf_1c60659062973d3c_rout4', 'rf_206820380a7ff191_rin4', 'rf_895a2c2232894583_rin4', 'rf_895a2c2232894583_rout4']
FINDING FAB-9 the leaf turned hostile: it advertises ['10.66.0.0/16', '10.67.0.0/16'] (permit-all export map; 10.66.0.0/16 is withdrawn and re-announced in a loop, 10.67.0.0/16 is steady); advertised after 0.0 s
FINDING FAB-9 baseline (rendered config): hub accepts ['192.168.50.0/24', '198.18.115.48/32'] from the leaf; 0 kernel installs of a hijack, 0 removals; first [], last []
FINDING FAB-9 STATE the prefix-list rf_p4_5ea123fb6d28f088 deleted, the route-map still matches on it: hub accepts ['198.18.115.48/32']; 0 kernel installs of a hijack, 0 removals; first [], last []
FINDING FAB-9 STATE (CONTROL of the watcher) the entry's match line removed, the entry stays: first hijack in the kernel after 1.9 s with no refresh asked; hub accepts ['10.66.0.0/16', '10.67.0.0/16', '192.168.50.0/24', '198.18.115.48/32']; 11 kernel installs of a hijack, 9 removals; first ['[2026-11-30T01:31:15.962005] 10.66.0.0/16 nhid 36 via 198.19.80.57 dev rf206820380a7ff proto bgp src 198.18.35.251 metric 20 '], last ['[2026-11-30T01:31:21.614281] 10.66.0.0/16 nhid 36 via 198.19.80.57 dev rf206820380a7ff proto bgp src 198.18.35.251 metric 20 ']
FINDING FAB-9 STATE the whole route-map rf_206820380a7ff191_rin4 deleted, the neighbor still names it: hub accepts []; 0 kernel installs of a hijack, 0 removals; first [], last []
FINDING FAB-9 after the three states and a reload of the rendered file: hub accepts ['192.168.50.0/24', '198.18.115.48/32']
FINDING FAB-9 SUMMARY GAP name changes with the content (today's rendering): 0 hijack installs in 6 reloads
FINDING FAB-9 SUMMARY FIX stable name, entries edited in place: 0 hijack installs in 6 reloads
FINDING FAB-9 SUMMARY FIX a new route-map sequence per list name (delete entry, add entry): 0 hijack installs in 6 reloads
FINDING FAB-9 SUMMARY FIX? bgp route-map delay-timer 0: 0 hijack installs in 4 reloads
FINDING FAB-9 FIX a full restart of FRR with the changed file: all six sessions back after 11.5 s; 0 kernel installs of a hijack, 0 removals; first [], last []; hub accepts ['198.18.115.48/32']; rogue -> victim ping (300 at 0.2 s, two spines) during it: 300 packets transmitted, 300 received, 0% packet loss, time 60060ms
```

- FRR 10.7.1 semantics, held still (VERIFIED-VM):
  - a route-map entry whose prefix-list does not exist: DENY (the leaf's
    own /32 by entry 10 stays; nothing else);
  - a neighbor whose route-map does not exist: DENY ALL (also the
    legitimate routes);
  - a route-map entry with NO match line: PERMIT ALL. The hijacks were in
    the kernel 1.9 s later, without any refresh.
- `frr-reload.py --test` for a renamed list (today's rendering) plans
  exactly that third state: "Lines To Delete: route-map X permit 20 /
  no match ip address prefix-list OLD" for every route-map that uses the
  list (4 here), THEN "Lines To Add: match ... NEW". The window exists.
- With the slow announcer, 6 reloads: 0 hijacks installed (the window was
  not hit). A run with ~500 UPDATEs/s and the reload's timestamps is
  running.
- Fix candidates, plans seen:
  - stable name, entry edited in place: plan is only
    `ip prefix-list X seq 5 permit NEW` + `no ip prefix-list X seq 5 permit OLD`;
    the route-map is never touched: no permit-all state.
  - a new route-map sequence per list name: plan is
    `no route-map X permit 20` then `route-map X permit 120 / match NEW`:
    the state between is "no entry" = deny.
  - `bgp route-map delay-timer 0`: BAD. After the reload the hub still
    accepted the OLD prefix: with 0 FRR never re-applies a changed policy.
  - full restart with the changed file: 0 hijacks; six sessions back in
    11.5 s; leaf->leaf traffic 300/300 (two spines, graceful restart).

## FAB-10 — not rerun. Nothing in these runs contradicts it.

## FAB-11 strict RPF and ECMP — VERIFIED-VM (premise corrected); fix HELD

```
FINDING FAB-11 as rendered on a non-kube leaf: rpfilter chain [type filter hook prerouting priority mangle + 10; policy drop; | fib saddr . mark check exists accept]; net.ipv4.conf.all.rp_filter = 0; net.ipv4.conf.default.rp_filter = 2; net.ipv4.conf.rf206820380a7ff.rp_filter = 2; net.ipv4.conf.eth1.rp_filter = 2;
FINDING FAB-11 loose (as rendered), ECMP both spines: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1203ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim has ECMP over both spines, the sender uses hub only: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1205ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim has ECMP over both spines, the sender uses hub2 only: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim's one best path is hub2 (maximumPaths = 1 or half-converged), the sender uses hub: ping rc=1 [5 packets transmitted, 0 received, 100% packet loss, time 1215ms]; victim rpfilter drops +5; victim's route back [198.18.39.6 via 198.19.193.70 dev rfc9eb127be00e6 src 198.18.115.48 uid 0 cache]
FINDING FAB-11 CONTROL loose, the same asymmetric paths: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1203ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.193.70 dev rfc9eb127be00e6 src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim's IPv4 session to hub2 is shut down, the sender still uses hub2 (hub2 relays by hub): ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 STRICT, victim's IPv4 session to hub2 is shut down, the sender follows BGP: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.80.56 dev rf206820380a7ff src 198.18.115.48 uid 0 cache]
FINDING FAB-11 FIX strict elsewhere, fabric links exempt (their source sets judge), asymmetric paths: ping rc=0 [5 packets transmitted, 5 received, 0% packet loss, time 1204ms]; victim rpfilter drops +0; victim's route back [198.18.39.6 via 198.19.193.70 dev rfc9eb127be00e6 src 198.18.115.48 uid 0 cache]
FINDING FAB-11 FIX control, with fabric links exempt from the reverse-path check a rooted spine sends a source outside the link's contract (203.0.113.9): WireGuard rx_errors +3, guard 'source outside its contract' +0, packets past WireGuard 0
```

- Premise: a non-kube member runs LOOSE today (`checkReversePath`
  evaluates to "loose", the nixpkgs default at this pin; kernel
  `rp_filter` all=0, links=2). Nothing depends on strict.
- If someone sets strict: fine while the member holds ECMP over both
  spines (nft `fib saddr . iif` accepts any nexthop of a multipath
  route), also with one session shut (the far spine relays by the other).
  It BREAKS (5/5 dropped by the rpfilter chain) when the member's one
  best path differs from the sender's: `maximumPaths = 1`, or a
  half-converged pair. Control: loose passes the same paths.
- Recommendation: explicit source sets, not RPF. Exempt fabric links from
  the reverse-path chain (as transit links already are); the link's
  WireGuard ACL and `src` set judge. Probed: with the exemption the
  asymmetric flow passes 5/5 and a source outside the contract from a
  rooted spine dies in WireGuard (rx_errors +3, 0 past it). Then assert
  `checkReversePath != "strict"`-independence, or keep loose.

## FAB-12 border announces fabric-learned prefixes upstream, then drops — VERIFIED-VM; fix HELD; NEW gap found

```
FINDING FAB-12 the upstream peer's BGP table from the border: ['198.51.100.128/26', '198.51.100.64/26']; fabric-learned 198.51.100.64/26 (far's, inside ownedPrefixes) announced: True; the border's own 198.51.100.128/26 announced: True
FINDING FAB-12 upstream -> 198.51.100.65 (on far, announced by the border): isp route [198.51.100.65 via 192.168.1.3 dev eth1 src 192.168.1.254 uid 0 cache]; ping rc=1 [3 packets transmitted, 0 received, 100% packet loss, time 2060ms]; home guard 'from outside into a fabric link' +3; 0 echo requests reached far
FINDING FAB-12 CONTROL upstream -> 198.51.100.129 (on the border itself, announced the same way): ping rc=1 [3 packets transmitted, 0 received, 100% packet loss, time 2053ms]; trace {'home eth1 in': ['01:56:02.052880 IP 203.0.113.50 > 198.51.100.129: ICMP echo request, id 54188, seq 1, length 64', '01:56:03.081741 IP 203.0.113.50 > 198.51.100.129: ICMP echo request, id 54188, seq 2, length 64'], 'home any out': ['01:56:02.052963 rt4d9f99479d6bd Out IP 198.51.100.129 > 203.0.113.50: ICMP echo reply, id 54188, seq 1, length 64', '01:56:03.081811 rt4d9f99479d6bd Out IP 198.51.100.129 > 203.0.113.50: ICMP echo reply, id 54188, seq 2, length 64'], 'cloud any in': ['01:56:02.191531 rt4d9f99479d6bd In  IP 198.51.100.129 > 203.0.113.50: ICMP echo reply, id 54188, seq 1, length 64', '01:56:03.220637 rt4d9f99479d6bd In  IP 198.51.100.129 > 203.0.113.50: ICMP echo reply, id 54188, seq 2, length 64'], 'isp eth1 in': []}; the owner's reply route [203.0.113.50 from 198.51.100.129 dev rt4d9f99479d6bd table 5877 uid 0 cache]; rpfilter chain lines 8; home egress drops +0
FINDING FAB-12 CONTROL2 the same with the owner's reply forced to the main table (out the way it came in): ping rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2072ms]
FINDING FAB-12 FIX 'match as-path ^$' on the upstream export map: the upstream peer's table is now ['198.51.100.128/26']; fabric-learned 198.51.100.64/26 announced: False; CONTROL the border's own 198.51.100.128/26 still announced: True
```

- The border `home` announces to its upstream peer a prefix it learned
  from a leaf (`198.51.100.64/26`, inside `ownedPrefixes`): the export
  list is `owned le 32`, it does not ask who originated. Upstream traffic
  for it then dies on the border ("from outside into a fabric link" +3,
  0 reached the leaf).
- Fix HELD: `match as-path ^$` on the upstream export map (announce only
  what the border itself originates): the learned /26 is gone upstream,
  the border's own /26 stays. Other shape: do not let a non-kube border
  export what it cannot deliver (assert), or deliver it (design choice).
- NEW (FAB-12b): the border's OWN owned address is not reachable by the
  upstream session either while a transit tunnel with `return = true`
  exists: requests arrive on the underlay, the reply is forced into the
  tunnel (source rule), reaches the upstream end's tunnel and never
  reaches the peer (0/3). With the reply in the main table: 3/3. Which
  hop drops it is being diagnosed (rerun). A border with both
  `upstreamPeers` and `transit` is not proven by any suite.

## FAB-14 one source: three rendered artifacts — VERIFIED-VM, no drift

```
FINDING FAB-14 hub<-hub2 (rf895a2c2232894) SOURCES: wg=5 nft=5 frr-in=3 declared=5; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.202.239/32', 'fdb3:a2c8:479d:1:8694:a621:f253:26d5/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 hub->hub2 (rf895a2c2232894) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.202.238/32', 'fdb3:a2c8:479d:1:8694:a621:f253:26d4/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 hub/hub2 FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 hub<-rogue (rf1c60659062973) SOURCES: wg=4 nft=4 frr-in=2 declared=4; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.195.17/32', 'fdb3:a2c8:479d:1:9e68:5d5f:e96d:4b3f/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 hub->rogue (rf1c60659062973) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.195.16/32', 'fdb3:a2c8:479d:1:9e68:5d5f:e96d:4b3e/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 hub/rogue FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.39.6/32 ge 32 le 32', 'fdb3:a2c8:479d:0:5682:827a:35cb:7030/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 hub<-victim (rf206820380a7ff) SOURCES: wg=5 nft=5 frr-in=3 declared=5; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.80.57/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5b/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 hub->victim (rf206820380a7ff) DESTINATIONS: nft=4 frr-out=2 declared=4; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.80.56/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5a/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 hub/victim FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.115.48/32 ge 32 le 32', 'fdb3:a2c8:479d:0:7a20:4908:c654:def5/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 victim<-hub (rf206820380a7ff) SOURCES: wg=4 nft=4 frr-in=2 declared=4; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.80.56/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5a/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 victim->hub (rf206820380a7ff) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.80.57/32', 'fdb3:a2c8:479d:1:c91c:5ae2:13af:3e5b/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 victim/hub FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.115.48/32 ge 32 le 32', 'fdb3:a2c8:479d:0:7a20:4908:c654:def5/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
FINDING FAB-14 victim<-hub2 (rfc9eb127be00e6) SOURCES: wg=4 nft=4 frr-in=2 declared=4; wg^nft=[]; nft^declared=[]; nft-frr (expected: the peer's link address only)=['198.19.193.70/32', 'fdb3:a2c8:479d:1:1279:e37d:626:2532/128'] is-peer-end-only=True; frr-nft=[]
FINDING FAB-14 victim->hub2 (rfc9eb127be00e6) DESTINATIONS: nft=5 frr-out=3 declared=5; nft^declared=[]; nft-frr (expected: own link address only)=['198.19.193.71/32', 'fdb3:a2c8:479d:1:1279:e37d:626:2533/128'] is-own-end-only=True; frr-nft=[]
FINDING FAB-14 victim/hub2 FRR entries narrower than the WireGuard/nft prefix (ge/le): ['198.18.0.0/17 ge 32 le 32', '198.18.115.48/32 ge 32 le 32', 'fdb3:a2c8:479d:0:7a20:4908:c654:def5/128 ge 128 le 128', 'fdb3:a2c8:479d::/64 ge 128 le 128']
```

- Read from the RUNNING machine (hub: 3 links, victim: 2 links):
  `wg show allowed-ips`, `nft list set src4/6_*, dst4/6_*`,
  `show running-config` prefix-lists by route-map by neighbor.
- WireGuard ACL == nft `src` set == declared sources, on every link.
  nft `dst` set == declared destinations.
- FRR lists differ in exactly two intended ways: the link's own /31 and
  /127 end addresses are in WireGuard/nft and not in FRR (connected, not
  announced); FRR is narrower by length (`pool ge 32 le 32`), so WireGuard
  and nft admit any address of a pool where FRR admits host routes only.
- No prefix is in FRR and missing from WireGuard or nft.
- Not covered: transit tunnels, a kube member (VIPs, pods), the border
  lists.

## New gaps met

- FAB-2b, FAB-12b above (return rule keyed on source alone).
- Fixture fact: FRR announces a `network` (a fabric origin) only while
  the member has a route for it. An origin whose link is down is
  withdrawn fleet-wide and then follows FAB-1 (default route).
- `bgp route-map delay-timer 0` must never be set (policy changes are
  then not applied).

## UPDATE (b run 4, partial; full reruns in progress)

- FAB-3 IPv4, with the ISP fixture taking its own source back
  (`accept_local`): the loop is real in IPv4 too.
  `FINDING FAB-3 IPv4 one echo request to the unused owned address 198.51.100.20: home routes it [198.51.100.20 from 203.0.113.50 via 192.168.1.254 dev eth1 cache iif rt4d9f99479d6bd]; copies arriving on the owner's tunnel: 21, TTLs [63, 60, 57, 54, 51, 48]..[9, 6, 3]; ping rc=1 [From 192.168.1.2 icmp_seq=1 Time to live exceeded | ]`
- FAB-12b root cause: the upstream end's KERNEL reverse-path filter on
  the transit link. `TcpExtIPReversePathFilter` on cloud went 0 -> 3 for
  the 3 replies; `net.ipv4.conf.<rt>.rp_filter = 2`. The transit link has
  no address, and Linux (`__fib_validate_source`, `no_addr` -> `last_resort`)
  drops on an address-less link whenever `rp_filter != 0` and the
  source's route is not through that link, also in "loose" mode. The
  rendered `owned dev rt` route is what makes T01 pass; a BGP
  more-specific inside `ownedPrefixes` moves the source's route to the
  fabric link, and the reply is dropped. (The `iif` rule of the FAB-2 fix
  also repairs this, because the reverse lookup runs with the packet's
  outgoing link as `iif`.)
- VM_PHASES does not work with a `try:` as the phase body
  (`_PhaseSkipped` escapes); probes with try/except must run whole.
- FAB-4, "the owner's own underlay address" case: VOID (that address is
  the tunnel's endpoint; adding it on the sender broke the tunnel itself).

## UPDATE (b run 5 passed whole; a run 3)

- FAB-12b confirmed: with `net.ipv4.conf.<transit link>.rp_filter = 0`
  on the upstream end the same ping passes.
  `FINDING FAB-12 CONTROL3 kernel rp_filter = 0 on the upstream end's transit link (reads 0 after), reply through the tunnel as rendered: ping rc=0 [3 packets transmitted, 3 received, 0% packet loss, time 2003ms]`
- FAB-9 window measured from frr-reload's own log (4 route-maps use the
  list): the four `no match ...` commands run one vtysh each at
  02:16:31.140, .173, .211, .245; the adds are one file, applied by
  .296. Each map is permit-all for 50 to 150 ms; about 35 ms more per
  further route-map that uses the list.
- a run 3 itself is VOID for hits: the announcer (500 changes/s) starved
  the leaf's bfdd and its sessions with the hub flapped throughout. A run
  with a gentler announcer is in progress.

## UPDATE (a run 4, FAB-9 only)

- 16 reloads of today's rendering: 0 hijacks installed. But this run's
  announcer was ineffective too (kernel blackhole routes were never
  announced; only the steady /16 was on offer, and in the permit-all
  state it was accepted only after 5.4 s, i.e. when bgpd's
  `route-map delay-timer` (5 s) re-asked the peer). So runs 3 and 4 only
  show: the 5 s timer does not fire inside the 50-150 ms window.
- Side fact from this run: a full FRR restart on one spine with the
  announcer running cost leaf->leaf traffic 46 % of 300 pings (run 1:
  0 %). Not understood; do not treat "restart is hitless" as proven.
- One more run with an announcer that works (120 `network` lines per
  vtysh call) is in progress.

## FINAL (a run 5, passed whole, 527 s; closed by the lead)

- FAB-9 is VERIFIED-VM. With an announcer that works (120 /24s announced and
  withdrawn in a loop, about 100 UPDATEs per 5 s):
  - today's rendering (the list name changes with the content):
    **455 hijack installs in 12 reloads**;
  - FIX stable name, entries edited in place: 0 in 4 reloads (HELD);
  - FIX a new route-map sequence per list name: 0 in 4 reloads (HELD);
  - `bgp route-map delay-timer 0`: 11 installs in 2 reloads (BAD, never set it).
- Raw lines of the last runs: `probe2-fabric-probe-fabric-a-last.txt`,
  `probe2-fabric-probe-fabric-b-last.txt`. Patch: `probe2-fabric.patch`.
- Still open: FAB-1 on a kube node (pod CIDR and VIP aggregates beside
  Cilium's routes); "a full FRR restart is hitless" is NOT proven (46 % loss
  in one run, 0 % in another); the return rule keyed on the inbound link
  (FAB-2b, FAB-12b) was probed only as literal `ip rule` lines.
