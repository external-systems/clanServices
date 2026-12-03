# Run V: Cilium's own metrics, and Podman beside Docker and Kubernetes (round 6, follow-up 3)

- Branch `probes-2026-12-03-v` (from `probes-2026-12-02-s`). The same
  Nix file, `lib/gateway/tests/vm/probe-host-services.nix`. New part
  `podman` (`probe-hs/podman.py`); new phase M6 in part `monitoring`.
  Prints only. Prototype diff against run S: `run-v.patch`.
- Machines as in run S: `alpha` server (clusterInit, spine), `beta` and
  `gamma` agents (leaves), `mon` a fabric leaf with `access = "member"`,
  `outside` on the underlay LAN.
- Cilium 1.20.5 with the agent's metrics on (pkgs `a0bc412`, now pkgs
  main `5465d08`, PR 51), k3s v1.37.1, Podman 6.1.4 (netavark, pasta),
  Docker 29.9.1, Prometheus 3.15.1.
- Why: the owner's questions of 2026-12-03. Do Cilium's metrics need
  Prometheus CRDs? Can the Docker checks be built for Podman, and do
  Podman, Docker, Kubernetes, host services and the fabric coexist?

## Boots

| # | Suite | Result | Raw |
|---|---|---|---|
| 1 | `probe-podman` | passed (1102 s). Rootless Podman had no network: the fixture has no default route and pasta needs one. Some multi-line prints were cut | `run-v-podman-1.txt` |
| 2 | `probe-monitoring` | passed (675 s) | `run-v-monitoring-1.txt` |
| 3 | `probe-podman`, second form (a default route on `beta`, a Docker container with `--restart=always`, the firewall restart before the Docker restart) | passed (845 s) | `run-v-podman-2.txt` |

Boot 3 exists because of defects in my own probe script (boot 1).
rke2 was not run: Podman and its rules do not touch the distro, and
Docker's result did not differ between k3s and rke2 in run S.

## M6: Cilium's own metrics

| Question | Verdict | Evidence |
|---|---|---|
| Does the cluster need Prometheus Operator CRDs? | **No.** 0 `monitoring.coreos.com` CRDs with the metrics on. The render adds config keys, two pod annotations and one port; no Service, no `ServiceMonitor` | `M6 Prometheus Operator CRDs`, `M6 cilium-config keys`; pkgs PR 51 diff |
| What listens | every node: the agent `*:9962`, Envoy `0.0.0.0:9964` and `[::]:9964`. The operator `*:9963` on the nodes that run one. All host-network | `M6 listeners on …` |
| Who reaches the agent's port with no firewall row | **nobody but the node itself**: `mon` (a member) dropped, `outside` dropped, a pod on another node and on the same node dropped | `M6 before any row` |
| Direct: `mon`'s Prometheus with a static list and one row per node (`ip saddr <mon> tcp dport { 9962, 9963, 9964 }`) | **works.** 8 of 9 targets up; the ninth is the operator's port on the node without an operator. About 1,760 to 1,870 series per agent, 1,928 per Envoy, 985 for the leading operator, 310 for the standby. 267 `cilium_*` metric names | `M6 with a row for mon`, `M6 direct: …` |
| Direct: controls | `outside` still dropped; a pod still refused | `M6 direct: controls` |
| Push: the agent in the cluster finds the Cilium pods by their annotations | **works with a row for the pod CIDR** on the nodes: 5 of 5 targets (3 agents, 2 operators). No row: 0 of 5 | `M6 before the rows: the agent in the cluster`, `M6 push, with a row for the pod CIDR` |
| Push: that row is by pod CIDR | **every pod then reads the metrics** (a pod of `default` got them) | `M6 push: the row is by pod CIDR` |
| Push: the egress deny of `host-services.md` §4 for port 9962, only the `monitoring` namespace allowed | **closes it**: the pod of `default` is refused, the agent still scrapes all three | `M6 push, with the egress deny` |
| The cluster's guards after all of this | unchanged: `outside` dropped on a labelled and an unlabelled pod | `M6: controls` |
| Cost | the in-cluster agent: 312 MiB at 53,000 series at the end of the run (run S: about 200 MiB at 49,000 after one minute). `mon`'s Prometheus: 247 MiB at 70,800 series | `M6 the agent's cost now`, `M6 mon's Prometheus` |

Also found: clanServices' YAML reader (`lib/kube-cluster/yaml.nix`)
could not read the `controller-group-metrics` value the chart writes
(a plain scalar on the lines after its key): evaluation failed with
`yaml.nix: not a mapping line: 'write-cni-file'`. Fixed on this branch
and in clanServices PR 55 with a unit test.

## Podman (V0 to V5)

`alpha`: Podman only. `beta`: Podman and Docker together, a declared
container (`virtualisation.oci-containers`, host network, port 8090)
and a rootless user.

| # | Question | Verdict | Evidence (boot 3 unless noted) |
|---|---|---|---|
| V0 | Podman at boot on a spine that is a server and on a leaf that also runs Docker | **healthy**: 3 nodes Ready, 8 BGP sessions, pod to pod on and across nodes, `mon` through the spine, `outside` still dropped. The declared container starts before FRR and k3s; no harm | `V0: health`, `V0 start order` |
| V1 | A rootful published port (`-p 8085:8080`) | **open to the outside past `nixos-fw`**, with no row, exactly like Docker. Fabric members and pods do not reach it (the fabric's and the cluster's guards drop them). Podman alone and Podman beside Docker: the same | `V1 alpha, Podman alone`, `V1 beta, Podman beside Docker: the Podman port` |
| V1 | `-p 127.0.0.1:8086:8080` | loopback only | `V1 alpha: published on loopback only` |
| V1 | A default bind address for the whole machine (Docker's `ip`) | **none found** in `podman run --help` or `containers.conf(5)`. Each port names its address | `V1 a default bind address` |
| V1 | Our own table in the forward hook (`oifname "podman*" ct state new drop`) | **closes the published port** to the outside; the node's loopback still answers; the container still gets out (the outside answered with a reset: reached) | `V1 alpha: 8085 with our table`, `V1 alpha: with our table, the container still gets out` |
| V1 | Docker and Podman on one node | both bridges up (`docker0` 172.17.0.1/16, `podman0` 10.88.0.1/16), both published ports answer, Docker's `FORWARD` policy stays `accept`. A Docker container reaches a Podman container's bridge address; the other way fails (Docker drops what does not arrive on `docker0`) | `V1 with one container each`, `V1 beta: Docker's FORWARD chain`, `V1 beta: a Podman container reaches a Docker container and back` |
| V1 | A declared container on the host network (`oci-containers`, `--network=host`) | **a host socket: every gate applies.** No row: only the node itself. A row for the pod CIDR: pods and the node, nobody else | `V1 beta: the declared container …`, `V1 beta: host network :8090 with a row …` |
| V2 | Rootless Podman, a published port (`-p 8091:8080`) | **a host socket of the user** (the listener is `pasta`, `*:8091`). `nixos-fw` gates it: no row, only the node itself; with rows for the fabric and for `outside`, they reach it. No bypass | `V2 the listener`, `V2 rootless published port, no firewall row`, `V2 … with a fabric row and a row for outside's address` |
| V2 | What a rootless container reaches | **what the node's host reaches.** It reached a pod on another node and the node's own host service, and the service saw the node's fabric address. pasta sends from the host's own stack, so the cluster sees it as the node (`host` / `remote-node`) | `V2 the rootless container ->` |
| V2 | Rootless needs | a default route on the machine (pasta copies that link's address). Without one: `pasta: Invalid endpoint in TCP SYN: 0.0.0.0` and nothing works (boot 1) | boot 1 log; `V0 a default route on beta` |
| V3 | A rootful bridge container reaches the cluster | **nothing inside**, as with Docker: no pod (own node or another), no ClusterIP, no fabric member, no host service on another node. The counters name the guards ("outside to the cluster's pods and Services", "outside to a fabric address") | `V3 container (bridge) on …`, `V3 drop counters on …` |
| V4 | Podman's own ranges | default network `10.88.0.0/16`; new networks get `10.89.0.0/24`, `10.89.1.0/24`, …. **Both lie inside `10.0.0.0/8`**, the cluster's native-routing range. This fixture's pods are `10.1.0.0/16`, so nothing clashed | `V1 with one container each`, `V4 automatic pools` |
| V4 | A Podman network on a range the host has an address or bridge in (the fabric loopback pool, Docker's bridge) | **refused** by netavark: "subnet … is already used on the host or by another config" | `V4 podman network create --subnet 192.168.77.0/24`, `… 172.17.0.0/16` |
| V4 | A Podman network on another node's pod block (a route, no local address) | **accepted. Pods and the host on this node lose that node's pods; the node stays Ready**, BGP stays up. The same gap as Docker (run S C3) | `V4 with a Podman network on gamma's pod block` |
| V4 | A Podman network on a piece of the Service CIDR | accepted; no failure seen in the matrix (Cilium translates a ClusterIP before routing) | `V4 with a Podman network on a piece of the Service CIDR` |
| V5 | A restart of the NixOS firewall (`nftables.service`), of Docker, a `podman network reload`, a kube-agent restart | the Podman and Docker ports keep answering, the cluster stays healthy | `V5 the … port after …`, `V5 after the restarts: health`, `V5 after the kube agent restart: health` |
| V5 | A reboot of the node | cluster healthy. **Only the declared container came back.** Containers started by hand with `--restart=always` stayed `Exited` (`podman-restart.service` is not enabled on NixOS), rootless too | `V5 containers after the reboot`, `V5 the declared container after the reboot`, `V5 the --restart=always container after the reboot` |

## What it means

1. **Cilium's metrics need nothing in the cluster.** A Prometheus on a
   host scrapes three node ports through one firewall row. No CRD, no
   operator, no credential.
2. **Podman coexists** with Kubernetes, the fabric, host services and
   Docker on one node. Nothing broke at boot, across restarts or a
   reboot.
3. **The same three rules as for Docker, and the same checks can be
   built:**
   - a container that is a host service uses the **host network**
     (`oci-containers` with `--network=host`): then it is a host
     socket and every gate applies;
   - a **published port** of a rootful container is open to the
     outside. Podman has no machine-wide default bind address, so the
     gate is our own forward table (held) plus an evaluation error
     for a declared container that publishes on a non-loopback
     address;
   - an **evaluation check of Podman's ranges** against the cluster's
     and the fabric's. Podman's defaults sit inside `10.0.0.0/8`, so
     on a kube or fabric machine the check must see explicit ranges
     (`default_subnet`, `default_subnet_pools`) outside it, or fail.
4. **Podman differs in three ways:**
   - it refuses a network that overlaps a local address by itself;
     Docker does not. A remote range (a pod block learned by BGP) is
     accepted by both;
   - **rootless** containers are safe on the way in (a host socket,
     the firewall applies) but act as the node on the way out. Treat a
     rootless user on a kube node like a user with host network
     access;
   - containers must be **declared** (`oci-containers`, a systemd
     unit) to survive a reboot.

## Not run

- rke2 for the Podman part.
- IPv6 for the Podman part (IPv4 only).
- A Podman network that overlaps a pod CIDR by default (`10.88.0.0/16`
  against a pod pool in that range): the fixture's pools are elsewhere.
- Quadlet units, `podman compose`, pods of Podman.
- The runtime guard for hand-made networks (as for Docker).
- Two monitoring servers.

## Probe defects

- Boot 1: rootless had no network (no default route); several prints
  held newlines and were cut in the log. Boot 3 fixes both.
- `V1 alpha: the listener and Podman's rules` and `V2 rootless: a port
  below 1024` print nothing in both boots.
- `V0 what NixOS rendered` shows only that `/etc/containers/networks`
  does not exist: Podman's default network is built in, not a file.
- The egress control toward `outside` hit a closed port ("Connection
  refused"): it shows the packet arrived, not which source address it
  carried.
- `V5 containers after the reboot` does not list Docker's containers.
