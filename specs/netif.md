# netif: host networking contract

The current contract for how a machine gets its network: `services/netif`, `services/modes`, the shared IfState base (`lib/ifstate.nix`), the mode mechanism (`lib/modes.nix`), the ownership registry (`lib/ownership.nix`) and the sysctl baseline (`lib/sysctl-baseline.nix`).

- This file states what the code does today. Where text and code differ, the code is right and this file has a bug.
- History (rounds, probe evidence, delivery phases, the retrospective, the full text of every decision) is the old `specs/netif.md` (git commit `07b4427`). It is not the contract.
- The repo-wide contract is `specs/data-plane-contract.md`. Repo-wide decisions `D..` are in `specs/decisions.md`. Gateway decisions `G..` are in `specs/gateway.md`.
- Human pages: `documentation/docs/netif/` and `documentation/docs/services/netif.md`. Edit them with this file.
- Ids: decisions `N1`–`N54`, use cases `U1`–`U20`, threat actors `T1`–`T8`, invariants `I1`–`I13` and `S1`–`S5`, eval checks `E1`–`E12`, known gaps `NETIF-n` and `X-n`. Ids never change.

Status words: `planned` (decided, not built), `built` (in code, eval or unit checked), `proven` (a VM suite marker or a check proves the behaviour), `superseded by <id>`, `revoked`.

No real machine runs netif yet. There are no consumers outside this repo.

## 1. Model and responsibility boundary

| Piece | Role |
|---|---|
| `netif` | The only place a machine's links, addresses, routes, DNS servers and firewall trust are declared (N1). |
| IfState 2.5.1 | Renderer in an `ifstate` mode. The only writer of links, static addresses and static routes. |
| NetworkManager | Renderer in a `networkmanager` mode: plain wired links only (N2). |
| dhcpcd 10.5 (`pkgs.dhcpcd_latest`) | DHCPv4, DHCPv6 and prefix delegation on declared links, IfState modes only (N16, N31). |
| iwd | Owns every Wi-Fi link in every mode (N5). |
| systemd-resolved | Holds DNS per link in every mode (N9). |
| Ownership registry | Names the kernel objects that belong to another daemon, so IfState and NetworkManager leave them alone (N6). |
| Modes | `default` is the parent configuration. Every other mode is a NixOS specialisation. Modes change by reboot only (N3, N24, N52). |
| Network transaction | `netif-apply`, run as `ifstate.service`: apply, DHCP, DNS, verify, commit or roll back (N51, §4). |

### 1.1 What netif owns (N20)

| netif owns | Through |
|---|---|
| Physical NICs, VLANs, bonds, bridges: existence, name, MTU, MAC, state | IfState, or NetworkManager profiles |
| Static addresses; DHCPv4, DHCPv6 and prefix-delegation clients; RA acceptance | IfState, `netif-dhcpcd@<link>` |
| Default and static routes, underlay policy routing, default-route metrics | IfState, dhcpcd, the pre-apply metric hook |
| DNS servers per link | `netif-dns.service` writing systemd-resolved |
| A zone label per link | read-only facts. No link is trusted: there is no `firewall.trust` (DP-N10) |
| The per-link sysctl baseline | `boot.kernel.sysctl` and IfState per-link `sysctl` |
| The ownership registry and its presets | `clanServices.networking.owners` |
| The manager of each mode | the `modes` service |
| The network transaction and its guard | `netif-apply` |
| Facts for consumers | the `netif` and `peer` exports, `clan.networkFacts`, read-only NixOS options |

### 1.2 What netif never owns

| Thing | Owner |
|---|---|
| Wi-Fi association, its DHCP and roaming | iwd (N5) |
| NAT, port forwarding, firewall rules beyond trust | `services/router` (`specs/gateway.md`) |
| DHCP server, RAs sent to others, DNS server | `services/router` |
| WireGuard tunnels, BGP, fabric addresses | `routed-fabric` |
| Pod and Service networking, node addresses | `k3s`, `rke2`, Cilium |
| VPN clients | Tailscale and other registry owners |
| Container and guest ports | Docker, Podman, the hypervisor (N22, N23) |
| Hostname, `/etc/hosts`, mDNS, time, proxies | plain NixOS configuration |
| Network in the initrd | nobody: out of scope (§10) |

### 1.3 Rules that follow

- A module that needs a link, an address or a route asks netif in the inventory. It never sets `networking.interfaces`, IfState settings or NetworkManager profiles for an underlay link itself.
- A daemon that creates kernel network objects registers an owner.
- netif gives a zone no meaning and renders no NAT.
- A change that moves an item of §1.2 into netif needs an owner decision.

## 2. Use cases

The owner's six use cases are `specs/use-cases.md` (UC1 to UC6). The
rows below are the machine classes under them. U15, U16 and U18 were
deleted by the owner on 2026-11-30.

Status is about this repo's VM suites. No use case is live on hardware.

| Id | Use case | Needs from netif | Status |
|---|---|---|---|
| U1 | Steam Deck. Default boot: gamescope on NetworkManager, Wi-Fi and wired ad hoc, Tailscale. `developer`: IfState, iwd, a dock, Tailscale, containers, fabric leaf. | N2–N6, N12, N18, N22, N24 | proven: `netif-desktop`, `netif-modes`, `netif-hotplug`. Steam on the iwd backend needs one check on the Deck. |
| U2 | kamrui-h1. As U1 with KDE; `kubernetes` mode adds a single-node k3s with ClusterMesh. `developer` and `kubernetes` are IfState modes. | U1's list, N4, N27 | proven: U1's suites, `k3s-modes`. A roaming ClusterMesh node (N27) is planned. |
| U3 | Home router. Headless, five ports found by MAC, WAN with prefix delegation, zones, the ISP gateway's MAC on the WAN. | N10, N15, N16, N19, N43, N44, N51 | proven: `netif-dhcp`, `netif`, `gateway-wan`, `router`. |
| U4 | Headless servers (euc-hel-0): stable address, path MTU, untrusted links, no lockout. | N15, N17, N19, N51 | proven: `netif`, `netif-guard`, `netif-transaction`. |
| U5 | VM host with provider MACs (Hetzner Robot). | N23, N37 | proven: `netif-owners` (guests simulated). KubeVirt with Multus and Incus are not proven. |
| U6 | Cloud VMs: DHCP, two NICs with one default, path MTU, NICs by slot. | N16, N17, N21, N26 | proven: `netif-dhcp`, `netif`, `netif-transaction` (`/32` lease). AWS and Azure `ID_PATH` values are not proven. |
| U7 | Proxmox VMs with native routing on `routed-fabric`. | N15 or N26, N17 | proven: as U6. |
| U8 | Bare-metal Kubernetes nodes at home, behind U3. | U4's list | proven: as U4. |
| U9 | A machine behind a gateway: one static default gateway, often on-link. | N20, N21 | proven: `netif` (`NETIF_SWITCH_OK`). |
| U10 | One machine, several roles: modes that differ in kind. | N3, N4, N24 | proven: `netif-modes`. |
| U11 | VM tests in other repos. | N28 | planned. |
| U12 | Gaming desktop, no Wi-Fi: NetworkManager with a static link; `developer` on IfState. | N2, N3, N4, N24 | proven: `netif-desktop`. |
| U13 | Superseded by D149: every machine is dual-stack. | none | none |
| U14 | Superseded by D149: no machine translates for another. | none | none |
| U17 | A public address for a Kubernetes Service at home. | N16 | netif's part (`prefixDelegation.reserve`) is planned. The router keeps the service prefix itself (`specs/gateway.md` G20). |
| U19 | Mixed Hetzner cluster: Robot bare-metal machines and Cloud VMs in one cluster. No cloud controller; the Hetzner CSI driver (day-2) on the Cloud VMs only. | U5, U6; kube: `specs/data-plane-contract.md` §6.1 | planned. |
| U20 | Mixed on-prem cluster: bare-metal machines and Proxmox VMs in one cluster, no cloud controller. | U7, U8; kube: DP-K19 | planned as a named case: the parts are proven, no suite runs the mix. |

Across all: Tailscale works in every mode. WireGuard is `routed-fabric` only. NetBird and Cloudflare WARP presets are planned (N29).

## 3. Decisions

One row per id. Later revisions are folded in. The full original text of each is in the old `specs/netif.md` (git commit `07b4427`).

| Id | Status | Current rule | Proof |
|---|---|---|---|
| N1 | built | netif is the single contract for links, addresses, routes, policy rules, MTU, DNS servers and firewall trust, in every mode. The name stays `netif`. | by construction; N6's eval errors |
| N2 | proven | One manager per configuration: `ifstate` or `networkmanager`. NetworkManager renders one profile `netif-<interface>` per physical link; a VLAN, bond, bridge, tunnel or policy rule in a NetworkManager mode is an eval error. dhcpcd, the DNS writer, "online", the tools and the transaction are IfState-mode only. | `netif-modes` `NETIF_MODES_NETWORKMANAGER_OK`; `netif-desktop` `NETIF_DESKTOP_STATIC_OK` |
| N3 | proven | Modes are NixOS specialisations and change by reboot. A live switch into another mode is refused (N52). Deploy with `--specialisation <booted-mode>` or `boot`. | `netif-modes` `NETIF_MODES_IFSTATE_OK`, `NETIF_MODES_BACK_OK` |
| N4 | proven | An instance's per-machine `modes` setting names the modes it is active in (empty: all). Links, firewall trust and `.link` files render only there; exports, vars and facts stay. An unknown mode is an eval error. netif, `routed-fabric`, `k3s`, `rke2` take the same setting (`lib/mode-scope.nix`); a spine and a server of a multi-machine cluster must be in every mode. | `netif-modes` `NETIF_MODES_FABRIC_OK`; `k3s-modes` `K3S_MODES_OK`; nix-unit `modes.*` |
| N5 | proven | iwd owns Wi-Fi in every mode. An IfState interface named `wl*` is an eval error. IfState mode: iwd configures the link itself, DNS to resolved, `RoutePriorityOffset = 300`. NetworkManager mode: iwd is the backend with `EnableNetworkConfiguration = false`. Known networks are shared through `/var/lib/iwd`. A Wi-Fi link never carries a static address or the deploy target. | `netif-modes` `NETIF_WIFI_OK` (`_IFSTATE_OK`, `_NETWORKMANAGER_OK`, `_SHARED_OK`, `_ROAM_OK`). Steam itself is not VM-testable. |
| N6 | proven | `clanServices.networking.owners.<name>` declares interfaces, netns, address ranges, tables, rule priorities, selectors and session units of another daemon. The base renders them into IfState `parameters.ignore` and NetworkManager `unmanaged`. A `qdiscs` claim (links netif may declare whose root qdisc the owner sets: Cilium's bandwidth manager on its `devices`) renders an IfState default equal to the built-in one with `clear_tc = false`, so a reapply keeps the qdisc and cleans the rest. Presets: `iwd`, `tailscale`, `cilium`, `containers`, `vm`, `wired-hotplug`. Eval errors: IfState declares an owned object; NetBird, WARP, ZeroTier or scripted WireGuard is on without an owner; `networking.firewall.interfaces` names a link that is neither declared nor owned. A service that creates a link claims it in its own module; netif needs no change (`mdmesh`, MD13). | `netif-owners` `NETIF_REGISTRY_OK`, `NETIF_REGISTRY_CONTROL_OK`; `netif-guard` `NETIF_GUARD_OWNERS_OK` |
| N7 | proven | `ifstate.service` is `Before=` and `WantedBy=network-online.target`. Every owner's `sessionUnits` get `After=` and `Wants=network-online.target`. In a NetworkManager mode "online" is NetworkManager's own (built, not asserted). | `netif-owners` `NETIF_REGISTRY_ORDER_OK` |
| N8 | proven | netif relies on these IfState 2.5.1 reconcile facts: undeclared virtual links and named netns are deleted, undeclared NICs set down, undeclared rules deleted once any is declared; `proto dhcp` and `proto ra` routes and addresses with a lifetime are kept; a reapply of an unchanged configuration changes nothing. So every NIC is declared or owned. | `tests/ifstate-noop.nix` in `netif`, `netif-dhcp`, `netif-owners`; `upstream-facts.md` |
| N9 | proven | DNS goes through systemd-resolved in every mode. `netif-dns.service` is the one writer for netif links: static servers (the active bundle's `dns/`, DP-N6) joined with lease files (`/run/netif-dns/`), set per link while it has carrier, reverted otherwise. No global DNS from netif. Scope rules are N50. RA DNS is not read (N39). | `netif-dhcp` `NETIF_DHCP_DNS_BOOT_OK`, `NETIF_DHCP_RENEW_OK`, `NETIF_DHCP_DNS_FLAP_OK` |
| N10 | proven | The seam for router and gateway services: `links.<n>.zone` (a label), `clanServices.netif.zones.<zone>`, `clanServices.netif.links.<interface>`, `/run/netif/pd/<wan>`. Consumers never declare a link. NAT, the DHCP server, RAs and DNS serving are `services/router`. | nix-unit `test_zoneSeam`, `test_zoneNameChecked`; `router` `ROUTER_OK` |
| N11 | built | With the `tailscale` owner on, a declared range that overlaps `100.64.0.0/10` or `fd7a:115c:a1e0::/48` is an eval error. A fabric member that accepts Tailscale routes gets a warning. | nix-unit (`services/netif/tests/eval-tests.nix`) |
| N12 | proven | `clanServices.netif.hotplug.interfaces` lists `^prefix` names of wired links that come and go. In an IfState mode the `wired-hotplug` owner claims them and `netif-hotplug@<link>` runs dhcpcd while plugged in, default at `routeMetric` + 100. A pattern that is not a plain `^prefix` is an eval error. NetworkManager modes need nothing. | `netif-hotplug` `NETIF_HOTPLUG_OK` |
| N13 | built | `clan.core.networking.targetHost` is an underlay address or a name, never a fabric or tunnel address. The check compares canonical IPv6 spellings. | nix-unit `underlay.test_targetHostOnTunnelInAnySpelling` |
| N14 | built | No consumers: settings and exports change with no shims. `schemaVersion` stays 1 and is not bumped. The "contract gate" and "field gate" wording is history; the owner's "best design first" phase (AGENTS.md) governs now. | none (process rule) |
| N15 | proven | `match.mac` finds a NIC by permanent MAC and IfState renames it to the logical name (15 characters at most). A physical link sets exactly one of `interface`, `match.mac`, `match.path`. A missing declared NIC fails `ifstate.service` and the journal names it; everything else still applies (N51: the run is "not clean"). `extraSettings` is a checked IfState passthrough; a key netif renders is an eval error. | `netif` `NETIF_MATCH_MAC_OK`, `NETIF_MATCH_MISSING_LOUD_OK`; `netif-transaction` `NETIF_TRANSACTION_MISSING_BOOT_OK`, `_MISSING_SWITCH_OK` |
| N16 | proven | dhcpcd does three things: the DHCPv4 lease, DHCPv6 addresses, prefix delegation. It reads only netif's file, runs `noipv6rs`, `noipv4ll`, `ipv4only` on a link without DHCPv6, and netif's script instead of the stock hooks. Delegated prefixes are a runtime fact: exports carry `prefixDelegation = {enable; hint; assign; dynamic = true;}`, never a prefix. `/run/netif/pd/<interface>` is absent (none yet in this boot), empty (lost) or the preferred prefixes, sorted (§7). `prefixDelegation.reserve` and the file's path in the exports are planned. | `netif-dhcp` `NETIF_DHCP_LEASES_OK`, `NETIF_DHCP_PD_OK`, `NETIF_DHCP_PD_SET_OK`, `NETIF_DHCP_PD_LOST_OK`, `NETIF_DHCP_IPV4ONLY_OK`, `NETIF_DHCP_CARRIER_OK`, `NETIF_DHCP_FLAP_OK` |
| N17 | built | `links.<n>.pathMtu` (1280 to the link MTU) is published, never set on the link. `routed-fabric` prefers `pathMtu`, then `mtu`, then its own setting. A fabric member whose DHCP default link has neither gets a warning. | nix-unit `test_pathMtuExported`, `test_pathMtuAboveMtuRejected`, routed-fabric `test_netifPathMtuPreferred` |
| N18 | proven | Every default route has a fixed metric; lower wins. netif links 100 (`clanServices.netif.routeMetric`: IfState `preference`, dhcpcd `metric`, `ra_defrtr_metric` written before each apply). Hot-plug links 200. iwd 300 and up. NetworkManager modes: netif profiles 100, other wired 200, Wi-Fi 600. | `netif-dhcp` `NETIF_DHCP_DEFAULT_OK`; `netif` `NETIF_SWITCH_OK`; `netif-hotplug` `NETIF_HOTPLUG_PLUG_OK`; `netif-modes` `NETIF_WIFI_IFSTATE_OK`; `netif-desktop` `NETIF_DESKTOP_ADHOC_OK` |
| N19 | proven | No link is trusted. There is no `firewall.trust` option, and a declared link in `networking.firewall.trustedInterfaces` is an eval error (DP-N10, DP-K6). Services open their own ports by source. netif opens only UDP 546 on DHCPv6 links. | `netif-dhcp` `NETIF_DHCP_TRUST_OK`; `netif-hostile` H01; nix-unit `test_noLinkIsTrusted` |
| N20 | built | §1.1 and §1.2 are normative. | review; N6's eval errors |
| N21 | proven | Per machine and family at most one netif link owns the main-table default. A link is a source when `defaultRoute.<family>` is true (default) and it has: a static gateway outside a policy table, DHCPv4, or `ra = true` with no static IPv6 gateway (N48). With `false`: the lease stays and the router is dropped (`nogateway`); RAs give no default router. A DHCPv4 link with its own table and no main default gets the lease's router as that table's default from the dhcpcd hook (DP-N8). | `netif-dhcp` `NETIF_DHCP_DEFAULT_OK`; nix-unit |
| N22 | proven | The `containers` preset (Docker or Podman on) owns `^docker`, `^br-`, `^podman`, `^veth` and netns `^netns-`. Docker's and Podman's address pools must not overlap a declared range (eval error). Docker with IPv6 sets `clan.networkFacts.forwarding`. | `netif-owners` `NETIF_CONTAINERS_OK` (`_NOOP_OK`, `_CHURN_OK`) |
| N23 | proven | A bridge over exactly one physical member declared by `match.mac` takes that MAC; `mac` sets one by hand. Members are physical, VLAN or bond links, never a bridge. A member takes no addressing and no segment defaults. `bridge.guestPorts = true`: before every apply netif names the bridge's undeclared ports to IfState (`!include /run/netif/guest-ports.yaml`) so they are never deleted. Guest addresses are not netif's. | `netif-owners` `NETIF_VMHOST_OK` (`_MAC_OK`, `_VLAN_OK`, `_GUEST_PORTS_OK`, `_PLAIN_BRIDGE_OK`, `_SHRINK_OK`) |
| N24 | proven | The `modes` service holds, per machine, `modes.<name>.manager`. `default` must be present. `lib/modes.nix` creates `specialisation.<name>` for the others and sets the read-only `clanServices.networking.mode = {name; manager;}` in each configuration (§5). | `netif-modes` `NETIF_MODES_OK`; nix-unit `modes.mechanism.*` |
| N25 | superseded by N51 | The lockout guard is the verify step of the network transaction. What it tests, its outcomes, its state and the `netif-guard` command are §4. | see N51 |
| N26 | proven | `match.path` finds a NIC by udev `ID_PATH`. netif renders a udev `.link` file that renames it to the logical name before IfState runs. cloud-init's network configuration beside netif is an eval error. | `netif` `NETIF_MATCH_PATH_OK`; nix-unit `test_matchPath*`, `test_cloudInitNetworkRejected` |
| N27 | planned | A roaming Kubernetes node uses its fabric loopback as node address. netif's part: an underlay with no static address is valid. The design belongs to the kube contract. | none |
| N28 | planned | Export one module that declares the NixOS test driver's NICs for netif, for VM tests in other repos. | none |
| N29 | planned | NetBird preset (VM-proven against a self-hosted server). Cloudflare WARP preset, checked on a real machine because it cannot run offline. | none |
| N30 | built | Networking packages come from the `org-pkgs` overlay `overlays.ifstate`: IfState 2.5.1 and dhcpcd 10.5.2 as `pkgs.dhcpcd_latest`. A broken package is fixed in pkgs: upstream release first, a patch second. netif asserts IfState ≥ 2.5 and `dhcpcd_latest` ≥ 10.5.0. | assertions in `lib/ifstate.nix`, `services/netif/host.nix`; `netif-dhcp` `NETIF_DHCP_UNIT_OK` |
| N31 | proven | One template unit `netif-dhcpcd@<link>` runs `dhcpcd -B` on `/run/netif/active/dhcpcd/<link>.conf`. It is bound to the link's device, sandboxed, `Restart=on-failure`, and flushes dynamic IPv4 addresses and lease files after every stop. It has no `After=` or `Wants=` on `ifstate.service`: a client restart never starts an apply. `netif-apply` and `netif-dhcp-reconcile.service` start it. | `netif-dhcp` `NETIF_DHCP_UNIT_OK`, `NETIF_DHCP_SUPERVISED_OK`; `netif-transaction` `NETIF_TRANSACTION_NAMES_OK`, `_RENAME_OK`, `_ONE_CLIENT_OK` |
| N32 | proven | `netif-online.service` holds `network-online.target` until every DHCP link that is not `guardRole = "exempt"` has a global address of each requested family, for at most `onlineTimeout` (30 s). Then it warns and continues. Static links never delay "online". | `netif-dhcp` `NETIF_DHCP_ONLINE_OK` |
| N33 | built | A link's DHCP IAID is derived from its instance and link name, not its MAC. A DUID from a clan var is planned. | nix-unit |
| N34 | built | dhcpcd runs with `backoff_cutoff` 16 s (a constant). | nix-unit |
| N35 | built | In an IfState mode the base warns when IfState is ≥ 2.6 or dhcpcd is ≥ 10.6: newer than the suites last passed with. | `lib/ifstate.nix` |
| N36 | proven | `guard.targets` adds addresses that must answer: `{address; port}` is a TCP connect, `{address; interface}` a layer-2 answer, `{address}` a ping. A target is watched (§4.4); `required = true` makes it judged in every run. Pick required targets as available as the gateway: a silent one fails every network change. | `netif-guard` `NETIF_GUARD_TARGET_OK`, `NETIF_GUARD_SPOOF_OK`, `NETIF_GUARD_FIREWALL_OK` |
| N37 | proven | After each apply every guest port listed before it must still be on its bridge. A lost port makes the run "not clean" and the journal names it. | `netif-owners` `NETIF_VMHOST_CHECK_OK` |
| N38 | proven | `netif-drift.timer` runs the dry run every hour (first 15 min after boot). `netif-drift.service` fails when IfState would change something. It never applies. A run during an apply is skipped. | `netif` `NETIF_TOOLS_OK` |
| N39 | built | DNS from router advertisements (RDNSS) is not read. A machine whose IPv6 default comes from RAs and that has no DNS source gets an eval warning. | nix-unit `test_raOnlyWithoutDnsWarned` |
| N40 | revoked | Probe prototypes are not kept in the repo; the `netifProbes` output is removed. A probe's verified facts go to `documentation/docs/reference/upstream-facts.md`. | none |
| N41 | proven | `netif-status [--json]`: every netif link with state, zone, trust, DHCP unit, addresses and DNS; the guard's last verdict; drift; default routes; the owner of every kernel link (`UNOWNED` when nobody's, N52). Read-only. | `netif` `NETIF_TOOLS_OK`; `netif-owners` `NETIF_CONTAINERS_TOOLS_OK` |
| N42 | proven | `netif-preview [system]` prints what an apply would change and changes nothing. Exit 0 nothing, 2 changes, 1 the dry run failed. Every eval error names instance, link, machine and the fix. | `netif` `NETIF_TOOLS_OK` |
| N43 | proven | `mac` on a physical link replaces the NIC's MAC on the wire; `match.mac` still finds the NIC. A bond or bridge member may not set it. | `gateway-wan` `GATEWAY_WAN_OK`; nix-unit `test_macOnPhysical`, `test_macOnMemberRejected` |
| N44 | proven | A priority-tagged WAN is a VLAN link with `vlan.id = 0`; it needs `mac` too. The 802.1p priority bits are not probed. | `gateway-wan` `GATEWAY_WAN_OK` |
| N45 | superseded by D149 | An IPv6-only machine. Every machine is dual-stack. | none |
| N46 | built | The threat model (T1–T8) and the invariants (I1–I13, S1–S5) are part of this contract: §8. Every hostile verdict group has a positive control. | `netif-hostile` `NETIF_HOSTILE_OK` |
| N47 | proven | One sysctl baseline for every link in every mode: no ICMP redirect taken or sent, no source route (`lib/sysctl-baseline.nix`). `boot.kernel.sysctl` writes `all`, `default` and the glob `*` (`mkDefault`); IfState writes the same keys per declared link and restores them on every apply. | `netif-hostile` (H05–H08, H20); nix-unit `test_sysctlBaseline` |
| N48 | proven | A link takes router advertisements only with `ra = true` (default false): prefixes and SLAAC always; a default router only when the link may own the IPv6 default and has no static IPv6 gateway; never a route-information route, an MTU or a hop limit below 64. `default` scope has RAs off. Hot-plug links turn them on. `use_tempaddr = 0` on declared links. Eval: E3, E4, E5. | `netif-hostile` (H02–H04, H15, H16a–d, H23); nix-unit `test_ra*`, `test_dhcp6NeedsRouter` |
| N49 | built | Evaluation checks E1–E12 (§6.4). A configuration that cannot work or can lock the owner out fails the build. Known gap X-2: E10 reads only the NixOS firewall. | nix-unit `test_gatewayChecks`, `test_routeGatewayChecks`, `test_networkAddressRejected`, `test_twoTargetHostsRejected`, `test_deployLinkOpensSsh`, `test_checkWarnings` |
| N50 | proven | A lease sets a closed list: the address, host routes to the lease's server and router, and the router as default on the link that owns the IPv4 default. The lease's mask is never a route (DP-N7). Routes (options 33, 121, 249) only with `dhcp.classlessRoutes`; never the MTU; lease DNS only on a link that owns a default route or says `dhcp.dns = true`. A hot-plug link's DNS is no default route for names while a declared link has carrier and DNS. NetworkManager modes apply the same list as connection settings (§5). | `netif-hostile` (H09–H13, H18a–c, H24); nix-unit `test_dhcpOptionPolicy`, `test_dhcpOptInsNeedDhcp` |
| N51 | proven | One network transaction, `netif-apply`, is `ifstate.service` (§4). A new configuration must prove itself or the last good one is applied again. The deploy link and required links are proven alone, other paths before and after, and an unchanged network never fails a deploy (§4.4, §4.5). Known gap NETIF-9. | `checks.netif-guard-logic` `NETIF_GUARD_LOGIC_OK`; `netif-guard` `NETIF_GUARD_OK`; `netif-transaction` `NETIF_TRANSACTION_OK`; `netif-dhcp` `NETIF_DHCP_GUARD_*_OK` |
| N52 | proven | One manager per boot: `/run/netif/mode` keeps the mode the boot started in, and a `switch` or `test` into a configuration of another mode is refused before any unit is touched (`boot` is allowed). A changed manager under the same mode name is refused too (DP-N9). Guard state is per mode. | `netif-modes` `NETIF_MODES_SWITCH_REFUSED_OK`; nix-unit `mechanism.test_oneManagerPerBoot` |
| N53 | proven | Every declared link carries `arp_ignore = 1` and `arp_announce = 2`, through IfState's per-link `sysctl`. A host on one LAN cannot map the machine's addresses on other links. | `netif-hostile` (H19 with two controls) |
| N54 | proven | A strict reverse-path filter on every machine with netif links in an IfState mode (`networking.firewall.checkReversePath = "strict"`, weaker than `mkDefault`): a packet whose answer would leave by another link is dropped. NixOS's default is `loose`, which answers a neighbour that speaks with a source of another link, by that other link. A service that needs another filter sets its own: the kube services `loose` (Cilium), the router none (its own table); fabric links are exempt by routed-fabric's rule. With N50 a lease's subnet is no route, so hosts of that subnet are not answered on a link that does not own the default. Found in part 2: H14 had passed only because nobody held the forged address. | `netif-hostile` H14 (the source is the rogue DHCP server's real address); nix-unit `test_strictReversePath` |
| N55 | built | No LLMNR on any machine with netif (`services.resolved.settings.Resolve.LLMNR = "false"`): systemd-resolved would answer name queries on UDP and TCP 5355 on every address of every link, and no link is trusted (N19). Names come from DNS only. Found by probe 1206 (listener inventory). | nix-unit `test_noLlmnr`; `netif-hostile` H25 |
| N56 | built | A system whose `ifstate.yaml` includes a secret that was never generated does not build (`system.checks`). clan-core gives such a var the path `/no-such-path`; IfState then refuses the whole file at boot and the guard rolls the network back, so the new links are missing on a machine that looks healthy. Found on a real server on 2026-12-27: an `edge` tunnel without its preshared key. The check is no part of the bundle, so it never changes the bundle's path (N51). | nix-unit `test_missingSecretsRefused`; by hand, a build without the preshared keys |

## 4. The network transaction

As built in `services/netif/apply.py`, `services/netif/guard.nix` and `services/netif/host.nix`.

### 4.1 When it runs

- `ifstate.service` runs `netif-apply --runtime <runtime.json> [--no-guard] <bundle>` when the machine is in an IfState mode and has netif links or hot-plug prefixes (`clanServices.netif.transaction`).
- It runs at boot, on every `switch-to-configuration switch|test` (also one that changed nothing in the network: the unit is a oneshot without `RemainAfterExit`), and on `systemctl restart ifstate.service`.
- `TimeoutStartSec` is 300 + 2 × `guard.timeout` seconds.
- `/run/netif/lock` serialises it with `netif-apply --reconcile-dhcp` (`netif-dhcp-reconcile.service`, started by udev when a declared DHCP link or a hot-plug link appears or is renamed).
- `guard.enable` is true by default on a machine with no X server, display manager or gamescope. With it off the program gets `--no-guard`.
- Without the transaction (an IfState mode with no netif link) the stock unit runs. Declared physical NICs come from netif only, so the missing-NIC check is netif-apply's.

### 4.2 The bundle and the runtime file

The bundle is one store path, `netif-bundle`. Its path changes exactly when something in it changes.

| File | Content |
|---|---|
| `ifstate.yaml` | this generation's IfState configuration |
| `manifest.json` | what the guard tests (version 2), §4.4 |
| `dhcpcd/<link>.conf` | one per DHCP link |
| `dns/<link>.dns` | the static DNS servers of a link that declares some (DP-N6) |
| `dhcpcd-hotplug.conf` | only with hot-plug prefixes |

The runtime file is not network state and never changes the bundle: `mode`, `timeout`, `replaces`, the pre-apply hooks (`preApply`), the DNS writer (`dnsApply`), the guest-port check (`guestCheck`), and `raOff` (the declared IfState links and the owners' name patterns).

Not in the bundle: the firewall, the sysctl baseline of `boot.kernel.sysctl`, and `networking.nameservers` (resolved's global servers).

### 4.3 One activation

`activate` is the one function for an apply and for a rollback. In order:

1. For a rollback only: merge the running generation's `parameters.ignore` lists into the last good YAML (`/run/netif/guard/rollback.yaml`), so what an owner got in the failed generation is not deleted. If the merge fails, the last good YAML is applied as it is.
2. Write `accept_ra = 0` on every link that is not `lo`, not in the IfState configuration and not matched by an owner's pattern.
3. Run the pre-apply hooks: write `ra_defrtr_metric` (N18; hot-plug links skipped), list guest ports (N23).
4. `ifstatecli --config <yaml> apply`.
5. Point `/run/netif/active` at the bundle (atomic rename).
6. Reconcile DHCP: start the client of each DHCP link that exists; stop and start a client only when its file changed (S1); stop the clients of links that are no longer DHCP links; start `netif-hotplug@` for present hot-plug links.
7. Run the DNS writer. It reads the static servers of the active bundle (`/run/netif/active/dns/`), so a rollback puts them back (DP-N6).
8. Check that every declared physical NIC exists and that guest ports are still attached.

No step is skipped when an earlier one fails. The activation is **clean** when IfState exited 0, no physical NIC is missing and the guest-port check passed.

### 4.4 What the guard tests

The manifest names only netif's own declarations (I5). A default route, gateway or neighbour of another owner (BGP, Cilium, Tailscale) never passes or fails it. Every link has a guard role (`roles` in the manifest):

| Role | Which link | How its paths are judged |
|---|---|---|
| `deploy` | the link that holds the address of `clan.core.networking.targetHost`. When the target is a name or a leased address, every link that owns a default route. | Proven on its own, always (DP-N1). It cannot be `exempt`: eval error (DP-N10). |
| `required` | `guardRole = "required"` | Proven on its own, always. |
| `watched` | the default | Judged before and after (DP-N2): a path that answered just before the change must answer after it. A path that was already down is not judged, and the log says so. At a boot nothing is active, so the reference is the last good proof (R29): each committed run keeps what it proved per mode (`/var/lib/netif/guard/<mode>/proof.json`); at a boot a path the last good network had too, on a link whose configuration did not change (the manifest's per-link digest), is not judged, and a path that is new or on a changed link is judged unless it was down at the last commit. An unchanged bundle at a boot is `unchanged` (DP-N3). At the first boot of a mode (no proof yet) every path is judged. |
| `exempt` | `guardRole = "exempt"` (a roaming link) | Not in the manifest. Nothing of it is tested. |

A declared target has the role of its `interface`; without one it is watched. A target with `required = true` is judged in every run, like a required link.

| Manifest key | Entries | Test |
|---|---|---|
| `addresses` | every static address of a link that is not exempt | the address is on the link, not `dadfailed`, not tentative (tentative passes on a link without carrier). Each must pass, always. |
| `gateways` | every static gateway of such a link, also one in a policy table | a layer-2 answer (`arping`, `ndisc6`). A path. |
| `defaults` | per family, the link that owns the default | static: the route is there and its gateway answers at layer 2. dhcp, ra: a default of that protocol on the link, and its gateway answers. A path. |
| `leases` | a DHCPv4 link with a policy table and no main default | a global dynamic address with carrier, and a `proto dhcp` default on the link in any table whose gateway answers. The dhcpcd hook installs that default in the link's table (DP-N8). A path. |
| `targets` | `guard.targets` | `tcp` connect, `neigh` layer-2 answer, or `ping`. A path. |
| `roles`, `physical`, `dhcp`, `hotplug`, `guestBridges`, `routeMetric` | used by the rule and the activation, not tested | |

- Every path is judged on its own. There is no pool per family: a broken deploy link fails the run though another link answers (NETIF-1, closed).
- Just before the first apply the guard asks every path of the active network once (two tries). That answer is the reference for the watched paths of B and of L.
- One deadline for everything: `guard.timeout` (45 s, 5 to 300). The checks repeat once a second. A good run returns as soon as all pass.
- `ifstate.service` runs at the end of a switch, after the new firewall is loaded, so the targets are judged with it (`NETIF_GUARD_FIREWALL_OK`).

### 4.5 Outcomes

B is this generation's bundle. L is the last good bundle of this mode. A is the bundle that was active when the run began.

| Row | Apply of B | Obligations of B | L and A | Outcome (`status.json`) | Exit | Kernel holds | Recorded |
|---|---|---|---|---|---|---|---|
| 1 | clean | pass | any | `committed` | 0 | B | `good := B`, GC root, `bad` removed |
| 2 | not clean | pass | any | `unclean` | 1 | B | nothing |
| 1a | any | fail | L = B and A = B: nothing changed | `unchanged-unproven` | 0 | B | nothing |
| 3 | any | fail | no L, or L = B applied over another network | `unverified` | 1 | B | nothing |
| 4 | any | fail | L ≠ B, L applies clean and passes | `rolled-back` | 1 | L | `bad := B` |
| 4u | any | fail | L ≠ B, the apply of L is not clean, L passes | `rolled-back-unclean` | 1 | L | `bad := B` |
| 5 | any | fail | L ≠ B, L applies clean and fails too | `undecided` | 1 | L | nothing |
| 5o | any | fail | as 5, and `guard.replaces` = L | `committed-unproven` | 0 | B | `good := B`, `bad` removed |
| 6 | any | fail | L ≠ B, the apply of L is not clean and L fails | `rollback-failed` | 1 | whatever L's apply left | nothing |
| 7 | not tried | not tried | `bad` = B, L ≠ B | `still-rolled-back` | 1 | L | nothing |
| i | interrupted (SIGTERM) | – | L ≠ B | `interrupted-rolled-back` | 1 | L, not verified | nothing |
| i0 | interrupted (SIGTERM) | – | no other L | `interrupted` | 1 | B, unproven | nothing |
| – | any | not tested (`--no-guard`) | – | `unguarded` | 0 clean, 1 not | B | nothing |

- A bundle with no readable manifest of version 2 exits 1 before anything is applied. A last good bundle with no readable manifest counts as none.
- L is judged by its own manifest and its own targets (DP-N4). A new target of B that never answers is B's fault: row 4.
- `ifstate.service` fails on every outcome but `committed`, `committed-unproven`, `unchanged-unproven` and a clean `unguarded`. `switch-to-configuration` then exits 4 and the deploy reports a failure.
- **A deploy that changes nothing in the network never fails because of the network (DP-N3).** Row 1a: the bundle was proven before and is still applied, so the fault is outside the machine. The price of the rule (Q1): a real change during an outage of the deploy link is refused (row 5).
- **An interrupted run ends on the last good network (DP-N5).** Before the first apply the run writes the marker `pending` (the path of B) and the status `pending`. SIGTERM (a stop, the unit's timeout) applies L at once and ends as row i; L is not verified, there is no time. A run that finds the marker (after a kill, a power loss, a reboot) applies L first and then judges B as always.
- **The retry round (DP-N3, DP-N5).** `netif-guard-retry.timer` runs `netif-apply --retry` every two minutes. After `undecided` or `unchanged-unproven` it asks the paths of the active network (at most 10 s); only when they answer it restarts `ifstate.service`. With a marker and no run it restarts `ifstate.service` at once. It never acts on another outcome, and it applies nothing while the fault is still there. `ifstate.service` has no `Restart=`: its timeout ends in a rollback, and a restart would apply the same network again.
- Row 6 needs both: an apply of L that is not clean AND an L that does not answer. An apply that is only not clean (a missing NIC, a stopped guest) is row 4u (NETIF-2, closed).
- The rollback restores the network (IfState YAML, DHCP clients, static DNS), never the NixOS generation or the firewall.
- Time bound (S3): a failing run ends within two timeouts plus two applies.

### 4.6 State

| Path | Content |
|---|---|
| `/var/lib/netif/guard/<mode>/good` | symlink to L |
| `/nix/var/nix/gcroots/netif-guard-<mode>-good` | GC root for L |
| `/var/lib/netif/guard/<mode>/bad` | the path of the bundle marked bad |
| `/var/lib/netif/guard/<mode>/pending` | the path of the bundle a run applied and has not judged yet; removed when the run ends |
| `/run/netif/active` | the bundle the kernel holds |
| `/run/netif/guard/status.json` | this boot's last run: `outcome`, `bundle`, `good`, `active`, `failed`, `failedWithLastGood`, `time` |
| `/run/netif/guard/rollback.yaml` | the merged YAML of the last rollback |

`status.json` is written twice: `pending` before the first apply, the outcome when the run ends. A killed run leaves `pending`.

### 4.7 The override and the command

- `clanServices.netif.guard.replaces = "/nix/store/…-netif-bundle"` names the last good bundle. It changes row 5 only (row 5o). While L still answers, a failing B is rolled back as always. It is used up by construction: afterwards L is another bundle. It warns at evaluation while set.
- `netif-guard status`: mode, this generation's bundle, active, good, bad, replaces, the last status.
- `netif-guard retry`: remove the bad mark and restart `ifstate.service`.
- `netif-guard force`: apply this generation's bundle with `--no-guard`. Nothing is recorded. For a console.
- Any other argument: usage, exit 2.

### 4.8 Limits

- The guard proves outbound reachability only. A firewall rule that closes inbound SSH is invisible to it (E10 is the static half; X-2).
- A spoofed ARP or ND answer passes a layer-2 probe. A TCP target that is `required` does not (`NETIF_GUARD_SPOOF_OK`, H21). A watched TCP target that was already down before the change is not judged, so it is no proof then: during an outage of the real gateway a neighbour that answers for its address lets a change pass. The machine was cut off before that change; the deploy did not lock it out.
- A machine whose only default comes from Wi-Fi has no netif default to judge.
- A last good YAML that names a runtime `!include` the running generation no longer provides makes the rollback fail (`rollback-failed`).

## 5. Modes

As built in `services/modes/default.nix` and `lib/modes.nix`.

- **The service.** `modes`, role `default`, one setting per machine: `modes.<name>.manager = "ifstate" | "networkmanager"`. Default: `{default.manager = "ifstate";}`. Eval errors: no `default` entry; a name that is not `[a-z][a-z0-9-]*`; a machine in more than one `modes` instance.
- **The mechanism.** `lib/modes.nix` is imported by the shared base, by netif and by the registry, so the options exist with or without the service.

| Option | Kind | Meaning |
|---|---|---|
| `clanServices.networking.modes` | attrs of `{manager}` | The machine's modes. Empty: one mode `default` with IfState. |
| `clanServices.networking.currentMode` | internal string, default `default` | Set only by `lib/modes.nix`, in each specialisation. |
| `clanServices.networking.mode` | read-only `{name; manager;}` | What every module gates on. `manager` defaults to `ifstate`. |

- In the `default` configuration every other mode becomes `specialisation.<name>` that sets only `currentMode`.
- The shared base follows the mode: `networking.ifstate.enable` and `networking.networkmanager.enable` are forced from `mode.manager`; systemd-networkd, `networking.useDHCP` and `networking.interfaces` are forced off in every mode.
- **One manager per boot (N52, DP-N9).** Two tmpfiles `f` lines write `/run/netif/mode` and `/run/netif/manager` once per boot. `system.preSwitchChecks.netif-mode` refuses a `switch` or `test` when the booted mode's name differs from the new configuration's, and also when the name is the same and the manager differs (a mode whose `manager` was edited); `boot` passes.
- **What a `networkmanager` mode gets.** One profile `netif-<interface>` per physical netif link (method, addresses, gateway on the first address, routes, DNS, metric 100, `never-default` from `defaultRoute`); `no-auto-default` for netif's links; other wired links at metric 200; iwd as the Wi-Fi backend; registry owners unmanaged (an owner pattern that is not `^prefix` is an eval error); NICs of other modes unmanaged; a udev `.link` rename for `match.mac`. No dhcpcd units, no DNS writer, no transaction, no guard, no tools.
- **The lease policy in a `networkmanager` mode (DP-N7, DP-N11).** The same closed list as N50, as connection settings: `ipv4.ignore-auto-routes` unless `dhcp.classlessRoutes`; `ignore-auto-dns` unless the link takes lease DNS; `ethernet.mtu` and `ipv6.mtu` always explicit (1500 when the link sets none); `ipv6.ignore-auto-routes` unless the link owns the RA default; `addr-gen-mode = eui64` and `ip6-privacy = 0` (S5). `ignore-auto-routes` also drops the lease's router, so on a DHCP link that owns the IPv4 default one dispatcher script (`netif-nm-lease-default`, on `up` and `dhcp4-change`) adds only `default via <first lease router>` at netif's metric. Every declared link gets the per-link sysctl baseline through `boot.kernel.sysctl` (`arp_ignore = 1`, `arp_announce = 2`, `accept_ra_min_hop_limit = 64`, `accept_ra_rt_info_max_plen = 0`, `accept_ra_mtu = 0`): systemd-sysctl at boot, udev when the link appears. Limits: the lease's own subnet stays a connected route (the kernel's prefix route); a link that owns the RA default takes the advertisement's routes; undeclared links keep NetworkManager's default profile (N12).
- **Mode scoping (N4).** `settings.modes` on a netif instance; empty means every mode. The same NIC may belong to one instance per mode.

## 6. Options

### 6.1 Instance settings (`roles.default`, per machine or as segment defaults)

| Option | Type | Default | Meaning |
|---|---|---|---|
| `endpoint` | null or string | null | Explicit reachable address. First in `peer.hosts`; the export's `endpoint`. |
| `modes` | list of string | `[]` | Modes this instance is active in. Empty: all. |
| `targetHost` | bool | false | Export this machine's deploy target (`mkDefault`). One instance per machine (E7). |
| `mtu` | null or 68–65535 | null | Segment default MTU. |
| `nameservers` | list of address | `[]` | Segment default DNS servers. |
| `dhcp.ipv4`, `dhcp.ipv6` | bool | false | Segment default addressing mode. |
| `gateway.ipv4`, `gateway.ipv6` | null or address | null | Segment default gateway. |
| `defaultRoute.ipv4`, `defaultRoute.ipv6` | bool | true | Segment default for the link option. |
| `links` | attrs of link | `{}` | The machine's logical links in this segment. |

### 6.2 Link options (`links.<logical>`)

| Option | Type | Default | Meaning |
|---|---|---|---|
| `interface` | null or string | null | Kernel name of a physical link. Derived for VLANs (`<parent>.<id>`) and for bonds and bridges (the logical name). |
| `match.mac` | null or MAC | null | Find the NIC by permanent MAC; renamed to the logical name. |
| `match.path` | null or string | null | Find the NIC by udev `ID_PATH`; renamed by a `.link` file. |
| `kind` | null or `physical`, `vlan`, `bond`, `bridge` | null | Null derives it from the indicators below. Set `bridge` for an empty bridge. |
| `vlan.id`, `vlan.parent` | null or int, null or string | null | 802.1Q id (0 to 4094) and the parent's logical name. |
| `bond.mode`, `bond.members` | null or string, list | null, `[]` | Bond mode (default `802.3ad`, `miimon` 100) and physical member links. |
| `bridge.members` | list of string | `[]` | Physical, VLAN or bond member links. |
| `bridge.guestPorts` | bool | false | Undeclared ports belong to a hypervisor (N23, N37). |
| `mac` | null or MAC | null | The MAC the link presents (N23, N43). |
| `static.ipv4`, `static.ipv6` | list of CIDR | `[]` | Static addresses with prefix length. |
| `dhcp.ipv4`, `dhcp.ipv6` | null or bool | null | DHCP on the link. Null inherits the segment. |
| `dhcp.classlessRoutes` | bool | false | Install the routes of a DHCPv4 lease (N50). |
| `dhcp.dns` | null or bool | null | Use lease DNS. Null: only when the link owns a default route (N50). |
| `dhcp.prefixDelegation.enable` | bool | false | Ask for a delegated prefix (needs `dhcp.ipv6`). |
| `dhcp.prefixDelegation.hint` | 48–64 | 56 | Requested prefix length. |
| `dhcp.prefixDelegation.assign` | list of `{instance; link; subnet; length;}` | `[]` | Links that each get one subnet. `instance` null: this one. `length` default 64. |
| `guardRole` | `required`, `watched`, `exempt` | `watched` | How the lockout guard judges the link (§4.4). `required`: proven on its own in every run. `watched`: what answered before a change must answer after it. `exempt`: nothing of the link is tested, and "online" does not wait for it (a roaming link). The deploy link is always proven and cannot be exempt (DP-N10). |
| `ra` | bool | false | Accept router advertisements (N48). |
| `defaultRoute.ipv4`, `defaultRoute.ipv6` | null or bool | null | May the link install the main-table default (N21). Null inherits the segment. |
| `gateway.ipv4`, `gateway.ipv6` | null or address | null | Default gateway. Null inherits the segment. |
| `gateway.onLink` | bool | false | The gateway is on no connected subnet of the link. |
| `mtu` | null or 68–65535 | null | Link MTU. Null inherits the segment. |
| `pathMtu` | null or 1280–65535 | null | Smallest MTU towards peers. Published, not applied (N17). |
| `nameservers` | list of address | `[]` | DNS servers for this link. Empty: the segment default. |
| `routes` | list of `{destination; gateway; onLink;}` | `[]` | Static routes, always in the main table. |
| `routingPolicy.table` | null or u32 | null | Policy table for the link's default gateway. Reserved: 0, 200, 201, 250, 253, 254, 255, 2004, 2005. |
| `routingPolicy.from`, `.to` | list of CIDR | `[]` | Selectors. `from` rules at `priority` + i, `to` rules at `priority` + 50 + i. No `0.0.0.0/0` or `::/0`. |
| `routingPolicy.priority` | int | 100 | Base rule priority. |
| `zone` | null or `[a-z][a-z0-9-]*` | null | A label for consumers (N10). |
| `endpoint` | bool | false | Export the link's static addresses as peer hosts. Needs a static address. |
| `extraSettings` | attrs | `{}` | Checked IfState passthrough (N15). |

### 6.3 Machine options (NixOS)

| Option | Type | Default | Meaning |
|---|---|---|---|
| `clanServices.netif.guard.enable` | bool | true without a display manager or gamescope | Run the guard (§4). |
| `clanServices.netif.guard.timeout` | 5–300 | 45 | Seconds to wait for every obligation. |
| `clanServices.netif.guard.targets` | list of `{address; interface; port; required;}` | `[]` | Extra addresses that must answer (N36). `required` (false): judged in every run. |
| `clanServices.netif.guard.replaces` | null or bundle path | null | The one-shot override (§4.7). |
| `clanServices.netif.routeMetric` | positive int | 100 | Metric of netif's default routes (N18). |
| `clanServices.netif.hotplug.interfaces` | list of `^prefix` | `[]` | Hot-plugged wired links (N12). |
| `clanServices.netif.onlineTimeout` | positive int | 30 | Seconds "online" waits for DHCP (N32). |
| `clanServices.networking.owners.<name>` | owner | presets | The ownership registry: `enable`, `interfaces`, `netns`, `addresses`, `tables`, `rulePriorities`, `routes`, `rules`, `sessionUnits` (N6). |
| `clanServices.networking.reservedPorts` | list of string | `[]` | Ports kept out of the ephemeral range, beside every WireGuard listen port. |

Internal and read-only: `clanServices.netif.bundle`, `.runtime`, `.applyCommand`, `.transaction`, `.guard.manifest`. Internal, set by netif: `.guestBridges`, `.otherModeInterfaces`.

### 6.4 Evaluation checks

Errors unless marked. Each message names the instance, link, machine and fix.

| Id | Check |
|---|---|
| E1 | A static gateway outside the link's static subnets, unless `gateway.onLink`, DHCP for that family, or an `fe80:` gateway. |
| E2 | The same for each `routes[].gateway`, unless the route or the link sets `onLink`. |
| E3 | A DHCPv6 link that may own the IPv6 default with neither `ra` nor a static gateway. |
| E4 | `ra = true` on a bond or bridge member. |
| E5 | Warning: `ra = true` on a bridge with `bridge.guestPorts`. |
| E6 | `dhcp.classlessRoutes` without `dhcp.ipv4`; `dhcp.dns` without DHCP. |
| E7 | More than one netif instance sets `targetHost` on one machine. |
| E8 | Warning: the guard has nothing to test. |
| E9 | Warning: netif declares links and `networking.firewall.enable` is false. |
| E10 | The deploy link lets no sshd port in: not trusted, and the port is in neither the global nor the link's allowed TCP ports of the NixOS firewall. Skipped when the deploy address comes from `endpoint`, or sshd or the firewall is off (X-2). |
| E11 | A static IPv4 address that is its subnet's network or broadcast address. |
| E12 | A hot-plug pattern that is not a plain `^prefix`. |

Further errors: more than one link kind indicator; a `kind` that does not match; a VLAN without a valid parent; a bond without members; a bridge inside a bridge; a member with addressing; one member in two bonds or bridges; DHCP and static addresses of one family on one link; prefix-delegation rules (needs `dhcp.ipv6`, targets exist, unique subnet ids that fit, one delegating link per target); `endpoint` without a static address; an interface name over 15 characters; a reserved or selector-less policy table; one interface in two instances; more than one default owner per family (N21); a policy table or rule priority used by two instances; a mode name the machine does not have; `extraSettings` that collide; `pathMtu` above `mtu`; cloud-init networking; systemd-networkd or `networking.useDHCP` on; a deploy target on a fabric address; WireGuard listen ports not unique; overlapping allocation pools.

## 7. Exports and facts

### 7.1 Clan exports

| Export | Scope | Fields |
|---|---|---|
| `networking` | instance | `priority = 1100` |
| `peer` | machine in instance | `hosts`: the endpoint first, then each `endpoint = true` link's first static IPv4 and IPv6 address |
| `netif` | machine in instance | below |

The `netif` export (`services/netif/netif-interface.nix`), `schemaVersion` 1. Every leaf has a default. It carries what a consumer reads and nothing else; the endpoint travels as `peer.hosts`.

| Field | Meaning |
|---|---|
| `mtu`, `pathMtu` | the smallest link `mtu` and the smallest link `pathMtu`, or null |
| `links.<logical>.interface` | resolved kernel name |
| `links.<logical>.addresses` | static addresses with prefix length |
| `links.<logical>.dhcp4`, `dhcp6` | DHCPv4 addressing; DHCPv6 addressing |
| `links.<logical>.mtu`, `pathMtu` | the link's own `mtu` and `pathMtu`, or null (D176) |
| `links.<logical>.gatewayInMain` | the link owns a main-table default of either family |
| `links.<logical>.zone` | the label (N10) |

Consumers: `routed-fabric` (tunnel MTU, a member's DHCP and static addresses), `site` (the node link: its interface, static addresses, DHCP modes and MTU), `k3s` and `rke2` (Cilium devices: the link of the default route; node addresses). The exports stay in every mode, also for an instance that is not active (N4).

### 7.2 NixOS facts on the machine

| Fact | Content |
|---|---|
| `clanServices.netif.zones.<zone>` | read-only sorted interface names |
| `clanServices.netif.links.<interface>` | resolved host facts of every non-member link of the active instances: `instance`, `logical`, `kind`, `zone`, `guardRole`, `dhcp4`, `dhcp6`, `ra`, `static4`, `static6`, `addresses`, `gateway4`, `gateway6`, `onLink`, `default4`, `default6`, `defaultSource4` (`static`, `dhcp`), `defaultSource6` (`static`, `ra`), `policyTable`, `mtu`, `nameservers`, `routes`, `classlessRoutes`, `dhcpDns`, `matchMac`, `prefixDelegation`. Set by netif only; other modules read it. |
| `clan.core.networking.targetHost` | `root@<address>` (`mkDefault`) when `targetHost` is set |

### 7.3 Runtime files

| Path | Content |
|---|---|
| `/run/netif/pd/<interface>` | Delegated prefixes of the last DHCPv6 reply with non-zero preferred and valid lifetimes, one per line, sorted. Absent: no delegation in this boot yet. Empty: lost. Written by rename, only on change, never removed. |
| `/run/netif-dns/<link>.dhcp{4,6}.{dns,domain}` | lease DNS, written by dhcpcd's script |
| `/etc/netif/dns/<link>.dns` | static servers of this generation (the DNS writer reads the active bundle's copy) |
| `/run/netif/guest-ports.yaml`, `.list` | the ignore regex and the port list of the last apply |
| `/run/netif/mode` | the mode this boot started in |

Units: `ifstate.service`, `netif-dhcpcd@<link>`, `netif-hotplug@<link>`, `netif-dhcp-reconcile`, `netif-dns`, `netif-online`, `netif-drift` and its timer. Commands: `netif-guard`, `netif-status`, `netif-preview`.

## 8. Invariants

### 8.1 Threat model (N46)

| Actor | Who | Must not achieve |
|---|---|---|
| T1 | A hostile host on a LAN of the machine | Move routes, add an address or route, become DNS for all names, open a port. |
| T2 | A rogue DHCP server on a declared DHCP link | Anything beyond address, mask, and (on the default-owning link) the router and DNS. |
| T3 | A rogue DHCP server on a hot-plug link | Take traffic from a declared link that is up; change MTU; add routes. |
| T4 | A rogue RA sender | Any effect on a link without `ra`. With `ra`: no route information, MTU or hop limit. |
| T5 | A hostile Wi-Fi access point | Take traffic from a wired link that is up. Residual: iwd's client. |
| T6 | A guest on a guest-ports bridge | Any route, address or DNS on the host. |
| T7 | The owner's bad deploy | Lose the path that worked before the deploy. |
| T8 | A bad deploy while booted in another mode | Two managers on one running system. |

Stated limits: on the link that owns the default, its DHCP server (and with `ra` any RA sender) picks the gateway; ARP poisoning of the real gateway is a switch's to stop; the guard sees outbound reachability only.

### 8.2 Safety and stability invariants

| Id | Invariant | Decision | Proof |
|---|---|---|---|
| I1 | No lockout by deploy: after a run with an L, the kernel holds B only if B's obligations passed in that run, or the owner named L in `guard.replaces` and L failed too. Otherwise L. Also after a stop or a kill mid-change (DP-N5). | N51 | `netif-guard` (`NETIF_GUARD_INTERRUPTED_OK`, H22) |
| I2 | Do no harm: the guard changes the network only when an obligation failed. | N51 | `netif-guard` (row 2) |
| I3 | Only proven bundles are recorded as good; the override records `committed-unproven`. | N51 | `checks.netif-guard-logic` |
| I4 | A bad bundle is not retried until it changes or `netif-guard retry`. | N51 | `netif-guard` `NETIF_GUARD_ROLLBACK_OK` |
| I5 | Own evidence only: every obligation names a netif link or a declared target. | N51 | `netif-guard` `NETIF_GUARD_FOREIGN_DEFAULT_OK` |
| I6 | A missing NIC blocks nothing: every other link gets addresses, DHCP and DNS; the unit fails afterwards. | N15, N51 | `netif-transaction` `NETIF_TRANSACTION_MISSING_BOOT_OK` |
| I7 | No redirect, no source route on any link, in any mode. | N47 | `netif-hostile` H05–H08, H20 |
| I8 | RAs only where declared, and there no route information, MTU or low hop limit. | N48 | `netif-hostile` H02–H04, H15, H16, H23 |
| I9 | A lease sets a closed list. | N50 | `netif-hostile` H09–H13, H24; NetworkManager modes: nix-unit `modes.netifRendering.test_networkManagerLinkPolicy` |
| I10 | One main-table default per family from netif. | N21 | nix-unit; `netif-dhcp` |
| I11 | Lease DNS from a link with no default route never answers; a hot-plug link's DNS is no default while a declared link has DNS. | N50 | `netif-hostile` H18 |
| I12 | One manager per boot. | N52 | `netif-modes`; nix-unit `test_networkManagerLinkPolicy` (the manager check) |
| I13 | No link is trusted. netif opens only UDP 546 on DHCPv6 links. | N19 | `netif-hostile` (TCP scan); nix-unit `test_noLinkIsTrusted` |
| S1 | A deploy that does not change a link's dhcpcd file does not restart its client. | N31 | `netif-transaction` `NETIF_TRANSACTION_NOCHANGE_OK`, `_ONE_CLIENT_OK` |
| S2 | A reapply of an unchanged configuration changes nothing (§9.3). | N8 | `tests/ifstate-noop.nix` |
| S3 | Bounded time: a failing run ends within two timeouts plus two applies. | N51 | built (`TimeoutStartSec`); no suite times it |
| S4 | One writer per kernel object (registry) and per sysctl key. | N6, N47 | `netif-owners`; no-op helper |
| S5 | Stable source addresses: `use_tempaddr = 0` on declared links. | N48 | no-op helper |

### 8.3 Structural invariants

1. Exactly one manager per system configuration and per boot (N2, N52).
2. Every interface, namespace, table and rule has one owner: netif's renderer or one registry owner (N6).
3. In an IfState mode every physical NIC is declared or owned (N8).
4. IfState never configures a Wi-Fi link (N5).
5. Session daemons start after `network-online.target` (N7).
6. Spines, borders and servers of multi-machine clusters exist in every mode of their machine (N4).
7. No secret is in the Nix store or in the bundle.
8. `targetHost` is on the underlay or a name (N13).
9. Default routes follow N18's metric order; wired beats Wi-Fi in every mode.
10. netif renders no NAT, server, tunnel, routing protocol or guest port (N20).
11. Container and guest ports survive an apply (N22, N23).
12. A bridge over a provider-filtered uplink sends from that uplink's MAC (N23).
13. One source names a machine's modes and managers (N24).
14. netif never turns the NixOS firewall off; it warns when it is off (E9).

## 9. Suites and checks

### 9.1 VM suites

Each suite's final marker is `<SUITE>_OK`. Suites live under `legacyPackages.<system>.vmTests`.

| Suite | Proves |
|---|---|
| `netif` | Two machines. `edge-1`: static links through IfState; a live address change; a generation switch reconfigures links; `netif-status`, `netif-preview`, the drift watch. `edge`: a NIC found by permanent MAC and by udev path; a missing NIC fails the unit loudly. |
| `netif-dhcp` | DHCPv4, DHCPv6 and the RA default; supervised clients; "online"; per-link DNS after boot, renewal, flaps and a resolved restart; prefix delegation and the three states of the prefix file; one default per family at metric 100; untrusted links; carrier loss and five flaps; a reapply changes nothing; the guard on DHCP links. |
| `netif-transaction` | The transaction at boot waits for the lease; unit-name escaping; a renamed link gets its client with no IfState run; a no-change switch re-proves and restarts no client; one changed client only; a DHCP link made static with a dead gateway rolls back (row 4); a missing NIC at boot and at a switch (row 2); a `/32` cloud lease. |
| `netif-guard` | Rows 1 to 5, 5o and 7 on real switches; a gateway that drops pings passes; the rollback keeps other owners' objects; a foreign `proto bgp` default is ignored; targets; a spoofed layer-2 answer against a TCP target; an outage with a bad and with a good change; the first boot. |
| `netif-hostile` | An attacker beside the machine. TCP scan of every address; rogue RAs beside a static gateway, on an `ra` link, on a guest-ports bridge, on a VLAN parent; rogue DHCP on a declared link and on a dock; the opt-ins; a forged redirect; a spoofed source; ARP for another link's address; the baseline on undeclared links; a survey of every link. Every verdict group has a positive control. IfState mode only. |
| `netif-hotplug` | A dock plugged into a running machine: DHCP, RAs and DNS behind the declared link; IfState leaves it alone; fallback when the declared link loses its cable; supervision; unplug leaves nothing; a second plug. |
| `netif-owners` | Every foreign owner beside IfState in one boot. `host`: IfState before `network-online.target`; Tailscale, iwd, Docker and rootful Podman on one machine (bridges, user networks, published ports across reapplies and churn); two applies leave every owner alone; without the registry IfState would remove them (control); the uplink stays untrusted. `vmhost`: bridge MAC from its member; explicit MAC; a bridge over a VLAN; guest ports survive; a plain bridge loses an unknown port; the list shrinks; a lost guest port fails the unit. Docker and the VM bridges are on two machines (Docker's FORWARD policy drops bridged frames once `br_netfilter` loads). |
| `netif-modes` | NetworkManager in the default mode and nothing of IfState; a switch into another mode is refused both ways; a reboot into an IfState mode with a scoped VLAN and a fabric leaf; back again. Wi-Fi in both modes: iwd as NetworkManager's backend and alone; ad hoc joins; wired wins in both families; roaming; fallback to Wi-Fi; known networks shared between modes. |
| `netif-desktop` | KDE on NetworkManager with a static dual-stack profile; an unknown wired network behind the declared link; Tailscale; the same link on IfState after a reboot. |
| `gateway-wan` (in `lib/gateway`) | `mac` on a physical WAN link and a VLAN 0 child. |

### 9.2 Checks

| Check | Proves |
|---|---|
| `checks.netif-guard-logic` | The pure decision functions of `apply.py`: every row of §4.5 (rows 4u and 6 only here), the guard roles, the retry round, the obligations and their texts, an unknown manifest version. Marker `NETIF_GUARD_LOGIC_OK`. |
| `checks.nix-unit-netif`, `checks.nix-unit-modes` | Rendering, the eval checks of §6.4, the exports, the manifest, mode scoping, the registry. |
| `checks.coverage` | `netif` and `modes` each have a nix-unit test. |

### 9.3 Test rules

- **"Changes nothing"** means both: the kernel snapshot (`ip -j` links, addresses, routes in every table, rules, `ip netns list`; counters, lifetimes and timestamps stripped) is identical before and after, and `ifstatecli check` reports no change for any object. Its exit status is not a signal. One helper does both: `tests/ifstate-noop.nix` (`assert_ifstate_noop`).
- **A test node that sends RAs forwards IPv6.** Otherwise hosts drop it as default router seconds after first use.
- **A "broken" finding needs a control**: one run that shows the fixture itself works.
- **Timing-sensitive findings are confirmed alone** on the builder.
- **Live reconfiguration** is proven by switching NixOS generations, not by hand-edited YAML.
- Wi-Fi runs on `mac80211_hwsim` with access points in a foreign namespace (`tests/wifi-ap.nix`). Tailscale runs against an offline Headscale (`tests/headscale-vm.nix`). Modes are tested by booting each mode's init.

## 10. Out of scope

- Live mode switching. Running NetworkManager and IfState at once.
- Forking the nixpkgs IfState or NetworkManager modules.
- VPN presets that no suite proves (N29 is the planned exception for WARP).
- Wi-Fi access-point mode on clan machines.
- NAT, port forwarding, DHCP and RA servers, a DNS server (N20).
- Hand-written WireGuard links: WireGuard is `routed-fabric` only.
- Networking in the initrd. Mobile broadband.
- Guest configuration inside VMs.
- DNS from router advertisements (N39).
- The Cilium datapath of a roaming Kubernetes node (N27).

## 11. Known gaps (review 2026-11-29)

Found by reading the code. None is fixed. Each line states what the code does today. Details: `.baton-pass/20261129-review/findings.md`.

| Id | Gap |
|---|---|
| NETIF-1 | Closed (part 2, slice 5). Was: the guard pooled every path of a family into one `any`. Now every path is judged on its own and the deploy link is proven alone (§4.4). |
| NETIF-2 | Closed. Was: `rollback-failed` fired when the rollback was only not clean. Now L is verified after an apply that was not clean: `rolled-back-unclean` (row 4u). |
| NETIF-3 | Closed. Was: the lease path had no producer. Now the dhcpcd hook installs the lease's router as the default of the link's table (DP-N8). |
| NETIF-4 | Closed. Was: static DNS was not in the bundle. Now `dns/<link>.dns` rides in it and a rollback puts the servers back (DP-N6). |
| NETIF-5 | Closed. Was: an interrupted transaction left the unproven B applied with a stale status. Now: the `pending` marker, a rollback on SIGTERM, recovery at the next run, the retry round (DP-N5). |
| NETIF-6 | Closed. Was: one-manager-per-boot compared mode names only. Now it compares managers too (DP-N9). |
| NETIF-7 | Closed. Was: `required = false` exempted a link in full, the deploy link too. Now guard roles; the deploy link cannot be exempt (DP-N10). |
| NETIF-8 | Closed for the settings. Was: NetworkManager modes did not apply the DHCP and RA policy. Now §5 "The lease policy". `netif-hostile` still runs in an IfState mode only: the NetworkManager policy is proven by nix-unit and by the probes of 2026-11-30 (`run-i`, `run-n`, `run-y`). |
| NETIF-9 | `unclean` runs are never recorded as good, so the last good bundle goes stale on a machine that is never clean. |
| NETIF-10 | Closed in IfState modes. Was: a lease's mask was an unfiltered connected route. Now host routes only (`netif-hostile` H24). NetworkManager modes keep the kernel's prefix route (stated limit). |
| NETIF-11 | Closed. Was: nothing re-proved the network after `undecided`, and a no-change deploy during an outage failed. Now `unchanged-unproven` (exit 0) and the retry round (DP-N3). |
| X-2 | The deploy-link check (N49, E10) reads only the NixOS firewall. A service with its own `policy drop` input table (the router) can still close sshd on the deploy link. |
| X-3 | Closed (part 2): `firewall.trust` is removed, and a declared link in `trustedInterfaces` is an eval error (N19). |
