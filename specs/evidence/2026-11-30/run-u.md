# Run U (round 3): a guest in a fabric zone reaches a private LoadBalancer (T20, probe M)

- Branch `probes-2026-11-30-u` (from `main`). Suite `router-kube`: alpha is
  the router, a k3s server and the spine; zone `home` (`fabric = true`)
  holds `client`; zone `servers` holds beta and `router` (a host, no
  node). Prototype `run-u.patch`.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (366 s; the probe prints, asserts nothing) | raw: `run-u-1.txt` |
| 2 | **passed** (536 s) | raw: `run-u-2.txt`. The drop point and the candidate fix (both zones as devices) |
| 3 | **passed** (541 s) | raw: `run-u-3.txt`. Only the fabric zone as a device |

## Probe M (run 1): VERIFIED-VM: **gap**

Two DaemonSets (busybox httpd; one labelled `clan.lol/outside=allow`),
three fabric-pool Services (ETP Local):

| Request | Result |
|---|---|
| guest (home, `fabric = true`) -> `172.16.1.95` (unlabelled backend, ranges = the zone) | **dropped** (rc 28) |
| guest -> `172.16.1.96` (labelled backend, ranges = the zone) | **dropped** |
| guest -> `172.16.1.97` (ranges = a servers host only) | dropped (expected) |
| servers host -> `172.16.1.96` with a route | dropped (expected) |
| servers host -> `172.16.1.97` (its own range: the control) | **dropped** |
| guest's resolver: static record `service.test` | answered (`198.51.100.80`): split DNS works (router `dns.records`, G14) |

- Every node routes the VIPs to its own loopback dummy (`172.16.1.96 via
  192.168.77.1 dev rflo...`): the route Cilium's local announcement
  installs. Cilium serves a VIP only for traffic that enters on one of
  its devices; the router's zone links are never Cilium devices. So a
  packet from a zone to a VIP, forwarded by a router that is a kube node,
  ends in the dummy. Cilium has the frontend (`172.16.1.96:80/TCP
  LoadBalancer => 10.1.0.16:8080 (active)`).
- Run M's leaves reached a private VIP because they arrive on a fabric
  link (a Cilium device). A router that is NOT a kube node forwards the
  zone's packet into a fabric link toward a node, which is the same path.

## Probe M (run 2): the drop point and a fix (VERIFIED-VM): fix HELD

- Drop point: on alpha, `ip route get 172.16.1.96 from 192.168.10.10 iif
  eth3` -> `dev rflod30ca7a7a3` (the loopback dummy). Cilium's `devices`
  today: the fabric link, the loopback, the WAN (`eth2`); not the zones
  (`eth1` servers, `eth3` home).
- Candidate (at run time): the zone links join Cilium's `devices`, agents
  restarted.

| With the zone links as Cilium devices | Result |
|---|---|
| guest -> VIP, backend labelled `clan.lol/outside=allow`, ranges = the zone | **answered** (HTTP 404 from httpd: reached) |
| guest -> VIP, unlabelled backend, ranges = the zone | dropped: the guest is `world`, the pod guard refuses it (H21, by design) |
| guest -> VIP whose ranges do not name the zone | dropped (Cilium enforces the source ranges) |
| servers-zone host -> the zone's VIP | dropped |
| servers-zone host -> `172.16.1.97` (its own range: the control) | **answered** |
| the router's refusals: zone to zone, WAN to router and cluster ports, H21 labelled pods | **all held** |
| guest -> unlabelled pods on alpha and beta | dropped (H21 holds) |

Design input (T20, UC2):

- **A router that is a kube node puts its `fabric = true` zone links in
  Cilium's `devices`.** Without it no zone host reaches any VIP (run 1).
  The router's nftables policy still judges everything else; the VIP's
  own source ranges and the pod guard judge VIP traffic.
- A guest is `world` for Cilium: a Service meant for guests needs its
  backend pods labelled `clan.lol/outside=allow`, and the zone in its
  source ranges. Fabric leaves (run M) are fabric members and need
  neither label.
- With a zone link in `devices`, Cilium also masquerades pod traffic
  leaving by it (shown in its status line). Pod-to-guest flows then carry
  the router's zone address. To check in part 2: keep the zones out of
  masquerading (`nonMasqueradeCIDRs`), or accept it.
- A router that is not a kube node forwards the guest's packet into a
  fabric link, a Cilium device of the node it reaches: the leaf path of
  run M. Not booted together in this round.
- Split DNS: the router's `dns.records` (G14) answers local names; no
  public record needed.

## Probe M (run 3): only the `fabric = true` zone as a Cilium device (VERIFIED-VM): fix HELD

| With only eth3 (home, `fabric = true`) added | Result |
|---|---|
| guest -> VIP, labelled backend, ranges = the zone | **answered** |
| guest -> VIP, unlabelled backend | dropped (H21) |
| guest -> VIP whose ranges do not name the zone | dropped |
| servers-zone host -> its own VIP (`.97`) | dropped: zone `servers` is no fabric zone and not a device, so no VIP service there (consistent: only fabric zones are inside) |
| the router's refusals, H21 | **all held** |

- The pod-to-guest source check (U4) captured nothing (the guest's
  tcpdump saw no SYN from the pod's `wget`): not a result. Part 2 checks
  whether pods leaving by a fabric zone link are masqueraded (Cilium
  lists eth3 under `Masquerading`).

Design input (T20): on a router that is a kube node, each `fabric = true`
zone link is a Cilium device; other zones are not.
