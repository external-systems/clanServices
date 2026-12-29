# The tailnet as the base network

- Status: **plan, decided by the owner in its first round** (2026-12-28).
  Nothing here is built. No clause of `specs/data-plane-contract.md`
  changes until a suite proves the part it needs.
- It replaces the direction of `specs/production-target.md` and
  `specs/native-sites.md` where they differ. Those files go with the code
  they describe (Q7).
- "To prove" marks a claim that no probe of ours has shown. Results land
  in `specs/evidence/<date>/tailnet-*.md`.
- To continue in a new session: read this file, then the newest evidence
  file, then take the first open item of "Progress".

## Progress

- [x] The last version of the old design is merged (#158).
- [x] Probe G in VMs: passes in native, VXLAN and Geneve mode, both families
      (`specs/evidence/2026-12-28/tailnet-g.md`).
- [x] Probe G with BGP on real servers: routes by themselves, an elastic worker
      with no deploy, an entry on a cluster node, a silent death, the relay
      (`specs/evidence/2026-12-28/tailnet-bgp.md`).
- [x] Native against tunnel mode on real servers: native is five to ten times
      faster. Q5 is decided: native only.
- [x] The death of an entry, with BGP, in VMs: 1 of 600 requests lost, plus the
      time the provider needs to move the address.
- [ ] The same on real servers, with long connections.
- [ ] The other probes of "Steps", in that order.
- [x] Round 2 of the questions.
- [x] The new spec, the keep/change/delete list, the build order: a proposal,
      `specs/tailnet-services.md`. Accepted; round 3 is answered in its §12, building has started.

## The shape that works (2026-12-29)

Proven on real servers, see `specs/evidence/2026-12-28/tailnet-bgp.md`. It
replaces the GRE device and the neighbour service of the first plan.

- **Entry:** FRR with a listen range on the tailnet range and one multipoint
  `ip6tnl` device. No worker is named anywhere. The kernel spreads over the next
  hops that BGP brings, IPv4 with IPv6 next hops (RFC 8950).
- **Every node:** FRR between Cilium and the entries. It gives BFD, which Cilium
  lacks, and brings the reply route.
- **Worker:** one point-to-point `ip6tnl` per entry for the replies. Entries are
  few and fixed; workers come and go.
- **An entry may be a cluster node**, with a veth pair for its own pods.
- **To decide:** a small helper on the entry that keeps one resilient nexthop
  group. Without it every join or leave kills long connections of healthy
  workers (18 of 40 on a join); with it none.

**How to run the probes:** `specs/evidence/2026-12-28/tailnet-probes/`, copied
to a machine with KVM and about 16 GiB free for each run:
`./run bgp-cilium.nix 'peering = "frr"; mode = "native";'`. `mode` is `native`,
`vxlan` or `geneve`. Findings are printed, the full log is beside the script.

**Verdict: worth doing.** Elastic nodes, remote workers and multi-cloud get much simpler. Two things do not go away: ECMP from a border to many nodes does not work over the tailnet by itself, and same-site traffic gets slower. No service code is written in this plan.

## What decides, in this order

1. The client's address reaches the pod: a must.
2. Flexibility: elastic nodes, remote workers, several clusters and pod pools.
3. Network quality: few lost requests when something dies, no stuck large packets.
4. Speed: measured and reported, but it only breaks a tie.

## What I already know

- **Native routing:** should work. Each node advertises its own pod ranges as subnet routes, Headscale approves them by tag, SNAT is off. To prove.
- **Node IP:** Headscale cannot set it, and 0.30 beta has no call for it (checked in its source). k3s and RKE2 already get all settings from a YAML file here, not from CLI flags. Nix keeps writing the fixed `config.yaml`. After joining, a small unit writes only `node-ip` (IPv4 and IPv6) to a second file, `config.yaml.d/50-node-ip.yaml`, before k3s/RKE2 starts. Both merge that folder by themselves. No `node-ip` flag may be set, because a flag beats the files. The IP stays the same while Headscale's database lives, so that database needs backups.
- **Address range:** can be changed, but only inside `100.64.0.0/10` and `fd7a:115c:a1e0::/48`. One range per Headscale. Clusters share it and are told apart by tags.
- **ECMP is the big hole:** WireGuard picks the peer by destination address, and accepts from a peer only addresses that belong to it. So over the tailnet a border cannot spread one Service IP over many nodes, and cannot pass on a client's own address, without a tunnel. ECMP has to happen outside the tailnet, or a proxy or Cilium has to do the second hop. See "Getting traffic into a cluster".
- **MTU:** in native mode there is no double encapsulation: pods get the full tailnet MTU, and Tailscale's safe default of 1280 is just enough for IPv6.
  - In tunnel mode (VXLAN or Geneve) pods lose 50 to 70 bytes. Inside 1280 that breaks IPv6 in pods, so tunnel mode needs a raised tailnet MTU and evaluation refuses 1280.
  - The MTU becomes a clanService option, one value for the whole tailnet, default 1280. It sets `TS_DEBUG_MTU`, a debug setting of Tailscale.
  - Expected ceiling: 1390 on Hetzner's private network, 1420 over a normal 1500 link. To test.
  - Only option G below (a plain tunnel inside the tailnet) adds a second layer. For IPv6 it needs a raised MTU, so evaluation refuses it with 1280.
- **Packet marks:** the article's fix covers VXLAN only. Native routing probably has the same clash and needs a wider rule.
- **Speed:** 2.3 to 5 Gbit/s between two of your servers, against 6.4 to 7 without the tailnet. A tunnel inside the tailnet (VXLAN, Geneve, `ip6tnl`) brings it down to about 0.5.
- **Cluster Mesh:** only its control endpoint is IPv4. Our own spec says its pod traffic is dual-stack.
- **etcd:** k3s does not support embedded etcd across sites. Managers stay close together, and the docs will say so.
- **Headscale down:** a rebooted node needs the cached network map. That is a feature of the Tailscale client (1.104 or newer), not of Headscale. Headscale's part is to switch it on for each node through `nodeAttrs` in the policy (`cache-network-maps`). Headscale accepts `nodeAttrs` since 0.29, but its source never names this feature. One outside test saw it work with Headscale 0.29.4, without a full reboot. To prove, with a real reboot.

## Getting traffic into a cluster: all the options

- **A. Envoy on the entry nodes (my default).** The public IP lands on a node that runs Envoy itself. Envoy then sends to pods anywhere over the tailnet. No second tunnel. Client address: kept for HTTP, by PROXY protocol for TCP. `edge` has this today as the entry kind `local`.
  - **Host-network variant:** yes, Traefik or Envoy can run as host-network pods that listen only on the floating IPs, with native routing underneath. The proxy sees the real client address and passes it on as in A. The pods run on every entry node, and the one that holds the address serves. Cost: the proxy shares the node's network, so a break-in there reaches further. A normal LoadBalancer Service with `externalTrafficPolicy: Local` gives the same result without host network, so I'd use that and test both.
- **B. BGP to a real router on the same network (my default at home and on bare metal).** Cilium speaks BGP to the router over the LAN, not the tailnet. True ECMP, client address kept, no tunnel. Needs a router and nodes that can hand packets straight to each other.
  - **Why not on Hetzner Cloud:** FRR runs fine there, on every node or on a router VM, and the BGP sessions come up. The packets are the problem. Every packet between two servers passes Hetzner's own router, which ignores the next hop that BGP chose. It allows one target per route, so no ECMP, and drops packets that carry a client's address as sender.
  - **What does work there:** FRR on each node or on a router VM, plus the plain tunnel to the chosen node. That is exactly option G. A router VM is allowed as the entry, but it adds a hop, a cost and one more thing that can fail, so the nodes do it by default.
  - Hetzner's dedicated servers on a vSwitch are a real shared network, so B should work there. To test when you have them.
- **C. Cilium does the second hop.** Any node takes the public IP and Cilium forwards to a pod on any node. No tunnel, works for every TCP and UDP Service. The pod sees the node's address, not the client's. Cilium's DSR mode would keep it, but the reply would leave from the wrong server and Hetzner should drop it.
- **D. `ingress` (Traefik on the host).** Works on a node or outside the cluster. Same client address rules as A.
- **E. Several entry nodes with a public IP each, spread by DNS.** Adds capacity to A, C and D. Failover is only as fast as DNS or the moving address.
- **F. The provider's load balancer.** No own code, but it costs money per cluster and ties us to the provider.
- **G. A plain tunnel inside the tailnet (IPIP or GRE, no second encryption).** Public IP on a Kubernetes Service, ECMP to pods on many nodes, and the client's address kept, for any TCP or UDP. The only option on Hetzner Cloud that does all three. (Without the tunnel, a Service keeps the client's address only while its pods run on the node that holds the public IP.) Costs 40 bytes per packet and needs a raised MTU for IPv6. **Required; proven on real servers.** A worker sends about 0.65 Gbit/s to the outside through it.
  - **Does Cilium's VXLAN or Geneve mode replace G?** I expect not. Cilium's BGP works in both modes, but it only announces addresses: the ECMP is still done by a router in front. Cilium forwarding to a pod on another node hides the client's address in both modes. Its Geneve DSR mode keeps it, but the reply leaves from the pod's own node with the floating IP as sender, and Hetzner should drop that.
  - Both modes get the full test anyway. If tunnel mode does all three on Hetzner, native routing stops being a requirement. If it needs G as well, the order above decides which mode becomes the default.
- **H. The tunnel of `edge` beside the tailnet, as today.** No double encapsulation, but it is bad for elastic nodes: every entry node needs each worker's key and address when Nix builds, so each new worker means a deploy of the others. Workers behind NAT cannot join at all. In G a new worker is only a new tailnet address and a BGP session, found while running.

**Advice:** public IPs on Kubernetes Services with the client's address kept is a firm goal. So G is part of the design for Hetzner Cloud, B does the same job at home without a tunnel, A stays for HTTP, and C is for Services that do not need the client's address. H is dropped for the new design. Its code stays only until G has passed its test. All of A, B, C and G get the same test: speed, client address, and requests lost when a node dies.

## Native or tunnel mode, and which IPAM

- **All three IPAM modes work in both Cilium modes** (Cilium 1.20 docs: `kubernetes`, `cluster-pool`, `multi-pool`).
- **Native mode: `kubernetes` IPAM.** Each node has one fixed block per family, known on the Node object before Cilium runs, so one stable subnet route per node. `multi-pool` works too, but nodes gain and lose blocks while running, so a small program must keep the advertised routes in step.
- **Tunnel mode: `multi-pool` IPAM.** The tailnet never sees pod addresses, so blocks can come and go freely, and you get several pod pools per cluster. `kubernetes` works as well and is the simplest.
- **What tunnel mode wins:** no pod routes in Headscale, a simpler policy, free choice of pools, no clash of pod ranges on the tailnet.
- **What tunnel mode costs:** 50 to 70 bytes per packet, a raised tailnet MTU for IPv6, more CPU, and machines on the tailnet cannot reach pods directly.
- **What tunnel mode does not decide:** public IPs with ECMP. Both modes offer the same BGP, and both probably need G on Hetzner Cloud. The tests decide this, not the plan.
- **Your list, checked:**
  - Native, "admin machines reach pods directly": probably not a real gain. In tunnel mode one or two nodes can advertise the whole pod range to the tailnet and pass admin traffic on. To test.
  - Native, machines outside the cluster and pods reach each other (Prometheus scrape and push): native does this best, but tunnel mode should cover it.
    - Pod to outside (push): works in both. In tunnel mode the other side sees the node's address, not the pod's.
    - Outside to pod (scrape): in tunnel mode it goes through the nodes that advertise the pod range. The pod sees that node's address, and those nodes are an extra hop.
    - What only native gives: both sides see real pod addresses, so Headscale rules can name pod ranges. That matters only if you want such rules.
    - Test: a Prometheus on a machine outside the cluster scrapes a pod, and a pod pushes to it, in both modes, also with one advertising node down.
  - Native, performance: real, size unknown. To test.
  - Tunnel, `multi-pool`: native can do it too, but needs an extra program that keeps the routes in step. In tunnel mode it just works.
  - Tunnel, ECMP with the client's address: not a gain of tunnel mode. That comes from G, which should work the same in both. To test.
  - Tunnel, one you did not name: Headscale never handles pod routes, so elastic nodes need no route approval, and the packet mark fix from the article fits as written.
- All clusters of one Cluster Mesh must use the same mode.

## Steps

1. Done: #158 is merged, and its consumer. This branch is `tailnet-base`. This plan, your answers and all evidence go in git there, in a draft PR. Nothing important stays in a scratchpad, so another machine can take over.
2. Grill in rounds. Each answer becomes a decision in the spec at once.
3. Probes in VMs first, then on the owner's Hetzner servers, each with a pass or stop line:
   - **first: option G.** A floating IPv4 and IPv6 on a Service, pods on three nodes, traffic spread over all, the pod sees the client's address, few requests lost when a pod's node or the entry node dies. In VMs, then on Hetzner. Run with Cilium in native and in tunnel mode, and with an elastic worker joining and leaving while traffic flows. Speed is compared with the tunnel `edge` has today. If it fails, the fallback is A with PROXY protocol, not H
   - **Cilium in native, VXLAN and Geneve mode, side by side:** Service on a floating IP, ECMP, client address, Geneve DSR on Hetzner, speed, MTU, IPv6. Native with `kubernetes` and with `multi-pool` IPAM, tunnel with `multi-pool`
     - pod to pod on two nodes, IPv4 and IPv6, 1 and 8 connections: speed, latency, small packets per second, and CPU per Gbit/s on both servers
     - under load: many short HTTP connections through a Service, with the CPU busy, plus etcd latency at the same time
     - the same runs on three real servers, on the provider's new network stack, three rounds each, all results saved in git
   - options A (Service and host-network), B and C, on both families
   - native routing on both families, with the mark clash forced on purpose
   - MTU with native routing: 1280, 1360, 1390 and 1420, for speed, CPU and lost large packets, also through DERP and a home line
   - the same with a plain tunnel (option G), and with VXLAN and Geneve as the fallback, to see what they cost
   - node IP at first boot, after a reboot, and with Headscale down
   - etcd with one manager lost and Headscale down
   - an ephemeral worker: joins, gets pods, disappears, is cleaned up
   - two clusters on one Headscale, with Cluster Mesh and separate rules
   - a worker behind NAT, direct and through DERP
   - wireguard-go load with real pods, on the provider's new and old network stack
4. Write the new spec: roles, tags, exports, generated policy, DERP role, `clan network`, and one keep/change/delete line per service with its suites.
5. Write the build order for the next session, smallest working cluster first. An old service is deleted, with its docs and specs, as soon as the new one keeps the promises we still want.

## Round 1: the owner's answers

❓ **Q1 - Speed:** may all node and pod traffic go through Tailscale, even inside one site?
✅ **Decided: yes** (2026-12-28). One path everywhere. A fast path only if a real workload needs it.

❓ **Q2 - Incoming traffic:** G for public IPs on Services on Hetzner Cloud, B at home, A for HTTP, with BGP over the tailnet used only by G?
✅ **Decided: G is preferred, if its test passes** (2026-12-28). It is tested first, with BGP ECMP to pods on several nodes, and with `multi-pool` IPAM in both Cilium modes. B at home and A for HTTP stay as options. If G fails, A with PROXY protocol takes over.

❓ **Q3 - How many Headscales:** one per clan, shared by all its clusters, people and other machines?
✅ **Decided: yes** (2026-12-28). One Headscale per clan, on a machine outside every cluster.

❓ **Q4 - Headscale down:** is it fine that new nodes cannot join, as long as running nodes keep working and can reboot?
✅ **Decided: yes** (2026-12-28). New nodes may wait. Running nodes must keep working and must survive a reboot. If the reboot probe fails, we come back to this before building.

❓ **Q5 - Cilium mode and pod addresses:** native or tunnel?
✅ **Decided: native mode only, tunnel mode is not built** (2026-12-29), after the numbers: 2.6 to 5.2 Gbit/s between pods against 0.45 to 0.54. With `kubernetes` IPAM: one fixed pod range per node, advertised as a subnet route. Text about tunnel mode above is history.

❓ **Q6 - Headscale version:** build on 0.30 beta directly?
✅ **Decided: yes** (2026-12-28). Build on 0.30 beta directly. The live server moves after the VM tests pass. No machine uses it yet, so it may start with an empty database: no backup, no restore. Backups start once cluster nodes join, because their IPs live in that database.

❓ **Q7 - Delete:** aim to remove `routed-fabric`, `wireguard-mesh` and `site` (about 11,300 lines with tests), and as much else as possible?
✅ **Decided: yes, delete as much as possible** (2026-12-28). Less code and a network that is easier to reason about is a goal of its own.
- Stays: what keeps the clan safe (`guards`, the safe network changes of `netif`), and `router`, `ingress`, `floating-ip`, `edge` (for G, A and B, without its own WireGuard links).
- Every remaining option and suite must name the promise it serves. If it has none, it goes.
- `lib/kube-cluster` is the biggest part (about 34,000 lines with tests), so most of the savings must come from there.
- Code, suites, docs, specs and decisions of the old design go in the same PR. Git keeps the history.
- Each delete PR says how many lines went.

❓ **Q8 - Open PRs:** merge clanServices #158 and its consumer's PR first, as the last stable version of the old design?
✅ **Decided: yes** (2026-12-28). #158 merges first, then the consumer is locked to `main` and merges. The servers already run it, and we compare against it. The wireguard-go option is dropped, because Tailscale replaces it.

## Round 2: the owner's answers (2026-12-29)

✅ **Q9 - FRR on every node: yes.** Cilium has no BFD and cannot bring the reply route.

✅ **Q10 - The resilient group helper: yes.** The probe is a 19 line shell loop (`tailnet-probes/keep.sh`). Proposed for the real one, not decided: Python, like the helper programs of `floating-ip` and `netif`, in the service that owns the entry role. It must react to route events instead of polling, take its group over after a restart, and remove its rule when it stops, so that FRR's plain ECMP takes over.

✅ **Q11 - Entries are static, workers are not.** Public addresses belong to chosen static machines, so entries are in the inventory. **Requirement: a worker that is not in the inventory joins without an update of any other machine.** Adding a worker must never deploy an entry.

✅ **Q12 and Q16 - Who may announce a public address: per cluster, and each entry serves one cluster.** Headscale tags let only that cluster's workers reach the entry (BGP, BFD and the tunnel protocols). An entry shared by clusters is not built: all tailnet addresses come from one range and FRR takes a listen range once, so it could not tell clusters apart.

✅ **Q13 - Tailnet MTU: 1360 by default**, an option per clan, one value for the whole tailnet.
- WireGuard adds 60 bytes over IPv4 and 80 over IPv6. The entry's tunnel takes 40 more inside, and IPv6 needs 1280 there: **1320 is the minimum** with public addresses on Services. Evaluation refuses less when a cluster has an entry.
- 1360 is at most 1440 on the wire: fits 1450 and 1500, over both families.
- 1390 fits a 1450 private network over IPv4. 1420 is the ceiling for 1500, and only when no machine of the tailnet has a smaller path (a 1450 private network, a 1492 home line). Full 1500 byte packets passed between two cloud servers over public IPv4 and IPv6.

✅ **Q14 - Elastic workers: ephemeral keys, a new name for every join.**

✅ **Q15 - Own DERP relays:** a role of the Headscale service makes chosen machines relays. No public Tailscale relays.

✅ **Q17 - Secrets of a worker outside the inventory: cloud-init**, with a short-lived join key that works once and a cluster token that can only add workers, never managers.

Later rounds, once these are settled: tags and policy, Cluster Mesh, `clan network`, and moving the live cluster.
