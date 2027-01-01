# Testing: the current contract

What the tests must prove and how to run them. The human page is
`documentation/docs/reference/testing.md`. Decision ids point to
`specs/decisions.md`. Status words: `planned`, `built`, `proven`
(`specs/decisions.md` §1).

## 1. The seams

| Seam | What it checks | Where |
| --- | --- | --- |
| nix-unit | Pure renderers, assertions, exports, facts | `services/<svc>/tests/eval-tests.nix`, `lib/kube-cluster/tests/eval-tests.nix`; run by `checks.nix-unit-<suite>` (one per suite) |
| Coverage | Every `clan.modules` entry has a nix-unit suite that runs tests: the test leaves are counted, a mistyped name fails (DP-T4) | `checks.coverage`, `tests/coverage-lib.nix` |
| Contract | The contract, the suite files and `tests/contract.nix` agree (DP-T1) | `checks.contract` |
| Static checks | See §5 | `checks.*` |
| VM suites | Behaviour on booted machines, hermetic and offline | `clanTests.<suite>`, exposed as `legacyPackages.<system>.vmTests` |

- VM suites never enter `checks` or CI (D62, D66).
- Each service registers its suites in its `flake-module.nix`.
  `flake-parts/clan-tests.nix` wraps each in clan-core's `clanTest`.
- 50 suites are registered (§4; `vm-test --list` prints them, and
  this is the one place that counts them). Suites that share a shape
  share one boot (D93).
- Test vars are generated during evaluation. There is no update-vars
  step and nothing to commit.
- k3s and rke2 suites that test one contract share a body in
  `lib/kube-cluster/tests/vm/<suite>.nix` (`single`, `join` (with
  the FRR failure phases of `frr-failure.nix` on k3s), `ha`, `data-plane`, `hostile`, `selective` (run by
  `<distro>-clustermesh-selective`), `edge`). The files in
  `services/{k3s,rke2}/tests/vm/` are thin wrappers. A distro
  difference is an explicit `distro` branch.
- Shared fixtures are in `tests/`: `ifstate-vm.nix`, `ifstate-noop.nix`,
  `headscale-vm.nix`, `wifi-ap.nix`.
- `tests/suite-lib.nix` is at the top of EVERY suite (`clan-tests.nix`
  puts it there; a suite never imports it): `observe`,
  `print_versions`, `seconds_until`, `holds_for`, `drops`,
  `state_dump_on_failure`, `soft_checks`, `scan_before_stop`, and the
  verdict kernel (§3).
- The HTTP test workload is go-httpbin, carried in the airgap set.

## 2. Rules for every suite

Current phase: best design first (H1). It holds until the owner freezes
the design for the 0.1.x release.

- Suites prove behaviour. They are not regression protection yet.
- Order of work: amend the spec, build the design, make the suites
  prove it.
- A better design may change or remove a suite, a fixture, a counter
  name or a rendered string.
- The safety behaviour stays. Replace a check only with an equal or
  stronger behaviour check.
- A check that pins a mechanism (a rule's comment, a counter's chain,
  an exact string) is free to rewrite.

Mechanics:

- A suite passes when its sandboxed build exits 0. Nothing else counts.
- Steps are grouped in `with subtest("...")` phases, so the summary
  names the failing phase.
- The last statement of the `testScript` prints `<SUITE>_OK` (name in
  upper case, `-` as `_`). Intermediate markers stay. They help a
  reader; the runner does not check them.
- After it, `clan-tests.nix` adds the suite end, `suite_end(...)`
  (DP-T7). It fails the suite when a daemon aborted on a machine that
  is up: a unit that dumped core or died of SIGABRT or SIGSEGV, an FRR
  assertion or an FRR daemon that crashed on a signal (watchfrr's
  restart hides it from systemd) or dumped core (`systemd-coredump`),
  a distro `Unknown flag` line or Go panic, a Cilium panic or fatal
  line (`level=fatal`; container log lines carry the CRI prefix). A
  suite that aborts a daemon on purpose calls
  `expect_daemon_abort(<pattern>)`. It also fails when verdicts were
  collected and never judged.
- The suite end reads only machines that are up, and only their
  current boot. A suite calls `scan_before_stop(machine)` right before
  every `shutdown()` or `crash()`; the suite end judges what it found.
- A `soft_checks` block in which no check ran fails.
- A run under `VM_PHASES` is PARTIAL, never a pass (DP-T3): the runner
  reads the `PHASE SKIPPED (` lines. A skipped subtest's body does not
  run at all, also when it holds a `try:` or a `finally:`. The body
  starts on the line after its `with`. The kernel does not fail on what
  a skipped phase holds (zero verdicts, an owed id that did not run, a
  verdict whose control is in a skipped phase); a gap, a failed fact or
  a dead control still fails.
- Judge after polling, never after a fixed sleep: wait for the positive
  side (the update received, the other Services addressed), then judge
  the negative once.
- Pipe into `grep PAT >/dev/null`. `vm-test --check` rejects
  `| grep -q`.
- A verdict covers both address families where its clause promises
  both; a verdict of one family names it in its key. Single-family
  verdicts today: E10, E30, E32, E40, E60, E70 to E73 (edge), K80 to
  K82, K75, K05, K06, K70, K23 (hostile and data-plane).
- Suites are hermetic: no network, pinned artifacts.
- A `proven` status in a spec names the suite, never a log file.

## 3. Hostile suites and positive controls

Status: `proven` for the kernel (`suite-kernel`, `checks.contract`);
the suites below are registered. 9 controls are still owed
(`tests/contract.nix` `pendingControls`).

The verdict kernel (`tests/suite-lib.nix`, DP-T2). One implementation
for every suite:

| Call | Meaning |
| --- | --- |
| `verdict(key, safe, detail)` | A "cannot" proof. `safe` is true when the system refused |
| `control(key, worked, detail)` | The positive control: the same path works for the actor that is allowed |
| `fact(key, ok, detail)` | A "can" proof. It needs no control |
| `hostile_finish(pending=[...])` | Judges all of them. The step before the suite's marker |

- A key starts with its ids: `K05`, `K01/K02`, `F05..F07`, `H09-H12`.
  An id may end in a lower-case variant (`K05o`). A control covers the
  verdicts that share an id with it, variants ignored.
- `hostile_finish` fails on: zero verdicts, a gap, a failed fact, a
  control that did not work, a verdict with no control (a partial run:
  see §2).
- `tests/contract.nix` maps every id of every suite file to one clause
  (`DP-…`) or one decision row (D, N, G). `checks.contract` reads the
  suite files against it, without a boot: an id no clause names fails;
  a verdict without a control fails unless its id is in
  `pendingControls`; an id there that has a control fails too. The
  suite passes the same list to `hostile_finish`.
- A positive proof is a `fact`, never a `verdict` without a control.
- A proof cell of the contract that cites a verdict id (`K05`, `HT30`)
  must cite one that `tests/contract.nix` maps to that clause; a cited
  `*_OK` marker must be printed by a suite file; a `proven` clause
  needs a mapped verdict or a named check, and a proof cell of a clause
  with a `proven` part that names a suite cites an id or a marker, not
  a phrase. A Today cell never waits for a run: a status is a word, the
  run is the evidence (`checks.contract`).
- A control proves its verdict only on the same source, destination
  and port (a review rule: the check cannot see paths).

- A hostile suite puts an attacker VM beside the system. It scans,
  spoofs and hijacks. It collects every verdict and fails at the end.
- Hostile suites are extended, never weakened.
- Every verdict has a positive control (H19): the same probe from an
  allowed actor must succeed. A missing or failing control fails the
  suite like a verdict. A "nothing arrived" result without a control
  proves nothing.
- A new design question starts as a probe: a throwaway suite that
  prints `FINDING` lines. It ends as assertions in a real suite.

| Suite | Attacker | States the safety behaviour of |
| --- | --- | --- |
| `hostile-fabric` | An outsider on the underlay, a leaf, a `client` leaf, a flooding neighbour | `specs/routed-fabric.md` §5 |
| `k3s-hostile`, `rke2-hostile` | An outsider on the node LAN and on a Cilium device LAN (forged sources), `member` and `client` leaves, a scraper, a pod, a privileged pod that forges Cilium's proxy mark, a local user; the `admin` leaf is the control | `specs/kube.md` §11, `specs/host-services.md` |
| `netif-hostile` | Hostile neighbours: rogue RA, rogue DHCP, redirects, spoofed sources; no LLMNR (H25) | `specs/netif.md` N46 to N50, N55 |
| `router` (hostile phases) | The ISP side, a LAN host | `specs/gateway.md` §8.3 |

## 4. The suites

Source of this list: the `clanTests` registrations. A suite name is a
`proven` reference only for what its row says.

### 4.1 Kube (`services/k3s`, `services/rke2`)

| Suite | Proves |
| --- | --- |
| `<distro>-single` | One server (a lone spine): bootstrap, the bundle applied and pruned, CoreDNS, an outside host refused; no cloud controller, flag or taint; the datapath check (BPF host routing, netkit, BBR); no Cilium encryption; Hubble Relay over the clan-vars TLS and the UI on its ClusterIP (D96); the guards keeper green |
| `<distro>-ha` | Three servers, each through its own HAProxy: etcd quorum, the unclean loss of one server and its return, CoreDNS spread (D70); one bundle writer, every server restores guards from the copy, also with the writer down (D85) |
| `<distro>-decider` | The same three servers: the init decider founds, refuses and rejoins (D78) |
| `<distro>-hostile` | The kube guard, the firewall matrix, pods refuse the outside, each fabric leaf's routes by access level (DP-F21), `admin` reaches all and `member` nothing, Service fronts by source, `hostPort` and status subresources, the guard copy, the source filter on a Cilium device, tokens with the CA pin, Pod Security, host services and scrape allowances, L7 rules through the node firewall and a forged proxy mark (D74, D76, D78, D85, D86, D88, DP-K27; `specs/host-services.md` §12) |
| `<distro>-data-plane` | Native pod routes, multi-pool, ETP Local, `node-bgp` owner only, `shared-bgp` ECMP and withdrawal, iptables-nft and no kube-proxy rules, the `::1` session; no encapsulation inside a fabric link and no pod address on the underlay, the datapath check on every node, no outside-to-outside forwarding (both families, with the forward table off as the control) |
| `<distro>-clustermesh-selective` | Three clusters (the former `<distro>-clustermesh-selective` folded in): A and C name B, B names both and has two nodes. The full-peering default is no longer booted (it cannot sit beside selective peers in one mesh group); nix-unit covers it. KVStoreMesh and global Services follow the edges; pods reach peered pods by address; for A and C a capture on the far node sees no ICMP or UDP packet (a peer's packets are the control); the apiserver placement (two replicas on B), the internal VIP at offset 79 over mTLS from every node, ETP Local withdraws and restores a node's next hop, a peer that is gone is seen not ready, each Relay lists the nodes of its cluster and its peers (D96) |
| `<distro>-cilium-upgrade` | A Cilium patch upgrade under load, from the release just below the org-pkgs default to the default: images staged first, the manifest last, 0 failed requests (D80) |
| `<distro>-edge` | Edge ECMP: entries over every node with a ready backend, the client address kept, replies by the holder, the border guard, the uplink opens nothing to a tunnel address, no state on the border, the MSS clamp, BFD loss (`specs/edge-ecmp.md` §10) |
| `<distro>-join` | A server and an agent on dual-stack netif underlay links (D149): join through the local HAProxy, secrets by role, the link MTU, two machine classes (DP-K19), a reapply under a live cluster, the agent's reboot. rke2 runs `profile = "cis"` with its phases (Pod Security, DNS, the audit log; the former `rke2-cis`). k3s ends with the FRR failure phases: a killed bgpd recovers, a rejected FRR config is refused at reload, a deploy reloads, a full restart, the spine dies (D72; the former `k3s-frr-failure`) |
| `k3s-modes` | A cluster that exists in one netif mode only (N4) |
| `k3s-tailnet-join` | A cluster on the clan's tailnet (`specs/tailnet-services.md` §5, D272, D273): Headscale, a server, a worker and a machine of the tailnet that is no member. Every node Ready with the addresses Headscale gave it; pods across nodes on both families with their own address; no Kubernetes port and no pod for the machine that is no member; a reload, a restart and a deletion of the guard table; a worker that boots while the API is down. Body: `lib/kube-cluster/tests/vm/tailnet-join.nix`; the rke2 twin follows |
| `k3s-tailnet-hostile` | The guards of a cluster on the tailnet under attack (`specs/tailnet-services.md` §8, D273): a tailnet address and a pod address used from the underlay; a machine that is no member announcing a pod range; a pod at the provider's metadata address, etcd and the kubelet; the guard table with empty sets. Each with a control |
| `k3s-tailnet-l7`, `rke2-tailnet-l7` | Cilium's HTTP and DNS rules on a cluster on the tailnet, both families, same node and across nodes (DP-K27): after a restart of tailscaled, its death, a switch that changes it, and the switch that brings D303 (the longest pause between pods is measured, at most 30 s), with a new route, on the direct path and through the relay. Control: with `src_valid_mark` on, IPv4 fails |
| `k3s-tailnet-ha` | Three servers on the tailnet (D272): the third joins with no change on the others and the worker finds it; the first is lost, and the API, writes and pods go on; it comes back into the same cluster |
| `k3s-tailnet-elastic` | Workers made from an image (D280): one joins while requests run and no other machine is told; its user data works for no second machine; it reboots after its token is gone; one that shuts down moves its pods away first and no request fails; one that dies is forgotten by the cluster and by Headscale |
| `k3s-tailnet-elastic-image`, `rke2-tailnet-elastic-image` | The image file of a worker, started by its own loader (D280): it joins while requests run, serves the public address, its disk has grown; after a power cut it serves again |
| `rke2-tailnet-join`, `-hostile`, `-ha`, `-entry-node`, `-elastic` | The same suites with RKE2 (D281) |
| `k3s-tailnet-entry` | Public addresses of a cluster on the tailnet (D274): an entry that is no node, three nodes, a client that knows no tailnet. The client's address reaches the pods on both families; a Service is closed until it says otherwise; a worker dies and comes back while requests run, none is lost, and only the dead worker's own long connections break; a node that learns its entry while FRR still starts |
| `k3s-tailnet-entry-hostile` | That path under attack (D275): the public asking for pods, the API and the kubelet; tunnelled packets from the underlay and from a tailnet machine that is no member; an entry and a worker that turned bad; a worker announcing what it does not own. Each with a control |
| `k3s-tailnet-entry-node` | Entries that are nodes (D277): two of them and a worker, and a provider that takes the addresses from one machine only. The pods of all three answer, with the client's address, and reach the outside with their own node's; the addresses move while requests run; their holder dies |
| `k3s-tailnet-floating-ip` | `floating-ip` with entries that are nodes (D279), against the mock provider: both addresses go to one machine, a quiet time moves nothing, a planned shutdown moves them first, a machine that comes back takes nothing, a dead holder is replaced. Requests run all the time |
| `k3s-tailnet-private` | The pool `private` (D302): a person's device reaches a Service by TCP, UDP and HTTP on both families and the pod sees the device, with the pod on a worker and on the server; every group of people reaches it (D301), a tagged machine, a stranger and an unlabelled pod do not; a pod labelled `tailnet` refuses an outside client of a public Service that asks for `Cluster`. The pod routes and the private ones never drop each other. The gaps of a pod that moves, a holder that is shut down, one that dies, and a restart of tailscaled (numbers: `specs/tailnet-services.md` §6a) |
| `k3s-tailnet-entry-node-hostile` | Such a machine under attack (D278): the public asking for what is inside it and claiming its pods' address; tunnelled packets from the underlay and from a tailnet machine that is no member; a worker that turned bad and uses its right to answer on pods, kubelet and API. Each with a control |
| `k3s-native-lan` | A cluster on a site of kind `lan` (`specs/site.md` §9, D134, D162, D170, D176): three nodes and a machine that is no node on one dual-stack netif LAN. No tunnel link, no FRR, Cilium's native routing with Kubernetes IPAM; one pod block per family per node and direct node routes; pods across nodes on both families with their own address, seen on the LAN unencapsulated; a dual-stack Service through backends on other nodes; pod egress behind the node on both families (the proof "pod IPv4 egress masquerade"); the machine that is no node reaches no pod and no Kubernetes port; an IfState reapply keeps the pod routes; a node's reboot keeps its blocks. Every claim has a control in the suite. Body: `lib/kube-cluster/tests/vm/native-lan.nix`; no rke2 twin yet |
| `k3s-native-hcloud` | A cluster on a site of kind `hcloud` (`specs/site.md` §9, D148, D162, D170, D177): three servers against a stand-in provider that is no service of this repo (a private network that is routed, IPv4 only and has MTU 1450; a source check by the sender's MAC; a public /64 per node; a client on the internet that the private network does not meet). Every node Ready on its private IPv4 and public IPv6 address with exactly the two pod blocks the rule gives, written by the node itself; no tunnel link but the nodes' own for IPv6 (D260), no FRR, no IPv4 route between nodes; pods across nodes on IPv4 by the provider's route per node (the suite writes the routes from each Node's `spec.podCIDR`, as the cloud controller will) and on IPv6 inside the nodes' link, with no such packet on a card; a dual-stack Service on both families; pod egress behind the node's public IPv4 address and with the pod's own IPv6 address; a pod's public address closed to the internet unless the pod is opened; a forged source dropped by the provider on both cards; the MTU on both families; an IfState reapply; a node's reboot keeps both blocks. Every claim has a control in the suite. The stand-in's source check proves that the cluster needs no forged source, not that a real provider checks. Body: `lib/kube-cluster/tests/vm/native-hcloud.nix`; no rke2 twin yet |
| `k3s-native-hostile-lan` | The guards of a cluster on a `lan` site under attack (`specs/site.md` §6, D141, D151, D170, D178): a server, an agent and a machine of the same LAN that is no member, forges addresses and makes itself routes to the pod and Service ranges. No port of a node, no pod and no ClusterIP for it, each with a control; the source filter's own-address rule; the host policy in audit mode. The limits of a LAN are asserted as they are |
| `k3s-native-hostile-hcloud` | The guards of a cluster on an `hcloud` site under attack (`specs/site.md` §6, D132, D151, D173, D178), against the stand-in provider of `k3s-native-hcloud`: a client on the internet at the nodes' public addresses and the pods' public IPv6 addresses, forged sources on the public card, a node that forges another on the nodes' WireGuard link (D260), a server of the private network that is no node, and the host policy in `audit`, in `enforce` and across an agent restart |
| `k3s-native-edge` | Edge ECMP on a site of kind `hcloud` (`specs/edge-ecmp.md` §12, D138, D150, D173, D174, D179), against the stand-in provider: three servers that are each server, border and backend, a floating address per family, a client on the internet. The spread and the client's address on both families, pod egress, a pod at the cluster's own public addresses (D260), a host's open connection to its own pod across a rule change, the closed node ports on the public link, the gate policy, the host policy in `audit` and `enforce` with BGP and BFD up, a drain move, a backend's death and the holder's death with the loss measured |
| `k3s-topolvm`, `k3s-topolvm-extender` | TopoLVM (`specs/topolvm.md` §8; D155, D157, D171, D175, D181): four nodes of a `lan` site: the server without a device class, two agents with a volume group and a thin pool on a spare disk, one whose volume group is missing. `lvmd` is a host unit with a root-only socket and no lvmd pod; a missing group stops `lvmd` with the reason and not the node; a thick claim's logical volume is on its node; a volume that fits one node lands there and one that fits nowhere is pending for lack of free storage; a deleted claim frees its volume only; three pods in a row, each fitting both nodes, follow the free space, and follow it again when it moves to the other node. `k3s-topolvm` (scoring `capacity`): the `StorageCapacityScoring` gate is on in the running scheduler; online expansion; a thin class promises up to its ratio and refuses beyond; a snapshot restores the bytes of its moment and a clone the source's; an `lvmd` restart and a node reboot keep the data. `k3s-topolvm-extender` (scoring `extender`): the TopoLVM scheduler with the gate off; the pod webhook mutates a pod with a claim, its certificate chains to the clan vars CA, no cert-manager API exists. Every check has a control. At the end the volume group holds its thin pool and nothing else |
| `k3s-native-edge-local` | The entry kind `local` on the same site (`specs/edge-ecmp.md` §11, D165, D172): the holder of the floating address serves with its own pods, the client's address kept, nothing built by `edge`; the holder without a pod refuses; the holder's death moves the entry. The NodePort limit is asserted as it is |
| `k3s-native-edge-local-first` | `spread = "local-first"` (D251): the holder's own pod answers every connection while the others' routes are there; without it the others share and the entry stays; a drained holder stops using its own pod before the entry moves |
| `site-gateway` | Two clusters on two sites, linked by their gateways (`specs/site.md` §5, D152, D163, D166, D170, D180): an `hcloud` site of three k3s servers against the stand-in provider, all three gateways, the holder named by a `floating-ip` Lease; a `lan` site of a server and an agent, the agent its one gateway with a card on the internet; a machine of the LAN that is no member; a client on the internet. The stand-in also answers a route hook (`holder`, `move`: a route of the private network to one server and that range as a source from that server only), the seam the provider's API fills in step 7. One WireGuard link and no tunnel inside a site; a standby silent; pods of each cluster reach the other's on IPv4 with their own address, from and to every node; nodes reach nodes and get no node port; only WireGuard between the sites, the same request in clear inside each; IPv6 gets no answer and the link refuses it; the link's MTU, the refusal one byte over, the MSS clamp; a machine that is no member cannot route through the gateway; a forged sender of the other site dropped at the gateway's LAN card, a cloud node's public card and by the provider, with the LAN limit measured; the holder's death (the Lease, the provider's routes and the link move, the loss measured, the old holder returns as a standby); the LAN gateway's death (nothing crosses, each cluster works, the link returns); an IfState reapply. Each with a control |

Beside the areas: `suite-kernel`, the self-test of the verdict kernel
and the suite end (one small machine; every dishonest shape must fail).

| Suite | Proves |
| --- | --- |
| `guards` | The shared guards alone on one forwarding machine (`specs/guards.md` §6; DP-H1, DP-H3, DP-S1, DP-S5) |
| `floating-ip` | The decider with the mock provider: lock, health, hysteresis, outages (DP-K22) |
| `attic` | The server joins its own tailnet tagged; a CI-tagged node reaches the cache port and nothing else; the port is closed off the tailnet; a pull token cannot push; the private cache needs a token; a client substitutes what CI pushed, signed with the var's key; an ephemeral CI node leaves (D121, D122); dev machines push their builds to the dev cache by themselves, CI cannot read it, upstream paths are not re-pushed (D127) |
| `headscale` | Headscale serves its own TLS; a wrong key stays out; the tailnet in both families; a subnet router's routes approved by the policy and forwarded only into the guard group it names; MagicDNS (D102); split DNS keeps the machine's own resolver (D123); a source over the connection rate is dropped while others and joined sessions are not, under nftables (D124); a desktop user makes itself the operator and nobody else (D125); a restricted tag reaches nothing beyond its list and an ephemeral node offline past the timeout is deleted (D126) |
| `headscale-nginx` | Headscale behind the machine's nginx: nginx on 80/443 and Headscale on loopback only, a join and the tailnet through nginx, the DERP relay, a second site on 443, the per-source limit before nginx (D128) |
| `headscale-policy` | The policy the clan's services ask for (D266): tags from the inventory, granted ports only, approved routes, the MTU; and traffic through a relay (D267) |
| `tailnet-peers` | A machine finds its servers by tag (D271): not by name, a new one without a deploy, and the last ones stay through restarts, a reboot and an empty answer |
| `tailnet-headscale-down` | With Headscale's machine off and a relay on another, nodes keep talking and survive reboots, one or two at once; a new machine waits (D268) |
| `headscale-relays` | Two relays: one on chosen addresses beside a web server on the same port (D270), and what happens when a relay is lost, alone and together with Headscale |
| `headscale-state` | Headscale's state (D265): clan-core's `borgbackup` takes the state, and the restore on an empty disk brings a machine back at its address without a new key |
| `headscale-ingress` | Headscale behind an `ingress` instance on another machine (D212): its plain port open to the entry machine only, a join and the tailnet through Traefik, the DERP relay, STUN from the server itself (D196), quiet connections past the read timeout |
| `headscale-front` | Headscale, its `ingress` instance and CrowdSec on one machine (D285, D286): joins, the relay, STUN, four quiet minutes and a restart of Traefik; a scan or SSH guesses close both 443 and 22, not for an address of `never`, not after logins that succeed, not for another sshd; a banned address keeps its tailnet; CrowdSec killed |
| `ingress-host` | Traefik in front of host services with no cluster (D208): a systemd service, a container on loopback and one on another machine, passthrough, two servers and a health check, paths, HTTP/1.1 to 3; certificates over port 80, by DNS (a wildcard) and from a clan var (D211); middlewares from Nix (D213); closed ports and addresses; a new site without a dropped request; the host's own firewall: SSH, mDNS, the limit of new connections (D228) |
| `ingress-gitops` | An instance that reads the whole cluster (D221, D222): a namespace, a domain and routes added in the cluster with no deploy and no restart, Secrets of one namespace only, a namespace that did not join, what the admission rules refuse, joining and leaving by the label |
| `ingress-networks` | One instance with backends on two networks (D218, D223): the shared `site` by default and a VPN by name, each port open to the entry machine on its network only, and nothing sent by the default route while the VPN is down |
| `wireguard-mesh` | A hub, two peers behind NAT and one the hub dials, with IfState, networkd and NixOS's scripts in one mesh (D226): the direct link on a LAN, relaying on and off, ports nobody opened, the LAN behind a peer, who reaches a UDP port (D227), an `ingress` backend over it |
| `mdmesh` | MDMesh's containers behind an `ingress` instance on another machine (D212): closed ports, the first login, the client's address, files beside the app, an upload slower than a minute, a quiet device socket, the console closed to an address whose phone still works (D261), a restart and a reset |
| `ingress-crowdsec` | CrowdSec over two entry machines, an instance each, with the Local API on a third (D187, D195): a scan banned on both, on every path but sshd; IPv6 by /64; a forged client address bans nobody else; bans through a firewall reload, a log rotation and while the Local API is away; the community blocklist, with a stand-in for the Central API (D262); SSH guesses, on the machine that asks for it (D285) |
| `ingress-cluster-logs` | Envoy in a k3s cluster, read by CrowdSec on a machine outside it (D249, D253): a scan is a ban on the server, which has no engine, on both families; a forged client address and a forged log line ban the sender only; what the reader's token cannot read; a new pod, the API server away, the Local API away. Envoy is on the host network |
| `ingress-l4` | TCP and UDP through one instance (D206, D209): one port number as four listeners, quiet sessions, the PROXY protocol and a forged header, TLS passed through beside HTTPS and under a wildcard, a dead server, fragments, what stays closed |
| `ingress-entry` | One k3s cluster on a stand-in cloud, from an entry machine that is no node (D186, D192, D193, D206, D208, D210): a Gateway's sites on both families, the pod gate, what the token reads and cannot, the API's port, new pods, and the API server away. IngressRoute, Ingress and middlewares from Nix (D213), and what the admission rules refuse (D198) |
| `ingress-certs` | cert-manager in the cluster of an instance (D210, D211): a wildcard for the Gateway by its annotation, ACME (Pebble) over DNS (BIND, records only with the token of the clan var); a Certificate by hand from a private CA for an IngressRoute; both made anew with no restart of Traefik; the entry machine reads neither the DNS token nor the issuers' keys |
| `ingress-mtls` | An instance as behind a CDN (D194, D198, D205): `sources` and a client certificate, on a host site, an IngressRoute and an HTTPRoute, by HTTP/1.1, 2 and 3 on both families. No certificate, a forged one, another address, plain text on 80 and 443, objects that would take the certificate away, and the CA deleted |
| `ingress-cdn` | The client behind a CDN (nginx) (D187, D194): what the backend gets of forged headers, a scan banned in Traefik on every site and in the firewall of the other instance, nobody else and never the CDN banned, an IPv6 /64, the rate limit and the dashboard's sources per client, the Local API away |
| `ingress-edge` | `ingress` beside `edge` on one cloud site (D232, D233): three k3s servers that are borders and backends, and an entry machine. Each service at its own addresses on both families, TCP and UDP, neither at the other's; no forged node or pod source reaches a pod of a border; a pod reaches the site at its public address; the border that holds `edge`'s range serves the site when the entry machine dies, and the range moves away from it. |
| `ingress-clusters` | Two k3s clusters behind one entry machine (D208, D215): an instance and an IPv6 address each, and one IPv4 address through a front instance that passes TLS on; tokens, names and the client's address kept apart, a forged PROXY header, a ban through the front, every address of the entry machine at the pod gate, one cluster and the front away |
| `ingress-instances` | Two instances on one machine (D203): a rate limit per client (IPv6 by /64) that is one instance's only, write and idle timeouts, metrics open to a named scraper only, a bad file in one instance, one stopped, one killed |
| `monitoring` | Scrape allowances and pushes from pods (DP-K20, DP-K24); tiers A and B: every exporter, the nodes' Cilium, Hubble and etcd ports, the kubelet and API metrics with a certificate that lists nothing, no Alertmanager gossip (D97) |
| `monitoring-tailnet` | The same over the clan's tailnet (D284): every job up on machines found by tag, no exporter open to another machine of the tailnet, and none to the server either once the node's own table forgets it; pods push over both families; an elastic worker is watched with no deploy; the server after a reboot |
| `tailnet-people` | People on the tailnet (D301): a super-admin's, a developer's and a stranger's device against SSH, each other, the API and Grafana, on both families; the server's own table without the policy; a developer's certificate against Secrets, roles, nodes, other namespaces and pods that own the node; Grafana by name on the tailnet and another page on the public address; the role by the owner of the device, 403 for a person without one and for a machine, forged headers, a local user of the server, the helper stopped; a deleted device; a name that moves |
| `remote-builder` | Trust modes, own sshd per instance, hardening, the slice (DP-B1 to DP-B4) |
| `suite-kernel` | DP-T2, DP-T7: zero verdicts, a verdict without a control, a dead control, a gap, a failed fact, a wrong pending list, an empty `soft_checks` block and each kind of daemon abort fail a suite, also an abort read before a machine stopped; a partial run forgives only what a skipped phase holds |
| `host-tuning` | Sysctls, preemption, per-link settings and CAKE on booted machines; a reapply keeps a claimed CAKE and clears an unclaimed one (DP-H4) |

### 4.2 Fabric (`services/routed-fabric`)

| Suite | Proves |
| --- | --- |
| `routed-fabric` | Two spines, three leaves on netif underlays: allocations, handshakes, BFD, RIB equals FIB, next-hop-self, no leaf transit, MTU, spine failure and restore, no-op reload; the hop bound (TTL matrix), per-flow ECMP, relay without conntrack, a path-checked drain, a deploy does not drain |
| `hostile-fabric` | Link contracts and the guard (D73); no leaf transit, the reload loop, a route flood; fail closed: no guard table means FRR does not run, no BGP route, unreachable with a LAN default route, no start limit, a boot without the guard (D75) |

### 4.3 netif and modes (`services/netif`, `services/modes`)

Authority: `specs/netif.md`.

| Suite | Proves |
| --- | --- |
| `netif` | Static links, VLAN, bond, bridge, multi-instance, live apply and restore, tools; a NIC found by MAC or udev path; a missing NIC fails loudly |
| `netif-dhcp` | dhcpcd under netif: leases, prefix delegation, flaps, DNS |
| `netif-hotplug` | A NIC that arrives and leaves at run time |
| `netif-guard` | The lockout guard: keep, roll back, override |
| `netif-transaction` | The one network transaction with DHCP links (N51) |
| `netif-owners` | Foreign owners beside IfState: Docker, Podman, Tailscale, iwd on one host; a VM host's bridges and guest ports; the ownership registry |
| `netif-hostile` | Hostile neighbours (§3) |
| `netif-modes` | NetworkManager mode and IfState mode on one machine; iwd owns Wi-Fi in both modes |
| `netif-desktop` | A desktop specialisation |

### 4.4 Router (`services/router`, `lib/gateway`)

Authority: `specs/gateway.md` §5.

| Suite | Proves |
| --- | --- |
| `router` | The router service: zones, WAN, prefix delegation; then hostile actors against it on the same boot |
| `gateway-wan` | The WAN link: MAC override, VLAN 0 |
| `router-kube` | A router that is a kube node; a fabric zone's host is `world` (H21, D79); pod egress leaves masqueraded; no NodePort on the WAN address (D69, D71) |

## 5. Static checks

All in `checks`, all without a VM.

| Check | Proves |
| --- | --- |
| `checks.treefmt` | Formatting and lint |
| `checks.nix-unit-<suite>` | The nix-unit tests, one derivation per suite (they run in parallel) |
| `checks.coverage` | Every service has a nix-unit suite that runs tests; no test leaf is mistyped (DP-T4) |
| `checks.contract` | Every clause has a proof and a status; a `proven` clause names a suite that exists and has a mapped verdict or a check; a verdict id cited in a proof cell is mapped to that clause; every verdict id has a clause; every verdict has a control or is listed as owing one (DP-T1). A cited `*_OK` marker exists; a `proven` proof cell that names a suite cites an id or a marker; no Today cell waits for a run. Runs its own self-test: fifteen wrong trees must fail |
| `checks.version-gate` | The versions table of `upstream-facts.md` equals the pins (DP-T6) |
| `checks.lock-sync` | `flake.lock` and `devenv.lock` pin one nixpkgs |
| `checks.spec-headings` | Section numbers of `SPEC.md` and `specs/*.md` ascend |
| `checks.router-prefix` | The router's prefix hook renders its tables from a sample configuration |
| `checks.frr-conf` | The build-time `vtysh --dryrun` check rejects a bad `frr.conf` |
| `checks.netif-guard-logic` | The decision table of netif's guard |
| `checks.floating-ip-contract`, `checks.floating-ip-decider` | The provider contract against the mock; the decider's rules (clock, anchor, failed move, provider output) with controls |
| docs and deck builds | The site and the slides build |

`check` fails on dangerous evaluation warnings (org-pkgs
`evalWarnings.deny`).

One whole machine configuration per service evaluates clean (DP-T5):
`test_configClean` in each service's `eval-tests.nix`
(`tests/config-clean.nix`). No failed assertion, no dangerous warning.
It runs inside `checks.nix-unit-<suite>`, so CI has it. Every suite evaluates
before a merge by `vm-test --check`, a local gate stated in the PR
(owner, P5): one suite needs 2 to 7 GiB, too much for CI.

## 6. Not tested

Old text named these. No suite exists. Each is `planned` or `built`
without proof.

| Item | Decision | State |
| --- | --- | --- |
| GitOps handoff (second field manager, strict no-op) | D40 | no suite |
| PKI rotation and the rotation runbooks | none | no suite |
| Control domain (hub, spokes, mirror Services, read-only credential) | D30, D38, D43 | not built |
| Fake-CCM, `cloudController` | none | not built |
| Artifact matrix (three minors) | D34 | lives in external-systems/pkgs |
| A VM "network-facts suite" and a consumer nix-topology build | D57 | nix-unit only; no wrapper in this repo |
| A separate "fabric-topology" and "bgp-ecmp" suite | D33, D56 | folded into `routed-fabric` and `<distro>-data-plane` |
| NAT site, outbound-only keepalive | D47 | built, no suite |
| ClusterMesh between rke2 clusters under CIS | D79 | built, never booted |
| ClusterMesh placement `workers` and `labels` on booted clusters | D60 | nix-unit only (`all` and `voters` are booted) |
| Upstream `kubernetes` distro, MCS-API | D23 | not built |
| A pod that forges namespace labels (review 2026-12-08, B9) | none | read only: Cilium sanitises `io.cilium.k8s.namespace.labels`; no probe, no fact on the facts page |

## 7. How to run

The shell is devenv. Outside it: `devenv shell -- <cmd>` or
`nix run .#vm-test -- ...`.

| Step | Command |
| --- | --- |
| Static gate | `git add -A`, `fmt`, `check` |
| List suites | `vm-test --list` |
| Evaluate one suite | `vm-test --check <suite>` |
| Run one suite | `vm-test <suite> --remote --quiet` |
| Reprint its summary | `vm-test --summary <suite>` |
| Run all | `vm-test --all --remote --rebuild --quiet` |
| Continue an interrupted run | add `--resume` |
| Run some phases | `VM_PHASES='H16|DHCP' vm-test <suite> --remote --rebuild` |

- `git add` new files before any evaluation. Nix reads the git tree.
- `vm-test` takes one suite per call. Evaluate one suite per process:
  all in one process needs about 3 GB per suite.
- `vm-test --check` does not run the test driver's lint. Lint errors
  show at run time as "(preparation)".
- Suites run on euc-hel-0 (`--remote`).
- Results: `.vm-tests/<suite>/{build.log,summary.txt,result.txt}`
  (gitignored). Read the summary first; open the log only where it
  points.

| Result | Meaning |
| --- | --- |
| `PASS` | Booted and passed in this run |
| `PASS(!)` | Failed beside other suites, passed alone. A pass with a warning: timing-sensitive under load |
| `CACHED` | The result was in the store. Nothing booted. Not a pass of this run; add `--rebuild` |
| `FAIL` | The build did not exit 0 |

Limits (owner-approved; raising them needs the owner's yes):

| Limit | Value |
| --- | --- |
| Per suite | 96 GiB, 36 vCPUs |
| Per VM | 16 GiB, 8 vCPUs |
| Parallel budget (`vmTests.parallel`) | 24 vCPUs, 96 GiB; largest suite first |
| Timeout | 45 minutes |

## 8. Faithful refactors

A refactor of suites (subtests, shared bodies, rewrites) must change
nothing.

1. `nix run .#suite-snapshot -- BASE` before editing (in a separate
   worktree).
2. `nix run .#suite-snapshot -- AFTER --pin BASE` after.
3. `nix run .#suite-compare -- BASE AFTER`: every node derivation and
   every normalized test script is equal.
