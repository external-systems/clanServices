# Probe 2, area gateway (nat-gateway, router, lib/gateway)

- Base: main 07b4427. Worktree branch `review-probe2-gateway` (throwaway).
- Probe code: `probe2-gateway.patch` (beside this file).
- Raw FINDING lines: `probe2-gateway-run1-hostile-router.txt`,
  `probe2-gateway-run2-nat-gateway-hostile.txt` (more files per run below).
- STATUS OF THIS FILE: final. Six runs; every item has a verdict.
- Raw lines of the later runs: `probe2-gateway-run3-clat-provider.txt`,
  `-run4-hostile-router.txt`, `-run5-…` and `-run6-nat-gateway-hostile.txt`.

## Runs

| Run | Suite | Phases | Result |
|---|---|---|---|
| 1 | `hostile-router` + probe phases | `VM_PHASES='up before|probe2|rogue router advertisement on the LAN'` | passed 364 s; X-2, GW-7, RA facts |
| 2 | `nat-gateway-hostile` + probe phases | `VM_PHASES='boot and versions|probe2'` | passed 702 s; GW-3, GW-5, part of GW-6 |
| 3 | `probe-clat-provider` (new, throwaway) | all | passed 124 s (first try: driver lint, no VM booted); GW-2 |
| 4 | `hostile-router` again, with the X-2 prototype in the service | `VM_PHASES='up before|probe2'` | passed 168 s (first try: driver lint); X-2 fix at packet level, RA hijack, fix B |
| 5 | `nat-gateway-hostile` again | probe2 | first try failed in 177 s: `VM_PHASES='boot and versions|GW-3|window'` crashed the driver with an uncaught `_PhaseSkipped` at the first skipped subtest (see "New gaps"); rerun with `probe2` running: passed 408 s; GW-3 again, GW-6 baseline, GW-5 window |
| 6 | `nat-gateway-hostile` again | probe2 | passed 526 s; GW-3 a third time, F1b, whole pool, GW-6 derive |

Also one eval probe (no VM): `nix eval .#tests.systems.x86_64-linux.router.probe_x2.expr`.

## 1. GW-3: a full ICMP pool4 withdraws a healthy gateway. VERIFIED-VM

Setup: pool4 ICMP cut to 400 ids on both gateways (so the test is short).
gw1 = the service as it is. gw2 = fix F1a (below). One declared client
(`trusted`) keeps 800 echo ids alive on each gateway (800 ids every 10 s).

Evidence (run 2):

```
t=63s  gw1: up answered=3/3 bad=0 bib-icmp=183 (the check's own 183) beacon=active   <- control, no attack
t=88s  gw1: up answered=0/3 bad=6  bib-icmp=400 (the check's own 162) beacon=active  <- attack began at t~80
t=119s gw1: down answered=3/3 bad=0 bib-icmp=397 beacon=inactive
t=181s client on gw2
FINDING GW3 the default-tier client moved off gw1: True, 103 s after the attack began
gw1 journal: pool4 95 % or more of a protocol's ports held (tcp 1/64436, udp 0/64436, icmp 400/400; 401 sessions); the beacon stays
          || nat64-health: 30 of the last 60 rounds bad (fewer than 2 of 3 targets answer), beacon withdrawn
FINDING GW3 a new echo id from the client through each gateway now: gw1 rc=1, gw2 rc=1; TCP through gw1: '198.51.100.1'
nat64-flows-trusted counter: packets 0 (the tier limit never acted)
```

What it means:
- I8 ("a full pool4 never withdraws the beacon") is FALSE for ICMP. The
  health check pings with a new ICMP id every round (`ping -c1` = new
  socket = new id), so it needs a free pool4 ICMP id each second. With
  ICMP full its pings fail, the gateway calls itself sick, withdraws,
  and every client moves to the other gateway. TCP and UDP through gw1
  still worked the whole time: a healthy gateway was taken out.
- The journal says "the beacon stays" and 30 s later withdraws it.
- Side fact: the check itself HOLDS about 180 ICMP ids at all times
  (3 targets x 1/s x Jool's 60 s ICMP timeout). Harmless at 64 436,
  but it is the mechanism of the failure.
- All clients' pings fail while ICMP is full (expected, that part of I8
  is the stated behaviour); TCP/UDP are not touched.

Fixes probed:
- **F1a: fixed ICMP id per target** (`ping -e <1000+n>`; prototype in
  `nat64-health.py` behind a flag file; on gw2). HELD:
  `gw2: up answered=3/3 bad=0 bib-icmp=400 (the check's own 3) beacon=active`
  in every sample through the whole attack. The check owns 3 BIB entries
  for good, refreshed each second, so a full pool cannot take them.
  Control = gw1 in the same run (withdrawn). Limit: the 3 entries must
  exist BEFORE the pool fills (a check that starts on a full pool gets
  none). Needs iputils `-e` (present in the pinned nixpkgs: it ran).
- **F1b: a pool4 range of the check's own, by mark** (nft in the
  namespace at prerouting -300 marks `ip6 saddr fd64::1 echo-request`
  with 100; `jool pool4 add --mark 100 192.0.0.2 60000-60499 --icmp`).
  Applied to both gateways at t~200 s with the attack still on. HELD:
  gw1 went from alternating 0/3 to `answered=3/3` in every sample, `bad`
  fell 56 -> 0, BIB grew to 580 = 400 (attacker, full) + 180 (the
  check's, in its own range). Jool 4.1.15 honours `--mark` per pool4
  entry. It also works for a check that starts on a full pool.
- Per-client limits against the REAL pool (64 436 ids), run 6:
  ```
  trusted (trusted tier) sent 30000 echo requests with 30000 ids in 10.1 s: BIB ICMP entries 0 -> 6032; nat64-flows-trusted dropped 24001; the health check answered 3/3, bad=0
  client (default tier) sent 6000 ids in 6.1 s: BIB +517; nat64-flows-default dropped 5501; health 3/3
  ```
  HELD for ONE source /64: the flow meter counts each new echo id as a
  new flow (burst 4000 + 200/s). With Jool's 60 s ICMP timeout one
  trusted /64 holds at most 4000 + 200 x 60 = 16 000 ids (25 %), one
  default /64 3 200 (5 %). NOT held for several: five trusted /64s (or
  21 default ones) fill ICMP, and then the withdrawal above happens on
  the stock check. In the 400-id test the tier limit never acted
  (`nat64-flows-trusted` 0 packets).
- F1b again in run 6 (same result): `answered=3/3` from the first
  sample after the mark, `bad` 56 -> 0, the check's BIB entries are in
  `192.0.0.2,60495..60499`, 309 packets marked.
- Per-protocol pool sizing: not needed by these facts; a smaller ICMP
  range would make the fill easier, a larger one is not possible with
  one pool4 address.

Recommendation from the facts: F1b (own range by mark) plus F1a is the
robust pair; F1a alone is three lines. Also the check should treat
"ICMP pool full" as "cannot tell", not as "sick" (it already reads
pool4 use every 10 rounds).

## 2. GW-5: the namespace is born unguarded. VERIFIED-VM (window exists, harmless at boot); fix HELD

Evidence (run 2, gw1 = service as is):

```
gw1 unit times: nftables start=8.31 exit=9.42; ifstate start=9.46 exit=11.90; nat64-jool start=11.91 exit=12.23
gw1 Jool unit: t=12.04 unit start; netns file changed at uptime 10.43; forwarding v4=1 v6=0; tables: (none); jool module loaded: 0
            || t=12.09 modprobe jool done; instances: (none) || t=12.10 guard loaded || t=12.14 instance added
FINDING GW5 a new namespace on gw1 is born with: net.ipv4.conf.all.forwarding = 1 | net.ipv6.conf.all.forwarding = 0 | ruleset lines 0
```

- The window is real: 1.67 s (netns made at 10.43 s, guard loaded at
  12.10 s) in which the namespace has links, addresses, routes and NO
  ruleset, and IPv4 forwarding ON (a new netns inherits it; IPv6 is
  off).
- No packet can be TRANSLATED in the window: `modprobe jool` makes no
  instance (`instances:` empty after modprobe), the guard is loaded
  0.04 s BEFORE `instance add`. The host tables (`inet nat64`) were
  loaded 1 s before the namespace existed.
- So the boot-order claim "modprobe before the guard" is true and
  harmless; what is exposed is a namespace kernel with IPv4 forwarding
  on and no rules for 1.7 s. The host routes only pool6 and 192.0.0.0/30
  there.
- The window's state made by hand (run 5: guard deleted, instance
  removed, namespace forwarding 0 and then 1): the client's ping, UDP
  and HTTP to pool6 all fail (rc 1, 1, 28); what comes back out of the
  namespace is only `fd64::2 > client: ICMP6 destination unreachable,
  unreachable route` (5 packets): the `unreachable pool6` route in the
  namespace (the "second layer") holds without the guard, with
  forwarding on too. Control: with the instance the ping answered rc=0.
  Not covered: the sub-second span inside IfState's own run between
  "link up" and "routes added" (there the namespace has a default route
  only after the routes step, so nothing can leave either; READ).
- GW-3 was reproduced a second time in run 5: withdrawn 30 s after the
  pool filled, client moved 102 s after the attack began.
- On an IfState reapply the Jool unit restarts with instance and guard
  both present (`instances: 450f5f00,default,netfilter`, `tables: table
  inet guard`): no window there.

Fix probed, "namespace born guarded" (gw2: a oneshot `before` and
`requiredBy` ifstate.service, after nftables: `ip netns add nat64`,
`nft -f <guard>`, forwarding off, plus a marker table that nothing else
loads). HELD, control = gw1:

```
gw2: nat64-netns-born start=9.41 exit=9.48; ifstate start=9.51
gw2 IfState at boot: "nat64    ok"        (gw1: "nat64    add")
gw2 Jool unit at start: ns id 4026532458 (same as born); forwarding v4=0 v6=0; tables: table inet guard table inet born
FINDING GW5 fix gw2: `ifstatecli check` on the adopted namespace proposes: []
FINDING GW5 fix gw2: an IfState reapply: ns id 4026532458 -> 4026532458; kernel state sections that changed: []; marker table still there: rc=0; guard counters all 0; ping after: rc=0
FINDING GW5 fix gw2: translation works on the adopted namespace: ping rc=0, http: '198.51.100.2'
```

- IfState 2.5.1 ADOPTS an existing named netns (prints `ok`, same
  inode), keeps its nft ruleset (marker counter kept counting: 775
  packets), and a reapply is a no-op.
- Side effect: none seen. The window is 0 (guard at 9.47 s, links at
  9.5 s+). The guard file names only `jool1` and pool6, so it loads in
  an empty namespace.
- Open: the same for the `clat` namespace (same pattern, not run); the
  unit must also run before a `switch-to-configuration` that creates
  the namespace for the first time (requiredBy+before covers it; not
  run).

## 3. GW-6: undeclared uplink address. VERIFIED-VM; both fixes HELD

Setup: `capped` gets uplink address `2001:db8:c::77` (as SLAAC would
give) instead of its declared `::30`. Its CLAT address stays declared.

```
FINDING GW6 capped's source towards a beacon is now: ... src 2001:db8:c::77
FINDING GW6 capped still has IPv4 through its CLAT: '198.51.100.1'; its beacon question: rc=9 (timeout); control, client's question: rc=0
```

- Reproduced: IPv4 works, the beacon never answers this machine
  (`beacon-undeclared` drop). The follower then sees "no beacon
  answers" = `alone`, and by its rule never moves.
- Run 5, the stock follower (no source check) while gw1 is withdrawn:
  `clat-follow: no beacon answers ipv4only.arpa, pool6 stays
  2001:db8:a1:0:64::/96; unit state: active; failed units: ''`, and
  every sample says `client on gw2, capped on gw1`. VERIFIED: the
  machine stays on the withdrawn gateway for good, one journal line,
  nothing failed. Control: `client` (declared address) moved after
  102 s in the same run.

Fix probed (prototype in `clat-follow.py` + `clat.nix` option `sources`
+ service passes the client's declared sources): after 5 silent rounds
the follower compares its own source address towards a beacon
(`ip -6 route get`) with the declared sources; if it is none of them it
logs and exits 78; `RestartPreventExitStatus=78` leaves the unit
failed. HELD:

```
FINDING GW6 fix: the follower with the source check ended as a failed unit after 10.7 s: exit-code 78
  clat-follow: UNDECLARED SOURCE: this machine asks the beacons from 2001:db8:c::77, which is not one of its declared sources (2001:db8:c::c1a9/128, 2001:db8:c::30/128). ...
FINDING GW6 fix control: client: active, UNDECLARED lines: 0, trusted: active, UNDECLARED lines: 0
```

- `systemctl --failed` shows it, so `clan machines update` and any
  monitoring see it.
- "Derive" variant (run 6): the gateways let the clients' /64 ask the
  beacon (one nft rule ahead of `beacon-undeclared`). HELD: capped's
  STOCK follower, still asking from the undeclared `::77`, `moved to
  gw2: True after 62 s` (`pool6 -> 2001:db8:a2::/96`). Control: the
  same follower in run 5 without the rule never moved. Cost: the beacon
  (ipv4only.arpa only, no translation) answers every host of a client's
  /64; the translator's allowlist is unchanged. Both fixes compose: the
  beacon by /64 removes the silent failure, the source check reports a
  machine that is outside even that.
- Design note: the source check alone is loud but stops following;
  the derive variant is the one that keeps the machine working.

## 4. GW-2: the service CLAT against a provider NAT64. VERIFIED-VM: it works with a 5-line change

Prototype (in the patch): `clanServices.gateway.clat.provider = true`:
the `beacons != []` assertion is skipped, the follower unit is not
rendered, the nft set `@gateways` holds the static `pool6`. Nothing
else in `lib/gateway/clat.nix` changed. Suite `probe-clat-provider`
(run 3, passed 124 s) = the `netif-v6only` topology (provider with
NAT64 + DNS64, one static machine with a routed CLAT address, one SLAAC
machine with proxy NDP) with the FIXTURE CLAT replaced by the SERVICE
module. Raw lines: `probe2-gateway-run3-clat-provider.txt`.

```
static: the CLAT units: clat.service loaded active exited      (no clat-follow unit, nothing failed)
static: N45 online: PASS            slaac: N45 online: PASS
static: G4, G23 a name through DNS64 and NAT64, a literal through the CLAT, 2 MB each way: PASS   (slaac: PASS)
ping -M do -s 1232 rc=0, -s 1233 rc=1 (same as the fixture); UDP echo 1200/1452/4000: rc=0
an IfState reapply is a no-op: PASS; IPv4 after the apply: PASS; online and IPv4 after a reboot: PASS   (both machines)
the provider pings the CLAT address from its own address: clat-foreign-source +2, guard-leaving 0
guard counters after all traffic: guard-leftover 0, guard-leaving 0
```

- The service's CLAT (guarded namespace, forwarding off inside, the
  `clat` table with default-deny forward) carries everything the
  fixture CLAT carried, on both address shapes (routed /128, proxy
  NDP). The fixture CLAT (forwarding ON in the namespace, no guard, no
  host table) can be deleted from `v6only-host.nix`.
- Control in the same run: the name path (DNS64 + NAT64, no CLAT)
  passes too, and a source outside pool6 is refused
  (`clat-foreign-source` +2).

Discovery of the provider's prefix:

```
RFC 7050: `ipv4only.arpa` from the provider's DNS64: ['2001:db8:64:0:64:0:c000:aa', '...:c000:ab'];
   the service's own `clat-follow prefix` makes of it: 2001:db8:64:0:64::/96    (= the prefix the CLAT runs on)
PREF64: rdisc6 shows "NAT64 prefix : 2001:db8:64:0:64::/96, lifetime 1800"; on the wire: option (38)
kernel 6.18.59: no route, no state from PREF64 (the kernel ignores the option)
```

- RFC 7050 by DNS works today with the follower's own
  `prefix_of_answer`: a "provider" mode can VERIFY (or learn) pool6
  from the link's resolver with code that exists.
- PREF64 is on the wire and a user-space reader sees it (rdisc6); the
  kernel does nothing with it and netif runs dhcpcd with `noipv6rs`.
  Reading PREF64 needs a reader (rdisc6-like, or dhcpcd's RA handling);
  not built, not needed when static or RFC 7050 is enough.

What the SERVICE (`services/nat-gateway`) lacks for the three modes:
1. A client without a `gateway` role machine: today an assertion
   ("client of an instance without a gateway"); `pool6` and `beacons`
   come only from gateway settings. Needs e.g.
   `roles.client.settings.provider.pool6` (static; default
   `64:ff9b::/96`) or an instance-level `provider` setting.
2. `clat.nix`: the three lines of the prototype (`provider`).
3. Health in provider mode: none today. Options: nothing (the provider
   is the provider), or a oneshot that checks `ipv4only.arpa` names the
   configured /96 and fails loudly (code exists).
4. `clat-private-source` drops pool6 sources that embed a private IPv4:
   fine for a real provider; a lab provider with RFC 1918 behind it
   would be refused (the suite uses 198.51.100.0/24, passes).
5. "mapped" mode (`k3s-clat-mapped`): NOT probed (kube suite, avoided
   per brief). It needs more EAMT entries (pod /24) in the unit; the
   guard's `leaving` chain names one CLAT address only, so it must
   render the mapped ranges. READ-ONLY.

## 5. X-2: a router locks out its own deploy path. VERIFIED-VM; fix HELD (eval + packet)

Setup (run 1): router with `services.openssh.ports = [2222]`,
netif `targetHost = true`, deploy link = zone `home` (`endpoint = true`).

```
FINDING X2 eval (the suite built, so no assertion failed): {'failedAssertions': [], 'offered': {'eth1': {'tcp': [8443]}, 'eth2': {'tcp': [53, 22]}, 'eth3': {'tcp': [53, 22]}}, 'sshdPorts': [2222], 'targetHost': 'root@192.168.10.1'}
FINDING X2 sshd on the router: active 0.0.0.0:2222 [::]:2222
FINDING X2 the NixOS firewall on 2222: tcp dport 2222 accept        (N49 is satisfied)
FINDING X2 control: on the router itself, nc 192.168.10.1 2222: rc=0
FINDING X2 home client to the deploy address 192.168.10.1 port 2222: rc=1 timed out      (same for fd00:10:1::1)
FINDING X2 home client to ... port 22: Connection refused   (the router opens 22, nothing listens)
FINDING X2 router 'input dropped' counter: 95 -> 105
FINDING X2 fix control: with 'iifname eth2 tcp dport 2222 accept' in the router's input chain, the home client reads: rc=0 'SSH-2.0-'
```

- Evaluates clean, boots, and the deploy address refuses SSH. The
  router opens a port nobody listens on (22) and drops the one sshd
  uses.

Fix probed by eval (prototype in `lib/gateway/router.nix` and
`services/router/default.nix`; cases in `probe_x2` of the eval tests):
(a) `offered.tcp` uses `config.services.openssh.ports` instead of 22;
(b) assertion: when the deploy address is an address of a router link,
that link must offer every sshd port.

| Case | offered on deploy link | assertion |
|---|---|---|
| a control: port 22, home `ssh = true` | 53, 22 | none |
| b port 2222, home `ssh = true` | 53, **2222** (fix a) | none |
| c port 22, home `ssh = false` | 53 | **fails**: "deploys to 192.168.10.1 ... does not offer sshd there (enp2s0:22)" |
| d explicit `endpoint = 192.168.99.1`, mgmt `ssh = false` | 53 | **fails** (enp4s0:22) |
| e explicit endpoint, mgmt `ssh = true` | 53, 22 | none |
| f endpoint `203.0.113.9` (not an address of the machine; e.g. the public WAN address by DHCP) | - | **none: not caught** |

- Run 4, the prototype built into the suite's router (packet level):
  `offered eth2 tcp [53, 2222]`; `home client to the deploy address
  192.168.10.1 port 2222: rc=0 succeeded` (also fd00:10:1::1); port 22
  now times out (closed, was "refused" = open to nothing). HELD.
- HELD for static deploy addresses on router links. NOT covered (f):
  a deploy address the eval cannot map to a link (a DHCP WAN address, a
  DNS name). Rule that would cover it: when `targetHost` is set and its
  address is on no known link, require sshd in `wanPorts.tcp` or an
  explicit `deployZone`. Owner decision.
- Side effect of (a): `ssh = true` (the default) now follows sshd's
  ports; with sshd off it offers nothing (today: 22 open to nothing).

## 6. GW-7: forwarding on a router. VERIFIED-VM: default deny holds, both families

Method (run 1): 17 IPv4 and 24 IPv6 packet shapes (scapy, tagged by IP
id / flow label), captured on the receiver. Control first and last: the
same shapes on a LEGAL path (home -> WAN).

```
control home->WAN IPv4: ARRIVED 15 of 17 shapes (udp, tcp-syn, tcp-ack, sctp-init, icmp-echo, icmp-timestamp, frag-udp 3/3, ip-option+udp, gre, ipip, 6in4, esp, ah, dccp, proto253); not arrived: frag-nonfirst-only, udplite
control home->WAN IPv6: ARRIVED 20 of 24 (udp, tcp, sctp, echo, NA, hbh+udp, dstopt+udp, rh0, rh2, hbh+dstopt+tcp, atomic-frag, frag-udp 2/2, gre, 4in6, 6in6, esp, ah, dccp, proto253); not arrived: icmp6-type200, frag-nonfirst-only, udplite, nonxt
zone home->zone servers IPv4: ARRIVED: none (0 of 19 packets)   IPv6: ARRIVED: none (0 of 25)   forward dropped +35, invalid +4
WAN->zone servers           IPv4: ARRIVED: none                 IPv6: ARRIVED: none               forward dropped +35, invalid +4
WAN->zone home              IPv4: ARRIVED: none                 IPv6: ARRIVED: none               forward dropped +35, invalid +4
control home->WAN, after: same as the first control
```

- Nothing passes zone-to-zone or WAN-to-zone: UDP, TCP SYN and bare
  ACK, SCTP, ICMP and ICMPv6 (echo, NA, unknown type), fragments, a lone
  non-first fragment, IPv4 options, IPv6 hop-by-hop, destination
  options, routing headers type 0 and 2, atomic fragment, GRE, IPIP,
  6in4, 4in6, 6in6, ESP, AH, UDP-Lite, DCCP, protocol 253, no-next-header.
- The four shapes that did not arrive on the legal path are dropped as
  `ct state invalid` (+4 in every run): lone non-first fragments,
  UDP-Lite (checksum coverage 0 in my packet), ICMPv6 type 200, nonxt.
  So the control proves the path for 35 of 41 shapes; for those 4/2
  shapes the "none" on the closed paths is not proven by a control, only
  by the policy drop counter (+35 = all the rest).
- NOT in this run: a machine with TWO NON-ROUTER outside links (X-4):
  the router's first forward rule accepts `iifname != mine oifname !=
  mine`. That is the open-router case of X-4/FAB-6, owned by the shared
  forward-guard idea, not probed here.
- Observation: on the LEGAL path the router forwards everything a zone
  sends to the WAN, all protocols, including routing headers and
  tunnels. That is the stated design (zone internet = accept).

## 7. GW-4: the corrected check (no run)

Today (`lib/gateway/tests/vm/kube-router.nix`, "zone servers has no
such permission"): the servers-zone host curls `pod4(name)`, the
UNLABELLED pod, which nobody outside reaches. Vacuous.

Corrected:

```python
for name in NODES:
    opened = pod4("open-" + name)          # the pod labelled clan.lol/outside=allow
    # control: the fabric zone's host reaches exactly this pod
    home_reaches(opened, "control for the servers zone")
    router.succeed(f"ip route replace {opened}/32 via 192.168.1.1")
    router.fail(f"curl -s --max-time 4 -o /dev/null http://{opened}:8080/")
    # and it is the router that refuses: its counter moved
    assert drops(alpha, "inet router", "forward dropped") > before
```

Part 1 already ran the body (rc=28 on both nodes), so the behaviour is
safe; only the suite text is wrong.

## 8. RA / DHCP on a router. VERIFIED-VM: one NEW gap on the WAN (GW-8), LAN side safe

LAN side (existing R15, rerun as control in run 1): 5 rogue RAs
captured on the router's home link, a LAN neighbour took the rogue
prefix (control), the router took nothing (`accept_ra=0` on zone links,
asserted by the service). SAFE. A zone host CAN poison other zone hosts
(R16: the neighbour took prefix `2001:db8:bad::/64` and a second
default route). That is layer 2; the router has no RA guard and cannot
have one on a plain link (needs a bridge with per-port filtering or a
switch). Stated in R16 already.

WAN side, forged RA from the WAN (M/O, MTU 1280, PIO /64 autonomous,
PIO /65 on-link for the servers zone's delegated /64 and for its ULA,
RIO for the ULA /64 and 64:ff9b::/96, RDNSS, PREF64):

```
FINDING RA the router's RA sysctls: eth1.accept_ra=2 accept_ra_pinfo=1 autoconf=1 accept_ra_defrtr=1 accept_ra_rt_info_max_plen=0 accept_ra_mtu=0
FINDING RA control: 5 advertisements captured on the router's WAN link
FINDING RA what the router took: added ['2001:db8:1000:2::/65 dev eth1 proto kernel', '2001:db8:77::/64 dev eth1 proto kernel', 'eth1 2001:db8:77:0:5054:ff:fe12:105/64', 'fd00:10:2::/65 dev eth1 proto kernel']
FINDING RA route to a servers-zone host before: ... dev eth3 ...
FINDING RA route to a servers-zone host after:  ... dev eth1 proto kernel src 2001:db8:77:... (BOTH the delegated and the ULA address)
FINDING RA the router pings the servers-zone host while the forged prefix is on the WAN: rc=1 100% packet loss
FINDING RA after a withdrawal (lifetime 0): still differs by: added ['eth1 2001:db8:77:0:5054:ff:fe12:105/64']
```

- SAFE: route information options (RIO, so "a route to a private
  range"), the MTU option, RDNSS and PREF64 are all ignored
  (`accept_ra_rt_info_max_plen=0`, `accept_ra_mtu=0`, kernel has no
  PREF64/RDNSS consumer; netif reads none).
- **GAP (new, GW-8)**: prefix information is accepted on the WAN
  (`accept_ra_pinfo=1`, netif sets it wherever `ra = true`). A WAN
  neighbour that sends an ON-LINK prefix more specific than a zone's
  prefix (a /65 inside the zone's /64, delegated or ULA) moves the
  router's route for that half of the zone to the WAN link. Effect
  seen: the zone's hosts become unreachable from the router (blackhole)
  and the router does neighbour discovery for LAN addresses on the WAN.
  The forged SLAAC address also stays after the withdrawal.
- Hijack test (run 4): the WAN host took the servers-zone host's
  address. The router sent its neighbour solicitations for that address
  out of the WAN (captured at the WAN host: 3 x "who has
  2001:db8:1000:2:5054:ff:fe12:304" from the router), but the entry
  stayed `INCOMPLETE` and 0 echo requests reached the WAN host. So
  the effect proven is a BLACKHOLE of half a zone (router and other
  zones cannot reach its hosts), not a takeover. Why the answer was not
  accepted was not isolated (candidates: the router's `WAN spoofed
  source` / the hook's `router_src` source check on the delegated
  prefix drops an NA whose source is inside a zone prefix). Not proven
  for an NA sent from a link-local source: OPEN (cheap scapy probe).
- "0 packets arrived at the ISP" in run 1 alone was no safe verdict;
  run 4 has the control (the solicitations did arrive).

Fix probed:
- **A: `accept_ra_pinfo=0` (and autoconf off) on a WAN that gets its
  address by DHCPv6.** HELD: the same forged RA added only the default
  route; route to the zone host stayed on eth3; control: default route,
  WAN IPv6 from a LAN host, router->ISP, router->servers host all rc=0.
  Limit: a SLAAC-only WAN needs prefix information.
- **B (for a SLAAC WAN): the router's own zone prefixes looked up ahead
  of `main`** (`ip -6 rule add to <zone /64> lookup 250 prio 90`, the
  table holds the zone /64s). HELD (run 4), with the forged /65 still
  in `main`: `route to the servers-zone host: dev eth3 table 250`; the
  router pings it rc=0; the servers host reaches the ISP rc=0. Control:
  without the rule, 100 % loss. Cost: one more table and rule per
  router; the prefix hook would maintain the delegated /64s there.
- This is netif's knob (`ra = true` -> pinfo 1); the router service
  knows the link is its WAN with `dhcp.ipv6`. It also applies to any
  netif machine with `ra = true` and a second link: cross-area (netif).

## New gaps met

- **GW-8** (section 8): a WAN neighbour's RA with an on-link prefix
  inside a zone's /64 blackholes that half of the zone on the router.
  netif `ra = true` sets `accept_ra_pinfo=1`. Fixes A and B held.
- **GW-9** (section 1): the health check holds ~180 ICMP ids at all
  times and its journal line says "the beacon stays" 30 s before it
  withdraws. I8 as written is false for ICMP.
- **X-2 case f** (section 5): a deploy address that is not a static
  address of a router link (DHCP WAN address, DNS name) is seen by no
  assertion.
- **TOOL (new)**: `VM_PHASES='boot and versions|GW-3|window'` on
  `nat-gateway-hostile` killed the run after boot with an uncaught
  `_PhaseSkipped` (`File "<string>", line 16, in _phase_skip_body`,
  raised from `hostile_phases`). The skipped subtest was the first
  statement after nested `def`s inside a function, and its body starts
  with `try:` (my `except Exception` cannot be the catcher: the
  traceback shows it uncaught). Not isolated; the same script with that
  subtest NOT skipped runs. The phase filter can fail a run on its own.
- **Fixture honesty** (section 4): `v6only-host.nix`'s CLAT turns
  forwarding ON inside the namespace and has no guard and no host
  table; the service CLAT passes the same proofs. The fixture can go.
- Driver lint (ruff F401/F541) only fails at run time, after a remote
  build of the driver (two lost queue slots here): `vm-test --check`
  could run the lint (already in memory as a known gotcha).
