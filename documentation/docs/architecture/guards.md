# The shared guards

Three small guards protect every machine that has a boundary: a
cluster node, a fabric spine, a router, a NAT64 gateway. They live in
one place (`lib/guards`), and every service adds its part.

## The forward table

A machine forwards packets only between the link pairs a service
declared. Everything else is dropped and counted.

- A cluster node forwards pods to pods, pods to the fabric and pods out
  by an outside link. It never routes between two outside links.
- A fabric spine relays between fabric links. A leaf relays nothing.
- A router forwards between its zones and its WAN.
- A NAT64 gateway forwards into its translator and out by its uplinks.

Each service's own firewall table still decides every flow. The forward
table is one more "yes" a packet needs.

## The source filter

A cluster node tells who sent a packet by its source address. So an
outsider on the node's LAN must not be able to send with the address of
a pod, a cluster member or a fabric machine.

- A tiny program sits first on every link that carries outside senders.
  It drops a packet whose source is an inside address, before Cilium
  or the firewall sees it.
- It also drops a packet whose source is one of the node's own
  addresses. Cilium would take such a packet for the node itself, and a
  pod that admits its node would admit it. The filter asks the kernel's
  routing table, so an address that DHCP gave a minute ago is covered
  too. `clan-source-filter hits` shows these drops per link, as
  `<link> <count> own`.
- It works the same on an Ethernet link and on a WireGuard link.
- It is attached by a pinned link (`/sys/fs/bpf/clan-source-filter/links/<link>`).
  A plain `bpftool net detach` cannot take it off. A test takes it off
  with `clan-source-filter detach <link>`.
- A link may have its own allow list: a router's zone sends from its
  own range on its own link, and nowhere else.
- A link may also take only some destinations (its admit list). An
  edge tunnel takes the entry addresses and its own addresses only.
  Cilium would hand a packet for a pod's own address straight to the
  pod, before the firewall sees it.
- `clan-source-filter hits` shows how many packets each entry dropped.
- Two runs of `clan-source-filter apply` never collide: they take
  turns. A run that crashed halfway leaves nothing that blocks the next
  one.

## The verifier

A firewall table can go missing: someone stops nftables, flushes the
rules or deletes a table. It can also be emptied or changed in place:
`nft flush table`, a deleted or an added rule. Without it the ports
behind it would be open.

- A loop checks three times a second that every guard table is there.
  Every three seconds it also compares each table's rules with what the
  firewall loaded last (a digest that nftables records after every
  load). A table that differs counts as missing.
- If one is missing, it loads a lockdown table at once: only SSH,
  loopback and ICMPv6 pass. Then it reloads the firewall and lifts the
  lockdown when everything is back. This takes about a second, and the
  machine's own routing sessions drop for that second too: a missing
  guard closes the machine.
- SSH is never closed and sshd is never restarted, so a deploy can
  always get in. The SSH ports are sshd's own; there is no option for
  them.
- If the source filter is detached, the loop attaches it again within
  two seconds. It does this in the background, so the tables are still
  checked meanwhile.
- If the filter cannot be attached, the machine stays locked until it
  can. Then the loop lifts the lockdown.

!!! warning "Limit: on a cluster node the lockdown closes the host only"
    The lockdown is a firewall table. On a cluster node, Cilium hands
    packets to pods, NodePorts and LoadBalancer addresses before the
    firewall sees them. So there the source filter itself is the guard.
    While the filter cannot be attached, the node is locked, but its
    pods, NodePorts and LoadBalancer addresses are open to a forged
    inside source. The journal of `clan-guard-verifier` says
    `guard missing (source filter)`.

## What is proven

The suite `guards` runs the three guards on one machine with no service
around them: declared pairs only, no forged inside address and none of
the machine's own addresses from outside, the filter back within two
seconds after a detach, a lockdown that holds while the filter cannot be
attached, two filter runs at once, a port that stays closed while
nftables is stopped, flushed or missing a table, and a table flushed or
changed in place that is put back. The hostile suites of each service
prove the same on a real cluster, fabric, router and gateway.

Docker and Podman containers may reach out by themselves. Tailscale
routing, libvirt, Incus and NixOS containers get a link group and a
warning at build time until you add a pair for them, for example
`{ from = "libvirt"; to = "anywhere"; }`.

Contract clauses: DP-H1, DP-H3, DP-S1, DP-S5, DP-K9
([data plane contract](data-plane-contract.md)). The agent-facing spec
is `specs/guards.md`.
