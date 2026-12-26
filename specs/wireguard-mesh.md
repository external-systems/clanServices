# wireguard-mesh: the current contract

The contract of the `wireguard-mesh` service
(`services/wireguard-mesh/default.nix`; D226, D227). Status words:
`specs/decisions.md` §1. Everything here is built; the suite
`wireguard-mesh` proves what names a WM id.

## 1. Model

- A private network between hosts that share none, for services between
  places: the backends of an `ingress` instance first
  (`specs/ingress.md` §7.2). It exports `private_network`.
- Never a cluster's transport: no `node_transport`, no tunnel mode for
  Cilium (D72).
- A `hub` links to every member. A `peer` links to every hub, and
  directly to a peer on its own LAN: one that names the same `lan.name`,
  or is in the same `site`. That link stays while no hub is up (WM03).
- Each member has one IPv4 and one IPv6 address, from clan vars made
  once at random: IPv4 from `ipv4Pool`, IPv6 from a ULA prefix of the
  instance. A setting may name them.

## 2. Who dials whom

| From | To | The address |
| --- | --- | --- |
| a machine of the same LAN | one with an address there | that one |
| anyone | one with an `endpoint` | the endpoint, a plain address |
| anyone | any other | none: the other one dials |

- A link that neither end can dial is an evaluation error.
- A peer behind a router with an `endpoint` on its own IPv6 address needs
  that router to let the hubs' addresses through. This service does not
  configure the router.

## 3. What each port is open to

- To the machines that dial it, by the address they are known to dial
  from: on a shared LAN their address there, else their `sources`, else
  their `endpoint` when it is of the same family (WM08).
- To everyone as soon as one of them is not known: a peer that dials out
  through somebody's router. WireGuard answers nobody without a key.
- Not opened at all when nobody dials it.

## 4. What the mesh lets through

- The interface is not trusted. A service opens its own port on it
  (WM05).
- WireGuard itself checks senders: a member's packets are taken from its
  own addresses only.
- A hub without `relay` drops what comes from the mesh and leaves by it,
  also when the machine forwards for another reason (WM04: a peer that
  changed its own settings).
- With `relay` peers without a link reach each other through that hub.
  One hub per instance: WireGuard gives an address to one member only.
  While it is down they do not reach each other.
- Nothing goes on from the mesh into the network behind a member (WM07),
  but to a published container port. The rule is an nftables table, or
  an iptables chain on a machine without nftables.

## 5. Renderers

| The machine has | The link is made by |
| --- | --- |
| the shared IfState base (`netif`), in an IfState mode | IfState. It would remove a link anybody else makes |
| anything else | NixOS's `networking.wireguard`, with its scripts or systemd-networkd |

All three in one mesh: WM01. Not tested: a NetworkManager mode of a
`netif` machine.

## 6. Evaluation errors

No hub; both roles on one machine; a link nobody can dial; two hubs with
`relay`; `ipv4Pool` invalid or not the same everywhere; an address twice;
the mesh's ranges over a member's link or cluster; an interface name the
kernel refuses; two meshes with one port or interface on a machine.
