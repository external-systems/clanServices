# Run N (round 2): NetworkManager, a default-owning DHCP link

- Branch `probes-2026-11-30-n` (from `probes-2026-11-30-i`). Suite
  `netif-probe-dhcp`, new phase `probe N25`. NetworkManager 1.58.1. The
  rogue DHCP server of run I (options 3, 6, 26 = 576, 33, 121, 249).
- Prototype (`run-n.patch`): the profile `ipv4.ignore-auto-routes yes`,
  `ipv4.ignore-auto-dns yes`, `ipv4.never-default no`, plus a dispatcher
  script that on `up` and `dhcp4-change` adds only
  `default via <first DHCP4_ROUTERS> dev <link> proto dhcp metric 100`.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | failed in N25 (230 s), probe defect | `/etc/NetworkManager/dispatcher.d` does not exist without declared scripts. Raw: `run-n-1.txt` |
| 2 | **passed** (622 s) | raw: `run-n-2.txt`; prototype `run-n.patch` |

### Probe 25 verdict: the dispatcher hook HOLDS (VERIFIED-VM)

| With the hook | Result |
|---|---|
| eth2 routes | `default via 198.51.100.66` (the lease router) + the on-link /24; no option 121/249 routes |
| 8.8.8.8, 10.42.0.9 | via the lease router (the default) |
| 192.168.1.1 (the real gateway) | on-link via eth1, no rogue /32 |
| DNS on eth2 | none (the rogue's server refused) |
| MTU (option 26 = 576) | 1500, refused |
| a second `up` (renew path) | the default stays |
| `down` | the default and the link's routes go |
| `up` again | the default is back |

- The dispatcher environment carries `DHCP4_ROUTERS` (option 3) even when
  option 121 is present, so the hook does not depend on NetworkManager's
  route choice.
- Left as before: the lease's own subnet stays a connected /24 (the kernel
  prefix route); DP-N7's "no wider subnet" clause for NetworkManager
  needs `ipv4.dhcp-...`-free handling (IfState mode uses host routes).
- NetworkManager links: `accept_ra = 0`, `accept_ra_min_hop_limit = 1`
  (NetworkManager does RAs in user space; it ignored hop limit 1 in run I).
  Stated limit, no fix needed today.
- DP-N7 NetworkManager modes: `fix-held` for a default-owning DHCP link.
