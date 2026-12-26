# wireguard-mesh

A private network between hosts that share none: WireGuard, both address
families. For services between machines at different places, such as the
backends of an [`ingress`](../ingress/README.md) instance. No Kubernetes
cluster runs over it. Contract: `specs/wireguard-mesh.md` (D226, D227).

| Role | Machines | Links to |
|---|---|---|
| `hub` | with a public address: entry machines, servers | every other hub and every peer |
| `peer` | at a site, mostly with no address of their own to the outside | every hub, and directly to the machines of its own LAN |

```nix
inventory.instances.mesh = {
  module = { name = "wireguard-mesh"; input = "clanServices"; };
  roles = {
    hub.machines.gate.settings.endpoint = "198.51.100.1";
    peer.machines = {
      # dials out; `desk` is on the same LAN and links to it directly
      nas.settings.lan = { name = "office"; address = "192.168.20.5"; };
      desk.settings.lan.name = "office";
      # behind a router that lets `gate` through to its IPv6 address
      shop.settings.endpoint = "2001:db8:f::5";
    };
  };
};
```

Keys and addresses are clan vars, made once: `clan vars generate` before
the first deploy, on a branch. Each machine is `<machine>.<instance>` in
`/etc/hosts`.

## What reaches what

- A peer reaches the hubs and its own LAN's machines. Peers of different
  sites reach each other only with `relay = true` on **one** hub, and not
  while that hub is down.
- The interface is not trusted: a service opens its port on it.
  `ingress` does so for its backends, for the entry machines only.
- Nothing is forwarded from the mesh into the network behind a machine,
  but to a published container port.

## The UDP port

Each machine opens its port only when another one dials it, and only for
the addresses that one is known to dial from: its `sources`, its
`endpoint`, its address on a shared LAN. When one of them is not known
the port is open to everyone. WireGuard answers nobody without a key.

- A provider's firewall in front of a hub needs the same rule.
- A router in front of a peer with an `endpoint` lets the hubs' addresses
  through to the peer's `port`, UDP, and nobody else.

## Renderers

A machine with `netif` (IfState) gets the link from IfState, any other
from NixOS's `networking.wireguard`. Both work in one mesh.

| Task | Command |
|---|---|
| Who is linked | `wg show wg-<instance>` |
| What was refused | `nft list table inet wireguard-mesh-<instance>` |
