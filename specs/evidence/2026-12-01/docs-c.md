# Round 4 doc checks C1 to C4 (official sources, 2026-12-01)

VERIFIED = quoted from an official page or the FRR source at tag
frr-10.7.1. UNCLEAR = not stated; a field check decides.

## C1 Hetzner: routed or on-link

| Fact | Status | Source |
|---|---|---|
| Robot: the server's IPv6 /64 is routed to its link-local address ("This subnet is routed to the link-local IPv6 address …"; gateway `fe80::1`) | VERIFIED | docs.hetzner.com/robot/dedicated-server/network/net-config-debian-ubuntu/ |
| Robot: old VQ/VX models do not route the /64 (on-link) | VERIFIED | docs.hetzner.com/robot/dedicated-server/ip/additional-ip-adresses/ |
| Robot: additional IPv4 subnets are "statically routed on the main IP address"; "Subnets are always routed." | VERIFIED | same |
| Robot: a single additional IP is not routed ("the same configuration as the main IP … a different gateway") | VERIFIED | same |
| Robot: failover IP or subnet routed to the target's main IP | UNCLEAR (the page says to add it to the configuration of every server) | docs.hetzner.com/robot/dedicated-server/ip/failover/ |
| Cloud: the server's /64 routed or on-link | UNCLEAR | docs.hetzner.com/cloud/servers/static-configuration/ |
| Cloud floating IP: "you must configure them inside the operating system" | VERIFIED (whether forwarding works without it: UNCLEAR) | docs.hetzner.com/cloud/floating-ips/faq/ |

## C2 Anti-spoofing

| Fact | Status | Source |
|---|---|---|
| Cloud private Networks drop a source not assigned to (or routed to) the server | VERIFIED | docs.hetzner.com/cloud/networks/faq/ |
| Cloud public interface, Robot: source filtering | UNCLEAR | none found |

## C3 FRR 10.7

| Fact | Status | Source |
|---|---|---|
| BGP routes cannot use kernel resilient nexthop groups (bgpd's nexthop-group hooks are empty; only sharpd and pbrd) | VERIFIED (source) | bgpd/bgp_nhg.c at frr-10.7.1 |
| A zebra-wide "every multipath group resilient" switch exists on master only (PR 22330, after 10.7.0) | VERIFIED | docs.frrouting.org/en/latest/zebra.html |
| staticd `ip route … table N` works in the default VRF (the docs say netns VRFs only; the code allows the default VRF) | VERIFIED (source) | staticd/static_nb_config.c |
| Such a static route resolves its nexthop recursively through main-table routes (BGP); not through a default unless `ip nht resolve-via-default` | VERIFIED (source); the VM proves it (run E) | staticd/static_zebra.c, zebra/zebra_nhg.c |

## C4 Linux ECMP

| Fact | Status | Source |
|---|---|---|
| A normal (hash-threshold) group recomputes ranges when a nexthop goes: some flows on surviving nexthops move ("can result in TCP connections being reset") | VERIFIED | docs.kernel.org/networking/nexthop-group-resilient.html |
| A resilient group moves only the removed nexthop's buckets | VERIFIED | same |

## What it means for edge ECMP

- Hetzner Robot: the server's /64 slice and extra subnets are `routed`
  entries (no NDP per address). A single extra IP is not: use a subnet
  or a failover IP. Failover routing and source filtering are field
  checks.
- Hetzner Cloud floating IP: the docs want the address on the server.
  An address on the border makes Linux deliver it locally (never
  forwarded). Field check: is it routed to the server (then forwarding
  works as is) or on-link (the provider asks ARP/NDP for it)? For an
  on-link entry the border answers ARP/NDP by proxy, with no local
  address (run E tests a provider that asks ARP).
- A backend set change resets some flows on FRR 10.7 (no resilient
  groups for BGP): a stated limit until FRR ships the zebra switch.
