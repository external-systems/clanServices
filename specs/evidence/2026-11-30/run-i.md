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
