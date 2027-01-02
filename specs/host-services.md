# Host services and Kubernetes

Status: `built` in part 2 (slices 10 and 11); §12 says how, and what is
left. The owner accepted the design on 2026-12-02 ("host-services
design is fine, I lean towards safest") and asked for the admission
rules, a Docker coexistence check and a built monitoring service. Every
mechanism below held in a VM before the build, on k3s and rke2, unless
a line says NOT-RUN. Evidence: `specs/evidence/2026-12-02/run-p.md`,
`run-q.md`, `run-s.md`, `run-k.md`. The proofs on the service code are
the suite `monitoring-tailnet` and, before D300, the host-service phases
of the fabric's hostile suites. Since D300 the tailnet is the way between
the machines; the probes ran on the fabric.

First use case: a monitoring stack on a host (Prometheus, Alertmanager,
Grafana, node exporters) that scrapes nodes and takes pushes from pods.

Words: a **host service** is a systemd service or a container on a clan
machine. A **node** is a machine in the cluster. A **member** is a
machine of the cluster's tailnet that is no node (`mon`).

## 1. The rules

1. **A machine that runs a host service for a cluster is a client of the
   cluster's tailnet.** It is the only inside way (D300). A scraper is
   known by its tag, and an endpoint declares the address the machine
   announces (D284).
2. Closed by default, in both directions. Today: a pod reaches no host
   port (P1), a member reaches no pod (Q1, S1).
3. An opening names a machine, a port and a direction. Never a link,
   never a level.
4. Two gates per opening where two exist: one at the sender's side
   (Cilium), one at the receiver's side (the host firewall or Cilium).
5. Deny rules only in Cilium. An allow rule switches default deny on
   for the pods it selects and breaks them (run M probe 23).
6. The app service exports what it needs. The kube service renders the
   cluster side, Headscale's policy and the host render theirs. An app
   service writes no policy and no firewall row.
7. A host service listens on an address of the tailnet or on every
   address; the host firewall is what opens it. Never on the underlay
   by a rule of its own.

## 2. The directions

| # | Direction | Gate at the sender | Gate at the receiver | Proven |
|---|---|---|---|---|
| A | Host scrapes **nodes** (node exporter, kubelet, Cilium metrics) | — | One row in the node firewall matrix (D76): source machine, ports | Q7, S6, M1 |
| B | Member scrapes **pods** | — | Not built (owner, 2026-12-05): the pod guard drops it (§3). Pods push (§9.2) | Q1, S1 |
| B' | A node's host scrapes pods | — | none: a node reaches every pod port (P6). See §6 | P6, Q8, S8 |
| C | Pod reaches a host service on a **node** | Cilium egress deny for namespaces without the label (§4) | One node-firewall row: pod CIDRs, port | P1, Q4, S5 |
| D | Pod reaches a host service on a **member** | The same egress deny | The member's firewall row: pod CIDRs, port. Needs the pod's address kept (§5) | Q5, S4, S5, M3 |
| E | Host reaches a Kubernetes **Service** | — | Node: a ClusterIP works (Q6). Member: a private LoadBalancer address whose source ranges name that machine (DP-K3; run M probe 21) | Q6; run M |

Kept closed in every probe: the outside to a pod open to scraping, the
API port to the scraper, other ports of the host service, ICMP to pods,
the host service to the outside.

## 3. No member scrapes a pod (direction B)

A member that is no node is `world` to Cilium, so the pod guard (DP-K1)
drops it (Q1, S1). The guard has no exception: a scraper reads the host
ports of the nodes (direction A) and pods push to it (§4, §9.2).

- Decision (owner, 2026-12-05): direct pod scrape is not built. It
  needed the guard's exception for the scraper, two deny rules to
  narrow it again (the exception alone opens every pod, Q2), a
  read-only cluster token on the monitoring host and an API row. Push
  needs none of it.
- `<distro>-hostile` H01 to H03: the scraper reaches no port of
  a pod, labelled `clan.lol/scrape=true` or not, and pings none; a pod
  labelled `clan.lol/outside=allow` answers it (the control: the path
  is open, the guard decides).

This is the mechanism column of DP-K20 for pods.

## 4. Pods to a host service (directions C and D)

```text
export { name = "remote-write"; port = 9090; protocol = "tcp"; fromClusters = [ "k3s" ]; }

on the host        nixos-fw: ip  saddr <pod CIDRs v4 of k3s> [ip daddr <own loopback v4>] tcp dport 9090 accept
                             ip6 saddr <pod CIDRs v6 of k3s> [ip6 daddr <own loopback v6>] tcp dport 9090 accept
in the cluster     clan-host-service-remote-write
                     pods whose NAMESPACE lacks clan.lol/to-remote-write=allow
                       egressDeny  to host, remote-node   port 9090   (service on a node)
                       egressDeny  to <member loopbacks>  port 9090   (service on a member)
```

- The host row alone admits every namespace (P3). The egress deny adds
  the namespace filter (S5): unlabelled namespaces are refused, a
  labelled namespace arrives with its own pod address, both families.
- The label is read from the namespace only. A pod label alone does
  not pass (S5): anyone who may create a pod could set it.
- A namespace label takes about 20 s to take effect (S5).
- The egress deny is a file on every node too (S7).
- On a node the row names the node's own inside address as destination.
  Cilium judges a pod's destination by identity, and an underlay
  address that is no Cilium device is `world`, not `host`: without the
  destination a pod of any namespace reached the service there (full
  run of 2026-12-05, K20).
- Limit: the row trusts the pod CIDR. A node that is taken over can
  send as any pod. This is the cluster's trust boundary (contract L2).

Contract: DP-K24.

## 5. Pods keep their address toward members

Cilium masquerades a pod's packet to any destination outside its
native range with the address of the link it leaves by. A member sees a
link address that it cannot route back to and that names no pod (P2,
S3).

- Fix (Q5, S4): BPF ip-masq-agent with `nonMasqueradeCIDRs` = the
  native ranges and the tailnet's ranges, IPv4 and IPv6. DP-K8's
  fix (ClusterMesh) needs the same agent: one mechanism for both.
- The member needs routes back to the pod blocks: every node announces its
  own block on the tailnet, and the member accepts routes.
- Pod traffic to the outside is still masqueraded (S4: the outside
  sees the node's address before and after).

Contract: DP-K25.

## 6. A scraper on a node (direction B')

- It works with nothing rendered, and it is wide: a node's host reaches
  every port of every pod (P6).
- `host` cannot be narrowed safely: kubelet probes come from `host`
  (Q8: a pod probed on a denied port went NotReady).
- `remote-node` alone can be narrowed (S8), but the API server arrives
  as a remote node too: its proxy and any admission webhook on an
  undeclared port break.
- **Decision: no narrowing.** A node holds the kubelet's credentials
  and every local pod's network namespace; a port rule does not contain
  a taken-over node. Recorded as a limit. DP-K26 is withdrawn.
- **Put the monitoring host on a member, not on a node**, when least
  privilege matters.

## 7. Coexistence: no stepping on each other

### 7.1 Services against host sockets (owner: "admission rules if possible")

Fact (K4, C4): when a Service and a host socket claim one address and
port on a node, the Service wins every time and the host socket gets
nothing, silently. Also on a nodePort, also on the node's own
`127.0.0.1`. Node IPAM hands a `LoadBalancer` Service every node's
address, so any LoadBalancer port can hit a host port.

| Check | Where | What | Proven |
|---|---|---|---|
| A nodePort that a host service owns | admission (`clan-host-ports-services`) | refused | C5 |
| A `LoadBalancer` Service port that a host service owns on the nodes | admission | refused | C5 |
| An LB-IPAM annotation or `loadBalancerIP` that names a host service's entry address | admission | refused | C5 |
| A pod `hostPort` that a host service owns | admission (`clan-host-ports-pods`), every namespace | refused, in `kube-system` too | C5 |
| Any `hostPort` outside exempt namespaces | Pod Security `baseline` | refused already | C5, P6 |
| A host endpoint on a port the cluster itself uses on that node (kubelet, API, etcd, Cilium, HAProxy) | evaluation | error against the firewall matrix's port list | paper |
| Two host endpoints, one machine, one port and protocol | evaluation | error | paper |
| An edge entry address and port with two declared owners | evaluation | not built | paper |

- The two admission policies take their port and address lists from
  the `host_service` exports. A port is refused in both protocols,
  whatever the endpoint's protocol (one rule, the stronger one). They are delivered and re-applied like
  the other admission policies (DP-K10) and judged in every namespace.
- Controls that stay admitted: another nodePort, another address, a
  ClusterIP on a host port (a ClusterIP is no node address).
- Limit: a `hostNetwork` pod binds what it likes and admission cannot
  see the port. Only exempt namespaces (`kube-system`) can run one.
- Evaluation sees what Nix declares; admission sees what GitOps makes
  later. Both exist for that reason.

### 7.2 Docker on a node or a host-service machine

Docker at boot on a server and on an agent, k3s and rke2:
the node stays healthy across boot, a Docker restart, a kube-agent
restart and a reboot (C0, C6). Docker's `FORWARD` policy stays `accept`
because forwarding is already on when it starts.

| Fact | Rule |
|---|---|
| A **bridge** container reaches no pod, no Service and not even the node's own host service: the cluster's guards treat a bridge as outside (C2). Nobody inside reaches its published port either (C1) | `kind = container` means **host network**. Then it is a host socket and every gate above applies (C1: nobody without a row; pods only with the row). A bridge container is for workloads that do not need the cluster |
| A **published port** is reachable from the outside through the underlay address, past `nixos-fw`, with no row (C1) | On a node with Docker, render the daemon default `ip = "127.0.0.1"`: a published port then binds loopback (C1). And refuse, at evaluation, a declared container (`virtualisation.oci-containers`) whose port is published on another address |
| The daemon default does not stop `-p 0.0.0.0:…` typed by hand | An nft table of ours in the forward hook, ahead of Docker's chains: no new connection into a container network from another link (C7: the outside is dropped, the node's own loopback still answers) |
| Docker accepts a network on a pod block; the node then loses those routes and still reports Ready (C3) | Evaluation error when a declared Docker range (`bip`, `fixed-cidr`, `default-address-pools`, a declared network) overlaps the pod CIDRs, the Service CIDR, the native ranges, the tailnet's ranges, the LoadBalancer pools or the underlay. `default-address-pools` must be set on such a machine: Docker's own pools walk `172.17.0.0/16` to `172.31.0.0/16` and then pieces of `192.168.0.0/16` |
| A network made by hand (`docker network create --subnet`) is invisible to evaluation | A guard unit that compares Docker's networks with the same ranges and fails loudly. NOT-RUN |

### 7.3 Podman on a node or a host-service machine (owner's question, 2026-12-03)

Run V (`specs/evidence/2026-12-03/run-v.md`): Podman 6.1.4 at boot on a
server, and beside Docker on an agent, k3s. The node
stays healthy across boot, a firewall restart, a Docker restart, a
kube-agent restart and a reboot. **The same checks can be built.**

| Fact | Rule |
|---|---|
| A rootful **bridge** container reaches nothing inside (V3), as with Docker | The same rule: `kind = container` means **host network**. A declared container (`virtualisation.oci-containers`, `--network=host`) is a host socket and every gate applies (V1) |
| A rootful **published port** is open to the outside past `nixos-fw` (V1) | Podman has no machine-wide default bind address. So: our own forward table (`oifname "podman*" ct state new drop`; V1: held) and an evaluation error for a declared container that publishes on a non-loopback address |
| Podman's default network is `10.88.0.0/16` and new networks get `10.89.x.0/24` (V4): inside `10.0.0.0/8`, the cluster's native-routing range | The range check of §7.2 reads Podman's ranges too (`default_subnet`, `default_subnet_pools`, declared networks). On a node with Podman they must be set, outside every cluster's ranges |
| Podman refuses a network on a range the host holds an address in. It accepts one on another node's pod block; the node then loses those pods and stays Ready (V4) | The same evaluation check, and the same runtime guard for hand-made networks (NOT-RUN) |
| A **rootless** published port is a host socket of the user (pasta); `nixos-fw` gates it (V2) | No extra rule on the way in |
| A **rootless** container sends from the host's own stack: it reached a pod and a host service as the node (V2) | Document it: a rootless user on a kube node has the node's network reach. Nothing to render |
| Only a declared container comes back after a reboot (V5) | A host service in a container is declared (`oci-containers`), never started by hand |
| Docker and Podman together on one node work (V1, V5) | One range check over both; their ranges must not overlap each other either |

## 8. The typed surface (sketch)

One export interface, `host_service`, published by an app service per
machine. The kube service consumes the exports that name its instance.

```nix
# from the monitoring service, on machine `mon`
host_service = {
  scrape = {                      # direction A
    clusters = [ "k3s" ];
    hostPorts = [ 2381 9962 9963 9964 9965 ];  # TCP ports on the nodes' host network
    kubeMetrics = true;           # tier B: kubelet and API metrics (§9.5)
  };
  endpoints.remote-write = {      # directions C and D
    port = 9090;                  # a systemd service, or a container
                                  # with the host network (§7.2)
    protocol = "tcp";             # "tcp" (default) or "udp"
    fromClusters = [ "k3s" ];     # namespace label clan.lol/to-remote-write=allow
  };
};
```

| Consumer | Renders |
|---|---|
| kube (every node) | Matrix rows: `hostPorts` (TCP) from the scraper, by tag, plus with `kubeMetrics` the kubelet and (on a server) the API port; endpoint ports, in the endpoint's protocol, from the pod CIDRs to the node's own address when the machine is a node |
| kube (files on every node) | §4's egress deny per endpoint, in the endpoint's protocol |
| kube (bundle) | The ip-masq-agent ranges (§5); the two admission policies with the exported ports and addresses (§7.1); with `kubeMetrics`, the ClusterRole `clan-metrics-reader` for the user `clan-monitoring` (§9.5) |
| `headscale` | The policy by tag: who may open a flow to whom |
| the app service's machine, when a member | Its own firewall row for each endpoint, in its protocol (pod CIDRs from the `kube_cluster` export) |
| a machine with Docker | §7.2's daemon default, range check and table |

## 9. The monitoring service (first consumer)

A clan service `monitoring`. Built after §8 exists.

### 9.1 Shape

| Role | Machines | Runs | Exports |
|---|---|---|---|
| `server` | a machine that is no node (recommended), or a node | Prometheus (its remote-write receiver takes the push front's writes only), Alertmanager, Grafana, the push front (§9.6), the alert rules (§9.7) | `host_service.scrape` (node ports), `endpoints.remote-write` (the push front's port, 9201) |
| `target` | every machine to watch (a tag) | the node, FRR and systemd exporters; the clan state probe (§9.7) | ports 9100, 9342, 9558, fixed; opened to the server only |

- **Tailnet:** the server and every target are clients of the clan's
  `headscale` (rule 1). Another machine is not a target.
- **Listeners:** Prometheus, Alertmanager, Grafana and the push front
  bind the server's `tailnetAddress`, both families (Grafana binds one
  address; a socket proxy serves the IPv6 one). The server scrapes over IPv4. `nixos-fw` stays closed for all
  of them from members and from the outside (M2). Each opening is a
  row:
  - the push front's port: the pod CIDRs of the named clusters (§4).
    Never Prometheus's port: a pod reads nothing (§9.6);
  - Grafana for people: Headscale's policy says who reaches it. Never the
    underlay.
- **Several clusters:** one endpoint, one firewall row per cluster's
  pod CIDRs. The fleet's pod CIDRs do not overlap (§5 invariant), so a
  source address names its cluster: the push front sets the `cluster`
  label from it (§9.6). A label the agent sets is overwritten.
- **Secrets:** Grafana's admin password and its secret key are clan
  vars. No cluster credential.
- **Options:** retention, scrape interval,
  `push.{port,maxSeries,maxBodySize,rate}`, `defaultRules`, more rule
  files, one webhook receiver (`alertmanager.webhook.url` or
  `urlFile`). Not built: a storage path, extra static targets, Grafana
  dashboards as a directory.
- **What the cluster side is:** day-2, GitOps-owned (D39 to D45): the
  agent, its ServiceAccount and read-only role, and the namespace
  label `clan.lol/to-remote-write=allow`. The service ships a
  reference manifest in its docs and exports the endpoint's address.
  Clan renders only the guards.

### 9.2 Push or scrape (owner's question 2)

| | **Push** (an agent in the cluster writes to the server) | **Direct scrape** (the server pulls every pod) |
|---|---|---|
| Credential on the monitoring host | none (M3) | a read-only cluster token and the API port, for discovery (M5: closed today) |
| What a taken-over monitoring host can do | read what was pushed. It reaches no pod and no API | reach the declared ports of labelled pods, list every pod and node through the API |
| Guards to render | one firewall row, one egress deny, ip-masq ranges | the guard's exception and two deny rules, pod routes, an API row, a token as a clan var |
| CPU and memory in the cluster | the agent: about 200 MiB and 0.06 cores for 3 nodes and 49,000 series at 5 s (M3). It grows with series, per cluster | none |
| CPU and memory on the host | ingest only | discovery and every scrape, for every cluster |
| Traffic between the machines | one compressed stream per cluster | one connection per target per interval |
| An outage of the host or the network | nothing lost: the agent replays (M4: 24 of 24 samples) | a gap (M4: 14 of 24) |
| Kubelet and container metrics | the agent reads them with its own token, inside the cluster (M3). Needs `firewall.kubeletFromPods = true` | the host needs a kubelet token (Q7: 401 without) |
| Scale | per cluster; shard the agent when one is not enough | one server walks every cluster |
| `up` for a target | measured by the agent | measured by the server itself |

**Decision (owner, 2026-12-05): push for pods.** No exception in the
pod guard; direct pod scrape is not built (§3). Amended 2026-12-06
(§9.5): what Nix deploys is scraped, the kubelet and API metrics too,
with a metrics-only certificate; what GitOps deploys pushes.

- **Always direct, no credential:** node exporters and Cilium's own
  metrics (agent 9962, operator 9963, Envoy 9964; V-M6). They are host
  ports on the nodes; a firewall row for the server is the whole
  opening (direction A). No agent in the cluster is needed for them.

### 9.3 What runs in the cluster, and are CRDs needed (owner's question, 2026-12-03)

**No Prometheus Operator CRD is needed, for any path.** `ServiceMonitor`
and `PodMonitor` only tell a Prometheus Operator *inside* the cluster
what to scrape. Our Prometheus is configured by NixOS; nothing reads
those objects. Cilium's chart renders none unless asked
(`serviceMonitor.enabled`, off). Run V counted 0 such CRDs with the
metrics on.

| What is watched | Push (default) | Direct scrape | In the cluster |
|---|---|---|---|
| Node exporter on every machine | not involved | the server pulls it, one firewall row | nothing (a host service) |
| Cilium agent, operator, Envoy | the agent finds them by their `prometheus.io` annotations (V-M6); a row for the pod CIDR plus the egress deny | the server pulls the node ports, one firewall row (V-M6) | nothing new: the ports are on with the pkgs profile |
| Kubelet and container metrics (10250) | the agent, with its own ServiceAccount token | the server, with the scrape token | push: nothing more. Direct: the token |
| Pods' own metrics | the agent finds labelled pods through the API | not built (§3) | the agent's config |
| API server, etcd | day-2: the agent with its token; etcd's port is loopback only | not built | |
| Object state (`kube-state-metrics`) | day-2: a Deployment the owner adds; the agent scrapes it like any pod | the same pod, scraped directly | a Deployment, GitOps-owned |

What each path deploys in the cluster:

- **Push:** one Prometheus in agent mode (a Deployment), its
  ServiceAccount, a read-only ClusterRole and binding, its config, and
  the namespace label `clan.lol/to-remote-write=allow`. GitOps-owned;
  the service ships it as a reference manifest. No CRD.
- **Neither** (node exporters and Cilium metrics only): nothing in the
  cluster.

### 9.4 Open for the plan

1. Cilium's own metrics: **decided on** (owner, 2026-12-03). The pkgs
   profile sets `prometheus.enabled` (pkgs PR 51). The ports stay
   closed in the node firewall until the monitoring service's row
   names its server (V-M6: a member, a pod and the outside are all
   dropped without a row). The push path opens them to the pod CIDR,
   so it also needs the egress deny for those ports (V-M6: with the
   deny, a pod of another namespace is refused and the agent still
   scrapes).
2. `firewall.kubeletFromPods` opens the kubelet port to every pod (the
   kubelet still wants a token). A narrower row needs the agent's
   namespace, which a host firewall cannot see.
3. Two servers (the agent writes to both) are NOT-RUN.

### 9.5 Tiers A and B (owner, 2026-12-06; D97)

- One server per instance (an eval error otherwise), no HA.
- The rule: what Nix deploys is scraped; what GitOps deploys on day 2
  pushes (remote-write stays the day-2 path).
- Tier A, no credential, one firewall row per port for the server:
  - on every target: the node (9100), FRR (9342, no OSPF collector),
    and systemd (9558, services and timers) exporters, on the machine's
    tailnet address;
  - on every node of a watched cluster: Cilium's agent (9962),
    operator (9963), Envoy (9964), Hubble (9965); on a server, etcd
    (2381, bound to loopback and the node's tailnet addresses).
- Tier B (`kubeMetrics`, default on): the kubelet's `/metrics`,
  `/metrics/cadvisor`, `/metrics/resource`, `/metrics/probes` on every
  node and the API server's `/metrics` on every server, TLS verified
  by the cluster's server CA. The client certificate
  `O=clan-monitoring,CN=clan-monitoring` is a clan var of the server,
  signed by the cluster's client CA (365 days). The bundle binds the
  user to `clan-metrics-reader`: `nodes/metrics` get and the
  non-resource URL `/metrics` get. It lists no pod, Secret or node
  (`monitoring` M22). The kubelet caches a denial about 30 s.
- Alertmanager runs without its cluster port (9094).
- Proof: `monitoring` M20 to M23.

### 9.6 The push front (review 2026-12-08, R13)

The remote-write endpoint was Prometheus's port: a pod of a labelled
namespace could read every series of the fleet, write series with any
label (a forged `cluster`, a forged `up`) and push without bound. The
endpoint is now a write-only front on its own port.

- nginx on `push.port` (9201), on its `tailnetAddress`, both families.
  It takes `POST /api/v1/write` only; every other path and method gets
  403. It knows the cluster by the pod's source address: the
  `kube_cluster` export's pod CIDRs (a pod keeps its address towards
  the server, DP-K24). A source of no watched cluster gets 403. It caps
  the body (`push.maxBodySize`, 16m) and the request rate per cluster
  (`push.rate`, 50/s, burst 4 x).
- One vmagent per cluster on loopback (`monitoring-push-<cluster>`,
  127.0.0.1:9301 and up). Its relabel sets `cluster=<name>`: a pushed
  `cluster` is overwritten. It caps the series per hour and per day
  (`push.maxSeries`, 100 000; the rest is dropped and counted). It
  buffers an outage of Prometheus on disk (1 GB) and writes to
  Prometheus's remote-write receiver.
- Prometheus's port (9090) has no row for pods. Grafana and the owner
  read it.
- Eval refuses a watched cluster that exports no pod CIDR.
- Proof: `monitoring` M15 (a labelled pod gets 403 on every read path
  of the push port and no answer on 9090; control: its push lands), M16
  (an agent that sets `cluster="other"` lands as `k3s`; control: its
  series arrive), M03 (an outage of Prometheus loses nothing); nix-unit
  `test_pushFront`.

### 9.7 Alerts and the clan state probe (review 2026-12-08, R33)

- `defaultRules` (on): a minimal rule set. `TargetDown` (`up == 0`,
  5 min; not for the Cilium operator, which runs on two nodes),
  `CiliumOperatorDown` (none of a cluster answers, 5 min), `BgpSessionDown` (`frr_bgp_peer_state == 0`, 2 min; 2 is a
  drained member), `GuardLockdown`, `SourceFilterMissing` (1 min),
  `CiliumDrift`, `ClanProbeStale`, `FloatingIpNoHolder` (1 min; no
  candidate of a `floating-ip` instance holds its lock, D247),
  `OdooDown` (10 min) and `OdooProbeStale` (`specs/odoo.md` §6).
- One receiver: a webhook (`alertmanager.webhook.url`, or `urlFile`
  for a URL that carries a secret). Neither: the alerts stay in
  Alertmanager. The owner may replace the whole configuration.
- The clan state probe (target, a timer every 30 s) writes
  `/run/clan-metrics/clan.prom`, which the node exporter reads. It
  observes and changes nothing: `clan_guard_lockdown` (the verifier's
  lockdown table is loaded), `clan_source_filter_attached` (the
  filter's own `check`), `clan_cilium_drift_reports` (`CILIUM DRIFT`
  lines of the last 15 min in the journal; the kube guards unit writes
  them, R23), `clan_probe_timestamp_seconds`, and on a candidate of
  `floating-ip` `clan_floating_ip_healthy` and `clan_floating_ip_holder`
  (from the decider's own file; a decider that does not run counts as 0).
- Another service of this repo puts its own metrics beside it, as
  `/run/clan-metrics/<name>.prom` (`lib/clan-metrics.nix`), when the
  machine is a target: `odoo` does. No port opens for them.
- A router's CoreDNS and CoreRAD metrics are not scraped over the tailnet
  (not built).
- Proof: `monitoring-tailnet`, and before D300 `monitoring` M24 (the rules are loaded, every target's probe
  arrives), M25 (Grafana and the WireGuard exporter answer on IPv6);
  nix-unit `test_alerts`, `test_bothFamilies`.

## 10. Rejected

| Option | Why not |
|---|---|
| Direct pod scrape from a member (the guard's exception for the scraper and two deny rules, run S2) | Built once, removed (owner, 2026-12-05): an exception in the pod guard and a cluster token on the monitoring host, where push needs neither (§3, §9.2) |
| Label the metrics pods `clan.lol/outside=allow` | Opens them to every outside sender, not to the scraper |
| An allow policy for the scraper | Switches default deny on for the selected pods (run M) |
| Routes only (run M's verdict) | The pod guard drops the scraper on 1.20.5 (Q1, S1) |
| Cilium's host firewall for the node rows | It would see pod identities at the host. But it is a second firewall beside the matrix (D76), it does not exist on members, and a wrong rule locks a node out. NOT-RUN |
| Narrow nodes to declared pod ports | §6 |
| A bridge container as a host service, with rules that let it through the guards | It needs an exemption in the reverse-path filter, and in the cluster's guard. The host network needs none |
| A rule in Docker's `DOCKER-USER` chain as the gate | It works (C1), but the chain is Docker's: it is empty until Docker starts and Docker owns its table |

## 12. As built (part 2, slices 10 and 11)

| Piece | Where | Proof |
|---|---|---|
| The `host_service` export (§8) | `lib/host-service-interface.nix`: `scrape.{clusters,hostPorts,kubeMetrics}`, `endpoints.<name>.{port,protocol,fromClusters}` | nix-unit |
| What one cluster reads from the fleet's exports | `lib/kube-cluster/host-services.nix` (`resolve`): scrapers, endpoints, the eval errors (a machine outside the tailnet, two endpoints on one port, two of one name) | nix-unit |
| Node firewall rows (directions A, C) | The kube matrix: a row per scraper for its node ports, from the addresses its tag resolves to only; a row per endpoint of THIS node for the pod CIDRs | `monitoring-tailnet`; before D300 H04, H05, H12 |
| No scraper reaches a pod (§3) | Guard policy `clan-outside-to-pods` with no exception | H01 to H03; nix-unit `test_hostServiceGuards` |
| The egress deny per endpoint (§4) | Guard policy `clan-host-service-<name>`: by the namespace label `clan.lol/to-<name>=allow`; `host` and `remote-node` for a service on a node, the member's announced address for one on a member | H10, H12, H14 |
| Pods keep their address toward a member (§5) | The ip-masq-agent ranges (slice 7) and the member's pod routes | H11 |
| A member's side (§3, §4) | The pod routes the nodes announce on the tailnet, and the member's own firewall row per endpoint, for those clusters' pod CIDRs, on the tailnet's link | H10, H13 |
| Admission (§7.1) | `clan-host-ports-services` (no nodePort and no LoadBalancer port on a port a host service owns on the nodes) and `clan-host-ports-pods` (no `hostPort` there, in every namespace) | H20, H21 |
| Docker and Podman (§7.2, §7.3) | `lib/guards`: a container network may start connections, no forward pair leads into one; Docker publishes on loopback by default; a declared container that publishes wider is an eval error. `lib/ownership.nix`: on a machine of a cluster the runtimes' own next pools count in the range check; the unit `clan-container-networks` (a timer) fails when a network made by hand sits on a protected range | nix-unit `test_containers`; not booted on a node |
| The `monitoring` service (§9) | `services/monitoring`: roles `server` and `target`; the server exports `host_service` and writes no policy; tiers A and B (§9.5); the push front (§9.6); alerts and the probe (§9.7) | `monitoring` M01 to M16, M20 to M25 |

Left open:

| Item | State |
|---|---|
| An LB-IPAM address that names a host service's entry address (§7.1 row 3) | not built |
| A host endpoint on a port the cluster itself uses on that node (§7.1) | not an eval error yet |
| Docker and Podman on a node in a suite; the runtime guard unit | built, not booted |
| Two monitoring servers | refused at eval: one server per instance and per machine (§9.5) |

