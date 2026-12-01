# Run F (round 3): the fabric MTU on mixed underlays (T22, probe F)

- Branch `probes-2026-11-30-s`, suite `probe-paths-f` (part "f" of
  `probe-paths.nix`; prototype in `run-s.patch`). Per-machine
  `underlayMtu`: home, h1, h2 9000 (a jumbo LAN); hrobot, c1 1450 (a
  cloud site); dual, dual2 1500. eth1 set to the same MTU at boot.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (314 s) | raw: `run-f-1.txt`. The TCP check (my `nc` use) and the 8000-byte check printed nothing useful: not results |

## Probe F (VERIFIED-VM)

| Link (smaller end) | today: underlay - 96 | largest DF packet | T22: underlay - 80 | largest DF packet |
|---|---|---|---|---|
| 1450 (hrobot - c1, home - hrobot, dual - hrobot) | 1354 | **1354** | 1370 | **1370** |
| 1500 (home - dual) | 1404 | - | 1420 | (run L: 1420 carries) |
| 9000 (home - h1, home - h2) | 8904 | **1440** | 8920 | **1440** |

- **The 1450 underlay:** both rules carry exactly the link MTU. T22's 1370
  plus 60 (IPv4 outer header) is 1430, plus 80 (IPv6 outer) is 1450: it
  fits either way.
- **Jumbo frames cannot be tested here:** the VM network carries 1500 at
  most (an 8972-byte DF ping on the underlay fails). The fabric derived
  8904/8920 from the declared 9000 and packets above the real path
  (1440 = 1500 - 60) vanished: **a declared `underlayMtu` larger than the
  real path is a black hole**. Not a rule bug; a declaration bug.
- The adjacency takes the smaller end (`home - hrobot` = 1450's value), so
  a jumbo LAN machine meeting a cloud machine is safe. Two jumbo machines
  that meet over a smaller path (two VPCs over the internet) need the
  per-adjacency `underlayMtu` override.

Design input (T22): keep the derivation (smaller end, minus 80, pod MTU
16 below the cluster's smallest link). Document as a stated limit:
`underlayMtu` must be the real path MTU; set the per-adjacency override
where two jumbo ends meet over a smaller path. Jumbo frames themselves
are a field check (not provable in these VMs).
