# The shared guards: the current design

Three guards that every service with a boundary uses. One NixOS module,
`lib/guards` (`clanServices.guards`). The human page is
`documentation/docs/architecture/guards.md`. Contract clauses: DP-H1,
DP-H3, DP-S1, DP-S5, DP-K9 (`specs/data-plane-contract.md`). Status
words: `planned`, `built`, `proven`.

## 1. Model

| Guard | What it does | Clause |
| --- | --- | --- |
| The forward table | A machine forwards only between declared link pairs. Default deny, both families | DP-H1, DP-K9 |
| The source filter | On a link that carries outside senders, a packet whose source is an inside address, or one of the host's own addresses, is dropped before Cilium or netfilter sees it | DP-S1 |
| The verifier | A missing guard table, or one emptied or changed in place, closes the machine and is put back. A missing source filter is attached again; one that cannot be attached keeps the machine closed | DP-H3, DP-S5 |

- Every service adds to ONE module. It turns the module on, registers
  its guard tables, names its link groups and the pairs it forwards
  between, and (beside Cilium) the links to filter.
- A service's own table still judges every flow. The forward table is
  one more "yes" a packet needs: a pair nobody declared is refused
  whatever the other tables say.
- Status: `proven` for the module by the suite `guards` (one machine,
  no service). The services' own proofs are in their hostile suites.

## 2. Options

`clanServices.guards` (machine level, never a role setting):

| Option | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Set by every service that has a guard |
| `tables` | `[]` | Guard tables as `<family> <name>`. `inet clan-forward` and, with the NixOS firewall on, `inet nixos-fw` are always in the list |
| `forward.groups.<name>` | `{}` | A link group: nft interface names, a trailing `*` is a wildcard. Several services may add to one group |
| `forward.allow` | `[]` | Pairs `{ from, to }` of groups. One direction each |
| `sourceFilter.links` | `[]` | Exact link names the filter is attached to |
| `sourceFilter.deny` | `[]` | CIDRs no sender on those links may claim |
| `sourceFilter.allow.<link>` | `{}` | CIDRs that are at home on that one link and pass there |
| `sourceFilter.admit.<link>` | `{}` | The only destinations that link takes (CIDRs); every other one is dropped and counted on the link. The filter is attached to the link (DP-F26) |

What stays open in a lockdown is no option: every port sshd listens on
(`services.openssh.ports` and the ports of its `listenAddresses`), the
deploy path.

Evaluation errors: a pair that names an undefined group; links to
filter with an empty deny set; an empty admit list.

Host roles that forward through links of their own get a group, and an
evaluation warning while no `forward.allow` pair names it (R31): the
forward table drops what they forward, and a counter alone would not
say why. The safe default stays: no pair is added for them.

| Role on | Group | Links |
| --- | --- | --- |
| `services.tailscale.useRoutingFeatures` `server` or `both` | `tailscale` | the Tailscale interface |
| `virtualisation.libvirtd.enable` | `libvirt` | `virbr*` |
| `virtualisation.incus.enable` | `incus` | `incusbr*` |
| a NixOS container with `privateNetwork` | `nixos-containers` | its `hostBridge`, else `ve-<name>` |

Each also defines `anywhere` (`*`). The warning names the pair to add
for outbound only: `{ from = "<group>"; to = "anywhere"; }`. Replies
pass by the established rule. Docker and Podman keep their automatic
outbound pair (§3).

## 3. The forward table

- Table `inet clan-forward`, one chain on the forward hook, priority
  `filter - 10`, policy drop.
- Rules, in order: replies to a forwarded flow (`ct state
  established,related`); one rule per declared pair whose two groups
  hold a link; a counted drop, comment `forward: no declared pair`.
- Every rule has a counter and a stable comment (`pair <from>-<to>`).
- Fact (probe C6): on a Cilium node with BPF host routing, pod and
  fabric-to-pod traffic never passes the forward hook. The table judges
  host-routed traffic there: zones, a transit link.

Who declares what:

| Service | Groups | Pairs |
| --- | --- | --- |
| k3s, rke2 | `pods` (`cilium*`, `lxc*`), `fabric`, `outside` (the Cilium devices that are no fabric link) | pods to pods, pods to fabric, fabric to pods, pods to outside |
| routed-fabric | `fabric` | fabric to fabric on a spine only. A leaf declares none: it gives no transit (DP-F2) |
| site, on a gateway (`specs/site.md` §5) | `site-node` (the node link), `site-links` (the links to other sites) | the node link to the links and back. Its own table `inet site-<instance>` then admits only this site's machines and pods toward the linked sites', and the reverse |
| router | `zones`, `wan`, `fabricZones` | zones to zones, zones to wan, wan to zones; a `fabric = true` zone to and from any link |

So a kube node never routes between two outside links, and a spine that
is also a router forwards a zone to the WAN and the fabric to the
fabric, but not the WAN to the fabric.

## 4. The source filter

- A tcx program, `clan_src_filter` (`lib/guards/source-filter.bpf.c`),
  built at Nix build time. It is attached FIRST on the ingress of each
  link (`prepend`), so it runs ahead of Cilium's programs.
- It reads the source address relative to the network header. One
  program fits a link with an Ethernet header and a WireGuard link.
- Lookup order: the destination guard; then, on a link with an admit
  list, the destination: one outside the list is dropped and counted on
  the link (`hits` prints `<link> <count> admit`); an inside link stops
  here; then an exact host entry (/32, /128) of the link's own allow
  set; then the host's own addresses; then the rest of the allow set
  (by link index); then the deny set. A hit in the allow set passes. A
  hit in the deny set is dropped and counted per entry. A host entry
  comes first because an edge border's self link (a veth pair inside
  one host) carries the host's own address of its other end: edge
  allows exactly those two addresses there (VM run 2026-12-08). A
  wider range never beats the own-address rule: a router's zone holds
  the router's own address.
- The host's own addresses (R2, DP-S1): Cilium names a packet whose
  source is one of the node's own addresses `host`, and a pod guard
  admits `host`. So on every link that is not inside a source that is
  one of this host's addresses is dropped and counted per link (`hits`:
  `<link> <count> own`). The program looks the source up in the maps
  `own4` and `own6`; the loader fills them from procfs (the local
  table's host entries in `/proc/net/fib_trie`, `/proc/net/if_inet6`
  without the link-local ones: they are link scope, and edge tunnels use
  `fe80::1` and `fe80::2` on every pair) at
  every apply and every full check (3 s), so an address DHCP gave is
  covered within seconds, with no list at eval. The unspecified address
  is never in them (a DHCP discover, DAD pass). Rejected: a FIB lookup
  of the source. It cannot tell an own address from a source with no
  route on a netif host, whose addresses have no subnet route (DP-N7),
  and the helper does not judge on a link with forwarding off (VM run
  2026-12-08).
- The admit list exists because Cilium hands a packet for a local pod's
  own address straight to the pod, ahead of netfilter: an edge tunnel
  (`ei-*`, and the self link's backend end) admits the entry addresses,
  its own addresses, IPv6 link-local and multicast only (DP-F26).
- The attachment is a tcx `bpf_link` per link, pinned at
  `/sys/fs/bpf/clan-source-filter/links/<link>` (R18). A plain detach
  (`bpftool net detach`, BPF_PROG_DETACH) is refused for a link-owned
  program (EBUSY). Detaching it means removing its pin (or
  `clan-source-filter detach <link>`, a test's control); forcing it off
  (`bpftool link detach`) leaves the pin with a link on no device.
- `clan-source-filter apply` loads the program once, makes the sets
  equal the configuration (an entry that stays keeps its counter) and
  makes a link, first (BPF_F_BEFORE), on every configured link that
  exists and has none on its device. A new build of the program
  replaces the old one in every link in one step (BPF_LINK_UPDATE): no
  moment without a filter. A link that left the configuration loses its
  link. `check` says whether the program is first on every configured
  link that exists, by its own pinned link: a stat of the pin, the
  link's info (program, device) and ONE `bpftool net show` for the
  order. `hits` prints the counters.
- `apply` holds a lock (`/run/clan-source-filter/lock`, at most 30 s of
  waiting): the oneshot and the verifier both run it after a deploy.
  It first finishes what a crashed `apply` left in bpffs: a loaded
  `next` program goes; an `old` program goes after every link took the
  one in place (or, when none is in place, the old one is put back). A
  crash never blocks a later replacement, and no link is left without a
  filter on the way.
- A kube node filters every Cilium device that is no fabric link of any
  member: underlay and uplink links, an edge tunnel. Its
  deny set: the transport's `insideRanges` (the fabric's address pools,
  a new field of `node_transport`), every member's node address, the pod
  CIDRs, the fabric origins.
- A kube node of a site (`specs/site.md` §6.1, D178) has no fabric
  link and filters the link where a forged sender arrives. `hcloud`:
  the public link; deny as above plus every node's /64 (D232: a node's IPv6
  arrives on the nodes' WireGuard link, D259). `lan`: the node link, with
  the other members' addresses and the pod ranges in its allow set, so
  what is left there is the own-address rule: no link of a LAN has
  true senders.
- Limit: a link that appears is filtered within about a second (a
  round sees its missing pin, the background `apply` makes its link).

## 5. The verifier and the lockdown

- `clan-guard-verifier.service`: a loop, three rounds a second.
  `Restart=always`, `RestartSec=2`, no start limit. No unit is bound to
  `nftables.service`, and sshd is never stopped.
- Cost (R18): every round one `nft list tables` (the tables are matched
  in the shell) and a stat of each filter link's pin (no fork). Every
  tenth round (3 s), and every round while the filter fails: one filter
  check, a Python start plus ONE `bpftool net show` for all links,
  however many links (on a kube node `guard.links` adds every fabric
  link and the loopback dummy). Every tenth round, offset: the content
  digest of each guard table (one `nft -j list table`, `jq` and
  `sha256sum` per table). Before R18 the loop started Python and one
  `bpftool` per link every 0.9 s; the idle CPU is in DP-F17's proof.
- A guard table changed in place (R7): `nft flush table`, a deleted
  rule or chain, a changed policy, an added rule. nftables.service
  records a digest per guard table after every load (`ExecStartPost`,
  `ExecReload`: `clan-guard-digest record`, `/run/clan-guards/reference`;
  a failed record never fails the load). The digest covers the table,
  its chains, rules and static sets; handles, counters, quota and
  `last` use and the elements of a dynamic set (a meter) are left out. A
  deploy that changes a table reloads nftables, which records the new
  digest. Every tenth round the verifier compares; a difference is
  looked at again 0.5 s later (a load records just after it), then it
  counts as missing: lockdown and the restore (a reload of nftables).
  While a table differs it is compared every round; the lockdown lifts
  once it holds again. A change on purpose (a suite's control, a debug
  session) is recorded in the same command, `nft ... &&
  clan-guard-digest record`, or the verifier puts the table back.
- A guard table is missing (nftables stopped, the ruleset flushed, one
  table deleted): the loop looks again 0.2 s later (a restart of
  nftables.service leaves no table for a moment), then loads
  `inet clan-lockdown` and reloads nftables, at most once in five
  seconds. So the machine is closed about half a second after the guard
  went, and a lockdown cuts the machine's own BGP and BFD sessions for
  about a second: it closes the machine. When every table is back it
  deletes the lockdown table.
- The lockdown table: input and forward hooks at priority -450, policy
  drop. Loopback, the sshd ports and ICMPv6 pass. It acts on the packet
  path, so a listener that outlives its unit (an rke2 static pod) is
  closed too.
- The source filter is missing on a link (a missing pin, or a failed
  check): the loop starts `apply` in the background (again at most
  every 2 s while it fails) and keeps checking the tables. It locks down
  when an apply ended and the check still fails, or after 3 s of
  failure (an apply that waits for the lock). (A lockdown at every new
  link would drop BFD on the other links.) The loop keeps the result of
  the last filter check: a filter that cannot be attached keeps the
  lockdown until a later check passes. Only then, and with every guard
  table there, is the lockdown lifted.
- Limit: the lockdown closes what passes netfilter: the machine's own
  sockets and host-routed traffic. On a Cilium node, eBPF serves pods,
  NodePorts and LoadBalancer addresses before netfilter (D69;
  `upstream-facts.md`, Cilium 1.20.3: `cil_from_netdev` at tcx):
  the lockdown does not close them. There the source filter itself is
  the guard. A filter that cannot be attached leaves the node's pods,
  NodePorts and LoadBalancer addresses open to forged inside sources
  while the node is locked down. The lockdown still closes the host,
  and the journal says `guard missing (source filter)`.
- Measured (`guards`): the closed port answers 0 to 2 polls of 60 after
  a stop, a flush or a deleted table; SSH answers all the time; a filter
  that cannot be attached keeps the lockdown in all 40 samples of 10 s,
  loaded once. Bounds judged with the verifier running (R22, D6): a
  removed pin is first again within 2 s (G19), a link forced off within
  5 s (G26); a rule added in place opens a closed port for under five
  seconds (G27).

## 6. Suites

| Suite | Proves |
| --- | --- |
| `guards` | The module alone on one forwarding machine: declared pairs only, every peer listening (G01 to G04), no own address of gate as an outside source, counted (G07), no forged inside source on an outside link, both families (G10 to G13), a link's own sources on that link only (G15, G16), a detached filter back after the verifier starts (G14), a plain detach refused (G29), a removed pin back within 2 s and a forced-off link within 5 s with the verifier running (G19, G26), a filter that cannot be attached keeps the lockdown, sampled for 10 s, and the lockdown lifts once it attaches (G17), two `apply` runs at once (G18), stop, flush and delete with the port closed, SSH open and sshd never restarted (G20 to G24), a table flushed or changed in place locked down and refilled, a table left alone never reloaded (G25, G27) |

The services: `<distro>-hostile`, `hostile-fabric`, `router` (hostile phases),
`k3s-native-hostile-lan` and `k3s-native-hostile-hcloud` (a cluster on a site)
(`specs/testing.md` §3).
