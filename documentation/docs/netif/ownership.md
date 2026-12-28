# Ownership and VPNs

IfState makes the whole network stack match its configuration. That is
what makes it reliable. It also means it removes things it does not know.
IfState 2.5.x does this to anything undeclared:

| Undeclared object | What IfState does |
|---|---|
| Virtual interface (`tailscale0`, a tun or a WireGuard link) | deletes it |
| Physical interface (the Wi-Fi radio, a spare NIC) | sets it down |
| Named network namespace | deletes it |
| Policy rule, once any route or rule is declared | deletes it |
| Route in a table netif declares routes in | deletes it, unless its protocol is `dhcp`, `ra` or an FRR protocol |
| Permanent extra address on a declared link | removes it; addresses with a lifetime (DHCP, SLAAC, delegated prefixes) are kept |

So on a machine in an IfState mode, every NIC is either declared in netif
or owned by someone in the registry.

## The ownership registry

Other software tells netif what it owns through
`clanServices.networking.owners.<name>`: interface names, namespaces,
address ranges, routing tables and rule priorities. netif turns that into
IfState "leave alone" rules and, in a NetworkManager mode, into unmanaged
devices. A preset switches on when you enable its daemon:

| Preset | Switched on by | Owns |
|---|---|---|
| `iwd` | `networking.wireless.iwd.enable` | Wi-Fi links (`wl*`) |
| `tailscale` | `services.tailscale.enable` | `tailscale*`, rules 5210/5230/5250/5270, table 52 |
| `cilium` | `services.k3s.enable` or `services.rke2.enable` | `cilium*`, `lxc*`, pod namespaces (`cni-*`), table 200 |
| `containers` | Docker or Podman | `docker*`, `br-*`, `podman*`, `veth*`, namespaces `netns-*` |
| `vm` | libvirtd or Incus | `tap*`, `vnet*` |
| `wired-hotplug` | `clanServices.netif.hotplug.interfaces` | the listed name prefixes (a dock) |

Each preset can be switched off on a machine. You can add an owner of your
own for anything else.

### A service that creates its own network

The service claims its link in its own NixOS module. netif needs no change:

```nix
{
  imports = [../../lib/ownership.nix];
  clanServices.networking.owners.mdmesh.interfaces = ["^mdmesh0"];
}
```

This is a NixOS option and not a clan export, because both services are on
the same machine. Exports carry facts between machines.

Networks with a default name (`podman1`, `br-…`) need nothing: the
`containers` preset owns them.

The rules are checked when the configuration builds. Each of these fails
the build:

- netif declares an interface, namespace, table or rule priority that an
  owner claims;
- netif declares a Wi-Fi link (`wl*`): Wi-Fi is always iwd's;
- NetBird, Cloudflare WARP, ZeroTier, or scripted WireGuard
  (`networking.wireguard`, `wg-quick`) is enabled without an owner of that
  name. For WireGuard, use `routed-fabric`;
- `networking.firewall.interfaces` names a link that netif does not declare
  and nobody owns: some program creates it, and a reapply would delete it;
- in a NetworkManager mode, an owner pattern that is not a plain name
  prefix (`^tap`).

The test `netif-owners` runs Tailscale, a Wi-Fi link, Docker and Podman
beside IfState on one machine.
Two applies change nothing. A dry run without the registry lists what
IfState would remove: that is the control.

`netif-status` shows the owner of every kernel link: a netif link, a
registry owner, an IfState link of another service, or `UNOWNED`.

## Containers

Rootful Podman puts each container in a *named* network namespace, and
IfState deletes named namespaces it does not know. Docker's namespaces
have no name, so IfState never sees them.

The `containers` preset owns all of it: the four link patterns and the
`netns-` namespaces. With it, Docker and Podman keep every link, their
default and user-made networks, and a published port reached from another
machine, across reapplies (test `netif-owners`).

The build also fails when Docker's or Podman's address pool overlaps an
address range of the fleet. Rootless Podman creates no host links and
needs nothing.

## VM guests on a bridge

IfState deletes a port it does not know, even when the port sits on a
bridge netif declared. It decides by interface name only.

A bridge marked `bridge.guestPorts = true` gets a per-bridge rule from
netif:

1. Before every apply, netif lists the bridge's ports and drops the ones
   it declared itself.
2. It writes the rest, by exact name, into a small file under `/run`.
3. IfState reads that file as part of its "leave alone" list.
4. After the apply, netif checks that every listed port is still on its
   bridge. If one is gone, `ifstate.service` fails and names it. A guest
   that stopped during the apply gives the same message.

Ports named `tap*` and `vnet*` are also left alone by name (the `vm`
preset). That covers a port created between the listing and the apply.

A bridge over one NIC found by `match.mac` takes that NIC's MAC, so a
provider that filters by MAC keeps accepting the host's traffic. `mac`
sets one by hand. A bridge can sit on a VLAN. Test: `netif-owners`.

## Default routes from several owners

netif lets at most one of its links own the default route per address
family. Wi-Fi, a dock and Tailscale can add their own, so every default
route has a fixed metric. Lower wins:

| Owner | Metric |
|---|---|
| a netif link | 100 |
| a hot-plugged dock | 200 |
| Wi-Fi (iwd) | 300 and up |

Tailscale adds no default route of its own. An exit node takes over
through Tailscale's policy rules, ahead of every metric. Turning one on is
your choice.

## Start order

Each mode provides `network-online.target`:

- **NetworkManager modes:** NetworkManager's wait-online;
- **IfState modes:** `ifstate.service`, and `netif-online.service` for
  DHCP links.

Tailscale and other daemons that keep a long-lived connection start after
it. Without that order tailscaled's control connection stalled for about a
minute after boot, because IfState reconfigured the link under it.

## Tailscale and the fabric

Tailscale's policy rules sit in front of the main routing table, where FRR
installs fabric routes. A subnet route you accept through Tailscale
therefore wins over a fabric route for the same prefix. netif:

- rejects a declared range that overlaps Tailscale's ranges
  (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`);
- warns when a fabric member accepts Tailscale routes
  (`--accept-routes`).

Tailscale works in a NetworkManager mode too: NetworkManager leaves
`tailscale0` alone, and the node identity in `/var/lib/tailscale` is the
same in every mode.
