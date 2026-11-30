# Glossary

The words the netif pages use. One word per thing.

| Word | Meaning |
|---|---|
| **Apply, reapply** | One run of IfState. It makes the kernel's network state match the configuration. A reapply is a run with nothing changed; it must change nothing. |
| **Bundle** | Everything netif applies for one generation, as one store path: the IfState file, the dhcpcd files, and the list of what the guard tests. |
| **Clean** | An apply where IfState reported no error, every declared NIC exists and no guest port was lost. |
| **Decision** | A numbered rule in the contract: `N1` to `N53`. |
| **Default route owner** | The one netif link per address family that may install the default route. |
| **Deploy target** | Where clan connects to deploy. Always an underlay address or a name. |
| **Endpoint** | An address other machines dial to reach this one. |
| **Fabric** | The routed WireGuard and FRR network between machines. It runs on top of the underlay and belongs to `routed-fabric`. |
| **Guard, lockout guard** | The check inside the network transaction: a new configuration must prove itself, or the machine goes back to the last one that passed. |
| **Guest port** | A bridge port a hypervisor made for a VM. |
| **Hot-plug link** | A wired link that comes and goes while the machine runs, such as a dock. |
| **Instance** | One netif entry in the inventory: one network segment and the machines on it. |
| **Interface** | The Linux name of a link, such as `eth1` or `wan`. At most 15 characters. |
| **Known gap** | A weakness the review of 2026-11-29 found and that is not fixed yet: `NETIF-1` to `NETIF-11`, `X-2`, `X-3`. |
| **Last good** | The last bundle that passed the guard after a clean apply. Kept per mode. |
| **Link** | One network attachment of one machine: a NIC, a VLAN, a bond or a bridge. Its inventory key is its logical name. |
| **Manager** | The software that configures links in a mode: IfState or NetworkManager. One per mode. |
| **Mode** | A NixOS specialisation, or the parent configuration (`default`). You switch by rebooting. |
| **Owner** | A daemon in the ownership registry, with the kernel objects that are its. |
| **Path (way out)** | A gateway, a default route or a lease with its route that the guard can test. One working path per address family is enough. |
| **Preset** | An owner that switches on when its daemon is enabled. |
| **Renderer** | The part of netif that writes one manager's configuration. |
| **Required** | A link the machine needs (the default). "Online" waits for its DHCP address and the guard tests it. |
| **Runtime fact** | A value that only exists on the running machine, such as a delegated prefix. |
| **Segment** | The network an instance describes. Its settings are defaults for its links. |
| **Session unit** | A daemon with a long-lived connection. It starts after the network is online. |
| **Suite** | A registered VM test. "Proven" means a suite passes and names what it showed. |
| **Target** | An extra address the guard must reach, for example the machine you deploy from. |
| **Transaction** | One run of `netif-apply` as `ifstate.service`: apply, DHCP, DNS, check, keep or roll back. |
| **Trust** | Whether the firewall accepts everything that arrives on a link. Off unless declared. |
| **Underlay** | The network a machine is plugged into: its NICs, Wi-Fi and their addresses. netif's territory. |
| **Use case** | A machine class, `U1` to `U20`. |
| **Zone** | A label on a link (`wan`, `lan`) that other services read. netif gives it no meaning. |
