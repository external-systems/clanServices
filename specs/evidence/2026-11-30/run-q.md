# Run Q (round 3): floating-ip (T24, DP-K22, probes Q1 to Q4)

- Branch `probes-2026-11-30-q` (from `probes-2026-11-30-l`). Prototype
  code in `services/floating-ip/floating_ip/`:
  - `providers.py`: the provider programs `hcloud` and `hrobot`
    (contract of `specs/floating-ip.md` §5), Python standard library only;
  - `mock_api.py`: a mock of the Hetzner Cloud floating IP API and the
    Robot failover API; a move runs a route hook (the provider's routing);
  - `decider.py`: the decider (§4): Lease lock, health, self-fencing,
    fail static, backoff;
  - `contract_test.py`: the provider contract test.
- VM suite: `k3s-data-plane` with phase `probe Q` (the router runs the
  mock; alpha and beta run the decider).

## Q4: provider API facts, from the official documentation (VERIFIED-DOC)

Hetzner Cloud (OpenAPI `https://docs.hetzner.cloud/cloud.spec.json`,
base `https://api.hetzner.cloud/v1`):

| Fact | Value |
|---|---|
| Read the holder | `GET /floating_ips/{id}`: `server` is an id or `null`; `ip` is an IPv4 address or an IPv6 `/64` |
| Move | `POST /floating_ips/{id}/actions/assign` `{"server": <id>}` → `201` with an action |
| Wait | `GET /floating_ips/actions/{id}` (or `/actions/{id}`) until `status` is `success` or `error`. The official CLI waits with `GET /actions?id=<id>` |
| Errors | `{"error": {"code", "message", "details"}}`; `422 floating_ip_assigned`; `401 unauthorized`; `409 conflict`; `429` rate limit |
| Auth | `Authorization: Bearer <token>` |
| Rate limit | 3600 requests per hour per project, refilled 1 per second; `RateLimit-Limit`, `-Remaining`, `-Reset` |
| Where it may go | "Floating IPs can be used globally": any server, any location (best routing in its home location) |
| The server's own id | the metadata service gives `instance-id` (`/hetzner/v1/metadata`): a candidate can learn its target without account data in the repo |

Hetzner Robot web service (`https://robot.hetzner.com/doc/webservice/en.html`,
base `https://robot-ws.your-server.de`):

| Fact | Value |
|---|---|
| Read the holder | `GET /failover/{ip}`: `active_server_ip` |
| Move | `POST /failover/{ip}`, form `active_server_ip=<main IP of the server>`; for an IPv6 subnet the server's main IPv6 subnet address |
| Errors | `{"error": {"status", "code", "message"}}`; `409 FAILOVER_ALREADY_ROUTED`, `409 FAILOVER_LOCKED`, `404 FAILOVER_NEW_SERVER_NOT_FOUND`, `500 FAILOVER_FAILED` |
| Auth | HTTP basic auth, a web service user; 3 failed logins block the source IP for 10 minutes |
| Rate limit | `GET /failover/{ip}`: **100 per hour**; `POST`: **50 per hour**; `403 RATE_LIMIT_EXCEEDED` |
| Setup | "the failover IP must be configured (not ordered) on all servers it can be switched to" |
| Where it may go | not stated in the API documentation |

Design consequences:

- **Robot's limits are tight:** 100 reads per hour per account. Only the
  Lease holder may read, at takeover and every `verify_every` (300 s:
  12 per hour); never one read per candidate per tick.
- **hcloud targets need no account data in the repo:** the decider can
  read `instance-id` from the metadata service. Robot targets are main
  IPs (values from the private repo).
- **Every candidate must carry the address** (Robot says so; the same
  holds for hcloud): with Cilium, the LB-IPAM pool and the Service on
  every candidate, not an address on a link.

## Q4: the contract test and the official CLI (VERIFIED-LOCAL): HELD

`contract_test.py` against the mock, Python 3.14, hcloud CLI 1.70.0
(nixpkgs). Raw: `run-q-contract.txt`. All 26 cases pass:

- hcloud: check, holder (unassigned, assigned, an address inside an IPv6
  /64), move (the action polled to `success`), move to the current
  holder is a no-op (no API write), unknown server and unknown address
  fail (1), bad token fails (1), missing credential is a usage error (2),
  API down (503) and unreachable are "try later" (75).
- hrobot: check, holder (the main IP), move, `FAILOVER_ALREADY_ROUTED`
  counts as done, unknown server fails (1), API down is 75.
- **The official `hcloud` CLI works against the mock**: `floating-ip
  list`, `describe`, `assign` (server by name; it waits for the action),
  `unassign`, `server list`. The provider reads the CLI's move. So the
  mock has the real API's shape for what the provider uses.
- One fact learned from the CLI: it waits on actions with
  `GET /actions?id=`, an endpoint the first mock lacked.

## VM runs

| # | Result | Note |
|---|---|---|
| 1 | failed at the first move; no diagnostics | raw: `run-q-1.txt`. Probe defect: no dump |
| 2 | failed at the first move | raw: `run-q-2.txt`. The decider worked (Lease, move in 5 s); the mock's route hook had no `ip` in its PATH (probe defect) |
| 3 | failed at the first move | raw: `run-q-3.txt`. The route moved; the router still got no answer |
| 4 | failed at the first move | raw: `run-q-4.txt`. Cause: my copied backend dropped the `clan.lol/outside=allow` label; the pod guard refused the outsider (the guard working, a probe defect) |
| 5 | probe Q ran to the end; a stock netif phase failed after it (my `lo` address changed the node: expected) | raw: `run-q-5.txt` |
| 6 | **passed** (1209 s) | raw: `run-q-6.txt`. The decider with debounce and incumbent preference |
| 7 | **passed** (1103 s) | raw: `run-q-7.txt`. Grace only after an own outage, surge rollout |
| 8 | failed in probe Q after Q1c: my loop parser met a half-written line (probe defect) | raw: `run-q-8.txt`. Q1 to Q1c are results |
| 9 | **passed** (1093 s) | raw: `run-q-9.txt`. The final prototype: every case holds |

## Q1 to Q3, Q5 (runs 5 and 6): the decider (VERIFIED-VM)

The floating address `203.0.113.10` is routed by the mock provider (a
route on the router) to alpha (`101`, `192.168.1.1`) or beta (`102`).
Backend: a DaemonSet labelled `clan.lol/outside=allow`, a Service from a
`fip-web` LB-IPAM pool, ETP Local. The router curls the address every
0.2 s (1 s limit).

**The address on the node (Q0b):** routed to beta with no address on any
node: answered (HTTP 200). With the address on `lo` of every candidate:
answered too. Cilium serves the LB-IPAM address on its device; nothing
on the host is needed. (Run 4's failure was the label, not this.)

| Case | Run 5 (no debounce) | Run 6 (debounce 10 s, healthy 4 s, incumbent first) |
|---|---|---|
| first move (Lease taken, provider `assign`, action polled) | 5 s; source kept (`192.168.1.3`) | same |
| a second candidate joins | no move | no move |
| **the holder crashes** | moved by alpha; failures over 18.8 s (lease 15 s + move) | moved; 32.5 s (the incumbent grace delayed it: fixed in run 7) |
| the crashed holder returns | no flip back | no flip back |
| **the holder's backend goes** | moved in about 9 s | released after 12 s unhealthy, moved 5 s later |
| **a rollout of the backend DaemonSet** | (not run) | **0 moves**; traffic failed during the rollout (ETP Local: one entry node): run 7 rolls with a surge |
| **partition: the holder (beta) cut from the API** | not a result (the holder had changed) | beta **self-fenced** after 10 s and never moved; alpha took over; never two holders; after healing beta moved nothing |
| **the provider API down while a move is needed** | address stays; backoff 2, 4, 8, 16, 32 s (4 reads in 60 s); moved 13.8 s after the API returned | same; 25.6 s (backoff cap now 30 s) |
| **the Kubernetes API down 45 s** | an extra move after the API returned (a non-incumbent took the expired Lease) | still one extra move: the incumbent on the agent node reached the API later than 30 s (fixed in run 7: grace 60 s, only after an own outage) |
| **the holder's backend flaps 3 times** | **3 moves** | **0 moves** |
| the hrobot provider (Robot API on the mock) | failover works | failover works |

Design input for `specs/floating-ip.md`:

1. Debounce: release only after the backend has been unhealthy for
   `release_after` (10 s); acquire only after `healthy_for` (4 s).
2. The incumbent first: the holder records where the provider points
   (a Lease annotation). A candidate that read the Lease all along takes
   an expired Lease at once (the holder died); one whose own API reads
   failed in the window waits `takeover_grace` (60 s), so an API outage
   does not move the address.
3. Self-fencing: never `move` more than `renew_deadline` after the last
   renew. Proven by the partition.
4. Fail static with a capped backoff (30 s).
5. The ingress DaemonSet rolls with `maxSurge: 1, maxUnavailable: 0`.
6. The address needs no host configuration on the candidates with
   Cilium (the LB-IPAM pool is enough). Robot's "configure it on every
   server" is met by the pool.

## Q (runs 7 and 8): the refinements (VERIFIED-VM)

| Case | Run 6 | Run 7 | Run 8 |
|---|---|---|---|
| holder crash: failures span | 32.5 s | **13.8 s** | 17.5 s |
| backend gone on the holder | ~17 s | 17.2 s | 19.0 s |
| rollout of the backend (surge `maxSurge: 1, maxUnavailable: 0`) | 0 moves, 218 failed requests (no surge) | **0 moves, 3 failed** | 0 moves, 8 failed |
| partition of the holder | self-fenced, no move | self-fenced ("not the holder any more"), no move, 2 failed requests | - |
| the holder's backend flaps 3 times | 0 moves | 0 moves | - |
| Kubernetes API down 45 s | 1 extra move | **1 extra move**: alpha took the expired Lease at once because the `placed-on` record still named alpha (stale from its earlier holding) | (run 9) |

- Run 7's extra move: the record named the previous holder. Fix (run 8
  on): a new holder clears the record when it takes the Lease and writes
  itself only after it verified or moved the provider; failed renews are
  logged.

## Q (run 9): the final prototype (VERIFIED-VM): fix HELD

| Case | Result |
|---|---|
| holder crash | moved by the other candidate; failures span **17.5 s** (lease 15 s + one move) |
| the holder's backend goes | released after 12 s, moved; span **16.8 s** |
| backend rollout with a surge | **0 moves, 1 failed request** |
| partition of the holder | self-fenced; the other took over; **1 failed request**; no move by the cut node, after healing either |
| provider API down | 0 moves while down (backoff to 30 s); moved 21.3 s after it returned |
| **Kubernetes API down 45 s** | **0 moves**: the incumbent (beta) renewed after the outage ("holding (renewed)"); alpha waited its grace |
| the holder's backend flaps 3 times | 0 moves |
| the hrobot provider | failover works |

The decider prototype in `services/floating-ip/floating_ip/decider.py`
(branch `probes-2026-11-30-q`) is the reference for part 2's
`floating-ip` service.
