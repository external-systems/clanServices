# monitoring

The first consumer of the `host_service` export
(`specs/host-services.md` §8, §9). The service code, its eval tests and
the `monitoring` suite live in `services/monitoring/`.

Prometheus, Alertmanager and Grafana on one machine, exporters on every
machine to watch. Design: `specs/host-services.md` §9, tiers in §9.5
(D97).

```nix
inventory.instances.monitoring = {
  module.name = "monitoring";
  roles.server.machines.mon.settings.clusters = ["k3s"];
  roles.target.tags.all = {};
};
```

## Roles

| Role | Runs | Listens on |
|---|---|---|
| `server` | Prometheus (remote-write receiver on), Alertmanager, Grafana | the machine's fabric loopback, both families: 9090, 9093; IPv4: 3000 (Grafana binds one address) |
| `target` | the node (9100), FRR (9342), WireGuard (9586) and systemd (9558) exporters | the machine's fabric loopback; IPv4 for all, IPv6 for all but WireGuard |

- Exactly one server per instance. No HA: two servers are an eval
  error.
- A machine is the server of at most one instance and a target of at
  most one instance.
- Every machine of the service holds a `routed-fabric` role. Put the
  server on a fabric member that is no cluster node when least
  privilege matters.
- Alertmanager runs alone: its cluster port (9094) is off.

## What is scraped, what pushes

The rule: what Nix deploys is scraped. What GitOps deploys on day 2
pushes (below).

**Tier A: no credential.**

| Job | Port | Read on |
|---|---|---|
| `node` | 9100 | every target |
| `frr` | 9342 (BGP and BFD; the OSPF collector is off) | every target |
| `wireguard` | 9586 (one series set per peer) | every target |
| `systemd` | 9558 (services and timers only) | every target |
| `<cluster>-cilium-agent` | 9962 | every node of `clusters` |
| `<cluster>-cilium-operator` | 9963 | every node of `clusters` |
| `<cluster>-cilium-envoy` | 9964 | every node of `clusters` |
| `<cluster>-hubble` | 9965 (workload labels only) | every node of `clusters` |
| `<cluster>-etcd` | 2381 | every server of `clusters` |

The port list is fixed. etcd's metrics bind loopback and the node's
fabric IPv4 and IPv6.

**Tier B: `kubeMetrics` (default `true`).** The server holds a client
certificate of the cluster's client CA: `O=clan-monitoring`,
`CN=clan-monitoring`. Its ClusterRole `clan-metrics-reader` may get
`nodes/metrics` and the URL `/metrics`, nothing else. TLS is verified
against the cluster's server CA.

| Job | Port and path | Read on |
|---|---|---|
| `<cluster>-kubelet` | 10250 `/metrics` | every node |
| `<cluster>-cadvisor` | 10250 `/metrics/cadvisor` | every node |
| `<cluster>-kubelet-resource` | 10250 `/metrics/resource` | every node |
| `<cluster>-kubelet-probes` | 10250 `/metrics/probes` | every node |
| `<cluster>-apiserver` | the API port, `/metrics` | every server |

Set `kubeMetrics = false` and the server holds no cluster credential.

## What is open

Everything is closed until a row names it.

| Opening | Who renders it |
|---|---|
| The exporters of a target (9100, 9342, 9586, 9558), for the server | the target itself, on the fabric links |
| Tier A ports (9962 to 9965; 2381 on servers) on the nodes of `clusters`, for the server | the kube services, from the server's `host_service` export |
| Tier B ports (10250 on every node; the API port on servers), for the server | the kube services, when the export says `kubeMetrics` |
| The remote-write port, for the pods of `clusters` | the fabric (on a member) or the kube services (on a node): the clusters' pod CIDRs |
| Which pods may push | a namespace label: `clan.lol/to-remote-write=allow`. Every other namespace is refused in the cluster |

Grafana and Alertmanager have no row: reach them through an SSH tunnel
to the server, or add a row of your own for named clients.

## Pods push

What GitOps deploys pushes: the server never scrapes a pod. An agent in
the cluster reads the pods and writes to the server. It is day 2,
GitOps-owned. A reference:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: monitoring
  labels:
    clan.lol/to-remote-write: allow
---
apiVersion: v1
kind: ConfigMap
metadata: {name: agent, namespace: monitoring}
data:
  prometheus.yml: |
    global:
      scrape_interval: 30s
      external_labels: {cluster: k3s}
    scrape_configs:
      - job_name: pods
        kubernetes_sd_configs: [{role: pod}]
        relabel_configs:
          - source_labels: [__meta_kubernetes_pod_annotation_prometheus_io_scrape]
            action: keep
            regex: "true"
    remote_write:
      - url: http://<the server's fabric address>:9090/api/v1/write
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: agent, namespace: monitoring}
spec:
  replicas: 1
  selector: {matchLabels: {app: agent}}
  template:
    metadata: {labels: {app: agent}}
    spec:
      serviceAccountName: agent   # with a read-only ClusterRole for pods and nodes
      containers:
        - name: prometheus
          image: prom/prometheus
          args: [--config.file=/etc/prometheus/prometheus.yml, --agent]
          volumeMounts: [{name: config, mountPath: /etc/prometheus}]
      volumes: [{name: config, configMap: {name: agent}}]
```

An outage of the server or the fabric loses nothing: the agent replays.

## Secrets

- Grafana's admin password and secret key: clan vars of the instance
  (`monitoring-<instance>-grafana`).
- Tier B, per watched cluster: the client certificate, its key and the
  cluster's server CA (`monitoring-<instance>-kube-<cluster>`, from the
  cluster's `kube-pki-<cluster>`). Valid 365 days. Renew with
  `clan vars generate --regenerate --generator
  monitoring-<instance>-kube-<cluster>` and a deploy.

## Not built

- Two servers for one instance (HA).
- A scrape of a pod: pods push.
