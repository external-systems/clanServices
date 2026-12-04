# Run R: bgpd aborts when a peer comes back (round 5, 2026-12-01)

Found by run G (probe G3): after a backend was cut off for 14 s and came
back, bgpd aborted on both ends of a fabric session.

    bgpd/bgp_fsm.c:541: bgp_connect_timer(): assertion (!connection->t_read) failed
    in thread (bgp_connect_timer) scheduled from bgpd/bgp_fsm.c:396 bgp_timer_set()

The abort is known (`documentation/docs/reference/upstream-facts.md`,
FRR 10.7.1: ConnectRetry expires while DelayOpen runs). The repo's guard
is `timers connect 10` beside `timers delayopen 5`
(`lib/kube-cluster/frr.nix`), "a claim from the timer arithmetic and one
full run without the assertion, not a proof".

## 1. How often it already happened

Every VM log still on disk (39 logs, rounds 2 to 5, all with the
guard):

| Log | Aborts |
|---|---|
| `probes-2026-11-30-c` `router-kube` | 1 (after a fabric link was set up again) |
| `probes-2026-11-30-j` `rke2-hostile` | 4 (two machines, twice; after nftables was restarted) |
| `probes-2026-11-30-z` `k3s-data-plane` | 1 (after a reboot of a peer) |
| `probes-2026-12-01-g` `k3s-data-plane` run 3 | 2 (both ends, after the 14 s cut) |

Each time the line `[FSM] Ignoring event BGP_Start in state Connect`
came first, about 3 s earlier. No earlier round noticed: watchfrr
starts bgpd again and the suites passed.

Why the guard does not hold: it covers the first connect only. After an
outage the TCP connection can open late in the ConnectRetry period (more
than 5 s after the timer was armed). DelayOpen (5 s) then still runs
when ConnectRetry fires.

## 2. The repro (suite `probe-bgp-return`)

Branch `probes-2026-12-01-g`, `lib/gateway/tests/vm/probe-bgp-return.nix`.
Three pairs of plain NixOS machines, six eBGP sessions per pair, the
fabric's neighbour lines (BFD profile `site`, `check-control-plane-failure`,
`timers 3 9`, graceful restart). One end of every pair drops everything
on its link for 11 to 25 s, 13 times. Raw lines: `run-r-1.txt`.

| Pair | Neighbour timers | bgpd aborts in 13 cuts | Seconds until all 6 sessions are back |
|---|---|---|---|
| A | `timers connect 10`, `timers delayopen 5` (what the repo renders) | **9** (cuts of 11, 13, 12, 14 and 25 s; both ends in four of the five) | 6.6 to 9.8 without an abort; 16 to 32 with one; not within 40 s twice |
| B | `timers connect 10`, no DelayOpen | **0** | 1.3 to 3.6 |
| C | `timers connect 5`, no DelayOpen | **0** | 1.3 to 1.5 |

After the 13th cut pair A did not get its six sessions back within
120 s: bgpd aborted again while reconnecting (`BGP OPEN receipt failed`,
then the assertion). The suite stopped there by its own wait; cut 14 did
not run. That is a result, not a probe defect.

## 3. Verdict

- The guard (`connect 10` beside `delayopen 5`): **REFUTED**.
- Without DelayOpen: **fix held**, 0 aborts in 13 cuts in two variants,
  and the sessions come back five times sooner.
- What an abort costs in the real design: every BGP session of the
  machine resets (fabric, the local Cilium session, edge sessions).
  Graceful restart keeps the routes for a bgpd that comes back in time
  (`k3s-frr-failure`); a second abort during the reconnect was seen
  here.

## 4. For part 2

1. Delete `timers delayopen` from every neighbour
   (`lib/kube-cluster/frr.nix`, three places; the eval tests that pin
   it). Keep `timers connect` at 10 or lower it to 5.
2. Keep this suite's loop as a phase of `routed-fabric` or
   `hostile-fabric`: "a peer is cut off and comes back N times: 0
   aborts".
3. Every suite should fail on an FRR abort: grep the journals for
   `assertion` and `terminated abnormally` at the end
   (`tests/suite-lib.nix`). Eight aborts passed unseen.
4. Not found in FRR's tracker (searched 2026-12-01): worth an upstream
   report with the backtrace of `run-g-4-bgpd-abort.txt`.

## 5. Upstream report (round 6)

A draft, not filed (the owner files it):
`specs/upstream-reports/frr-bgpd-delayopen-abort.md`. It holds the
repro, RFC 4271 §8.2.2, the code path in `bgp_fsm.c` at `frr-10.7.1`,
and what `master` still has (searched 2026-12-02).
