# Use cases

What the services are built for. The contract page is
[The data plane contract](architecture/data-plane-contract.md); the full
table with evidence and open questions is `specs/use-cases.md`.

| # | Use case | Proven in VMs | Open |
|---|---|---|---|
| 1 | **Hetzner cluster.** RKE2 on Cloud VMs and bare-metal machines, dual-stack. Public ingress by edge ECMP: entry addresses (a routed block, a failover address, a floating IPv6 subnet) spread over every backend | the join cluster of two machine classes, BGP pools, edge ECMP, the floating-ip decider, the hostile suites | the mix of machine classes on a real Hetzner project |
| 2 | **Home router.** Replaces the ISP box, is a Kubernetes node, serves zones over VLANs, announces Service addresses into the fabric | the router, a router that is a k3s node, the WAN link | the router as an RKE2 node; a public Service address at home; guests in a fabric zone need the zone link as a Cilium device (proven in round 3) |
| 3 | **Personal devices.** Fabric clients (`client` or `admin`), switched by mode, on unknown networks | access levels, a fabric leaf in one mode, Wi-Fi | a leaf behind NAT, roaming |
| 4 | **Steam Deck.** Gamescope by default, a developer mode with a fabric client | modes, NetworkManager, Wi-Fi | Jovian itself cannot run in a VM |
| 5 | **Developer machines.** Gaming, developer and single-node Kubernetes modes | modes, a cluster in one mode | none |
| 6 | **Machines beside the cluster.** Prometheus, Grafana, Headscale as plain services: they scrape node ports, pods push to them | scrape allowances, host services, `monitoring`, `admin` access | none |

The machine classes under these cases are in
[netif: use cases](netif/use-cases.md).
