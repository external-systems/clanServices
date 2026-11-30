# Run K (round 2): FRR restart, start limit, link flap, 8 flows

- Branch `probes-2026-11-30-k` (from `probes-2026-11-30-de`). Suite
  `probe-paths-k`: the two-site fixture of runs D and E (spines `home`,
  `hrobot`; leaves h1, h2, c1, dual, dual2). FRR 10, kernel 6.18.59.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed in K5 (453 s), probe defect | a hard `wait_until_succeeds` after the flap timed out. K10 and the K5 baseline ran. Raw: `run-k-1.txt` |
| 2 | failed in K8 (576 s), probe defect | the spine's FRR hit the systemd start limit during my 4 restarts (the gap itself), so `vtysh` failed in the next variant; the route poll lacked `seq` in its PATH. K5b, K8b and K8 "today" ran. Raw: `run-k-2.txt` |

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
