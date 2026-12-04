# Run G: what round 4 did not ask of edge ECMP (round 5, 2026-12-01)

The final review before part 2 (`specs/review-2026-12-01.md`) asked nine
questions of the edge ECMP prototype that round 4 left out.

- Suite: `k3s-data-plane` on branch `probes-2026-12-01-g` (from
  `probes-2026-12-01-e`): the round-4 setup and probes E1 to E8, then
  the round-5 block (probe G). k3s only.
- State when probe G starts: every entry on `alpha`; backends on
  `alpha` (self link), `beta`, `zeta`; the client is the router's
  `198.51.100.7`.
- Four runs. Raw lines: `run-g-1.txt` to `run-g-4.txt`. Suite time: 1024 s
  (run 1).
- Prototype: `run-gh.patch` (against `probes-2026-12-01-e`).

Status words: VERIFIED-VM, REFUTED, NOT-RUN.

## 1. Results

| # | Question | Verdict | Evidence |
|---|---|---|---|
| G1 | Does a forged inside source through an entry address reach a pod? | **gap**: a forged pod address is served like the real client (12 of 12 datagrams logged by the pods; the client 12 of 12). A forged member fabric address did not arrive (0 of 12; where it dies was not traced). A source outside the Service's ranges: 0 of 12 | run 3: `G1 no border guard …` |
| G1 | The border guard (drop `iifname <uplink> daddr <entries> saddr <inside sets>`, prerouting priority -310) | **fix held**: forged pod address 0 of 12, guard counter 24; the client 12 of 12; spread unchanged | run 3: `G1 border guard …`, `G1 border guard counters` |
| G2 | Does the border track entry flows? | VERIFIED-VM: +40 conntrack entries for 40 requests (151 to 191), each held 120 s (`TIME_WAIT`, `ASSURED`); `nf_conntrack_max = 131072` | run 3: `G2 alpha conntrack entries dst .100 …` |
| G2 | `notrack` for entry traffic on a border that is a kube node | **fix held**: 40 of 40 requests answered, 0 entries for their source ports; IPv6, the rewritten home prefix (still tracked), 1 MB TCP and UDP all served; hook order printed (`edgenotrack` at -300 ahead of `ipv4_conntrack_in` at -200) | run 3: `G2 … from source port 44xxx after (notrack)`, `G2 alpha prerouting hooks in order` |
| G3 | A backend dies hard (its uplink drops everything for 14 s), edge sessions with `timers 3 9` | measured: 11 and 18 failed requests of 141 and 95 (runs 2, 3); fail spans up to 3.6 s; the border keeps the dead path until the hold timer ends | `G3 zeta cut off, edge sessions with timers 3 9` |
| G3 | **bgpd aborts when the backend comes back** | **gap** (FRR 10.7.1): in runs 3 and 4 bgpd aborted about 3 s after the fabric sessions reconnected (run 3: on `alpha` and `zeta`): `bgpd/bgp_fsm.c:541: bgp_connect_timer(): assertion (!connection->t_read) failed`. watchfrr restarted bgpd; the prototype's run-time edge config was lost, so the border had 0 paths afterwards (an artefact of the prototype; run 1 ended the same way, its log was not kept). Run 2: 3 paths back. The repro and the fix: `run-r.md` | `run-g-3-bgpd-abort.txt`; `G3 paths after zeta is back` |
| G3 | BFD on the edge sessions, Cilium backends | **NOT-RUN**: in every run the abort above (or, in run 2, lost neighbours on `zeta`) came first. On host backends BFD holds (`run-h.md` H7: 1 failed request against 5 or 6) | `G3 BFD on zeta's sessions to alpha` |
| G4 | Path MTU discovery: a 1300 byte hop between the provider and the client; one backend | **gap**, IPv4: 0 of 5 downloads complete in every run. The pod never learns the path MTU (`ip route get` in the pod shows no `mtu`). This is cilium issue 34380 (open): the error is addressed to the VIP and Cilium does not hand it to the backend. IPv6: 5 of 5 (not traced why) | `G4 a 1300 hop, one backend (zeta)` |
| G4 | The same with three backends, L4 hash | **gap**, IPv4: 0, 2 and 0 of 9 (runs 1 to 3); IPv6 9 of 9 | `G4 a 1300 hop, three backends, L4 hash` |
| G4 | Fix: the border copies the error to every backend | **REFUTED** for Cilium backends, IPv4: 0 of 9 (it holds for host backends, `run-h.md` H6) | `G4 … errors copied: v4` |
| G4 | Fix: L3 hash on the border | **REFUTED** for Cilium backends, IPv4: 1, 0 and 0 of 9; one client then reaches one backend (30 of 30 on `beta`) | `G4 … L3 hash` |
| G4 | Fix: the border clamps the client's MSS (1240 IPv4, 1220 IPv6) | **fix held**: 9 of 9, IPv4 and IPv6 (runs 2, 3; run 1 had a probe defect, an nft keyword as chain name) | `G4 … MSS clamped at the border` |
| G6 | A resilient next-hop group on the border, kept beside FRR | **REFUTED**: zebra reverts every change (`run-h.md` H8); buckets stay 43, 42, 43 after a "leave"; 4 and 5 of 24 flows cut by the short remap | runs 2, 3: `G6 resilient …`, `G6 buckets per nexthop after the leave` |
| G7 | A border that sends what it should not (it widens its own allowed-ips and sends into the edge tunnel) | **holds**: an unlabelled pod, the kubelet and SSH on the node's fabric address: no answer; a ClusterIP: refused at once; control: the public backend pod (labelled `clan.lol/outside=allow`) answers 200 | runs 2, 3: `G7 the border sends into the edge tunnel …` |
| G8 | A backend's Cilium agent restarts | **holds**: the border keeps 3 paths the whole time; 0 failed of 288 and 287 requests; 24 of 24 long flows complete | runs 2, 3: `G8 …` |
| G9 | The DP-S1 source filter of round 2 (`st_tcx`, reads an Ethernet header) on every edge tunnel, ahead of Cilium | **gap**: 8 of 12 forged pod-address datagrams still reach the pods. Hits: 4 on `alpha` (its self link is a veth), 0 on `beta` and `zeta` (WireGuard links, `link/none`) | run 4: `G1 the round-2 filter …`, `G9 … hits (Ethernet-header filter)` |
| G9 | A variant that reads the source address relative to the network header (`st_tcx_net`, `bpf_skb_load_bytes_relative`, `BPF_HDR_START_NET`) | **fix held**: 0 of 12 forged datagrams; hits on all three nodes (4, 5, 3); the client 12 of 12; spread, IPv6 and UDP unchanged. First run with two round fixes together (the sender-truth filter and edge ECMP) | run 4: `G1 the network-header filter too …`, `G9 … hits (network-header filter)`, `G9 spread …` |

## 2. Repeats

| Probe | Run 2 | Run 3 | Run 4 |
|---|---|---|---|
| G1 forged pod address, no guard / guard | 3 of 12 / 0 (bursty sender) | 12 of 12 / 0 | 12 of 12 / 0 |
| G2 `notrack`: entries for the probe's source ports | not counted | 0 | 0 |
| G4 IPv4, one backend | 0 of 5 | 0 of 5 | 0 of 5 |
| G4 IPv4, three backends, L4 hash | 2 of 9 | 0 of 9 | 0 of 9 |
| G4 IPv4, MSS clamped | 9 of 9 | 9 of 9 | 9 of 9 |
| G4 IPv6, every variant | complete | complete | complete |
| G7 the unlabelled pod, the kubelet, SSH | no answer | no answer | no answer |
| G8 failed requests during an agent restart | 0 of 288 | 0 of 287 | 0 of 291 |
| G3 failed requests, `timers 3 9` | 11 of 141 | 18 of 95 | 16 of 109 |
| bgpd abort after the cut | not checked | yes | yes |

## 3. Probe defects

- Run 1: next-hop ids 11 to 13 belong to zebra (the group pointed at
  the wrong links; G6 void, and its cleanup deleted zebra's next hops).
  The Service of G1 was refused by admission (`192.168.77.0/24` and
  `10.1.0.0/16` are not inside the allowed sources; a member /32 and a
  pod /32 are). The MSS clamp used `fwd` as a chain name (an nft
  keyword).
- Runs 1 to 3: the driver's `block()` cuts nothing on these machines
  (run 1); runs 2 and 3 drop everything on the uplink with nft.
- Run 2: the conntrack count for `.113` met 40 entries left by probe E1.
  Run 3 counts by source port.
- Run 3: the filter of G9 was not attached (`bpftool net detach` before
  the attach; exit 240). Run 4 attaches without a detach.
- Runs 2 to 4: BFD on `zeta`'s edge sessions was refused (`Specify
  remote-as or peer-group commands first`): the run-time neighbours were
  gone (runs 3 and 4: bgpd had aborted). In runs 2 and 3 the one-sided
  BFD on `alpha` then kept `zeta` out; run 4 configures the border only
  when the backend took it.

## 4. What it means

1. The public path needs two guards, in this order: the border guard
   (cheap, one hop early) and the sender-truth filter on every edge
   tunnel (it also covers a border that misbehaves). The filter must
   read the network header.
2. A border should hold no state for entries (`notrack`).
3. The MSS clamp at the border is the only path-MTU fix that holds for
   pods. It covers TCP.
4. The bgpd abort is the most serious finding of the round: it is in
   the fabric as built today, not in the prototype (`run-r.md`).
5. A backend's defences hold against its border (G7), and an agent
   restart costs an entry nothing (G8).
