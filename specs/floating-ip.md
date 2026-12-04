# floating-ip: the floating address mover (design)

Status: `planned` (owner, 2026-11-30, `specs/use-cases.md` T24); built
in part 2 (`specs/part2-plan.md` slice 9). A prototype holds in VMs
(round 3, `specs/evidence/2026-11-30/run-q.md`). Contract row: DP-K22
(`specs/data-plane-contract.md`); limit L11.

## 1. The job

Move a provider's floating address (or subnet) to a healthy machine,
so a public Service keeps one stable address when a node dies.

- Hetzner Cloud floating IPs and Hetzner Robot failover IPs cannot move
  to each other. One instance serves one provider and one location.
- It needs a cluster (owner, P4): the lock is a Kubernetes Lease. The
  kube services and `edge` read the export: a floating address is an
  entry of kind `floating` (`specs/edge-ecmp.md` §3).

## 2. Two parts

| Part | Owner | Replaceable |
| --- | --- | --- |
| **Decider**: Lease lock, health, hysteresis, fail static, rate limit, timeouts | `floating-ip` | No. The safety logic lives here and the VM suites prove it once. |
| **Provider**: a small program that talks to one cloud | a package the operator picks | Yes: `hcloud`, `hrobot`, `fake`, or the operator's own. |

The decider never knows which cloud it talks to. The provider never
decides anything.

## 3. The clanService

| Item | Rule |
| --- | --- |
| Roles | `candidate`: a machine that may hold the address. |
| Instance settings | `provider.package`, `provider.args` (never secrets), `provider.credentials` (clan var names), `addresses` (v4 /32, v6 /64), candidate order, hysteresis seconds. |
| Per candidate | `target`: the provider's name or id for that server. It is account data: it comes from the private values repo through the fleet repo, never from this repo. |
| Eval assertions | All candidates of an instance share one provider (hcloud addresses may move between locations; Robot's rule is not documented in its API). Candidates are members of the cluster that consumes the export and borders of the `edge` instance that holds the entry. A border's uplink is NOT a Cilium device (`specs/edge-ecmp.md` §4). No host address is needed on a candidate. |
| Export | `floating_ip` (schema version 1): `addresses`, `subnets`, `candidates`, `provider`. The kube services render a `floating` pool from it; the pool is public (T16: `externalTrafficPolicy: Local`). |
| Secrets | The provider token (a shared clan var, prompted once) and a small kubeconfig with rights to one Lease and node status only (clan owns bootstrap kubeconfigs, D35). Files only on candidates, given to the provider by systemd `LoadCredential`. Never in the store, never in `args`. |

## 4. The decider

1. A systemd daemon on every candidate.
2. **Lock:** a Kubernetes Lease per instance. Only the holder may call
   `move`. Two holders at once cannot happen (etcd decides).
3. **Health:** the node is Ready and the entry has at least one ECMP
   path in the border's edge table (a backend somewhere announces it).
   A move goes only to a border that can deliver.
4. **Debounce (run Q6):** the holder releases only after its backend has
   been unhealthy for `release_after` (10 s); a candidate takes the Lease
   only after being healthy for `healthy_for` (4 s). A rollout or a
   flapping backend moves nothing (proven: 0 moves).
4b. **The incumbent first (runs Q6, Q7):** the holder records where the
   provider points in a Lease annotation (`floating-ip.clan.lol/placed-on`).
   A candidate that read the Lease all along takes an expired Lease at
   once (the holder died: failover = lease duration + one move). A
   candidate whose own API reads failed in the window waits
   `takeover_grace` (60 s): an API outage must not move the address.
   A new holder clears the record when it takes the Lease and writes
   itself only after it verified or moved the provider (run Q7: a stale
   record caused an extra move; run Q9: 0 moves).
5. **The provider is the truth:** read `holder` first, move only when it
   differs.
6. **Fail static:** the API or the cluster does not answer → the address
   stays where it is.
7. **Limits:** a timeout on every provider call (the decider kills it),
   its own rate limit under the provider's.

Recommended workload shape: the ingress proxy as a DaemonSet on every
candidate, rolled with `maxSurge: 1, maxUnavailable: 0` (ETP Local has
one entry node: a plain rolling update drops traffic, run Q6), its pods
labelled `clan.lol/outside=allow`.

## 5. The provider contract

Any executable. Credentials arrive as files named by
`$CREDENTIALS_DIRECTORY`.

| Command | Must do | Output |
| --- | --- | --- |
| `holder <address>` | Report who holds the address now. | stdout JSON `{"target": "<server>"}` or `{"target": null}`; exit 0 |
| `move <address> <target>` | Point the address at that server and return when the provider reports it done. Moving to the current holder does nothing. | exit 0 = done; any other = failed |
| `check` | Credentials valid, API reachable. | exit 0 = ok |

A failed or timed-out `move` means "stay put". A contract test in
`checks` runs every command and failure case against a mock API; anyone
writing a provider runs the same test.

## 6. Built-in providers and packaging

One Python source tree, `services/floating-ip/floating_ip/`, built as
one package with one program per part:

| Program | What |
| --- | --- |
| `floating-ip-decider` | The decider (§4). |
| `floating-ip-hcloud` | Hetzner Cloud API: assign, read the holder, poll the action until done. |
| `floating-ip-hrobot` | Hetzner Robot web service: route a failover IP or subnet, read the active server. |
| `floating-ip-fake` | For VM suites: a mock provider API on the test router that moves a route, as the provider does. |

Why one package in this repo:

- The contract and its providers change together, in one commit.
- The repo builds its helpers with `pkgs.writers.writePython3Bin`
  (netif, gateway). Python's standard library is enough for two REST
  APIs (`urllib`, `json`, `base64`): no dependency, no lock.
- `provider.package` still takes any package, so a new cloud needs no
  change here.
- Not in pkgs: pkgs holds general packages; these implement this
  service's contract. The pkgs `hcloud-ip` binary is not needed (it
  cannot read the holder).

## 7. Provider APIs (verified in round 3)

From the official documentation (`run-q.md`, Q4):

| | Hetzner Cloud | Hetzner Robot |
|---|---|---|
| Read the holder | `GET /v1/floating_ips/{id}`: `server` (id or null) | `GET /failover/{ip}`: `active_server_ip` |
| Move | `POST /v1/floating_ips/{id}/actions/assign` `{"server": id}` -> 201 action; wait on `GET /v1/floating_ips/actions/{id}` (the CLI waits with `GET /v1/actions?id=`) | `POST /failover/{ip}` form `active_server_ip=<main IP>` (an IPv6 subnet: the server's main IPv6 subnet) |
| Already there | `422 floating_ip_assigned` | `409 FAILOVER_ALREADY_ROUTED` |
| Busy / limit | `429`, `409 conflict` | `409 FAILOVER_LOCKED`, `403 RATE_LIMIT_EXCEEDED` |
| Auth | bearer token | basic auth (web service user); 3 failures block the source IP 10 min |
| Rate | 3600 per hour per project | 100 reads, 50 switches per hour |
| The server's own id | metadata `instance-id`: no account data in the repo | its main IP (private values) |
| An IPv6 floating address | a /64 | a subnet |

The mock (`mock_api.py`) follows these shapes; the official `hcloud` CLI
1.70.0 lists, describes, assigns and unassigns against it. The provider
contract test passes 26 of 26 cases for both providers.

## 8. Not provable in VMs

The real API calls. The owner runs `floating-ip-hcloud check` and one
move on real machines after part 2 (field check, `specs/part2-plan.md`
§9).

Times: the decider's part of a failover is 14 to 18 s (crash, backend
loss; run Q). The provider's switch comes on top: Hetzner Robot takes
90 to 110 s (limit L11), so `move` gets a timeout above 110 s there.
