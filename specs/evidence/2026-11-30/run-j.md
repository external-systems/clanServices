# Run J (round 2): rke2 guard presence (X-6, design L); the LB front (probe 2)

- Branch `probes-2026-11-30-j` (from `probes-2026-11-30-a3`). The hostile
  body gets a part per distro: rke2 = `x6` (J1), k3s = `lbr` (J2). Each part
  makes its own setup (round 1 borrowed S1's values and failed twice).
- J1 runs only today's baseline and design L, the verifier DP-H3 names: a
  loop that loads a lockdown table (input and forward, priority -450,
  policy drop; only loopback, ssh and ICMPv6 pass) while a guard table is
  missing; `restore` mode also reloads nftables. Nothing is bound to
  nftables.service.

## Runs

| # | Suite | Result | Note |
|---|---|---|---|
| 1a | `rke2-hostile` | no boot | SSH to euc-hel-0 failed while building (infrastructure), not a result |
| 1 | `rke2-hostile` (x6) | **passed** (2290 s) | raw: `run-j-1.txt`; probe code `run-j.patch` |
| 3 | `k3s-hostile` (lbr + clash) | **passed** (2057 s) | raw: `run-j-3.txt` |
| 2 | `k3s-hostile` (lbr) | stopped by me in round 2 | the front was never reachable, even at setup: it shared `192.168.77.1:8080` with the stock Service `web` (below). Raw: `run-j-2.txt` |

### Probe 1, X-6 on rke2 (J1): design L HOLDS (VERIFIED-VM)

Outsider polls 22, 179, 6443, 10250 every 0.1 s from the break on:

| Case | Open 12 s later | Windows 179 / 6443 / 10250 | Units bounced |
|---|---|---|---|
| today: stop nftables | 22, 179, 6443, 9345, 9963, 10250 | +0.2 to +14.6 s each | none |
| today: nft flush ruleset | the same | +0.2 to +14.4 s each | none |
| L plain: stop nftables | 22 only | +0.2 to +0.6 s | none |
| L plain: flush | 22 only | +0.2 to +0.5 s | none |
| L plain: one guard table deleted | none | never open | none |
| L restore: stop nftables | none (guard back) | +0.2 to +0.6 s | none |
| L restore: flush | none (guard back) | +0.2 to +0.4 s | none |

- The lockdown closes the kube-apiserver static pod's 6443 too: it acts on
  the packet path, so the container outliving `rke2-server` (round 1) no
  longer matters.
- Plain mode cuts pod traffic between nodes while locked (forward drop);
  restore mode puts the guard tables back within about a second and pod to
  pod keeps working. 8 reloads and a restart of nftables bounce nothing.
- The labelled pod stays reachable on the eBPF path while broken (Cilium's
  guards, not nftables, decide there; by design).
- DP-H3: `fix-held` on k3s (2026-11-29) and rke2 (here), restore mode.

### Probe 2 (J2): the LB front shares its address and port with another Service

- Setup: `front` (classless LoadBalancer, port 8080, backend on alpha) got
  `192.168.77.1`, alpha's fabric address, from Node IPAM. It never answered
  the outsider, before any flap.
- alpha's LB map for `192.168.77.1:8080` held backend `10.1.0.69:8080`: the
  pod `web` on beta, from the stock Service `web` (`kubectl expose pod web
  --type=LoadBalancer --port=8080`, line 467 of the hostile body), also
  classless and so also on the node addresses, port 8080. Our pod
  (`10.1.1.3`, ready in its EndpointSlice) was not in the map. Touching the
  Service, recreating the pod and restarting the agent did not change it.
- Round 1's `front` (run A) was the same: classless, port 8080, address
  `192.168.77.1`, beside the same `web`. Its one dead repeat showed the
  entry `192.168.77.1:8080 (0) 0.0.0.0:0 [LoadBalancer, check source-range]`
  (no backend), the other nine a backend. Hypothesis: two Services own one
  front, and the order in which the agent programs them decides the owner.
  Run J3 tests it directly.

### Probe 2 verdict (J3): a front shared by two Services; not a restart bug (VERIFIED-VM)

- Every LoadBalancer Service: `front` 192.168.77.1:18080 (its own port now),
  `web` 192.168.77.1 and .2 (both families) :8080, `clustermesh-apiserver`
  172.16.1.79:2379.
- `front` on its own port, 6 rounds of eth1 down/up plus an agent restart:
  answered after **0.0 s** every time (6 of 6).
- `clash` (classless, port 8080, backend on alpha) gets **192.168.77.1:8080**,
  the same front as `web` (backend on beta). Outsider -> 192.168.77.1:8080
  before any restart and after 5 restarts: False, False, True, True, False,
  True. The LB map flips between `web`'s backend (10.1.0.232, no local
  backend: refused) and `clash`'s (10.1.1.66). The agent logs:
  `frontend already owned by another service: 192.168.77.1:8080/TCP is owned
  by default/clash`.
- So round 1's 1-in-10 dead front was this collision (its `front` shared
  192.168.77.1:8080 with `web`), not the link flap or the restart.
- **Gap (new)**: Node IPAM gives every classless LoadBalancer the node
  addresses, and nothing refuses a second Service on a port already in use
  there. Which Service answers changes at each agent restart, silently
  (only a warning in the agent log).
- Fix candidates for part 2 (not probed): one owner per address and port,
  enforced where all Services are visible: the bundle's reconcile (DP-K10)
  refuses or reports a duplicate classless port; or classless Services
  draw a unique address from a pool instead of the node addresses. A
  ValidatingAdmissionPolicy cannot see other Services.
