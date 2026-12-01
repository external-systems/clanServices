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
| 1 | running | |
