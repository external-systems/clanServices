# floating-ip: the floating address mover

Status: `built` as the `floating-ip` clan service
(`services/floating-ip/`, part 2 slice 9; owner, 2026-11-30,
`specs/use-cases.md` T24). The proofs are the suite `<distro>-tailnet-floating-ip`,
`checks.floating-ip-decider` and `checks.floating-ip-contract` (§9). The prototype held in VMs before
the build (round 3, `specs/evidence/2026-11-30/run-q.md`). Contract
row: DP-K22 (`specs/data-plane-contract.md`); limit L11. §9 says what
the service does differently from §3 to §6.

## 1. The job

Move a provider's floating address (or subnet) to a healthy machine,
so a public Service keeps one stable address when a node dies.

- Hetzner Cloud floating IPs and Hetzner Robot failover IPs cannot move
  to each other. One instance serves one provider and one location.
- It needs a cluster (owner, P4): the lock is a Kubernetes Lease. The
  kube services read the export. `edge` exports the cluster's public
  pools, and this service moves them (D279).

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
| Instance settings | The provider (a built-in kind or a command, never a secret in it), its record (`timeout`, `readsPerHour`, `movesPerHour`: defaults per kind, §4 item 7), `provider.credentials` (clan var names), `addresses` (by default the cluster's public pools: one declaration, R16), hysteresis seconds. |
| Per candidate | `target`: the provider's name or id for that server. Hetzner Cloud: leave it unset (null); the decider reads the server's own id from the metadata service when it starts (§4 item 11, D103), so no server id is written down. An explicit `target` wins. Robot and an own provider program need it (eval error when null): it is account data and comes from the private values repo through the fleet repo, never from this repo. |
| Eval assertions | All candidates of an instance share one provider (hcloud addresses may move between locations; Robot's rule is not documented in its API). Candidates are nodes of the cluster and `entry` machines of its `edge` instance. An entry's uplink is NOT a Cilium device (`specs/tailnet-services.md` §6). |
| Export | `floating_ip` (schema version 1): `lease` and `candidates`, all a cluster reads: the kube services render the Lease and give the candidate nodes the right to it. The addresses are the cluster's public pools. |
| Secrets | The provider token (a shared clan var, prompted once) and the node's own identity (its kubelet kubeconfig, certificate and key; clan owns bootstrap kubeconfigs, D35). Files only on candidates, given to the decider by systemd `LoadCredential`: it runs as a dynamic user, so they are readable by it alone (R34). Never in the store, never in `args`. A Hetzner Cloud token is project-wide: keep the floating IP and its candidates in a project of their own. |

## 4. The decider

1. A systemd daemon on every candidate.
2. **Lock:** a Kubernetes Lease per instance. Only the holder may call
   `move`. Two holders at once cannot happen (etcd decides).
2b. **Clocks:** every interval (debounce, backoff, verify, renew
   deadline) is measured on the candidate's own monotonic clock. A
   Lease is expired when this candidate has seen no change of it
   (resource version, holder, renew time) for `duration` seconds. The
   holder's written times are never compared with the local clock, so
   clock skew between machines moves nothing. A candidate that just
   started waits one `duration` before it takes a held Lease.
3. **Health:** the node is Ready, the member is not drained (FRR runs
   with `bgp graceful-shutdown`), the gateway of the uplink's default
   route has a live neighbour entry after one probe (each family of
   the entry), and FRR holds at least one path for the entry (a node
   somewhere announces it). A move goes only to an entry that can
   deliver; planned maintenance (drain, then reboot)
   moves the address first (R15d).
4. **Debounce (run Q6):** the holder releases only after its backend has
   been unhealthy for `release_after` (10 s); a candidate takes the Lease
   only after being healthy for `healthy_for` (4 s). A rollout or a
   flapping backend moves nothing (proven: 0 moves).
4b. **The incumbent first (runs Q6, Q7):** the holder records where the
   provider points in the lock's data key `placedOn`.
   A candidate that read the Lease all along takes an expired Lease at
   once (the holder died: failover = lease duration + one move). A
   candidate whose own API reads failed in the window waits until it has
   read the Lease for the lock's duration (15 s) without a failure, and
   `takeover_grace` (60 s) more than that duration at most: an API
   outage must not move the address, and a live holder renews within
   seconds of the API's return. Before D283 it always waited the 60 s.
   A new holder clears the record when it takes the Lease and writes
   itself only after it verified or moved the provider (run Q7: a stale
   record caused an extra move; run Q9: 0 moves).
4c. **A planned shutdown (D247):** the unit `floating-ip-<instance>-leave`
   holds a delay inhibitor. When a shutdown begins it writes the file
   `leaving`: the decider gives the lock up at its next tick, without
   the debounce, and takes nothing. The shutdown goes on once the entry
   is released here (the next holder has the address), and after 45 s in
   any case. A drain alone took the 10 s of the debounce first, and
   nothing kept the machine up until the move was done.
4d. **Nobody is fit (D247):** every candidate looks bad, so nobody holds
   the lock; the address stays and its last holder goes on announcing
   the entry (yielding). Each decider writes `clan_floating_ip_healthy`
   and `clan_floating_ip_holder`; `monitoring` raises
   `FloatingIpNoHolder` when no machine holds the lock for a minute.
   There is no preferred server: who holds the lock keeps it.
5. **The provider is the truth:** read `holder` first, move only when it
   differs. An unhealthy holder never moves (it only keeps the Lease
   through `release_after`). An answer that is no `{"target": ...}`
   object is a provider error: back off, never a crash.
6. **Fail static:** the API or the cluster does not answer → the address
   stays where it is.
7. **Limits (R17):** a provider record per kind: the timeout of one
   call (the decider kills it; `hcloud` 30 s, `hrobot` 150 s, below
   130 s an eval error: a Robot switch takes up to 110 s) and the
   instance's own budget of reads and moves an hour (`hcloud` 1200 and
   120 of the project's 3600; `hrobot` 60 and 20 of the account's 100
   reads and 50 switches), split evenly over the candidates. A call
   over the budget (a sliding hour) is not made: the address stays. A
   failing move is retried with a back-off up to the timeout. A fenced
   entry asks the provider after 60 s, then twice as long each time up
   to 15 minutes. The holder's own verify reads must fit its share
   (eval error). The decider tells the provider its deadline
   (`FLOATING_IP_DEADLINE`, 3 s below the timeout), so a built-in
   provider stops waiting on its own first.
8. **The entry's state:** `edge-entry` writes who holds the addresses, and
   the route between the nodes and the entries follows it: `hold`, `yield`,
   `stage`, `release`, from the best to the worst. The decider puts the
   state back every tick. A failed `move` of one address releases the
   entry only when no address of the instance points here.
8b. **Staged (R15a, DP-F24):** before its own move the new holder stages
   the entry. While the old holder still holds it, no node sends an answer
   to the new one, where the provider does not route the address yet. Once
   the provider confirmed the move the new holder holds it. The old holder
   YIELDS when it gives up the lock (D235): it keeps the answers while the
   new one is staged and loses them when the new one holds, without a tick
   of its own. A holder that cannot renew the lock yields too: with nobody
   else announcing, it still serves. It releases when `placedOn` names
   another node. When the old holder is dead the staged entry is the only
   one and carries the answers at once.
9. **The recheck (R15c):** one extra `holder` read at provider timeout
   plus 10 s after acquiring and after each own move: an older holder's
   move that was still running (the API serialises actions; hcloud
   keeps a running action after exit 75) may land after ours. The new
   holder then moves again within a minute, not after `verifyEvery`.
10. **The Lease's age (R15b):** taken when the lock was read, not at the
   tick's start: a slow health check must not shorten the takeover
   margin (`duration − renewDeadline`).
11. **Its own name (D103):** without a `target` the decider asks the
   provider's metadata service for the server's own id, once at its
   start (Hetzner Cloud:
   `http://169.254.169.254/hetzner/v1/metadata/instance-id`, never
   through a proxy): 5 tries of at most 2 s, 2 s apart. The answer must
   be one name (64 characters at most). Nobody answers with one: the
   decider logs why, names the way out (set `target`) and exits; systemd
   starts it again after 5 s. A decider without a name takes no Lease
   and moves nothing.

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
| `move <address> <target>` | Point the address at that server and return when the provider reports it done, or exit 75 at `$FLOATING_IP_DEADLINE` seconds (the move may still finish). Moving to the current holder does nothing. | exit 0 = done; any other = failed |
| `check` | Credentials valid, API reachable. | exit 0 = ok |

A failed or timed-out `move` means "stay put". `holder` output that is
not such an object counts as a failure. A contract test in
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
| The server's own id | metadata `instance-id` (`GET http://169.254.169.254/hetzner/v1/metadata/instance-id`, plain text, no token; §4 item 11): no account data in the repo | its main IP (private values) |
| An IPv6 floating address | a /64 | a subnet |

The mock (`mock_api.py`) follows these shapes; the official `hcloud` CLI
1.70.0 lists, describes, assigns and unassigns against it. The provider
contract test passes every case for both providers (24, plus 6 with
the hcloud CLI). The mock also is the metadata service: it answers a
server (by the caller's address) with its id.

## 8. Not provable in VMs

The real API calls, and the real metadata service (its answer and
that a candidate reaches it by its uplink). The owner runs
`floating-ip-hcloud check` and one move on real machines after part 2
(field check, owed). Also owed on real machines: the real time of one
Robot switch.

Times: the decider's part of a failover is 14 to 18 s (crash, backend
loss; run Q). The provider's switch comes on top: Hetzner Robot takes
90 to 110 s (limit L11), so `move` gets a timeout of 150 s there (at
least 130, an eval error below). Whether Robot's `POST /failover`
returns at once or when the switch is done is a field check: the
staged entry (§4 item 8b) treats "returned" as "done".

## 9. As built (part 2, slice 9)

| Item | How the service does it |
|---|---|
| Role and settings (§3) | Role `candidate`. `entry` (the cluster's name), `addresses` (as the provider names them; null derives the first address of each entry prefix, one per IPv6 /64), `target` per candidate (null: the decider reads it from Hetzner Cloud's metadata service, §4 item 11), `provider.kind` (`hcloud`, `hrobot`) or `provider.command` (any program of the contract), `provider.endpoint`, `provider.credentials`, `provider.timeout`, `provider.readsPerHour`, `provider.movesPerHour` (null: per kind, §4 item 7), `lease.*`, `releaseAfter`, `healthyFor`, `takeoverGrace`, `verifyEvery`, `kubeconfig` (null: the kubelet's). Inventory settings are JSON, so a provider is a kind or a command, not a package |
| Eval assertions | A candidate is an `entry` of the cluster's `edge` instance and a node of the cluster; the candidates agree on provider, entry, addresses and lease; `renewDeadline` is below `duration`; every address lies in the entry (IPv4: inside a prefix; IPv6: its /64 overlaps one; R16); `hrobot` has a timeout of at least 130 s; the holder's verify reads fit a candidate's share of `readsPerHour` (R17); a candidate without a `target` has the provider `hcloud` (D103) |
| The lock | A ConfigMap `floating-ip-<instance>` in `kube-system` whose data holds a Lease's fields (`holderIdentity`, `renewTime`, `leaseDurationSeconds`, `leaseTransitions`, `placedOn`). Written with `replace`, which carries the resource version: of two writers one loses, as with a Lease. **Not a Lease:** the API server's NodeRestriction admission plugin refuses a node identity every Lease outside `kube-node-lease`, whatever RBAC says (found by the first boot of the suite) |
| The cluster's side | The kube services read the `floating_ip` export and render, in the bundle, that ConfigMap (no data) and a Role and RoleBinding in `kube-system`: the candidate nodes may `get` and `update` exactly that object. Nobody may create one |
| The decider's identity | The node's own kubelet identity (`system:node:<name>`), as unit credentials. No kubeconfig is minted and no secret is added |
| Health (§4 item 3) | The node is Ready (the node reads its own object); `show running-config` holds no `bgp graceful-shutdown`; for each family of the entry, after one `ping -I <uplink> <gateway>`, the gateway's neighbour state on the uplink is REACHABLE, STALE, DELAY, PROBE, PERMANENT or NOARP (the edge export names the uplink, the machine's default route the gateway); FRR holds at least one BGP route inside the entry. FRR is asked, not the kernel: zebra leaves its routes in the kernel while it is stopped (found by the suite). |
| The entry follows the provider | The machine holds the entry (`edge-entry hold`) once the provider points at it; just before its own `move` it stages it (`edge-entry stage`, §4 item 8b) and holds it once `move` returned 0; it runs `hold` or `stage` again every tick (idempotent). It releases it when the lock's `placedOn` names another node, or when a `move` failed and no address of the instance points here. An entry that cannot read the lock asks the provider itself (after 60 s, doubling up to 15 minutes), holds the entry when the provider points here and releases it only when the provider answers and no address points here. Nobody answers: it stays (fail static). |
| Credentials | A shared clan var per instance with prompts (hcloud: `token`; hrobot: `user`, `password`), handed to the decider by `LoadCredential`. `provider.credentials` names other files |
| Sandbox (R34) | `DynamicUser`, `CapabilityBoundingSet` and `AmbientCapabilities` `CAP_NET_ADMIN` (the entry's state) and `CAP_NET_RAW` (the gateway probe) only, `SupplementaryGroups=frrvty` (vtysh), `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `PrivateDevices`, the kernel and cgroup protections, `RestrictAddressFamilies` (unix, inet, inet6, netlink), `SystemCallFilter=@system-service`. The node's identity is four credentials (the kubelet kubeconfig, certificate, key, CA; kubectl's flags point at them); a path unit restarts the decider when the kubelet's certificate changes. A `provider.command` runs inside the same sandbox |
| Programs (§6) | `floating-ip-decider`, `floating-ip-hcloud` or `floating-ip-hrobot` (one source, `providers.py`). The mock API (`mock_api.py`) is test code: the suite runs it on the provider machine and points `hcloud` at it. There is no separate `floating-ip-fake` program |
| The pool | The addresses are written once, in the cluster's pools with `public = true` (R16) |

Proofs:

| Id | What (suite `<distro>-tailnet-floating-ip`, mock provider, where a `tailnet` id of the suite covers it; the ids are from the suite before D300) |
|---|---|
| F01, F02 | The first healthy candidate takes the Lease, moves the address and holds the entry; a second healthy candidate takes nothing |
| F03 | The node's identity reads its lock and no other ConfigMap of the namespace |
| F04 | No candidate sets a `target`: each reads its own id from the metadata service (the mock, at the real address) and the decider moves the address to it (D103) |
| F10 | A rollout of the backends moves nothing |
| F20, F21 | The cluster does not answer for 45 s: no move, the address is served; afterwards the incumbent keeps it |
| F30, F31, F32 | Holder unhealthy and provider down: nothing moves; provider back: one move to the healthy candidate, one machine holds the entry; the old holder takes nothing back |
| F33 | The move of F30/F31 with the provider's switch delayed 20 s and its anti-spoofing on: the requests are counted before and after the switch; within 5 s of the switch every request is served again |
| F40 | The holder dies: the other candidate serves the address after one move |
| F50, F51, F52 | A planned shutdown of the holder: the address moves before the machine goes down, at most a few requests fail, and the machine takes nothing back when it is up again (D247) |
| F60 | Every candidate looks bad: nothing moves, and each reports that it holds no lock (D247) |

`checks.floating-ip-contract`: every command and failure case of both
providers against the mock (24 cases; the provider's deadline is one,
a move to the id the metadata service names another).

`checks.floating-ip-decider`: the decider's rules against a fake world,
each with its control: the entry's state is put back every tick; a failed move
keeps the entry while another address points here; bad provider output
backs off; a skewed live holder keeps the Lease and a silent one
expires on the candidate's clock; an unhealthy holder never moves; the
provider's deadline is below the timeout; the entry is staged during
a move and held after it (R15a); a slow health check keeps the
takeover margin (R15b); a late move of an older holder is seen at the
recheck (R15c); a drained entry and a dead gateway are unhealthy
(R15d); a fenced holder backs off, the reads stay within the budget,
a failing move backs off to the timeout (R17); without a `target` the
decider reads its id from the metadata service, tries again while that
does not answer, and gives up with an error when no name comes; a
`target` that is set wins and nobody is asked (D103).

Open: the real API calls (§8); a partition in which the old holder
keeps its tunnels and reaches neither the cluster nor the provider
keeps announcing the entry until one of them answers.

## 10. Gone

The setting `gateway` moved the gateway of a `site`. It went with `site`
(D300).

## 11. The addresses of an `ingress`

Dropped (D256): one machine serves an `ingress` instance, and what must
outlive a machine is an `edge` entry.
