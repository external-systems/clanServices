# Host services and Kubernetes (design, proposed 2026-12-02, not built)

Status: proposed after round 6 (owner's asks O5 and decision 5 of
2026-12-02: "safest options via network policies and/or firewall rules,
and checks that host services do not step on Kubernetes Services and
vice versa"). Every mechanism below held in a VM
(`specs/evidence/2026-12-02/run-p.md`, `run-q.md`, `run-k.md`), unless a
line says NOT-RUN. Built in part 2 or later, when the owner says so.

First use case: a monitoring stack on a host (Prometheus, Alertmanager,
Grafana) that scrapes nodes and pods and takes pushes from pods.

Words: a **host service** is a systemd service or container on a clan
machine. A **node** is a machine in the cluster. A **member** is a
machine of the cluster's fabric that is no node (`mon`).

## 1. The rules

1. Closed by default, in both directions. Today: a pod reaches no host
   port (P1), a member reaches no pod (Q1).
2. An opening names a machine, a port and a direction. Never a link,
   never a level like `admin`.
3. Two gates per opening where two exist: one at the sender's side
   (Cilium), one at the receiver's side (the host firewall or Cilium).
4. Deny rules only in Cilium. An allow rule switches default deny on
   for the pods it selects and breaks them (run M probe 23).
5. The app service exports what it needs. The kube service renders the
   cluster side, the fabric and the host render theirs. An app service
   writes no policy and no firewall row (as `edge-ecmp.md` §9.1).

## 2. The four directions

| # | Direction | Gate at the sender | Gate at the receiver | Proven |
|---|---|---|---|---|
| A | Host scrapes **nodes** (node exporter, kubelet, Cilium metrics) | — | One row in the node firewall matrix (D76): source machine, ports | Q7; run H |
| B | Member scrapes **pods** | Routes to the pod blocks for that member only | Three Cilium deny rules (§3) | Q2, Q3 |
| B' | Node's host scrapes pods | — | none: a node reaches every pod port (P6). See §6 | P6, Q8 |
| C | Pod reaches a host service on a **node** | Cilium egress deny for namespaces without the label (§4) | One node-firewall row: pod CIDRs, port | P1, Q4 |
| D | Pod reaches a host service on a **member** | The same egress deny | The member's firewall row: pod CIDRs, port. Needs the pod's address kept (§5) | Q4, Q5 |
| E | Host reaches a Kubernetes **Service** | — | Node: ClusterIP works (Q6). Member: a private LoadBalancer address whose source ranges name that machine (DP-K3; run M probe 21) | Q6; run M |

Kept closed in every probe: the outside to a pod open to scraping (P7,
Q2, Q3), the API port to the scraper (Q7), other ports of the host
service (P3, Q5), ICMP to pods (Q3).

## 3. Scraping pods from a member (direction B)

Finding (Q1): a member that is no node is `world` to Cilium, so the pod
guard (DP-K1) drops it. The scraper must be named in the guard. One
typed allowance renders three objects, always together:

```text
allowance { machine = mon; podPorts = [ 8080 ]; nodePorts = [ 9100 10250 ]; }

clan-outside-to-pods   (the guard, DP-K1)
  pods without clan.lol/outside=allow
    ingressDeny fromCIDRSet 0.0.0.0/0 except <scrapers /32>
                            ::/0      except <scrapers /128>
clan-scrape-pods
  pods without clan.lol/scrape=true (pod or namespace)
    ingressDeny fromCIDR <scrapers>
clan-scrape-ports
  every pod
    ingressDeny fromCIDR <scrapers>  TCP: every port range outside podPorts
                                     UDP: all;  ICMP echo
```

- Result (Q3): the scraper reaches `podPorts` of pods labelled
  `clan.lol/scrape=true`, and nothing else. On every node, the spine
  included, IPv4 and IPv6, and after agent restarts.
- The guard's exception alone opens every pod to the scraper (Q2). The
  renderer emits all three or none; nix-unit pins that.
- With no allowance the guard stays `fromEntities: world` as today.
- The guard is delivered as a file on every node too (DP-K10); the
  three objects go the same way. NOT-RUN with the file.
- Ports are one list per scraper, not per pod. A pod that serves
  metrics on another port moves it or the list grows.
- The member's side (run M, 1.20.3): routes to the pod blocks with its
  loopback as source, WireGuard allowed-ips and the fabric contracts for
  that member only. So the scraper stays `access = "member"`: it gets
  pod routes, no Service routes and no blanket `admin`. NOT-RUN together
  with the three rules (run Q used `admin`).
- Run M's port filter in the spine's netfilter chain is dropped from
  the design: Cilium enforces the ports at every pod (Q3).

This replaces the mechanism column of DP-K20.

## 4. Pods to a host service (directions C and D)

```text
export { name = "remote-write"; port = 9090; protocol = "tcp"; fromClusters = [ "k3s" ]; }

on the host        nixos-fw: ip saddr <pod CIDRs of k3s> tcp dport 9090 accept
in the cluster     clan-host-service-remote-write
                     pods whose NAMESPACE lacks clan.lol/to-remote-write=allow
                       egressDeny  to host, remote-node   port 9090   (service on a node)
                       egressDeny  to <member loopback>   port 9090   (service on a member)
```

- The host row alone admits every namespace (P3). The egress deny adds
  the namespace filter (Q4): unlabelled pods are refused, pods of a
  labelled namespace arrive with their own address.
- The label is read from the namespace only. A pod label can be set by
  anyone who may create a pod. (Run Q read pod and namespace; the
  namespace-only selector is the same rule with one key less.)
- The service sees the pod's own address on a node (P1) and, with §5,
  on a member (Q5).
- Limit: the row trusts the pod CIDR. A node that is taken over can
  send as any pod. This is the cluster's trust boundary (contract L2).

Proposed as DP-K24.

## 5. Pods keep their address toward members

Cilium masquerades a pod's packet to any destination outside
`10.0.0.0/8` with the address of the link it leaves by. A member sees a
link address that it cannot route back to and that names no pod (P2).

- Fix (Q5): BPF ip-masq-agent with `nonMasqueradeCIDRs` = the native
  range and the fabric loopback pools. DP-K8's fix (ClusterMesh) already
  needs the same agent; it is one mechanism for both.
- The member needs routes back to the pod blocks: the routes of §3.
- Pod traffic to the outside must still be masqueraded. Held in run B
  (2026-11-30); run Q's fixture could not show it. Asserted in the
  suite that builds this.

Proposed as DP-K25.

## 6. A scraper on a node (direction B')

- It works with nothing rendered, and it is wide: a node's host reaches
  every port of every pod (P6).
- It can be narrowed (Q8), but kubelet probes come from `host`: a
  narrowing rule must allow every probe port of every pod, or pods go
  NotReady.
- **Recommendation: do not narrow `host`.** A node holds the kubelet's
  credentials and every local pod's network namespace; a port rule does
  not contain a taken-over node. Record it as a limit.
- **Put the monitoring host on a member, not on a node**, when least
  privilege matters: §3 gives it labelled pods and declared ports only.
- DP-K26 is withdrawn as a contract row. If the owner wants it later:
  `remote-node` only (other nodes, not the pod's own), after a probe of
  admission webhooks and host-network pods. NOT-RUN alone.

## 7. No stepping on each other (owner's decision 5)

| Clash | What happens today | Check |
|---|---|---|
| A host endpoint and a Service on one entry address and port | Cilium wins every time; the host socket gets nothing, silently (K4) | Evaluation error for declared pairs (`edge-ecmp.md` §9.1). Admission: a Service may not take an address that a host endpoint owns, nor a host endpoint's port on a node address (extends DP-K21's "no host port" list with the exported ports) |
| A host endpoint port inside the NodePort range on a node | Cilium serves NodePorts before the stack, as in K4 (by reasoning, NOT-RUN) | Evaluation error: an exported port in `30000-32767` on a node |
| A host endpoint port that the cluster uses on the node (kubelet, API, etcd, Cilium health and metrics, HAProxy) | The second listener fails to bind | Evaluation error against the firewall matrix's port list |
| Two host endpoints, one machine, one port | bind error at start | Evaluation error |
| A pod with `hostPort` or `hostNetwork` on a host endpoint's port | Pod Security `baseline` refuses both outside exempt namespaces (P6) | Already held; day-2 owners of exempt namespaces are told the reserved ports (docs) |
| Docker on a node rewrites forwarding | Not seen in one try (K5) | `edge` refuses `kind = container` on a node whose forward policy is not `ACCEPT` (§9.3) |

Evaluation sees only what Nix declares. Services made later by GitOps
are caught by the admission rules, which is why both exist.

## 8. The typed surface (sketch)

One export interface, `host_service`, published by an app service per
machine. The kube service consumes the exports that name its instance.

```nix
# from the monitoring service, on machine `mon`
host_service = {
  scrape = {                      # directions A and B
    clusters = [ "k3s" ];
    podPorts = [ 8080 9090 ];     # with the label clan.lol/scrape=true
    nodePorts = [ 9100 10250 9962 ];
  };
  endpoints.remote-write = {      # directions C and D
    port = 9090;
    protocol = "tcp";
    fromClusters = [ "k3s" ];     # namespace label clan.lol/to-remote-write=allow
  };
};
```

| Consumer | Renders |
|---|---|
| kube (every node) | Matrix rows: `nodePorts` from the scraper's loopback; endpoint ports from the pod CIDRs when the machine is a node |
| kube (bundle) | §3's three objects; §4's egress deny per endpoint; the ip-masq-agent ranges (§5); the admission port list (§7) |
| routed-fabric | Pod-block routes, allowed-ips and contracts for the scraper (§3) |
| the app service's machine, when a member | Its own firewall row for each endpoint (pod CIDRs from the `kube_cluster` export) |

## 9. The monitoring service (first consumer)

A clan service `monitoring`, built after the surface above exists.

| Role | Runs | Exports |
|---|---|---|
| `server` | Prometheus, Alertmanager, Grafana (systemd) | `host_service.scrape`, `endpoints.remote-write` |
| `target` | the node exporter, on every machine of the instance | its port, for the `server`'s row |

- **Step 1, no cluster credential:** node targets come from the
  inventory as static targets (direction A). Pod metrics arrive by
  push: an agent in the cluster (day-2, GitOps) discovers pods and
  writes to `remote-write` (directions C and D). The server needs no
  API access and no guard exception.
- **Step 2, direct pod scrape:** direction B. Prometheus needs
  Kubernetes service discovery, so the server needs the API port and a
  read-only identity.
- The edge export of `edge-ecmp.md` §9.1 publishes Grafana to the
  outside. It is a separate export; this file is about the inside.

Open for the owner (they change the build, not the network design):

1. Step 1 only at first, or step 2 as well?
2. For step 2 and for the kubelet (it answers 401, Q7): a read-only
   scrape identity as a clan var. Clan vars own the bootstrap plane
   only (hard rule 6); this would be one more bootstrap identity, like
   the gitops-hub ones.
3. Cilium's own metrics are off in the profile (`prometheus-serve-addr`
   unset, P5). Turning them on is a pkgs change (`values.nix`).

## 10. Rejected

| Option | Why not |
|---|---|
| Label the metrics pods `clan.lol/outside=allow` | Opens them to every outside sender, not to the scraper |
| An allow policy for the scraper | Switches default deny on for the selected pods (run M) |
| Routes and fabric contracts only (run M's verdict) | The pod guard drops the scraper on 1.20.5 (Q1) |
| A port filter in the spine's netfilter chain | Not needed (Q3). Cilium delivers at the link, before netfilter, for pods on the spine itself |
| `access = "admin"` for the monitoring host | A level, not an opening: every pod block and Service route, and still no pod answers (Q1) |
| Cilium's host firewall for the node rows | It would see pod identities at the host, which the nft row cannot. But it is a second firewall beside the matrix (D76), it does not exist on members, and a wrong rule locks a node out. NOT-RUN |
| Announce an inside service address from a host | Refused by the fabric's per-peer filters, by design (P4) |
| Narrow nodes to declared pod ports | §6 |

## 11. Build order (proposal)

1. ip-masq-agent ranges (§5, with DP-K8).
2. The `host_service` export, the matrix rows and the collision errors
   (§7, §8): static, nix-unit.
3. The three scrape objects and the egress deny (§3, §4), in the file
   on every node.
4. routed-fabric: routes and contracts for a scraper.
5. One suite, `<distro>-host-services`: run Q's matrices as assertions,
   with a `member`-level scraper, on both distros. It closes every
   NOT-RUN line above.
6. The `monitoring` service and its suite.
