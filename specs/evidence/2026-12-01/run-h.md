# Run H: edge ECMP to host services (round 5, 2026-12-01)

Question (owner): can edge ECMP carry TCP and UDP to NixOS systemd
services and Docker containers, not only to Kubernetes Services?

- Suite: `probe-edge-hosts` (new, throwaway), branch `probes-2026-12-01-g`,
  file `lib/gateway/tests/vm/probe-edge-hosts.nix`. No Kubernetes, no
  Cilium: plain NixOS machines, the NixOS firewall on (nftables).
- Topology: `router` (the provider and its clients; a client namespace
  behind a second hop) ── `border` ── three edge tunnels ── `h1`, `h2`,
  `h3`.
- The edge design of `specs/edge-ecmp.md` is set up at run time: VRF
  `edge`, WireGuard edge tunnels, BGP in the VRF (`timers 3 9`,
  `maximum-paths`), L4 hash, steering rule, reverse-path exemptions.
- Three runs. Raw lines: `run-h-1.txt`, `run-h-2.txt`, `run-h-3.txt`.
  Run 1 had three probe defects (below); runs 2 and 3 are the results.
- Suite time: 392 s (run 1).

Status words: VERIFIED-VM, REFUTED, NOT-RUN, as in `specs/probes/`.

## 1. What a host backend needs (the prototype)

| Part | Where | What |
|---|---|---|
| The entry address | host | on a dummy link (`edge0`), only while the service runs |
| The announcement | host | FRR `redistribute connected` through a prefix list of the entry range, to the border over the edge tunnel |
| The reply path | host | table `4401`: `default via <border tunnel end> dev ei-b`, throw routes for private ranges; rule `from <entry range> lookup 4401` (pref 950) |
| The firewall | host | `input-allow` for the service ports on `ei-b` to the entry range; `rpfilter-allow` for `iifname ei-b ip daddr <entry range>` |
| A container | host | connection mark on the edge tunnel, replies routed by the mark (H3) |

## 2. Results

| # | Probe | Verdict | Evidence (run 3 unless said) |
|---|---|---|---|
| H1 | TCP to a systemd service on three hosts | VERIFIED-VM: spread 9, 10, 11 of 30; the service sees the client's address `198.51.100.7`; 300 kB download complete; a keep-alive connection works | `H1 TCP spread`, `H1 300 kB TCP` |
| H1 | UDP to a socket bound to the entry address | VERIFIED-VM: 12 of 12 answered by three hosts, client address kept; a 3000 byte datagram (two fragments) echoed | `H1 UDP spread`, `H1 a 3000 byte UDP datagram` |
| H1b | UDP to a socket bound to every address (`0.0.0.0`) | **gap**: 0 of 6 answered. The kernel picks the reply's source by the route (`src 192.168.1.11`, the host's own address), not the entry address | `H1b …` |
| H3 | A Docker container published on an entry address (`-p <entry>:80:80`, `-p <entry>:9000:9000/udp`), no extra rule | **gap**: TCP 0 of 6, UDP 0 of 6. The reply is routed with the container's source address (`from 172.17.0.2 via 192.168.1.3 dev eth1`), leaves by the host's uplink, and the provider's anti-spoofing drops it (counter 0 to 36) | `H3 container, no reply rule`, `H3 h2: the reply's route` |
| H3 | The same with a connection mark (`iifname ei-b ct state new ct mark set`; replies `meta mark set ct mark`; `ip rule fwmark … lookup 4401`; `rpfilter-allow iifname docker0`) | **fix held**: TCP 6 of 6, UDP 6 of 6, client address kept, 300 kB complete; the container's own egress still leaves by the host's uplink | run 2 and 3: `H3 container, replies by connection mark` |
| H4 | The service stops (`ExecStopPost` removes the address) | VERIFIED-VM: 1 failed of 91 (run 3), 0 of 90 (run 2); the border drops to 2 paths | `H4 h3's service stops` |
| H4 | The service is killed with `-9` | VERIFIED-VM: 0 failed of 97 (`ExecStopPost` still runs) | `H4 … killed -9` |
| H4 | The service starts, the address is added in `ExecStartPre` | **gap**: 35 failed of 191 (run 3), 30 of 184 (run 2). The address is announced before the service listens: SYNs arrive and pass the firewall, no SYN-ACK leaves for about 15 s (`syn-arrives` 9 to 37, `synack-by-the-tunnel` stays 9; run 2 `H4 after the start`). The 15 s is this probe's slow start (a reverse DNS lookup in Python's `HTTPServer`); the rule it shows is general | run 2: `H4 after the start: t+0s … t+18s` |
| H5 | The border tracks entry flows | VERIFIED-VM: +40 conntrack entries for 40 requests (362 to 402); limit `nf_conntrack_max = 65536` | `H5 …` |
| H5 | `notrack` for entry traffic on the border (both directions) | **fix held**: 0 entries after 40 requests; TCP, UDP and the container still served | `H5 … after 40 untracked requests: 0` |
| H6 | Path MTU discovery, a 1300 byte hop between the provider and the client, three hosts, L4 hash | **gap**: 0 of 9 downloads complete (runs 1 and 3), 1 of 9 (run 2). Every "fragmentation needed" error goes to one host (run 2: `h1: 16, h2: 0, h3: 0`; run 3: `h2: 11`), because an ICMP error has no ports and hashes on its outer addresses | `H6 a 1300 hop, three hosts, L4 hash`, `H6 'too big' errors seen per host` |
| H6 | Fix 1: the border copies the error to every backend (`nft dup`) | **fix held**: 9 of 9 | `H6 … errors copied` |
| H6 | Fix 2: L3 hash (`fib_multipath_hash_policy = 0`) | holds, 9 of 9; price: one client address always reaches one backend (30 of 30 on `h2`) | `H6 … L3 hash` |
| H6 | Fix 3: the border clamps the client's MSS (1240) | **fix held**: 9 of 9, no error needed | `H6 … MSS clamped` |
| H6 | The container behind a 1300 hop (one host) | VERIFIED-VM: 3 of 3 (the host's conntrack translates the error for the container) | `H6 a 1300 hop, the container` |
| H7 | A host dies hard (its uplink drops everything for 14 s), `timers 3 9` | measured: 5 and 6 failed requests (runs 3, 2); a third of new connections fail until the hold timer ends (9 s) | `H7 h3 cut off, timers 3 9` |
| H7 | The same with BFD on the edge session | **fix held**: 1 failed request in each run | `H7 h3 cut off, BFD` |
| H8 | FRR's ECMP, a backend withdraws (graceful-shutdown, its service stays) | measured: 16 of 30 long flows cut (run 3; 18 of 30 in run 2); a backend comes back: 17 of 30 (run 3; 14 in run 2); control 30 of 30 | `H8 FRR ECMP …` |
| H8 | A resilient next-hop group kept by a helper beside FRR | **REFUTED**: zebra reverts every outside change to a group a route uses (`Kernel updated a nexthop group with ID (900100[…]) that we are still using for a route, sending it back down`). Buckets stay 43, 42, 43; the removed host still gets packets | run 3: `H8 resilient …`, `buckets`; the journal line is in the build log |
| H9 | A forged inside source (`192.168.77.3`) to an entry address | **gap**: 12 datagrams sent, 18 packets counted on the hosts | `H9 12 datagrams …` |
| H9 | A border guard (`iifname <uplink> ip daddr <entries> ip saddr <inside sets> drop`, prerouting, before the reverse-path exemption) | **fix held**: 0 reach the hosts, counter 12; the real client is served | `H9 with the border guard` |

## 3. Probe defects (run 1)

- Next-hop ids 11 to 13 collided with zebra's own ids. Runs 2 and 3 use
  900011 and up.
- The second UDP round of H3 reused the source ports of the first, so
  it met the unmarked conntrack entries. Run 2 uses new ports.
- The driver's `block()` did not cut the NIC of these machines. Runs 2
  and 3 drop everything on the uplink with an nft table instead.

## 4. What it means

1. Edge ECMP carries TCP and UDP to a systemd service with the client's
   address kept. The service must bind the entry address (or answer from
   the address it was asked on); a wildcard UDP socket does not work.
2. A Docker container works behind an entry address only with the
   connection-mark reply rule. Without it every reply leaves by the
   host's own uplink with the entry address as source.
3. "The address is there" is not "the service is ready". Add the
   address after the service is ready (`Type=notify` or a check in
   `ExecStartPost`), remove it before the stop.
4. The border-side findings (H5, H6, H7, H9) do not depend on the
   backend kind. Run G repeats them with Cilium backends.
5. Host backends are not in `specs/edge-ecmp.md`. The design needs a
   section before part 2 builds them (proposed text: `specs/edge-ecmp.md`
   §9).
