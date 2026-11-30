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
