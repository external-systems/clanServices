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
| The source filter | On a link that carries outside senders, a packet whose source is an inside address is dropped before Cilium or netfilter sees it | DP-S1 |
| The verifier | A missing guard table closes the machine and is put back. A missing source filter is attached again | DP-H3, DP-S5 |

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
| `lockdown.tcpPorts` | the sshd ports | What stays open while the machine is locked down |

Evaluation errors: a pair that names an undefined group; links to
filter with an empty deny set; an empty `lockdown.tcpPorts`.

## 3. The forward table

- Table `inet clan-forward`, one chain on the forward hook, priority
  `filter - 10`, policy drop.
- Rules, in order: replies to a forwarded flow (`ct state
  established,related`); one rule per declared pair whose two groups
  hold a link; a counted drop, comment `forward: no declared pair`.
- Every rule has a counter and a stable comment (`pair <from>-<to>`).
- Fact (probe C6): on a Cilium node with BPF host routing, pod and
  fabric-to-pod traffic never passes the forward hook. The table judges
  host-routed traffic there: zones, a translator, a transit link.

Who declares what:

| Service | Groups | Pairs |
| --- | --- | --- |
| k3s, rke2 | `pods` (`cilium*`, `lxc*`), `fabric`, `outside` (the Cilium devices that are no fabric link) | pods to pods, pods to fabric, fabric to pods, pods to outside |
| routed-fabric | `fabric` | fabric to fabric on a spine only. A leaf declares none: it gives no transit (DP-F2) |
| router | `zones`, `wan`, `fabricZones` | zones to zones, zones to wan, wan to zones; a `fabric = true` zone to and from any link |
| nat-gateway | `translator`, `uplinks` | any link to the translator, the translator to the uplinks |
| CLAT | `clat` | any link to the CLAT link and back |

So a kube node never routes between two outside links, and a spine that
is also a router forwards a zone to the WAN and the fabric to the
fabric, but not the WAN to the fabric.

## 4. The source filter

- A tcx program, `clan_src_filter` (`lib/guards/source-filter.bpf.c`),
  built at Nix build time. It is attached FIRST on the ingress of each
  link (`prepend`), so it runs ahead of Cilium's programs.
- It reads the source address relative to the network header. One
  program fits a link with an Ethernet header and a WireGuard link.
- Lookup order: the link's own allow set (by link index), then the
  deny set. A hit in the allow set passes. A hit in the deny set is
  dropped and counted per entry.
- `clan-source-filter apply` loads the program once, makes the sets
  equal the configuration (an entry that stays keeps its counter) and
  attaches the program on every configured link that exists. A new
  build of the program replaces the old one link by link. `check` says
  whether it is first on every configured link that exists. `hits`
  prints the counters.
- A kube node filters every Cilium device that is no fabric link of any
  member: underlay and uplink links, a CLAT link, an edge tunnel. Its
  deny set: the transport's `insideRanges` (the fabric's address pools,
  a new field of `node_transport`), every member's node address, the pod
  CIDRs, the fabric origins.
- Limit: a link that appears is filtered within one verifier round
  (about a second).

## 5. The verifier and the lockdown

- `clan-guard-verifier.service`: a loop, three rounds a second (the
  filter check every third round). `Restart=always`,
  `RestartSec=2`, no start limit. No unit is bound to
  `nftables.service`, and sshd is never stopped.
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
- The source filter is missing on a link: the loop attaches it at once
  and locks down only when that fails. (A lockdown at every new link
  would drop BFD on the other links.)
- Measured (`guards`): the closed port answers 0 to 2 polls of 60 after
  a stop, a flush or a deleted table; SSH answers all the time; the
  filter is back 0.8 s after a detach.

## 6. Suites

| Suite | Proves |
| --- | --- |
| `guards` | The module alone on one forwarding machine: declared pairs only (G01 to G04), no forged inside source on an outside link, both families (G10 to G13), a link's own sources on that link only (G15, G16), a detached filter back within seconds (G14), stop, flush and delete with the port closed, SSH open and sshd never restarted (G20 to G24) |

The services: `<distro>-hostile`, `hostile-fabric`, `hostile-router`,
`nat-gateway-hostile` (`specs/testing.md` §3).
