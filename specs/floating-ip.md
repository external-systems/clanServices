# floating-ip: the floating address mover

Status: `built` as the `floating-ip` clan service
(`services/floating-ip/`, part 2 slice 9; owner, 2026-11-30,
`specs/use-cases.md` T24). The proofs are the `floating-ip` suite and
`checks.floating-ip-contract` (§9). The prototype held in VMs before
the build (round 3, `specs/evidence/2026-11-30/run-q.md`). Contract
row: DP-K22 (`specs/data-plane-contract.md`); limit L11. §9 says what
the service does differently from §3 to §6.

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
| Export | `floating_ip` (schema version 1): `lease` and `candidates`, all a cluster reads: the kube services render the Lease and give the candidate nodes the right to it. The address is an `edge` entry of kind `floating`, never a kube pool. |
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

## 9. As built (part 2, slice 9)

| Item | How the service does it |
|---|---|
| Role and settings (§3) | Role `candidate`. `entry` (the `floating` entry of the machine's `edge` instance), `addresses` (as the provider names them), `target` per candidate, `provider.kind` (`hcloud`, `hrobot`) or `provider.command` (any program of the contract), `provider.endpoint`, `provider.credentials`, `provider.timeout`, `lease.*`, `releaseAfter`, `healthyFor`, `takeoverGrace`, `verifyEvery`. Inventory settings are JSON, so a provider is a kind or a command, not a package |
| Eval assertions | A candidate is a border of an edge instance; the entry is `floating` there and names the candidate; the candidates agree on provider, entry, addresses and lease; `renewDeadline` is below `duration` |
| The lock | A ConfigMap `floating-ip-<instance>` in `kube-system` whose data holds a Lease's fields (`holderIdentity`, `renewTime`, `leaseDurationSeconds`, `leaseTransitions`, `placedOn`). Written with `replace`, which carries the resource version: of two writers one loses, as with a Lease. **Not a Lease:** the API server's NodeRestriction admission plugin refuses a node identity every Lease outside `kube-node-lease`, whatever RBAC says (found by the first boot of the suite) |
| The cluster's side | The kube services read the `floating_ip` export and render, in the bundle, that ConfigMap (no data) and a Role and RoleBinding in `kube-system`: the candidate nodes may `get` and `update` exactly that object. Nobody may create one |
| The decider's identity | The node's own kubelet identity (`system:node:<name>`). No kubeconfig is minted and no secret is added: §3's "small kubeconfig" is not needed |
| Health (§4 item 3) | The node is Ready (the node reads its own object) and FRR holds at least one BGP route inside the entry in the border's edge table. FRR is asked, not the kernel: zebra leaves its routes in the kernel while it is stopped (found by the suite) |
| The entry follows the provider | The border holds the entry (`edge-entry hold`) once the provider points at it, and just before its own `move`. It releases it when the lock's `placedOn` names another node. A border that cannot read the lock asks the provider itself, at most once a minute, and releases only when the provider answers and points elsewhere. Nobody answers: it stays (fail static) |
| Credentials | A shared clan var per instance with prompts (hcloud: `token`; hrobot: `user`, `password`), handed to the provider by `LoadCredential`. `provider.credentials` names other files |
| Programs (§6) | `floating-ip-decider`, `floating-ip-hcloud` or `floating-ip-hrobot` (one source, `providers.py`). The mock API (`mock_api.py`) is test code: the suite runs it on the provider machine and points `hcloud` at it. There is no separate `floating-ip-fake` program |
| The pool | The cluster declares the entry's blocks as a pool with `public = true` by hand, as for every edge entry. The kube services do not derive a pool from the export |

Proofs:

| Id | What (`floating-ip` suite, mock provider) |
|---|---|
| F01, F02 | The first healthy candidate takes the Lease, moves the address and holds the entry; a second healthy candidate takes nothing |
| F03 | The node's identity reads its lock and no other ConfigMap of the namespace |
| F10 | A rollout of the backends moves nothing |
| F20, F21 | The cluster does not answer for 45 s: no move, the address is served; afterwards the incumbent keeps it |
| F30, F31, F32 | Holder unhealthy and provider down: nothing moves; provider back: one move to the healthy candidate, one border holds the entry; the old holder takes nothing back |
| F40 | The holder dies: the other candidate serves the address after one move |

`checks.floating-ip-contract`: every command and failure case of both
providers against the mock (26 cases).

Open: the real API calls (§8); a partition in which the old holder
keeps its edge tunnels and reaches neither the cluster nor the provider
keeps announcing the entry until one of them answers.

