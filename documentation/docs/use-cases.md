# Use cases

What the services are built for. The contract page is
[The data plane contract](architecture/data-plane-contract.md); the full
table with evidence and open questions is `specs/use-cases.md`.

| # | Use case | Proven in VMs | Open |
|---|---|---|---|
| 1 | **Hetzner cluster.** RKE2 on Cloud VMs and bare-metal machines, dual-stack. Public addresses arrive on an entry machine and spread over every node with a ready pod | clusters on a tailnet, elastic workers, entries, the floating-ip decider, the hostile suites | the mix of machine classes on a real Hetzner project |
| 2 | **Home router.** Replaces the ISP box, is a Kubernetes node, serves zones over VLANs, holds the home's public addresses | the router, the WAN link | the router as a node of a cluster on the tailnet; a public Service address at home |
| 3 | **Personal devices.** Clients of the tailnet, switched by mode, on unknown networks | the tailnet and its policy, modes, Wi-Fi | roaming on real networks |
| 4 | **Steam Deck.** Gamescope by default, a developer mode with a tailnet client | modes, NetworkManager, Wi-Fi | Jovian itself cannot run in a VM |
| 5 | **Developer machines.** Gaming, developer and single-node Kubernetes modes | modes, a cluster in one mode | none |
| 6 | **Machines beside the cluster.** Prometheus, Grafana, Headscale as plain services: they scrape node ports, pods push to them | scrape allowances, host services, `monitoring` | none |

The machine classes under these cases are in
[netif: use cases](netif/use-cases.md).
