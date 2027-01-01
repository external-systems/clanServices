# The services on the tailnet

What the clan services become with a Headscale tailnet as the base network.

- Status: **accepted** (2026-12-29), being built in the order of §11. No clause of
  `specs/data-plane-contract.md` changes until a suite proves the part it needs.
- The decisions behind it: `specs/tailnet.md` (Q1 to Q17). The measurements:
  `specs/evidence/2026-12-28/tailnet-bgp.md` and `tailnet-g.md`.
- **Shown** marks what a probe showed. *(to prove)* marks a claim that nobody
  showed; it names a suite or probe before the part is built.
- R3-1 to R3-6 are answered in §12.

## 1. The goal

1. A machine joins one network, the clan's tailnet, and that is its only
   transport to the other machines.
2. **A worker that is not in the inventory joins a cluster, and no other machine
   is updated.** Shown on servers, with scripts.
3. A public address on a Kubernetes Service reaches pods on many nodes, with the
   client's address kept, on IPv4 and IPv6. Shown.
4. Less code: every option and suite left names the promise it serves.

Not a goal: the fastest path between two machines of one site. It is given up on
purpose (Q1).

## 2. Words

| Word | Meaning |
|---|---|
| Tailnet | The one network of a clan, run by its Headscale |
| Static machine | In the inventory, deployed by `clan` |
| Elastic worker | Not in the inventory; made from an image and user data, gone when it is gone |
| Server | A static machine that runs a cluster's API and etcd |
| Entry | A static machine that holds public addresses and spreads them over the nodes of **one** cluster. It may be a server or worker of that cluster too |
| Relay | A static machine that carries tailnet traffic for peers with no direct path (DERP) |

## 3. The tailnet

- One Headscale per clan, on a machine outside every cluster (Q3). Version 0.30
  (Q6): its package and what its NixOS module lacks go to pkgs first.
- MTU: one option of the instance, 1360 by default (Q13). Evaluation refuses less
  than 1320 when a cluster of the tailnet has an entry, and more than 1420.
- `tailscale0` gets a queue of 10000 packets.
- tailscaled runs with `--netfilter-mode=off`: our own tables decide. The rule it
  would have set is then ours: **a packet with a tailnet source that did not come
  from `tailscale0` is dropped** (§8).
- A cloud cluster needs no private network, and is faster without one: Tailscale
  reached 4.6 to 5.7 Gbit/s over public addresses and 2.4 to 2.8 over the
  private network of the same servers.
- Machines keep their public SSH port for the admins. The tailnet is never the
  only way to repair a machine.

### 3.1 Roles of `headscale`

| Role | Machines | What it does |
|---|---|---|
| `server` | exactly 1 | Headscale, the generated policy, its state declared for backups |
| `relay` | 0 or more | DERP and STUN, with a certificate of its own. The server's relay map lists them. Headscale's own relay stays the default for a clan with one machine |
| `client` | the rest | Joins with the tags the other services ask for |

- Tailscale's public relays are off, and an option (Q15).
- **The database holds every node's address, and etcd's members are known by
  address.** Losing it means new addresses and a broken etcd. So the role
  declares it as clan state for any backup service (R3-6), the docs say to turn
  one on before the first cluster node, and a suite restores it.
- Running nodes keep working when Headscale is down, and survive a reboot with
  the cached network map *(to prove: suite `tailnet-headscale-down`, Q4)*.

### 3.2 Addresses are found at run time

Headscale assigns addresses at join, so Nix cannot know them. No service writes a
tailnet address into a configuration.

- **A machine finds its peers by tag**, from its own tailscaled
  (`tailscale status --json`), never from a name a peer chose. Headscale gives
  tags; a peer cannot give itself one.
- One small unit per machine, `tailnet-peers`, reads the peers with a given tag
  and writes what depends on them: the BGP neighbours and reply tunnels of a
  worker, the API servers of HAProxy, `node-ip` of k3s and RKE2
  (`config.yaml.d/50-node-ip.yaml`).
- So a new entry or server needs no change on elastic workers either.
  *(the library is proven, suite `tailnet-peers`; its users follow.)*
- An empty answer never removes the last known peers: a restart of tailscaled
  must not take a cluster down.

## 4. Tags and the policy

Tags are derived from the inventory. Nobody writes them by hand.

| Tag | Who carries it |
|---|---|
| `tag:<cluster>-server` | servers of the cluster |
| `tag:<cluster>-worker` | workers, static and elastic |
| `tag:<cluster>-entry` | entries of the cluster, beside its other tag |
| `tag:<service>` | host services (monitoring, attic, builder) |

The generated policy. Everything not listed is refused.

| From | To | What |
|---|---|---|
| worker, server | server | TCP 6443 (RKE2 also 9345) |
| server | server | TCP 2379, 2380 |
| server | worker, server | TCP 10250 |
| every node of the cluster | every node of the cluster | TCP 4240 (Cilium health), 4244 (Hubble), ICMP |
| node | entry of the same cluster | TCP 179, BFD, protocols 4 and 41 |
| entry | node of the same cluster | BFD, protocols 4 and 41 |
| the cluster's pod ranges and nodes | the cluster's pod ranges | everything |
| a service's tag | what that service names | its ports |
| people, by group | what the group's `reach` and the services name | its ports (`specs/headscale.md` §13) |

- Protocols 4 and 41 must be named: `"*"` means TCP, UDP and ICMP. Shown.
- The BFD port is 3784 or 4784, by how FRR sees the session *(to check)*.
- Pod ranges are approved by the cluster's tags (`autoApprovers`). Within one
  cluster a node can announce another node's range, and a single pod address
  of it is approved and takes that pod's traffic until the claim is withdrawn
  (measured, KH08): a cluster is one trust domain. Evaluation keeps the ranges
  of two clusters apart, and a machine without the tag gets nothing approved.
- Two clusters reach each other only when they share a mesh group (§7).

## 5. The cluster: `k3s` and `rke2`

- **Cilium:** native routing only, `kubernetes` IPAM, netkit, kube-proxy
  replacement, BGP to the FRR on its own node. Tunnel mode and `multi-pool` are
  removed (Q5).
- **Pod ranges:** one block per node and family, from the Node object. The node
  advertises both as subnet routes, with source NAT off.
- **Node address:** the tailnet IPv4 and IPv6 address, from `tailnet-peers`.
- **FRR on every node** (Q9): Cilium to `::1`, FRR to the entries, with BFD. It
  brings the reply route. The configuration is the same on every worker but for
  the entries it found.
- **API:** HAProxy on loopback stays; its servers come from `tailnet-peers`.
- **etcd** stays within one site. The docs say so.
- Unchanged: the bootstrap bundle, its one writer, the init decider, the PKI,
  Pod Security, the audit log.

## 6. Public addresses: `edge`

The shape is the one that ran on servers.

| Part | Entry | Node |
|---|---|---|
| Request | one multipoint `ip6tnl`, ECMP from FRR over IPv6 next hops | arrives on the point-to-point device of its entry |
| Reply | arrives on that device | one point-to-point `ip6tnl` per entry, 8 at most; the pods' MTU is 16 below it |
| Own pods | a veth pair, one end a Cilium device: their answers and their way out, behind the uplink's address | by the uplink |
| Cilium devices | not the uplink | the uplink too |
| BGP | listen range on the tailnet range | sessions to the found entries |

- **Roles:** `entry` (static machines) and nothing for workers: a node of the
  cluster takes part because it is one. Today's role `backend` goes.
- **An entry serves one cluster** (Q16). It accepts only the addresses in that
  cluster's public pools, each as a single address.
- **The flow keeper** (Q10, D298): FRR decides who is a next hop; the keeper gives
  each address 256 slots in one resilient nexthop group and edits them in place.
  Which node a slot names comes from the nodes' tailnet addresses alone, and every
  entry hashes with the same seed, so a move of the address leaves a connection on
  its node. Shown: 0 of 40
  long connections of healthy workers lost on a join, against 18.
  - Python, in `services/edge`, beside the tests it needs.
  - It listens to route events; it does not poll.
  - It takes its group over after a restart, and changes nothing if the members
    are the same.
  - When it stops, its rule goes, and FRR's plain ECMP carries the traffic.
  - FRR runs with `no zebra nexthop kernel enable`, or it adopts the group.
- **`floating-ip`** moves the provider's address between the entries of a
  cluster. It stays as it is; its health check asks the new parts.
- At home and on bare metal a real router may take the entry's place: Cilium or
  FRR speaks BGP to it on the LAN, with no tunnel (option B of
  `specs/tailnet.md`). Built after the cloud entry.
- **Limit:** a worker sends about 0.65 Gbit/s to the outside through the reply
  tunnel, on the servers measured. More workers add up. A pod on the entry has no
  such limit.
- **Limits of spreading**, measured on the first design (2026-12-01) and true
  for any entry:
  - An entry weighs nodes, not pods: a node with three ready pods gets the
    share of a node with one.
  - An ICMP "packet too big" error has no ports, so it may reach another node
    than its connection. The MSS clamp covers TCP. A UDP service keeps its own
    datagrams small; QUIC and WireGuard do.
  - The budget (D234): traffic to a public address stops for 60 s at most, when
    its holder dies without a word. A planned move stays far below.
  - A Hetzner Robot failover address takes 90 to 110 s to switch, whatever we
    do. A Hetzner Cloud floating address has no stated time.

## 6a. Private Services (D302)

`privatePool.enable = true` gives the cluster LoadBalancer addresses for the
people of the tailnet.

- **Blocks:** `10.<128+id>.0.0/16` and `fd12:<id>::/112`, for cluster ids 1 to
  63. A higher id sets `privatePool.ipv4Block`. No private block may meet a
  range of any other cluster of the clan (fleet check).
- **Who announces:** each node whose pod of the Service is ready announces that
  address (`/32` and `/128`), `lib/kube-cluster/private-routes.py`. Headscale
  sends every client to one of them, and to another when it is gone. The servers
  announce the whole pool, so a packet for an unused address ends at the cluster.
- **Why not one route for the pool:** the machine that gets the packet needs the
  pod. Forwarding to another node would replace the sender with the node (DP-K2),
  and the pod gate takes a node for a friend. Direct server return does not work
  on a tailnet: a client takes an address only from the machine its route names.
- **A reboot:** the node withdraws its addresses as its pods leave, before the
  runtime stops. After a boot it announces nothing until a pod is ready. While
  the API is away nothing changes.
- **Measured** (`k3s-tailnet-private`, two runs, five new requests a second,
  both families). The pod sees the device's own address in every case.

  | What happens | The address is away |
  |---|---|
  | The pod moves to another node | at most 1 request of 62 failed |
  | Two pods, the announcing node is shut down | 0 to 1.3 s |
  | Two pods, the announcing node dies without a word | 11 to 17 s, until Headscale gives the address to the other node |
  | One pod, tailscaled restarts on its node | 33 s on a worker, 39 s on a server |

  The last is mostly Cilium compiling for the new link: a restart of tailscaled
  makes a new `tailscale0`, and a Service address answers once Cilium's programs
  are on it. The routes are back after about 4 s. A restart with a second pod on
  another node is not measured. With one pod, the loss of its node lasts until
  Kubernetes starts another.
- **Who may come:** every group of the headscale server's `people` (D301) by name,
  every port. So who leaves the groups loses the pool, also with a device that is
  still registered. Without `people`: `autogroup:member`. Tagged machines get
  nothing.
- **A start of tailscaled** empties the announced routes (D303). The unit goes
  again after it, as the one of the pod routes does. Both write one list: each
  reads and writes it under one lock.
- **Three locks on a Service:** the policy, its source ranges (the tailnet's by
  default) and the pod's label `clan.lol/outside`, `tailnet` or `allow`.
- **Size:** each Service in use is one route per family in every client's map.
  Hundreds are measured nowhere here.

## 7. Two clusters

- Pod ranges are unique in the clan, so pods of two clusters reach each other
  over the tailnet with no gateway. The policy allows it only within a mesh
  group *(to prove: suite `tailnet-mesh`)*.
- ClusterMesh stays for what it adds: global Services and identities. Its control
  endpoint is IPv4 and is reached at a tailnet address *(to prove)*.
- The site gateway, its Lease and its provider routes go.

## 8. The guards

The promises stay; what keeps them changes.

| Promise | Kept by |
|---|---|
| A sender is who it says | WireGuard: a peer sends only from its own addresses and approved ranges |
| A tailnet source never comes from another link | our table, on every link but `tailscale0` |
| Only a cluster's nodes reach its pods, API and etcd | the policy, and the host's table again, by tag. People's devices at the API by their owner (`network.people`, D301) |
| An entry passes on only what belongs to it | on the tunnel device: from a worker only replies **from** this cluster's public addresses, and nothing addressed to the entry itself |
| A worker takes tunnelled packets only from its entries | on the tunnel device: only **to** the cluster's public addresses |
| A pod reaches neither the host's services nor the provider's metadata | the host's table: 169.254.169.254 is refused to pods (§9) |
| A removed table closes the machine | the verifier, unchanged |

- The tunnel is the new hole: WireGuard proves who sent the outer packet, and
  nothing proves the inner one. The two rules on the tunnel device are not
  optional, and the hostile suite attacks them.
- A node's public address is an outside address like any other. Today's source
  filter treats the other nodes' /64s as inside and drops them, and with them
  Tailscale's IPv6 path (seen on the servers).
- tailscaled announces a node's pod addresses as its own endpoints. Another node
  could then try to reach it through the tailnet itself *(to prove harmless, or
  to filter)*.

## 9. Elastic workers

**What it is made of**

| Part | Where it comes from |
|---|---|
| Image | One NixOS image per cluster, built from the same module as a static worker; holds no secret |
| User data | Headscale's URL, a join key, a cluster token, the cluster's name |
| Name | New for every machine, from the provider's id. Shown: a name used again brings back old pods |

**Its life**

1. Cloud-init hands over the user data (Q17).
2. It joins with an ephemeral key that works once, lives for an hour and carries
   `tag:<cluster>-worker` (Q14).
3. `tailnet-peers` finds the servers and the entries.
4. k3s or RKE2 starts as an agent. The token can only add workers.
5. FRR announces its pods' Services. About 65 s in the probe, 45 s of it BPF
   compiling and image pulls; an image with Cilium in it saves the pull.
   **Built** (D280), with the image file for Hetzner Cloud (org-pkgs'
   `hcloud-image-build`). Not done yet: a boot at Hetzner.
6. On shutdown it is cordoned and drained (R3-4), asks the entries to prefer
   the other nodes (D288), waits, and stops. So does every node of the
   cluster at a planned reboot.
7. When it dies: BFD removes its routes in under a second. Headscale forgets it
   after `ephemeralTimeout`, which starts once the kernel gives up on the dead
   machine's connection (16 minutes at most). A timer on the servers deletes its Node object (R3-1, D280).

**Its secrets.** User data stays readable from the machine for as long as it
lives. So:

- the join key is spent at first use;
- the token is short-lived where the distro allows it. k3s has
  `k3s token create --ttl`; RKE2 *(to check)*;
- pods cannot reach the metadata address (§8).

**Who makes the user data:** a command of the service, on an admin's machine or
in a job, that asks Headscale and the cluster for the two secrets and prints one
document. An autoscaler calls the same command later.

## 9b. Monitoring

**Built** (D284). One server watches the whole fleet; nothing on it names an
address.

- Every machine to watch is a target and carries `tag:<instance>-target`; the
  server carries `tag:<instance>-server`. The nodes of a watched cluster are
  found by the cluster's own tags.
- The server's listeners bind one declared address per family, which it
  announces as a route. Pods push there with their own address, so the push
  front still knows the cluster by it.
- An exported tag reaches what the grants name and nothing else. A laptop that
  becomes a target is no longer the owner's untagged machine: it reaches only
  what a service names. Watch servers this way, not the machine you work on.
- Logs (`logs.enable`, D297): a target finds the server by its tag and writes to
  TCP 3101 of the server's own tailnet address, so it needs no route. The server
  lets in the addresses that carry the target's tag, whatever the policy allows
  an untagged machine.
- Grafana by name (`grafana.https`, D301; suite `tailnet-people`): nginx on the
  declared addresses, and port 443 of `tailscale0` leads there. Another front
  may have 443 on the machine's other links. The certificate comes by DNS-01.
  tailscaled says whose device asks, and the person's group gives the role in
  Grafana. Grafana itself is a socket for nginx only, and port 3000 is closed.
- A router's CoreDNS and CoreRAD metrics are not read over the tailnet yet.

## 10. Service by service

Lines with tests, as they are today.

| Service | Lines | Verdict | Why |
|---|---|---|---|
| `routed-fabric` | 7,196 | **delete** | the tailnet is the fabric |
| `site` | 3,799 | **delete** | no private network, no provider routes, no gateway |
| `wireguard-mesh` | 1,295 | **delete** | services between places meet on the tailnet |
| `lib/kube-cluster` | 34,269 | **change, shrink** | fabric, site, gateway and multi-pool code and suites go: at least 7,195 lines of suites that only prove those |
| `k3s`, `rke2` | 7,626 | **change** | one transport, no choice of it; elastic workers |
| `edge` | 2,891 | **rewrite** | §6 |
| `headscale` | 2,444 | **change** | role `relay`, tags and policy from the inventory, backups, 0.30 |
| `floating-ip` | 3,844 | **keep** | only its health check changes |
| `lib/guards` | 2,405 | **change** | §8; the forward table and the verifier stay |
| `netif` | 11,151 | **keep, then trim** | public links stay; what only the fabric used goes |
| `ingress` | 11,820 | **change** | its backends are found on the tailnet |
| `monitoring` | 1,942 | **change** | scrapes over the tailnet, by tag (§9b); real pod addresses on both sides |
| `attic`, `remote-builder` | 2,555 | **keep** | a tag each |
| `router`, `lib/gateway` | 5,987 | **keep** | the home LAN |
| `modes`, `host-tuning`, `mdmesh` | 3,313 | **keep** | not about the transport |

At least 19,000 lines go. Git keeps the history (Q7). A deletion takes its docs,
specs, decisions and contract clauses along, in the same PR.

## 11. The order of building

Smallest working cluster first. Each step is one PR with its suite, and deletes
what it replaces.

1. **pkgs:** Headscale 0.30, Tailscale and FRR at the versions the probes used.
2. **`headscale`:** roles, tags, generated policy, relay, clan state, MTU. Suites
   `headscale`, `tailnet-headscale-down`.
3. **`tailnet-peers`** as a library with its suite.
4. **`k3s` on the tailnet:** three servers, one static worker, native routing,
   the guards of §8. **Built, without FRR and BGP, which come with step 5**
   (D272, D273). Suites: `k3s-tailnet-join`, `-hostile`, `-ha`.
5. **`edge`:** entry, reply path, flow keeper, `floating-ip`. Suites: spread,
   client address, a worker and an entry die, long connections, hostile.
   **Built** (D274, D275), also for entries that are nodes and for several of
   them (D277, D278). Suites: `k3s-tailnet-entry`, `-entry-hostile`,
   `-entry-node`, `-entry-node-hostile`. `floating-ip` tells the entries who
   holds the addresses (D279). Suite: `k3s-tailnet-floating-ip`.
6. **Elastic workers:** image, user data, clean-up. Suite: joins and leaves under
   load with no change on any other machine. **This is the promise of §1.2.**
   **Built** (D280, D282). Suites: `k3s-tailnet-elastic`, `-elastic-image`,
   and the same for `rke2`.
7. **Move the consumer's cluster.** Its machines are reinstalled, not migrated.
8. **Delete** `routed-fabric`, `site`, `wireguard-mesh` and what only they used. **Built** (D300).
9. **`rke2`** (**built**, D281), **`monitoring`** (**built**, D284), then
   `ingress` and the rest on the tailnet.
10. ClusterMesh, and the entry on a LAN router.

The old services stay on `main` until step 8, so that the live machines can still
be deployed. No option chooses between old and new: a cluster uses one or the
other.

## 12. Round 3, answered (2026-12-29)

| Id | Question | Answer |
|---|---|---|
| R3-1 | Who deletes the Node object of an elastic worker that died? | A job in the cluster: a Node labelled elastic and not ready for longer than `ephemeralTimeout` goes |
| R3-2 | May a host outside the cluster reach pods directly? | Yes, when it is in the tailnet and carries a tag that a service names. The first use: monitoring on one machine scrapes the host exporters of the whole fleet and the pods and Services of the clusters |
| R3-3 | RKE2 at the same time as k3s, or after? | After: step 9 |
| R3-4 | How long may a worker drain at shutdown? | As long as it needs, at most 10 minutes: `drainTimeout`, 600 s by default and at most. It ends as soon as the pods are gone. A provider that cuts the power sooner wins *(to check per provider)* |
| R3-5 | Does the image hold Cilium and the test-proof container images? | Yes |
| R3-6 | Where do Headscale's backups go? | Off by default: people have their own backups. The role always declares its state (`clan.core.state`), with a consistent copy of the database made before each run, so clan-core's `borgbackup` service, or any other provider of clan-core, takes it with nothing to set in `headscale` |

Building was allowed on the same day.
