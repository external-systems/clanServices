# Run X (2026-12-03): `maximum-prefix` on edge sessions, a guard for container networks

Probe round before part 2 (owner, 2026-12-03, plan decision P3).
Suite `probe-edge-hosts` (one border, three host backends, a provider
router), branch `probes-2026-12-03-x` (from `probes-2026-12-03-v`).
One boot on euc-hel-0, passed (545 s). Raw lines: `run-x-1.txt`.
Prototype: `run-x.patch`. FRR 10.7.1, no `timers delayopen`.

## H10: `maximum-prefix` in the border's VRF (R5-12, DP-F29)

The border's VRF instance gets `neighbor <h3> maximum-prefix 1 restart 1`.
An honest backend announces one entry address.

| Step | Result |
|---|---|
| With the limit, honest h3 | 3 sessions up; 3 ECMP paths for the entry |
| h3 announces 3 more entry addresses | h3's session is torn down; the border keeps 2 paths; h1's and h2's sessions do not reset (uptime 8 min); **0 failed of 128 requests** |
| h3 removes them; 75 s later | h3's session is back by itself (`restart 1`); 3 paths; all three hosts serve |
| bgpd aborts on any machine | 0 |

Verdict: **holds.** `maximum-prefix <entries of the backend> restart 1`
per edge session, in the VRF instance. A flooding backend costs only
itself.

## H11: container networks made by hand (`specs/host-services.md` §7.2, §7.3)

A prototype guard (`lib/gateway/tests/vm/probe-cnet-guard.py`, Python
standard library only): it lists the subnets of every Docker network
(`docker network inspect`) and every Podman network
(`podman network ls --format json`) and exits 1 when one overlaps a
given range.

| Step | Result |
|---|---|
| Baseline | exit 0. Docker `bridge` 172.17.0.0/16, Podman `podman` 10.88.0.0/16 |
| `docker network create --subnet 10.42.7.0/24` (a pod block) | accepted by Docker. The host's route to 10.42.7.9 now points at the new bridge: the damage of run S C3 |
| The guard | **exit 1**, names the network |
| `docker network rm`, the guard | exit 0 |
| `podman network create --subnet 198.18.5.0/24` (the fabric pool) | accepted by Podman |
| The guard, no container started yet | **exit 1**, names the network. The route appears only when a container starts, so the guard is ahead of the damage for Podman |
| `docker events --filter type=network` as a trigger | printed nothing in this run: **not proven.** Use a timer |

Verdict: **holds** as detection. Design for part 2: one unit per
machine with Docker or Podman, on a timer (30 s), with the ranges of
the evaluation check; on an overlap it fails and logs the network's
name. It does not delete the network. Podman's default 10.88.0.0/16
lies inside the cluster's native-routing range (run V4): on a real
node the baseline would already fail until the range is set, which is
the evaluation rule of §7.3.

## Not run, on purpose

- A holder's FRR restart (round 4, E10: 4 to 5 of about 180 requests
  lost). With one border and a `routed` entry the border is the only
  way in; it stays the stated limit of `specs/edge-ecmp.md` §7. A
  `floating` entry moves before its holder stops (the decider).
- Two monitoring servers, the netif manager check (DP-N9), a builder
  bound per instance: no unknown mechanism; proven in part 2's run.
