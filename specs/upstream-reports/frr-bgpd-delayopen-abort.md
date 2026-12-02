DRAFT. Not filed. The owner files it.

# bgpd: assertion (!connection->t_read) in bgp_connect_timer when ConnectRetry expires while DelayOpen runs (10.7.1)

Written 2026-12-02 (round 6, W5) in the form of FRR's issue template
(`.github/ISSUE_TEMPLATE/bug_report.yml`: Description, Version, How to
reproduce, Expected behavior, Actual behavior, Additional context,
Checklist). Evidence in this repo: `specs/evidence/2026-12-01/run-r.md`,
`run-r-1.txt`, `run-g-4-bgpd-abort.txt`. Every address below is from a
private or documentation range of the test VMs.

## Description

bgpd aborts on an eBGP neighbour that has `timers delayopen` when its
link comes back after an outage of 11 to 25 seconds. The outgoing TCP
connection completes late in the ConnectRetry period. bgpd turns reads
on and starts DelayOpen, but ConnectRetry keeps running and expires
first. `bgp_connect_timer()` then asserts that no read event is armed.
watchfrr restarts bgpd, so every session of the router resets. With
graceful restart a second abort during the reconnect was also seen.

## Version

From the test log (`run-r-1.txt`, one line per router; the full
`show version` output was not captured):

```
FRRouting 10.7.1 (a1) on Linux(6.18.59).
```

- FRR 10.7.1 from nixpkgs (store path `frr-10.7.1`), NixOS (nixpkgs
  revision `31ecbaca1b`), x86_64, glibc 2.44.
- Daemons: bgpd, bfdd, zebra, staticd, watchfrr. `frr defaults
  datacenter`.

Before filing: boot the probe once more and paste the full `vtysh -c
'show version'` (it lists the configure options).

## How to reproduce

Two routers, directly connected, six eBGP sessions between them (six
/31 links on one interface). Router `a` (side 0), AS 65011:

```
frr defaults datacenter
bfd
 profile site
 !
!
router bgp 65011
 bgp router-id 192.168.1.11
 bgp graceful-restart
 bgp graceful-restart preserve-fw-state
 bgp graceful-restart restart-time 60
 bgp graceful-restart stalepath-time 60
 bgp graceful-restart select-defer-time 0
 no bgp default ipv4-unicast
 no bgp ebgp-requires-policy
 neighbor 10.9.11.1 remote-as 65012
 neighbor 10.9.11.1 bfd
 neighbor 10.9.11.1 bfd profile site
 neighbor 10.9.11.1 bfd check-control-plane-failure
 neighbor 10.9.11.1 timers 3 9
 neighbor 10.9.11.1 timers connect 10
 neighbor 10.9.11.1 timers delayopen 5
 ! ... the same for 10.9.12.1 to 10.9.16.1
 address-family ipv4 unicast
  network 192.168.1.11/32
  neighbor 10.9.11.1 activate
  ! ... the same for the other five
 exit-address-family
```

Router `b` is the mirror (AS 65012, peers `10.9.1k.0`).

Steps:

1. Wait until all six sessions are Established.
2. On `b`, drop every packet on the link, both directions:
   ```
   table inet dead {
     chain pre  { type filter hook prerouting  priority -500; policy accept; iifname "eth1" counter drop }
     chain post { type filter hook postrouting priority  500; policy accept; oifname "eth1" counter drop }
   }
   ```
3. Wait 11 to 25 seconds (BFD and the hold timer take the sessions
   down; bgpd starts connecting again into the dead link).
4. Delete the table. Watch `journalctl -u frr`.

How often: **9 aborts in 13 cuts** (cuts of 11, 12, 13, 14 and 25 s;
both routers aborted in four of the five cycles). The same machines
without `timers delayopen` (pair B: `timers connect 10`; pair C:
`timers connect 5`): **0 aborts in 13 cuts** each, sessions back in
1.3 to 3.6 s.

Not tested: the same without BFD, or without graceful restart. The
analysis below does not depend on either.

The repro is a NixOS VM test in this repo:
`lib/gateway/tests/vm/probe-bgp-return.nix` on branch
`probes-2026-12-01-g`.

## Expected behavior

RFC 4271, section 8.2.2, Connect state. On TCP success with DelayOpen
(quoted from https://www.rfc-editor.org/rfc/rfc4271):

```
      If the TCP connection succeeds (Event 16 or Event 17), the local
      system checks the DelayOpen attribute prior to processing.  If the
      DelayOpen attribute is set to TRUE, the local system:

        - stops the ConnectRetryTimer (if running) and sets the
          ConnectRetryTimer to zero,

        - sets the DelayOpenTimer to the initial value, and

        - stays in the Connect state.
```

And if ConnectRetry does expire in Connect:

```
      In response to the ConnectRetryTimer_Expires event (Event 9), the
      local system:

        - drops the TCP connection,

        - restarts the ConnectRetryTimer,

        - stops the DelayOpenTimer and resets the timer to zero,

        - initiates a TCP connection to the other BGP peer,

        - continues to listen for a connection that may be initiated by
          the remote BGP peer, and

        - stays in the Connect state.
```

Either way: no abort. The session comes up when DelayOpen ends.

## Actual behavior

About 3 s before the abort bgpd logs (`run-g-4-bgpd-abort.txt`, a
second machine of the same fleet, same config shape):

```
bgpd[654]: [VZAKA-JDPA8][EC 33554466] 198.19.50.68(Outgoing) [FSM] Ignoring event BGP_Start in state Connect, prior events BGP_Start, BGP_Start, fd 30
bgpd[654]: [VZAKA-JDPA8][EC 33554466] fd9e:5d2f:8c4c:1:d9ac:38a:a03f:68ea(Outgoing) [FSM] Ignoring event BGP_Start in state Connect, prior events TCP_connection_open_w_delay, BGP_Start, fd 31
```

Then:

```
bgpd[654]: bgpd/bgp_fsm.c:541: bgp_connect_timer(): assertion (!connection->t_read) failed
BGP[654]: Received signal 6 at 1796168136 (si_addr 0x3e70000028e, PC 0x7c0310c5c8ac); aborting...
BGP[654]: zlog_signal+0xf0                   7c03113aabe0     7ffc1b8ab880 .../frr-10.7.1/lib/libfrr.so.0 (mapped at 0x7c03112cd000)
BGP[654]: core_handler+0xe6                  7c03113f5b66     7ffc1b8ab9b0 .../frr-10.7.1/lib/libfrr.so.0 (mapped at 0x7c03112cd000)
BGP[654]: ?                                  7c0310bfd9f0     7ffc1b8abb00 .../glibc-2.44-57/lib/libc.so.6 (mapped at 0x7c0310bbb000)
BGP[654]:     ---- signal ----
BGP[654]: __pthread_kill_implementation+0x11c     7c0310c5c8ac     7ffc1b8ac800 .../glibc-2.44-57/lib/libc.so.6
BGP[654]: gsignal+0x1e                       7c0310bfd8be     7ffc1b8ac840 .../glibc-2.44-57/lib/libc.so.6
BGP[654]: abort+0x26                         7c0310be443f     7ffc1b8ac860 .../glibc-2.44-57/lib/libc.so.6
BGP[654]: _zlog_assert_failed+0xe9           7c031142d849     7ffc1b8ac920 .../frr-10.7.1/lib/libfrr.so.0
BGP[654]: bgp_connect_timer+0x110            5c4e75d266d0     7ffc1b8aca10 .../frr-10.7.1/libexec/frr/bgpd
BGP[654]: event_call+0x9d                    7c031140c3bd     7ffc1b8aca40 .../frr-10.7.1/lib/libfrr.so.0
BGP[654]: frr_run+0xb4                       7c03113a0224     7ffc1b8acb60 .../frr-10.7.1/lib/libfrr.so.0
BGP[654]: main+0x3e3                         5c4e75cc9f73     7ffc1b8acc80 .../frr-10.7.1/libexec/frr/bgpd
BGP[654]: __libc_start_call_main+0x81        7c0310be6391     7ffc1b8acd10 .../glibc-2.44-57/lib/libc.so.6
BGP[654]: __libc_start_main+0x88             7c0310be64a8     7ffc1b8acdc0 .../glibc-2.44-57/lib/libc.so.6
BGP[654]: _start+0x25                        5c4e75ccca65     7ffc1b8ace20 .../frr-10.7.1/libexec/frr/bgpd
BGP[654]: in thread (bgp_connect_timer) scheduled from bgpd/bgp_fsm.c:396 bgp_timer_set()
systemd-coredump[6791]: Process 654 (bgpd) of user 999 dumped core.
```

(`...` shortens the Nix store paths.)

## Additional context: analysis

Our reading of `bgpd/bgp_fsm.c` at tag `frr-10.7.1`. Not confirmed by a
debugger or by FRR developers.

1. Entering Connect, `bgp_timer_set()` arms ConnectRetry. With DelayOpen
   configured it arms it for `v_delayopen + v_connect` (here 5 + 10 =
   15 s), line 396:
   ```c
   case Connect:
       ...
       if (CHECK_FLAG(peer->flags, PEER_FLAG_TIMER_DELAYOPEN))
           BGP_TIMER_ON(connection->t_connect, bgp_connect_timer,
                        (peer->v_delayopen + peer->v_connect));
   ```
   The "scheduled from bgpd/bgp_fsm.c:396" line of the abort is this
   call.
2. The outgoing connect is non-blocking. During the outage the SYN is
   retransmitted; when the link returns the connect completes, here
   more than 10 s after step 1. `bgp_connect_check()` raises
   `TCP_connection_open_w_delay`.
3. The FSM table maps it in Connect to
   `bgp_connect_success_w_delayopen()`, next state Connect. That
   function calls `bgp_reads_on(connection)` (arms `t_read`) and starts
   `t_delayopen` for `v_delayopen` (5 s). It does **not** stop
   `t_connect`. RFC 4271 says to stop ConnectRetry here (quoted above).
4. The state stays Connect, so `t_connect` keeps its first deadline
   (15 s after step 1). If the connect completed more than
   `v_connect` (10 s) after step 1, ConnectRetry expires before
   DelayOpen does.
5. `bgp_connect_timer()` cancels `t_delayopen` and then runs
   `assert(!connection->t_read)` (line 541). `t_read` is armed from
   step 3: abort.

This matches what we measured: aborts only with DelayOpen, only after
outages longer than ConnectRetry (11 to 25 s), and never in the first
connect after boot. Raising `timers connect` above the outage does not
help: the connect can complete at any point of the period.

## Is it fixed?

Checked on 2026-12-02:

- `frr-10.7.1` is the newest release tag (`frr-10.8.0-dev` is the next).
- On `master`, `bgp_connect_timer()` still has
  `assert(!connection->t_read)`, and
  `bgp_connect_success_w_delayopen()` still does not cancel
  `t_connect`. The Connect case of `bgp_timer_set()` is unchanged.
- Related, not this bug:
  - commit [`180e7b0abf`](https://github.com/FRRouting/frr/commit/180e7b0abf)
    (2026-10-01, "Respect the delay open value if sent when connection
    succeeds"): `bgp_start()` now raises `TCP_connection_open_w_delay`
    also when `connect()` succeeds at once. That sends one more path
    into `bgp_connect_success_w_delayopen()`, so it may make this abort
    more likely, not less.
  - commit [`42f062e348`](https://github.com/FRRouting/frr/commit/42f062e348)
    (2026-11-03): no ConnectRetry backoff with `frr defaults
    datacenter`. Does not touch the assertion.
  - issue [#23631](https://github.com/FRRouting/frr/issues/23631)
    (open): a peer FIN during DelayOpen takes Connect to Idle instead
    of Active. Same corner of the FSM, other symptom. Its PR
    [#23661](https://github.com/FRRouting/frr/pull/23661) was closed
    without a merge; it changed the Active timer to add only the rest
    of DelayOpen.
  - issue [#20238](https://github.com/FRRouting/frr/issues/20238)
    (closed): `assertion (!connection->t_write) failed in bgp_start()`.
    Another assertion, a race with `event_cancel_async`.
- Searches for `bgp_connect_timer`, `t_read` and `delayopen` in FRR's
  issues and PRs found no report of this assertion.

## Workaround

Remove `timers delayopen`. 0 aborts in 13 cuts; the sessions come back
in 1.3 to 3.6 s (with DelayOpen: 6.6 to 9.8 s without an abort).

## Idea for a fix

Follow RFC 4271: in `bgp_connect_success_w_delayopen()`, stop
ConnectRetry (`event_cancel(&connection->t_connect)`) when DelayOpen
starts. A softer variant: in `bgp_connect_timer()`, treat an armed
`t_read` as event 9 (drop the connection and reconnect) instead of
asserting. The owner writes the PR.

## Checklist (for the owner)

- [ ] Searched the open issues for this bug (done 2026-12-02; repeat
      before filing).
- [ ] No sensitive information: the addresses are test ranges; the
      store paths name no machine.
