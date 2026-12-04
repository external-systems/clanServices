# Run K (round 2): FRR restart, start limit, link flap, 8 flows

- Branch `probes-2026-11-30-k` (from `probes-2026-11-30-de`). Suite
  `probe-paths-k`: the two-site fixture of runs D and E (spines `home`,
  `hrobot`; leaves h1, h2, c1, dual, dual2). FRR 10, kernel 6.18.59.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed in K5 (453 s), probe defect | a hard `wait_until_succeeds` after the flap timed out. K10 and the K5 baseline ran. Raw: `run-k-1.txt` |
| 2 | failed in K8 (576 s), probe defect | the spine's FRR hit the systemd start limit during my 4 restarts (the gap itself), so `vtysh` failed in the next variant; the route poll lacked `seq` in its PATH. K5b, K8b and K8 "today" ran. Raw: `run-k-2.txt` |
| 3 | **passed** (773 s) | K5c (link-local modes, a link watcher), K8 runtime C-bit and BFD variants. Raw: `run-k-3.txt` |
| 5 | **passed** (323 s) | K8: 8 admin-down restarts with h2's route and all journals watched. Raw: `run-k-5.txt`; probe code `run-k.patch` |
| 4 | **passed** (351 s) | K8 with BFD admin down before the restart (6), the F bit, the watcher with re-flaps after its debounce. Raw: `run-k-4.txt` |

### Probe 10 leftover: 8 parallel flows, retransmits (VERIFIED-VM): not a fabric fault

| Path, iperf3 8 s | 1 flow: Gbit/s, retransmits | 8 flows: Gbit/s, retransmits |
|---|---|---|
| fabric dual -> dual2 (two spines) | 0.53, 487 | 0.54, 5322 |
| underlay dual -> dual2 (no fabric) | 1.07, 1481 | 1.12, **8556** |
| fabric h1 -> h2 (one spine) | 0.57, 337 | 0.53, 5309 |
| underlay h1 -> h2 | 1.10, 918 | 1.19, 3139 |

- The plain underlay retransmits as much or more than the fabric: the
  retransmits come from TCP in the VMs (virtio, fq_codel), not the fabric.
  No drops on any link or qdisc.
- 8 flows dual -> dual2: all 346824 packets on `home`, 0 on `hrobot`. dual
  and dual2 are site `home`: the same-site spine is preferred (DP-F14), so
  no ECMP split between sites. By design.

### Probe 5 leftover: IPv6 session after a fabric link flap (VERIFIED-VM): cause proven

- `ip link set <fabric link> down; up` on h1 (default sysctls): the IPv6
  global /127 **and** the IPv6 link-local are gone; IPv4 stays. The IPv6
  session stays `Active` (`last reset: Interface down`), 90 s later still.
  FRR logs `Interface ... does not v6 LL address associated it, waiting until
  one is created for it`.
- `keep_addr_on_down = 1`: the global /127 stays, the link-local still goes.
  The session loops on `NOTIFICATION 5/0 (Neighbor Events Error)` (38 in
  60 s); `clear bgp ipv6 *` does not help.
- An IfState restart puts both addresses back; all sessions up after **2.1 s**
  (6.2 s on the second try). So the fix is "reapply the link's addresses
  when it comes up", not a sysctl. Run 3 tests a link watcher and kernel
  link-local generation.

### Probe 8 leftover: the systemd start limit (VERIFIED-VM): fix HELD

- frr.service today: `StartLimitBurst=3`, `StartLimitIntervalSec=3min`,
  `Restart=always`, `RestartSec=5s`.
- 6 restarts 3 s apart: **3 failed**, FRR left `failed` (down) until
  `reset-failed`.
- With `StartLimitIntervalSec=0` (drop-in): 12 restarts 3 s apart, **0
  failed**, FRR active, all sessions up 8.3 s after the last.

### Probe 8: why a full restart of a spine loses ~12 s (VERIFIED-VM)

- Today, again: 608 and 612 of 1250 pings lost (12.16 s, 12.24 s).
- h1's journal: `NOTIFICATION(Hard Reset): sent ... 6/10 (Cease/BFD Down)`
  and `ADJCHANGE ... Down BFD down initiated`: the LEAF tears the session
  down when the spine's bfdd stops, so graceful restart never applies.
- GR is negotiated (h1 about home: `Graceful Restart Capability: advertised
  and received`, restart time 60, N bit true, `IPv4 Unicast (not
  preserved)`, F bit false).
- FRR source (`bgpd/bgp_bfd.c`, `bfd_session_status_update`): a BFD
  Up -> Down is ignored only when the peer is in NSF mode, the local
  `check-control-plane-failure` is set, AND the remote C-bit is clear.
  `check-control-plane-failure` also makes a node SEND C-bit = 1. We set it
  on both ends, so the condition never holds. An Up -> Admin Down is always
  ignored.

### Probe 5 leftover (runs 3, 4): the link-flap fix (VERIFIED-VM): fix HELD

- Kernel link-local generation does not help: `addr_gen_mode` 2 (random)
  or 3 (stable privacy) with `keep_addr_on_down = 1`: the WireGuard link
  gets no link-local, the IPv6 session stays `Idle`. Restored by an IfState
  restart in 6.2 s each time.
- A link watcher (`ip -o monitor link`; on a fabric link coming up,
  `systemctl restart ifstate.service`, debounced 10 s): the IPv6 /127 and the
  link-local are back, IPv6 `Established` **5.3 s, 5.3 s, 5.4 s** after three
  flaps 15 s apart (run 4). Run 3's second flap fell inside the debounce
  (not a result).
- Design input: the network owner (netif) reapplies a fabric link's
  addresses when the link comes up, not a sysctl. The watcher should
  reapply that link only, and key its debounce on its own reapply.

### Probe 8 (runs 3, 4): variants of a full FRR restart on the spine

Lost pings (20 ms apart) per restart, h1 -> h2 through `home`:

| Variant | Lost per restart |
|---|---|
| today (run 3, run 4) | 615, 611; 608, 0 |
| C-bit check off on the spine only, at run time | 0, 611, 612 |
| C-bit check off everywhere, at run time | 0, 291 |
| N-bit on, no hard admin reset, C-bit check on | 613, 0 |
| BFD off on every session (diagnostic) | (probe error), 0, 241 |
| **BFD admin down on the spine, then restart** (run 4) | **0, 279, 0, 0, 0, 0** |

- Run-time vtysh variants race with the restart itself; only the
  admin-down pre-step is deterministic by FRR's code (an Up -> Admin Down
  is always ignored). With it, the leaf logs `Down NSF peer closed the
  session` (graceful restart) every time and never `Cease/BFD Down`.
- After a restart, home advertises `IPv4 Unicast (preserved)`, R bit and
  F bit true (zebra `-r -K120` and `preserve-fw-state` work).
- Residual: 1 of 6 admin-down restarts lost 5.58 s while neither h1's nor
  home's route to the target changed. Without BFD at all, one restart lost
  4.82 s too: a second cause outside BFD. Run 5 watches h2's side.

### Probe 8 (run 5): verdict

- BFD admin down on the spine, then restart: lost 0, 0, 0, 0, 0, **275**, 0, 0
  (run 5) and 0, 279, 0, 0, 0, 0 (run 4): **12 of 14 hitless**.
- In both lossy restarts no machine's route to the target changed (h1, home,
  h2 polled every 0.2 s), both leaves took graceful restart (`Down NSF peer
  closed the session`, then `Up`), and no hard reset was sent. The ~5.5 s
  residual is outside routing and outside BFD; cause not isolated.
- **Fix HELD (mostly)**: an `ExecStop` pre-step on frr.service that puts the
  BFD profiles admin down before the daemons stop (peers ignore Admin Down,
  graceful restart keeps the routes), plus `StartLimitIntervalSec=0`. A
  full restart of a spine is still not guaranteed hitless (stated residual:
  about 1 in 7, ~5.5 s). A deploy never restarts FRR (it reloads).
