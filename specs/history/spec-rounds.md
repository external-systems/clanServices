History. Not the contract. The contract is `specs/data-plane-contract.md` and the area files.

# Kubernetes cluster clanServices — Full Specification (agent edition)

Single dense contract for agents; `documentation/` (MkDocs) is the human
record. **Same spec, two renderings — edit both together.** This file is
both the *target contract* and the *status authority*.

**Round 73 (2026-11-28): the integration of the one-shot PR (waves 3
and 4 of the round-61 target design, rounds 69 to 72, merged into one
branch) and the schema reset.** One commit per topic:

- **The guard proves reachability, not every path (netif N25/N51).** A
  link with `required = false` is exempt in full; a family's paths out
  (static gateways, defaults, DHCP leases of required links) pass when
  one of them works. A dual-WAN router with one dead WAN commits a
  deploy; both dead exit 4 and nothing is touched. Proof:
  `checks.netif-guard-logic` (both up, one dead, both dead),
  `gateway-dual-wan`.
- **N16 and G31 agree.** netif empties the PD file only after a
  delegation was seen in this boot; the hook's R23/R24 cases match that
  (absent across the boot window; empty after a seen prefix).
- **The Jool units start no network transaction.** `nat64-jool` and
  `clat` keep `After=` and `PartOf=ifstate.service` (an apply re-runs
  them, so a namespace made again gets its guard and instance back) but
  lose `Wants=`: since N51 `ifstate.service` is the whole transaction,
  and a restart of a translator must not run one. nix-unit
  `test_unitsRetry` (`joolStartsNoApply`).
- **The router side of the fabric origin; H21 on every node (G32
  closed).** The router service exports the static networks of its
  zones with `fabric = true` as `fabric_origin.prefixes` (D77);
  routed-fabric originates them from that member only and every member
  routes them there. The router no longer translates a fabric zone's
  flows towards the fabric, and `fabricSource` is deleted (it had no
  job left). A zone's host keeps its own address on every node, so
  Cilium sees `world` everywhere. `router-kube` "H21": the other node is
  a verdict now (an unlabelled pod on beta refuses the home client),
  with its control (beta sees the client's own address on the way to
  its labelled pod). nix-unit `test_node` (`untranslated`),
  `test_fabricOrigin`.
- **D79 The fabric origin is an allowed source; ClusterMesh
  under CIS.** The networks a cluster's fabric carries for a service
  (`fabric_origin`, a router's fabric zones) join the members and the
  pods as allowed sources of a Service front, derived from the
  exports (no hand copy into `nodePorts.allowedSources`). The default
  ranges of a Service without its own stay the members and the pods. The backends
  still need `clan.lol/outside=allow`. Under rke2's CIS profile the
  bundle adds the CiliumNetworkPolicy `clan-clustermesh-apiserver`
  (the ClusterMesh API Service's own ranges and the node entities, on
  the etcd port), because the profile's kube-system policy admits
  kube-system only. Proof: nix-unit `test_serviceSourcesFabricOrigin`
  (k3s), `test_cisMeshPolicy` (rke2); `router-kube` "H21" (admission
  takes the zone's networks, refuses an undeclared range).
- **The schema reset (H9; `specs/target-design.md` §6 "last").** Every
  export and fact schema is version 1: `node_transport`, `kube_cluster`,
  `routed_fabric`, `netif`, `nat_gateway`, `router`, `fabric_origin`,
  `clan.networkFacts` and netif's guard manifest. A consumer accepts 1
  only. The history below keeps the old numbers.

**Round 72 (2026-11-28): the gateway part of the one-shot PR (waves 3
and 4 of the round-61 target design: `specs/design-gateway.md` §8 rows
5 point 2 and 6, row 8 and the `nat-gateway-failover` speed-up).** One
commit per step. The contract is `specs/gateway.md` (round G14):

- **G31** the router's prefix hook tells "no answer yet" (no PD file,
  the first 120 s of uptime) from "the delegation is lost" (an empty
  PD file, written by netif N16 as amended); a static timer rechecks at
  125 s. `hostile-router` R23, R24.
- **Suites:** `nat-gateway-failover` (37 min) is split into
  `nat-gateway-failover`, `nat-gateway-withdraw` and `nat-gateway-loss`
  (one file, every phase and bound kept), which run side by side.
- **G33** the NAT64 health beacon is inside the gateway's `pool6`
  (`<pool6>::192.0.0.170`, a DNAT to CoreDNS on `fd64::1:5364`), so an
  answer proves the `pool6` route works; the role option `address` is
  gone. Probe P4 ran first (`nat-gateway-kube`, VERIFIED-VM).
- **G32** zones reach the fabric by one option: `zones.<name>.fabric`
  replaces `unzoned.zones`, `unzoned.source` is `fabricSource`. H21's
  contract with kube (`specs/target-design.md` §3): the label
  `clan.lol/outside=allow`; a fabric zone's host keeps its own address
  towards the router's own pods (Cilium sees `world`). **Design
  change:** the draft translated every zone flow to the router's fabric
  address, a cluster member, which H21 cannot refuse. Towards other
  machines that translation stays (the fabric carries the router's own
  sources only): H21 does not hold there until routed-fabric carries a
  router's fabric-zone networks (open, not scheduled). `router-kube`
  phase "H21" (control: labelled pods on both nodes answer; verdict:
  the router's unlabelled pod refuses; the other node: `info`).

**Round 71 (2026-11-28): netif steps 5 to 8 of the round-61 target
design** (`specs/design-netif.md` §8.6 to §8.9; contract
`specs/netif.md` N51 to N53, N16, N25, N31, N36):

- **N51 one network transaction.** `ifstate.service` runs
  `netif-apply` on the generation's bundle: apply, DHCP, DNS, check,
  roll back, in program order. A new network configuration must prove
  itself, or the last good one stays (never back to the failed one);
  a bundle that failed while the last good one passed is marked bad.
  `guard.replaces` is the one-shot override of a planned renumbering
  (owner decision O5). `checks.netif-guard-logic` tests the decision
  table. **Every deploy re-proves the network: a deploy during an
  outage exits 4, also one that changed nothing in the network.**
- **Unit renames that other areas' suites read.** `netif-dhcpcd-<if>`
  is the template `netif-dhcpcd@<if>` (escaped: `netif-dhcpcd@wan\x2d0`);
  `netif-guard.service` is gone (read `/run/netif/guard/status.json`,
  `"outcome": "committed"`, and the result of `ifstate.service`). A
  restart of a dhcpcd client no longer starts an IfState apply.
  `links.<n>.requiredForOnline` is `links.<n>.required`.
- **N16** the delegated-prefix file has three states: absent (no
  delegation in this boot yet), empty (lost), lines (the delegation).
- **N52** one manager per boot: a switch into another mode's
  configuration is refused before any unit is touched; guard state is
  per mode; `netif-status` names the owner of every link (`UNOWNED`).
- **N53** `arp_ignore = 1`, `arp_announce = 2` on every declared link
  (owner decision O6; H19 in `netif-hostile`).
- **Suites.** `netif-transaction` (new, from the probe
  `netif-probe-tx`); `netif-guard` rewritten (H21, H22 verdicts with
  controls); the transaction also turns RAs off on undeclared, unowned
  links (`netif-hostile` H20 control).

**Round 70 (2026-11-28): kube steps 5 to 9 of the round-61 target
design, and two speed-ups of the kube suites (D78).** Waves 3 and 4 for
the kube services (`specs/design-kube.md` §8 items 5 to 9):

- **Join tokens carry the CA pin (step 6, S12).** Both tokens are
  `K10<ca-hash>::server:<64 hex>` and `K10<ca-hash>::node:<64 hex>`; the
  pin is the PKI's `ca-hash`, the SHA-256 of the root's DER. A joining
  node verifies the servers' CA before it sends its secret; a wrong pin
  fails closed. A server records the hash of its server token after a
  good start and refuses the next start with data when the var changed
  (T4, unit `<distro>-<instance>-token-stamp`), naming `token rotate`.

- **Pods refuse the outside (step 7, S3, O2, H21).** One
  CiliumClusterwideNetworkPolicy, `clan-outside-to-pods`, in the
  bootstrap bundle: `ingressDeny: fromEntities: [world]` for every pod
  that is not labelled `clan.lol/outside=allow`, itself or through its
  namespace. Everything else stays default-allow. It is the guard on a
  link that is a Cilium device, where eBPF hands a packet to a local pod
  before netfilter sees it; the kube table (D74) still guards the other
  links. A fabric member outside the cluster and a host of a router zone
  with `fabric = true` are `world`. The ClusterMesh API server's pods
  carry the label (peers dial them before the mesh knows them; mTLS
  guards the port). Option `outsideIngress.policy` (default true).

- **Service fronts by source (step 8, S5, S6, H22).** Cilium judges a
  Service's `loadBalancerSourceRanges` on every front
  (`bpf-lb-source-range-all-types`). The admission policies
  `clan-service-sources` refuse type NodePort, `externalIPs` and ranges
  outside the members, the pods and `nodePorts.allowedSources`, and give
  a LoadBalancer Service without ranges the members and the pods. The
  ClusterMesh API Service is type LoadBalancer with ranges on every
  exposure mode; on node-port exposure its class is `clan.lol/node-port`
  and `cilium-dbg status` replaces `cilium clustermesh status`. To expose
  a workload: its source in the ranges and its pods labelled.

- **The init decider (step 5, S13, T2).** Every member runs a state
  beacon (`data`, `joined`, `empty`; socket activated, servers only). The
  `clusterInit` server without data founds only when every other member
  says `empty`; a member that remembers the cluster, also one whose server
  is stopped, makes it refuse. A wiped init server rejoins: `kubectl
  delete node`, then the marker `rejoin-<instance>`. Agents are asked too:
  a one-server cluster that lost its disk is not founded again over its
  agents. Suite `<distro>-decider` (new; the `ha` suite was split).

- **Pod Security, audit, `rke2-cis` (step 9, S15, O4).** Every namespace
  enforces `baseline` unless labelled (warn and audit `restricted`,
  `kube-system` exempt): one admission configuration file per server, k3s
  `kube-apiserver-arg`, rke2 `pod-security-admission-config-file`. The API
  server writes a rotated `Metadata` audit log (option `audit.enable`).
  rke2 `profile` is `null` or `"cis"`, proven by the new suite `rke2-cis`.
  `configOverrides.kube-apiserver-arg` is merged after the service's flags.

- **Suites.** New: `<distro>-decider` (the `ha` suite split in two, so
  the long rke2 run halves and both parts run side by side), `rke2-cis`.
  Folded: `<distro>-join-netif` into `<distro>-join` and
  `<distro>-data-plane-netif` into `<distro>-data-plane`; both now run on
  a netif underlay with every check of both variants (the bare IfState
  fixture proved no mechanism of its own). k3s and rke2 stay separate
  suites.

| ID | Was | Now | Proof |
|---|---|---|---|
| D78 | Join tokens without a CA pin (a joiner trusted the first CA it was served); a changed token var failed every server later | Tokens with the root's pin; a token stamp | `k3s-hostile`, `rke2-hostile` K34 (control: the pin is the root that alpha serves on `/cacerts`); `<distro>-single` "a changed server token var is refused"; nix-unit `test_tokensCarryCaPin`, `test_tokenStamp` |
| D78 | An outsider reached a pod through a link that is a Cilium device, and a fabric member outside the cluster reached a pod on a kube spine (nft never saw either) | `clan-outside-to-pods`; the label `clan.lol/outside=allow` opts in | `<distro>-hostile` K05d, K06d, K05v, K11f (controls K05o: the labelled pod and the labelled namespace answer on the same path; K11o); every clustermesh suite; nix-unit `test_outsidePolicy` |
| D78 | A NodePort answered a fabric member outside the cluster (also the ClusterMesh API's); a Service could answer every source | Ranges on every front; admission refuses the rest and fills the default | `<distro>-hostile` K08, K10n, K13, K17, K18, K11u (controls K13m, K13p, K17m, K18: `web` admitted with the default ranges, K11o/K13a: mallory inside the ranges reaches the labelled backend); `<distro>-clustermesh-nodeport` (type LoadBalancer, the ranges, `cilium-dbg status`); `<distro>-data-plane` (the foreign router through ranges and labels); nix-unit `test_serviceSources`, `test_serviceSourcesFromMembers`, the mesh exposure tests |
| D78 | The first-server guard took "connection refused" on every API port as "no cluster": a peer whose server was down looked empty (K-A3); agents were never asked; the only remedy was moving `clusterInit` | The state beacon and the decider; rejoin by marker | `<distro>-decider` (beacons, refusal with a peer's server stopped, silent members, empty members, the found marker, a real wipe that refuses and then rejoins with the first cluster's data); `<distro>-hostile` K28, K28a (control: alpha reads beta's `joined`); nix-unit `test_initDecider`, `test_clusterInitInConfigOnly` |
| D78 | Any pod spec was admitted (privileged, host network); no audit log; rke2 `profile` took any string and no suite ran `cis` | Pod Security `baseline` by default; a metadata audit log; `profile` is `null` or `"cis"` with a suite | `<distro>-hostile` K50 (controls K51, K52), K53, K54; `rke2-cis`; nix-unit `test_podSecurityAndAudit`, `test_profileEnum` |

**Round 69 (2026-11-28): fabric steps 4, 6 and 8 of the round-61
target design, and the fabric origin (D77).**
`specs/design-routed-fabric.md` §8.3, §8.5, §8.7, §3.12; the speed-up
fold of `routed-fabric-netif` into `routed-fabric`:

- **Transit tunnels (owner O1, H11).** `border.transit.<upstream>`
  declares a tunnel on the owner; the upstream end is derived. A tunnel
  is its own WireGuard link `rt…`, outside the fabric: no BGP, no
  transfer prefix, an `outside` interface in `node_transport` (a Cilium
  device, never trusted by the kube guard, reverse-path accept or
  firewall matrix). The owner takes 0/0 from it and lets only owned
  destinations in; the upstream end's ACL is the owned prefixes, its
  guard keeps our own sources out of it, and it forwards. Replies from
  an owned prefix leave by the tunnel (a policy table, `return`). TCP's
  MSS is clamped to the tunnel. `externalTransit`, `sourceReturn*` and
  `border.forwarding` are gone; forwarding is derived (spine, or the
  upstream end of a tunnel). A border needs `upstreamPeers` or a
  tunnel (A1); without a session it warns (H5).
- **Keys per link (design §3.9).** Every adjacency end and every
  tunnel end has its own WireGuard key pair; the machine key is gone.
  Every link has a preshared key, a shared clan-vars secret held by
  its two ends only (the service's first shared secret; the defence
  against record-now-decrypt-later, A6). One link's keys rotate alone:
  regenerate, deploy both ends; the member's other links stay up (I16).
- **Consumption by pool (design §3.11).** Members consume the others'
  loopbacks as host routes out of the loopback pools; a member that
  joins changes only its spines. Origination stays exact.
- **One fabric suite.** `routed-fabric-netif` is folded into
  `routed-fabric`, which now runs on the netif underlay with the phases
  of both (`NETIF_UNDER_FRR_OK`, `ROUTED_FABRIC_OK`).
- **Fabric origin (design §3.12; closes G32's open point).** A service
  publishes `fabric_origin.prefixes` for its machine (a router: its
  fabric zones' networks); the member originates them, its spines take
  them from it only and exactly, every member consumes them. A fabric
  zone's host then keeps its own address on every path and the router
  can stop translating it (gateway side, integrator), so H21 holds for
  pods on other nodes too.

| ID | Was | Now | Proof |
|---|---|---|---|
| D77 | A transit link was a fabric adjacency with a 0/0 ACL, exempt from the guard, a Cilium device the kube input rules trusted; `border.forwarding`. One WireGuard key per machine, no preshared key | a transit tunnel is its own outside link, derived on the upstream end, three guard rules, MSS clamp. A key pair per link end and a preshared key per link. Every loopback consumed by pool | `routed-fabric-transit` T00..T08 (`ROUTED_FABRIC_TRANSIT_OK`); `hostile-fabric` P3, P3b, P3c, P3d with controls; `hostile-fabric` Z1..Z3 (fabric origin); nix-unit `test_transitEndsDerived`, `test_transitGuardAndTransport`, `test_transitAssertions`, `test_return*`, `test_keysPerLink`, `test_memberJoinTouchesSpinesOnly`, `test_fabricOriginCarried`; `hostile-fabric` F12..F16 unchanged |

**Round 68 (2026-11-28): wave 2 of the round-61 target design for
netif (steps 2 to 4) and the gateway (steps 4 and 5).** One PR, one
commit per step (`specs/design-netif.md` §8.3 to §8.5,
`specs/design-gateway.md` §8 rows 4 and 5). The contracts are
`specs/netif.md` and `specs/gateway.md`:

- **Test tooling.** `VM_PHASES='word|word' vm-test <suite> --rebuild`
  runs only the named subtests of any suite (an impure evaluation; the
  suite derivation is unchanged without it); `soft_checks` collects
  independent failures (`documentation/docs/reference/testing.md`).
- **N48** router advertisements only where declared: `ra` defaults to
  false, the kernel's `default` scope takes none, an `ra` link takes a
  prefix and (only when it may own the IPv6 default and has no static
  gateway) the default router, never route information, an MTU or a
  low hop limit.
- **N49** evaluation checks (design §3.9): gateways and route gateways
  inside the link's subnets, no network or broadcast host address, one
  deploy-target instance, an sshd port open on the deploy link (errors);
  a guard with nothing to test, links with the firewall off (warnings).
- **N50** DHCP is untrusted input: no lease routes (options 33, 121,
  249) without `dhcp.classlessRoutes`, never a lease MTU, lease DNS
  only on a default-owning link or with `dhcp.dns`; a hot-plug link's
  DNS is no default route while a declared link has DNS.
- **G29** (`specs/gateway.md`) the router's table and the NixOS
  firewall render from one value per link (`wanPorts` now connects);
  ICMP by type with the echo rate ahead of the connection tracking; a
  router needs a zone; the service /64 alone runs the prefix hook;
  links come up after the tables.
- **G30** the router's prefix hook takes only a delegation it may use
  (global unicast, /32 to /64, not its own, at most 8) and runs in a
  sandbox.
- **Fabric fix.** routed-fabric keeps one `kube_cluster` record per
  cluster name: every member exports the same facts, so a cluster with
  two members rendered its `neighbor ::1` block (and every per-cluster
  list) twice (nix-unit `test_ciliumNeighborOnce`).

| ID | Was | Now | Proof |
|---|---|---|---|
| G30 | The hook put any word of netif's file that parsed as a prefix into its sets (`::/0` dropped all WAN IPv6), as root with no sandbox | Validation (I20) and the lib/gateway sandbox | `hostile-router` R18 (control: the hook refused each rogue prefix), `router`; nix-unit `test_hookSandboxed` |
| G29 | `wanPorts` reached one of two firewalls; every ICMP type accepted, an echo flood answered in full; a router without zones rendered broken nft; a service /64 without an advertised zone had no hook | One value for both firewalls; ICMP by type, a rate ahead of `established`; I23; `hookWanted` | `hostile-router` (R17, R19, R20 with controls, P5), `router`, `router-kube`; nix-unit `test_bothFirewallsAgree`, `test_wanPortsBothFirewalls`, `test_icmpAndRedirects`, `test_noZones` |
| N50 | A lease installed its option-121, 33 and 249 routes and an MTU on its routes; any DHCP link's server became DNS for all names | A closed list per link, opt-ins `dhcp.classlessRoutes` and `dhcp.dns`; DNS scope explicit | `netif-hostile` (H09–H13, H18a–c, each group with a control), `netif-dhcp`, `netif-hotplug`; nix-unit `test_dhcpOptionPolicy`, `test_dhcpOptInsNeedDhcp` |
| N49 | A wrong gateway, a network address, two deploy targets or a closed sshd port on the deploy link reached the machine | Build errors (warnings for an empty guard and a closed-off firewall) | nix-unit `test_gatewayChecks`, `test_routeGatewayChecks`, `test_networkAddressRejected`, `test_twoTargetHostsRejected`, `test_deployLinkOpensSsh`, `test_checkWarnings`; `netif-vmhost` (guest port `gp(1`) |
| N48 | Every link took router advertisements, beside a static IPv6 gateway too; a guest port, a VLAN parent or a member took them | Only links with `ra = true` and hot-plug links; there no route information, MTU or hop limit | `netif-hostile` (H02, H03, H04, H15, H16a–d, H23 and the RA survey, each with a control), `netif`, `netif-dhcp`, `netif-v6only`, `netif-hotplug`, `router`, `hostile-router`, `gateway-wan`; nix-unit `test_raOffByDefault`, `test_raOptIn`, `test_raOnMember`, `test_dhcp6NeedsRouter` |

**Round 67 (2026-11-28): kube steps 3 and 4, a fabric always, typed
options, HAProxy on loopback, one firewall matrix (D76).** Wave 2 of the
round-61 target design for the kube services (`specs/design-kube.md`
§8 items 3 and 4):

- **Manual-address mode is gone.** `network.fabric` is required (no
  default); `network.ipv4`, `network.ipv6`, the `eth0`/1500 guesses and
  the "bgp needs a fabric" and all-or-none posture assertions are
  deleted. A member without a `node_transport` export is an eval error.
  A one-machine cluster is a one-machine fabric. The kube guard table
  (D74) is rendered on every member.
- **Typed options (K-A7).** `domain` is a DNS name; the pod, Service and
  fabric-pool CIDRs use the `lib/ip.nix` prefix types.
- **Parity (K-A8).** A distro's own options (rke2 `profile`) and the new
  `firewall` group are cluster-level: every machine of every role must
  agree.
- **The READMEs evaluate (H7, K-A4).** Both quick starts are a
  one-machine `routed-fabric` instance plus the cluster; the inventory
  lives in `services/<distro>/tests/readme-inventory.nix`, the README
  shows it verbatim, and `test_readmeQuickStart` evaluates it with no
  failed assertion of the services.
- **HAProxy fronts on loopback** (§6.6). The kubeapi name resolves to
  `127.0.0.1` and `::1`; every server line pins `source` to the node's
  fabric address. An rke2 agent's supervisor front takes port 9345 (its
  tunnel, which `kubectl logs` and `exec` ride, dials the servers on the
  port of its join URL).
- **One firewall matrix** (§6.12, `lib/kube-cluster/firewall.nix`):
  `api` 6443 (servers; members and pods), `supervisor` 9345 (rke2
  servers; members), `kubelet` 10250 (every node; servers, pods only
  with `firewall.kubeletFromPods`), `cilium-health` 4240 (every node;
  members), `etcd` 2379, 2380 (servers; servers). No row for the fronts
  or 2381; `trustedInterfaces` for `cilium_host`/`cilium_net` is gone.
  A pod reaches the API on a server and nothing else of a node.

Not in this round (later kube steps): the state beacon and decider
(step 5; until then the `ha` suite's "peers refuse" phase uses a test
port the peers reset), CA-pinned tokens (step 6), the outside-to-pods
policy (step 7), Service fronts by source (step 8), Pod Security (step
9).

| ID | Was | Now | Proof |
|---|---|---|---|
| D76 | Manual addresses beside the fabric (unbooted, `eth0` pinned, an unguarded firewall branch); untyped CIDRs and domain; `profile` outside parity; a README that failed its own assertion; HAProxy fronts on the node addresses, open to members and pods; the kubelet and 4240 open to pods; 2381 open to servers; Cilium's host links trusted | `network.fabric` required; typed options; parity for distro options; README evaluated; loopback fronts with `source`; the matrix; no trusted link | `k3s-hostile`, `rke2-hostile` (K20, K21: `[6443]` on a server, nothing on an agent; K27: loopback binds, a member and a fabric leaf outside the cluster do not reach a front, each with a control; K41, K42); `<distro>-single`, `<distro>-join`, `<distro>-ha`, `k3s-data-plane`, `k3s-clustermesh`; nix-unit `test_firewallMatrixRows`, `test_firewallBySource`, `test_firewallRenderMatrix`, `test_readmeQuickStart`, `test_typedOptions`, `test_fabricRequired`, `test_profileParity` |

**Round 66 (2026-11-28): fabric steps 3, 5 and 7, options and filters,
link hardening, fail closed (D75).** Wave 2 of the round-61 target
design for routed-fabric (`specs/design-routed-fabric.md` §8.2, §8.4,
§8.6):

- **Typed options.** `ipv4`, `ipv6`, the pools, `ownedPrefixes`,
  `extraPrefixes` (renamed from `extraAllowedIPs`: it is a route, an ACL
  entry and a contract entry) and an upstream's `address` are typed; an
  `acceptedPrefixes` entry is asserted to be a prefix with optional
  `ge`/`le`. `firewall.trust` is gone: the fabric is never a trust
  zone.
- **A pinned loopback lies in its pool** (A5). New member-uniform
  `loopback6Pool` for pinned IPv6 loopbacks (the generated ULA cannot be
  known in advance). The guard's fabric set is the pools and nothing
  else: a member that joins changes no other member's table.
- **`node-bgp` is owner-only in the fabric** (R-A5): only the owner may
  originate the pool, so a spine imports it from the owner's link only,
  no other member's WireGuard ACL carries it, and a non-owner's Cilium
  session cannot hand it to FRR. Consumption is unchanged.
- **Bug fixed on the way:** the `kube_cluster` export carried
  `owner = null` for every pool (`resolvePools` keeps blocks and
  selector only), so the fabric never knew a `node-bgp` pool's owner.
  The export now takes the owner from the declared pool (nix-unit
  `test_nodeBgpOwnerExported`; `k3s-data-plane` "node-bgp owner-only
  delivery" failed without it).
- **Owned prefixes** are no shorter than /8 or /16 and overlap neither
  the fabric's pools nor a cluster's pod or Service CIDRs (A3, A4). A
  warning names a pool in a private range on a DHCP underlay (A7).
- **Link hardening.** Fabric links take no redirect, source route or
  router advertisement (IfState per link, the netif N47 baseline plus
  `accept_ra = 0`); every member sets `arp_ignore = 1`,
  `arp_announce = 2` (`mkDefault`, the same values as netif's later
  baseline, H16). On a member with a Cilium neighbor only root may open
  BGP on the loopback.
- **Fail closed.** The fabric's pools are `unreachable` in the main
  table (metric 4294967000) until BGP or a link says otherwise. The new
  suite `routed-fabric-fail-closed` boots a member without its guard:
  no routing daemon, no BGP route, "No route to host", and FRR starts
  by itself when the table loads.

Not in this round (later fabric steps): transit tunnels, `border.transit`
and the removal of `externalTransit`, `sourceReturn*` and
`border.forwarding` (step 4); keys per adjacency (step 6); consumption by
pool (step 8).

| ID | Was | Now | Proof |
|---|---|---|---|
| D75 | Untyped addresses; pins anywhere, so `F` listed every member; any cluster member could originate a `node-bgp` pool into the fabric; `firewall.trust`; ARP answered for the loopback on the underlay; a withdrawn fabric route fell to the default route | typed options, pins in pools (`loopback6Pool`), `F` = the pools; `node-bgp` owner-only; no trust option; link sysctls and ARP keys; root-only BGP on the loopback; unreachable aggregates | `hostile-fabric` F20, F20c, F21, F21b, F26, F27; `routed-fabric-fail-closed` (`ROUTED_FABRIC_FAIL_CLOSED_OK`); `k3s-hostile` K43, K44; `k3s-data-plane`, `k3s-join`, `k3s-frr-failure`, `routed-fabric`, `routed-fabric-transit`; nix-unit `hardening.*` |

**Round 65 (2026-11-28): gateway steps 0 to 3, the guards of the
translators and of a CLAT host.** The gateway part of wave 1 of the
round-61 target design (`specs/design-gateway.md` §8 rows 0 to 3). The
contract is `specs/gateway.md` (round G12, decisions G26–G28):

- **The hostile suites** `nat-gateway-hostile` and `hostile-router`
  are in the tree. Every verdict group has a positive control that
  gates the suite (H19). `hostile-router` R15 was empty on every run
  before: the attacker's radvd refused its config (no
  `MinRtrAdvInterval`) and sent nothing; now a capture on the router's
  link and a LAN neighbour that takes the rogue prefix prove the attack
  ran.
- **G26** a default-deny table `inet guard` in the `nat64` and `clat`
  namespaces, loaded by the Jool unit before an instance exists;
  forwarding off in both; `pool6` and the CLAT address `unreachable`
  there. A gateway whose guard cannot be loaded withdraws its beacon.
  Closes N05 (`127.0.0.1` of the translator answered), N06 and N07 (one
  packet crossed the veth 32 times).
- **G27** the gateway's host table refuses while the packet is still
  IPv6 (a private embedded IPv4, other protocols, untranslatable ICMPv6
  types) and checks what leaves the namespace; eval assertion I7 (one
  source /64 cannot fill pool4); Jool's timeouts pinned.
- **G28 (H17, O7)** a CLAT host forwards IPv6 only for its CLAT and for
  the links a service declares in the new fact
  `clan.networkFacts.forwardLinks` (§6.15): k3s and rke2 `cilium*`,
  `lxc*`; routed-fabric its fabric and transit links; the router its
  links. The CLAT host's table `inet clat` also lets only a gateway's
  `/96` with a public embedded IPv4 reach the CLAT.

Not in this round (later gateway steps): the router's two firewalls
from one value, ICMP limits and redirect sysctls (step 4), the prefix
hook's validation and sandbox (step 5), `unzoned.zones` folded into
`zones.<name>.fabric` (step 6).

| ID | Was | Now | Proof |
|---|---|---|---|
| G26–G28 (`specs/gateway.md`) | Jool's hand-backs delivered and forwarded in its namespace (loopback answered, 32 crossings); private destinations refused after translation; a CLAT host an IPv6 router between all its links | guard table and forwarding off in both namespaces; refusal before translation; `inet clat` with forward links | `nat-gateway-hostile` (`NAT_GATEWAY_HOSTILE_OK`, no gap, every control works), `hostile-router` (`HOSTILE_ROUTER_OK`), `nat-gateway`, `nat-gateway-failover`, `nat-gateway-kube`, `k3s-clat`, `rke2-clat`, `k3s-clat-mapped`, `router`, `router-kube`; nix-unit `test_guardText`, `test_table`, `test_limitBound`, `test_forwardLinks`, `test_fabricLinksAreForwardLinks`, `test_forwardLinksFact` |

**Round 64 (2026-11-27): netif steps 0 and 1, the threat model, one
sysctl baseline and `netif-hostile`.** First netif step of the round-61
target design (`specs/design-netif.md` §8.1, §8.2). The contract is
`specs/netif.md` (status authority for host networking):

- **N46** the threat model (T1–T8) and the invariants (I1–I13, S1–S5)
  of the design are part of the netif contract; each invariant names
  the step that implements it.
- **N47** one sysctl baseline for every link of every IfState-base
  machine, in every mode: no ICMP redirect taken or sent, no
  source-routed packet. `lib/ifstate.nix` writes `all`, `default` and
  the glob `*`; netif writes the same keys on each declared link. It
  reaches fabric and kube nodes too (they import the same base).
- **`netif-hostile`**: every verdict group with a positive control that
  gates the suite (H19). What netif step 2 closes (an RA default and a
  SLAAC address beside a static IPv6 gateway) is an `info` line naming
  the step. The attacker's radvd is a test fixture (H23).

| ID | Was | Now | Proof |
|---|---|---|---|
| N47 | Redirects accepted (kernel default 1 on a link) and sent; nothing pinned source routes | 0 on every link, every mode, from two sinks | `netif-hostile` (`NETIF_HOSTILE_OK`, no gap, every control works), `netif`, `netif-guard`, `netif-dhcp`, `netif-hotplug`, `k3s-join`, `routed-fabric`; nix-unit `test_sysctlBaseline` |

**Round 63 (2026-11-27): kube step 1, the hostile suites and the first
kube guards (D74).** First kube step of the round-61 target design
(`specs/design-kube.md` §8 item 1). It puts `k3s-hostile` and
`rke2-hostile` in the tree (one body,
`lib/kube-cluster/tests/vm/hostile.nix`) and lands the minimal fixes
that make them pass with no gap:

- **The kube guard table** `inet kube-<instance>` (L1, design §3.3) on
  every member with fabric links: raw prerouting accepts the fabric
  links, `lo`, `cilium*`, `lxc*` and the `fabricInside` links, and drops
  and counts any other link's packet to the cluster's pod or Service
  CIDRs ("outside to the cluster's pods and Services"). An outsider on
  the node LAN that routes a pod address to a node no longer reaches it
  (K05, K06).
- **The rke2 supervisor front is member-only** (K-A2): its HAProxy
  front (`8442 + cilium.id`) moved from the ports open to members and
  pods to `memberOnlyPorts`, beside the supervisor itself. A pod
  reaches neither (K24).
- **`packages.rke2` is the runtime** (K-A1): `services.rke2.package`
  is the effective package, the same one the airgap images come from.
- **The spec text matches the code** (K-A10): §6.6 says where HAProxy
  binds today, §6.12 names the API front and the member-only
  supervisor front, and the 2381 rule is explained.
- **`<distro>-single` reads a certificate's lifetime as notAfter minus
  notBefore.** It checked "valid for 364 more days from now", which
  fails a day after the test vars were generated: clan reuses them
  while their inputs stay the same. The behaviour proved (the admin
  identity lives 365 days, the health-check certificate about ten
  years) is unchanged.

The suites merge the kube prototype (K05d..K53) and the fabric
prototype (`mallory` as an `access = "client"` leaf, K40a, K40, K41,
P5, P6). Every verdict group has a positive control (`control(...)`):
the attack runs without the guard table, its packets are seen to
arrive and be counted, or the same probe finds a legal target. A
failed control fails the suite (H19). What a later kube step closes is
an `info` line that names the step: NodePorts answer a fabric leaf
outside the cluster (K10n, K13: step 8), a pod on a kube spine and a
LAN link that is a Cilium device (K41, K05d: step 7), the fronts bind
the node addresses (K27: step 4), tokens without the CA pin (K34: step
6), Pod Security (K50: step 9).

| ID | Was | Now | Proof |
|---|---|---|---|
| D74 | No guard for pod and Service CIDRs from a non-fabric link; the rke2 supervisor front open to pods; `packages.rke2` set the images only | `inet kube-<instance>` drops them; the front answers members only; `packages.rke2` is the runtime | `k3s-hostile`, `rke2-hostile` (`<DISTRO>_HOSTILE_OK`, no gap, every control works), `<distro>-join`, `<distro>-single`, `k3s-data-plane`; nix-unit `test_kubeIngressTable`, `test_packageOverrideIsRuntime`, the firewall tests |

**Round 62 (2026-11-27): fabric steps 1 and 2, the link contract and
the guard (D73).** First implementation step of the round-61 target
design (`specs/design-routed-fabric.md` §8.1). routed-fabric now names
what is allowed instead of what is bad:

- **One link contract per adjacency.** `sources` (what the peer may
  announce, plus its transfer address) and `destinations` (what the
  peer is sent routes for, plus this end's transfer address) are the
  adjacency's existing `import` and `export` sets. WireGuard's
  AllowedIPs is `sources` (plus 0/0 on an `externalTransit` link until
  transit tunnels become their own link class), the FRR lists read the
  same two sets, and so does the guard table. `export` left the ACL: on
  a leaf it let the leaf's own addresses in as sources.
- **One guard table on every member with an adjacency**
  (`inet routed-fabric-<instance>`), the same shape on a leaf and a
  spine: `ingress` (raw prerouting: a fabric link carries only its
  contract; another link carries no fabric source and reaches no
  fabric address unless its owner declared it inside), `forward`
  (default deny for a packet that uses a fabric link: only a spine
  relays between fabric links; pod links and inside links pass) and
  `egress` (a fabric destination never leaves by another link). It
  replaces round G11's border forward filter.
- **`access` is enforced on the spine** (H4): a leaf reaches only
  what it is sent routes for. This covers what a spine relays; a pod on
  a kube spine is kube's to guard (limit L1, H12).
- **BGP and BFD answer the link's peer address only**, sent to this
  end's address on the link; BFD single hop on 3784 with TTL 255. UDP
  4784 is closed on fabric links and no `ttl-security` is rendered
  (H20).
- **FRR waits for the guard table** (an `ExecStartPre` that waits
  80 s per attempt, never `requires`).
- **The fact `clan.networkFacts.fabricInside`** (H3): the CLAT and
  NAT64 host links always; a router zone only with
  `zones.<name>.fabric = true` (default false). The router option lands
  here because `router-kube` needs it; the rest of the router's zone
  rework (`unzoned.zones` folded into it) stays gateway step 6.

Not in this round (later fabric steps): `arp_ignore`, link sysctls
(step 5), keys per adjacency and preshared keys (step 6), unreachable
aggregates (step 7), typed options (step 3), transit tunnels (step 4).

| ID | Was | Now | Proof |
|---|---|---|---|
| D73 | ACL = import ∪ export; a forward filter on forwarding borders only; 179 and BFD (3784, 4784) open on every fabric interface | link contract feeds WireGuard, FRR and nft; one guard table on every member; BGP/BFD pinned per link; FRR waits for the guard | `hostile-fabric` (`HOSTILE_FABRIC_OK`, every verdict with its positive control), `routed-fabric`, `routed-fabric-transit`, the kube and gateway suites of the PR; nix-unit |

**Round 61 (2026-11-27): best design first; owner decisions of the
hardening review.** No code changed in this round. The owner set the
phase rule for the work up to the 0.1.x release (§7 "Current phase"):
there are no consumers and no deployed machines, so every clanService
is judged on the best design for safety and stability, and the suites
are rewritten to prove that design's behaviour. A whole-repo review
with hostile-actor VM suites (an attacker VM; hermetic) found gaps on
`main`; their fixes land in later rounds, each with its suite. The
decisions below are **decided, not implemented**. The target design
that follows from the rule is `specs/target-design.md` (index, shared
contracts, owner decisions O1–O8, probe results, build order) with one
file per area: `specs/design-routed-fabric.md`, `specs/design-kube.md`,
`specs/design-gateway.md`, `specs/design-netif.md`. A probe round on
the same day ran a prototype of each area in VM suites on the remote
builder; each design line says VERIFIED-VM, REFUTED or NOT-RUN, and the
findings are `specs/probes/2026-11-27/`. The prototypes are not on
`main`. Until a step implements a part and amends this file or
`specs/{netif,gateway}.md`, those stay the status authority.

| ID | Decision | Status |
|---|---|---|
| H1 | Best design first: tests prove behaviour and may be rewritten; a safety behaviour is never dropped; hostile suites are extended, never weakened (§7) | active |
| H2 | NodePorts answer cluster members only by default; an opt-in list names other sources. Published services use LB VIPs | decided, not implemented |
| H3 | Links that may reach fabric and pod addresses through a machine: the fabric's own, the CLAT link and the NAT64 link always; a router zone only when it opts in (default off) | implemented round 62 (D73, `zones.<name>.fabric`) |
| H4 | `access = client\|member` is enforced on the spine, not only by the leaf's imports | implemented round 62 (D73) for what a spine relays; a pod on a kube spine is H12's |
| H5 | routed-fabric does not originate `ownedPrefixes` into the fabric: the upstream's route to them is the operator's (R7). Eval warning when a prefix is owned and no upstream is declared | no origination: as built (the option text says so since round 66); the warning: round 69 (D77) |
| H6 | netif ignores DHCP classless routes (option 121) by default; a link may opt in | decided, not implemented |
| H7 | The README quick start must evaluate (a nix-unit test evaluates it); its assertion stays | implemented round 67 (D76, `test_readmeQuickStart`) |
| H8 | A rogue router advertisement between two LAN neighbours is layer 2 and out of scope for the router; documented as a limit | active |
| H9 | Every interface schema version is reset to 1 before the 0.1.x release, with no migration (hard rule 10) | implemented round 73: every export and fact schema is version 1 |
| H10 | The target design of `specs/target-design.md` is the direction for netif, routed-fabric, the kube services and the gateways: allow-lists, not drop-lists | implemented by waves 1 to 4 (rounds 62 to 73); fabric step 9 (P5 notrack, I11, the floating pool's `arp_ignore`) and gateway step 7 stay open |
| H11 | (O1) A transit tunnel is its own outside-class link type; `externalTransit` and `sourceReturn` go | implemented round 69 (D77) |
| H12 | (O2) A non-member must not reach a pod, also on a kube spine. The guard is a clusterwide Cilium policy rendered by the bootstrap: nft does not see a packet for a pod on the receiving node. This policy is part of the data plane (it amends §3.3 "policy is day-2" when it lands) | implemented round 70 (D78, `clan-outside-to-pods`) |
| H13 | (O3, refines H2) No custom eBPF. Every outside-facing Service is type LoadBalancer with source ranges; Cilium guards every front by them; admission policies refuse NodePort Services, `externalIPs` and missing ranges, and fill in the default (members and pods) | implemented round 70 (D78); fabric zones as allowed sources round 73 (D79) |
| H14 | (O4) Pod Security default: enforce `baseline`, warn `restricted`; a namespace label opts out | implemented round 70 (D78) |
| H15 | (O5) netif: a new configuration must prove itself or the machine stays on the last good one; a declared one-shot override covers a planned move | implemented round 71 (netif N51); reachability, not every path, round 73 |
| H16 | (O6) No `accept_dad = 0`. `arp_ignore = 1` and `arp_announce = 2` on fabric members and netif links | fabric members implemented round 66 (D75); netif links implemented round 71 (N53) |
| H17 | (O7) A CLAT host forwards IPv6 only for the CLAT and for links a service declares (`forwardLinks`) | implemented round 65 (`specs/gateway.md` G28) |
| H18 | (O8) remote-builder is redesigned apart, with the matching change in external-systems/home; not before the owner schedules it | decided, not implemented |
| H19 | Every hostile verdict has a positive control; a missing control fails the suite. Two RA verdicts were empty without one | active for new suites |
| H20 | No GTSM on fabric sessions: on FRR 10.7.1 it turns the neighbor's BFD multihop. Sessions are pinned by link, peer address and own address | implemented round 62 (D73) |
| H21 | A host of a router zone with `fabric = true` is `world` for Cilium: it reaches only pods labelled `clan.lol/outside=allow` (or in a labelled namespace), through a Service whose source ranges hold it | implemented: the zone option (round 62), the Cilium policy (round 70, D78), every node by the fabric origin (rounds 69 and 73, D77, D79); `router-kube` "H21" |
| H22 | The ClusterMesh API Service is type LoadBalancer with source ranges on every exposure mode, node-port too (a class no controller serves, its fixed NodePort answers the ranges only). On node-port exposure `cilium clustermesh status` cannot read it; `cilium-dbg status` on the agents replaces it | implemented round 70 (D78); under rke2's CIS profile the API server takes its peers (round 73, D79) |
| H23 | (O11) CoreRAD is the router's RA daemon, never radvd. radvd appears only as a test fixture (the ISP simulator, the attacker's rogue RA sender) | active (owner, 2026-11-27) |

**Round 60 (2026-11-26): R7, external transit.** A probe sent an
outside client through upstream → border leaf → dedicated spine →
VIP leaf. Nothing arrived: the spine's transit filter dropped every
packet from the link (its `ownedPrefixes` set was empty, so fabric
traffic died too); past it, the VIP leaf's WireGuard ACL dropped the
outside source; replies left by the leaf's underlay default; with
source-return on every hop, the border's filter dropped the replies.
The reverse-path filter dropped nothing. Decision (D63 amended): an
`externalTransit` link has exactly one owner end with
`ownedPrefixes`, the transit filter lives only there, and external
sources end on that owner (eval assertion; counted drop for the rest).

| ID | Was | Now | Proof |
|---|---|---|---|
| R7 | `externalTransit` had eval coverage only; the filter on the non-owner end dropped all forwarded traffic, fabric too; multi-hop transit silently failed | One owner end (eval error otherwise); filter on the owner only; fabric↔fabric crosses; onward forwarding into the fabric dropped and counted | `routed-fabric-transit` (`ROUTED_FABRIC_TRANSIT_OK`), nix-unit |

**Round 59 (2026-11-26): K13, one implementation of k3s and rke2.**
The two services were ~1 200 lines each, ~95 % the same (K13 of
round 58; hard rule 4). `lib/kube-cluster/service.nix` now holds the
whole service; `services/{k3s,rke2}/default.nix` are ~180-line distro
records. No behaviour changed: `suite-compare` of every suite against
`main` shows equal node derivations and test scripts. Fixes found
while moving the code are recorded for the next review, not made
here (a faithful refactor changes nothing).

**Round 58 (2026-11-26): round G11, hardening of the network stack
under Kubernetes.** A review of `main` (score 72/100) found 50
defects, most in the recovery paths (rollback, restart, re-apply,
failover). The owner approved all of them; K13 (k3s/rke2
de-duplication) and R7 (`externalTransit` probe) are their own PRs.
Where each contract lives: netif `specs/netif.md` (round G11 summary,
N25), gateway `specs/gateway.md` §17, kube and fabric below (D25,
D40, D63, §6.9–§6.12).

| ID | Was | Now | Proof |
|---|---|---|---|
| N1–N4, N6, N8 | The lockout guard could record a bad config as last-good, left a rolled-back DHCP link without a client, passed with nothing to check, never re-checked a rollback | Rollback marker; transient dhcpcd on rollback; last-good defaults per family; re-probe and re-apply when the fault is outside; `ExecStopPost` runs the guard after a failed apply | `netif-guard`, `netif-dhcp`, `netif-v6only` |
| N5, N7, N9, N10 | Members inherited a default route; an absent NIC held `network-online` 90 s; IPv6 spellings compared unequal; addresses were plain strings | Fixed; address option types from `lib/ip.nix` | nix-unit (netif `underlay.*`) |
| K1 | Server token and mesh keys on every node | Server token on servers, mesh material on the `clusterInit` server only | `<distro>-join` |
| K2 | Cluster ports open on every interface in manual mode; pods reached every host port | `lib/kube-cluster/firewall.nix`: ports by source (members, pod CIDRs); etcd servers-only | `<distro>-single` (outside host refused) |
| K3 | Init guard failed open | Ordered after IfState/FRR; refuses unless every peer refuses the connection; override file `/var/lib/rancher/<distro>/server/allow-new-cluster-<instance>` | `<distro>-ha` (five phases) |
| K4, K5, K8 | Bundle not re-applied on deploy; no prune; endless retry; keys on a command line | D40 revised: re-applied on change, CRDs awaited, labelled prune while `bootstrap.apply`, bounded retry, `data` Secrets, `--rawfile` | `<distro>-single` |
| K6, K7, K9, K11, K12, K14, K15 | Missing CIDR/voter/name checks; no k3s secrets encryption; dead `kubelet.extraArgs`; `"1"` booleans; overridable rendered keys; dead HAProxy stats admin | Assertions; two servers refused; k3s `secrets-encryption`; D25 marked planned; stats on loopback; `verifyhost` | nix-unit |
| K10 | 10-year admin certificate, fixed serials, rke2 CA copied into the live TLS dir | Admin 365 days (renew: `clan vars generate --regenerate --generator rancher-admin-kubeconfig-<i>` on a branch); random serials; rke2 stages a new CA set | `<distro>-single`; probe (rke2 refuses CAs newer than its datastore) |
| R1 | Pod routes did not cross between dedicated spines | One transit set on both ends | nix-unit `spinePair` |
| R2 | §16.3 said GR covers an FRR restart | GR covers a bgpd restart; a full restart is a race at the peer; a deploy reloads | `k3s-frr-failure` (`FRR_DEPLOY_RELOADS_OK`, `FRR_FULL_RESTART_OK`) |
| R3–R6, R8–R11 | Restarting route limits; hostname endpoints dropped silently; fabric links trusted; one-sided overrides; duplicated FRR config; open upstream import; hard-coded pod masks | `warning-only`; hostnames an eval error; `trust = false`, forward filter; symmetric overrides; shared prefix-lists; `acceptedPrefixes`, `ttlSecurity`; `podMaskSize*` export | `routed-fabric` (`ROUTED_FABRIC_UNTRUSTED_OK`, `ROUTED_FABRIC_FORWARD_FILTER_OK`), nix-unit |
| G1–G14 | See `specs/gateway.md` §17 | — | `nat-gateway*`, `router*`, `*-clat` |

K7 changed the clustermesh fixtures to one server and one agent per
cluster. Evidence of the full run: the PR of this round.

**Round 57 (2026-11-25): the review's findings are fixed**
(`specs/gateway.md` round G10, §16.3; owner: "apply all fixes").
- **Graceful restart.** The Cilium session: `gracefulRestart` in the
  `CiliumBGPPeerConfig`, 120 s. The fabric sessions: `bgp
  graceful-restart preserve-fw-state`, restart and stale-path time
  60 s, `select-defer-time 0`; zebra keeps its routes over a restart
  (`-r -K120`). Fabric neighbors carry `bfd
  check-control-plane-failure`, so a peer whose BFD fails is dropped
  at once. Suite `k3s-frr-failure` (`FRR_CILIUM_RESTART_OK`,
  `FRR_DEAD_NODE_OK`).
- **D63 amended: `site` has no default** (`null`). The `site` timer
  profile needs the same site named on both ends; every other pair
  gets `wan`. Eval test `test_stabilityProfilesAndRecovery`.
- **The Cilium session's route limit warns** (`maximum-prefix 4096
  warning-only`); fabric and upstream limits still restart after ten
  minutes. **What a leaf imports is tagged `no-export`.**
- **A `clusterInit` server without etcd data does not start beside a
  live cluster** (unit `<distro>-<instance>-init-guard`: 10 probes of
  every other server's API, 3 s apart).
- **A changed `cilium-config` rolls the agents** (pod-template
  annotation `clan.lol/cilium-config-hash`, `maxUnavailable: 1`).
  `clustermesh-apiserver` is restarted only when a ClusterMesh secret
  changed. `operator.replicas` is 2 for two or more members.
- **The PKI install asserts its secret** (`AssertPathExists`).
  HAProxy: `timeout tunnel 1h`.
- **A static IPv4 underlay inside 10.0.0.0/8 and outside the
  cluster's ranges is an eval error** (`underlayViolations`; Cilium's
  `ipv4NativeRoutingCIDR` is 10.0.0.0/8).
- **`timers connect 10`** beside `timers delayopen 5`: FRR 10.7.1
  aborts bgpd when both end together (`upstream-facts.md`).
- Eval test `test_g10Hardening` (k3s, rke2). All 48 suites passed
  (`specs/gateway.md` §16.5).
- Header range D1–D72 (unchanged).

**Round 56 (2026-11-25): D71 covers a router that is a node; a
hardening review** (`specs/gateway.md` round G9, G25, §16).
- A `router` exports its WAN zone (`router`, new export interface;
  k3s and rke2 take it as an input). On a cluster member that is a
  router the WAN link joins `devices`, for the reason a gateway's
  uplink does. Suite `router-kube`.
- **Every member's default-route link joins `devices`** (netif
  `gatewayInMain`; never a VPN zone's link). Found by `router-kube`:
  a pod on a plain dual-stack node left with its pod address, because
  Cilium masquerades on a `devices` link only. Eval test
  `test_d71DefaultRouteLink` (k3s, rke2). The other cluster suites
  render the same list as before (their derivations are unchanged).
- The review read `routed-fabric`, `lib/kube-cluster`, k3s, rke2 and
  netif. Nothing in them changed in this round. Its findings are
  ranked in `specs/gateway.md` §16.3 and wait for the owner; the first
  three concern stability: no BGP graceful restart between Cilium and
  FRR, a restart of FRR that withdraws a manager's fabric address, and
  LAN timers between members that never set `site`.
- Header range D1–D72 (unchanged).

**Round 55 (2026-11-24): D71 covers a gateway that is a node**
(`specs/gateway.md` round G8, §14.5 point 5).
- A `nat-gateway` gateway exports its uplink zone (`nat_gateway`,
  `gateway = true`). On a cluster member that is a gateway, every link
  of that zone joins `devices`: its public IPv4 is there, and Cilium
  masquerades pod IPv4 only on a `devices` link. Eval test
  `test_d71GatewayUplink` (k3s, rke2); suite `nat-gateway-kube`.
- A gateway is never a client, so it runs no CLAT.

**Round 54 (2026-11-24): D71 implemented; the gateway services exist**
(`specs/gateway.md` round G7).
- **D71 implemented:** k3s and rke2 render Cilium `devices` as the
  union, over the members, of the transport's links, each
  `nat-gateway` client's CLAT link and the links of its uplink zone
  that carry no IPv4 (`lib/kube-cluster/devices.nix`, from the `netif`
  and `nat_gateway` exports; both services now take those exports as
  inputs). A VPN link is refused at eval. Eval tests
  `test_d71RenderedDevices`, `test_d71VpnLinkRefused`,
  `test_d71NoVpnByDefault`, `test_clusterMembersTrusted` (k3s, rke2).
- **`<distro>-clat` runs on the services:** netif renders every link,
  `nat-gateway` the gateway and each node's CLAT, and nothing sets
  `devices` by hand (it renders `<fabric link> <fabric loopback> clat0
  eth1`). The nodes use a plain IPv6 resolver (no DNS64). The
  `-mapped` suite keeps its fixtures, unchanged (`suite-compare`).
- New services `nat-gateway` and `router`; their contract and status
  is `specs/gateway.md`.
- Header range D1–D72 (unchanged).

**Round 53 (2026-11-23): native routing only (D72 implemented).**
Cilium tunnel mode and `wireguard-mesh` are gone. The last `main`
commit with them is tag `tunnel-mode-final`.
- **What went:**
  - `services/wireguard-mesh` and its docs page;
  - Cilium `routingMode: tunnel` and `tunnelProtocol` (an override to
    tunnel mode is an eval error);
  - `datapath.mode` and `datapath.tunnelProtocol` in `node_transport`
    and in the `kube_cluster` export, no shim (AGENTS.md rule 10);
  - the tunnel branches in `lib/kube-cluster` and the
    `networkFacts.mesh` facts;
  - the suites `<distro>-data-plane-tunnel`,
    `<distro>-clustermesh-selective-tunnel`, `<distro>-clat-mesh`,
    `k3s-clat-mesh-mapped` and `wireguard-mesh`;
    `<distro>-clustermesh-tunnel` was ported, see below.
- **What moved onto `routed-fabric`:** `<distro>-single` (a lone
  spine), `<distro>-join` and `-join-netif` (server spine, agent
  leaf), `<distro>-v6only` (it reuses `join`). Each keeps its contract
  and its `*_OK` marker.
- **Merged twins, plain name kept:**
  - `<distro>-ha-fabric` → `<distro>-ha` (`<DISTRO>_HA_OK`);
  - `<distro>-clustermesh-external-native` →
    `<distro>-clustermesh-external` (`<DISTRO>_CLUSTERMESH_EXTERNAL_OK`);
  - `k3s-modes-fabric` → `k3s-modes` (`K3S_MODES_OK`).
- **Renamed:** `<distro>-clat-fabric` → `<distro>-clat`
  (`<DISTRO>_CLAT_OK`); `k3s-clat-fabric-mapped` → `k3s-clat-mapped`
  (`K3S_CLAT_MAPPED_OK`).
- **New:** `k3s-frr-failure` (`K3S_FRR_FAILURE_OK`), D72's accepted
  cost. It runs the `k3s-join` cluster, then on the spine `alpha`:
  - bgpd gets SIGKILL; watchfrr restarts it; every BGP session (fabric
    and Cilium) is Established again; the leaf's BGP routes to the
    spine's pod /24 and /64 come back; pod pings recover in both
    families (`FRR_BGPD_CRASH_OK`);
  - a switch to a configuration with a line FRR rejects: the reload
    refuses it, but the switch still exits 0 (an upstream fact: the
    refusal shows only in the journal). FRR stays active, the bgpd PID
    is unchanged, the running config has no bad line, sessions and pods
    are fine; switching back leaves `frr-reload` nothing to change
    (`FRR_BAD_RELOAD_OK`).
  - **Finding, closed by a build-time check (owner decision):** a
    broken FRR config deploys green at runtime. Every `routed-fabric`
    machine now parses its rendered `/etc/frr/frr.conf` with
    `vtysh --dryrun` in `system.checks` (`lib/frr-check.nix`, option
    `clanServices.frr.checkConfig`, default on), so a line FRR rejects
    fails the system build before a switch. It checks syntax only:
    unknown neighbor, route-map or prefix-list names still pass.
    `checks.frr-conf` proves the renderer's output passes against the
    pinned FRR and a rejected line fails; nix-unit pins the wiring
    (`test_frrConfigCheckedAtBuild`). The suite's `bad-frr`
    specialisation turns the check off to reach the runtime path.
  - The suite also proves the crash is an outage (the leaf's
    `connectionsDropped` rises) and that Cilium's `::1` session is
    among the sessions checked.
- **Ported:** `<distro>-clustermesh-tunnel` →
  `<distro>-clustermesh-nodeport` (`<DISTRO>_CLUSTERMESH_NODEPORT_OK`,
  body `lib/kube-cluster/tests/vm/clustermesh-nodeport.nix`). It sets
  `mesh.exposure = "node-port"` explicitly (`auto` picks the internal
  LB on the fabric) and keeps the whole contract: NodePort 32379, ETP
  Local, two replicas one per voter, mTLS on every node's NodePort,
  peering on both sides, a cross-cluster pod ping, a global Service.
- D69 stays VM-proven on native routing by `<distro>-clat`
  (`CLAT_NODEPORT_OK`) and by `<distro>-data-plane`, whose firewall
  phase was ported from the tunnel suite: the underlay refuses the
  kubelet, the API, etcd, the API LB port and the NodePort from the
  other node and from outside; the same ports answer over the fabric.
  Its Kubernetes phases were ported too: pod to pod across nodes in both
  families with a 200 KB body (the pod MTU equals Cilium's and fits the
  fabric link), a slice of the pod pool per node, ClusterIP from pods
  with backends on both nodes and DNS by name, Node IPAM publishing
  every node of a Service with a backend on each; and when beta is
  gone: Node NotReady, EndpointSlice withdrawal, ClusterIP served only
  by alpha, Node IPAM dropping beta, a new pod using the Service.
- Cilium helm overrides of `ipv4NativeRoutingCIDR` or
  `ipv6NativeRoutingCIDR` now fail eval (D49/D72): pod CIDR containment
  is asserted against those constants.
- 45 suites in all. No VM run is claimed in this entry.

**Round 52 (2026-11-23): owner decisions; docs only.** The owner
answered the open points of round 51 and decided on tunnel mode.
- **Locked** (`specs/gateway.md` §14): build the services, no more
  probes; freeze the design-only decisions; the CLAT is the default
  path and DNS64 is frozen (not built until a client cannot run a
  CLAT); a rate limit per client at the gateway,
  with a `trusted` tier for kube nodes; the kube services render
  Cilium's `devices`.
- **D71, new, planned:** `devices` rendered per node from netif facts,
  never a VPN link. Amends D58.
- **D72, new, planned:** native routing only. Cilium tunnel mode and
  `wireguard-mesh` are removed; the last commit with them is tagged
  `tunnel-mode-final`.
- Directions for the unfixed findings (the `clat0` blip, health
  targets, dual-WAN stability, the hairpin of G20):
  `specs/gateway.md` §14.3.
- Header range D1–D72. No code changed.

**Round 51 (2026-11-21): devil's advocate review** (`specs/gateway.md`
round G4, §13). Points that touch this file:
- **D69, new, implemented:** NodePorts answer on the node addresses
  only (`nodeport-addresses`). Closes "NodePorts bypass the node
  firewall" of round 50.
- **D70, new, implemented:** the clan CoreDNS replicas never share a
  node when the cluster has two or more members. Closes "CoreDNS
  replicas share one node" of round 50.
- `clan.networkFacts.clusters` is written by k3s and rke2 (eval
  `test_clusterRangesFact`). Closes the third finding of round 50.
- The `ha` body is stricter: the server crashes, the scheduler places
  the pod, the API answers on both survivors, cluster DNS answers, and
  the dead server returns as a Ready node that serves the API.
  `<distro>-ha` and `<distro>-ha-fabric` run it.
- D67's status line now says what is proven and what a service must
  still render (the CLAT and its `devices` entry).
- **Found, needs a decision here:** on an IPv6-only node the underlay
  NIC must be in Cilium's `devices` in both modes, or pod IPv6 egress
  and external names in pods fail (`specs/gateway.md` G5, §13.2
  point 10). D58 derives `devices` from the transport only. The
  `<distro>-clat-<transport>` suites add the NIC by hand.
- Open for the owner: `specs/gateway.md` §13.2.

Round 50 (2026-11-21): **probes became suites; both Cilium modes have
the same suites (`specs/gateway.md` round G3, §5, §12.3). Points that
touch this file:
- D67 is suite-verified: `<distro>-v6only` and
  `<distro>-clat-<transport>` (k3s and rke2; `routed-fabric` with
  native routing and `wireguard-mesh` with the tunnel). Pod IPv4
  leaves through the node's CLAT, whose link is in Cilium's `devices`
  (`specs/gateway.md` G5, decided). The kube services do not render
  that yet: the suites set `cilium.helmValues.devices`.
- New suites for mode parity: `<distro>-data-plane-tunnel`,
  `<distro>-join-netif`, `k3s-modes-fabric`. No parity defect was found
  in service code.
- Three findings, open, each needs a decision here before code
  (`specs/gateway.md` §12.2):
  - CoreDNS replicas share one node after bootstrap (soft
    anti-affinity; the bundle applies before the second node is
    Ready). When that node dies, cluster DNS is gone.
  - Cilium serves NodePorts in eBPF before nftables on every link in
    `devices`; the underlay link is one. A machine outside the cluster
    reaches a NodePort on a node's underlay address.
  - `clan.networkFacts.clusters` is declared and nothing writes it.
- The assertion that refuses a BGP pool on a tunnel transport now
  names the transport.

Round 49 (2026-11-21): **both transports proven on IPv6-only NICs; the
HA contract on the routed fabric** (`specs/gateway.md` round G2, §10.11,
§12.3). Points that touch this file:
- D67 is probe-verified on both transports: `routed-fabric` with
  native routing and `wireguard-mesh` with the tunnel, k3s and rke2,
  two nodes whose NICs have no IPv4 (probes then; suites since round
  50). No code changed.
- New suites `k3s-ha-fabric` and `rke2-ha-fabric`
  (`K3S_HA_FABRIC_OK`, `RKE2_HA_FABRIC_OK`): the `ha` contract and its
  test script, on the routed fabric. alpha and beta are spines, gamma
  is a leaf; the manager that dies is a spine. Body:
  `lib/kube-cluster/tests/vm/ha-fabric.nix`.
- The coverage of each Cilium mode is the table in
  `specs/gateway.md` §12.3.

Round 48 (2026-11-20): **router and NAT gateway designed; docs only.**
The owner decided that the home router and a NAT gateway are
clanServices in this repo, with their own contract `specs/gateway.md`
(D68). Points that touch this file:
- Cloud clan machines get an IPv6-only underlay; clusters stay
  dual-stack inside, on fabric addresses (D67, planned, probe first).
- Pod IPv4 egress on such nodes is `specs/gateway.md` G5.
- Exposure has three classes (G12); the home router opens no inbound
  port by default. ECMP from the router to a cluster gateway stays
  available as class 3.
- A Service behind a router gets a public IPv6 address from the ISP's
  delegated prefix (G20). The pool model is D8, unchanged; the router
  is the edge and joins `routed-fabric`. D10's non-goals stand.
- Owned address space is announced by `routed-fabric` borders only
  (G21). The border was built for a private upstream router; what it
  lacks for a transit provider (a public AS number, aggregates only, a
  default or full table inbound, per-peer session options, RPKI) is
  listed in G21 and needs a decision here before code.
- Metrics endpoints of host services are scraped from a monitoring
  cluster over the fabric; Prometheus and Grafana are day-2 (G18).
Nothing is implemented in this round.
Round 47 (2026-11-18): **hot-plugged wired links**
(`specs/netif.md` round P2-hotplug, N12).
`clanServices.netif.hotplug.interfaces` names the prefixes of links
that come and go; in an IfState mode the `wired-hotplug` owner keeps
IfState away and a supervised DHCP client runs on each while it is
plugged in, with its defaults at metric 200. New suite `netif-hotplug`
(`NETIF_HOTPLUG_OK`), with a USB adapter hot-plugged by QEMU.

Round 46 (2026-11-18): **Wi-Fi in NetworkManager and IfState modes**
(`specs/netif.md` round P2-wifi, N5, N18). The `iwd` preset renders
iwd's settings for the mode. New suite `netif-wifi` (`NETIF_WIFI_OK`):
an unknown network joined in each mode, known networks shared between
modes, wired before Wi-Fi in both families, roaming. The last netif
probe is deleted.

Round 45 (2026-11-18): **mode scoping on routed-fabric,
wireguard-mesh, k3s and rke2** (`specs/netif.md` round P4b, N4). Each
has a per-machine `modes` setting; `lib/mode-scope.nix` keeps vars,
facts and checks in every mode and renders the rest only in the named
modes. Evaluation rejects a spine, a border or a server of a
multi-machine cluster that is limited to some modes, and any of these
services active in a NetworkManager mode. Suites: `netif-modes`
(`NETIF_MODES_FABRIC_OK`), new `k3s-modes` (`K3S_MODES_OK`). Machines
without modes render exactly as before.

Round 44 (2026-11-18): **a KDE desktop on netif, in a NetworkManager
and an IfState mode** (`specs/netif.md` round gate-4). New suite
`netif-desktop` (`NETIF_DESKTOP_OK`). netif's NetworkManager renderer
gives wired links it does not declare route metric 200. With rounds
42 and 43 the owner definition of a stable netif (N14) is VM-proven.

Round 43 (2026-11-18): **routed-fabric on a netif underlay**
(`specs/netif.md` round gate-3). The `routed-fabric` suite body takes
an `underlay` argument (`services/routed-fabric/tests/vm/suite.nix`);
the new suite `routed-fabric-netif` runs it with every machine's
underlay declared through netif and adds a reapply-changes-nothing
phase (`NETIF_UNDER_FRR_OK`, `ROUTED_FABRIC_NETIF_OK`). No service
code changed; the `routed-fabric` suite is unchanged (`suite-compare`).

Round 42 (2026-11-17): **netif under Kubernetes: first gate, three
fixes in this file's services** (`specs/netif.md` round gate-1).
- **New suite `k3s-data-plane-netif`:** the data-plane suite with the
  nodes' underlay declared through netif. It adds a phase that reapplies
  the network on both live nodes and asserts that nothing changes.
- **Pod namespaces are owned.** The `cilium` registry owner claims
  `^cni-`. Before, any IfState apply after the first pod started would
  have deleted every pod's network namespace. The cluster suites did
  not see it: IfState ran only at boot.
- **routed-fabric:** the IPv6 transfer address no longer carries
  `scope = "link"`; IfState re-added it on every apply because the
  kernel ignores an IPv6 scope.
- **Floating pools (D8) are owned.** k3s and rke2 register a floating
  pool's blocks as owned address ranges on its candidate machines, so
  the address a failover controller places survives a network reapply.
- k3s and rke2 import the ownership registry themselves.
- `rke2-data-plane-netif` (added the same day) passes the same suite
  on RKE2.

Round 41 (2026-11-17): **netif P4a: modes** (`specs/netif.md` round
P4a). Points that touch this file:
- The shared IfState base follows the machine's mode: IfState in an
  `ifstate` mode, NetworkManager otherwise. A machine with no modes
  entry has one IfState mode, so every cluster suite is unchanged
  (their test derivations are identical to before).
- k3s, rke2, routed-fabric and wireguard-mesh need an IfState mode.
  Until P4b gives them a `modes` setting, a machine that runs one of
  them cannot have a NetworkManager mode: evaluation rejects it.
- New public service: `modes`.

Round 40 (2026-11-17): **netif P8: lockout guard** (`specs/netif.md`
round P8). Nothing in this file's contract changes. A headless
cluster node with a netif link now rolls a network change back when
its gateway stops answering (N25).

Round 39 (2026-11-17): **netif P7b: VM hosts** (`specs/netif.md`
round P7b). Nothing in this file's contract changes. For KubeVirt
nodes later: a netif bridge marked `bridge.guestPorts` keeps the ports
a hypervisor adds, and a bridge over one NIC keeps that NIC's MAC.

Round 38 (2026-11-17): **netif P7a: containers** (`specs/netif.md`
round P7a). The ownership registry in the shared IfState base gains a
`containers` preset (Docker, rootful Podman). It is off unless one of
them is enabled; the k3s, rke2, routed-fabric and wireguard-mesh suite
derivations are unchanged.

Round 37 (2026-11-17): **netif tools** (`specs/netif.md` round tools).
Nothing in this file's contract changes. For operators of cluster
nodes: `netif-status`, `netif-preview` and the `netif-drift` timer
exist on every machine with a netif link.

Round 36 (2026-11-17): **netif P3b slice 5: path MTU, cloud NICs**
(`specs/netif.md` round P3b-5). Points that touch this file:
- Invariant 21 is closed for WireGuard: both transports size their
  tunnels from netif's `pathMtu`, then the link `mtu`.
- `wireguard-mesh`'s `mtu` option is nullable (null derives it).
- The `netif` export and `clan.networkFacts.netif` carry `pathMtu`
  per link and per instance.

Round 35 (2026-11-17): **netif P3b slice 4: untrusted links**
(`specs/netif.md` round P3b-4). Points that touch this file:
- A netif link is firewall-trusted only when declared so (N19). k3s,
  rke2, routed-fabric and wireguard-mesh already open their own ports;
  none relied on netif's trust.
- The `netif` export and `clan.networkFacts.netif` carry `zone` and
  `trusted` per link (N10).

Round 34 (2026-11-17): **netif P3b slice 3: default routes**
(`specs/netif.md` round P3b-3). Points that touch this file:
- The `netif` export and `clan.networkFacts.netif` carry
  `defaultRoute.{ipv4,ipv6}` per link: which link owns each family's
  main-table default. `gatewayInMain` stays.
- Every netif default route has metric 100 (N18); a machine with
  several netif links names the one that carries the IPv6 default
  (N21).

Round 33 (2026-11-17): **netif P3b slice 1: code** (`specs/netif.md`
round P3b-1). Points that touch this file:
- **The shared IfState base enables systemd-resolved** (N9). Every
  cluster suite runs on it. k3s and RKE2 hand the kubelet resolved's
  upstream file, not the stub.
- netif starts dhcpcd as a supervised unit per link and holds
  `network-online.target` until DHCP links have an address (N31,
  N32). A k3s or RKE2 node on a DHCP underlay now starts with its
  address.
- The owner's definition of "netif stable" names this file's subject:
  proven under Cilium Kubernetes and FRR, and under desktop
  specialisations (N14).
- `flake.lock` moves to the org-pkgs with `dhcpcd_latest`; every suite
  was rerun on it.

Round 32 (2026-11-17): **netif retrospective; dhcpcd moves to
upstream 10.5.2 in pkgs; docs only here** (`specs/netif.md` round
retro, §8.4, §11). Points that touch this file:
- org-pkgs `overlays.ifstate` gains `dhcpcd_latest`: the unpatched
  upstream dhcpcd 10.5.2 (owner decision), for netif's hook-started
  dhcpcd. It fixes the lost leases of round 31 and four CVEs.
  `pkgs.dhcpcd` stays the patched 10.3.2: 10.5 does not start under
  the stock NixOS `dhcpcd.service` until nixpkgs PR 562813 lands.
  This repo still runs `pkgs.dhcpcd`; the lock bump and the switch
  are the first step of netif phase P3b and run every suite.
- N30 is reworded: the upstream release first, a patch only when no
  release works; a package the stock NixOS modules share is never
  swapped under them without a test of that module.
- `network-online.target` is reached before a DHCP underlay has a
  lease (`specs/netif.md` §11 H2). A k3s or RKE2 node on a DHCP
  underlay can start without its address until that is settled.
- A "broken" probe finding needs a control run that shows the fixture
  works (`specs/netif.md` §7).

Round 31 (2026-11-16): **netif solo runs and research; docs only here,
one package patch in pkgs** (`specs/netif.md` round proof-solo, §8.3,
N30). Points that touch this file:
- The dhcpcd fault of round 30 is a dhcpcd 10.3.2 bug (upstream issue
  596). org-pkgs `overlays.ifstate` now builds dhcpcd with the two
  upstream commits. Cluster nodes on DHCP underlays get it with the
  next `org-pkgs` bump.
- Packages that need a patch are patched in pkgs, never in this repo
  (N30). That covers the Kubernetes artifacts' host dependencies too.
- A VM suite node that sends RAs must forward IPv6 (`specs/netif.md`
  §7); suites with a simulated router are checked for it in netif
  phase P3b.

Round 30 (2026-11-16): **netif proof round; docs only**
(`specs/netif.md` round proof, §8.2). Throwaway probes on euc-hel-0
tested the open netif assumptions. netif's delivery phases are renamed
`N0`–`N8` → `P0`–`P8`. Points that touch this file:
- The `cilium` preset's neighbours matter: IfState deletes any named
  network namespace no owner claims. Rootful Podman's `netns-<uuid>`
  needed its own ignore (N22); a new runtime on a cluster node needs
  the same check.
- dhcpcd 10.3.2 loses DHCPv4 or DHCPv6 after a carrier change (N16).
  Every DHCP underlay of a cluster node is affected until netif phase
  P3b fixes it.
- A virtio NIC cannot be matched through IfState `identify` by its
  parent device; netif will use a udev `.link` rename for `match.path`
  (N26). D61 is unchanged: `.link` files are udev's, not networkd's.

Round 29 (2026-11-16): **the netif contract is widened to the whole
fleet; docs only** (`specs/netif.md` round use-cases, decisions N20–N29,
use cases U1–U11). Points that touch this file:
- netif never renders NAT, tunnels, routing protocols or cluster
  networking (N20). A NAT gateway for other machines is a separate
  service, planned later.
- A `modes` clanService names each machine's modes; routed-fabric,
  wireguard-mesh, k3s and rke2 gate on it (N24).
- **Open design, owned by this file:** a roaming single-node cluster
  (kamrui-h1's `kubernetes` mode) uses its routed-fabric loopback as
  node address and runs ClusterMesh over the fabric (N27). Not designed
  yet.
- **Open design, owned by this file:** the home router's ECMP towards
  Kubernetes nodes on its LAN, and whether those BGP sessions run
  directly on the LAN or in tunnels (N10).
- The netif export is not version-bumped: version rules wait for a real
  consumer (N14). This replaces round 28's `schemaVersion` 2 note.

Round 28 (2026-11-16): **the netif contract is refined before phase P3b;
docs only** (`specs/netif.md` round P3b-spec, decisions N16–N19). Points
that touch this file:
- netif links become firewall-untrusted by default (N19). routed-fabric,
  wireguard-mesh, k3s and rke2 open their own ports and never rely on
  netif trust.
- `pathMtu` (N17) is the underlay MTU routed-fabric and wireguard-mesh
  prefer; it closes invariant 21's gap in P3b.
- The netif export moves to `schemaVersion` 2 (zones, `pathMtu`,
  prefix delegation as a runtime fact).

Round 27 (2026-11-15): **netif phase P3a is implemented** (`specs/netif.md`
N15): `match.mac`, a missing NIC fails `ifstate.service`, and the checked
`extraSettings` passthrough. Suite `netif-match`.

Round 26 (2026-11-15): **netif phase P1 is implemented** (`specs/netif.md`
round P1). The Cilium and VM ignores that D61 hard-coded in the shared
IfState base are now presets of the ownership registry (`lib/ownership.nix`);
the Cilium preset is on wherever k3s or RKE2 runs. Suite `netif-registry`.

Round 25 (2026-11-15): **host networking has its own contract,
`specs/netif.md` (decisions N1–N14); docs only.** It is the status authority
for netif, the shared IfState base and the ownership registry, and it
supersedes D50, D53 and D61 where they conflict. In short:
- each mode (a NixOS specialisation, switched by reboot) has one manager,
  IfState or NetworkManager;
- iwd owns Wi-Fi in every mode;
- an ownership registry keeps IfState away from Tailscale, iwd, Cilium and
  VM taps;
- each mode provides `network-online.target` for session daemons.

The model was probe-verified on euc-hel-0 before it was written down. netif
stability work (phases P1–P6) comes before further cluster work. The
data-plane hardening plan's phase 4 is folded into netif phase P3.

Round 24 (2026-11-11): **the repo follows the external-systems org standard
(D66); no service behavior change.** The artifact flake is the input
`org-pkgs` (never `pkgs`), and `nixpkgs`, `flake-parts` and `import-tree`
follow it. `org-pkgs` `flakeModules.default` provides treefmt (every nixf
rule), the docs site and deck, the lock-sync check and the VM-test runner,
so the `dev` partition, `formatter.nix`, the `presenting` docs builder, the
local VM adapter and the local `vm-test` app are gone. Root modules live in
`flake-parts/` (import-tree). The dev shell is devenv. CI is the org
`ci.yml`. VM suites are registered in `clanTests` and run through the org
`vm-test` on euc-hel-0: one suite per sandboxed build, and `vm-test --all`
runs suites side by side within the `vmTests.parallel` budget, rerunning a
suite that failed under load alone (`PASS(!)`). A run passes on a zero exit
status, and logs go to `.vm-tests/<suite>/`. Test scripts group steps in
`subtest` phases; `*_OK` markers stay as progress lines that the runner no
longer reads. k3s and RKE2 suites testing one contract share one body in
`lib/kube-cluster/tests/vm/`.

Round 22 (2026-10-30): **allocate fabric and mesh values once with clan vars
(D64).** Public, non-deployed generators allocate routed-fabric loopbacks,
node ASNs, adjacency ports and transfer prefixes, and wireguard-mesh node
addresses. Evaluation reads the committed values instead of recomputing them
from machine or instance names. Explicit per-machine and per-adjacency pins
remain collision escapes. Fleet/host collision and pool-disjointness checks
name the targeted regeneration or settings fix; interface names, FRR symbols,
link-local addresses, and cluster-level derived identities remain hash-derived
by design.

Round 21 (2026-10-29): **data-plane correctness and stable convergence
(D63).** BGP/BFD exposure is limited to fabric WireGuard interfaces and
source-restricted declared upstream peers; every IfState WireGuard listen
port is reserved against ephemeral-port reuse. Eval rejects source-return
and netif policy collisions, incompatible literal endpoint families,
unreachable mesh pairs, overlapping mesh AllowedIPs, cross-transport listen
ports, and overlay deploy targets. Forwarding nodes accept RAs with
`accept_ra = 2`. Fabric adjacencies use symmetric `site`/`wan` timer
profiles, a bilateral five-second FRR DelayOpen hold-down, and automatic
maximum-prefix restart. Hostname address families remain a warning because
hermetic eval never performs DNS resolution. Positive and negative nix-unit
coverage and the full static `nix flake check --show-trace` pass. Fresh VM
runs pass `netif` (`NETIF_IFSTATE_LIVE_OK`), `netif-dhcp`
(`NETIF_DHCP_RA_IFSTATE_OK`), `routed-fabric`
(`ROUTED_FABRIC_TRANSPORT_OK`, `ROUTED_FABRIC_SPINE_HA_OK`), and
`k3s-data-plane` (`K3S_DATA_PLANE_OK`). The routed-fabric suite also proves
source-return selection before `main`, negative underlay exposure, an empty
reload diff, preserved peer uptimes, and an immediately identical RIB.

Round 20 (2026-10-29): **status corrections and tooling-only phase 1; no
service behavior change.** A review found routed-fabric and netif claims that
the code or VM suites do not yet meet. Those claims stay in the target
contract and are now marked *(planned)* where they appear; the work to close
them is phased in `documentation/docs/plans/data-plane-hardening.md`, with
one hand-off prompt per phase under `documentation/docs/plans/phase-*/`. From
this round, a *VM-proven* status names its test file and a unique `*_OK`
marker the test prints; VM logs live in
`.baton-pass/vm-logs/<suite>/logs-<n>` (never committed). Verification is a
full `nix flake check` (`checks` is static-only), formatting is alejandra,
breaking changes need no shims, and `targetHost` stays on the underlay
(AGENTS.md rules 2 and 9–11).

Phase 1 is implemented on PR #2 (pending merge). It uses alejandra, statix,
deadnix, and nixf-diagnose through treefmt-nix. The nixf-diagnose gate is
limited to `sema-primop-removed-prefix`, rejecting redundant `builtins.`
prefixes when the prelude builtin is unshadowed. Development inputs and the
checks, formatter,
documentation, slides, and development shell outputs live in a flake-parts
`dev` partition so consumers do not lock `nix-unit` or `presenting`. The root
flake has no test-only follows or nix-unit wrapper: the check evaluates the
root `tests.systems` output directly with offline input overrides. Direct
evaluation exposed two malformed fleet-check diagnostic renderers; their
message formatting is corrected without changing any assertion, and eval tests
cover both collision messages. `apps.<system>.vm-test` builds one suite from
`legacyPackages.<system>.vmTests`, atomically allocates the next numbered
build log under `.baton-pass/vm-logs/<suite>/`, fails on log-creation errors,
records cached output paths, and uses a plain build for `--rebuild` when no
cached output exists; VM suites remain outside `checks`.

Round 19 (2026-10-28): **the artifact flake is the packaging and shared-input
authority (D62).** `external-systems/pkgs` pins nixpkgs and flake-parts, owns
the IfState/Kubernetes overlays and per-system airgap artifacts, and remains a
replaceable transitive input. `clanServices` follows those shared inputs,
re-exports the overlays, and consumes published manifests and images instead
of rebuilding them. VM suites now live only under
`legacyPackages.<system>.vmTests`; `checks` is static-only.

Round 18 (2026-10-27): **IfState 2.5.1 is the exclusive static networking
renderer (D61).** `netif`, `routed-fabric`, and `wireguard-mesh` render
`networking.ifstate.settings`; systemd-networkd, netdevs, scripted network
units, and `networking.interfaces` ownership are removed without shims.
The shared per-machine base applies `inputs.pkgs.overlays.ifstate`,
disables competing managers, ignores Cilium-owned interfaces/table 200,
and preserves hook daemons with `KillMode=process`. Inventory remains the
source of truth for links, addresses, WireGuard peers, static/policy routes,
rules, and sysctls; `ifstate.service` reconciles changes live without
reboot. DHCPv4/DHCPv6 uses per-link hooks, IPv6 SLAAC uses kernel RA, and
WireGuard private keys remain runtime includes from clan vars. FRR/Zebra
owns dynamic routes; Cilium owns its datapath. The complete netif,
routed-fabric, k3s, and RKE2 native/tunnel/selective/external VM matrix is
green on this tree. Round 17's generic transport, leaf/spine fabric, and
ClusterMesh contracts are implemented; historical target wording below is
updated to that status.

Revised 2026-10-24 (round 16, after `1291c21`): **composable fabric
roles and dependency-free network diagrams.** `routed-fabric` now has two
mutually exclusive topology roles, `member` and `hub`; per-machine
`access = member | client | admin` controls route consumption, and
optional `border` configuration owns external/upstream transit. These
three axes are orthogonal: borders need not be hubs, hubs need not be
borders, and access no longer consumes a topology role (D56). Fabric
hubs, borders, default gateways, DHCP, NAT, and Kubernetes Gateway API
remain distinct concepts. Two hubs are the HA profile, not a maximum;
stateful NAT failover is not implied by routed ECMP. A versioned,
non-secret, read-only (`readOnly = true`) `clan.networkFacts` NixOS interface is
the neutral seam from which a consumer-owned nix-topology wrapper can
render buildable diagrams without adding a nix-topology dependency to
clanServices (D57). The facts cover all build-time-declared networking;
dynamic runtime state is labeled, never invented. New decisions D56–D57;
revised: D8, D9, D11, D13, D33, D44, D51, D52. Docs-only under A4 — no
implementation or VM evidence is claimed; the retained baseline stays
5 green / 7 red VM suites.

Amended 2026-10-25 (round 16, member DNS deferral): **no member-facing
cluster DNS in the MVP.** `access` governs ROUTES only — `client` adds
VIP routes, `admin` adds pod/ClusterIP routes; the fabric and the
bootstrap bundle render NO CoreDNS zones for members (no instance-zone,
svc, or pod zones, to any access level). Admin machines still reach
pod/Service IPs over those routes and resolve their names day-2 through
Kubernetes-side automation such as external-dns. In-cluster DNS is
unchanged: the clan-rendered CoreDNS still serves `cluster.local` inside
every cluster (D46). Revised: D13, D22, D33; §3.1–§3.3, §5 invariant
10, §6.8, §6.13, §7, §8, §9, §10.

Round 17 (2026-10-25, retained): **docs-only contract lock — generic
node transport, spine/leaf fabric, ClusterMesh placement/exposure.**
Under A4 this round lands without code changes; no implementation or
new VM evidence is claimed. **D58** defines a generic, shared, neutral
`node_transport` schemaVersion 2, declared OUTSIDE `lib/kube-cluster`:
stable dual-stack node addresses per instance/endpoint; every datapath
interface keyed by its Linux interface name, each with its MTU; exactly
one `directRoutingDevice` naming one of the exported interfaces;
`datapath.mode = native | tunnel` plus the tunnel protocol; for native
mode `routeExchange = local-router` — daemon-neutral, never
`local-frr`/`local-bgp`; and the independent exposure capabilities
`internalLoadBalancer` and `nodePort`. The schema is open — other
route-exchange or tunnel modes are representable — but strict validated
profiles are the initial surface: unsupported profiles are eval-rejected
until implemented and tested. From 5R5, k3s/rke2 consume ONLY
`node_transport`
and never branch on provider service names. **D59** renames the fabric
topology roles `member`/`hub` → `leaf`/`spine` (`access =
member|client|admin` stays — membership, not topology); the adjacency
graph is derived symmetrically — every unordered spine pair is adjacent
automatically, every leaf attaches every spine by default (an explicit
spine subset is allowed), and mutual hub lists are gone; spine-only full
peering is NOT a full fabric mesh (there are no leaf-leaf edges).
`routed_fabric` and `networkFacts` moved to schemaVersion 2, and
`kube_cluster` moved from schemaVersion 3 to 4 in 5R5 with revised
datapath/exposure facts and no shims.
**D60**
locks ClusterMesh placement and exposure: mesh groups require identical
datapath mode, tunnel protocol, and maxConnectedClusters; apiserver
exposure is `auto | internal-load-balancer | node-port |
external-load-balancer` with pinned-VIP internal for the
clustermesh-apiserver ONLY (host offset 79 / 0x79
in the D10 pool, explicit `lbipam.cilium.io/ips` projection; mirror
Services get a separate, future allocation — no offset-79 sharing),
no-replica NodePort (default 32379, optional explicit override), and
external class+DNS semantics; normalized `mesh.*` settings carry the
contract. Member-facing private DNS is wholly day-2 — the MVP renders no
member zones, no private DNS service, and no private CoreDNS VIP (D22
revised again). `wireguard-mesh` is now a SUPPORTED
tunnel transport (Cilium tunnel/VXLAN + nodePort), not pending
retirement. Native-mode Cilium MTU = the minimum interface MTU; VXLAN =
minimum minus 50. There are no external consumers or deployments of
these schemas, so the breaking renames ship without migration shims. New
decisions D58–D60; revised: D9, D11, D12, D33, D44, D47, D49, D51, D52,
D54, D56, D57.

Amended 2026-10-26 (round 17 correction, retained): **ClusterMesh
control-plane exposure is IPv4-only.** The pinned Cilium v1.20.3 chart
proves the round-17 dual-stack control-plane VIP assumption false: the
clustermesh-apiserver Deployment embeds etcd with
`--listen-client-urls=https://0.0.0.0:2379` (IPv4 wildcard;
`--advertise-client-urls=https://localhost:2379`) and the template has
no dual-stack listener knob, so an IPv6 control-plane VIP would be
undialable. D60/D10 internal exposure therefore pins ONE IPv4 VIP at
host offset 79 / 0x79 — `172.16.<id>.79` — with no ClusterMesh IPv6 VIP
and no `RequireDualStack` advertisement; NodePort publishes every
selected node's stable IPv4 address; external exposure uses DNS (a
runtime A record); certificate SANs carry published IPv4/DNS endpoints
only, never unreachable IPv6. The ClusterMesh DATA plane remains
dual-stack (§3.2, §5 invariant 2); no unrelated dual-stack data-plane
or BGP requirement changes. Revised: D10, D30, D44, D60; §3.2, §6.5,
§7, §10, §11.

Round 15 (2026-10-24, retained): **routed-hub MVP, routed-fabric,
multi-instance netif, selective ClusterMesh, nftables-only.** The
supported fabric topology became routed hub/spoke only: one WireGuard
interface per declared adjacency, full mesh dropped from the supported
and tested surface (D51); `fleet-routing` was renamed `routed-fabric`;
`netif` became multi-link and multi-instance with cross-instance
assertions (D53); ClusterMesh defaulted to full peering within one fabric
with explicit symmetric selective peers (D54); AllowedIPs/MTU/source-return
transport blockers, nftables-only firewall with kube-proxy off and
`install-iptables-rules=true`, fabric-scoped Node IPAM, netif bridge
plumbing for KubeVirt attachment, and the dual-AF local Cilium↔FRR
session were closed contractually (D51/D55). New decisions D51–D55;
revised: D8, D9, D11, D13, D33, D41, D43, D44, D47, D50. Round 16
supersedes its four-role and inferred-hub-membership model.

Round 14 (2026-10-24, retained): **FRR, routed WireGuard, and native
Cilium.** The data plane moved to point-to-point host WireGuard, one FRR
routing stack per host with Zebra-owned kernel routes, and Cilium native
routing with multi-pool IPAM. BIRD, VXLAN, and the
ordinary-mesh-plus-auxiliary-routed-interface model are superseded. New
decisions D47–D50; revised: D8, D9, D11, D13, D19, D33, D41, D44. This
round landed docs-only under A4; the BIRD implementation at checkpoint
`2995ac3` is legacy and is not round-14 acceptance evidence. Its
retained baseline is 5 green / 7 red VM suites. The per-remote-machine
interface model and the `fleet-routing` name were revised again in round
15 (D51/D52).

Round 13 (2026-10-22, retained): **data-plane-only scope reduction.** The
contract has exactly two verifiable promises — the Bootstrap contract and
the Data-plane contract (D39). Everything else that was spec'd as
clan-rendered in-cluster software is revoked and becomes documented day-2
GitOps patterns. Round history is retained in §4 with per-decision status.

Round-8 amendments (2026-10-20, retained): **A1** artifact flake packages
the last 3 k8s minors per distro (→ D34). **A2/A3** application-plane
credentials are never clan vars (→ D35, narrowed further in round 13).
**A4** spec locks land without code changes in the same commit — rounds
13, 14, 15, and 16 land docs-only; code changes are scheduled in §8.

## 8. Delivery plan (phases; each lands lib + both distros + docs + pins +
tests together)

- **0 done** — canonical import (`896acdf`).
- **1 done** — scope-reduction execution (docs-only round 13 landed first,
  per A4): out-of-contract code deleted (traefik renderers and inputs,
  cert-manager + sealed-secrets renderers/inputs, gateway-api-crds input);
  `lib/rancher-cluster/` renamed to `lib/kube-cluster/` (D45); interfaces
  pruned to bootstrap + data plane; `distroDefaults` knob (D42); static
  gates green.
- **2 done** — artifact flake narrowing (external-systems/pkgs): drop
  envoy-gateway/cert-manager/flux/external-dns/multus/sealed-secrets
  components + freshness checks; keep distro runtimes (3 minors), Cilium
  chart + committed inflated manifest, go-httpbin; add Cilium image
  airgap set; clean-public-fetch proof; CoreDNS image artifact added for
  D46 (2026-10-23). Consumed at pinned rev
  `feb7946fa83769f839ab5f835d3c84bd93b43fa5`.
- **3 done** — kubenix bootstrap bundle + bootstrap-apply oneshot
  (`clusterInit` node, SSA, `bootstrap.apply` off-ramp, D40); canonical
  Cilium profile with Node IPAM (D41); pools (D8); ETP-Local rendering;
  override validation. Implementation notes: the committed base manifest is
  imported into kubenix's typed tree with a pure-Nix YAML-subset parser
  (kubenix's own importYAML is yq-based IFD — forbidden by D26);
  `cilium.helmValues` overrides are limited to the layer-2-expressible
  profile tree (untranslatable keys throw at eval — §6.4 wording adjusted);
  clan-rendered CoreDNS in the bundle gives every distro the same DNS
  base (D46, added 2026-10-23 — supersedes the interim "minimal rke2 runs
  no distro CoreDNS" state); data-plane VM suite registered per distro
  (`k3s-data-plane`, `rke2-data-plane`).
- **4 done** — host-wireguard transport, hashed ids, topology, dual-stack
  exports; one-cluster-per-node assertion. Implementation notes
  (2026-10-23): `cilium.id` defaults to the sha256-based hash of the
  instance name mapped into 1–127 (pure Nix, no IFD); all id consumers
  (CIDRs, clusterDNS — 10th address of an explicit service v4 CIDR — and
  HAProxy ports) use the resolved id; explicit ids > 127 require explicit
  v4 CIDRs. Topology labels (`topology.kubernetes.io/region|zone`,
  default = instance name, per-machine overrides, empty = eval error,
  invariant 7) render into the distro node labels. The `kube_cluster`
  custom export interface (renamed from `rancher_cluster`, D45) publishes
  schemaVersion/identity/CIDRs/meshGroup/fabric source/member mesh
  endpoints incl. effective topology/pool handoff facts from both distro
  services; `node_transport` gained topology fields. Fleet-wide
  assertions (id collisions, duplicate names, same-group pod/service CIDR
  overlap, node-in-two-clusters across rke2+k3s (D16), mesh-group
  transport consistency) are `clan.checks` computed from the
  `kube_cluster` exports by the shared lib's fleet-checks module
  (wired into this flake's own clan and into the eval-test throwaway
  clans; consumers wire `clan.imports = [ fleetChecksModule ]`).
  All-or-none transport posture (§6.3) was a per-instance assertion;
  since round 67 every member rides the fabric (D76).
  Wireguard-mesh addresses were historically hash-derived; D64 replaces
  that derivation with committed public node allocations while preserving
  the one-shared-multi-peer-interface transport model.
- **5R0 done (docs only)** — round-14 FRR/per-pair-WG/native-Cilium
  contract, inventory-owned netif family, node-bgp delivery, and delivery
  re-plan. No implementation or VM claim. Rounds 15–16 supersede its
  per-remote-machine transport and fleet-routing naming (5R1–5R4 below).
- **5 legacy checkpoint, not accepted** — `2995ac3` contains BIRD/VXLAN
  Phase 5 work; retained baseline 5 green / 7 red. It is superseded by
  rounds 14–16 and is not a base for further BIRD debugging.
- **5R1 done (implementation + suites registered 2026-10-25; no new
  green claim)** — `netif` (multi-link, multi-instance,
  cross-instance assertions, endpoint exports) and the ROUND-16
  `routed-fabric` (per-adjacency WireGuard member↔hub + optional
  hub↔hub; eBGP/BFD/
  Zebra with next-hop-self; AllowedIPs dual semantics incl. 0/0 crypto
  ACL; source-policy return routing; underlay-derived MTU) implemented
  with versioned exports/network facts, eval tests, and hermetic
  transport/netif suites registered. The leaf/spine symmetric graph is
  the round-17 TARGET (D59) — implemented in 5R5, not here. Round 17 is
  docs-only, so suite
  green-ness is not re-claimed here; the retained baseline stands.
- **5R2 done — both repos** — the pinned Cilium base manifest was
  re-inflated and committed with native-routing defaults (D26 layer 1);
  the local Cilium↔FRR dual-AF session, multi-pool exchange,
  native CIDR/device/MTU invariants, iptables-nft assertion, and
  node-bgp/shared-bgp delivery landed in the shared lib + both distros.
  The full ClusterMesh phase landed with D60 in 5R5.
- **5R3 done** — selective ClusterMesh policy, topology/access/border
  filtering, and full/external regressions are implemented and VM-proven
  for k3s/RKE2 on native and tunnel profiles. The obsolete
  BIRD/VXLAN/fleet-routing modules, helpers, fixtures,
  `lib/import-flake/`, and `lib/inputs-module.nix` are deleted outright.
  `wireguard-mesh` is the supported tunnel transport (D58; revoked by
  D72, removed in round 53).
- **5R4 done** — `clan.networkFacts` schemaVersion 2 parity, deep-eval,
  secret-free/dynamic-state invariants, and the consumer-wrapper diagram
  proof are covered by eval tests (D57/D59); nix-topology remains
  consumer-owned.
- **5R5 done — round-17 contract** — generic `node_transport`
  schemaVersion 2 outside `lib/kube-cluster` with no provider-name
  branching (D58); `leaf`/`spine` with the symmetric derived graph (D59);
  full/selective ClusterMesh placement/exposure (D60); and the supported
  `wireguard-mesh` tunnel/VXLAN profile (removed by D72, round 53). The
  native, tunnel, selective, and external eval/VM suites were green.
  Breaking schema changes shipped without migration shims.
- **5R6 done — IfState-only networking (round 18, D61)** — replaced all
  systemd-networkd/netdev and scripted network rendering with IfState
  2.5.1; added the shared overlay/base, runtime-secret includes, DHCP/RA
  hooks, Cilium/FRR ownership ignores, live reconfiguration, and hermetic
  dependent regressions. No machines were deployed and no compatibility
  renderer remains.
- **6** — control domain: mirror Services (D30), `gitops-hub` identities
  + secret-sync + read-only credential (D43/D38). (The ClusterMesh data
  plane itself is 5R2(4) → 5R5, D60.)
- **7** — PKI ops + rotation runbooks/scripts, RKE2 CIS suite (D25),
  CCM knob + fake-CCM test, GitOps-handoff proof suite (D44),
  `distroDefaults` suite.
- **8** — borg migration + upstream review: home consumes `netif` and
  `routed-fabric`, removes `hostSpec.networking`/`machines.json` static-IP
  ownership, and salvages borg facts/runbooks only before archival.
- Reserved: upstream `kubernetes` distro implementation (D23; spec'd,
  hard requirement), MCS-API, clan-operator (per-agent read-only
  identities beyond D38, tenant lifecycle).

