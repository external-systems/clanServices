# Run S (round 3): graceful-shutdown, the drain unit, one-link reapply (T17, T18; probes J, C)

- Branch `probes-2026-11-30-s` (from `probes-2026-11-30-k`). Suite
  `probe-paths-s` (two spines `home`, `hrobot`; h1, h2 single-spine on
  home; c1 on hrobot; dual, dual2 on both). FRR 10, kernel 6.18.59.
  Prototype `run-s.patch`. Pings 20 ms apart.
- Drain unit prototype (`fabric-drain.service` on home): `After=frr.service`,
  `PartOf=frr.service`, oneshot with `RemainAfterExit`; `ExecStop`: BGP
  graceful-shutdown, wait 3 s, BFD profiles admin down. A restart of FRR
  restarts the unit; at shutdown it stops before FRR.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (693 s) | raw: `run-s-1.txt`. W (watcher) not a result: wrong config path |
| 2 | **passed** (574 s) | raw: `run-s-2.txt`. W not a result: IfState's YAML has custom tags (`safe_load` failed) |
| 3 | **passed** (296 s) | raw: `run-s-3.txt`. W not a result: the config's `interfaces` is a mapping, my loader expected a list |
| 4 | **passed** (259 s) | raw: `run-s-4.txt`. W: the one-link watcher |

## Probe J: BGP graceful-shutdown on a spine (VERIFIED-VM): HOLDS

| Step | dual -> dual2 packets on home / hrobot | lost |
|---|---|---|
| baseline | 40 / 0 (same site) | - |
| home: `bgp graceful-shutdown`, **no rule on any receiver** | **0 / 40**, both directions | **0** (J3: 600 of 600) |
| home's FRR restarted (the shutdown is not kept) | back to 40 / 0 | 0 |

- **FRR receivers honour the graceful-shutdown community by default.**
  dual shows home's path with `localpref 0` and `Community:
  graceful-shutdown no-export`, best path via hrobot `(Local Pref)`,
  with no route-map of ours (J1). An explicit honour entry changes
  nothing (J2).
- The move is immediate (dual routes via hrobot at once; 0 lost).
- The shutdown lives in the running config only: after a restart it is
  gone (`grep -c graceful-shutdown` = 0). FRR starts clean.
- A single-spine leaf has nowhere to go: h1 -> h2 still through home.

## Probe C: the drain unit on restart and reboot (VERIFIED-VM)

| Event on home | dual -> dual2 (two spines) | h1 -> h2 (single spine) |
|---|---|---|
| `systemctl restart frr` with the unit, 6 times | **0, 0, 0, 0, 0, 0** | 612 each (12.24 s) |
| reboot with the unit | **0** | 612 |
| reboot without the unit (control) | 0 | 612 |
| crash (control) | 0 | 612 |

- **Two-spine leaves: hitless in every case**, also a crash: the other
  spine carries the flow (BFD moves it within its bound; graceful
  shutdown moves it before anything stops). dual logs `Down NSF peer
  closed the session` (graceful restart), never `BFD Down`.
- The unit works as designed: `drained` logged at every restart; after a
  reboot it is gone and FRR runs clean.
- **New problem:** h1 -> h2 lost 12.24 s at every restart with the unit,
  where round 2's BFD admin down alone gave 12 of 14 hitless
  (`run-k.md`). Run S2 diagnoses it.

## Probe W (run 1): not a result

The IfState config is a store path (`ifstatecli --config
/nix/store/...-ifstate.yaml apply`), not `/etc/ifstate/config.yml`; the
watcher reapplied nothing. Facts: after 3 flaps the home link kept its
IPv4 /31, lost IPv6; the IPv6 session to home stayed `Active`; the
sessions on the other link (hrobot) kept their up-time (no reset).

## Probe C (run 2): the single-spine loss explained (VERIFIED-VM)

h1 -> h2 through home, `systemctl restart frr` on home, no honour
route-maps installed:

| Variant | Lost (20 ms pings) |
|---|---|
| BFD admin down only (round 2) | 0, 0, 0, 0 |
| graceful-shutdown only, 3 s | 0, 0 |
| BFD admin down, then graceful-shutdown | 0, 0, 0 |
| **the drain unit** (graceful-shutdown, 3 s, BFD admin down) | **0, 0, 0, 0** |

- **The drain unit is hitless for single-spine leaves too** (16 of 16
  restarts in run 2, plus round 2's ~5.5 s residual not seen here).
- Run 1's 612 lost per restart came with the explicit honour route-map
  entries installed on every machine (J2: `route-map ... permit 5`,
  `set local-preference 0`, `on-match next`, then `clear bgp * soft in`).
  Without them: 0. Correlated, not isolated; the entries are not needed
  (FRR honours the community by default), so the design adds none.
- Run 1's reboot and crash numbers for h1 -> h2 (612) also came with the
  entries in place; a reboot of a single spine loses at least its boot
  time anyway (a stated limit).

## Probe W (run 4): reapply one fabric link's addresses on link up (VERIFIED-VM): fix HELD

Watcher prototype on dual: `ip -o monitor link dev <home link>`; on
`LOWER_UP` it reads the link's entry from IfState's config (the store
path from `ifstate.service`'s `--config`; YAML with `!include` tags for
the keys; `interfaces` is a mapping by name; an address is a string or
`{address, scope}`) and runs `ip addr replace` for each (IPv6 with
`nodad`). Nothing else is touched.

| Flap of the home link (down 1 s, up) | all sessions back | addresses after |
|---|---|---|
| 1 | **5.6 s** | IPv4 /31, IPv6 /127, link-local: all back |
| 2 | **5.5 s** | all back |
| 3 | **5.6 s** | all back |

- The other link's sessions (hrobot, v4 and v6) keep their up-time
  (same epoch before and after): only the flapped link is touched.
- Without the watcher (runs 1 to 3): the IPv6 session stays `Active`.
- Round 2's watcher restarted all of IfState; this one reapplies one
  link, the design of `run-k.md`.

Design input (netif): netif owns a link watcher for fabric (WireGuard)
links: on link up it reapplies that link's addresses from the rendered
config. In the real form it reads the netif-rendered config (not the
store path by grep) and logs each reapply.
