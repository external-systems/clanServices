# Run I: netif (probes 24 and 25)

- Branch `probes-2026-11-30-i` (from `data-plane-contract` + `2026-11-29/probe2-netif.patch`).
- Suite `netif-probe-dhcp`, new phases `probe I24` (a raw-socket RA sender,
  no scapy: `/etc/probe/ra.py`) and `probe I25` (NetworkManager mode, a link
  that owns the DHCP default, rogue DHCP and RA).

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe defect, failed inside I24 | reused transient unit name `i24hl` (the first `timeout` exit left it failed). Raw: `run-i-1.txt`. Fixed in `4eafe8c` |

### Facts from run 1 (VERIFIED-VM)

- The sender works where scapy and radvd did not (2026-11-29 NETIF-8:
  PREF64 NOT-RUN in effect): the sender's own capture shows
  `hop limit 1 ... unknown option (38), length 16: 0258 0064 ff9b 0000 ...`,
  hlim 255, link-local source, checksum ok. Both victims capture it
  (RA, hop limit 1, option 38: all True on `nm` and `ifs`).
- Hop-limit attack (cur hop limit 1): **refused in both modes**; `hop_limit`
  stays 64 on eth3 and `all`.
  - IfState mode: `accept_ra = 1`, `accept_ra_min_hop_limit = 64` (the netif
    baseline, D75) refuses it.
  - NetworkManager mode: `accept_ra = 0` (NetworkManager handles RAs in user
    space) and `accept_ra_min_hop_limit = 1`: the netif sysctl baseline does
    NOT reach a NetworkManager link; NetworkManager itself ignored the value.
| 2 | **passed** (586 s script) | raw: `run-i-2.txt`; prototype `run-i.patch` |

### Probe 24 verdict: VERIFIED-VM; both attacks have no effect in either mode

- Hop limit 1 in an RA on the `ra = true` link: refused in both modes; the
  machines' echo requests on that link leave with `hlim 64` (2 of 2, both).
- The same RA on the uplink (`ra = false`): `accept_ra = 0` in both modes,
  hop limit 64.
- PREF64 (`64:ff9b::/96`, on the wire, proven): **no consumer**.
  NetworkManager 1.58.1 has no `ipv6.clat` property (`invalid field
  'ipv6.clat'`), no CLAT link, nothing in its journal or device state.
  IfState mode: nothing reads it. A rogue PREF64 cannot steer IPv4 today.
- Stated limit for netif: the sysctl baseline (`accept_ra_min_hop_limit =
  64`) does not reach a NetworkManager link (it shows 1); NetworkManager
  ignores the RA hop limit itself. If a later NetworkManager honours it, the
  baseline must be set per NetworkManager link too.

### Probe 25 verdict: gap VERIFIED-VM; the settings-only fix is NOT enough

NetworkManager mode, a link (`eth2`) that owns the IPv4 default by DHCP, a
rogue DHCP server (options 121, 249, 33, 26, 6):

| Profile | eth2 routes | IPv4 default | 8.8.8.8 / 192.168.1.1 / 10.42.0.9 | DNS on eth2 |
|---|---|---|---|---|
| today (auto routes on) | `0.0.0.0/1`, `128.0.0.0/1`, `10.42.0.0/16`, `192.168.1.1` via the rogue | none (option 121 suppresses option 3) | all via the rogue | the rogue's |
| `ignore-auto-routes yes`, `ignore-auto-dns yes` | the on-link /24 only | **none** | **Network is unreachable** | none |

- The rogue owns all IPv4 traffic, the real gateway's /32 and DNS today.
- The NETIF-8 settings refuse all of it but also drop the lease's own
  default: a default-owning DHCP link has no IPv4 path. The renderer needs
  a hook that adds only `default via <lease router>` (the IfState mode's
  dhcpcd hook FIX-D, `2026-11-29/probe2-netif.md`, as a NetworkManager
  dispatcher script). Not probed.
- RA link: NetworkManager adds a second, random address
  (`2001:db8:bad3:0:d0e:...`) beside the EUI-64 one (`addr-gen-mode
  default-or-eui64`, `ip6-privacy -1`); netif does not set them (S5).
- DP-N7 NetworkManager modes: `broken`; the fix for no-default links holds
  (2026-11-29), the default-owning case needs the dispatcher (open).
