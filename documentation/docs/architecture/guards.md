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
- It works the same on an Ethernet link and on a WireGuard link.
- A link may have its own allow list: a router's zone sends from its
  own range on its own link, and nowhere else.
- `clan-source-filter hits` shows how many packets each entry dropped.

## The verifier

A firewall table can go missing: someone stops nftables, flushes the
rules or deletes a table. Without it the ports behind it would be open.

- A loop checks three times a second that every guard table is there.
- If one is missing, it loads a lockdown table at once: only SSH,
  loopback and ICMPv6 pass. Then it reloads the firewall and lifts the
  lockdown when everything is back. This takes about a second, and the
  machine's own routing sessions drop for that second too: a missing
  guard closes the machine.
- SSH is never closed and sshd is never restarted, so a deploy can
  always get in.
- If the source filter is detached, the loop attaches it again within a
  second.

## What is proven

The suite `guards` runs the three guards on one machine with no service
around them: declared pairs only, no forged inside address, the filter
back after a detach, and a port that stays closed while nftables is
stopped, flushed or missing a table. The hostile suites of each service
prove the same on a real cluster, fabric, router and gateway.

Contract clauses: DP-H1, DP-H3, DP-S1, DP-S5, DP-K9
([data plane contract](data-plane-contract.md)). The agent-facing spec
is `specs/guards.md`.
