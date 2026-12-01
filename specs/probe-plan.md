# clanServices: probe plan (before part 2)

The owner's rule: every probe is closed before any build starts. This
file lists the probes and the rules for running them. Results go to
`specs/evidence/2026-11-30/`. When a probe closes, update its clause's
status in `specs/data-plane-contract.md`.

## 1. Rules

Record, so nothing is lost:

- After EVERY VM run: write the result to
  `specs/evidence/2026-11-30/<run>.md` (what ran, the verdict, the
  `FINDING` lines), save the raw summary as `<run>-<n>.txt`, then
  `git add -A`, commit and push. Do this before starting the next run.
- Prototype code lives on the branch `probes-2026-11-30` (worktree
  `~/external-systems/.worktrees/clanServices/probes-2026-11-30`, made
  from `data-plane-contract`). Commit and push it after every change.
  It never gets a PR. Also save `git diff data-plane-contract` as
  `<run>.patch` in the evidence folder when a run closes.
- A probe that fails is a fact. Record it and a fix prototype. Do not
  fix service code on `data-plane-contract`.

Hang-proof, so no time or tokens are wasted:

- Every shell command gets a hard limit: `timeout 55m <cmd>` for a
  suite, `timeout 10m` for an evaluation, and the tool's own timeout.
- Never write a loop that waits (`while`, `until`, `pgrep`, `sleep` in
  a loop). Start a long command in the background and let the harness
  report its exit. A waiter that must exist has a deadline and a
  maximum count.
- A suite has its own 45 minute limit. If a run ends by a timeout,
  record "timeout" as the result. Never wait for it again.
- The same error twice in a row is a stop: record it, skip the probe,
  go on with the next. Never retry a third time.
- An infrastructure error (builder unreachable, store error, usage
  limit) is not a probe result. Record it, check `ssh` reach once with
  `timeout 20 ...`, and stop the session if the builder is down.
- No subagents unless the owner says so.

Parallel, to save wall time:

- `vm-test` takes one suite per call. Start up to 3 suites at once,
  each as its own background command:
  `timeout 55m devenv shell -- vm-test <suite> --remote --rebuild --quiet`.
  The budget on euc-hel-0 is 24 vCPUs and 96 GiB for all running VMs;
  an evaluation needs about 3 GB on this machine.
- `vm-test --check <suite>` before the first boot of a new suite.
- A suite that fails beside others is rerun ALONE before the failure
  counts. A pass alone after a failure under load is a pass with a
  warning.
- A `CACHED` result booted nothing. Use `--rebuild`.

## 2. Runs

Order: A to C (existing prototypes, cheap), D and E (efficiency), F to
I (new fixtures). Runs with no shared machines can go side by side.

| Run | Probes | Use case | Starts from |
| --- | --- | --- | --- |
| A. rke2 sender truth | 1. Every sender-truth fix on rke2. 2. A LoadBalancer control after a Cilium agent restart, 10 repeats (a flake or a gap?). | UC1 | `2026-11-29/probe2-sender-truth.patch` |
| B. rke2 lifecycle | 3. `rke2-decider` (exists, never booted). 4. ClusterMesh between two rke2 clusters under the CIS profile, with the mesh fix. | UC1 | `2026-11-29/probe2-kube-guards.patch` |
| C. Forward table, fail closed | 5. Fabric fail-closed on a kube node. 6. The forward table on a router and on a gateway. 7. The router as an rke2 node. | UC1, UC2 | `2026-11-29/probe2-fabric.patch`, `probe2-gateway.patch` |
| D. FRR | 8. A full FRR restart: hitless or not, 20 repeats. 9. Idle quiet: 0 BGP updates in 10 minutes, a CPU baseline. 10. One flow keeps one path; a spine cut moves it within the BFD bound. | all | `probe2-fabric.patch` |
| E. Paths | 11. The hop-count matrix equals the graph's shortest path. 12. Site locality with two spines: a same-site flow never shows on the far spine. 13. Full-size packets on every path. 14. One encryption, no encapsulation, BPF host routing in use. 15. Fabric against plain WireGuard, relative numbers. | all | new |
| F. Public ingress | 16. A mixed cluster: two machine classes, one IPv6-only. 17. A public IPv6 Service on a node's own subnet, `externalTrafficPolicy: Local`, source kept. 18. A floating address moved by hand: only the holder answers. 19. Metadata reach: host-network pod yes, ordinary pod no. | UC1 | new |
| G. Clients | 20. A leaf behind NAT on an unknown network, then roaming to a second. 21. `member`, `client` and `admin` leaves reach exactly what their level allows on a real cluster, a private LoadBalancer included. | UC3, UC4 | new |
| H. Modes, monitoring | 22. ~~A server boots "Kubernetes off"~~ (withdrawn: the mode is dropped, T9). 23. A non-node machine scrapes pods, kubelets and node metrics, and pods push to it, through a typed allowance. | UC5, UC6 | new |
| I. netif | 24. PREF64 and hop-limit attacks, with a custom sender. 25. A hostile LAN in a NetworkManager mode. | UC3, UC4 | `2026-11-29/probe2-netif.patch` |

Clauses each run feeds: A: DP-S1 to DP-S5, DP-K2. B: kube §9.1,
ClusterMesh. C: DP-F3, DP-H1, DP-K9. D: DP-F4, DP-F17, DP-F18. E:
DP-F13 to DP-F16, DP-F19, DP-F20. F: DP-K17, DP-K19, the `floating`
clause. G: fabric §7.1. H: N4 (changes), T10. I: DP-N clauses.

## 3. Not provable in VMs

Field checks, by the owner, after part 2: cloud CSI drivers on real
machines; AT&T prefix delegation on the home router; Jovian and
gamescope on the Steam Deck.

## 4. Done when

Every probe has a verdict line in `specs/evidence/2026-11-30/`, the
contract's statuses match, `fmt` and `check` pass, everything is
pushed, and the handoff names part 2 as the next step.

## 5. Round 3 (owner, 2026-11-30)

Decisions T14 to T25 (`specs/use-cases.md` §5.1, §5.2). Same rules as
§1. Results go to `specs/evidence/2026-11-30/run-q.md` and later letters. Not started
until the owner says go.

| Probe | What | Feeds | Size |
| --- | --- | --- | --- |
| (status) | Round 3 ran 2026-11-30 to 12-01; verdicts in `specs/evidence/2026-11-30/summary.md`, Round 3 | | |
| A | A pool of node addresses: `externalTrafficPolicy: Local`, a DaemonSet on 80 and 443, v4 and v6, a sharing key; a second owner of a port refused | DP-K21, T15 | must |
| B | LB-IPAM reach from the router and from outside, the source address kept | DP-K21 | must |
| N | The admission rules: no `Local` refused, a reserved port refused, an address outside its pool refused; each with an admitted control | DP-K21, T16 | must |
| J | BGP graceful-shutdown honoured by the peers; a two-spine drain loses nothing; a `fabric-drain` prototype unit at reboot | DP-F22, T18 | must |
| K | A kube node drain: the VIP is withdrawn; uncordon only with the marker | DP-F22, T18 | must |
| L | `admin` reaches ClusterIPs (`bpf-lb-external-clusterip` plus routes); `client` does not | DP-F21, T19 | must |
| M | A guest in a router zone with `fabric = true` reaches an allowed private LoadBalancer through the router at `client`; another zone and a non-allowed Service refused; the router's resolver answers | T20 | must |
| P | The small border for a routed public block (owned prefix plus return rule, no upstream BGP): `shared-bgp` VIPs reach and replies leave by the border | T25 | must |
| C | Round-2 fixes in their real form: the FRR `ExecStop` step; the link watcher reapplying one link | DP-F18, DP-F17 | should |
| F | MTU on smaller underlays (1450, 1460) and a jumbo underlay, T22 rule | DP-F16, T22 | should |
| G | rke2 with the T22 MTU | DP-F16 | should |
| H | netif sysctls on NetworkManager links (round-1 gap, probe 24) | DP-N | should |
| Q1 | `floating-ip` with the fake provider: the holder dies, the address moves to a healthy candidate with a ready pod; source kept | DP-K22 | should |
| Q2 | Cut the network between candidates: never two holders | DP-K22 | should |
| Q3 | Provider API down: the address stays; no flapping | DP-K22 | should |
| Q4 | Provider fidelity: research the hcloud and Robot APIs from their docs; the official `hcloud` CLI works against the mock; both providers pass the contract test | DP-K22, `specs/floating-ip.md` §7 | should |
| D, E, I | FRR ~5.5 s residual cause; DP-F20 re-measure after T22; probe 18 in round 1's order | DP-F18, DP-F20 | optional |

Shared fixtures where possible: A with B and N; J with K; L with M;
Q1 to Q3 in one suite.

## 6. Round 4: edge ECMP (owner, 2026-12-01)

The list and topology are `specs/edge-ecmp.md` §8 (E1 to E13, doc
checks C1 to C3). Same rules as §1.

Round 4 is done (2026-12-01): every E probe has a verdict (`specs/evidence/2026-12-01/run-e.md`); doc checks in `docs-c.md`, the Cilium research in `research-cilium-reply.md`.

## 7. Round 5: the review before part 2 (2026-12-01)

Done. Probes G, H and R: `specs/review-2026-12-01.md`,
`specs/evidence/2026-12-01/run-g.md`, `run-h.md`, `run-r.md`.
