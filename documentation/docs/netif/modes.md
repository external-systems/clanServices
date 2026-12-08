# Modes and reboots

A mode is a NixOS specialisation. The parent configuration is the mode
`default` and the default boot entry. Every other mode is an extra entry
in the boot menu. On kamrui-h1:

| Boot entry | Mode | Network manager | Networking |
|---|---|---|---|
| NixOS (default) | `default` | NetworkManager | Wi-Fi, Tailscale |
| NixOS (developer) | `developer` | IfState | Wi-Fi, Tailscale, FRR fabric leaf |
| NixOS (kubernetes) | `kubernetes` | IfState | developer + single-node k3s |

## Where modes are declared

One small service, `modes`, names each machine's modes and the network
manager of each. A machine is in at most one `modes` instance.

```nix
instances.modes = {
  module.name = "modes";
  module.input = "clanServices";
  roles.default.machines.kamrui-h1.settings.modes = {
    default.manager = "networkmanager";
    developer.manager = "ifstate";
    kubernetes.manager = "ifstate";
  };
};
```

- `default` is the parent configuration and must be listed. It may use
  either manager.
- A mode name is lower-case letters, digits and `-`. It becomes a boot
  menu entry.
- A machine that is not listed has one mode, `default`, with IfState.
- Every configuration gets the read-only option
  `clanServices.networking.mode = { name; manager; }`. netif, the fabric
  and the cluster services read it. Your machine configuration reads it
  too, to add KDE or Steam to a mode:
  `lib.mkIf (config.clanServices.networking.mode.name == "developer") { … }`.

A machine's modes can differ in kind: a headless server in one, a
gamescope box in another.

## One manager per mode

Each mode has exactly one network manager. netif uses the stock nixpkgs
modules for both, so nothing is forked.

What a NetworkManager mode gets from netif:

- one profile `netif-<interface>` per plain wired link, static or DHCP,
  with its gateway, routes, DNS servers, MTU and metric 100;
- Wi-Fi through iwd;
- "unmanaged" marks for interfaces that other software owns, and for
  NICs that belong to another mode.

A link netif does not declare (a dock, an unknown LAN) stays
NetworkManager's own, at metric 200.

What needs an IfState mode: VLANs, bonds, bridges, policy routing,
WireGuard and the fabric. Declaring one of them in a NetworkManager mode
fails the build.

What a NetworkManager mode does **not** get: netif's dhcpcd units, the DNS
writer, the lockout guard, `netif-status` and `netif-preview`.

What it does get is netif's rules for DHCP leases and router
advertisements, as connection settings: a lease gives an address and, on
the link that owns the default route, a router. No other route, no MTU,
DNS only where the link may take it. Every declared link also gets the
per-link kernel settings of an IfState link (it answers ARP only for its
own addresses). Two limits: the subnet a lease names stays an on-link
route, and a link that owns the IPv6 default takes the routes of the
advertisement.

## Switch by reboot

You switch modes by rebooting and picking an entry. Every mode starts from
a clean network state, so nothing has to be cleaned up.

A live switch into another mode is refused. The machine remembers the mode
it booted in (`/run/netif/mode`). A deploy whose configuration is another
mode stops before any unit is touched:

```text
netif: this machine is booted in mode 'developer' and the new
configuration is mode 'default'. Modes change by reboot only
```

So two managers never run at once.

The check compares the mode's name and its manager. A switch between two
modes that both use IfState is refused too, and so is a mode whose
manager was changed: that needs a reboot as well.

## Deploying to a machine with modes

A plain `clan machines update` activates the default mode. If the machine
is booted in another mode, use one of these:

```bash
# re-activate the mode you are in
clan machines update kamrui-h1 --specialisation developer

# or install the new generation and apply it on the next reboot
nixos-rebuild boot --flake .#kamrui-h1 --target-host <host>
```

## The guard per mode

The lockout guard keeps its last good network per mode
(`/var/lib/netif/guard/<mode>/`), and what that network proved. The first
boot of a mode has nothing to roll back to, and judges every path. A
later boot of the mode judges only the paths of links that changed since
its last good network: a cable pulled while the machine was off does not
fail or roll back the boot. It never rolls back to the network of another
mode.

## Which services follow modes

Each netif, fabric or cluster instance can name the modes it runs in
(`modes = ["developer"]` in the machine's settings; empty means every
mode). Its secrets and published facts exist in every mode. Its units,
links and firewall openings exist only in the modes you name.

- A fabric leaf, a Kubernetes agent and a single-node cluster can be
  limited to some modes.
- A spine or a server of a cluster with other machines must run
  in every mode of its machine. Turning one off would cut transit or
  quorum for other machines, so the build rejects it.
- The fabric, k3s and RKE2 need IfState, so they only run in IfState
  modes.
- The same NIC may belong to one netif instance per mode.
- A mode name the machine does not have fails the build.

The test `netif-modes` boots one machine into each mode in turn.
`netif-desktop` does it with KDE; `netif-modes` also runs Wi-Fi in both modes.
