# site

A site is the machines that reach each other without a tunnel: one LAN
(a switch or a VLAN, a home network, dedicated servers on a private
switch, one machine alone). One instance of `site` is one site.

The service builds no link. Each machine's link is declared in `netif`;
`site` reads netif's export and gives the machine its transport facts
(`node_transport`): the node addresses, the link pods travel on and its
MTU. A `k3s` or `rke2` cluster that names the site in `network.site`
then runs with pods routed natively between its nodes: no tunnel, no
fabric, no FRR on a node. The design is `specs/site.md`; every setting is in the [option reference](../reference/options/site.md).

Built today: kind `lan`. Kind `hcloud` (a cloud network) and the role
`gateway` (links to other sites) are declared and stop the evaluation
with a message until they are built.

## Roles

- `node`: a machine that is, or may become, a node of the site's
  cluster.
- `host`: a machine on the site's network that is no node (a monitoring
  server, a machine pods push to). It exports its addresses so a
  cluster can name it.
- `gateway`: not built yet.

## Settings

The same on every machine of every role (set them on the roles, with
one `let`):

| Setting | Meaning |
| --- | --- |
| `kind` | `lan` (required) |
| `links.node` | The logical name of the netif link that carries node traffic and pods (required) |
| `links.public`, `network4` | Kind `hcloud` only; setting them on a `lan` site is an error |

There is no option for an address, an MTU or a pod range. Addresses and
the MTU are netif's (`pathMtu`, else `mtu`, else 1500); pod ranges are
the cluster's.

## Example

```nix
instances = {
  lan = {
    module = { name = "netif"; input = "clanServices"; };
    roles.default.machines = {
      alpha.settings.links.lan = {
        interface = "enp3s0";
        static = { ipv4 = ["192.168.10.11/24"]; ipv6 = ["fd00:10::11/64"]; };
        gateway = { ipv4 = "192.168.10.1"; ipv6 = "fd00:10::1"; };
        ra = false;
      };
      beta.settings.links.lan = {
        interface = "enp3s0";
        static = { ipv4 = ["192.168.10.12/24"]; ipv6 = ["fd00:10::12/64"]; };
        gateway = { ipv4 = "192.168.10.1"; ipv6 = "fd00:10::1"; };
        ra = false;
      };
    };
  };

  home = {
    module = { name = "site"; input = "clanServices"; };
    roles.node = {
      settings = { kind = "lan"; links.node = "lan"; };
      machines = { alpha = {}; beta = {}; };
    };
  };

  k3s = {
    module = { name = "k3s"; input = "clanServices"; };
    roles.server = {
      settings.network.site = "home";
      machines.alpha.settings.clusterInit = true;
    };
    roles.agent = {
      settings.network.site = "home";
      machines.beta = {};
    };
  };
};
```

## What a `lan` site means for a cluster

- Each node gets one IPv4 and one IPv6 pod block of the cluster's
  ranges from Kubernetes' allocator. Cilium on each node installs a
  route to every other node's blocks: the nodes must share one layer-2
  network.
- A pod reaches a pod on another node with its own address, both
  families. Toward everything else (the LAN's other machines, the
  internet) it leaves behind its node's address, both families.
- The node addresses must lie outside the cluster's native-routing
  ranges (`network.nativeRoutingCIDRv4/v6` of the cluster; the defaults
  are `10.0.0.0/8` and `fd10::/16`): the evaluation says so otherwise.
- A LAN has no source check: a machine on it can forge a node's or a
  pod's address. Put the site on its own VLAN when the LAN is shared.
- LoadBalancer pools are still handed out, and reached from the nodes
  and pods. Nothing announces them to the LAN yet.

## Evaluation errors

- A machine in two sites; settings that differ between machines.
- The node link is not declared in netif, takes DHCP, or lacks a static
  address of a family.
- A cluster that names a site and a fabric, or neither; two clusters on
  one site; a cluster member that is no `node` of the site.

## Exports

`node_transport`, schema version 2: `ipv4`, `ipv6`, `endpoint`,
`interfaces` (the node link and its MTU), `directRoutingDevice`,
`access = "member"`, `site.kind`, `site.role`. No `asn`, no
`insideRanges`.

## Proof

The VM suite `k3s-native-lan` boots three k3s nodes and one machine
that is no node on one dual-stack LAN and shows, each with a control:
no tunnel link and no FRR on a node; one pod block per family per node
and the direct routes to them; pods across nodes with their own
address on both families; a dual-stack Service; a pod behind its node
toward the machine that is no node; that machine kept off pods and off
the nodes' Kubernetes ports; a reapply of the host network and a node's
reboot. rke2 on a site uses the same code and has no suite yet.
