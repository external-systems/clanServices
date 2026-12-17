# Troubleshooting

Keyed by what you see: the message a unit writes to the journal, or the
symptom. `<distro>` is `k3s` or `rke2`, `<instance>` the cluster's
instance name. Read a unit's messages with
`journalctl -u <unit> -o cat`.

## Where to look first

| Area | Unit or command |
| --- | --- |
| Host network (netif) | `journalctl -u ifstate -o cat` (lines start `netif-apply:`); `netif-guard status` |
| Guards (forward table, source filter, lockdown) | `journalctl -u clan-guard-verifier -o cat`; `nft list tables` |
| Fabric | `vtysh -c 'show bgp summary'`, `vtysh -c 'show bfd peers'`, `wg show` |
| Bundle writer (the `clusterInit` server) | `<distro>-<instance>-bootstrap-apply`, timer `<distro>-<instance>-bootstrap-repair` |
| Guards keeper and drift report (every server) | `<distro>-<instance>-guards` (timer, every 5 minutes) |
| Guard policy files (every node) | `<distro>-<instance>-static-policies`, directory `/var/lib/clan-cnp` |

## BGP session down

`show bgp summary` shows a neighbour that is not `Established`.

- **`Idle (PfxCt)`**: the neighbour sent more routes than the contract
  allows, and FRR tore the session down (DP-F5). It retries after five
  minutes. A fabric session counts at most 1024 LoadBalancer routes per
  cluster and family; the pool budget makes that unreachable from
  Services, so a flood means a neighbour announces what it should not.
  Find it in `show bgp neighbors <peer>` and fix that machine.
- **`Active` or `Connect`** and `wg show` has no recent handshake on the
  link: the WireGuard link is down. Check the peer's endpoint (an IP
  literal), the underlay route to it, and that the UDP port is open on
  the underlay.
- **Established, but BFD down or flapping**: often an MTU problem.
  WireGuard's MTU is the underlay MTU minus 80 (floor 1280). A cloud
  underlay of 1450 needs `underlayMtu = 1450` or a netif link with that
  `mtu` or `pathMtu`.
- **The node's own session to Cilium (`::1`)** is down: check the Cilium
  agent on that node (`kubectl -n kube-system get pods -o wide`).
- **A drained member** (`drained = true`, or `fabric-drain on`) keeps its
  sessions up but sends traffic elsewhere (graceful shutdown).

## `guard missing (...): lockdown loaded`

From `clan-guard-verifier`. A guard of this machine is gone or changed:

- `guard missing (table <name>)`: an nftables guard table is missing;
- `guard missing (table <name> changed)`: its rules differ from what the
  last load recorded;
- `guard missing (source filter)`: see the next section.

The machine is closed: the table `inet clan-lockdown` drops input and
forwarding, but every port sshd listens on stays open, so you can still
deploy. The verifier reloads nftables at once (at most every 5 s). When
every guard is back it logs `guards back: lockdown lifted`.

If the lockdown stays:

- `nft list tables` shows which table is missing;
- `systemctl status nftables` shows why it does not load (a rule another
  module added that fails);
- a hand-edited guard table is put back by the reload; do not edit them.

## Source filter missing

`guard missing (source filter): lockdown loaded`, and
`clan-source-filter: not first on <links>` or
`clan-source-filter: the program is not loaded`.

The tcx source filter must be the first program on the ingress of every
outside link (DP-S1). The verifier attaches it again at once; when it
succeeds it logs `source filter attached again` and lifts the lockdown.
If it does not:

- another tcx program was attached in front of it (a tool or an
  experiment): remove that program;
- the link came up after boot: the verifier attaches within two seconds;
- `clan-source-filter hits` prints what the filter dropped, by source.

## `GUARD COPY MISSING`

From `<distro>-<instance>-guards` on every server:
`GUARD COPY MISSING: configmap kube-system/clan-guards is not in the cluster`.

Someone deleted the guard copy. No guard can be restored and no Cilium
drift is judged until it is back (limit L2). The writer stores it again
at its next apply: within 5 minutes (the repair timer). Now: restart
`<distro>-<instance>-bootstrap-apply` on the `clusterInit` server, or
deploy it.

## `GUARD DOES NOT HOLD`

From `<distro>-<instance>-guards`. A dry-run that a guard must refuse
was admitted: a NodePort Service, a pod with a Cilium annotation, a pod
with a `hostPort` in `kube-system`, on rke2 a `HelmChart`; or a
LoadBalancer without ranges did not come back with the default ranges
and `externalTrafficPolicy: Local`. Or the node's policy files in
`/var/lib/clan-cnp` are missing.

- The keeper first puts back a missing or edited guard from the copy
  (`GUARD RESTORED from the guard copy: ...`) and tries for 20 s. A
  message after that means the guard did not come back.
- `kubectl get validatingadmissionpolicies,validatingadmissionpolicybindings`
  and `kubectl get mutatingadmissionpolicies` show what exists.

## `GUARD RESTORED`

Not an error: someone deleted or edited a guard object (an admission
policy, a binding or a guard policy), and the keeper put it back from
the copy. Find who in the API server's audit log
(`/var/lib/rancher/<distro>/server/logs/audit.log`).

## `CILIUM DRIFT`

From `<distro>-<instance>-guards` on every server:
`CILIUM DRIFT (the clusterInit server repairs it at its next apply): ...`

A safety key of `cilium-config`, or a BGP, LB-IPAM or pod pool object,
differs from the copy the writer stored, in two runs in a row. Cilium is
Nix-owned (D43): a hand edit, a GitOps tool or a `helm upgrade` changed
it.

- The writer's repair timer puts it back within 5 minutes. The report
  touches no traffic and fails no deploy.
- If it comes back, something keeps writing the object: find the field
  manager in `kubectl get <object> -o yaml --show-managed-fields`, and
  stop it. Change Cilium in the inventory instead.
- The monitoring server alerts on it (`clan_cilium_drift_reports`).

## `WRITER CONFLICT`

From `<distro>-<instance>-bootstrap-apply`:
`WRITER CONFLICT: the writer Lease kube-system/clan-writer-<instance> is held by <server> until <time>; this server applies nothing.`

Two servers think they are `clusterInit`. Only one writer applies at a
time. This happens while `clusterInit` moves:

- deploy the old `clusterInit` server first: its units stop and release
  the Lease;
- if it is gone for good, the Lease expires on its own (15 minutes),
  and the new writer takes it.

See [Upgrades: the bundle writer](../guides/upgrades.md#the-bundle-writer).

## `ADMIN CERTIFICATE EXPIRES`

From `<distro>-<instance>-guards`: the admin kubeconfig expires within
30 days. Run
`clan vars generate --regenerate --generator kube-admin-kubeconfig-<instance>`,
commit, deploy the servers (the `clusterInit` server last). The new user
is bound to `cluster-admin`; the old certificate loses its rights. See
[Secrets](../guides/secrets.md).

## The bundle is not applied

`<distro>-<instance>-bootstrap-apply` is `failed` (`systemctl --failed`).
It retries from 10 s to 2 minutes, at most 12 starts an hour, then
stays failed. Its journal names the object the API server refused. After
the fix, `systemctl restart <distro>-<instance>-bootstrap-apply`.
Only the `clusterInit` server has this unit.

## LoadBalancer address pending

`kubectl get svc` shows `<pending>` under `EXTERNAL-IP`.

- **No pool label.** A Service gets an address only from the pool it
  names: `metadata.labels: {clan.lol/pool: <pool>}`. There is no Node
  IPAM.
- **Wrong class.** It needs `loadBalancerClass: io.cilium/bgp-control-plane`.
- **The pool is full.** `kubectl get ciliumloadbalancerippools` shows
  the free count. A pool never gives out a CIDR's first or last address,
  so a /28 serves 14. Grow the pool in the inventory, within the budget.
- **A requested address** (`lbipam.cilium.io/ips`) outside the pool is
  refused at create:
  `a requested address must lie in the pool the Service names with the label clan.lol/pool`.
- `kubectl get svc <name> -o yaml` shows the reason in
  `status.conditions`.

Messages at create time, from the admission policies:

| Message | Fix |
| --- | --- |
| `type NodePort answers every source: use type LoadBalancer ...` | Use type LoadBalancer with ranges |
| `a LoadBalancer Service must set loadBalancerSourceRanges` | List the sources (without, the default is the pod CIDRs) |
| `every loadBalancerSourceRanges entry must lie inside the cluster's allowed sources ...` | Add the range to `serviceSources.allowed`, or use a pool with `public = true` |
| `... is the ClusterMesh API server's address: only kube-system/clustermesh-apiserver may request it` | Request another address |
| `a hostPort answers every source on every node address, ahead of the firewall ...` | Use a LoadBalancer Service |

At evaluation, a pool budget error reads
`... pools hold more than 1024 addresses ...`: a cluster's private
pools together (the fabric pool included), and its public pools
together, hold at most 1024 addresses per family (DP-F5). Use smaller
blocks (an IPv6 /118 holds 1024).

## Reached from a node but not from outside

The address answers on a node but not from a client:

- the backend pods lack `clan.lol/outside=allow` (pod or namespace
  label): the pod guard refuses `world`;
- the client is not in the Service's `loadBalancerSourceRanges`;
- a public Service: the edge entry's `allow` list does not name the
  port, or the public pool is not inside an entry.

## Cilium agent pod does not start

`kubectl -n kube-system describe pod cilium-...` shows
`MountVolume.SetUp failed for volume "static-cnp" : hostPath type check failed: /var/lib/clan-cnp is not a directory`.

On purpose: the agent never runs without the guard policies on disk
(closed, not open). The unit `<distro>-<instance>-static-policies`
writes them before the distro starts. Check it:
`systemctl status <distro>-<instance>-static-policies`. On a machine
with network modes, the cluster's units run only in its modes.

## First deploy onto a running machine

Two things a `switch` cannot do on a machine that booted another
system (a cloud image, then `clan machines update`). Both are fixed by
one reboot after the first deploy. Seen on Hetzner Cloud, 2026-12-17.

| Sign | Cause | Next |
| --- | --- | --- |
| `clat.service` restarts: `modprobe: FATAL: Module jool_siit not found in directory /run/booted-system/...` | Jool is a kernel module of the new system; the booted system has none | Reboot |
| `netif-apply: declared physical links missing after IfState apply: <link>`, then `unverified.`; the NIC is down and has no address | A link with `match.path` gets its name from udev at boot. Until then the NIC has its old name, the new configuration does not find it, and the old addresses are gone | Reach the machine by another link (a private network) and reboot. Deploy a machine's only link this way only when you have that second way in |

## netif rolled back

`journalctl -u ifstate -o cat`, a line that starts with `netif-apply:`:

| Outcome | Meaning | Next |
| --- | --- | --- |
| `committed.` | Every address, route, gateway and target answers | none |
| `rolled-back.` | This generation's network failed its checks; the last good network is applied again and answers. The generation is marked bad and not tried again until it changes | Fix the configuration and deploy, or `netif-guard retry` |
| `still-rolled-back.` | The same bad generation; it is not tried again | As above |
| `rolled-back-unclean.` | Rolled back, but the apply of the last good network was not clean | Read the lines above it |
| `undecided.` | Both this generation and the last good one fail: the fault is outside | `netif-guard-retry.timer` tries again; for a planned move set `clanServices.netif.guard.replaces` |
| `unchanged-unproven.` | Nothing changed and the checks fail: the fault is outside this machine | The retry timer proves it again |
| `unverified.` | Nothing rolled back; the network stays as applied | Read the reason on the line |
| `rollback-failed.` | The last good network could not be applied and does not answer | Console access; the line names the state |

The failing check is named on the line (a gateway, an address, a
target). `netif-guard status` prints the active, last good and bad
networks. See
`specs/netif.md` N25 and N51.

## Still stuck

- The contract says what each part promises:
  [Data plane contract](../architecture/data-plane-contract.md).
- The verified upstream behaviour:
  [Verified upstream facts](upstream-facts.md).
