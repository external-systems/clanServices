# Run P (round 2): the floating VIP's first move (probe 18)

- Branch `probes-2026-11-30-p` (from `probes-2026-11-30-f`). Suite
  `probe-ingress-rke2`; F16, F17 and F19 removed, new phase `probe P18`.
  Each "first move" uses a FRESH floating VIP (`fd20:db8:1::151` to `::154`,
  pool `floaty`), so it really is the first packet for that VIP on alpha.
  Captures on alpha's eth1 and for RSTs and ICMPv6 unreachables.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (471 s) | raw: `run-p-1.txt`; probe code `run-p.patch` |

### Probe 18 verdict: the first-move refusal does NOT reproduce (VERIFIED-VM)

| VIP | alpha's devices | First move to alpha: curl per try | First answer |
|---|---|---|---|
| ::151 | eth1, eth2, fabric link, loopback | [0] | 0.0 s |
| ::152 | the same | [0] | 0.0 s |
| ::153 | the same, after the agent restart | [0] | 0.0 s |
| ::154 | the same | [0] | 0.1 s |

- Each first SYN on alpha's eth1 is answered by the VIP at once; no RST and
  no unreachable for the VIP. Moves to beta and back answer at once.
- alpha's Cilium devices include **eth1 from the start** in this run; round
  1's hypothesis ("eth1 is not a device on alpha") is not confirmed.
- The LB map holds the VIP with backends on both nodes before the move
  (`Local, two-scopes`); alpha's route lookup for the VIP is
  `Network is unreachable` (the VIP is served by eBPF only, as designed).
- Round 1's refusal (2 of 2) came right after F17's DaemonSet re-rollout:
  the backend on alpha had just been replaced. An ETP Local front with a
  local backend that just changed refuses (Cilium answers a front without
  a backend with a reset). That is probe 2's class (a front without its
  local backend for some seconds), probed in run J2.
- DP-K19 floating clause: holds for a manual move; the first-move gap is
  withdrawn as a separate gap and folded into probe 2.
