# Review 2026-12-08, area C: public ingress (edge, floating-ip)

Reviewer C. Tree: `review-2026-12-08` = origin/main `a3e7653`. Read in
full: `services/edge/default.nix`, `lib/slots.nix`,
`services/floating-ip/default.nix`, `floating_ip/decider.py`,
`floating_ip/providers.py`, `specs/edge-ecmp.md`, `specs/floating-ip.md`,
the edge and floating-ip VM suites (verdict list), the contract rows
DP-S6, DP-F23..F30, DP-K21, DP-K22, L3, L9..L11. Also read: the edge
parts of `lib/kube-cluster` (devices, admission, source filter,
`frr.nix`), `lib/guards` (forward table), upstream facts (FRR, Cilium
XDP), `run-e.md`. No VM ran, nothing was built.

## Score: 76 / 100

The border is well built. It is stateless for entry traffic, has a
guard ahead of the reverse-path exemption, an allowlist, an MSS clamp
with an MTU assertion, BFD with `maximum-prefix`, a VRF with per-entry
reply tables, and slots that do not collide. Every clause I checked
has code behind it, and the proofs exist (all ids E01..E73 and
F01..F40 are in the suites). The weak side is the floating-ip decider's
timing during a move:

- two borders announce the anchor at once;
- the Lease age is stamped too early;
- a move that is still running outlives the fence;
- health ignores the uplink.

Each one is small to fix. Each one can cost an entry minutes on Robot.
L9 (flow resets) is treated as fixed by FRR. I think it can be solved
now with a mirror table.

## Prior items 12, 13, 14, 16 (PR #66): checked

- 12 decider: done.
  - The anchor is re-asserted every tick (`Anchor.reassert`, `tick()`).
  - A failed move keeps the entry while `here` is non-empty (`:419`).
  - The provider gets `FLOATING_IP_DEADLINE` = timeout − 3 s.
  - Times use the monotonic clock, and the Lease expires on local
    observation (better than a skew margin).
  - Non-JSON output is handled (`parse_target`).
  - New defect in the new code: C2.
- 13 edge router-id, no-backend assertion, pref-50 rule and masquerade
  limited to the self link, `uplink-new`: done. The comment's claim that
  the router id "depends on the border's name only" is loose (C12).
- 14 slots: done. The anchor pool is /16 (65,024 slots), there are
  2^20 tables, and `slot` pins. The text in `lib/slots.nix` and §10
  is now right.
- 16 edge allowlist: done. It is stateless, ICMP errors pass, a
  translated entry is matched on `public6` before the rewrite, and
  empty lists or ports on portless protocols are eval errors.

## Findings

### C1 Two borders announce an entry's anchor during a move: replies split for the whole move

- Aspect: safety. Severity: high on Robot, medium on Cloud.
- Evidence:
  - `decider.py:408` holds the anchor before `move` ("about to move the
    address here").
  - The old holder releases only when `placedOn` names another node
    (`:380-381`).
  - The new holder clears `placedOn` when it acquires (`:365`, written
    `""`). It writes itself only on its first renew after a
    successful move (`:342`).
  - The backends' fabric instance has `bgp bestpath as-path
    multipath-relax` and FRR's default eBGP ECMP width
    (`lib/kube-cluster/frr.nix:369-374, 441`). Each border has its own
    ASN, so a backend ECMPs the anchor over both borders.
  - The per-entry `default via <anchor>` then hashes replies over both
    borders (run E12 showed exactly this ECMP default).
- Why it matters:
  - In the "holder alive but unhealthy" case (F30 path, a lost uplink,
    a rollout that drained the border), the provider still routes the
    entry to the old border. Meanwhile about half of the flows get
    their replies from the new border's uplink, with the floating
    address as source.
  - On Hetzner Robot this lasts the 90 to 110 s switch. Robot's source
    filtering is unknown (doc check C2), and if it filters, those flows
    die.
  - DP-K22 says "never has two holders". That holds for the Lease, not
    for the entry.
  - E11 is hand-sequenced (hold, move, release in one step). F30/F31
    count moves and holds, not failed requests during the move.
- Fix: a staged anchor.
  - The new holder announces the anchor as a backup before its move:
    a second dummy, or a route tag, mapped to an AS-path prepend in
    `EDGE-OUT`, so it does not join the backends' multipath.
  - After the provider confirms, it announces the anchor plainly.
  - The old holder withdraws when `placedOn` names another node, as
    today.
  - State the overlap in DP-K22 and L11.
- Confidence: verified by reading (ordering and ECMP config). The
  impact needs a probe:
  - Boot the floating-ip suite with the mock `move` delayed 20 s and
    the provider's anti-spoofing on.
  - Run a request loop through F30's move. Count failures and print
    `ip route show table <entry table>` on a backend during the move.

### C2 The Lease age is stamped at tick start, before the health check, so a slow health check shortens the takeover margin

- Aspect: safety. Severity: medium.
- Evidence:
  - `decider.py:305` sets `t = self.sys.clock()`.
  - `:307` `healthy()` runs `kubectl` (run timeout 8 s, request
    timeout 5 s) and then two `vtysh` calls (8 s each).
  - `:317` reads the Lease, and `:329` sets `self.observed_at = t`.
- Why it matters:
  - The observer records the Lease as seen up to ~20 s before it
    actually read it, so it expires the Lease early.
  - The safety margin is `duration − renewDeadline` = 5 s by default.
    A health check slower than that (slow API, busy FRR: exactly the
    degraded case) lets a candidate take over while the old holder
    still believes it may act. That breaks DP-K22's "never has two
    holders" in the acting sense.
  - The holder side is already conservative: `last_renew = t` is
    before its write.
- Fix:
  - Take the clock right after `read_lease()` returns and use that for
    `observed_at`.
  - Add a `decider_test` case where health takes 6 s, with a control.
- Confidence: verified by reading.

### C3 A move still running outlives the fence; the new holder checks again only after `verifyEvery` (300 s)

- Aspect: safety. Severity: medium.
- Evidence:
  - The provider call is bounded by `provider.timeout` (30 s; Robot
    needs >110) at `decider.py:200, 409`.
  - It can start up to `renewDeadline` (10 s) after the last renew
    (`:388, :405`).
  - `place()` skips an address verified within `verify_every`
    (`:391`).
- Why it matters:
  - The old holder's move can land after the new holder's move: the
    API serialises actions, and hcloud keeps a running action after
    exit 75.
  - The address then points at a fenced border. That border releases
    its anchor once `placedOn` names the new holder. Entry packets
    then arrive at the fenced border, and replies leave by the new
    holder.
  - This lasts up to 5 minutes, until the new holder's next verify.
- Fix:
  - After acquiring, and after every own move, read `holder` once more
    at `now + provider.timeout + margin` (one extra GET, which fits
    Robot's budget).
  - A border that is not the holder and finds in its fenced or
    non-holder path that the provider points at it should log loudly.
    It could also keep its anchor until the holder re-moves.
- Confidence: verified by reading. Probe: in the mock, delay the
  assign action past the Lease duration, then kill the holder's API
  access mid-move.

### C4 Border health ignores the uplink and the drain

- Aspect: safety and design. Severity: medium.
- Evidence:
  - `decider.py:154-160`: health is node Ready plus FRR BGP routes in
    VRF `edge`.
  - The routed-fabric `drained` option and `fabric-drain`
    (`services/routed-fabric/default.nix:126, 1334-1360`) drain only
    the fabric instance. The border's edge instance and the decider do
    not see them.
- Why it matters:
  - On Hetzner the fabric commonly runs on a private network, apart
    from the public uplink. A border whose public link or provider
    gateway is dead stays Ready and keeps its BGP paths, so it keeps
    the floating address. The entry is down until a human acts.
  - Planned maintenance (drain, then reboot) also never moves the
    address first. The reboot then costs the full failover (L11: about
    2 min on Robot) instead of a planned move.
- Fix:
  - Add to health: the uplink is up, and the gateway's neighbour is
    reachable from table 4300 (`ip neigh` state, or a 1 s
    `arping`/`ping -I edge <gateway>`).
  - Treat a drained member (persistent `drained` or the running
    graceful-shutdown) as unhealthy.
  - Amend `specs/edge-ecmp.md` §4 item 10 and the DP-K22 health text.
- Confidence: verified by reading.

### C5 The members' underlay addresses are not inside sources on the border or on the edge tunnels

- Aspect: security. Severity: medium (suspected).
- Evidence:
  - The border guard's sources are `insideRanges` (fabric pools,
    pod/Service CIDRs, origins, tunnel/anchor pools) plus own entries
    (`edge/default.nix:429-440, 641-642`).
  - The kube `insideSources` used as the source-filter deny set on
    outside Cilium devices (`ei-*`) adds each member's node address,
    which is its fabric loopback, not its underlay endpoint
    (`lib/kube-cluster/service.nix:542-556, 1398-1400`).
  - Cilium gives `reserved:host` to every local address of a node,
    including its uplink address.
- Why it matters:
  - A SYN from the internet with a forged source (the backend's own
    underlay address) for an entry passes the border. It passes the
    `ei-*` admit list, which checks the destination only. Cilium
    `bpf_host` DNATs it to the local pod with identity `host`.
  - The `host` identity is allowed by default (allow-localhost) and
    bypasses CNP `fromCIDR`/world rules on public backends. It is
    blind (the reply goes to the host), but it is an identity
    confusion.
  - E30 forges pod, loopback and tunnel sources only.
- Fix: add every edge machine's underlay endpoint (`underlayOf`, the
  border's uplink addresses) to the guard's inside set. Add every
  member's underlay endpoints to kube `insideSources` for outside
  devices.
- Confidence: suspected; needs a probe. In `<distro>-edge`, phase E30,
  forge `saddr = beta's underlay address` toward the entry. Watch
  Hubble's source identity at the pod, and whether a CNP that allows
  only one world CIDR is bypassed.

### C6 L9 (flow resets on a backend change) can be fixed now with a mirror table

- Aspect: design and performance. Severity: medium.
- Evidence:
  - L9 and §7 say zebra reverts a helper's change to a next-hop group
    "that a route it knows uses" (upstream facts, FRR 10.7.1, H8).
  - Measured resets: 4-13 of 24 (pods), 14-18 of 30 (host backends).
- Why it matters:
  - Every rollout, scale event and node reboot cuts flows on backends
    that did not change. This is the largest quality gap against "the
    best possible way" to spread ingress.
- Fix (design proposal):
  - A small helper watches the kernel routes zebra writes in table
    4300 (`ip monitor route table 4300`, event-driven, no FRR API).
  - It mirrors each entry route into table 4301. Table 4301 belongs to
    no VRF, and zebra never reads it.
  - Each mirrored route uses a resilient next-hop group in a high id
    range (`type resilient buckets 512 idle_timer 30`).
  - A rule `iif <uplink> to <entry> lookup 4301` at pref 899, ahead of
    the 900 rule, so a missing mirror falls back to 4300.
  - Result: a joining backend takes only idle buckets (no cut), and a
    leaving backend moves only its own flows.
  - BFD withdrawal still lands at once, because the helper reacts to
    zebra's delete.
- Confidence: suspected; needs a probe. Repeat H8 with the helper: 30
  long flows, a backend joins and leaves, count resets. Target: 0 on
  join, at most the leaver's share on leave. Also measure the BFD
  bound (E60).

### C7 Entry, public pool and floating address are declared separately, unchecked

- Aspect: usability and safety. Severity: medium.
- Evidence:
  - `edge` reads `kube_cluster` only for pod and Service CIDRs
    (`edge/default.nix:265-272`), never the pools, although the export
    carries `pools.<n>.public` (`kube-cluster-interface.nix:176`).
  - `specs/floating-ip.md` §9 says the pool is declared by hand.
  - floating-ip `addresses` is not checked against the entry's
    prefixes (`floating-ip/default.nix:38-41, 179-182`).
- Why it matters: each mismatch fails silently.
  - A public pool with no entry: the fabric carries no route and the
    border no steering, so the Service gets an address nobody reaches.
  - An entry with no public pool: no backend's Cilium announces it
    (`EDGE-LOCAL`), so the entry is refused (E20 behaviour), and every
    floating-ip candidate is unhealthy forever.
  - A floating address outside the entry: the provider moves an
    address the border does not steer.
- Fix: assertions.
  - Every entry address lies in a `public` pool of a cluster of the
    instance's backends.
  - Every public pool block is covered by entries.
  - Each floating-ip address lies in (v4) or overlaps (v6 /64) the
    entry's prefixes.
  - Or derive the pool from the edge export: one declaration.
- Confidence: verified by reading.

### C8 Robot settings: timeout default below the stated need, and no own rate limit

- Aspect: usability and safety. Severity: low-medium.
- Evidence:
  - `provider.timeout` defaults to 30 (`floating-ip/default.nix:69-73`)
    while the description and §8 say Robot needs >110. There is no
    assertion.
  - `FENCED_CHECK_EVERY = 60` (`decider.py:67`): every non-holding
    candidate asks the provider every minute while the cluster API is
    down (`:291-302`).
  - `MAX_BACKOFF = 30` (`:69`): a failing move retries with a GET and
    a POST every 30 s.
  - `specs/floating-ip.md` §4 item 7 promises "its own rate limit under
    the provider's". Not built.
- Why it matters:
  - Robot allows 100 GETs and 50 POSTs an hour per account. Two
    fenced candidates already need 120 GETs an hour, so the account is
    rate-limited exactly when a move may be needed.
  - If Robot's POST blocks for the switch, a 30 s kill turns every
    move into retries and `FAILOVER_LOCKED`.
  - Whether Robot's POST blocks or returns at once is itself
    unverified. The decider treats "returned" as "done" (C1, C3).
- Fix:
  - Per-kind defaults: hrobot gets timeout 150, fenced check 600 s,
    backoff cap 300 s. Or an assertion that `kind == "hrobot"` implies
    `timeout > 110`.
  - A small per-instance call budget in the decider.
  - A field check: does `POST /failover` block?
- Confidence: verified by reading. The Robot behaviour is a field
  check.

### C9 The decider runs as unsandboxed root holding a project-wide cloud token

- Aspect: security. Severity: low-medium.
- Evidence:
  - `floating-ip/default.nix:257-272`: no `User`, no hardening.
  - An operator's `provider.command` runs as root too.
  - Every candidate holds the token through a shared var (`:243-253`).
  - A Hetzner Cloud token is project-wide read/write (it can delete
    servers). A Robot web-service user is account-wide.
- Why it matters: a compromised border, or a provider program with a
  bug, gets the whole project and the node's kubelet identity.
- Fix:
  - Hardening: `NoNewPrivileges`, `ProtectSystem=strict`,
    `ProtectHome`, `PrivateTmp`, `CapabilityBoundingSet=CAP_NET_ADMIN`,
    `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK`,
    `SystemCallFilter=@system-service`.
  - Run the provider under `systemd-run --pipe -p DynamicUser=yes` or
    in a socket-activated helper unit that alone has the credential.
  - State in the spec: keep the floating IP and its candidates in a
    dedicated hcloud project.
- Confidence: verified by reading.

### C10 Two BGP sessions and two BFD sessions per edge tunnel

- Aspect: efficiency. Severity: low.
- Evidence:
  - The neighbours are rendered per family (`edge/default.nix:483-490,
    548-554`).
  - Both ends already carry `fe80::1/64` and `fe80::2/64` (`:800,
    :831`).
- Why it matters: the number of sessions and BFD sessions is
  4 × borders × backends. One MP-BGP session over the link-local
  (RFC 8950, `neighbor eo-… interface`) carrying both families halves
  it. On the border a v4 route via a v6 next hop on an L3 WireGuard
  link is plain.
- Fix: one session per tunnel with extended next hop. Keep per-family
  BFD only if one session hides a family-specific failure, which a
  WireGuard tunnel does not have.
- Confidence: suspected; needs a probe. On the backend, staticd's
  recursive `default via <anchor>` when the anchor is learned with a
  v6 next hop, and Cilium's second lookup.

### C11 Health is counted per node, not per backend: uneven spread

- Aspect: design. Severity: low.
- Evidence: an ECMP path per announcing backend node (`maximumPaths`
  16, `edge/default.nix:117, 516`). Cilium announces per node and
  carries no endpoint count.
- Why it matters: a node with one pod gets the same share as a node
  with ten (L3 / ETP Local). For an ingress DaemonSet this is fine.
  For a Deployment it overloads small nodes.
- Fix: state it in L3 and in the spec's recommended shape: a DaemonSet
  on backend nodes. Optionally later: weighted ECMP with FRR's
  link-bandwidth community (`bgp bestpath bandwidth`), from a node
  label.
- Confidence: verified by reading.

### C12 Small text drift

- Aspect: usability. Severity: low.
- Evidence and fixes:
  - `edge/default.nix:303-306`: the comment says the router id
    "depends on the border's name only". It is a probed slot over all
    borders (`slots.allocate`, `:307-311`), so a colliding new border
    can move it and reset sessions. Say so, or allow a pin.
  - `:105` and `specs/edge-ecmp.md` §10 say "10.251.0.1 to
    10.251.254.255". `addressAt (1 + slot)` with 65,024 slots ends at
    10.251.254.0.
  - `specs/floating-ip.md` §4 item 4b names the annotation
    `floating-ip.clan.lol/placed-on`. The code uses data key
    `placedOn` (§9 is right).
  - DP-F27 says "a border holds no state for entry traffic". A
    `translated` entry is tracked (`edge/default.nix:410-412`), so the
    row should say so. Better: a stateless prefix rewrite. nft has no
    stateless NPTv6, so state the limit.
  - DP-S6 counts "the entries" as inside. The guard takes only this
    border's own entries as sources (`:641`). A source forged as
    another border's entry passes. Its reply is dropped by the shared
    forward table (no tunnel-to-tunnel pair), so it is harmless.
    Align the text or add `entryRanges`.

## Contract drift

| Row | Drift |
|---|---|
| DP-K22 | "never has two holders": true for the Lease. Not true for the entry's anchor during a move (C1). It can also break in time under a slow health check (C2) or a move still running (C3). The health text lacks the uplink and the drain (C4). §4 item 7 "own rate limit" is not built (C8). |
| DP-F24 | "a floating entry moves with at most a few failed requests" is proven with a hand-sequenced move (E11), not with the decider's ordering (C1). |
| DP-F27 | It omits that `translated` entries are tracked (C12). |
| DP-S6 | "the entries" means own entries in code. The underlay addresses of members are not inside (C5, suspected). |
| L9 | "cannot be added beside FRR" is stronger than H8 shows: a mirror table zebra does not know is untested (C6). |
| L11 | It should name the double-anchor window and Robot's unknown POST semantics (C1, C8). |
| DP-F23, F25, F26, F28, F29, DP-K21 | Status and proof text match the code and the suite ids. |

## Design judgement: spreading ingress

- **Per-entry VRF, BGP over edge tunnels, L4 hash: keep it.**
  - It is stateless on the border, keeps the client source end to end
    (no NAT, ETP Local), and handles any protocol.
  - It is driven by Cilium's own announcement. Cilium announces only
    when a ready local endpoint exists (ETP Local), so health is
    endpoint readiness carried to the border, with BFD for dead nodes.
  - The alternatives are worse:
    - IPVS or a Maglev L4LB on the border needs state, or DSR
      encapsulation that backends must undo. It breaks DP-F27 or adds
      a second LB.
    - Cilium DSR (geneve or IPIP) needs the border's uplink to be a
      Cilium device or a standalone Cilium L4LB, and Cilium's
      ICMP/PMTU gaps (L10) remain.
  - Its one weakness is the reset on a backend change (C6). That
    weakness is fixable.
- **Readiness.** Whether Cilium 1.20 keeps announcing during graceful
  termination (serving but terminating endpoints) decides whether
  rollouts drain or cut. Worth one probe beside C6: a pod with a
  `preStop` sleep and a long flow, watching the border's paths.
- **MSS clamp and MTU.** The values are right. The eval assertion
  against the smallest tunnel is good. The clamp covers TCP only, and
  UDP is a stated limit (L10).
- **Tunnel cost.** Every public packet is encrypted between border and
  backend. That is the border's main per-packet cost. It is justified
  on an untrusted underlay. On a private provider network a plain
  encapsulation would do, but it is not worth a second mode now.

## Good things to keep

- The entry path is stateless (`notrack` both ways). Forwarding is
  allowed by link pair in the shared table, with no tunnel-to-tunnel
  pair, so the border can never be a relay.
- The border guard at −310, ahead of the reverse-path exemption, with
  a translated entry judged on `public6`.
- The allowlist as per-entry chains named by hash, with ICMP errors
  always passing.
- Per-entry reply tables owned by zebra. The blackhole floor at
  distance 250 is FRR's, not the kernel's (DP-F25). The 940 inside
  rules replace throw routes, with no IfState/zebra split ownership.
- `edge-entry hold` is idempotent and also removes stale anchors.
  IfState's ownership registry leaves floating anchors alone.
- Slots: deterministic over the set of names, never an eval error on a
  collision, large pools, optional pins, and assertions that would
  catch an allocator bug.
- The router id comes from the border, so a backend change resets
  nothing. ASN clash assertions keep the sessions eBGP.
- The `EDGE-LOCAL` AS-path filter: a backend re-announces only what
  its own Cilium announced, so the announcement follows a ready local
  endpoint.
- The decider's fail-static paths:
  - the Lease is a ConfigMap with `replace` (resourceVersion) because
    of NodeRestriction;
  - takeover grace after the candidate's own read failures;
  - the incumbent first;
  - an unhealthy holder never moves;
  - health is read from FRR, not the kernel.
- The provider contract with a deadline below the kill, and mock
  contract checks for both providers.
- The kube side: ETP Local enforced by a mutating policy plus
  validation for every LoadBalancer. The border's uplink is refused as
  a Cilium device at eval.
