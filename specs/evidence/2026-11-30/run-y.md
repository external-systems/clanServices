# Run Y (round 3): the netif sysctl baseline on NetworkManager links (probe H)

- Branch `probes-2026-11-30-y` (from `probes-2026-11-30-n`). Suite
  `netif-probe-dhcp`: `nm` (NetworkManager mode: eth1 static, eth2 DHCPv4,
  eth3 `ra = true`), `ifs` (IfState mode, the control), `srv` (the LAN
  peers; scapy for ARP). Prototype `run-y.patch`.
- Run 1 was first started as a fourth parallel suite by mistake (the limit
  is three); it was stopped at once and rerun alone.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (682 s) | raw: `run-y-1.txt` |

## Probe H (VERIFIED-VM): gap proven; fix HELD

Per-link values (v4: accept_redirects, secure_redirects, send_redirects,
accept_source_route, arp_ignore, arp_announce, rp_filter):

| Link | v4 | v6 accept_ra / ra_mtu / ra_min_hop_limit |
|---|---|---|
| nm eth1, eth2, eth3 (NetworkManager) | 0 0 0 0 **0 0** 2 | 0 / 1 / 1 |
| ifs eth1, eth2, eth3 (IfState, control) | 0 0 0 0 **1 2** 2 | 0 / 0 / 64 (eth3: accept_ra 1) |

- The redirect and source-route keys reach NetworkManager links (the glob
  `*` in `boot.kernel.sysctl`). The per-link keys do not: `arp_ignore`,
  `arp_announce` (N53: declared links only, IfState's own sysctl) and the
  RA keys (`raOff6`: `default` only, set before NetworkManager's links
  exist). NetworkManager keeps the kernel's `accept_ra = 0` and handles
  RAs itself, so the RA keys matter less there; ARP does matter.
- **ARP leak (N53 broken in NetworkManager mode):** `srv` asks on VLAN 1
  for `nm`'s eth2 address (198.51.100.142, another link's): `nm` answers
  with its eth1 MAC. `ifs` does not answer for its eth2 address (control).

Fix candidate: per-link keys in a `sysctl.d` file for the links netif
knows (`net.ipv4.conf.<link>.arp_ignore = 1`, `arp_announce = 2`,
`net.ipv6.conf.<link>.accept_ra_min_hop_limit = 64`,
`accept_ra_rt_info_max_plen = 0`, `accept_ra_mtu = 0`), applied by
systemd-sysctl:

| Check | Result |
|---|---|
| values after `systemctl restart systemd-sysctl` | arp_ignore 1, arp_announce 2, ra_mtu 0, min_hop_limit 64 |
| after NetworkManager reconnects eth2 and eth3 | kept |
| after a NetworkManager restart | kept |
| ARP on VLAN 1 for nm's eth2 address | **no answer** |
| ARP on VLAN 1 for nm's own eth1 address | answered (control) |
| nm reaches its gateway | yes |
| a link that appears later (`hp0`) with a key in the file | gets it (udev runs systemd-sysctl for a new link) |

- eth3's reconnect reported "IP configuration could not be reserved": the
  RA server of the earlier phases was already stopped; not the fix.

Design input (netif, NetworkManager modes): render the per-link baseline
(`arp4`, the RA keys) as `boot.kernel.sysctl."net.ipv4.conf.<link>.*"`
for every link a NetworkManager mode declares. systemd-sysctl applies it
at boot and udev applies it when the link appears; NetworkManager does
not touch these keys. This closes the round-1 stated limit (probe 24).
