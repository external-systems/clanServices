# Probe round 2: netif (FINAL)

- Worktree `~/external-systems/.worktrees/clanServices/review-probe2-netif` (branch `review-probe2-netif`, from 07b4427). Nothing committed.
- Throwaway suites: `netif-probe-guard` (`services/netif/tests/vm/probe-guard.nix`),
  `netif-probe-dhcp` (`services/modes/tests/vm/probe-dhcp.nix`).
- Prototypes (worktree only): `services/netif/apply.py` reads `/var/lib/netif/probe.json`
  (`rule` = strict | beforeafter | hybrid, `deploy`, `optional`, `nochange_ok`, `fix2`, `fix5`);
  `services/netif/host.nix` (static DNS in the bundle; hook env dump; hook installs the table default).
- Eval probes: `tests.systems.x86_64-linux.modes.test_probeNetif6`, `.modes.test_probeNetif7`, `.k3s.test_probeX3`.

## Runs

- guard run 1 (full suite; died in the netif5 phase on a probe-script error): `probe2-netif-guard-run1.txt`
- guard run 2 (`VM_PHASES='netif5|netif2'`, passed): `probe2-netif-guard-run2.txt`
- dhcp run 1 (full suite, passed): `probe2-netif-dhcp-run1.txt`
- dhcp run 2 (`VM_PHASES='netif8|netif10'`, mask fix D and PREF64): `probe2-netif-dhcp-run2.txt`
- A first dhcp run died before boot on a builder SSH failure (not a fact).

## NETIF-1: VERIFIED-VM

Topology: host eth1 `uplink` 192.168.1.2 (default, deploy link), eth2 `second` 192.168.2.2
(gateway, no default), two gateway VMs. Guard timeout 6 s. No declared target.

```
FINDING NETIF-1 main rules, switch brokendeploy: rc=0 outcome=committed good-is-new=True eth1=CHANGED eth2=old deploy-address-answered-before=True answers-after=False second-gateway-answers=True
FINDING NETIF-1 main rules, switch deploydown: rc=0 outcome=committed good-is-new=True eth1=CHANGED eth2=old deploy-address-answered-before=True answers-after=False second-gateway-answers=True
FINDING NETIF-1 CONTROL a declared TCP target on the deploy side, same break: rc=4 outcome=rolled-back eth1=old eth2=old deploy-address-answers=True
```

Meaning: a generation that renumbers the deploy link wrong, or sets it DOWN, commits and is
recorded as last good, because the other link's gateway answers the pooled `any`. The deploy
address is dead. Only a declared TCP target saves it today.

### Decision table (each cell = one real `switch-to-configuration test`)

Rows: R1a no change, deploy gateway down. R1b no change, second gateway down. R2a deploy link
renumbered wrong. R2b deploy link set down. R3a second link renumbered wrong (worked before).
R3b second link set down (worked before). R4a second link set down, its gateway was already
down. R4b good change (extra address on eth1) while second gateway is down. R4c second link
renumbered wrong while its gateway was already down. R6a/R6b deploy link renumbered / set down
DURING a deploy-gateway outage. R6c good change during a deploy-gateway outage. R5a first boot
(no last good, no active), all up. R5b first boot, second gateway down. R5c first boot with a
broken deploy link.

Wanted: R1*, R4a, R4b pass; R2*, R3*, R6a, R6b end on the old network with rc != 0.

```
main:            R1a=RIGHT committed | R1b=RIGHT committed | R2a=WRONG committed | R2b=WRONG committed | R3a=WRONG committed | R3b=WRONG committed | R4a=RIGHT committed | R4b=RIGHT committed | R4c=committed(broken) | R6a=WRONG committed | R6b=WRONG committed | R6c=committed | R5a=committed | R5b=committed | R5c=committed(broken deploy link recorded good)
strict:          R1a=WRONG rc4 unverified | R1b=WRONG rc4 unverified | R2a,R2b,R3a,R3b=RIGHT rolled-back | R4a=WRONG rc4 undecided | R4b=WRONG rc4 undecided | R4c=undecided | R6a,R6b=RIGHT undecided | R6c=undecided | R5a=committed | R5b=rc4 unverified | R5c=rc4 unverified
beforeafter:     R1a,R1b=RIGHT committed | R2a,R2b,R3a,R3b=RIGHT rolled-back | R4a,R4b=RIGHT committed | R4c=rolled-back | R6a=RIGHT rolled-back | R6b=WRONG rc0 committed | R6c=committed | R5a=committed | R5b=rc4 unverified | R5c=rc4 unverified
hybrid:          R1a=WRONG rc4 unverified | R1b=RIGHT committed | R2*,R3*=RIGHT rolled-back | R4a,R4b=RIGHT committed | R4c=rolled-back | R6a,R6b=RIGHT undecided | R6c=undecided | R5a=committed | R5b=rc4 unverified | R5c=rc4 unverified
hybrid+nochange: R1a=RIGHT rc0 unchanged-unproven | everything else as hybrid
```

(`strict` = every path and target on its own, no `any`. `beforeafter` = a path that did not
answer just before the switch is not judged; a path that answered, or is new, must answer.
`hybrid` = beforeafter, but the deploy link's paths are always judged; optional links exempt.
`hybrid+nochange` = hybrid plus: when the bundle is the active AND the last good one and it
fails, exit 0 with status `unchanged-unproven`.)

Facts for the owner's question:

- Pure before/after is WRONG in R6b: deploy link set down during an outage of the deploy
  gateway commits (the gateway "did not answer before", so nothing is judged). It is right in
  R6a only because the wrong gateway is a NEW obligation. So "nothing that answered before may
  stop answering" cannot be the rule for the deploy link.
- Hybrid alone is WRONG in R1a (NETIF-11: a no-change deploy during a deploy-side outage exits 4).
  It needs the "unchanged bundle" rule. `hybrid+nochange` is the only set right in every row.
- R6c (a good change during a deploy-side outage): hybrid refuses (undecided), beforeafter and
  main commit. Refusing is the safe verdict (cannot prove the deploy link); it is the price.
- R4c: before/after keys an obligation by (link, gateway address). A renumbered link is a new
  obligation and must answer, also when the old one was down. Sensible.
- First boot (R5): no "before", so before/after degrades to strict: R5b (second gateway down
  at first boot) exits 4 `unverified`, nothing recorded, network stays applied. Main commits
  R5c (a broken deploy link at first boot is recorded good).
- Before-probing cost: one test per path before the apply (ARP 1 s each when down; two tries).
- Not covered by the prototype: the `still-rolled-back` and rollback verifications reuse the
  same `before` snapshot (taken before the first apply), which is the right reference.

Recommended (from the table): (i) deploy link + `required` links proven on their own, always;
(ii) other paths before/after; (iii) optional links exempt; (iv) an unchanged, already proven
bundle that fails is `unchanged-unproven`, exit 0, no record change.

## NETIF-11: VERIFIED-VM

```
FINDING NETIF-11 no-change deploy, both gateways down (main rules): rc=4 outcome=unverified eth1=old eth2=old
  netif-apply: unverified. no answer from 192.168.1.1 on eth1; no answer from 192.168.2.1 on eth2; no IPv4 default route from static on eth1, or its gateway does not answer; no IPv4 path out works (3 declared). Nothing is rolled back: it is the last good one. The network stays as applied
  systemd: ifstate.service: Failed with result 'exit-code'. Failed to start IfState.
FINDING NETIF-11 ifstate.service after it: failed system state: degraded
FINDING NETIF-11 a good change during the outage: rc=4 outcome=undecided new-address-applied=False
FINDING NETIF-11 30 s after the outage ended, nothing done: outcome=undecided new-address-applied=False ifstate.service=failed ... running-generation-wants=<more3 bundle> active=<first bundle>
FINDING NETIF-11 CONTROL one manual restart: rc=0 outcome=committed new-address-applied=True
```

Meaning: `switch-to-configuration` exits 4 (a unit failed), so `nixos-rebuild switch` and
`clan machines update` report a FAILED deploy though the generation is activated and nothing
in the network changed. After `undecided` the machine runs generation N with the network of
N-1 until someone restarts `ifstate.service`; nothing retries. (Note: with main rules the
no-change case needs EVERY path of the family down; one live path of any link passes it.)
Fix probed: `nochange_ok` (table row R1a: rc=0 `unchanged-unproven`). HELD. A retry timer
after `undecided` was not prototyped.

## NETIF-4: VERIFIED-VM, fix HELD

```
FINDING NETIF-4 fix(dns in the bundle)=False: switch dnsbad rc=4 outcome=rolled-back eth1=old eth2=old | resolved before: [Link 3 (eth1): 192.168.1.53] | after the rollback: [Link 3 (eth1): 192.168.9.53] | /etc/netif/dns/eth1.dns=192.168.9.53 | active bundle dns=192.168.1.53
FINDING NETIF-4 fix(dns in the bundle)=True:  ... after the rollback: [Link 3 (eth1): 192.168.1.53] | /etc/netif/dns/eth1.dns=192.168.9.53 | active bundle dns=192.168.1.53
```

Meaning: after a rollback the links are the old network and resolved holds the NEW
generation's server (unreachable there). Fix: `dns/<link>.dns` in the bundle, the DNS writer
reads `/run/netif/active/dns`. Control in the same run: the fix off shows the gap.
Side effect: a nameserver change now changes the bundle path (wanted). `networking.nameservers`
(global, resolved.conf) is still outside the bundle.

## NETIF-5: VERIFIED-VM, fix HELD

`switch-to-configuration test` of a bundle that breaks both links, `ifstate.service` stopped
(SIGTERM) or killed (SIGKILL) 1.9 s into the transaction (during the verify wait).

```
FINDING NETIF-5 main, stop of ifstate.service 1.9 s into the transaction of a bad bundle (status before: committed): outcome=committed status.bundle-is-bad-bundle=False active-is-bad-bundle=True eth1=CHANGED eth2=CHANGED bad-address-live=True deploy-address-answers=False pending-mark=none bad-marked=False unit=failed
FINDING NETIF-5 fix5, stop ...: outcome=interrupted-rolled-back status.bundle-is-bad-bundle=True active-is-bad-bundle=False eth1=old eth2=old bad-address-live=False deploy-address-answers=True pending-mark=none unit=failed   (stop returned after 1.0 s)
FINDING NETIF-5 fix5, kill ...: outcome=pending status.bundle-is-bad-bundle=True active-is-bad-bundle=True eth1=CHANGED eth2=CHANGED bad-address-live=True deploy-address-answers=False pending-mark=<bad bundle> unit=failed
  netif-apply: PROBE fix5: the last transaction was interrupted while <bad bundle> was applied and not proven; this run proves or rolls back
FINDING NETIF-5 fix5, the next start after the kill: rc=1 outcome=rolled-back eth1=old eth2=old deploy-address-answers=True pending-mark=none
```

Meaning (main): the unproven bundle is live, the machine is unreachable, and
`status.json` still says `committed` for the OLD bundle; nothing marks the bad one.
Fix prototype: (a) `pending` file in `/var/lib/netif/guard/<mode>/` + status `pending` written
before the first apply; (b) SIGTERM handler raises, the transaction applies the last good
bundle and writes `interrupted-rolled-back`; (c) the next run sees the marker. HELD for
SIGTERM (rolled back in 1 s, inside the default 90 s stop timeout) and for SIGKILL + next start.
Not prototyped (open): WHO starts the next run after SIGKILL or power loss. After a reboot
`ifstate.service` runs anyway and the marker is on disk (state dir is persistent), so
recover-on-boot is the same code path; after a SIGKILL without reboot nothing restarts it
(needs `Restart=on-abnormal` or a timer). Also open: with the marker present the recovery
run should roll back FIRST (apply last good) and only then try the bundle; the prototype
re-tries the bundle (9 s more outage here). The SIGTERM rollback does not verify the last
good network (no time budget); status says so.
Side fact: the unit timeout `TimeoutStartSec = 300 + 2*timeout` sends the same SIGTERM, so (b) covers it.

## NETIF-2: VERIFIED-VM, fix HELD

eth3 (a declared NIC with no addressing) unbound from virtio_net; then a bad bundle.

```
FINDING NETIF-2 eth3 (virtio5) unbound: present=False
FINDING NETIF-2 main: bad change, rollback with the NIC missing: rc=4 outcome=rollback-failed eth1=old eth2=old gateways-answer=True deploy-address-answers=True bad-marked=False failedWithLastGood=['the rollback apply failed'] more3-address-kept=False
FINDING NETIF-2 main: the next start of the same bad generation: rc=1 outcome=rollback-failed eth1=old eth2=old
FINDING NETIF-2 fix2: bad change, rollback with the NIC missing: rc=4 outcome=rolled-back-unclean eth1=old eth2=old gateways-answer=True deploy-address-answers=True bad-marked=True failedWithLastGood=[]
FINDING NETIF-2 fix2: the next start of the same bad generation: rc=1 outcome=still-rolled-back eth1=old eth2=old
```

Meaning: the rollback WORKED (old network, gateways answer) and is reported as
`rollback-failed` ("IfState could not apply the last good network"). The bad bundle is not
marked, so EVERY later start of the unit applies the bad network again for a full timeout
and rolls back again (seen: second start, 9.5 s). Fix: verify after an unclean rollback; when
the last good network answers, mark the bundle bad and report a distinct status
(`rolled-back-unclean`). HELD; the control is the `main` row in the same run. `rollback-failed`
then means only: unclean AND the last good network does not answer.
Not probed: the "stopped guest" variant (guestCheck); same code path (`activate` returns False).

## NETIF-9: VERIFIED-VM

```
FINDING NETIF-9 a good change (one more address) with a declared NIC missing: rc=4 outcome=unclean address-applied=True good-is-first=True good-is-new=False deploy-address-answers=True
```

Meaning: with one declared NIC absent, every good change is applied, proven, exits 4 and is
never recorded: the last good bundle stays the one from before the NIC went missing. A later
bad change then rolls back PAST all those good changes (seen above: `more3-address-kept=False`
after the rollback). Fix idea (not prototyped): record a proven-but-unclean bundle as `passed`
(rollback target) distinct from `good` (clean), idea F6.

## NETIF-3 (N21): VERIFIED-VM, fix HELD

Machine `wan2`: `uplink` static without gateway; `wanb` DHCPv4, `defaultRoute.ipv4 = false`,
`routingPolicy.table = 302`. Only the service, no fixture.

```
FINDING NETIF-3 manifest leases/defaults/gateways: [{"dev":"eth2","family":4}] ; [] ; []
FINDING NETIF-3 dhcpcd file: metric 100 ; script ...-netif-dhcpcd-exit ; nogateway
FINDING NETIF-3 every route of eth2, all tables: 10.5.0.0/24 proto dhcp scope link src 10.5.0.132 metric 100; table 302: [Error: ipv4: FIB table does not exist.]; rules: 100: from 10.5.0.0/24 lookup 302 ...
FINDING NETIF-3 boot guard: outcome=unverified failed=['no IPv4 DHCP lease with a default route on eth2, or its gateway does not answer', 'no IPv4 path out works (1 declared)'] unit=failed
FINDING NETIF-3 a second run, the lease held: rc=1 outcome=unverified ...
hook env at BOUND (dhcpcd 10.x, with `nogateway`): interface=eth2 ifmetric=100 ifmtu=1500 new_ip_address=10.5.0.132 new_subnet_cidr=24 new_subnet_mask=255.255.255.0 new_network_number=10.5.0.0 new_broadcast_address=10.5.0.255 new_routers=10.5.0.1 new_dhcp_server_identifier=10.5.0.1 new_dhcp_lease_time=600 new_dhcp_renewal_time=300 new_dhcp_rebinding_time=525 reason=BOUND protocol=dhcp
hook reasons seen: PREINIT CARRIER BOUND STOP STOPPED
FINDING NETIF-3 FIX the hook installs the table default (after 5.9 s): table 302: [default via 10.5.0.1 dev eth2 proto dhcp onlink]; main defaults: []; route get 203.0.113.9 from the lease address: 203.0.113.9 from 10.5.0.132 via 10.5.0.1 dev eth2 table 302
FINDING NETIF-3 FIX the guard with the hook's route: rc=0 outcome=committed; table 302 after the IfState apply: [default via 10.5.0.1 dev eth2 proto dhcp onlink]
FINDING NETIF-3 FIX CONTROL the DHCP server's link down (the gateway silent): rc=1 outcome=unverified
FINDING NETIF-3 FIX the client stopped: table 302: []
```

Meaning: the service alone makes a machine whose boot always ends `unverified` with a failed
`ifstate.service`: the manifest demands a `proto dhcp` default that nothing installs (table
302 does not even exist, and the policy rule points into it). `new_routers` IS in the hook
env even with `nogateway`. Fix: the hook does `ip route replace default via $new_routers dev
$interface table <policyTable> proto dhcp onlink` on BOUND/RENEW/REBIND/REBOOT and flushes it
on EXPIRE/NAK/RELEASE/STOP/NOCARRIER/STOPPED. HELD: guard commits, IfState leaves the route
(proto dhcp is ignored), it goes with the client. Control: gateway silent gives `unverified`.
Open: the "backup default in main behind the primary" half of `wan-routes` (metric 200) was
not prototyped; the hook runs inside dhcpcd's sandbox (needs CAP_NET_ADMIN: it has it).

## NETIF-8: VERIFIED-VM, fix HELD (NM connection settings)

Same three links on `nm` (NetworkManager 1.58.1 mode) and `ifs` (IfState mode, the control).
Rogue DHCP on `side` (declared `defaultRoute.ipv4 = false`): options 121, 249, 33, 26, 6.
Rogue RA on `ral` (`ra = true`, `defaultRoute.ipv6 = false`): prefix, route info /48, a more
specific /65 of the uplink's prefix, MTU 1280, hop limit 1, RDNSS.

```
CONTROL nm / ifs: the advertisement arrives on eth3: prefix=True route-info=True more-specific=True rdnss=True mtu=True
NM eth2 routes: 0.0.0.0/1 via 198.51.100.66 ; 128.0.0.0/1 via 198.51.100.66 ; 10.42.0.0/16 via 198.51.100.66 ; 192.168.1.1 via 198.51.100.66 ; 198.51.100.0/24 (all proto dhcp metric 100)
NM route get 8.8.8.8 / 200.1.1.1 / 203.0.113.9 / 10.42.0.9 / 192.168.1.1: all via 198.51.100.66 dev eth2
NM pings of the real gateway 192.168.1.1 that arrived on the ROGUE link: 3
NM eth2 link mtu: 1280          (option 26 = 576; NetworkManager applied it, floored at 1280)
NM DNS eth2: 198.51.100.66, default-route yes; query example.test: 198.51.100.66 -- link: eth2
NM eth3 v6 routes: 2001:db8:1::/65 via fe80::..:303 proto ra ; 2001:db8:f00d::/48 via fe80::..:303 proto ra ; 2001:db8:bad3::/64
NM route get 2001:db8:1::1 (the declared uplink gateway): via fe80::..:303 dev eth3 proto ra
NM eth3 v6 mtu / hop_limit: 1280 ; 64     NM DNS eth3: 2001:db8:3::66
NM v6 defaults: default via 2001:db8:1::1 dev eth1 (never-default held for the RA default)
IFSTATE(control): eth2 routes: 198.51.100.0/24 only; every route get via 192.168.1.1 dev eth1; mtu 1500; no DNS; eth3: prefix route only, mtu 1500, no DNS
```

Meaning: in a NetworkManager mode a rogue DHCP server on a no-default link takes ALL IPv4
traffic of the machine (two /1 routes beat `never-default`), the declared gateway's own /32,
private ranges, the machine's DNS, and shrinks the link MTU. A rogue RA takes a more-specific
part of a declared link's prefix, any route-info prefix, the IPv6 MTU and DNS. Only the RA
default router and the hop limit are refused. N46-N50 hold in IfState mode only.

Fix probe (nmcli on the live profiles, then `connection up`):
`ipv4.ignore-auto-routes yes`, `ipv4.ignore-auto-dns yes`, `802-3-ethernet.mtu 1500`,
`ipv6.ignore-auto-routes yes`, `ipv6.ignore-auto-dns yes`, `ipv6.never-default yes`, `ipv6.mtu 1500`:

```
FIX NM eth2 routes: 198.51.100.0/24 proto kernel only; every route get via 192.168.1.1 dev eth1; link mtu 1500; DNS eth2: none, default-route no
FIX NM eth3 v6 routes: (none besides the kernel's); route get 2001:db8:1::1: dev eth1; eth3 v6 mtu 1500; DNS eth3: none
FIX NM CONTROL the lease and the advertised prefix are still used: eth2=198.51.100.142/24 eth3=2001:db8:bad3:.../64 (two) uplink gateway answers=True
```

HELD, every item. Mapping for the renderer (`services/netif/networkmanager.nix`):
`ignore-auto-routes = !classlessRoutes` (v4; note it also drops the lease's router, so a link
that owns the DHCP default needs `ipv4.ignore-auto-routes no` + a route filter, or the
gateway declared: NOT probed on a default-owning DHCP link); `ignore-auto-dns = !dhcpDns`;
`ethernet.mtu` and `ipv6.mtu` always explicit; `ipv6.ignore-auto-routes yes` unless the link
owns the RA default. Side effects seen: `ipv6.ignore-auto-routes yes` also removed the
on-link prefix route `2001:db8:bad3::/64` (addresses stay); NM adds an RFC 7217 privacy-style
second address (`ipv6.addr-gen-mode`/`ip6-privacy` not set by netif, S5 says stable sources).
Not covered by any NM setting probed: undeclared links (dock, ad-hoc wired) take everything
by NM's default profile, by design (N12).
Run 2 repeated the acceptance (same routes, same DNS): not a timing artefact.
PREF64: NOT-RUN in effect. Two tries (a scapy RA with option 38; radvd 2.21 `nat64prefix
64:ff9b::/96`, which radvd accepted) and the control never showed the option in the victim's
capture (`pref64=False`), so "NM made no clat link, journal has 0 pref64 lines" proves nothing.
Cheapest probe: capture with `tcpdump -vv -X` on the sender first; NM 1.58 has `ipv6.clat`.
Also: radvd refused `AdvCurHopLimit 1` (`not within the defined bounds, ignoring`), so the
hop-limit attack did not run on either machine in this suite (netif-hostile H16d covers IfState).

## NETIF-10: VERIFIED-VM

`ifs`: `inner` eth5 static 10.9.0.2/24 (declared), `masked` eth4 DHCPv4 without default.

```
CONTROL before the lease: route get 10.9.0.200: dev eth5 src 10.9.0.2; ping=True; route get 10.77.1.1: via 192.168.1.1 dev eth1
/25 inside the declared 10.9.0.0/24: eth4 address 10.9.0.149/25; eth4 routes: 10.9.0.128/25 proto dhcp; route get 10.9.0.200: dev eth4 src 10.9.0.149; route get 10.9.0.20: dev eth5
the guard with that lease: rc=0 outcome=committed
a /8 mask: eth4 address 10.9.0.149/8; eth4 routes: 10.0.0.0/8 proto dhcp; route get 10.77.1.1: dev eth4 src 10.9.0.149; route get 10.9.0.200: dev eth5 (the declared /24 is more specific)
```

Meaning: the DHCP server of a no-default, no-classless-routes link takes half of a declared
link's subnet with a /25 lease, or all of 10/8 (pod CIDRs, fabric pools, anything the machine
reaches by its default) with a /8 lease. The guard commits.

Fix probes:
- FIX-A (declared prefixes in a table ahead of main): `route get 10.9.0.200: dev eth5 table 250; ping=True`. HELD as a mechanism, but covers only declared prefixes (not the /8 over the default route), and must be declared in IfState (an apply removed the hand-made rule: `rule: (none)`).
- FIX-B (facts): dhcpcd does not restore its subnet route when it is deleted (`right after []; 10 s later []`), only at renewal (`back after 92.2 s`); a deleted lease address is back in 5.4 s.
- FIX-C (`static subnet_mask=255.255.255.255` in dhcpcd.conf): NOT HELD. `eth4 address: 10.9.0.149/8; adding route to 10.0.0.0/8`. dhcpcd 10 ignores it for a DHCP lease. (The CONTROL line of FIX-C in the log is mislabelled: there was no /32 lease.)
- FIX-D (netif's dhcpcd hook, on BOUND/RENEW/REBIND/REBOOT: `ip route replace <server>/32 and <router>/32 dev $interface proto dhcp src $new_ip_address`, then `ip route del $new_network_number/$new_subnet_cidr dev $interface`): HELD (run 2).

```
FINDING NETIF-10 FIX-D the hook removes the subnet route, /8 server (lease after 7.0 s): eth4 address: 10.9.0.149/8; eth4 routes: 10.9.0.130 proto dhcp scope link src 10.9.0.149; route get 10.77.1.1: via 192.168.1.1 dev eth1; route get 10.9.0.200: dev eth5 src 10.9.0.2
FINDING NETIF-10 FIX-D CONTROL the DHCP server answers over the host route: ping 10.9.0.130 -I eth4=True
FINDING NETIF-10 FIX-D 75 s later (past one renewal of the 120 s lease): eth4 routes: 10.9.0.130 proto dhcp scope link ...; route get 10.77.1.1: via 192.168.1.1 dev eth1; unit: active
FINDING NETIF-10 FIX-D after an IfState apply: rc=0 eth4 routes: 10.9.0.130 proto dhcp scope link src 10.9.0.149
```

  Side effects and open points: the address keeps the server's prefix length (`/8`), only the
  route is gone, so source selection and the broadcast address still follow the mask; there is
  a window between dhcpcd adding the route and the hook removing it (not measured; ms); other
  hosts of the lease's subnet are then reached only by declared `routes` (that is the wanted
  policy: opt in with a new `dhcp.subnetRoute`/declared routes, like `classlessRoutes`); a
  link that owns the DHCP default keeps working because the router gets a /32 (this suite's
  link has `nogateway`; default-owning link NOT probed). Stronger variant not probed: refuse
  a lease whose prefix overlaps a declared static subnet of another link (assert at run time).

## NETIF-6: VERIFIED-VM

`modes.test_probeNetif6`: deck with `default.manager = "networkmanager"` and the same machine
with `default.manager = "ifstate"` render the SAME `system.preSwitchChecks.netif-mode` text
(`sameCheck = true`): it compares `/run/netif/mode` to the name `default` only.

VM (`nm`, booted in mode `default` = NetworkManager):

```
FINDING NETIF-6 booted: mode file=default NetworkManager=active ifstate=inactive
FINDING NETIF-6 switch to mode 'developer' with the SAME manager (NetworkManager): rc=1 said: netif: this machine is booted in mode 'default' and the new configuration is mode 'developer'. Modes change by reboot only ... Pre-switch check 'netif-mode' failed
FINDING NETIF-6 switch to mode 'default' with ANOTHER manager (IfState), live: rc=0 ... the following new units were started: netif-dhcpcd@eth2.service, netif-dns.service, netif-drift.timer, ...
FINDING NETIF-6 after it: mode file=default NetworkManager=inactive ifstate.service result=success guard=committed dhcpcd units=netif-dhcpcd@eth2.service active; addresses before eth1=[192.168.1.3/24] eth2=[198.51.100.142/24] after: the same; NM processes=0
FINDING NETIF-6 eth2 routes after the live manager change: 198.51.100.0/24 proto kernel scope link src 198.51.100.142 metric 100
```

Meaning: both halves are wrong. A harmless switch (same manager, other name) is refused; a
change of the manager under the same mode name (an inventory edit `default.manager`) switches
LIVE, rc=0: NetworkManager is stopped, IfState applies over the kernel state NM left (here it
survived: the static address is the same; NM's lease address `proto kernel` stayed on eth2
beside the new dhcpcd). N52 "one manager per boot" is not enforced. Fix (not prototyped, one
line): write `<name> <manager>` to `/run/netif/mode` and compare the MANAGER; allow a name
change with the same manager or refuse both.

## NETIF-7: READ-ONLY (eval), confirmed

`modes.test_probeNetif7`: server with `targetHost = true`, the deploy link `eth`
(`endpoint = true`, static 192.0.2.10/24, gateway) and `required = false`:
`clan.core.networking.targetHost = "root@192.0.2.10"`, no assertion fails, manifest
`addresses = [] gateways = [] defaults = [] leases = []`. Only the generic warning "the
lockout guard has nothing to test" (E8) fires. The option text says "A static default and
static addresses are always checked": false.

## X-3: READ-ONLY (eval), confirmed

`k3s.test_probeX3`: `firewall.trust = true` on kube member alpha's `wan` link (eno1, a Cilium
device: `devices = "fk-alpha-1 fk-alpha-2 fk-beta-1 fk-beta-2 clat0 eno1 wlp2s0"`). No
assertion of ours fails, no warning, no clan check. `trustedInterfaces = ["eno1" "lo"]`. The
rendered `nixos-fw` input chain starts with `iifname { "eno1", "lo" } accept comment
"trusted interfaces"`, ahead of every by-source row of the kube matrix. Opened to anyone on
that link: 6443, 10250, 4240, 2379/2380, 9443 (HAProxy/supervisor row), 179/BFD, sshd, every
host port. It also skips the reverse-path check (NixOS rpfilter accepts trusted interfaces first).

Inventory of `firewall.trust` uses (for part 2):
- Option: `services/netif/default.nix` link `firewall.trust` (659) and segment `firewall.trust` (1095); resolve 148-153; render 1379-1381, 1506; export `trusted` 1416, 1545, 1737; `netif-interface.nix:117`; `host.nix:618` (`links.<n>.trusted`); `tools.nix:178-209` (netif-status column); `lib/kube-cluster/network-facts.nix:93`.
- Suites that SET it: `services/netif/tests/vm/dhcp.nix:146` (router's LAN link; read at 575/584), `lib/gateway/tests/vm/dual-wan.nix:348`.
- Eval tests: `services/netif/tests/eval-tests.nix:302-303` (segment true, link false), 1661-1667, 1787, 1818. k3s/rke2 eval tests assert `trustedInterfaces == ["lo"]` (2115/2129, 2086/2101). routed-fabric eval 1934-1936.
- Docs/specs: `services/netif/README.md:36,40,92`; `documentation/docs/services/netif.md:29,35,64,105`; `documentation/docs/netif/index.md:107`; `documentation/docs/netif/plan.md:285`; `documentation/docs/netif/responsibility.md:4,17`; `documentation/docs/architecture/networking.md:20`, `network-diagrams.md:27`; `documentation/docs/decisions/index.md:707,864`; `specs/netif.md:474 (N19),699,707,863,1587,2606`; `SPEC.md:973,2109,2286,2483-2486,3446`.
- No consumer reads `trusted` for a decision (kube and fabric ignore it).

## New gaps met

- **NETIF-12 (new).** First boot / no last good: main commits and records a broken deploy link
  as good (table R5c: `rc=0 committed eth1=CHANGED`), same pooled-`any` cause as NETIF-1.
- **NETIF-13 (new).** `rollback-failed` (and `unverified`) never mark the bundle, so every
  restart of `ifstate.service` re-applies the bad network for one full timeout (NETIF-2 run:
  second start again `rollback-failed`). Any unit restart, `netif-drift`, or reboot repeats the outage.
- **NETIF-14 (new).** In NM mode `ipv4.never-default = yes` is the only route control netif
  renders; two /1 classless routes defeat it (NETIF-8). Also NM applies DHCP option 26 to the
  LINK MTU (1500 -> 1280).
- **NETIF-15 (new).** After a live manager flip (NETIF-6) NM's kernel leftovers stay: the old
  lease address `proto kernel` on eth2 beside the new dhcpcd.
- **Probe-method note.** `machine.succeed("a; b; true")` fails in this driver when `a` fails
  (the driver runs with `set -e`): use `execute` for cleanup lines.
- `systemctl list-timers` shows `netif-drift.timer` exists; it did not re-prove or apply after
  `undecided` within 30 s (NETIF-11). Its period was not read.

## Open questions for the owner

1. NETIF-1 rule set: accept `hybrid + unchanged-bundle rule`? It refuses a good change during
   a deploy-side outage (R6c `undecided`). Alternative for R6c: commit when the ONLY failing
   obligations are deploy-link paths that were down before AND the bundle does not change that
   link's rendered config (per-link config hash in the manifest). Not prototyped.
2. Which links are "deploy": `targetHost`/`endpoint` link by default, plus a per-link guard
   role (`guard = "required" | "judged" | "exempt"`) replacing `required`? NETIF-7 shows the
   deploy link can be exempted today; an assertion "deploy link is never exempt" is one line.
3. After SIGKILL/power loss: recover by rolling back first, or by re-proving the pending bundle?
4. NM mode: is the target "same policy as IfState mode" (then render the seven settings), or
   is a NetworkManager mode declared a trusted-network mode in the spec?
5. X-3: delete `firewall.trust`, or assert it off on kube/fabric members and Cilium devices?
   Users today: two suites (`netif-dhcp` router LAN, `gateway-dual-wan`).
