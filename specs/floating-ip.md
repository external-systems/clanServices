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
| Roles | `candidate`: a machine that may hold the address. `primary`: only for the addresses of an `ingress` (§11). |
| Instance settings | The provider (a built-in kind or a command, never a secret in it), its record (`timeout`, `readsPerHour`, `movesPerHour`: defaults per kind, §4 item 7), `provider.credentials` (clan var names), `addresses` (by default derived from the entry: one declaration, R16), hysteresis seconds. |
| Per candidate | `target`: the provider's name or id for that server. Hetzner Cloud: leave it unset (null); the decider reads the server's own id from the metadata service when it starts (§4 item 11, D103), so no server id is written down. An explicit `target` wins. Robot and an own provider program need it (eval error when null): it is account data and comes from the private values repo through the fleet repo, never from this repo. |
| Eval assertions | All candidates of an instance share one provider (hcloud addresses may move between locations; Robot's rule is not documented in its API). Candidates are members of the cluster that consumes the export and borders of the `edge` instance that holds the entry. A border's uplink is NOT a Cilium device (`specs/edge-ecmp.md` §4). No host address is needed on a candidate. |
| Export | `floating_ip` (schema version 1): `lease` and `candidates`, all a cluster reads: the kube services render the Lease and give the candidate nodes the right to it. The address is an `edge` entry of kind `floating`, never a kube pool. |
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
   with `bgp graceful-shutdown`: `fabric-drain on`, `drained = true`,
   or the drain of a stopping FRR), the provider's gateway on the
   uplink has a live neighbour entry after one probe (each family of
   the entry), and the entry has at least one ECMP path in the border's
   edge table (a backend somewhere announces it). A move goes only to a
   border that can deliver; planned maintenance (drain, then reboot)
   moves the address first (R15d).
4. **Debounce (run Q6):** the holder releases only after its backend has
   been unhealthy for `release_after` (10 s); a candidate takes the Lease
   only after being healthy for `healthy_for` (4 s). A rollout or a
   flapping backend moves nothing (proven: 0 moves).
4b. **The incumbent first (runs Q6, Q7):** the holder records where the
   provider points in the lock's data key `placedOn`.
   A candidate that read the Lease all along takes an expired Lease at
   once (the holder died: failover = lease duration + one move). A
   candidate whose own API reads failed in the window waits
   `takeover_grace` (60 s): an API outage must not move the address.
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
   border asks the provider after 60 s, then twice as long each time up
   to 15 minutes. The holder's own verify reads must fit its share
   (eval error). The decider tells the provider its deadline
   (`FLOATING_IP_DEADLINE`, 3 s below the timeout), so a built-in
   provider stops waiting on its own first.
8. **The anchor:** the anchor's state is put back every tick
   (`edge-entry hold` and `stage` are idempotent and remove stale
   anchors). A failed `move` of one address releases the entry only
   when no address of the instance points here.
8b. **The staged anchor (R15a, DP-F24):** before its own move the new
   holder STAGES the anchor (`edge-entry stage`: on `eo-stage`,
   announced with a three-fold AS-path prepend). While the old holder
   still announces it plainly, no backend sends a reply to the new
   holder, where the provider does not route the entry yet. Once the
   provider confirmed the move (`move` exit 0) the new holder holds it
   plainly. The old holder YIELDS its anchor when it gives up the lock
   (`edge-entry yield`: on `eo-yield`, a one-fold prepend, D235): it
   keeps the replies while the new one is staged and loses them when the
   new one holds, without a tick of its own. A holder that cannot renew
   the lock yields too: with nobody else announcing, it still serves
   (`floating-ip`, F20). It withdraws when
   `placedOn` names another node. When the old holder is dead the staged anchor is
   the only one and carries the replies at once. An address of the
   instance that already points here keeps the anchor plain.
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
staged anchor (§4 item 8b) treats "returned" as "done".

## 9. As built (part 2, slice 9)

| Item | How the service does it |
|---|---|
| Role and settings (§3) | Role `candidate`. `entry` (the `floating` entry of the machine's `edge` instance; null for an instance that moves only a site's gateway, §10), `gateway` (§10), `addresses` (as the provider names them; null derives the first address of each entry prefix, one per IPv6 /64), `target` per candidate (null: the decider reads it from Hetzner Cloud's metadata service, §4 item 11), `provider.kind` (`hcloud`, `hrobot`) or `provider.command` (any program of the contract), `provider.endpoint`, `provider.credentials`, `provider.timeout`, `provider.readsPerHour`, `provider.movesPerHour` (null: per kind, §4 item 7), `lease.*`, `releaseAfter`, `healthyFor`, `takeoverGrace`, `verifyEvery`, `kubeconfig` (null: the kubelet's). Inventory settings are JSON, so a provider is a kind or a command, not a package |
| Eval assertions | A candidate is a border of an edge instance; the entry is `floating` there and names the candidate; the candidates agree on provider, entry, addresses and lease; `renewDeadline` is below `duration`; every address lies in the entry (IPv4: inside a prefix; IPv6: its /64 overlaps one; R16); `hrobot` has a timeout of at least 130 s; the holder's verify reads fit a candidate's share of `readsPerHour` (R17); a candidate without a `target` has the provider `hcloud` (D103) |
| The lock | A ConfigMap `floating-ip-<instance>` in `kube-system` whose data holds a Lease's fields (`holderIdentity`, `renewTime`, `leaseDurationSeconds`, `leaseTransitions`, `placedOn`). Written with `replace`, which carries the resource version: of two writers one loses, as with a Lease. **Not a Lease:** the API server's NodeRestriction admission plugin refuses a node identity every Lease outside `kube-node-lease`, whatever RBAC says (found by the first boot of the suite) |
| The cluster's side | The kube services read the `floating_ip` export and render, in the bundle, that ConfigMap (no data) and a Role and RoleBinding in `kube-system`: the candidate nodes may `get` and `update` exactly that object. Nobody may create one |
| The decider's identity | The node's own kubelet identity (`system:node:<name>`), as unit credentials. No kubeconfig is minted and no secret is added |
| Health (§4 item 3) | The node is Ready (the node reads its own object); `show running-config` holds no `bgp graceful-shutdown`; for each family of the entry, after one `ping -I <uplink> <gateway>`, the gateway's neighbour state on the uplink is REACHABLE, STALE, DELAY, PROBE, PERMANENT or NOARP (the edge export names the uplink and gateways); FRR holds at least one BGP route inside the entry in the border's edge table. FRR is asked, not the kernel: zebra leaves its routes in the kernel while it is stopped (found by the suite). With the entry kind `local` (`specs/edge-ecmp.md` §11) the drain and the ECMP path are not asked: no FRR runs for the entry (`checks.floating-ip-decider`, the case `health_local`) |
| The entry follows the provider | The border holds the entry (`edge-entry hold`) once the provider points at it; just before its own `move` it stages it (`edge-entry stage`, §4 item 8b) and holds it once `move` returned 0; it runs `hold` or `stage` again every tick (idempotent; it also removes anchor-pool addresses on `eo-hold` that are no current entry's). It releases it when the lock's `placedOn` names another node, or when a `move` failed and no address of the instance points here. A border that cannot read the lock asks the provider itself (after 60 s, doubling up to 15 minutes), holds the entry when the provider points here and releases it only when the provider answers and no address points here. Nobody answers: it stays (fail static). The entry's anchors are in the decider's config: a deploy that moves them restarts it |
| Credentials | A shared clan var per instance with prompts (hcloud: `token`; hrobot: `user`, `password`), handed to the decider by `LoadCredential`. `provider.credentials` names other files |
| Sandbox (R34) | `DynamicUser`, `CapabilityBoundingSet` and `AmbientCapabilities` `CAP_NET_ADMIN` (the anchor) and `CAP_NET_RAW` (the gateway probe) only, `SupplementaryGroups=frrvty` (vtysh), `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `PrivateDevices`, the kernel and cgroup protections, `RestrictAddressFamilies` (unix, inet, inet6, netlink), `SystemCallFilter=@system-service`. The node's identity is four credentials (the kubelet kubeconfig, certificate, key, CA; kubectl's flags point at them); a path unit restarts the decider when the kubelet's certificate changes. A `provider.command` runs inside the same sandbox |
| Programs (§6) | `floating-ip-decider`, `floating-ip-hcloud` or `floating-ip-hrobot` (one source, `providers.py`). The mock API (`mock_api.py`) is test code: the suite runs it on the provider machine and points `hcloud` at it. There is no separate `floating-ip-fake` program |
| The pool | The cluster declares the entry's blocks as a pool with `public = true`, as for every edge entry. The fleet check `edge-entry-public-pool` refuses an entry outside every public pool of its backends' cluster and a public pool block outside every entry (R16, `specs/edge-ecmp.md` §10) |

Proofs:

| Id | What (`floating-ip` suite, mock provider) |
|---|---|
| F01, F02 | The first healthy candidate takes the Lease, moves the address and holds the entry; a second healthy candidate takes nothing |
| F03 | The node's identity reads its lock and no other ConfigMap of the namespace |
| F04 | No candidate sets a `target`: each reads its own id from the metadata service (the mock, at the real address) and the decider moves the address to it (D103) |
| F10 | A rollout of the backends moves nothing |
| F20, F21 | The cluster does not answer for 45 s: no move, the address is served; afterwards the incumbent keeps it |
| F30, F31, F32 | Holder unhealthy and provider down: nothing moves; provider back: one move to the healthy candidate, one border holds the entry; the old holder takes nothing back |
| F33 | The move of F30/F31 with the provider's switch delayed 20 s and its anti-spoofing on: the requests are counted before and after the switch; within 5 s of the switch every request is served again |
| F40 | The holder dies: the other candidate serves the address after one move |
| F50, F51, F52 | A planned shutdown of the holder: the address moves before the machine goes down, at most a few requests fail, and the machine takes nothing back when it is up again (D247) |
| F60 | Every candidate looks bad: nothing moves, and each reports that it holds no lock (D247) |

`checks.floating-ip-contract`: every command and failure case of both
providers against the mock (24 cases; the provider's deadline is one,
a move to the id the metadata service names another).

`checks.floating-ip-decider`: the decider's rules against a fake world,
each with its control: the anchor is put back every tick; a failed move
keeps the entry while another address points here; bad provider output
backs off; a skewed live holder keeps the Lease and a silent one
expires on the candidate's clock; an unhealthy holder never moves; the
provider's deadline is below the timeout; the anchor is staged during
a move and held after it (R15a); a slow health check keeps the
takeover margin (R15b); a late move of an older holder is seen at the
recheck (R15c); a drained border and a dead gateway are unhealthy
(R15d); a fenced holder backs off, the reads stay within the budget,
a failing move backs off to the timeout (R17); without a `target` the
decider reads its id from the metadata service, tries again while that
does not answer, and gives up with an error when no name comes; a
`target` that is set wins and nobody is asked (D103).

The staged anchor itself (a longer AS path draws no replies while the
holder announces the entry) is `<distro>-edge` E14.

Open: the real API calls (§8); a partition in which the old holder
keeps its edge tunnels and reaches neither the cluster nor the provider
keeps announcing the entry until one of them answers. A drained holder:
if the drain's `bgp graceful-shutdown` also reaches the border's edge
instance (FRR applies the global command to every instance; not
probed), the backends already prefer the new holder's staged anchor
during the move, so its replies split as before R15a for the switch
time.

## 10. The gateway of a cloud site (`specs/site.md` §5, D163, D180)

| Item | Rule |
| --- | --- |
| The setting | `gateway`: the `site` instance of kind `hcloud` whose links to other sites move with this instance's holder. `entry` is then optional: an instance moves an entry, a gateway, or both together (D163) |
| What moves | The ranges of the linked sites. The site hands them over on the machine (`clanServices.siteGateway.<site>`, no export: the ranges and a hook's path); the decider appends them to `addresses`. A range is asked and moved as an address is: `holder <range>`, `move <range> <target>`. For the provider it is a route of the site's private network to that server |
| The holder's action | `hold`, `stage` and `release` are lists of commands: the entry's `edge-entry`, then the site's hook. The first that fails is the answer. The hook's `stage` does nothing: a link that spoke before the provider's routes point here would draw the other site's packets to a machine the provider takes none of them from |
| Health | Without an entry (`entry_kind` `none`): the node is Ready. No FRR and no gateway probe |
| Providers | A `provider.command`. The built-in `hcloud` and `hrobot` move addresses and no routes: with `gateway` they are an evaluation error until step 7 of `specs/site.md` §10 |
| The export | `floating_ip` gains `gateway`: the site reads it and refuses a gateway of a linked cloud site that is no candidate of such an instance |
| Eval assertions | An instance names an entry or a gateway; the machine is a gateway of the named site; the candidates agree on `gateway` too |

Proofs: `checks.floating-ip-decider` (the cases
`health_gateway_only` and `action_lists`); nix-unit `site`
(`test_gatewayRoutes`, `test_gatewayCloudWithoutLease`,
`test_gatewayBuiltInProvider`, `test_gatewayCandidateIsNoGateway`); the
suite `site-gateway` (a stand-in provider's route hook: the first
holder, a holder's death).

## 11. The addresses of an `ingress` (`specs/ingress.md` §5.3, D216, D217, D219)

One entry machine outside the cluster, the **primary**, has the
addresses while it is well. The cluster's servers watch it. When enough
of them agree that it is down, one of them takes the addresses, and
gives them back when the primary is well again.

| Item | Rule |
| --- | --- |
| The setting | `ingress`: `ingress` instances whose written `addresses` move, as one. No `entry` then |
| Role `primary` | One machine, with `target`, the provider's name for it. It runs no decider and has no token (D216): a stolen entry machine moves nothing |
| Candidates | Nodes of a cluster (the lock is there) and cold standbys (`standby`) of every named instance |
| Addresses | From the `ingress` export: each IPv4 address, and one address of each IPv6 /64, which is how a provider knows it |
| Watching | Every tick each candidate asks each instance's `/ping` on the primary, over every address the two have in common. One that answers is enough. All instances must answer |
| Votes | Each candidate writes what it sees and for how long into a ConfigMap of its own (`floating-ip-<instance>-vote-<node>`). Only its node may write it, every candidate may read it. A vote counts while its writer was seen to renew it within 35 s of the reader's own clock |
| Down | `quorum` fresh votes (more than half of the candidates) say down for `primaryDownAfter` (6 s). One candidate that is cut off moves nothing |
| Who decides | The holder of the lock, and it alone. The lock's `serving` says who should have the address, and is written before anything moves |
| The holder's action | `ingress-standby serve <instance>` when it stages and holds, `rest` when it releases. The decider is a dynamic user: a root helper on a socket does it, and knows only this machine's cold instances |
| A bad standby | One whose own `/ping` does not answer `serveGrace` (60 s) after it began to serve gives up the lock: the next takes over |
| Back | `return.after` (600 s) of a `quorum` of votes saying up. `return.auto = false`: only when asked. The provider moves the address first; the standby rests after that is confirmed |
| By hand | `floating-ip-<instance> status`, `standby` (move away and stay, before maintenance), `primary` (move back now), on any candidate |
| No cluster | The API server does not answer: no vote, no lock, nothing moves. The primary keeps serving |
| The health port | The primary's `/ping` port (the instance's own ports, base + 90) opens to the candidates' addresses only |

The addresses are written on a machine only while its instance serves.
On the primary they are there all the time.

Not covered:

- The primary answers the candidates but not the internet: nothing
  moves. The candidates see its `/ping`, not its clients.
- The primary dies and so do the servers' majority: nothing moves.
- A move drops the connections that are open, each way.

Proofs: `checks.floating-ip-decider` (votes, one alone, stale, a request,
the way back); nix-unit `floating-ip-ingress`; the suite
`floating-ip-ingress` (FI01 to FI09): three k3s servers and a primary,
with the mock provider moving the routes.
