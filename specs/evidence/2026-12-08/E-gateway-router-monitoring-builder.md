# E: gateway, router, monitoring, remote-builder, flake level

Reviewer E, 2026-12-08, tree `review-2026-12-08` = origin/main `a3e7653`.
Read in full: `lib/gateway/*` (nix and Python), `services/nat-gateway`,
`services/router`, `services/monitoring`, `services/remote-builder`,
`lib/host-service-interface.nix`, `lib/kube-cluster/host-services.nix`,
`lib/kube-cluster/fleet-checks.nix`, `flake-parts/contract.nix`,
`flake-parts/clan-tests.nix`; the hostile phases of the router and
remote-builder suites, and the monitoring verdicts. Nothing was booted.

## Score: 80 / 100

The edges are built with care. The translator is born guarded, judged
ahead of Jool and has a second layer under the guard. The router's
source check comes from the FIB. The deploy path is asserted from
sshd's real ports. The builder's sshd is sandboxed per instance. Most
proofs are honest: R13 and R15 now judge counters and the route view.

Points lost:

- the pool4 bound (I7, DP-G2) holds for UDP only: TCP lives 2 h in Jool
  (E1);
- the remote-write endpoint is the whole Prometheus API, so every
  pushing pod can read and write anything (E3);
- a router with a delegation breaks zones that have a static global
  prefix (E4);
- a few fail-open spots at fleet level (E6, E7).

## Findings

### E1. pool4 bound ignores TCP: one source /64 can fill the TCP pool

- Aspect: safety (availability of every client). Severity: high.
- Evidence:
  - `lib/gateway/nat64.nix:87-88`: `udpTimeout = 300; overBound = ... newFlowsBurst + newFlows * udpTimeout > pool4Ports`.
  - `nat64.nix:709-712` pins only `udp-timeout 0:05:00` and
    `icmp-timeout 0:01:00`. `tcp-est-timeout` is never set, so Jool
    keeps its default of 2 h.
  - `specs/gateway.md:200`: "so one source /64 cannot fill pool4 alone".
  - I7 (`gateway.md:471`) says the same. No text anywhere names TCP
    timeouts (grep `tcp-est` finds nothing).
- Why: the meter limits the RATE of new flows. The pool holds
  CONCURRENT mappings. A client can open TCP connections to an IPv4
  server it controls and keep them established. Each source port holds
  one pool4 port for 2 h. At the `default` rate (50/s, burst 200) the
  64 436 TCP ports are full in about 21 min. At `trusted` (200/s) they
  are full in about 5 min. Every other client then loses IPv4 TCP. The
  beacon stays up on purpose (`nat64-health.py:25`), so nobody fails
  over. DP-G2 ("a client cannot take a healthy gateway out of service")
  is false for TCP.
- Fix:
  - Bound concurrent flows, not rates: in `to_translator`, a meter with
    `ct count`, for example
    `ip6 saddr @default ct state new add @conn_default { ip6 saddr & ffff:ffff:ffff:ffff:: ct count over N } counter drop comment "nat64-conns-default"`,
    per tier and per custom client.
  - Make I7 an eval bound on `N` for all three protocols.
  - Also pin `tcp-est-timeout`, for example 30 min, and add it to
    upstream-facts.
  - Amend DP-G2 and I7 first.
- Confidence: verified by reading. The 2 h default is Jool's
  documented `tcp-est-timeout`. To measure it: in
  `nat-gateway-hostile`, one client opens held TCP connections at its
  `newFlows` rate to a fixture IPv4 server for 6 min with `trusted`
  limits. Then read `jool bib display --tcp | wc -l` and check whether
  a second client's TCP connect fails.

### E2. Gateway conntrack is not sized for a full pool4

- Aspect: performance and safety. Severity: medium.
- Evidence:
  - `nat64.nix:463,469,498-505,542`: the host tracks every translated
    flow twice. The IPv6 leg into `jool0` is tracked for the
    `ct state new` meters. The IPv4 leg is tracked for the masquerade.
  - No `nf_conntrack_max` and no conntrack timeout policy anywhere in
    `lib/` or `services/` (grep `nf_conntrack_`: empty).
- Why:
  - A full pool4 is about 193 k mappings, so about 390 k conntrack
    entries.
  - The kernel default on a 2-4 GiB VPS is 65 k to 262 k.
  - The host keeps a TCP entry 5 days (`tcp_timeout_established`).
    Jool drops the session after 2 h, so dead IPv6-leg entries pile up.
  - When the table is full the kernel drops every new flow: all
    clients, and the gateway's own connections (deploy, health). The
    per-/64 limits do not stop several clients from filling it
    together.
- Fix:
  - On a gateway, set `net.netfilter.nf_conntrack_max` and the bucket
    count from the pool size (at least 3 x 193 k).
  - Bind an nft `ct timeout` object to the `jool0` flows that matches
    Jool's (TCP established = `tcp-est-timeout`, UDP 300 s).
  - Or have host-tuning own the value and nat-gateway assert a floor.
- Confidence: suspected; needs a probe. Boot `nat-gateway-hostile`, fill
  pool4 from three clients, and compare `conntrack -C` with
  `nf_conntrack_max`. Grep the journal for `nf_conntrack: table full`.

### E3. Remote-write endpoint is the whole Prometheus API

- Aspect: security. Severity: medium.
- Evidence:
  - `services/monitoring/default.nix:159-162`:
    `endpoints.remote-write = { inherit (settings) port; ... }`. This is
    `port` 9090, the same listener as the query API (`:300-306`).
  - The suite's own control is
    `M10/M11/M12 the labelled namespace reaches the remote-write port ... "/-/ready"`
    (`services/monitoring/tests/vm/default.nix:409`).
- Why: every pod in a namespace labelled `clan.lol/to-remote-write=allow`
  in ANY watched cluster gets three powers:
  - It can read every series of the fleet through `/api/v1/query`:
    other clusters' kubelet, API server, etcd, WireGuard peers' public
    keys and allowed IPs, systemd units.
  - It can write series with any labels, for example a forged
    `cluster="other"` or `up` series. This breaks the integrity of
    alerting.
  - It can push unbounded cardinality and OOM the server.

  The spec's threat table (`specs/host-services.md` §9.2) treats the
  push path as "read what was pushed". The pods' own reach is wider than
  that.
- Fix: put a write-only front on its own port per cluster as the
  `host_service` endpoint.
  - It accepts only `POST /api/v1/write` and sets or overwrites
    `cluster=<name>`.
  - It caps the body and the rate (a small nginx or Caddy location, or
    a Prometheus agent or vmagent per cluster).
  - Prometheus 9090 then binds the server for Grafana and the owner
    only.
  - Add a hostile verdict: a labelled pod gets 403 or no route for
    `/api/v1/query`, and its write with `cluster="other"` lands as its
    own cluster.
- Confidence: verified by reading.

### E4. Router: a zone's static global IPv6 prefix loses the WAN when the hook runs

- Aspect: usability and design. Severity: medium.
- Evidence: in `lib/gateway/router-prefix.py`, three lines allow only
  the delegation, `::`, `fe80::/10` and the service /64:
  - `:183`: `exempt = ", ".join(["::", "fe80::/10"] + ([STABLE] if STABLE else []))`;
  - `:197`: `... ip6 saddr != @delegated counter reject ... "egress source, forward"`;
  - `:211`: `... ip6 saddr != @delegated ip6 saddr != { exempt } fib daddr oifname WAN ... reject`.

  At the same time the router treats a zone's static prefixes as its
  own: `router.nix:140-147` (WAN spoof drop) and `:180` (`own` given to
  the hook).
- Why: a zone with a static global /64 works while no zone takes a
  delegated /64. Then one other zone gets `prefixDelegation.assign` and
  `hookWanted` turns on (`router.nix:132`). From then on every IPv6
  packet of the static zone to the WAN is refused with `policy-fail`.
  A fabric zone with a global static prefix is affected the same way.
  Nothing at eval says so. The zone source check (`router.nix:69-73`,
  `fib saddr . iif oif missing`) already proves such a source belongs
  to its link.
- Fix: pass the zones' global static IPv6 prefixes
  (`ownPrefixes "ipv6"` ∩ `2000::/3`) to the hook. Add them to both
  checks as allowed sources (in `exempt`, or a second set `static`).
  Prove it in `router` with a second zone that has a static global
  prefix. Or refuse a static global zone prefix at eval with a clear
  message, if that is the intended design.
- Confidence: verified by reading.

### E5. DP-K7 on a router node: the delegated /64 of a non-fabric zone is not off limits

- Aspect: safety. Severity: medium.
- Evidence:
  - `services/router/default.nix:241-252`: `offLimits` holds only the
    static networks (`link.addresses`) of non-fabric zones.
  - The zones' delegated /64 is dynamic and is in no CCNP
    (`lib/kube-cluster/bundle.nix:691`).
  - `router.nix:101-104`: "Cilium sends a local pod's own packets
    straight out of the zone's link, past netfilter".
- Why: from other nodes the router's forward chain drops pod traffic
  into a non-fabric zone (`unzonedRules` allows the WAN and fabric
  zones only). A pod ON the router node is different. With BPF host
  routing its packets may bypass `inet router`, and the CCNP does not
  name the delegated /64. Its IPv6 to zone hosts' global addresses may
  then reach the zone. This is at least one-way: the reply is likely
  dropped as not established.
  DP-K7 says "pods cannot use ... the router's non-fabric zones".
- Fix: probe first. If confirmed, two options:
  - The prefix hook writes the live zone /64s into a node-local
    deny the pods meet. It could be a netdev egress chain on each
    non-fabric zone link that drops packets whose source is a pod CIDR
    or the node's masquerade address and whose flow the router did not
    forward. Or it could be a CIDR group file the guard policy
    references.
  - Or state a limit in DP-K7 ("static networks only on the router
    node").
- Confidence: suspected; needs a probe. In `router-kube`, from a pod on
  the router node, ping6 and send UDP to the zone host's SLAAC address
  in the delegated /64. Capture on the zone link.

### E6. `fabric_origin` has no schema version; the fleet check skips any export without one

- Aspect: design (DP-E2). Severity: low.
- Evidence:
  - `services/routed-fabric/fabric-origin-interface.nix` has only
    `prefixes`.
  - `lib/kube-cluster/fleet-checks.nix:95` lists `fabric_origin = 1`.
  - `:106-108`: `found = ... .schemaVersion or null; lib.optional (... && found != null && found != wanted)`.
    A missing field passes.
- Why: DP-E2 says "version 1 everywhere". One export kind has none, and
  any export that loses its field passes silently.
- Fix: add `schemaVersion` (default 1) to `fabric-origin-interface.nix`.
  In the fleet check, treat `found == null` as wrong for every kind in
  `schemaVersions`.
- Confidence: verified by reading.

### E7. Fleet checks are opt-in, so a consumer that forgets has none

- Aspect: design and safety (DP-E1). Severity: low.
- Evidence:
  - `lib/kube-cluster/flake-module.nix:12`:
    `clan.imports = [kube.fleetChecksModule];` covers this repo's test
    clan only.
  - Line 15 only suggests the import to consumers.
  - external-systems/home does not import it (grep: no match).
- Why: DP-E1 promises "a consumer, not only the repo's test clan".
  Duplicate cluster ids, overlapping CIDRs on one fabric, two owners of
  an entry address and mixed schema versions all evaluate fine in a
  clan that forgot the line.
- Fix: also evaluate `mkFleetChecks clanLib exports` as NixOS
  `assertions` inside the kube, edge and routed-fabric `perInstance`
  modules (they have `exports`). Keep the clan-level module for a
  single report.
- Confidence: verified by reading.

### E8. Monitoring alerts nobody and cannot see the edges

- Aspect: usability. Severity: medium.
- Evidence:
  - In `services/monitoring/default.nix`: `ruleFiles` defaults to `[]`
    (`:123-127`).
  - Alertmanager's receiver is `none` (`:325-328`).
  - The scrape list is fixed to four exporters plus the cluster ports
    (`:35-40`, `:314-316`).
  - The router's CoreDNS (`[::1]:9153`), CoreRAD (`[::1]:9430`) and kea
    are not scraped, and neither is the NAT64 health state file
    (`nat64-health.py:16`, "a later exporter reads it (G18, planned)").
  - `specs/host-services.md` §9.1 lists options for extra static
    targets, receivers, a storage path and dashboards. None are built.
- Why: a fresh install watches everything and tells no one. There is no
  target-down rule, no stale-handshake rule, no BGP-down rule, no
  pool4-band rule and no rule for a withdrawn beacon. The two
  translator signals the owner most needs exist only in a JSON file
  and the journal.
- Fix:
  - Ship a default rule file: `up == 0`, WireGuard handshake age, FRR
    peer state, systemd failed units, and the tier B certificate's
    expiry (365 days, `:274-276`).
  - Expose `receivers` as a setting.
  - Let services export scrape targets (a `host_service.metrics`
    entry). The router exports its CoreDNS and CoreRAD; nat-gateway
    exports a textfile-collector file written by the health check (pool
    use, state, guard).
- Confidence: verified by reading.

### E9. Monitoring drift from the 2026-12-05 list: partly done

- Aspect: usability. Severity: low.
- Evidence:
  - Done: 9962 is now scraped (`clusterPorts.cilium-agent`, `:45`).
  - Done: two servers are refused per instance (`:227`) and per
    machine (`:453`).
  - Left: the WireGuard exporter has no IPv6 listener (`:411-415`, no
    `listenV6`), although the target opens the port for IPv6 (`:432`).
    Grafana binds IPv4 only (`:336`). Prometheus scrapes IPv4 targets
    only (`addressOf = ... .ipv4`, `:172`).
  - Spec drift in `specs/host-services.md`:
    - `:397` still says `endpoints.<name>.{port,fromClusters}` (TCP),
      but `protocol` exists (`lib/host-service-interface.nix:41`);
    - `:415` says "Two monitoring servers: not run", but eval now
      refuses them.
- Fix: add `listenV6` to the WireGuard exporter, and add Grafana `::`
  or the second address. Scrape both families, or say "IPv4 scrape" in
  §9. Fix the two §12 rows.
- Confidence: verified by reading.

### E10. Clients start on the first gateway and never move back

- Aspect: efficiency and design. Severity: low.
- Evidence:
  - `services/nat-gateway/default.nix:379`:
    `else (gatewaySettings (builtins.head gateways)).pool6`. Gateways
    are sorted by name.
  - `clat-follow.py:19`: "it never moves back on its own".
- Why: every client of an instance starts on the alphabetically first
  gateway. After one failover, all of them sit on the other gateway
  for good. One gateway carries the whole pool4, conntrack and
  bandwidth (E1 and E2 get worse) while the other idles.
- Fix: choose the starting gateway by rendezvous hash of the client's
  name over the gateways. Keep "never moves back" so nothing flaps.
- Confidence: verified by reading.

### E11. Prefixes shorter than /64 multiply a client's limit

- Aspect: safety. Severity: low.
- Evidence:
  - `nat64.nix:172`: `per64 = "ip6 saddr & ffff:ffff:ffff:ffff::"`.
  - The meters key per /64 (`:487-505`).
  - A client's `sources` accepts prefixes
    (`services/nat-gateway/default.nix:306-310`).
  - The I7 check is per /64 (`nat64.nix:88`).
- Why: a client declared with a /56 gets 256 independent meters. One
  machine can then fill pool4 even for UDP, and DP-G2's "limits per
  client prefix" does not hold.
- Fix: refuse a source shorter than /64 at eval (the CLAT is one
  address; SLAAC lives in one /64). Or add one aggregate meter per
  client or tier source entry, beside the per-/64 one.
- Confidence: verified by reading.

### E12. The health check counts whole BIB tables every 10 s

- Aspect: performance. Severity: low.
- Evidence:
  - `nat64-health.py:105-109`: three `jool bib display ... --csv` per
    read, with `timeout=5` (`:93`). Only `len(held)` is used.
  - On a timeout `pool4()` returns `None` and `usage` keeps the old
    value (`:211-213`).
- Why: near a full pool (about 193 k lines) the dump is slowest. A
  timeout then hides the 80 % and 95 % band log exactly when it
  matters. The read also stretches the round loop.
- Fix: measure the dump time at a full pool. If it is slow, use a count
  from Jool's stats, or read one protocol per POOL_EVERY tick. Log when
  the read fails.
- Confidence: suspected; needs a probe. Time `jool bib display --tcp` at
  64 k entries in `nat-gateway-hostile`.

### E13. One echo bucket for the WAN and the zones

- Aspect: usability. Severity: low.
- Evidence: `lib/gateway/router.nix:576-581`:
  `icmp type echo-request limit rate over 20/second burst 40 packets counter drop`,
  "One bucket for all router links".
- Why: a WAN scanner at 20 pings/s makes the router unpingable from
  every zone. It breaks LAN diagnosis and any ping-based check of the
  router.
- Fix: one bucket for the WAN and one per zone. Or use a per-source
  meter keyed by `/64` and `ip saddr`.
- Confidence: verified by reading.

## Contract drift

- **DP-G2 / I7**: "One source /64 cannot exhaust pool4" holds for UDP
  and ICMP only. TCP mappings live 2 h (E1). The prefix case is E11.
  Status `proven` is too strong until a concurrent bound exists.
- **DP-K7**: "`built` router's zones (no suite)" should say "static
  networks only". The delegated /64 is not off limits, at least for
  pods on the router node (E5, probe).
- **DP-E2**: "version 1 everywhere" is false for `fabric_origin` (E6).
- **DP-E1**: "a consumer, not only the repo's test clan" is true only
  for a consumer that adds the import (E7).
- **DP-G1**: "not a hostNetwork pod": on a client node a hostNetwork pod
  IS the client (same address). Say "on the gateway host", which is
  what N18 proves.
- **`specs/host-services.md` §12**: the "(TCP)" row and the "Two
  monitoring servers: not run" row are stale (E9).
- **Baton 20261205-1900 "Not decided"**:
  - The remote-builder L5 guidance is done
    (`specs/remote-builder.md` §5 lines 152-165, §8; README :50-53).
  - The monitoring drift is partly done (E9).
- Checked and matching: the verdict ids each of my clauses cites exist
  in the suites:
  - N05, N07, N12, N13, N16, N18 to N20;
  - R05, R08, R10, R12 to R15, R25, R26;
  - B01 to B11, B20 to B22;
  - M01, M02, M03, M10 to M14, M20 to M23.

  The 2026-12-05 suite fixes in my area were done right:
  - R13 is judged on the source-check counters and the ISP capture,
    with an own-source control;
  - R15 compares the full route view, with a control that the rogue RA
    ran;
  - remote-builder has two instances and no `gamma`;
  - `hostile-router` is merged into `router`;
  - the nat-gateway "§3.5, §3.5" typo is gone.

## Good things to keep

- **Translator namespace.** The `-born` oneshot, then the guard before
  any Jool instance in one transaction (`nat64.nix:608-623`, `:659`).
  The allowlist at prerouting -300, ahead of Jool. The
  `leftover`/`leaving` chains. The `unreachable` pool6 route as the
  second layer.
- **The health check's own ICMP id range by mark** (DP-G2 for ICMP).
  Window hysteresis on both sides. Resume after a restart. The beacon
  `bindsTo` the check, so stale records never outlive it.
- **The CLAT follower.** The rule is a pure `step` with a seeded
  simulation as a flake check. An answer counts only when it names the
  inventory's own /96.
- **Router.**
  - A FIB-based zone source check (no hand-kept prefix lists).
  - DP-G7 asserted from `services.openssh.ports`.
  - One `offered` value renders both firewalls (G29).
- **The prefix hook.**
  - It treats DHCPv6 as untrusted: global only, /32 to /64, at most 8,
    none of the router's own.
  - Generation-stamped tables, one transaction each.
  - A sandbox with `IPAddressDeny=any`.
- **remote-builder.**
  - An own sshd per instance.
  - `restrict,command=` plus `ForceCommand`.
  - A 10-capability sandbox.
  - The `allowed-users` assertion against NixOS's silent `*` loss.
  - Trust-leak assertions (`trusted-users` with `*`, the user or its
    group).
  - The sandbox required for untrusted instances.
- **monitoring.** A metrics-only client certificate per cluster, signed
  from the cluster's client CA, with clear renewal text. Push for pods.
  One server per instance and per machine is asserted.
- **`checks.contract`.** Its self-test covers each dishonest shape,
  including a proof cell that cites an unmapped verdict.
