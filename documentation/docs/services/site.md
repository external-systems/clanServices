# site

A site is the machines that reach each other without a tunnel: one LAN
(a switch or a VLAN, a home network, dedicated servers on a private
switch, one machine alone), or one cloud provider's private network.
One instance of `site` is one site.

The service builds no link. Each machine's link is declared in `netif`;
`site` reads netif's export and gives the machine its transport facts
(`node_transport`): the node addresses, the link pods travel on and its
MTU. A `k3s` or `rke2` cluster that names the site in `network.site`
then runs with pods routed natively between its nodes: no tunnel, no
fabric, no FRR on a node. The design is `specs/site.md`; every setting is in the [option reference](../reference/options/site.md).

Built today: the kinds `lan` and `hcloud`. The role `gateway` (links
to other sites) is declared and stops the evaluation with a message
until it is built.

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
| `kind` | `lan` or `hcloud` (required) |
| `links.node` | The logical name of the netif link that carries node traffic and IPv4 pods: the LAN card, or the private card of a cloud server (required) |
| `links.public` | Kind `hcloud` only, required there: the netif link with the machine's routed /64. Setting it on a `lan` site is an error |
| `network4` | Kind `hcloud` only, required there: the network's IPv4 range, inside which the provider checks sources. Setting it on a `lan` site is an error |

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

## A site of kind `hcloud`

One cloud provider's private network: IPv4 only, routed by the
provider (two servers are never neighbours: every packet goes through
the provider's gateway), with a reduced MTU, and with a source check
(the provider drops a packet whose source the sender does not own).
Beside it every server has a public card with its own routed /64.

```nix
instances = {
  net = {
    module = { name = "netif"; input = "clanServices"; };
    roles.default.machines.alpha.settings.links = {
      public = {
        interface = "enp1s0";
        static = { ipv4 = ["198.51.100.11/32"]; ipv6 = ["2001:db8:11::1/64"]; };
        gateway = { ipv4 = "198.51.100.1"; ipv6 = "fe80::1"; onLink = true; };
        ra = false;
      };
      private = {
        interface = "enp7s0";
        static.ipv4 = ["10.0.0.11/32"];
        mtu = 1450;
        routes = [{ destination = "10.0.0.0/8"; gateway = "10.0.0.1"; onLink = true; }];
        ra = false;
      };
    };
    # beta and gamma alike, with their own addresses
  };

  cloud = {
    module = { name = "site"; input = "clanServices"; };
    roles.node = {
      settings = {
        kind = "hcloud";
        links = { node = "private"; public = "public"; };
        network4 = "10.0.0.0/8";
      };
      machines = { alpha = {}; beta = {}; gamma = {}; };
    };
  };

  k3s = {
    module = { name = "k3s"; input = "clanServices"; };
    roles.server = {
      settings.network.site = "cloud";
      machines = { alpha.settings.clusterInit = true; beta = {}; gamma = {}; };
    };
  };
};
```

What it means for a cluster:

- The node address is the private IPv4 address and the public IPv6
  address of the server's /64.
- **Every node writes its own pod blocks** into its Node object, and
  Kubernetes' allocator is off. The IPv4 block is the /24 of the
  cluster's IPv4 pod range numbered by the last octet of the node's
  private address (`10.0.0.11` in the pod range `10.1.0.0/16` takes
  `10.1.11.0/24`). The IPv6 block is the /80 numbered 1 of the node's
  own /64 (`2001:db8:11:0:1::/80`). A block is written once and stays
  for the life of the Node object. The unit `<distro>-<instance>-pod-blocks`
  writes it; when the Node holds other blocks than the node computes
  (its address changed), the unit fails and says so, and nothing is
  overwritten: delete the Node object to renumber.
- **The provider must route each node's IPv4 pod block to that node.**
  Without the route the provider drops the pods' packets. The
  provider's cloud controller will write these routes; it is not built
  yet, so today the routes are made by hand or by your infrastructure
  code, one per node.
- IPv6 pods have public addresses and leave with them. On IPv4 a pod
  keeps its address inside the provider's network and the cluster's
  ranges, and leaves behind its node's public address elsewhere.
- A pod's public IPv6 address is reachable from the internet only when
  the pod is opened for the outside (the label `clan.lol/outside: allow`).
- The pods' MTU is 16 under the private card's (1434 for 1450), on
  both families.
- The cluster's IPv6 pod range (`network.podCIDRv6`) holds no pod in
  such a site: it only completes the distribution's dual-stack flags.
- Nodes are static machines with static addresses on both cards.
  Elastic nodes, the cloud controller, the storage driver, the entry
  and the guards under attack are later steps (`specs/site.md` §10).

## Evaluation errors

- A machine in two sites; settings that differ between machines.
- The node link is not declared in netif, takes DHCP, or lacks a static
  address of a family.
- A cluster that names a site and a fabric, or neither; two clusters on
  one site; a cluster member that is no `node` of the site.
- Kind `hcloud`: no `links.public` or no `network4`; a public link
  without a static /64; a node address outside `network4` or declared
  in a subnet wider than a /24; two nodes whose private addresses end
  in the same octet (they would write one pod block); a cluster whose
  IPv4 pod range does not hold a node's block or lies outside
  `network4`.

## Exports

`node_transport`, schema version 2: `ipv4`, `ipv6`, `endpoint`,
`interfaces` (the site's links and their MTU), `directRoutingDevice`,
`access = "member"`, `site.kind`, `site.role`, and for kind `hcloud`
`site.prefix6` (the node's /64) and `insideRanges` (`network4`). No
`asn`.

## Proof

The VM suite `k3s-native-lan` boots three k3s nodes and one machine
that is no node on one dual-stack LAN and shows, each with a control:
no tunnel link and no FRR on a node; one pod block per family per node
and the direct routes to them; pods across nodes with their own
address on both families; a dual-stack Service; a pod behind its node
toward the machine that is no node; that machine kept off pods and off
the nodes' Kubernetes ports; a reapply of the host network and a node's
reboot. rke2 on a site uses the same code and has no suite yet.

The VM suite `k3s-native-hcloud` boots three k3s servers against a
stand-in for a cloud provider (a private network that is routed, IPv4
only and has the MTU 1450; a source check by sender; a public /64 per
server; a client on the internet) and shows, each with a control: every
node holds exactly the two pod blocks the rule gives and wrote them
itself; no tunnel link, no FRR and no route between nodes; pods across
nodes on IPv4 through the provider's route (dropped and counted without
it) and on IPv6 with their public address; a dual-stack Service; a pod
behind its node's public IPv4 address and with its own IPv6 address
toward the internet; a pod's public address closed to the internet
unless the pod is opened; forged sources dropped by the provider; the
MTU; a reapply of the host network and a node's reboot.

What no VM proves: a real provider's source check and routes, and the
provider's cloud controller beside these Node objects. That is a field
cycle's.
