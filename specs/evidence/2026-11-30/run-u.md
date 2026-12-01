# Run U (round 3): a guest in a fabric zone reaches a private LoadBalancer (T20, probe M)

- Branch `probes-2026-11-30-u` (from `main`). Suite `router-kube`: alpha is
  the router, a k3s server and the spine; zone `home` (`fabric = true`)
  holds `client`; zone `servers` holds beta and `router` (a host, no
  node). Prototype `run-u.patch`.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | **passed** (366 s; the probe prints, asserts nothing) | raw: `run-u-1.txt` |
| 2 | pending | where the packet dies; candidate: zone links as Cilium devices |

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
