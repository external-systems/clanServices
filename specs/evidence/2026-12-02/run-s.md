# Run S: host services end to end, Docker beside Kubernetes, a monitoring stack (round 6, follow-up 2)

- Branch `probes-2026-12-02-s` (from `probes-2026-12-02-q`). One Nix file,
  `lib/gateway/tests/vm/probe-host-services.nix`, three parts, each a
  suite; the test scripts are `probe-hs/common.py` plus the part's file.
  Prints only. Prototype diff against run Q: `run-s.patch`.
- Machines: `alpha` server (clusterInit, spine), `beta` and `gamma`
  agents (leaves), `mon` a fabric leaf that is no node, `outside` on the
  underlay LAN.
- **`mon` is `access = "member"`** with the probe option `podRoutes`
  (pod-block routes, no Service routes, no `admin`). It closes R6-17.
- Cilium 1.20.5, k3s and rke2 v1.37.1, FRR 10.7.1, Docker 29.9.1,
  Prometheus 3.15.1, Grafana 13.2.4.
- Owner, 2026-12-02: no boot cap for this round.

## Boots

| # | Suite | Result | Raw |
|---|---|---|---|
| 1 | `probe-host-services` (net, k3s) | passed | `run-s-net-k3s.txt` |
| 2 | `probe-host-services-rke2` (net) | passed | `run-s-net-rke2.txt` |
| 3 | `probe-coexist` (k3s) | passed; two checks misfired (`iptables` not on the path) | `run-s-coexist-k3s-1.txt` |
| 4 | `probe-coexist` (k3s), checks through `nft` | passed | `run-s-coexist-k3s-2.txt` |
| 5 | `probe-coexist-rke2`, plus two Docker gates | passed; my nft table did not load (a set with a wildcard) | `run-s-coexist-rke2.txt` |
| 6 | `probe-coexist` (k3s) | passed; my nft table did not load again (`fwd` is an nft keyword) | not kept |
| 7 | `probe-coexist` (k3s), chain renamed | passed | `run-s-coexist-k3s-3.txt` |
| 8 | `probe-monitoring` (k3s) | passed; the Grafana check printed nothing | `run-s-monitoring-1.txt` |
| 9 | `probe-monitoring` (k3s), the check fixed | passed | `run-s-monitoring-2.txt` |

No FRR abort in any boot.

## Part "net": the design of `specs/host-services.md`, k3s and rke2

Every line is the same on k3s and rke2 unless it says otherwise.

| # | Question | Verdict | Evidence |
|---|---|---|---|
| S1 | A `member` leaf with pod routes, no rules | every pod drops it: `Policy denied by denylist`, identity `world-ipv4`. It has routes to the pod blocks and none to a ClusterIP | `S1 today`, `S1 cilium drops …` |
| S2 | The three scrape objects (the guard's exception, labelled pods only, port 8080 only), the scraper at `member` level | **VERIFIED-VM**: `metrics-*:8080` answers on all three nodes, IPv4 and IPv6; everything else is dropped (the other port, unlabelled pods, ICMP). Controls hold: the outside stays out, pod to pod and node to pod unchanged. Closes R6-17 | `S2 three objects`, `S2: controls` |
| S3 | A masquerade toward the outside exists (the underlay link made a Cilium device) | the outside sees the node's address, not the pod's. Pods to `mon` fail: only link addresses arrive | `S3 before ip-masq-agent …` |
| S4 | BPF ip-masq-agent with the native ranges and the fabric loopback pools, both families | **VERIFIED-VM**: pods on all three nodes reach `mon`, which sees their own IPv4 and IPv6 addresses. **The outside still sees the node's address.** Closes R6-26. The S2 matrix is unchanged after two agent restarts | `S4 with ip-masq-agent`, `S4 … (must stay the node's address)` |
| S5 | Pods to a host service, two gates, both families: a firewall row (pod CIDRs, port) and an egress deny that reads the **namespace** label only | **VERIFIED-VM**: unlabelled namespaces are refused (another node, the pod's own node, `mon`); a labelled namespace answers on a node and on `mon`, IPv4 and IPv6. **A pod label alone does not pass.** Controls: another port, the outside, pod to pod and the API Service | `S5 two gates` |
| S5 | How fast a namespace label takes effect | **22.6 s** on rke2 from the label to the first answer. On k3s the first try 10 s after the label timed out and later ones answered. An upstream fact for the docs | `S5 seconds from the namespace label …` |
| S6 | `mon` scrapes node targets, both families | the declared port answers on IPv4 and IPv6 and sees `mon`'s loopback; the kubelet answers 401. Controls: a port open to pods only, the API port, a node without the row: all dropped | `S6 node targets` |
| S7 | The four policies as **files on every node** (`static-cnp-path`), every API object deleted | **VERIFIED-VM**: the S2 matrix, the controls and the egress deny hold from files alone. During a restart of `beta`'s agent (10 rounds in 60 s) the unlabelled pod never answered `mon` or the outside, and the labelled pod answered `mon` 10 of 10. Nothing put the API guard back in 2 minutes. Closes R6-18 | `S7 files only`, `S7 beta's agent restarts` |
| S8 | Narrow **other nodes** only (`remote-node`) to declared pod ports | works: another node is refused on the undeclared port; the pod's own node (kubelet probes) is not, and both probed pods stay Ready. **Cost: the API server's proxy to the undeclared port fails** (the API server arrives as `kube-apiserver`, which is also a remote node): an admission webhook on an undeclared port would break | `S8 other nodes narrowed to 8080` |

## Part "coexist": Docker beside Kubernetes, host sockets, admission

Docker is enabled **at boot** on `alpha` (spine and server) and `beta`
(leaf); `gamma` has none. k3s and rke2 agree on every line.

| # | Question | Verdict | Evidence |
|---|---|---|---|
| C0 | Docker started at boot on kube nodes | **VERIFIED-VM**: three nodes Ready, eight BGP sessions on the spine, pod to pod across every node pair, transit through the spine, the outside kept out. Docker's `FORWARD` policy is `accept` (`ip_forward` was already 1). Docker starts before the kube unit on the server and after it on the agent; both orders work. Also after a Docker restart, a kube-agent restart and a reboot of `beta` (C6). Closes R6-23 | `C0 after boot`, `C0: health`, `C6 …` |
| C1 | A container with a **published port** (`-p 8085:8080`), no firewall row | **gap: the outside reaches it** through the node's underlay address. `nixos-fw` has no row and is not asked (Docker forwards before the input hook). Fabric members and pods do NOT reach it: the fabric's and the cluster's guards drop the forward (`from the fabric to a link outside it`, `outside to the cluster's pods and Services`) | `C1 published on every address` |
| C1 | Published on the fabric address only (`-p <fabric>:8086:8080`) | nobody reaches it (the same guards) | `C1 published on the fabric address only` |
| C1 | A rule in Docker's own `DOCKER-USER` chain | closes the outside (rc 28). Pods still do not reach the port (the guards above) | `C1 8085 with the DOCKER-USER rule` |
| C1 | The daemon's default bind address `ip = 127.0.0.1` | **VERIFIED-VM**: `-p 8089:8080` binds loopback; the outside and a fabric member are dropped, the node itself answers | `C1 alpha: who reaches :8089` |
| C1 | A container on the **host network** | **VERIFIED-VM**: it is a host socket. Nobody reaches it without a row; with a row for the pod CIDR, pods reach it and nobody else does | `C1 host network …` |
| C2 | A bridge-network container reaches the cluster | **no**: no pod, no ClusterIP, no fabric member, not even the node's own host service on its fabric address. Not the reverse-path filter (an exemption changes nothing): the cluster's and the fabric's guards count the drops (`outside to the cluster's pods and Services`, `outside to a fabric address`). A bridge is "outside" to both, as designed | `C2 container (bridge network) …`, `C2 … drop counters` |
| C3 | Docker's automatic network pools | `172.17.0.0/16`, then `172.18`, `172.19`, `172.20` … | `C3 automatic pools` |
| C3 | A Docker network on another node's pod block | **Docker accepts it; the node loses that block**: its pods and its host no longer reach the other node's pods. The node stays Ready and BGP stays up, so nothing reports it | `C3 with a Docker network on gamma's pod block` |
| C3 | A Docker network on the fabric loopback pool | **Docker accepts it; the node loses the fabric**: no member, no pod on another node, `kubectl exec` into its pods fails. The node stays Ready | `C3 … the fabric loopback pool` |
| C3 | A Docker network on a piece of the Service CIDR | no visible harm (Cilium translates a ClusterIP before routing) | `C3 … a piece of the Service CIDR` |
| C3 | After the networks are removed | everything is back | `C3 after the overlapping networks are gone` |
| C4 | A `LoadBalancer` Service whose port (9101) and nodePort (31000) are host sockets on the node | **the Service wins on both, silently.** Node IPAM gave the Service every node's fabric address. The host sockets answered before; with the Service, pods answer, also on `127.0.0.1:31000` of the node itself. Closes R6-25 | `C4 before`, `C4 with the Service` |
| C5 | Admission rules (two `ValidatingAdmissionPolicy` objects) with the host ports and host addresses | **VERIFIED-VM**: refused: a nodePort of a host service, a LoadBalancer port of a host service, an LB-IPAM annotation and a `loadBalancerIP` that name a host address, a `hostPort` of a host service in `kube-system`. Admitted (controls): another nodePort, another address, a ClusterIP on a host port, another `hostPort`. Closes R6-24 | `C5 Services`, `C5 pods …` |
| C5 | `hostPort` outside `kube-system` | Pod Security `baseline` refuses every `hostPort` | `C5 a pod in default with a hostPort` |
| C7 | Our own nft table "no new connection into a container network" (forward hook at priority -10, ahead of Docker's chains) against a port published on every address | **VERIFIED-VM** (k3s, boot 7): the outside is dropped (3 packets counted); the node itself still reaches the port on loopback. Not shown: the container's own way out (the probe's `nc` gives the same code for refused and for timed out) | `C1 with our table` |

## Part "monitoring": a real stack as host services

`mon` runs Prometheus, Alertmanager, Grafana and a node exporter from
the NixOS modules; every node runs a node exporter. They listen on
every address; `nixos-fw` keeps them closed.

| # | Question | Verdict | Evidence |
|---|---|---|---|
| M1 | Node targets from the inventory (static), one firewall row per node | before the rows only `mon` itself is up; with the rows `up == 1` for all four and node metrics arrive. The outside and pods do not reach the exporters | `M1 …` |
| M2 | Alertmanager and Grafana on the host | the rule fires, Alertmanager holds the alert, Grafana is healthy (database ok). From another member and from the outside the three ports are dropped. Not shown: a query through Grafana's datasource proxy (my call printed nothing) | `M2 …` |
| M3 | **Push** (step 1): a Prometheus agent pod discovers pods and kubelets and writes to `mon` | **VERIFIED-VM**: `mon` receives the agent's own series, the pods the agent found (the labelled ones) and the kubelets of all three nodes, scraped inside the cluster with the agent's own service-account token. `mon` holds no cluster credential and reaches no pod. The writer's address at `mon` is the agent's pod address. An unlabelled namespace cannot write | `M3 on mon: …`, `M3 control: …` |
| M3 | What push needs in the cluster | the egress deny with the namespace label, ip-masq-agent ranges, `firewall.kubeletFromPods = true` for the kubelets, and day-2 objects (a ServiceAccount, a read-only ClusterRole, the agent) | `M3 apply …` |
| M3 | Cost of the agent (3 nodes, 5 s interval, about 49,000 active series, most from the kubelets) | about 200 MiB resident, 0.06 cores | `M3 cost: …` |
| M4 | An outage of `mon`'s Prometheus (45 s) | **push loses nothing**: 24 of 24 samples in the window (the agent replays its log). The series `mon` pulls itself has the gap: 14 of 24 | `M4 …` |
| M5 | **Direct scrape** (step 2): `mon` pulls pods | before the scrape objects both targets are down. With them the labelled pod's declared port is up and the unlabelled pod stays down. Discovery is missing: the API port is closed to `mon` (`000`) | `M5 …` |
| M5 | Memory on `mon` | Prometheus about 190 MiB resident (cgroup 142 MiB), Alertmanager 38 MiB, Grafana 343 MiB | `M5 cost`, `M5 mon's memory` |

## What it means

1. The host-services design holds end to end on both distros, both
   families, with the scraper at `member` level and the policies as
   files. R6-17, R6-18, R6-19 and R6-26 are closed.
2. Docker and Kubernetes coexist on a node, at boot and across
   restarts. Three rules are needed (`specs/host-services.md` §7):
   - a container that is a host service uses the host network;
   - published ports must not be reachable from the outside by default;
   - Docker's networks must not overlap the cluster's or the fabric's
     ranges, and Docker does not check this itself.
3. A Service can take a host socket's port on a node without a word.
   The admission rules stop it.
4. A monitoring stack works as plain host services on a fabric member.
   Push needs no cluster credential on the host and survives an outage
   of the host. Direct scrape works on the network level and still
   needs the API for discovery.

## Not run

- The scrape objects rendered by Nix (the probe applies them by hand).
- A Docker network overlap detected at run time (the design proposes an
  evaluation check and a guard unit).
- Podman.
- Two monitoring servers; a second cluster pushing to one server.
- Cilium's own metrics (off in the profile).
- A query through Grafana's datasource proxy.

## Probe defects

- Boots 3, 5 and 6 of the coexist part: see the table.
- `C6 after the kube agent restart: health` (k3s boot 4) shows two
  `kubectl exec` failures right after the kubelet restarted: the probe
  did not wait. The rke2 boot and the state after the reboot are clean.
- `C6 containers after the agent restart` is empty: the Docker restart
  one step earlier stopped the containers (no restart policy).
