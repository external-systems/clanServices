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

Built today: the kinds `lan` and `hcloud`, and the role `gateway`:
one encrypted link between two sites whose clusters name the same mesh
group ("Two sites, linked by their gateways" below).

## Roles

- `node`: a machine that is, or may become, a node of the site's
  cluster.
- `host`: a machine on the site's network that is no node (a monitoring
  server, a machine pods push to). It exports its addresses so a
  cluster can name it.
- `gateway`: a machine that may hold the site's links to other sites,
  on top of `node` or `host`.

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
- **Between the nodes of an `hcloud` site** IPv4 uses the private card
  as it is, and IPv6 travels in WireGuard over that card. The link is
  made for you, with UDP port 51819 on the private address. Pods and
  dual-stack Services work on both families. On the public card nobody
  is taken for a node or a pod.
- Each node has a key of its own: run `clan vars generate` for a new
  node before you deploy the others.
- The pods' MTU is 16 under that link's, 76 under the private card's
  (1374 for 1450), on both families.
- The cluster's IPv6 pod range (`network.podCIDRv6`) holds no pod in
  such a site: it only completes the distribution's dual-stack flags.
- Nodes are static machines with static addresses on both cards.
  Elastic nodes, the cloud controller and the storage driver are
  later steps (`specs/site.md` §10).
- The entry is the `edge` service's: the servers are its borders and
  backends, and the borders choose the entry kind, `ecmp` or `local`
  (the `edge` README, "Without a fabric: a site").

## Two sites, linked by their gateways

Two clusters on two sites reach each other through one encrypted link
between the sites' gateways. Only IPv4 crosses. Nothing inside a site
is tunnelled.

1. Give every cluster the same `mesh.group`.
2. Give each site a machine with the role `gateway`, on top of `node`
   or `host`.

```nix
home = {
  module = { name = "site"; input = "clanServices"; };
  roles = {
    node = { settings = lan; machines = { alpha = {}; beta = {}; }; };
    # a LAN has one gateway; the address the other site dials
    gateway = { settings = lan // { endpoint = "2001:db8:c::20"; }; machines.beta = {}; };
  };
};
cloud = {
  module = { name = "site"; input = "clanServices"; };
  roles = {
    node = { settings = net; machines = { gamma = {}; delta = {}; }; };
    # in a cloud site every server may hold the link
    gateway = { settings = net; machines = { gamma = {}; delta = {}; }; };
  };
};
# who holds the cloud site's link: a Lease, and the provider's routes follow
gw = {
  module = { name = "floating-ip"; input = "clanServices"; };
  roles.candidate = {
    settings = { gateway = "cloud"; provider.command = ["/run/current-system/sw/bin/my-provider"]; };
    machines = { gamma.settings.target = "gamma"; delta.settings.target = "delta"; };
  };
};
east.roles.server.settings = { network.site = "home"; mesh.group = "prod"; };
west.roles.server.settings = { network.site = "cloud"; mesh.group = "prod"; };
```

What you get:

- A pod of one cluster reaches a pod of the other with its own IPv4
  address. A machine reaches the other site's machines (ping), and a
  pod there only when it is opened for the outside
  (`clan.lol/outside: allow`). No node port is opened for the other
  site.
- One WireGuard link per pair of sites. Every gateway of a site holds
  the site's key (a clan var); what a link admits are the other site's
  machines and its cluster's IPv4 pod range.
- `lan`: the one gateway routes into the link; every other machine has
  a static route to it. The gateway needs an `endpoint` when the other
  site is a cloud site.
- `hcloud`: every machine sends the other site's ranges to the
  provider's gateway. The holder (the Lease of the `floating-ip`
  instance) routes them into the link, and the provider's routes for
  them point at the holder. When the holder dies, another gateway takes
  the Lease, the routes and the link.
- The link's MTU is the underlay's less 80 (1420 on 1500), and the
  pods' MTU of both clusters is 16 under it (1404). A gateway clamps
  TCP connections through the link.

What it is not:

- No Cilium ClusterMesh between the two clusters: no Service of the
  other cluster, no policy by the other cluster's labels. A Service
  range never crosses the link, and neither does IPv6.
- No link between two cloud sites (an evaluation error), and no
  second gateway on a LAN.
- The provider's own route API: `floating-ip` moves the routes with a
  `provider.command` you name. The built-in providers follow with the
  cloud controller.

Settings of the role `gateway`, beside the site's own: `endpoint` (the
address another gateway dials; an `hcloud` gateway uses its public
IPv6 address), `port` (51820, one port per linked site) and
`underlayMtu`.

## The guards of a cluster on a site

A node of a site has no fabric link, so its gates sit on the site's
own links. Nothing is set for them; `firewall.hostPolicy` of the
cluster is the one switch.

- **Node ports by sender.** The cluster's ports (API, etcd, kubelet,
  Cilium's health and Hubble ports) answer the cluster's members and
  pods only, as on a fabric. On an `hcloud` site an IPv4 rule holds on
  the private card only and an IPv6 rule on the nodes' WireGuard link
  only: a node's address that shows up on the public card opens nothing.
- **Forged senders.** A filter runs first on the link where a forged
  sender can arrive. On an `hcloud` site that is the public card: it
  drops every sender that claims the private network, an IPv4 pod
  address, the node's own /64 or one of the node's own addresses. On a
  `lan` site it is the LAN card, and it drops a sender that claims one
  of the node's own addresses.
- **Pods.** A pod answers the cluster only, also on its public IPv6
  address, unless it or its namespace carries
  `clan.lol/outside: allow`.
- **Services.** A NodePort Service is refused. A ClusterIP is dropped
  when it arrives from outside the cluster.
- **Cilium's host firewall, in audit mode.** Every node also loads one
  Cilium host policy made from the same list of ports and senders.

`firewall.hostPolicy` of the cluster:

| Value | Meaning |
| --- | --- |
| `audit` (default) | Cilium logs what the policy would drop and drops nothing. The nftables rules above stay the gate |
| `enforce` | Cilium drops it too |
| `off` | no host policy |

The unit `<distro>-<instance>-host-policy-mode` keeps the chosen mode:
Cilium forgets it when its agent restarts, and for some seconds after
such a restart a node in `audit` may enforce the policy (it then drops
what the policy lacks). Read the audit verdicts
before you choose `enforce`: `cilium-dbg monitor -t policy-verdict` in
the agent's pod, or Hubble. A verdict `audit` for a sender that must
reach the node names a port the policy lacks: a port another service
of the machine opens by source with its own nftables rule is not in
it.

What these gates cannot do:

- **A shared LAN.** A LAN has no sender check. A machine of the LAN
  that sends with another node's address or a pod's address gets a
  packet through to a pod that is closed, and a node's ports see it as
  that node. Answers go to the true owner, and the kubelet and the API
  still ask for a certificate or a token. Put a cluster on a VLAN of
  its own when the LAN is shared.
- **The public card of an `hcloud` node.** A sender on the internet
  that forges another node's public address, or a pod address of
  another node, gets a packet through to a pod that is closed. No
  answer returns to it. Whether a provider drops such a packet on its
  public network is a field check.
- Cilium cannot tell a server from an agent: in the host policy the
  etcd port is open to every node. The nftables rule keeps it to the
  servers.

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

- Linked sites: a site whose cluster names a mesh group with other
  sites and has no gateway; two gateways on a `lan` site; a link with
  no end that can be dialled; two `hcloud` sites in one group; a
  gateway of a cloud site that is no candidate of a `floating-ip`
  instance naming the site; ranges of two linked sites that overlap; a
  gateway that is neither `node` nor `host`; `mesh.group` on a cluster
  of a fabric.

## Exports

`node_transport`, schema version 2: `ipv4`, `ipv6`, `endpoint`,
`interfaces` (the site's links and their MTU), `directRoutingDevice`,
`access = "member"`, `site.kind`, `site.role`, and for kind `hcloud`
`site.prefix6` (the node's /64), `site.nodeLink6` (the nodes' link for
IPv6: `name`, `port`) and `insideRanges` (`network4`). No
`asn`. For linked sites: `site.gatewayLinks` (a gateway's links, also
in `interfaces`) and `site.remote` (the other sites' machines and IPv4
pod ranges).

`site_gateway`, schema version 1, one per gateway: `kind`, `group`,
`address`, `endpoint`, `ports` (per linked site), `linkMtu`, and what
the site owns: `routes`, `nodes`, `pods`, `services` (IPv4 ranges).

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
itself; no FRR and no tunnel link but the nodes' own for IPv6; pods across
nodes on IPv4 through the provider's route (dropped and counted without
it) and on IPv6 inside that link; a dual-stack Service; a pod
behind its node's public IPv4 address and with its own IPv6 address
toward the internet; a pod's public address closed to the internet
unless the pod is opened; forged sources dropped by the provider; the
MTU; a reapply of the host network and a node's reboot.

The VM suites `k3s-native-hostile-lan` and `k3s-native-hostile-hcloud`
attack such a cluster, each claim with a control that can fail. A
machine of the same LAN that is no member finds no port of a node,
reaches no pod and no Service with routes it makes itself, and a frame
it forges with a node's own address is dropped. A client on the
internet finds no port of the cluster on a node's public addresses
(IPv4 and IPv6), reaches no pod at its public IPv6 address unless the
pod is opened, and its forged private, pod and own-prefix sources are
dropped and counted. A server of the provider's private network that is
no node gets no port and no pod. Cilium's host policy logs and drops
nothing in audit mode, also with a deliberately wrong policy; in
enforce mode the cluster works and Cilium drops a port that the
nftables rules leave open; after a restart of Cilium's agent the audit
mode is there again and nothing was dropped in between. The two limits
above are asserted as they are.

What no VM proves: a real provider's source check and routes, and the
provider's cloud controller beside these Node objects. That is a field
cycle's.
