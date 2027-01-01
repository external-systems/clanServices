# What netif is responsible for

netif answers one question: **which links does this machine have, and how
does each one get its addresses, routes, DNS and firewall trust?**

Everything else belongs to something else. This page is the human version
of decision N20 in the contract.

## netif owns

| Thing | How |
|---|---|
| Network cards, VLANs, bonds and bridges: that they exist, their name, MTU, MAC and state | IfState, or NetworkManager profiles in NetworkManager modes |
| Static addresses; DHCP, DHCPv6 and prefix-delegation clients; accepting router advertisements | IfState, and dhcpcd in the unit `netif-dhcpcd@<link>` |
| Default routes, static routes, policy routing on the underlay, route metrics | IfState and dhcpcd |
| DNS servers per link | `netif-dns.service`, which writes systemd-resolved |
| Whether the firewall trusts a link, and a zone label | NixOS firewall settings; read-only facts |
| The hardening settings of every link (no redirects, no source routes, ARP, advertisements) | kernel sysctls, written at boot and on every apply |
| The ownership registry | `clanServices.networking.owners` |
| Which network manager a mode uses | the `modes` service |
| The network step of a deploy and its lockout guard | `netif-apply`, run as `ifstate.service` |
| Facts for other services: link names, zones, MTU, endpoints, the deploy target | exports and read-only options |

## netif never owns

| Thing | Who does |
|---|---|
| Joining Wi-Fi, and DHCP and roaming on Wi-Fi | iwd |
| NAT, port forwarding, firewall rules beyond "trusted or not" | the `router` service, built on netif's zones ([design](../gateway/index.md)) |
| DHCP server, router advertisements for others, DNS server | the `router` service |
| The network between machines | `headscale` (the tailnet) |
| BGP and the public addresses of a cluster | `k3s`, `rke2`, `edge` |
| Pod and Service networking, node addresses | `k3s`, `rke2`, Cilium |
| VPN clients | Tailscale; NetBird and Cloudflare WARP are planned |
| Container and VM ports | Docker, Podman, the hypervisor |
| Hostname, `/etc/hosts`, mDNS, time, proxies | plain NixOS configuration |
| Desktop, Steam, KDE | the machine's configuration in home |
| Network before the root disk is unlocked | nobody: out of scope |

## Three rules

1. **Ask netif.** A module that needs a link, an address or a route
   declares it through netif in the inventory. It never writes IfState
   settings, NetworkManager profiles or `networking.interfaces` itself.
2. **Register what you create.** A daemon that creates links, routes,
   rules or namespaces registers an owner, so IfState leaves them alone.
   See [Ownership and VPNs](ownership.md).
3. **netif renders no NAT and gives a zone no meaning.** A zone is a
   label that the `router` service reads.

## Where a change goes

| You want to | Change |
|---|---|
| add a NIC, VLAN, bond or bridge to a machine | the machine's netif instance in the inventory |
| give a second NIC a lease but no default route | `links.<name>.defaultRoute.ipv4 = false` |
| add NAT or a port forward | the `router` service, never netif |
| run a new VPN client | a registry owner; a preset once a test proves it |
| run VMs with their own public addresses | a netif bridge with `bridge.guestPorts = true`; the guest's address is set in the guest |
| add a mode to a machine | the `modes` service |
| reach a cluster's API from a laptop | the tailnet: a `client` of `headscale`, in any mode |

## Where the packages come from

netif runs on two packages from our pkgs repo (`org-pkgs`, overlay
`overlays.ifstate`): IfState 2.5.x and dhcpcd. The exact versions are in
the versions table of [Verified upstream facts](../reference/upstream-facts.md).

- If nixpkgs ships one of them broken or too old, the fix goes into pkgs,
  with a version check that removes it once nixpkgs catches up.
- The upstream release comes first: pkgs builds the newest release that
  has the fix, unchanged. A patch is used only when no release works.
- It is never fixed in clanServices, in home, or on a machine.
- netif uses `pkgs.dhcpcd_latest` (upstream 10.5.2). nixpkgs' 10.3.2 loses
  leases after a link flap.
- The plain `pkgs.dhcpcd` stays 10.3.2 with a two-commit fix. Machines on
  the stock NixOS DHCP unit need it: 10.5 does not start there yet.
- The build warns when IfState or dhcpcd is newer than the version the
  tests last passed with.
